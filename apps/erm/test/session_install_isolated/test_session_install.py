#!/usr/bin/env python3
"""Exercise installed login hooks with private command fixtures, never systemd."""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
PACKAGE = APP / "packaging/userspace"
sys.dont_write_bytecode = True

COMMAND = r'''#!PYTHON
import json, os, sys
from pathlib import Path
root = Path(os.environ["ERM_SESSION_TEST_ROOT"])
name, args = Path(sys.argv[0]).name, sys.argv[1:]
with (root / "events").open("a") as log:
    log.write(json.dumps(dict(command=name, args=args)) + "\n")
if name == "xdpyinfo":
    allowed = json.loads((root / "probe.json").read_text())
    sys.exit(0 if [os.environ.get("DISPLAY"), os.environ.get("XAUTHORITY")] == allowed else 1)
if name == "herbstclient":
    if args == ["getenv", "ERM_PANEL_CONFIG_POLICY"]:
        policy = root / "panel-policy"
        if not policy.exists(): sys.exit(1)
        print(policy.read_text())
        sys.exit(0)
    print((root / "ready-token").read_text())
    sys.exit(0)
if name == "loginctl":
    if args[0] == "show-user":
        print("c7")
    else:
        for key, value in json.loads((root / "login.json").read_text()).items():
            print(f"{key}={value}")
    sys.exit(0)
if name == "dbus-update-activation-environment":
    sys.exit(0)
assert name == "systemctl", name
assert args.pop(0) == "--user"
command = args.pop(0)
statefile = root / "manager.json"
state = json.loads(statefile.read_text())
if command == "--no-pager":
    assert args == ["status", "erm-user.service"]
    sys.exit(0 if state["active"] else 3)
elif command == "show-environment":
    for key, value in state["environment"].items():
        # Match systemctl's dollar-single-quote form for whitespace values.
        if " " in value: value = "$'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"
        print(f"{key}={value}")
elif command == "is-active":
    sys.exit(0 if state["active"] else 3)
elif command in ("stop", "start"):
    assert args == ["erm-user.service"], args
    state["active"] = command == "start"
elif command == "import-environment":
    for key in args:
        assert key in os.environ, key
        state["environment"][key] = os.environ[key]
elif command == "unset-environment":
    for key in args: state["environment"].pop(key, None)
else:
    raise AssertionError(command)
statefile.write_text(json.dumps(state))
'''


class InstalledSessionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm session install ")
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.home = self.root / "home"
        self.runtime = self.root / "runtime"
        for path in (self.bin, self.home, self.runtime):
            path.mkdir(mode=0o700)
        self.auth = self.home / ".Xauthority"
        self.auth.write_bytes(b"fixture authority")
        self.auth.chmod(0o600)
        os.mknod(self.runtime / "bus", stat.S_IFSOCK | 0o600)
        for name in ("erm-session", "erm-session-ready"):
            shutil.copyfile(PACKAGE / name, self.bin / name)
            (self.bin / name).chmod(0o755)
        for name in ("systemctl", "loginctl", "xdpyinfo", "herbstclient", "dbus-update-activation-environment"):
            path = self.bin / name
            path.write_text(COMMAND.replace("PYTHON", sys.executable, 1))
            path.chmod(0o755)
        self.clean_env = {k: v for k, v in os.environ.items()
                          if not k.startswith(("ERM_", "XDG_", "SSH_")) and k not in ("DISPLAY", "XAUTHORITY")}
        self.env = dict(self.clean_env, HOME=str(self.home), PATH=str(self.bin) + ":/usr/bin:/bin",
                        DISPLAY=":77", XAUTHORITY=str(self.auth), XDG_RUNTIME_DIR=str(self.runtime),
                        XDG_SESSION_ID="c7", XDG_SESSION_TYPE="x11", XDG_CURRENT_DESKTOP="Example",
                        ERM_SESSION_TEST_ROOT=str(self.root))
        (self.root / "probe.json").write_text(json.dumps([":77", str(self.auth)]))
        (self.root / "login.json").write_text(json.dumps(dict(User=str(os.getuid()), Remote="no",
                                                              Active="yes", Type="x11", Display=":77")))
        (self.root / "ready-token").write_text("current-token")
        self.manager({})

    def tearDown(self):
        self.tmp.cleanup()

    def manager(self, environment, active=False):
        (self.root / "manager.json").write_text(json.dumps(dict(environment=environment, active=active)))

    def state(self):
        return json.loads((self.root / "manager.json").read_text())

    def events(self):
        path = self.root / "events"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def run_script(self, script="erm-session", args=("start",), env=None):
        return subprocess.run([str(self.bin / script), *args], env=self.env if env is None else env,
                              capture_output=True, text=True, timeout=20)

    def check(self, **values):
        return self.run_script("erm-session-ready", (), {**self.env, **values})

    def owner(self):
        start = Path(f"/proc/{os.getpid()}/stat").read_text().rsplit(")", 1)[1].split()[19]
        return dict(ERM_SESSION_OWNER_PID=str(os.getpid()), ERM_SESSION_OWNER_START=start)

    def public_session(self, *args, env=None):
        # Mirror setup's PATH alias while keeping the XDG hook at bin/erm-session.
        commands = self.root / "usr/bin"
        commands.mkdir(parents=True, exist_ok=True)
        alias = commands / "erm-session"
        if not alias.is_symlink():
            alias.symlink_to(self.bin / "erm-session")
        values = dict(self.env if env is None else env)
        values["PATH"] = str(commands) + ":" + values["PATH"]
        return subprocess.run(["erm-session", *args], env=values, capture_output=True, text=True, timeout=10)

    def test_session_alias_is_independent_of_the_workbench_cli(self):
        self.assertIn("erm-session", self.public_session("--help").stdout)
        for args in [("ensure",), ("xsession",), ("tty", "--extra"), ("",)]:
            self.assertEqual(self.public_session(*args).returncode, 64)
        self.assertEqual(self.events(), [])
        self.assertEqual(self.public_session("status").returncode, 3)
        self.manager({}, active=True)
        self.assertEqual(self.public_session("status").returncode, 0)

    def test_interactive_start_validates_the_callers_desktop(self):
        result = self.public_session()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.state()["active"])
        self.assertIn("running", result.stdout)
        self.assertIn("ready", self.public_session("check").stdout)
        before = self.state()
        for changes in ({"DISPLAY": ""}, {"SSH_TTY": "/dev/pts/1"}, {"DISPLAY": ":78"}):
            blocked = self.public_session("start", env={**self.env, **changes})
            self.assertNotEqual(blocked.returncode, 0)
            self.assertNotIn("running", blocked.stdout)
            self.assertEqual(self.state(), before)
        (self.runtime / "bus").unlink()
        for action in ("check", "start"):
            blocked = self.public_session(action)
            self.assertNotEqual(blocked.returncode, 0)
            self.assertIn("session bus", blocked.stderr)
        self.assertEqual(self.state(), before)

    def test_resume_managed_service_uses_only_the_current_owner(self):
        env = dict(self.env, ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="current-token", **self.owner())
        managed = {k: env[k] for k in ("DISPLAY", "XAUTHORITY", "ERM_MANAGED_SESSION",
                                      "ERM_HLWM_SESSION_TOKEN", "ERM_SESSION_OWNER_PID", "ERM_SESSION_OWNER_START")}
        self.manager(managed)
        result = self.public_session("start", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state(), dict(environment=managed, active=True))
        self.assertEqual([e["args"][1] for e in self.events() if e["command"] == "systemctl"],
                         ["show-environment", "start", "is-active"])
        for key in ("DISPLAY", "XAUTHORITY", "ERM_HLWM_SESSION_TOKEN", "ERM_SESSION_OWNER_START"):
            other = {**managed, key: "different"}
            self.manager(other)
            blocked = self.public_session("start", env=env)
            self.assertNotEqual(blocked.returncode, 0)
            self.assertEqual(self.state(), dict(environment=other, active=False))

    def console_fixture(self):
        for name, body in (("tty", 'echo "${TEST_CONSOLE:-/dev/tty3}"'),
                           ("erm-desktop", 'echo "$* $ERM_SESSION_ID $XDG_VTNR" > "$ERM_SESSION_TEST_ROOT/desktop"')):
            path = self.bin / name
            path.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
            path.chmod(0o755)
        login = dict(User=str(os.getuid()), Remote="no", Active="yes", Type="tty", Class="user", VTNr="3")
        (self.root / "login.json").write_text(json.dumps(login))
        return dict(self.env, DISPLAY="", XDG_SESSION_TYPE="tty", ERM_SESSION_ID="stale"), login

    @unittest.skipIf(os.getuid() == 0, "Desktop startup requires a non-root user")
    def test_tty_launch_uses_the_verified_console_and_fixed_session(self):
        env, _ = self.console_fixture()
        result = self.public_session("tty", env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "desktop").read_text(), "session herbstluftwm 3\n")
        self.assertEqual(self.events()[0]["args"][:2], ["show-session", "self"])
        self.assertEqual(self.events()[-1]["args"],
                         ["--user", "is-active", "--quiet", "graphical-session.target", "erm-user.service"])

    def test_tty_launch_rejects_other_logins_and_active_desktops(self):
        env, login = self.console_fixture()
        for values in ({"DISPLAY": ":1"}, {"WAYLAND_DISPLAY": "wayland-0"}, {"SSH_CONNECTION": "remote"},
                       {"TEST_CONSOLE": "/dev/pts/3"}, {"TEST_CONSOLE": "/dev/tty64"}):
            self.assertNotEqual(self.public_session("tty", env={**env, **values}).returncode, 0)
        for values in ({"Remote": "yes"}, {"Active": "no"}, {"Type": "x11"}, {"Class": "greeter"},
                       {"User": "other"}, {"VTNr": "4"}):
            (self.root / "login.json").write_text(json.dumps({**login, **values}))
            self.assertNotEqual(self.public_session("tty", env=env).returncode, 0)
        (self.root / "login.json").write_text(json.dumps(login))
        self.manager({}, active=True)
        self.assertNotEqual(self.public_session("tty", env=env).returncode, 0)
        self.assertFalse((self.root / "desktop").exists())
        self.assertTrue(self.state()["active"])

    def test_login_imports_then_starts_without_owning_graphical_target(self):
        env = dict(self.env, ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="stale",
                   ERM_SESSION_ID="old", **self.owner())
        result = self.run_script(env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        state = self.state()
        self.assertTrue(state["active"])
        self.assertEqual(state["environment"]["DISPLAY"], ":77")
        self.assertEqual(state["environment"]["XAUTHORITY"], str(self.auth))
        self.assertEqual(state["environment"]["ERM_MANAGED_SESSION"], "0")
        for key in ("ERM_HLWM_SESSION_TOKEN", "ERM_SESSION_OWNER_PID", "ERM_SESSION_OWNER_START", "ERM_SESSION_ID"):
            self.assertEqual(state["environment"][key], "")
        actions = [e["args"][1] for e in self.events() if e["command"] == "systemctl"]
        self.assertLess(actions.index("stop"), actions.index("import-environment"))
        self.assertLess(actions.index("import-environment"), actions.index("start"))
        self.assertNotIn("graphical-session.target", json.dumps(self.events()))

    def test_generated_autostart_without_session_id_uses_logind_display_session(self):
        env = dict(self.env)
        env.pop("XDG_SESSION_ID")
        result = self.run_script(env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state()["environment"]["XDG_SESSION_ID"], "c7")
        self.assertTrue(any(e["command"] == "loginctl" and e["args"][0] == "show-user" for e in self.events()))

    def test_home_authority_fallback_is_exact(self):
        env = dict(self.env)
        env.pop("XAUTHORITY")
        result = self.run_script(env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state()["environment"]["XAUTHORITY"], str(self.auth))

    def test_boot_tty_ssh_remote_or_dead_display_cannot_start_unit(self):
        variants = ({"DISPLAY": ""}, {"DISPLAY": "localhost:10.0"}, {"DISPLAY": ":78"},
                    {"SSH_CONNECTION": "remote transport"})
        for variant in variants:
            with self.subTest(variant=variant):
                env = {**self.env, **variant}
                result = self.run_script(env=env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(self.state()["active"])
                self.assertFalse(any(e["command"] == "systemctl" for e in self.events()))
                self.assertNotEqual(self.run_script("erm-session-ready", (), env).returncode, 0)

    def test_logind_must_match_local_active_graphical_user_and_display(self):
        original = json.loads((self.root / "login.json").read_text())
        for change in (dict(Remote="yes"), dict(Active="no"), dict(Type="tty"),
                       dict(User=str(os.getuid() + 1)), dict(Display=":88")):
            with self.subTest(change=change):
                (self.root / "login.json").write_text(json.dumps({**original, **change}))
                self.assertEqual(self.run_script().returncode, 0)
                self.assertFalse(self.state()["active"])
                self.assertFalse(any(e["command"] == "systemctl" for e in self.events()))

    def test_public_symlinked_authority_or_runtime_is_rejected(self):
        self.auth.chmod(0o644)
        self.assertNotEqual(self.check().returncode, 0)
        self.auth.chmod(0o600)
        link = self.home / "linked-auth"
        link.symlink_to(self.auth)
        self.assertNotEqual(self.check(XAUTHORITY=str(link)).returncode, 0)
        self.runtime.chmod(0o755)
        self.assertNotEqual(self.check().returncode, 0)
        self.runtime.chmod(0o700)
        runtime_link = self.root / "runtime-link"
        runtime_link.symlink_to(self.runtime)
        self.assertNotEqual(self.check(XDG_RUNTIME_DIR=str(runtime_link)).returncode, 0)

    def test_live_managed_owner_is_never_replaced_by_desktop_import(self):
        environment = dict(DISPLAY=":88", XAUTHORITY="/another/authority", ERM_MANAGED_SESSION="1",
                           ERM_HLWM_SESSION_TOKEN="another-token", **self.owner())
        self.manager(environment, active=True)
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state(), dict(environment=environment, active=True))
        self.assertEqual([e["args"][1] for e in self.events() if e["command"] == "systemctl"], ["show-environment"])

    def test_stale_owner_identity_can_be_replaced_after_new_login_validation(self):
        self.manager(dict(ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="old",
                          ERM_SESSION_OWNER_PID=str(os.getpid()), ERM_SESSION_OWNER_START="0"), active=True)
        self.assertEqual(self.run_script().returncode, 0)
        self.assertTrue(self.state()["active"])
        self.assertEqual(self.state()["environment"]["ERM_MANAGED_SESSION"], "0")

    def test_ready_managed_unit_requires_current_owner_and_nonce(self):
        env = dict(self.env, ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="current-token", **self.owner())
        self.assertEqual(self.run_script("erm-session-ready", (), env).returncode, 0)
        for update in (dict(ERM_SESSION_OWNER_START="0"), dict(ERM_SESSION_OWNER_PID="99999999"),
                       dict(ERM_HLWM_SESSION_TOKEN="old"), dict(ERM_HLWM_SESSION_TOKEN="")):
            self.assertNotEqual(self.run_script("erm-session-ready", (), {**env, **update}).returncode, 0)

    def test_readiness_failures_report_static_reasons_without_session_values(self):
        env = dict(self.env, ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="current-token", **self.owner())
        cases = [
            ({"DISPLAY": ""}, "display_missing_or_nonlocal"),
            ({"DISPLAY": ":78"}, "display_probe_failed"),
            ({"XAUTHORITY": str(self.root / "private-missing-authority")}, "authority_file_not_private_or_unavailable"),
            ({"XDG_RUNTIME_DIR": str(self.root / "private-missing-runtime")}, "runtime_directory_not_private_or_unavailable"),
            ({"ERM_SESSION_OWNER_START": "0"}, "session_owner_not_alive"),
            ({"ERM_HLWM_SESSION_TOKEN": "private-stale-token"}, "wm_readiness_token_mismatch"),
            ({"ERM_HLWM_SESSION_TOKEN": ""}, "wm_readiness_token_missing"),
        ]
        for update, reason in cases:
            with self.subTest(reason=reason):
                result = self.run_script("erm-session-ready", (), {**env, **update})
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stderr, f"ERM session readiness blocked: {reason}\n")
                self.assertNotIn(str(self.root), result.stderr)
                self.assertNotIn("private-stale-token", result.stderr)
        result = self.run_script("erm-session-ready", (), env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")

    def test_repeated_same_desktop_import_does_not_restart_erm(self):
        self.assertEqual(self.run_script().returncode, 0)
        (self.root / "events").unlink()
        self.assertEqual(self.run_script().returncode, 0)
        actions = [e["args"][1] for e in self.events() if e["command"] == "systemctl"]
        self.assertEqual(actions, ["show-environment", "is-active"])

    def test_service_and_desktop_entries_have_login_scoped_activation(self):
        unit = (PACKAGE / "erm-user.service").read_text()
        panel = (PACKAGE / "erm-panel.service").read_text()
        self.assertIn("Wants=erm-panel.service", unit)
        self.assertIn("PartOf=erm-user.service", panel)
        self.assertIn("After=erm-user.service", panel)
        self.assertIn("Requisite=erm-user.service", panel)
        self.assertIn("ExecCondition=/opt/erm-user/bin/erm-session-ready --panel", panel)
        self.assertIn("ExecStart=/opt/erm-user/bin/erm-desktop panel", panel)
        self.assertIn("ExecCondition=/opt/erm-user/bin/erm-session-ready", unit)
        self.assertIn("WantedBy=graphical-session.target", unit)
        self.assertNotIn("default.target", unit)
        entry = (PACKAGE / "erm-autostart.desktop").read_text()
        self.assertIn("Exec=/opt/erm-user/bin/erm-session start", entry)
        self.assertNotIn("X-systemd-skip", entry)
        self.assertIn("Name=ECAI Desktop runtime", entry)
        session = (PACKAGE / "erm-herbstluftwm.desktop").read_text()
        brand = "ECAI Desktop (herbstluftwm)"
        self.assertIn("Name=" + brand, session)
        self.assertIn("DesktopNames=ERM;herbstluftwm;", session)
        self.assertIn("Exec=/opt/erm-user/bin/erm-desktop xsession", session)
        for profile in ["greeter", "session-host"]:
            config = (PACKAGE.parent / "sysconfig" / (profile + ".config")).read_text()
            self.assertIn('{id,"herbstluftwm"}', config)
            self.assertIn('{label,"' + brand + '"}', config)

    def test_panel_service_requires_its_live_wm_and_enabled_policy(self):
        env = dict(self.env, ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="current-token", **self.owner())
        (self.root / "ready-token").write_text("current-token")
        for policy, ready in [(None, False), ("off", False), ("auto", True)]:
            with self.subTest(policy=policy):
                if policy is not None:
                    (self.root / "panel-policy").write_text(policy)
                self.assertEqual(self.run_script("erm-session-ready", ("--panel",), env).returncode == 0, ready)
        for mismatch in [dict(ERM_MANAGED_SESSION="0"), dict(ERM_HLWM_SESSION_TOKEN="old"),
                         dict(ERM_SESSION_OWNER_START="0"), dict(DISPLAY="")]:
            self.assertNotEqual(self.run_script("erm-session-ready", ("--panel",), {**env, **mismatch}).returncode, 0)

    def test_xsession_launch_adopts_display_without_tty_broker_or_xorg_executable(self):
        for part in ("releases/0.1.0", "erts-test/bin", "lib/erm-0.1.0/ebin"):
            (self.root / part).mkdir(parents=True)
        (self.root / "releases/start_erl.data").write_text("test 0.1.0")
        (self.root / "releases/0.1.0/desktop_clean.boot").touch()
        launcher = self.bin / "erm-desktop"
        shutil.copyfile(APP / "packaging/desktop/erm-desktop", launcher)
        launcher.chmod(0o755)
        erlexec = self.root / "erts-test/bin/erlexec"
        erlexec.write_text(f"#!{sys.executable}\nimport json,os,sys\nprint(json.dumps(dict(argv=sys.argv[1:],"
                           "home=os.environ['HOME'],desktop_home=os.environ['ERM_DM_DESKTOP_HOME'],"
                           "path=os.environ['PATH'],desktop_path=os.environ['ERM_SESSION_DESKTOP_PATH'],"
                           "display=os.environ['DISPLAY'],authority=os.environ['XAUTHORITY'],"
                           "session=os.environ['ERM_SESSION_ID'])))\n")
        erlexec.chmod(0o755)
        # The release preflight also checks that the bundled emulator is executable.
        beam = erlexec.with_name("beam.smp")
        beam.touch()
        beam.chmod(0o755)
        localbin = self.home / ".local/bin"
        localbin.mkdir(parents=True)
        for name in ("xdpyinfo", "loginctl"):
            shutil.copyfile(self.bin / name, localbin / name)
            (localbin / name).chmod(0o755)
        result = subprocess.run([str(launcher), "xsession"], env=self.env, text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["argv"][-4:], ["-run", "erm_desktop", "main", "xsession"])
        self.assertEqual(report["display"], ":77")
        self.assertEqual(report["authority"], str(self.auth))
        self.assertEqual(report["session"], "herbstluftwm")
        self.assertEqual(report["desktop_home"], str(self.home))
        expected_path = f"{self.home}/.local/bin:{self.home}/.bin:/usr/local/bin:/usr/bin:/bin"
        self.assertEqual(expected_path, report["path"])
        self.assertEqual(expected_path, report["desktop_path"])
        self.assertEqual(Path(report["home"]).parent, self.runtime / "erm-dm")
        self.assertTrue(self.auth.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
