"use strict";

// The Linux package pins the upstream build. Refuse a changed integration
// point instead of silently wiring up the wrong host or project backend.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const attach = require("./projects.cjs");

const dir = path.join(process.argv[2], ".vite/build");
const anchor = 'this.localThreadCatalogSyncCoordinator=this.threadCatalogSyncManager?.attachSource(eNh("local","local",E))??null';
const chunks = fs.readdirSync(dir)
  .filter(name => /^early-bootstrap-.*\.js$/.test(name))
  .map(name => path.join(dir, name))
  .filter(file => fs.readFileSync(file, "utf8").includes(anchor));
assert.equal(chunks.length, 1, "Review desktop catalog integration for this release");
const [file] = chunks;
const js = fs.readFileSync(file, "utf8");
assert.equal(js.split(anchor).length, 2);
for (const marker of [
  "this.projectsManager.setProjectBackend(F)", "this.threadProjectAssignments=new",
  "this.scopedState=e.globalState", 'pE("workspaceRootsChanged")',
  "tA.h6.LOCAL_PROJECTS,tA.h6.PROJECT_ORDER", "async assignIfUnassigned(",
  "subscribeThreadObservations(", "getProjectDeletionDeadline(", "storeProject(",
  "eUL.warning(", "this.confirmProjectFolders(", "this.cache.writeProject(",
]) assert.ok(js.includes(marker), "Missing desktop project API: " + marker);

const install = `
if(this.threadCatalogSyncManager) this.disposables.add((${attach})({
  catalog: this.threadCatalogSyncManager,
  connection: E, backend: F, manager: this.projectsManager,
  memberships: this.threadProjectAssignments,
  imported: ids => this.localThreadCatalogSyncCoordinator?.handleImportedThreads(ids),
  publish: id => {
    this.scopedState.update(tA.h6.PROJECT_ORDER, order =>
      [id, ...(order ?? []).filter(item => item !== id)]);
    e.windowManager.invalidateGlobalState([tA.h6.LOCAL_PROJECTS, tA.h6.PROJECT_ORDER]);
    e.windowManager.sendMessageToAllWindows(pE("workspaceRootsChanged"));
  },
  warn: () => eUL.warning("Could not sync local bridge project", {safe:{}, sensitive:{}}),
}));
`;
fs.writeFileSync(file, js.replace(anchor, () => install + anchor));
// The precompiled cache belongs to the original source.
fs.rmSync(file + ".owl-cjs-cache", { force: true });
require("node:child_process").execFileSync(process.execPath, ["--check", file]);
