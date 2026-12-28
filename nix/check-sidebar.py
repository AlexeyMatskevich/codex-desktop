"""Live Desktop test for the isolated Nix build, without login or model calls."""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import time
import uuid


home = Path(os.environ["CODEX_HOME"])
assert home == Path(os.environ["TMPDIR"]) / "profile" / ".codex"
home.mkdir(parents=True)
before, after = (home.parent / name for name in ("before", "after"))
for root in (before, after):
    root.mkdir()
(home / "config.toml").write_text("".join(
    f'[projects.{json.dumps(str(root))}]\ntrust_level = "trusted"\n'
    for root in (before, after)
))


def fixture(root):
    """Create the project from a separate stdio connection, as the bridge does."""
    with subprocess.Popen(
        [os.environ["CLI"], "app-server", "--stdio", "--disable", "apps"],
        cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
    ) as cli:
        def rpc(method, **params):
            request_id = str(uuid.uuid4())
            print(json.dumps(dict(method=method, id=request_id, params=params)),
                  file=cli.stdin, flush=True)
            for line in cli.stdout:
                reply = json.loads(line)
                if reply.get("id") == request_id:
                    return reply["result"]
            raise RuntimeError("Codex disconnected during " + method)

        rpc("initialize", clientInfo=dict(name="claude-codex-bridge", version="1.0"),
            capabilities=dict(experimentalApi=True))
        print('{"method":"initialized","params":{}}', file=cli.stdin, flush=True)
        project = rpc("project/create", name="Example", roots=[dict(path=str(root))],
                      idempotencyKey=root.name)["project"]
        thread = rpc("thread/start", projectId=project["id"], cwd=str(root), ephemeral=False,
                     sandbox="read-only", approvalPolicy="never")["thread"]
        rpc("thread/inject_items", threadId=thread["id"], items=[
            dict(type="message", role="user", content=[dict(type="input_text", text="Test")])
        ])
        rpc("thread/name/set", threadId=thread["id"], name="Sample")
        cli.stdin.close()
        cli.wait(timeout=10)

    # An injected item does not populate the history index until the first
    # model turn. Supply its synthetic summary only inside this test profile.
    index, = home.glob("state_*.sqlite")
    with sqlite3.connect(index) as db:
        changed = db.execute(
            "UPDATE threads SET has_user_event=1, first_user_message='Test', "
            "preview='Test', title='Test' WHERE id=? AND project_id=? AND originator=?",
            (thread["id"], project["id"], "claude-codex-bridge"),
        )
        assert changed.rowcount == 1
    db.close()
    return project["id"], thread["id"]


def settings():
    # Clean installations can start on either persistence backend.
    path = home / ".codex-global-state.sqlite"
    if path.exists():
        db = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
        try:
            return {k: json.loads(v) for k, v in db.execute(
                "SELECT key,value FROM settings WHERE scope='global' AND key IN "
                "('local-projects','project-order','thread-project-assignments')"
            )}
        finally:
            db.close()
    return json.loads((home / ".codex-global-state.json").read_text())


def check(client, expected):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        assert client.poll() is None, "Desktop exited during project sync"
        time.sleep(0.25)
        try:
            state = settings()
        except (FileNotFoundError, json.JSONDecodeError, sqlite3.OperationalError):
            continue
        assignments = state.get("thread-project-assignments", {})
        if not all(tid in assignments for pid, tid in expected):
            continue
        projects = state["local-projects"]
        assert len(projects) == len(expected)
        for pid, tid in expected:
            assert projects[pid]["name"] == "Example"
            assert state["project-order"].count(pid) == 1
            assert assignments[tid]["projectId"] == pid
        return
    raise TimeoutError(f"Desktop did not group {len(expected)} local projects")


expected = [fixture(before)]
with subprocess.Popen([os.environ["APP"], "--disable-gpu", "--ozone-platform=x11"]) as client:
    try:
        check(client, expected)
        expected.append(fixture(after))
        check(client, expected)
    finally:
        client.terminate()
        try:
            client.wait(timeout=5)
        except subprocess.TimeoutExpired:
            client.kill()
