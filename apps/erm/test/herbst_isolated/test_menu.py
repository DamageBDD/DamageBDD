"""Exercise the real HLWM bindings, menu launcher and MRU snapshot boundary."""
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


ASSETS = Path(__file__).resolve().parents[2] / "priv/herbstluftwm"
BIN = ASSETS / "bin"
loader = SourceFileLoader("erm_menu_index", str(BIN / "window-index"))
index = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(index)


class MenuTests(unittest.TestCase):
    def test_provider_paths_from_user_configuration_reach_wm_children(self):
        script = r'''
            source "$1/lib/common.sh"
            hc() { local IFS=$'\t'; printf '%s\n' "$*"; }
            PASSWORD_STORE_DIR="/home/user/private store"
            CM_DIR="/run/user/1000/clipboard"
            XDG_DATA_DIRS="/usr/local/share:/usr/share"
            sync_wm_environment
        '''
        result = subprocess.run(["bash", "-c", script, "menu-test", ASSETS],
                                capture_output=True, text=True, check=True)
        rows = result.stdout.splitlines()
        self.assertIn("setenv\tPASSWORD_STORE_DIR\t/home/user/private store", rows)
        self.assertIn("setenv\tCM_DIR\t/run/user/1000/clipboard", rows)
        self.assertIn("setenv\tXDG_DATA_DIRS\t/usr/local/share:/usr/share", rows)

    def test_bindings_without_external_launchers_and_touch_overrides(self):
        script = r'''
            hc() { local IFS=$'\t'; printf '%s\n' "$*"; }
            exists() { [[ $1 == xclip || $1 == xdotool ]]; }
            Mod=Mod4
            HLWM_BIN="$1/bin"
            source "$1/conf.d/40-tags.sh"
            source "$1/conf.d/50-keybindings.sh"
            source "$1/conf.d/60-rules.sh"
        '''
        for touch in ("0", "1"):
            with self.subTest(touch=touch):
                result = subprocess.run(["bash", "-c", script, "menu-test", ASSETS],
                                        env=dict(os.environ, TOUCH_MODE=touch),
                                        capture_output=True, text=True, check=True)
                rows = [row.split("\t") for row in result.stdout.splitlines()]
                self.assertIn(["setenv", "ERM_MENU_TOUCH", touch], rows)
                self.assertIn(["rule", "class=erm_menu", "floating=on", "floatplacement=center", "focus=on"], rows)
                keys = {"Mod4-Delete": ["erm-menu", "apps"], "XF86HomePage": ["erm-menu", "apps"],
                        "Mod4-Shift-p": ["erm-menu", "passmenu"], "Mod4-Control-v": ["erm-menu", "clipmenu"],
                        "Mod4-Shift-v": ["paste-clipboard.sh"], "Mod4-Escape": ["window-index", "menu"],
                        "Mod4-Control-Escape": ["window-index", "menu", "--browser-only"]}
                if touch == "1":
                    keys["XF86Launch5"] = ["erm-menu", "apps"]
                for key, (tool, *args) in keys.items():
                    self.assertEqual([row[2:] for row in rows if row[:2] == ["keybind", key]],
                                     [["spawn", str(BIN / tool), *args]])

    def test_source_and_staged_launcher_keep_stdin_with_spaces_in_paths(self):
        with tempfile.TemporaryDirectory(prefix="erm menu ") as tmp:
            root = Path(tmp)
            tools = root / "bin"
            tools.mkdir()
            probe = '#!/bin/sh\nprintf "%s\\n" "$@"\ncat\n'
            for name in ("erl", "erm-desktop"):
                (tools / name).write_text(probe)
                (tools / name).chmod(0o755)
            env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"])
            env.pop("ERM_DESKTOP_RELEASE", None)
            ebin = root / "_build/default/lib/erm/ebin"
            ebin.mkdir(parents=True)
            (ebin / "erm_menu.beam").touch()
            for directory in (root / "apps/erm/priv/herbstluftwm/bin",
                              root / "lib/erm-0.1.0/priv/herbstluftwm/bin", tools):
                directory.mkdir(exist_ok=True, parents=True)
                launcher = shutil.copy2(BIN / "erm-menu", directory)
                result = subprocess.run([launcher, "index"], input="one\ntwo\n", env=env,
                                        capture_output=True, text=True, check=True)
                args = result.stdout.splitlines()
                if "apps" in directory.parts:
                    self.assertEqual(args[args.index("-pa"):],
                                     ["-pa", str(ebin), "-s", "erm_menu", "main", "-extra", "index", "one", "two"])
                else:
                    self.assertEqual(args, ["menu", "index", "one", "two"])
                self.assertEqual(subprocess.run([launcher, "-eval"], env=env).returncode, 64)

    def test_picker_preserves_mru_while_focused(self):
        attrs = ["0x3", "Firefox", "", "web", "Title", "false",
                 "erm_menu", "", "web", "Picker", "false"]
        with patch.object(index, "hc", return_value="clients.0x1\nclients.0x3"), \
                patch.object(index, "batch_attrs", return_value=attrs):
            state = index.snapshot({"current": "0x1", "windows": [{"id": "0x1", "rank": 7}]})
        self.assertEqual(state["current"], "0x1")
        self.assertEqual([(w["id"], w["rank"]) for w in state["windows"]], [("0x1", 7)])

    def test_index_is_bound_to_original_snapshot_even_with_identical_labels(self):
        state = {"windows": [{"id": wid, "class": "Kitty", "title": "Project", "tag": "1"}
                             for wid in ("0x1", "0x2")]}
        with patch.object(index, "runtime_dir"), patch.object(index, "get_windows", return_value=state), \
                patch.object(index, "browser_sessions", return_value=[]), patch.object(index, "hc") as hc, \
                patch.object(index.subprocess, "run") as run:
            for code, output in ((1, "1"), (0, "-1"), (0, "2"), (0, "1\n2"), (0, "file")):
                run.return_value = SimpleNamespace(returncode=code, stdout=output)
                index.menu(SimpleNamespace(browser_only=False))
                hc.assert_not_called()
            run.return_value = SimpleNamespace(returncode=0, stdout="1\n")
            index.menu(SimpleNamespace(browser_only=False))
            self.assertEqual(run.call_args.args[0], [BIN / "erm-menu", "windows"])
            hc.assert_called_once_with("jumpto", "0x2")

    def test_tab_search_metadata_and_post_selection_revalidation(self):
        tab = {"id": 3, "window_id": 8, "title": "Tab", "url": "https://example.org",
               "text": "search\nkeyword\x00"}
        sessions = [{"session": "abcdefgh", "tabs": [tab]}]
        with patch.object(index, "runtime_dir"), patch.object(index, "get_windows", return_value={}), \
                patch.object(index, "browser_sessions", side_effect=[sessions, []]), \
                patch.object(index.subprocess, "run", return_value=SimpleNamespace(returncode=0, stdout="0")) as run, \
                patch.object(index, "atomic_json") as write:
            with self.assertRaisesRegex(RuntimeError, "tab has closed"):
                index.menu(SimpleNamespace(browser_only=True))
            self.assertEqual(run.call_args.args[0], [BIN / "erm-menu", "tabs"])
            self.assertIn("\x00meta\x1fsearch keyword \n", run.call_args.kwargs["input"])
            write.assert_not_called()


if __name__ == "__main__":
    unittest.main()
