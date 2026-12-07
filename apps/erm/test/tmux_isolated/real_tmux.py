"""Portable real-server smoke test, with an explicit sandbox/socket skip."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile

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

        def initialize():
            call = "tmux_py:initialize(" + term(options) + ")"
            subprocess.run([os.environ.get("ERL", shutil.which("erl")), "-noshell", "-pa",
                            os.environ["TMUX_ISOLATED_EBIN"], "-pa", os.environ["ERM_TEST_YAMERL_EBIN"],
                            "-eval", "application:ensure_all_started(yamerl), {ok,_}=" + call + ", halt()."],
                           env=env, check=True, capture_output=True, timeout=30)

        def windows(endpoint, session):
            result = subprocess.run([binary, "-S", endpoint, "list-windows", "-t", "=" + session,
                                     "-F", "#{window_id}\t#{window_name}"], env=env,
                                    check=True, capture_output=True, text=True, timeout=10)
            return result.stdout.splitlines()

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
                # Surface parser errors from the bundled common/config files.
                subprocess.run([binary, "-S", endpoint, "source-file", str(bundle / (side + ".conf"))],
                               env=env, check=True, capture_output=True, text=True, timeout=10)
                for option, expected in [("prefix", prefix), ("status-position", position)]:
                    result = subprocess.run([binary, "-S", endpoint, "show-options", "-gv", option],
                                            env=env, check=True, capture_output=True, text=True, timeout=10)
                    assert result.stdout.strip() == expected, (side, option, result.stdout)
            print("PASS real tmux: bundled configs parse and preserve distinct inner/outer controls.")
        finally:
            for endpoint in endpoints:
                subprocess.run([binary, "-S", endpoint, "kill-server"], env=env,
                               capture_output=True, timeout=10)


if __name__ == "__main__":
    main()
