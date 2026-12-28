"use strict";

const assert = require("node:assert/strict");
const { randomUUID } = require("node:crypto");
const { mkdirSync, mkdtempSync, rmSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const test = require("node:test");
const attach = require("./projects.cjs");

const local = projectId => ({ projectId, projectKind: "local" });

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "sidebar-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const root = join(dir, "example");
  mkdirSync(root);
  const project = {
    id: randomUUID(), name: "Example label", roots: [{ path: root }],
    metadata: {}, createdAt: 100, updatedAt: 200,
  };
  const projects = {}, assignments = {}, projectlessThreadIds = [];
  const rows = new Map(), published = [], prompts = [], assigned = [], warnings = [];
  function thread(overrides) {
    const row = {
      id: randomUUID(), originator: "claude-codex-bridge", projectId: project.id,
      cwd: root, ...overrides,
    };
    rows.set(row.id, row);
    return row;
  }
  let observe;
  const watcher = new (require("node:events").EventEmitter)();
  watcher.close = () => watcher.removeAllListeners();
  const refreshes = [];
  const backend = {
    connected: true, disposed: false, connectionLifetime: new AbortController(),
    projectSupport: "supported", async ensureProjectsReady() {},
    legacyProjectIdsByServerId: new Map(), serverProjectsByLegacyId: new Map(),
    getProjectDeletionDeadline: () => undefined,
    storeProject(server, id = server.id) {
      this.legacyProjectIdsByServerId.set(server.id, id);
      this.serverProjectsByLegacyId.set(id, server);
    },
    cache: {
      writeProject(method, entry) {
        assert.equal(method, "project/create");
        assert.equal(projects[entry.id], undefined);
        projects[entry.id] = entry;
      },
    },
  };
  const manager = {
    getLocalProjects: () => projects,
    async confirmProjectFolders(host, roots) {
      prompts.push([host, roots]);
      return true;
    },
  };
  const sub = attach({
    catalog: {
      subscribeThreadObservations(cb) {
        observe = cb;
        return { dispose() { observe = null; } };
      },
    },
    connection: {
      async codexHome() { return dir; },
      async sendAppServerRequest(method, params) {
        if (method === "project/read") {
          assert.equal(params.projectId, project.id);
          return { project };
        }
        assert.equal(method, "thread/list");
        assert.equal(params.currentAccountOnly, true);
        assert.equal(params.archived, false);
        assert.equal(params.useStateDbOnly, true);
        if (!params.includedThreadIds) return { data: [...rows.values()] };
        assert.ok(params.includedThreadIds.length <= 100);
        return { data: params.includedThreadIds.map(id => rows.get(id)).filter(Boolean), nextCursor: null };
      },
    },
    watch(home, options, onChange) {
      assert.equal(home, dir);
      return watcher.on("change", onChange);
    },
    backend, manager,
    memberships: {
      async readMemberships() { return { assignments, projectlessThreadIds }; },
      async assignIfUnassigned(changes) {
        for (const { threadId, assignment, projectless } of changes) {
          assert.equal(projectless, false);
          assert.equal(assignments[threadId], undefined);
          assert.ok(!projectlessThreadIds.includes(threadId));
          assigned.push(threadId);
          assignments[threadId] = assignment;
        }
      },
    },
    publish: id => published.push(id),
    imported: ids => refreshes.push(ids),
    warn: (...args) => warnings.push(args),
  });
  t.after(() => sub.dispose());
  return {
    root, project, projects, assignments, projectlessThreadIds, rows,
    published, prompts, assigned, warnings, thread, backend, manager, watcher, refreshes,
    send: (threads, hostId = "local") => observe({ hostId, threads }),
    flush: () => sub.flush(),
  };
}

test("external index writes refresh only the local catalog and coalesce bursts", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const f = fixture(t);
  await f.flush();
  const row = f.thread();
  f.thread({ originator: "other" });
  const change = file => f.watcher.emit("change", "change", file);
  change("logs_1.sqlite-wal");
  change(".codex-global-state.sqlite");
  t.mock.timers.tick(10000);
  assert.deepEqual(f.refreshes, []);
  change("state_5.sqlite");
  change("state_5.sqlite-wal");
  change("state_5.sqlite-wal");
  t.mock.timers.tick(10000);
  await new Promise(resolve => setImmediate(resolve));
  await f.flush();
  assert.deepEqual(f.refreshes, [[row.id]]);
  assert.deepEqual(f.assigned, [row.id]);
});

test("concurrent observations publish one project and assign each chat once", async t => {
  const f = fixture(t);
  const nested = join(f.root, "src");
  mkdirSync(nested);
  const a = f.thread(), b = f.thread({ cwd: nested });
  f.send([a]);
  f.send([b, a]);
  await f.flush();
  f.send([a, b]);
  await f.flush();
  assert.deepEqual(f.prompts, [["local", [f.root]]]);
  assert.equal(f.published.length, 1);
  const [id] = f.published;
  assert.equal(f.projects[id].name, f.project.name);
  assert.deepEqual(f.projects[id].rootPaths, [f.root]);
  assert.equal(f.backend.serverProjectsByLegacyId.get(id).id, f.project.id);
  assert.deepEqual(f.assignments, { [a.id]: local(id), [b.id]: local(id) });
  assert.equal(f.assigned.length, 2);
  assert.deepEqual(f.warnings, []);
});

test("an external chat moved during consent stays in its chosen project", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const f = fixture(t);
  await f.flush();
  const row = f.thread();
  const other = local(randomUUID());
  let confirmations = 0;
  f.manager.confirmProjectFolders = async () => {
    confirmations++;
    f.send([row]);
    f.assignments[row.id] = other;
    return true;
  };
  f.watcher.emit("change", "change", "state_5.sqlite-wal");
  t.mock.timers.tick(10000);
  await new Promise(resolve => setImmediate(resolve));
  await f.flush();
  assert.equal(confirmations, 1);
  assert.deepEqual(f.assignments[row.id], other);
  assert.deepEqual(f.refreshes, []);
  assert.deepEqual(f.published, []);
  assert.deepEqual(f.warnings, []);
});

test("an existing Desktop mapping wins, without changing the user's choices", async t => {
  const f = fixture(t);
  const id = randomUUID();
  f.projects[id] = { id, name: "Renamed", rootPaths: [f.root] };
  f.backend.storeProject(f.project, id);
  const a = f.thread(), moved = f.thread(), removed = f.thread();
  const other = local(randomUUID());
  f.assignments[moved.id] = other;
  f.projectlessThreadIds.push(removed.id);
  f.send([a, moved, removed]);
  await f.flush();
  assert.deepEqual(f.assignments, { [a.id]: local(id), [moved.id]: other });
  assert.deepEqual(f.assigned, [a.id]);
  assert.deepEqual(f.prompts, []);
  assert.deepEqual(f.published, []);
  assert.deepEqual(f.warnings, []);
});

test("imports larger than the thread/list ID limit keep one project", async t => {
  const f = fixture(t);
  const rows = Array.from({ length: 101 }, () => f.thread());
  f.send(rows);
  await f.flush();
  assert.equal(f.published.length, 1);
  assert.deepEqual(new Set(f.assigned), new Set(rows.map(row => row.id)));
  assert.deepEqual(f.warnings, []);
});

test("a repeated observation cannot attach a sibling folder after import", async t => {
  const f = fixture(t);
  const outside = f.root + "-other";
  mkdirSync(outside);
  const a = f.thread(), b = f.thread({ cwd: outside });
  f.send([a, b]);
  await f.flush();
  f.send([b]);
  await f.flush();
  assert.deepEqual(f.assigned, [a.id]);
  assert.deepEqual(f.warnings, []);
});

test("foreign, detached, missing and outside-root chats cannot create a project", async t => {
  const f = fixture(t);
  const missing = f.thread();
  f.rows.delete(missing.id);
  const outside = f.root + "-other";
  mkdirSync(outside);
  f.send([f.thread()], "remote");
  f.send([missing, f.thread({ originator: "other" }), f.thread({ projectId: null }),
    f.thread({ cwd: outside })]);
  await f.flush();
  assert.deepEqual(f.assigned, []);
  assert.deepEqual(f.projects, {});
  assert.deepEqual(f.prompts, []);
  assert.deepEqual(f.warnings, []);
});

test("folder approval completes before any mutation, and denial leaves no state", async t => {
  const f = fixture(t);
  const requested = Promise.withResolvers(), permission = Promise.withResolvers();
  f.manager.confirmProjectFolders = () => { requested.resolve(); return permission.promise; };
  f.send([f.thread()]);
  await requested.promise;
  assert.deepEqual(f.projects, {});
  assert.deepEqual(f.assigned, []);
  permission.resolve(false);
  await f.flush();
  assert.deepEqual(f.projects, {});
  assert.deepEqual(f.published, []);
  assert.deepEqual(f.assigned, []);
  assert.deepEqual(f.warnings, []);
});

test("a pending project deletion invalidates folder confirmation", async t => {
  const f = fixture(t);
  f.manager.confirmProjectFolders = async () => {
    f.backend.getProjectDeletionDeadline = () => Date.now() + 1000;
    return true;
  };
  f.send([f.thread()]);
  await f.flush();
  assert.deepEqual(f.projects, {});
  assert.deepEqual(f.assigned, []);
  assert.deepEqual(f.warnings, []);
});
