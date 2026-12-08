"""Actual userspace preparation and private loopback distribution regressions."""
import json
import os
from pathlib import Path
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest


def erl_string(value):
    return json.dumps(str(value), ensure_ascii=True)


class BootstrapTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.erl = os.environ.get("ERL") or shutil.which("erl")
        cls.ebin = os.environ["ERM_BOOTSTRAP_EBIN"]
        cls.source = Path(os.environ["ERM_BOOTSTRAP_ROOT"])
        cls.config = cls.source / "config/erm-user.sys.config"
        if os.environ.get("ERM_TEST_EPMD"):
            cls.epmd = os.environ["ERM_TEST_EPMD"]
        else:
            result = subprocess.run([cls.erl, "-noshell", "-eval",
                'io:format("~s",[filename:join([code:root_dir(),'
                '"erts-"++erlang:system_info(version),"bin","epmd"])]),halt().'],
                capture_output=True, text=True, check=True, timeout=10)
            cls.epmd = result.stdout.strip()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="erm-user-bootstrap-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.home = self.root / "desktop"
        self.cookie_home = self.root / "cookie"
        self.runtime = self.root / "runtime"
        self.config_home = self.root / "config"
        for directory in [self.home, self.cookie_home, self.runtime, self.config_home]:
            directory.mkdir(mode=0o700)
        (self.config_home / "erm").mkdir(mode=0o700)
        self.user_config = self.config_home / "erm/user.config"
        self.env = dict(os.environ)
        for name in ["ERL_AFLAGS", "ERL_ZFLAGS", "ERL_LIBS", "MPV_IPC", "ERM_USER_CONFIG",
                     "ERM_USER_DESKTOP_PATH"]:
            self.env.pop(name, None)
        self.env.update(HOME=str(self.cookie_home), ERM_USER_COOKIE_HOME=str(self.cookie_home),
                        ERM_USER_DESKTOP_HOME=str(self.home), XDG_RUNTIME_DIR=str(self.runtime),
                        ERM_USER_RUNTIME_DIR=str(self.runtime / "erm-user"),
                        XDG_CONFIG_HOME=str(self.config_home), XDG_STATE_HOME=str(self.root / "state"),
                        XDG_CACHE_HOME=str(self.root / "cache"), ERL_FLAGS="+S 2:2 +A 2",
                        ERL_CRASH_DUMP=str(self.root / "erl_crash.dump"))

    def write_user(self, content):
        self.user_config.write_text(content)
        self.user_config.chmod(0o600)

    def no_gtk(self):
        self.write_user('[{erm,[{gtknode4,[{enabled,false}]}]}].\n')

    def command(self, expression, named=None):
        args = [self.erl, "-noshell", "-start_epmd", "false", "-pa", self.ebin,
                "-config", str(self.config)]
        if named:
            args += ["-name", named]
        return args + ["-eval", 'application:ensure_all_started(crypto),'
                      'application:load(erm_user),' + expression]

    def evaluate(self, expression, named=None):
        result = subprocess.run(self.command(expression + ',halt().', named), env=self.env,
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def start_epmd(self):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
        except OSError as error:
            self.skipTest("real loopback distribution requires AF_INET: " + str(error))
        self.env["ERL_EPMD_PORT"] = str(port)
        process = subprocess.Popen([self.epmd, "-address", "127.0.0.1", "-port", str(port)],
                                   env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.addCleanup(self.stop_process, process)
        for attempt in range(100):
            self.assertIsNone(process.poll(), "private epmd exited before readiness")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                    return
            except OSError:
                time.sleep(0.02)
        self.fail("private epmd did not become ready")

    @staticmethod
    def stop_process(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        if process.stdout:
            process.stdout.close()

    def test_package_defaults_start_real_loopback_node_and_allow_only_gtk_identity(self):
        self.start_epmd()
        ready = self.root / "node-info"
        expression = (
            'ok=erm_user_config:prepare(),'
            '{ok,auto}=application:get_env(erm,media_enabled),'
            '{ok,{127,0,0,1}}=application:get_env(kernel,inet_dist_use_interface),'
            '{ok,never}=application:get_env(kernel,dist_auto_connect),'
            '{ok,false}=application:get_env(kernel,connect_all),'
            'true=net_kernel:longnames(),'
            '{ok,Gtk}=application:get_env(erm,gtknode4),'
            'true=maps:get(enabled,Gtk),CNode=maps:get(cnode_node,maps:get(port,Gtk)),'
            'ok=file:write_file(' + erl_string(ready) + ',io_lib:format("~s~n~s~n",'
            '[atom_to_list(node()),atom_to_list(CNode)])),'
            'receive stop -> ok after 30000 -> ok end,halt().')
        owner = subprocess.Popen(self.command(expression), env=self.env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.addCleanup(self.stop_process, owner)
        node_info = []
        for attempt in range(200):
            if owner.poll() is not None:
                self.fail("runtime preparation failed: " + owner.stdout.read().decode(errors="replace"))
            if ready.exists():
                node_info = ready.read_text().splitlines()
                if len(node_info) == 2:
                    break
            time.sleep(0.02)
        self.assertEqual(len(node_info), 2, "runtime did not publish node identity")
        node, allowed = node_info
        self.assertRegex(node, r"^erm_user_\d+_\d+@127\.0\.0\.1$")
        self.assertRegex(allowed, r"^gtknode4_\d+_\d+@127\.0\.0\.1$")
        cookie = self.cookie_home / ".erlang.cookie"
        self.assertEqual(stat.S_IMODE(cookie.stat().st_mode), 0o600)
        self.assertEqual(cookie.stat().st_size, 64)
        self.assertFalse((self.home / ".erlang.cookie").exists())
        for peer, expected in [(allowed, "pong"), ("unapproved_gtk@127.0.0.1", "pang")]:
            expression = expected + "=net_adm:ping('" + node + "'),halt()."
            result = subprocess.run([self.erl, "-noshell", "-start_epmd", "false", "-hidden",
                                     "-name", peer, "-kernel", "inet_dist_use_interface", "{127,0,0,1}",
                                     "-eval", expression], env=self.env,
                                    capture_output=True, text=True, timeout=12)
            self.assertEqual(result.returncode, 0, peer + ": " + result.stdout + result.stderr)

    def test_explicit_user_false_values_override_package_graphical_defaults(self):
        self.write_user('[{erm,[{media_enabled,false},{gtknode4,[{enabled,false}]}]},'
                        '{erm_user,[{local_distribution,false}]}].\n')
        self.evaluate('ok=erm_user_config:prepare(),nonode@nohost=node(),'
                      '{ok,false}=application:get_env(erm,media_enabled),'
                      '{ok,[{enabled,false}]}=application:get_env(erm,gtknode4),'
                      '{ok,false}=application:get_env(erm_user,local_distribution),'
                      + erl_string(self.home) + '=os:getenv("HOME")')
        self.assertFalse((self.cookie_home / ".erlang.cookie").exists())

    def test_auto_distribution_stays_off_without_native_gtk(self):
        self.no_gtk()
        self.evaluate('ok=erm_user_config:prepare(),nonode@nohost=node(),'
                      '{ok,auto}=application:get_env(erm_user,local_distribution)')
        self.assertFalse((self.cookie_home / ".erlang.cookie").exists())

    def test_desktop_children_do_not_inherit_release_launcher_environment(self):
        self.no_gtk()
        internals = {"ROOTDIR": "/packaged/erm-user", "BINDIR": "/packaged/erm-user/erts/bin",
                     "EMU": "packaged-beam", "PROGNAME": "packaged-erl"}
        preserved = {"PATH": self.env["PATH"], "ERL_FLAGS": "+S 2:2 +A 2",
                     "ERL_LIBS": str(self.root / "user libraries"),
                     "ERL_COMPILER_OPTIONS": "[debug_info]", "DIAGNOSTIC": "1",
                     "https_proxy": "http://proxy.example:8118",
                     "no_proxy": "localhost,127.0.0.1", "DISPLAY": ":123",
                     "XAUTHORITY": str(self.root / "Xauthority"),
                     "XDG_RUNTIME_DIR": str(self.runtime),
                     "ERM_MANAGED_SESSION": "1", "ERM_HLWM_SESSION_TOKEN": "fixture-token"}
        child = self.root / "child_environment.py"
        report = self.root / "child-environment.json"
        child.write_text("import json, os, pathlib, sys\n"
                         "names = " + repr(list(internals) + list(preserved) + ["HOME"]) + "\n"
                         "pathlib.Path(sys.argv[1]).write_text(json.dumps("
                         "{name: os.environ.get(name) for name in names}))\n")
        # Seed launcher values after the VM has booted so the test does not
        # depend on a particular host erl wrapper's handling of inherited vars.
        seed = ''.join('true=os:putenv(' + erl_string(name) + ',' + erl_string(value) + '),'
                       for name, value in {**internals, **preserved}.items())
        self.evaluate('Root=code:root_dir(),CodePath=code:get_path(),'
                      'BootHome=init:get_argument(home),Owner=os:getpid(),'
                      + seed + 'ok=erm_user_config:prepare(),'
                      'Root=code:root_dir(),CodePath=code:get_path(),'
                      'BootHome=init:get_argument(home),Owner=os:getpid(),'
                      'P=open_port({spawn_executable,' + erl_string(sys.executable) + '},'
                      '[binary,exit_status,{args,[' + erl_string(child) + ',' + erl_string(report) + ']}]),'
                      'receive {P,{exit_status,0}} -> ok after 5000 -> error(child_failed) end')
        actual = json.loads(report.read_text())
        for name in internals:
            self.assertIsNone(actual[name], name)
        for name, value in preserved.items():
            self.assertEqual(value, actual[name], name)
        self.assertEqual(str(self.home), actual["HOME"])

    def test_real_erlexec_path_prefix_is_removed_before_child_launch(self):
        self.no_gtk()
        desktop_path = str(self.root / "user tools with spaces") + ":/usr/local/bin:/usr/bin:/bin"
        self.env.update(PATH=desktop_path, ERM_USER_DESKTOP_PATH=desktop_path)
        child = self.root / "child_path.py"
        report = self.root / "child-path.json"
        child.write_text("import json, os, pathlib, sys\n"
                         "pathlib.Path(sys.argv[1]).write_text(json.dumps("
                         "{name: os.environ.get(name) for name in "
                         "['PATH', 'ERM_USER_DESKTOP_PATH', 'ROOTDIR', 'BINDIR']}))\n")
        self.evaluate('Root=code:root_dir(),CodePath=code:get_path(),BootHome=init:get_argument(home),'
                      'BundledBin=filename:join([Root,"erts-"++erlang:system_info(version),"bin"]),'
                      'true=lists:member(BundledBin,string:lexemes(os:getenv("PATH"),":")),'
                      'ok=erm_user_config:prepare(),'
                      'Root=code:root_dir(),CodePath=code:get_path(),BootHome=init:get_argument(home),'
                      + erl_string(desktop_path) + '=os:getenv("PATH"),'
                      'P=open_port({spawn_executable,' + erl_string(sys.executable) + '},'
                      '[binary,exit_status,{args,[' + erl_string(child) + ',' + erl_string(report) + ']}]),'
                      'receive {P,{exit_status,0}} -> ok after 5000 -> error(child_failed) end')
        self.assertEqual({"PATH": desktop_path, "ERM_USER_DESKTOP_PATH": None,
                          "ROOTDIR": None, "BINDIR": None}, json.loads(report.read_text()))

    def test_enabled_gtk_and_explicit_disabled_distribution_is_actionable_error(self):
        self.write_user('[{erm_user,[{local_distribution,false}]}].\n')
        self.evaluate('{error,gtk_requires_private_local_distribution}=erm_user_config:prepare(),'
                      'nonode@nohost=node()')

    def test_media_socket_stays_outside_service_runtime_directory(self):
        self.no_gtk()
        expected = self.runtime / "erm/mpv.sock"
        self.evaluate('ok=erm_user_config:prepare(),'+erl_string(expected)+'=os:getenv("MPV_IPC")')
        self.assertEqual(stat.S_IMODE((self.runtime / "erm").stat().st_mode), 0o700)
        self.assertFalse((self.runtime / "erm-user").exists())

    def test_explicit_media_socket_is_preserved(self):
        self.no_gtk()
        self.env["MPV_IPC"] = str(self.runtime / "custom-mpv.sock")
        self.evaluate('ok=erm_user_config:prepare(),'+erl_string(self.env["MPV_IPC"])
                      +'=os:getenv("MPV_IPC")')

    def test_existing_credentials_and_playlist_override_are_preserved(self):
        self.no_gtk()
        token = self.config_home / "erm/damage.token"
        token.write_bytes(b"a" * 64 + b"\n")
        token.chmod(0o600)
        before = token.read_bytes()
        playlist = self.root / "existing-playlist.term"
        self.evaluate('application:set_env(erm,playlist_state_file,'+erl_string(playlist)+'),'
                      'ok=erm_user_config:prepare(),{ok,'+erl_string(playlist)+'}='
                      'application:get_env(erm,playlist_state_file)')
        self.assertEqual(token.read_bytes(), before)
        self.assertEqual(stat.S_IMODE(token.stat().st_mode), 0o600)

    def test_media_runtime_rejects_symlink(self):
        self.no_gtk()
        (self.runtime / "erm").symlink_to(self.home, target_is_directory=True)
        self.evaluate('{error,unsafe_media_runtime_directory}=erm_user_config:prepare()')

    def test_preexisting_distributed_boot_is_rejected(self):
        self.start_epmd()
        self.evaluate('{error,preexisting_distribution_forbidden}=erm_user_config:prepare()',
                      named="unrelated_runtime@127.0.0.1")

    def test_existing_private_cookie_is_never_reused(self):
        cookie = self.cookie_home / ".erlang.cookie"
        cookie.write_text("existing-cookie-must-survive")
        cookie.chmod(0o600)
        self.evaluate('{error,unsafe_private_cookie_file}=erm_user_config:prepare(),nonode@nohost=node()')
        self.assertEqual(cookie.read_text(), "existing-cookie-must-survive")


if __name__ == "__main__":
    unittest.main()
