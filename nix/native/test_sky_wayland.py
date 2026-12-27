"""Tests use a fake accessibility tree and never connect to the desktop."""

import unittest
from unittest.mock import Mock, patch

import sky_wayland as sky


def element(name, *kids):
    node = Mock()
    node.get_role_name.return_value = "button"
    node.get_name.return_value = name
    node.get_attributes.return_value = {}
    node.get_interfaces.return_value = ["Action"]
    node.get_n_actions.return_value = 1
    node.get_action_name.return_value = "click"
    node.get_child_count.return_value = len(kids)
    node.get_child_at_index.side_effect = kids.__getitem__
    node.get_state_set.return_value.contains.side_effect = (
        sky.Atspi.StateType.VISIBLE, sky.Atspi.StateType.SHOWING,
        sky.Atspi.StateType.ENABLED, sky.Atspi.StateType.EDITABLE
    ).__contains__
    for child in kids:
        child.get_parent.return_value = node
    return node


class DesktopTests(unittest.TestCase):
    def setUp(self):
        self.button = element("Click")
        self.secret = element("Secret")
        self.secret.get_role.return_value = sky.Atspi.Role.PASSWORD_TEXT
        self.window = element("Window", self.button, self.secret)
        app = element("App", self.window)
        app.get_process_id.return_value = 123
        self.consent = Mock(return_value=True)
        self.desktop = sky.Desktop(element("Desktop", app), self.consent, lambda: True)
        self.request = self.desktop.request
        self.data = {"window": self.request("list_windows", {})[0]}

    def observe(self):
        tree = self.request("get_window_state", self.data)["ax_tree"]
        self.assertEqual(["Click"], [item["name"] for item in tree["children"]])
        self.data["element_id"] = tree["children"][0]["id"]

    def test_inventory_denied(self):
        root, permission = Mock(), Mock(return_value=False)
        desktop = sky.Desktop(root, self.consent, permission)
        for command in ("list_windows", "list_apps", "get_window_state"):
            with self.assertRaisesRegex(sky.Unavailable, "denied"):
                desktop.request(command, {})
        permission.assert_called_once()
        root.clear_cache.assert_not_called()
        self.consent.assert_not_called()

    def test_consent_denied(self):
        self.consent.return_value = False
        with self.assertRaises(sky.Unavailable):
            self.observe()
        with self.assertRaises(sky.Unavailable):
            self.observe()
        self.consent.assert_called_once()
        self.window.get_child_count.assert_not_called()

    def test_window_and_snapshot_scoped_click(self):
        self.observe()
        self.secret.get_name.assert_not_called()
        self.request("click", self.data)
        self.button.do_action.assert_called_once_with(0)
        with self.assertRaises(sky.Unavailable):
            self.request("click", self.data)
        self.observe()
        self.consent.assert_called_once_with("App", "Window", 123)
        self.window.get_name.return_value = "Changed"
        with self.assertRaises(sky.Unavailable):
            self.request("click", self.data)

    def test_hidden_control(self):
        self.observe()
        self.button.get_state_set.return_value.contains.side_effect = (
            sky.Atspi.StateType.VISIBLE, sky.Atspi.StateType.ENABLED
        ).__contains__
        with self.assertRaises(sky.Unavailable):
            self.request("click", self.data)
        self.button.do_action.assert_not_called()
        self.assertEqual([], self.request("get_window_state", self.data)["ax_tree"]["children"])

    def test_unavailable_sibling(self):
        self.secret.clear_cache.side_effect = sky.GLib.Error("stale control")
        self.observe()
        self.secret.get_name.assert_not_called()

    def test_type_text(self):
        self.button.get_interfaces.return_value = ["Text", "EditableText"]
        self.button.get_character_count.return_value = 0
        self.button.get_caret_offset.return_value = 0
        with patch.object(sky.Atspi.Text, "get_text", return_value=""):
            self.observe()
        self.request("type_text", dict(self.data, text="я"))
        self.button.insert_text.assert_called_once_with(0, "я", 2)

    def test_protected_or_detached(self):
        self.observe()
        self.button.get_attributes.return_value = {"text-input-type": "password"}
        with self.assertRaises(sky.Unavailable):
            self.request("click", self.data)
        self.button.get_attributes.return_value = {}
        self.observe()
        self.button.get_parent.return_value = None
        with self.assertRaises(sky.Unavailable):
            self.request("click", self.data)
        self.button.do_action.assert_not_called()


if __name__ == "__main__":
    unittest.main()
