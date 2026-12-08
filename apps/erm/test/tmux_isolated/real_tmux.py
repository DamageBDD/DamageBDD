"""Portable real-server smoke test, with an explicit sandbox/socket skip."""
import os
import json
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time

from workspace_tests import term


def main():
    binary = os.environ.get("ERM_TEST_TMUX") or shutil.which("tmux")
    if not binary:
        print("SKIP real tmux: executable unavailable (set ERM_TEST_TMUX).")
        return
    try:
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        probe.close()
    except OSError as error:
        print("SKIP real tmux: AF_UNIX socket creation denied: " + str(error))
        return
    with tempfile.TemporaryDirectory(prefix="erm-real-tmux-") as directory:
        root = Path(directory)
        home = root / "home"
        (home / ".tmux").mkdir(parents=True)
        for name, prefix in [("inner", "C-w"), ("outer", "C-q")]:
            (home / ".tmux" / (name + ".conf")).write_text("set -g prefix " + prefix + "\n")
        yaml = root / "workspaces.yml"
        yaml.write_text("windows:\n  main:\n    windows:\n      code:\n"
                        "        windows:\n          shell:\n            shell_command: 'sleep 120'\n")
        options = dict(tmux_path=binary, windows_config=str(yaml), tmpdir=str(root), min_windows=2)
        env = dict(os.environ, HOME=str(home), ERL_CRASH_DUMP=str(root / "erl_crash.dump"))
        env.pop("TMUX", None)
        env.pop("TMUX_PANE", None)
        endpoints = [str(root / ("tmux_" + name + "_socket")) for name in ["inner", "outer"]]

        def initialize(console=False):
            call = "tmux_py:initialize(" + term(options) + ")"
            extra = ', {ok,#{phase:=ready}}=tmux_py:ensure_console(P,' + term(options) + ')' if console else ''
            subprocess.run([os.environ.get("ERL", shutil.which("erl")), "-noshell", "-pa",
                            os.environ["TMUX_ISOLATED_EBIN"], "-pa", os.environ["ERM_TEST_YAMERL_EBIN"],
                            "-eval", "application:ensure_all_started(yamerl), {ok,P}=" + call + extra + ", halt()."],
                           env=env, check=True, capture_output=True, timeout=30)

        def windows(endpoint, session):
            result = subprocess.run([binary, "-S", endpoint, "list-windows", "-t", "=" + session,
                                     "-F", "#{window_id}\t#{window_name}"], env=env,
                                    check=True, capture_output=True, text=True, timeout=10)
            return result.stdout.splitlines()

        def tmux_value(endpoint, *args):
            return subprocess.run([binary, "-S", endpoint, *args], env=env,
                                  check=True, capture_output=True, text=True, timeout=10).stdout.strip()

        try:
            initialize()
            before = [windows(endpoint, session) for endpoint, session in zip(endpoints, ["code", "main"])]
            assert [len(items) for items in before] == [2, 2], before
            initialize()
            after = [windows(endpoint, session) for endpoint, session in zip(endpoints, ["code", "main"])]
            assert before == after, (before, after)
            for endpoint, prefix in zip(endpoints, ["C-w", "C-q"]):
                result = subprocess.run([binary, "-S", endpoint, "show-options", "-gv", "prefix"],
                                        env=env, check=True, capture_output=True, text=True, timeout=10)
                assert result.stdout.strip() == prefix, result.stdout
            print("PASS real tmux: user configs, nested sessions and unchanged window IDs.")
            launcher = root / "ERM user's release" / "erm-user"
            launcher.parent.mkdir()
            arguments = root / "console-arguments.json"
            launcher.write_text("#!/usr/bin/env python3\nimport json, pathlib, sys, time\n"
                                "pathlib.Path(" + repr(str(arguments)) + ").write_text(json.dumps(sys.argv[1:]))\n"
                                "time.sleep(120)\n")
            launcher.chmod(0o755)
            options.update(console_enabled=True, console_launcher=str(launcher))
            initialize(console=True)
            console_windows = windows(endpoints[1], "main")
            assert console_windows[:-1] == after[1], (console_windows, after)
            assert console_windows[-1].endswith("\term"), console_windows
            initialize(console=True)
            assert windows(endpoints[1], "main") == console_windows
            for attempt in range(100):
                if arguments.exists():
                    break
                time.sleep(0.02)
            assert json.loads(arguments.read_text()) == ["shell", "--reconnect"]
            pane_output = subprocess.run(
                [binary, "-S", endpoints[1], "list-panes", "-s", "-t", "=main:", "-F",
                 "#{pane_id}\t#{@erm_console}"],
                env=env, check=True, capture_output=True, text=True, timeout=10).stdout
            tagged = [line.split("\t") for line in pane_output.splitlines()
                      if line.endswith("\term-user-shell-v1")]
            assert len(tagged) == 1, tagged
            retained = subprocess.run(
                [binary, "-S", endpoints[1], "show-options", "-p", "-v", "-t", tagged[0][0], "remain-on-exit"],
                env=env, check=True, capture_output=True, text=True, timeout=10).stdout.strip()
            assert retained == "on", retained
            print("PASS real tmux: one tagged console pane preserves YAML and exact launcher argv.")
            # A fresh server is needed to exercise -f fallback selection; tmux
            # intentionally does not reload server config when a client attaches.
            for name in ["inner", "outer"]:
                (home / ".tmux" / (name + ".conf")).unlink()
            bundled_root = root / "bundled"
            bundled_root.mkdir()
            bundle = Path(__file__).resolve().parents[2] / "priv/tmux"
            options.update(tmpdir=str(bundled_root), bundled_config_dir=str(bundle))
            bundled_endpoints = [str(bundled_root / ("tmux_" + name + "_socket"))
                                 for name in ["inner", "outer"]]
            endpoints.extend(bundled_endpoints)
            initialize()
            for endpoint, side, prefix, position in zip(
                    bundled_endpoints, ["inner", "outer"], ["C-a", "C-b"], ["bottom", "top"]):
                # Inspect initial loading before source-file can hide a startup
                # regression. These controls and colours come from common.conf.
                for option, expected in [("prefix", prefix), ("status-position", position),
                                         ("default-terminal", "tmux-256color"),
                                         ("@erm_config_file", str(bundle / (side + ".conf")))]:
                    actual = tmux_value(endpoint, "show-options", "-gv", option)
                    assert actual == expected, (side, option, actual)
                status_style = tmux_value(endpoint, "show-options", "-gv", "status-style")
                assert "bg=colour235" in status_style and "fg=colour136" in status_style, status_style
                window_style = tmux_value(endpoint, "show-window-options", "-gv", "window-status-format")
                current_style = tmux_value(endpoint, "show-window-options", "-gv", "window-status-current-format")
                assert "bg=colour234" in window_style and "#I #W" in window_style, window_style
                assert "bg=colour39" in current_style and "bold" in current_style, current_style
                chooser = tmux_value(endpoint, "list-keys", "-T", "prefix", "w")
                assert "choose-tree -w" in chooser and "percol" not in chooser, chooser
                session = "code" if side == "inner" else "main"
                status = tmux_value(endpoint, "show-options", "-v", "-t", "=" + session + ":", "status-left")
                assert "fg=black,bg=green,bold" in status and "#S" in status, status
                # Surface parser errors from the bundled common/config files.
                subprocess.run([binary, "-S", endpoint, "source-file", str(bundle / (side + ".conf"))],
                               env=env, check=True, capture_output=True, text=True, timeout=10)
                for option, expected in [("prefix", prefix), ("status-position", position)]:
                    result = subprocess.run([binary, "-S", endpoint, "show-options", "-gv", option],
                                            env=env, check=True, capture_output=True, text=True, timeout=10)
                    assert result.stdout.strip() == expected, (side, option, result.stdout)
            # The existence of two servers alone does not prove live nesting.
            # The native attach command in the outer code pane must register a
            # client on the inner code session. A missing pane TERM entry used
            # to make that command exit while outer padding shells survived.
            deadline = time.monotonic() + 5
            while True:
                clients = tmux_value(bundled_endpoints[0], "list-clients", "-F", "#{client_session}")
                if "code" in clients.splitlines():
                    break
                assert time.monotonic() < deadline, "outer pane never attached to inner code session"
                time.sleep(0.02)
            print("PASS real tmux: bundled themes, native chooser and live inner attachment.")
        finally:
            for endpoint in endpoints:
                subprocess.run([binary, "-S", endpoint, "kill-server"], env=env,
                               capture_output=True, timeout=10)


if __name__ == "__main__":
    main()
