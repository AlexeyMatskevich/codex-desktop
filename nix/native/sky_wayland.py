"""Window-scoped AT-SPI backend for the Linux Sky JSON-lines transport."""

import argparse
import itertools
import json
import re
import secrets
import subprocess
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, GLib


class Unavailable(Exception):
    pass


def confirm(dialog, app, title, pid):
    # Never interpret window titles as Pango markup, escape sequences or newlines.
    def label(value):
        return "".join(c if c.isprintable() and c != "\\" else " " for c in value)[:150]

    message = (
        "Allow Codex to read and operate this window for this session?\n\n"
        f"Application: {label(app)} (PID {pid})\nWindow: {label(title)}\n\n"
        "This allows reading text, activating controls and entering text."
    )
    return ask(dialog, message)


def ask(dialog, message):
    result = subprocess.run(
        [dialog, "--question", "--no-markup", "--default-cancel", "--timeout=60",
         "--title=Codex Desktop access", "--text=" + message],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, timeout=65, check=False,
    )
    return result.returncode == 0


def children(node, limit):
    for i in range(min(node.get_child_count(), limit)):
        try:
            child = node.get_child_at_index(i)
        except GLib.Error:
            continue
        if child is not None:
            yield child


def visible(state):
    return (state.contains(Atspi.StateType.VISIBLE)
            and state.contains(Atspi.StateType.SHOWING)
            and not state.contains(Atspi.StateType.DEFUNCT))


def sensitive(node):
    if node.get_role() == Atspi.Role.PASSWORD_TEXT:
        return True
    attrs = node.get_attributes() or {}
    return any(re.search(r"password|one-time-code|cc-number|cc-csc", str(attrs.get(k, "")), re.I)
               for k in ("text-input-type", "input-type", "type", "autocomplete"))


STATES = "showing visible enabled editable focused focusable selected checked checkable expanded".split()


class Desktop:
    def __init__(self, root, consent, list_consent):
        self.root = root
        self.list_consent = list_consent
        self.can_list = None
        self.consent = consent
        self.next_id = itertools.count(secrets.randbelow(1 << 30) + 1)
        self.windows = {}
        self.allowed = set()
        self.denied = set()
        self.targets = {}

    def inventory(self):
        previous = {key: wid for wid, key in self.windows.items()}
        current, result = {}, []
        self.root.clear_cache()
        for app in children(self.root, 256):
            try:
                app.clear_cache()
                name, pid = app.get_name() or "Unknown", app.get_process_id()
                for window in children(app, 128):
                    window.clear_cache()
                    states = window.get_state_set()
                    if not visible(states):
                        continue
                    title = window.get_name() or ""
                    key = (app, window, name, title, pid)
                    wid = previous[key] if key in previous else next(self.next_id)
                    current[wid] = key
                    result.append(dict(id=wid, app=name, title=title, x=0, y=0,
                                       width=0, height=0, focused=states.contains(Atspi.StateType.ACTIVE),
                                       modal=states.contains(Atspi.StateType.MODAL)))
            except GLib.Error:
                continue  # An application can close during enumeration.
        self.windows = current
        self.allowed.intersection_update(current)
        self.denied.intersection_update(current)
        self.targets = {k: v for k, v in self.targets.items() if k in current}
        return result

    def snapshot(self, wid, root):
        targets = {}
        deadline = time.monotonic() + 8

        def visit(node, depth):
            if depth > 32 or len(targets) >= 1000 or time.monotonic() > deadline:
                return None
            node.clear_cache()
            state = node.get_state_set()
            if not visible(state) or sensitive(node):
                return None
            role = node.get_role_name()
            name = (node.get_name() or "")[:512]
            ref = f"atspi:{next(self.next_id)}"
            states = [s for s in STATES if state.contains(getattr(Atspi.StateType, s.upper()))]
            out = dict(id=ref, role=role, name=name, states=states, children=[])
            interfaces = node.get_interfaces()
            if "Text" in interfaces:
                out["value"] = Atspi.Text.get_text(node, 0, min(1024, node.get_character_count()))
            if "Action" in interfaces:
                out["actions"] = [node.get_action_name(i) for i in range(min(20, node.get_n_actions()))]
            targets[ref] = (node, role, name)
            for child in children(node, 512):
                if len(targets) >= 1000 or time.monotonic() > deadline:
                    break
                try:
                    item = visit(child, depth + 1)
                except GLib.Error:
                    continue  # Controls can disappear during traversal.
                if item is not None:
                    out["children"].append(item)
            return out

        self.targets.pop(wid, None)
        tree = visit(root, 0)
        if not tree:
            raise Unavailable("Window is unavailable or protected")
        self.targets[wid] = targets
        return tree

    def act(self, command, data, wid, root):
        target = self.targets.pop(wid, {}).get(data.get("element_id"))
        if wid not in self.allowed or not target:
            raise Unavailable("Refresh getAXState() and specify an element in this window")
        node, role, name = target
        parent = node
        for _ in range(34):
            if parent is None:
                break
            parent.clear_cache()
            if not visible(parent.get_state_set()) or sensitive(parent):
                raise Unavailable("Hidden, stale or protected element")
            if parent == root:
                break
            parent = parent.get_parent()
        state = node.get_state_set()
        if (parent != root or role != node.get_role_name() or name != (node.get_name() or "")[:512]
                or not state.contains(Atspi.StateType.ENABLED)):
            raise Unavailable("Element changed or disabled. Refresh getAXState()")
        if command == "click":
            if (data.get("mouse_button", "left") not in ("l", "left") or data.get("click_count", 1) != 1
                    or any(k in data for k in ("key", "duration", "x", "y"))):
                raise Unavailable("Only single left clicks on AX elements are supported")
            if "Action" in node.get_interfaces():
                for i in range(min(node.get_n_actions(), 20)):
                    if node.get_action_name(i).lower() in ("click", "press", "activate", "toggle", "dodefault"):
                        if node.do_action(i):
                            return
                        break
        elif command == "type_text":
            text = data.get("text")
            if (isinstance(text, str) and "\0" not in text and state.contains(Atspi.StateType.EDITABLE)
                    and {"Text", "EditableText"}.issubset(node.get_interfaces())):
                position = node.get_caret_offset()
                if position >= 0 and node.insert_text(position, text, len(text.encode())):
                    return
        raise Unavailable("AT-SPI target does not support this action")

    def request(self, command, data):
        if command not in ("list_apps", "list_windows", "get_window_state", "click", "type_text"):
            raise Unavailable(f"Unsupported Wayland AT-SPI command: {command}")
        if self.can_list is None:
            self.can_list = False
            self.can_list = self.list_consent()
        if not self.can_list:
            raise Unavailable("User denied access to window names")
        windows = self.inventory()
        if command == "list_windows":
            return windows
        if command == "list_apps":
            apps = {}
            for window in windows:
                name = window["app"]
                apps.setdefault(name, dict(id=name, name=name, windows=[]))["windows"].append(window)
            return list(apps.values())
        wid = data.get("window", {}).get("id")
        if wid not in self.windows:
            raise Unavailable("Window missing or changed. Refresh listWindows()")
        _, root, app, title, pid = self.windows[wid]
        if command != "get_window_state":
            return self.act(command, data, wid, root)
        if wid not in self.allowed:
            if wid in self.denied or not self.consent(app, title, pid):
                self.denied.add(wid)
                raise Unavailable("User denied window access")
            windows = self.inventory()
            if wid not in self.windows:
                raise Unavailable("Window changed while awaiting user consent")
            self.allowed.add(wid)
        return dict(window=next(w for w in windows if w["id"] == wid),
                    ax_tree=self.snapshot(wid, root), ax_tree_source="at_spi", screenshots=[])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--zenity", required=True)
    parser.add_argument("--mouse-size-px", type=int)
    parser.add_argument("mode", choices=["server"])
    args = parser.parse_args()
    Atspi.set_timeout(1000, 2000)
    Atspi.init()
    root = Atspi.get_desktop(0)
    if root is None:
        sys.exit("Desktop accessibility bus unavailable. Check AT-SPI support in this session.")
    desktop = Desktop(
        root, lambda *a: confirm(args.zenity, *a),
        lambda: ask(args.zenity, "Allow Codex to list application names and window titles for this session? "
                   "Reading or controlling a window requires separate approval."),
    )
    for line in sys.stdin:
        rid = 0
        try:
            request = json.loads(line)
            rid = request["id"]
            output = desktop.request(request["command"], request.get("input", {}))
            response = dict(id=rid, ok=True, output=output)
        except Unavailable as error:
            response = dict(id=rid, ok=False, error=str(error))
        except Exception as error:
            response = dict(id=rid, ok=False, error=f"AT-SPI error: {type(error).__name__}")
        print(json.dumps(response), flush=True)


if __name__ == "__main__":
    main()
