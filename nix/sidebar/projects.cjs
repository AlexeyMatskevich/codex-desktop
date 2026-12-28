"use strict";

// Installed inside the desktop main process. Keep dependencies local to this
// function so the build can include it without another runtime or listener.
module.exports = function attachBridgeProjects({
  catalog, connection, backend, manager, memberships, publish, imported, warn,
  watch = require("node:fs").watch,
}) {
  const { realpath, stat } = require("node:fs/promises");
  const { isAbsolute, relative } = require("node:path");
  const origin = "claude-codex-bridge";
  const uuid = /^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i;
  const declined = new Set();
  const queued = new Set();
  let disposed = false, pending = Promise.resolve();

  function available(id, signal) {
    return !disposed && backend.connected && !backend.disposed &&
      !signal.aborted && backend.getProjectDeletionDeadline(id) == null;
  }

  async function unassigned(ids) {
    const { assignments, projectlessThreadIds } = await memberships.readMemberships();
    const excluded = new Set(projectlessThreadIds);
    return ids.filter(id => !Object.hasOwn(assignments, id) && !excluded.has(id));
  }

  function inside(root, cwd) {
    if (!isAbsolute(cwd)) return false;
    const path = relative(root, cwd);
    return path !== ".." && !path.startsWith("../");
  }

  const plain = project => Object.keys(project.metadata).every(key => key.startsWith("appearance."));

  // The catalog can be stale or reflect a different account. Check again
  // against indexed metadata, without loading message bodies or resuming.
  async function current(ids, projectId) {
    const includedThreadIds = await unassigned(ids);
    if (!includedThreadIds.length) return [];
    const allowed = new Set(includedThreadIds);
    const { data } = await connection.sendAppServerRequest("thread/list", {
      archived: false, currentAccountOnly: true, useStateDbOnly: true,
      includedThreadIds, limit: includedThreadIds.length, modelProviders: [],
    });
    return data.filter(t => allowed.has(t.id) && t.originator === origin &&
      t.projectId === projectId && !t.ephemeral && !t.parentThreadId);
  }

  async function sync(projectId, ids, refreshCatalog) {
    const signal = backend.connectionLifetime.signal;
    await backend.ensureProjectsReady();
    if (backend.projectSupport !== "supported") return;
    const id = backend.legacyProjectIdsByServerId.get(projectId) ?? projectId;
    if (!available(id, signal) || id.startsWith("g-p-")) return;
    let rows = await current(ids, projectId);
    if (!rows.length || !available(id, signal)) return;

    let local = manager.getLocalProjects()[id];
    if (!local) {
      // A removed desktop project must not be recreated by a late scan.
      if (id !== projectId || backend.migratedProjectIds?.has(id)) return;
      const { project } = await connection.sendAppServerRequest("project/read", { projectId });
      if (project.id !== projectId || project.roots.length !== 1 ||
          !project.name?.trim() || /[\/\\\x00-\x1f]/.test(project.name) ||
          !plain(project)) return;
      const root = project.roots[0].path;
      if (!isAbsolute(root) || root === "/" || declined.has(root) ||
          await realpath(root) !== root || !(await stat(root)).isDirectory()) return;
      if (!rows.some(t => inside(root, t.cwd)) || !available(id, signal)) return;
      if (!await manager.confirmProjectFolders("local", [root])) {
        declined.add(root);
        return;
      }
      // A confirmation can outlive a move, logout, deletion or root change.
      rows = (await current(ids, projectId)).filter(t => inside(root, t.cwd));
      if (!rows.length || !available(id, signal)) return;
      const { project: fresh } = await connection.sendAppServerRequest("project/read", { projectId });
      if (fresh.id !== id || fresh.updatedAt !== project.updatedAt || fresh.name !== project.name ||
          fresh.roots.length !== 1 || fresh.roots[0].path !== root || !plain(fresh) ||
          await realpath(root) !== root ||
          !available(id, signal) || (backend.legacyProjectIdsByServerId.get(id) ?? id) !== id) return;
      local = manager.getLocalProjects()[id];
      if (!local) {
        local = { id, name: project.name, rootPaths: [root],
          createdAt: project.createdAt * 1000, updatedAt: project.updatedAt * 1000 };
        // Reuse the server UUID. Creating a second server project for the same
        // root and name would make subsequent bridge jobs ambiguous.
        backend.storeProject(fresh, id);
        backend.cache.writeProject("project/create", local);
        publish(id);
      }
    }
    rows = rows.filter(t => local.rootPaths.some(root => inside(root, t.cwd)));
    if (!rows.length || local.chatGptBacking || local.retiredChatGptBacking ||
        backend.serverProjectsByLegacyId.get(id)?.id !== projectId || !available(id, signal)) return;
    await memberships.assignIfUnassigned(rows.map(({ id: threadId }) => ({
      threadId, assignment: { projectKind: "local", projectId: id }, projectless: false,
    })));
    if (refreshCatalog && !disposed) imported(rows.map(t => t.id));
  }

  function observe({ hostId, threads }, refreshCatalog = false) {
    if (disposed || hostId !== "local") return;
    const groups = new Map();
    for (const t of threads) {
      if (t.originator !== origin || !uuid.test(t.id) || !uuid.test(t.projectId)) continue;
      // Do not accumulate repeat observations while a folder dialog is open.
      if (queued.has(t.id)) continue;
      queued.add(t.id);
      if (!groups.has(t.projectId)) groups.set(t.projectId, []);
      groups.get(t.projectId).push(t.id);
    }
    for (const [projectId, ids] of groups) {
      for (let start = 0; start < ids.length; start += 100) {
        const batch = ids.slice(start, start + 100);
        pending = pending.then(() => !disposed && sync(projectId, batch, refreshCatalog))
          .catch(() => warn()).finally(() => batch.forEach(id => queued.delete(id)));
      }
    }
  }
  const subscription = catalog.subscribeThreadObservations(observe);
  // A separate CLI process cannot emit thread/started on Desktop's stdio
  // connection. Watch the index directory, including WAL replacements.
  // A background catalog sync may be paused. Fetch the most recent page
  // directly and also request a normal catalog refresh for the new IDs.
  async function refresh() {
    const { data } = await connection.sendAppServerRequest("thread/list", {
      currentAccountOnly: true, archived: false, useStateDbOnly: true,
      limit: 100, sortKey: "created_at", sortDirection: "desc", modelProviders: [],
    });
    if (disposed) return;
    const candidates = data.filter(t => t.originator === origin && uuid.test(t.projectId));
    if (!candidates.length) return;
    const ids = new Set(await unassigned(candidates.map(t => t.id)));
    if (!ids.size || disposed) return;
    observe({ hostId: "local", threads: candidates.filter(t => ids.has(t.id)) }, true);
  }
  let watcher, timer, refreshing = false, dirty = false;
  function schedule() {
    if (timer || refreshing || disposed) return;
    timer = setTimeout(async () => {
      timer = undefined;
      refreshing = true;
      dirty = false;
      try {
        await refresh();
      } catch {
        if (!disposed) warn();
      } finally {
        refreshing = false;
        if (dirty) schedule();
      }
    }, 3000);
    timer.unref();
  }
  async function connect() {
    const home = await connection.codexHome();
    if (disposed || watcher) return;
    watcher = watch(home, { persistent: false }, (_, file) => {
      if (/^state_\d+\.sqlite(?:-wal)?$/.test(file)) {
        dirty = true;
        schedule();
      }
    });
    watcher.on("error", () => {
      watcher.close();
      watcher = undefined;
      warn();
    });
  }
  connect().catch(() => warn());
  return {
    flush: () => pending,
    dispose() {
      disposed = true;
      clearTimeout(timer);
      watcher?.close();
      subscription.dispose();
    },
  };
};
