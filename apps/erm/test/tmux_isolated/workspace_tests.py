"""Real Erlang/yamerl integration with a recording, non-executing tmux peer."""
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import socket
import stat
import subprocess
import tempfile
import unittest


class ErlangExpression(str):
    """A test-only fun, kept separate from ordinary YAML/config strings."""


def term(value):
    if isinstance(value, ErlangExpression):
        return str(value)
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, dict):
        return "#{" + ",".join((key if re.fullmatch(r"[a-z][a-zA-Z0-9_]*", key) else term(key))
                               + "=>" + term(item) for key, item in value.items()) + "}"
    if isinstance(value, list):
        return "[" + ",".join(term(item) for item in value) + "]"
    return json.dumps(str(value), ensure_ascii=True)


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="erm-tmux-workspace-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.home = self.root / "home"
        (self.home / ".tmux").mkdir(parents=True)
        self.sockets = self.root / "sockets"
        self.sockets.mkdir()
        self.work = self.root / "work dir"
        self.work.mkdir()
        for name in ["inner", "outer"]:
            (self.home / ".tmux" / (name + ".conf")).write_text("# test only\n")
        self.yaml = self.root / "workspaces.yml"
        self.yaml.write_text(
            "windows:\n"
            "  main:\n"
            f"    start_directory: {json.dumps(str(self.work))}\n"
            "    windows:\n"
            "      code:\n"
            f"        start_directory: {json.dumps(str(self.work))}\n"
            "        windows:\n"
            "          editor:\n"
            "            shell_command: \"printf 'leaf marker'\"\n"
            "      logs:\n"
            "        windows:\n"
            "          logger:\n"
            "            shell_command: \"printf 'logs marker'\"\n"
        )
        self.state = self.root / "state.json"
        self.log = self.root / "commands.jsonl"
        self.owner_log = self.root / "owner-commands.jsonl"
        self.probe_log = self.root / "socket-probes.log"
        self.env = dict(os.environ, HOME=str(self.home), TMUX_WORKSPACE_FIXTURE_STATE=str(self.state),
                        TMUX_WORKSPACE_FIXTURE_LOG=str(self.log), TMUX_TMPDIR=str(self.root / "named"),
                        TMUX_OWNER_FIXTURE_LOG=str(self.owner_log),
                        TMUX_SOCKET_PROBE_FIXTURE_LOG=str(self.probe_log),
                        ERL_CRASH_DUMP=str(self.root / "erl_crash.dump"))
        self.env.pop("TMUX", None)
        self.env.pop("ERM_MANAGED_SESSION", None)
        self.env.pop("ERM_HLWM_SESSION_TOKEN", None)
        for name in ["ERM_USER_SERVICE", "ERM_USER_LAUNCHER", "ERM_USER_RUNTIME_DIR"]:
            self.env.pop(name, None)
        self.options = dict(tmux_path=os.environ["TMUX_WORKSPACE_FIXTURE_SCRIPT"],
                            windows_config=str(self.yaml), tmpdir=str(self.sockets),
                            systemd_run_path=os.environ["TMUX_OWNER_FIXTURE_SCRIPT"],
                            server_helper_path=str(Path(__file__).resolve().parents[2] / "priv/bin/erm_tmux_server"),
                            test_socket_probe=ErlangExpression("fun socket_probe:connect/1"))

    def erlang(self, expression):
        prefix = 'application:ensure_all_started(yamerl), '
        result = subprocess.run(
            [os.environ.get("ERL", shutil.which("erl")), "-noshell", "-pa",
             os.environ["TMUX_ISOLATED_EBIN"], "-pa", os.environ["ERM_TEST_YAMERL_EBIN"],
             "-eval", prefix + expression + ', halt().'],
            env=self.env, capture_output=True, text=True, timeout=25)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def initialize(self, twice=False):
        call = "tmux_py:initialize(" + term(self.options) + ")"
        expression = "{ok, First}=" + call + ', ["main"]=maps:get(outer_sessions,First)'
        if twice:
            expression += ", {ok, First}=" + call
        self.erlang(expression)

    def events(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def sessions(self, server):
        state = json.loads(self.state.read_text())
        return state["sockets"][str(self.sockets / ("tmux_" + server + "_socket"))]["sessions"]

    def console_options(self):
        launcher = self.root / "ERM user's release" / "bin" / "erm-user"
        launcher.parent.mkdir(parents=True)
        launcher.write_text("#!/bin/sh\nexit 0\n")
        launcher.chmod(0o755)
        return dict(self.options, console_enabled=True, console_launcher=str(launcher))

    def initialize_console(self, options):
        self.erlang('{ok,P}=tmux_py:initialize(' + term(options) + '), '
                    '{ok,#{phase:=ready}}=tmux_py:ensure_console(P,' + term(options) + ')')

    def test_console_pane_is_added_without_changing_configured_nested_windows(self):
        self.initialize()
        before_inner = self.sessions("inner")
        before_outer = self.sessions("outer")["main"]["windows"]
        options = self.console_options()
        self.initialize_console(options)
        self.initialize_console(options)
        after = self.sessions("outer")["main"]["windows"]
        self.assertEqual(self.sessions("inner"), before_inner)
        self.assertEqual(after[:-1], before_outer)
        self.assertEqual(len(after), 11)
        console = after[-1]
        self.assertEqual(console["name"], "erm")
        self.assertEqual(console["command"], [options["console_launcher"], "shell", "--reconnect"])
        self.assertEqual(console["pane_options"],
                         {"remain-on-exit": "on", "@erm_console": "erm-user-shell-v1"})
        self.assertEqual(console["options"]["automatic-rename"], "off")
        self.assertFalse(any(event["kind"] == "respawn_pane" for event in self.events()))

    def test_console_reuses_renamed_owned_pane_and_respawns_only_if_dead(self):
        options = self.console_options()
        self.initialize_console(options)
        state = json.loads(self.state.read_text())
        windows = state["sockets"][str(self.sockets / "tmux_outer_socket")]["sessions"]["main"]["windows"]
        windows[-1]["name"] = "my debug console"
        windows[-1]["pane_dead"] = "1"
        console_id = "%" + windows[-1]["id"][1:]
        windows[0]["pane_dead"] = "1"
        self.state.write_text(json.dumps(state))
        self.initialize_console(options)
        self.initialize_console(options)
        after = self.sessions("outer")["main"]["windows"]
        self.assertEqual(len(after), 11)
        self.assertEqual(after[-1]["name"], "my debug console")
        self.assertEqual(after[-1]["pane_dead"], "0")
        self.assertEqual(after[0]["pane_dead"], "1")
        respawns = [event for event in self.events() if event["kind"] == "respawn_pane"]
        self.assertEqual(len(respawns), 1)
        self.assertEqual(respawns[0]["pane"], console_id)
        tokens = [event["tokens"] for event in self.events()
                  if event["kind"] == "command" and event["tokens"][0] == "respawn-pane"]
        self.assertNotIn("-k", tokens[0])

    def test_console_preserves_unowned_window_with_same_name(self):
        self.yaml.write_text(self.yaml.read_text().replace("      logs:", "      erm:"))
        options = self.console_options()
        self.initialize_console(options)
        self.initialize_console(options)
        windows = self.sessions("outer")["main"]["windows"]
        existing = next(window for window in windows if window["name"] == "erm")
        console = next(window for window in windows if window["name"] == "erm-console")
        self.assertIn("attach-session", existing["command"][0])
        self.assertNotIn("@erm_console", existing.get("pane_options", {}))
        self.assertEqual(console["command"][1:], ["shell", "--reconnect"])
        self.assertEqual(len(windows), 11)

    def test_console_concurrent_reconcile_creates_only_one_pane(self):
        options = self.console_options()
        self.erlang('{ok,P}=tmux_py:initialize(' + term(options) + '), Parent=self(), '
                    '[spawn(fun()->Parent!{N,tmux_py:ensure_console(P,' + term(options) + ')} end) '
                    '|| N <- lists:seq(1,4)], '
                    '[receive {N,{ok,#{phase:=ready}}}->ok after 15000->error(console_timeout) end '
                    '|| N <- lists:seq(1,4)]')
        windows = self.sessions("outer")["main"]["windows"]
        self.assertEqual(len(windows), 11)
        self.assertEqual(sum(window.get("pane_options", {}).get("@erm_console") == "erm-user-shell-v1"
                             for window in windows), 1)

    def test_console_auto_requires_actual_user_runtime_and_can_be_disabled(self):
        options = self.console_options()
        options.pop("console_enabled")
        self.erlang('{ok,P}=tmux_py:initialize(' + term(options) + '), '
                    '{ok,#{phase:=disabled}}=tmux_py:ensure_console(P,' + term(options) + ')')
        self.assertEqual(len(self.sessions("outer")["main"]["windows"]), 10)
        self.env.update(ERM_USER_SERVICE="1", ERM_USER_LAUNCHER=options["console_launcher"],
                        ERM_USER_RUNTIME_DIR=str(self.root / "runtime"))
        self.initialize_console(options)
        disabled = dict(options, console_enabled=False)
        self.erlang('{ok,P}=tmux_py:initialize(' + term(disabled) + '), '
                    '{ok,#{phase:=disabled}}=tmux_py:ensure_console(P,' + term(disabled) + ')')
        self.assertEqual(len(self.sessions("outer")["main"]["windows"]), 11)

    def test_console_defaults_to_outer_term0_in_supplied_workspace(self):
        options = self.console_options()
        options.update(windows_config=str(Path(__file__).parents[2] / "priv/tmux/configs/tmuxpy-supplied.example.yml"),
                       sessions=["term2", "term1", "term0"])
        self.erlang('{ok,P}=tmux_py:initialize(' + term(options) + '), '
                    '{ok,#{phase:=ready,session:="term0",server:="outer"}}='
                    'tmux_py:ensure_console(P,' + term(options) + ')')
        for name, session in self.sessions("outer").items():
            owned = [window for window in session["windows"]
                     if window.get("pane_options", {}).get("@erm_console") == "erm-user-shell-v1"]
            self.assertEqual(len(owned), 1 if name == "term0" else 0)

    def test_console_failure_is_reported_and_does_not_block_workspace_initialization(self):
        options = dict(self.options, enabled=True, launch_terminals=False, use_erm_display=False,
                       console_enabled=True, console_launcher=str(self.root / "missing-erm-user"))
        self.erlang('application:set_env(erm,tmux,' + term(options) + '), '
                    '{ok,Pid}=erm_tmux:start_link(), '
                    'Wait=fun F(0)->error(console_error_not_reported); F(N)->'
                    'case erm_tmux:status() of '
                    '#{phase:=waiting,outer_sessions:=["main"],pending_terminals:=[], '
                    'console:=#{phase:=waiting},last_error:={console_not_ready,_}}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, Wait(500), gen_server:stop(Pid)')
        self.assertEqual(set(self.sessions("inner")), {"code", "logs"})
        self.assertEqual(len(self.sessions("outer")["main"]["windows"]), 10)

    def test_inner_sessions_precede_outer_and_yaml_scalars_survive(self):
        self.initialize()
        events = self.events()
        inner_creates = [index for index, event in enumerate(events)
                         if event["kind"] == "create_session" and event["socket"].endswith("tmux_inner_socket")]
        outer_creates = [index for index, event in enumerate(events)
                         if event["kind"] == "create_session" and event["socket"].endswith("tmux_outer_socket")]
        self.assertTrue(inner_creates)
        self.assertTrue(outer_creates)
        self.assertLess(max(inner_creates), min(outer_creates))
        self.assertEqual(set(self.sessions("inner")), {"code", "logs"})
        self.assertEqual(set(self.sessions("outer")), {"main"})
        inner = self.sessions("inner")
        self.assertIn("printf 'leaf marker'", json.dumps(inner))
        self.assertIn("printf 'logs marker'", json.dumps(inner))
        for sessions in [inner, self.sessions("outer")]:
            for session in sessions.values():
                self.assertEqual(len(session["windows"]), 10)
        creation = [event for event in events if event["kind"] in ("create_session", "create_window")]
        self.assertNotIn("tmux_py inner", json.dumps(creation))
        outer_commands = [event["window"]["command"] for event in creation
                          if event["socket"].endswith("tmux_outer_socket")]
        command_text = json.dumps(outer_commands)
        self.assertIn("attach-session", command_text)
        self.assertIn(str(self.sockets / "tmux_inner_socket"), command_text)
        self.assertIn("env", command_text)
        self.assertIn("TMUX", command_text)

    def test_session_status_targets_use_a_session_component_for_pane_commands(self):
        self.initialize()
        for server in ["inner", "outer"]:
            for name, session in self.sessions(server).items():
                options = session["options"]
                self.assertIn("fg=black,bg=green,bold", options["status-left"])
                self.assertIn("#S", options["status-left"])
                self.assertIn("#h %H:%M:%S", options["status-right"])
                commands = [event["tokens"] for event in self.events()
                            if event["kind"] == "command" and
                            event["socket"].endswith("tmux_" + server + "_socket")]
                for status in ["status-left", "status-right"]:
                    self.assertTrue(any(tokens[:4] == ["set-option", "-t", "=" + name + ":", status]
                                        for tokens in commands), (name, status))

    def test_pane_target_fixture_rejects_a_bare_exact_session(self):
        self.initialize()
        self.erlang('{ok,C}=tmux_py:connection_opts("outer",' + term(self.options) + '), '
                    '{ok,Ctl}=tmux_control:start(C#{session=>"=main"}), '
                    'ok=tmux_control:await_ready(Ctl,1000), '
                    '{error,tmux_error,#{stderr:=[<<"no such session: =main">>]}}='
                    'tmux_control:cmd(Ctl,"set-option -t \'=main\' status-left wrong",1000), '
                    '{error,tmux_error,#{stderr:=[<<"no such session: =main">>]}}='
                    'tmux_control:cmd(Ctl,"list-panes -s -t \'=main\'",1000), '
                    '{ok,_}=tmux_control:cmd(Ctl,"set-option -t \'=main:\' status-left correct",1000), '
                    '{ok,_}=tmux_control:cmd(Ctl,"list-panes -s -t \'=main:\'",1000), '
                    'ok=tmux_control:stop(Ctl)')
        self.assertEqual(self.sessions("outer")["main"]["options"]["status-left"], "correct")

    def test_flat_tmuxpy_definitions_resolve_inner_commands_and_keep_order(self):
        self.yaml.write_text("windows:\n  main:\n    windows:\n      zebra: {}\n      alpha: {}\n"
                            "  alpha:\n    windows:\n      zbuild:\n"
                            "        shell_command: 'printf flat-build'\n      aedit:\n"
                            "        shell_command: 'printf flat-editor'\n")
        self.initialize(twice=True)
        self.assertEqual(set(self.sessions("outer")), {"main"})
        self.assertEqual(set(self.sessions("inner")), {"zebra", "alpha"})
        outer = self.sessions("outer")["main"]["windows"]
        inner = self.sessions("inner")["alpha"]["windows"]
        self.assertEqual([w["name"] for w in outer[:2]], ["zebra", "alpha"])
        self.assertEqual([w["name"] for w in inner[:2]], ["zbuild", "aedit"])
        self.assertEqual(inner[0]["command"], ["printf flat-build"])
        self.assertEqual(inner[1]["command"], ["printf flat-editor"])

    def test_damage_guard_applies_to_new_sessions_and_windows_only_in_damage_checkout(self):
        marker = self.work / "apps/damage/src/damage.app.src"
        marker.parent.mkdir(parents=True)
        marker.touch()
        # The isolated fixture compiles modules outside an OTP application tree.
        # Give the real helper its normal code:priv_dir(erm) location.
        app = self.root / "lib/erm-1"
        (app / "ebin").mkdir(parents=True)
        (app / "priv").symlink_to(Path(__file__).resolve().parents[2] / "priv")
        self.yaml.write_text(
            "windows:\n  main:\n    windows:\n"
            f"      first:\n        start_directory: {json.dumps(str(self.work))}\n"
            "        shell_command: rebar3 shell\n"
            f"      second:\n        start_directory: {json.dumps(str(self.work))}\n"
            "        shell_command: rebar3 shell\n"
            f"      other:\n        start_directory: {json.dumps(str(self.home))}\n"
            "        shell_command: rebar3 shell\n")
        self.erlang('true=code:add_patha(' + term(app / "ebin") + '), '
                    '{ok,_}=tmux_py:initialize(' + term(self.options) + ')')
        first, second, other = self.sessions("outer")["main"]["windows"][:3]
        self.assertIn("erm_damage_shell", first["command"][0])
        self.assertEqual(first["command"], second["command"])
        self.assertEqual(["rebar3 shell"], other["command"])

    def test_damage_pane_skips_busy_endpoint_and_concurrent_launch(self):
        helper = Path(__file__).resolve().parents[2] / "priv/bin/erm_damage_shell"
        rebar = self.root / "rebar3"
        rebar.write_text('#!/bin/sh\nprintf "rebar %s\\n" "$*"\n')
        rebar.chmod(0o755)
        (self.work / "config").mkdir()
        (self.work / "config/sys.config").write_text('["config/endpoint"].\n')
        # Reserve a private EPMD port without starting a daemon, even on a
        # developer machine already running a Damage node.
        with socket.socket() as epmd, socket.socket() as listener:
            epmd.bind(("127.0.0.1", 0))
            listener.bind(("127.0.0.1", 0))
            listener.listen()
            port = listener.getsockname()[1]
            (self.work / "config/endpoint.config").write_text(f"[{{damage,[{{port,{port}}}]}}].\n")
            env = dict(self.env, PATH=str(self.root) + os.pathsep + self.env["PATH"],
                       SHELL="/bin/true", ERL_EPMD_PORT=str(epmd.getsockname()[1]))

            def launch():
                result = subprocess.run(["sh", str(helper)], cwd=self.work, env=env,
                                        text=True, capture_output=True, timeout=10, check=True)
                return result.stdout, result.stderr

            stdout, stderr = launch()
            self.assertEqual(stdout, "")
            self.assertIn("occupied", stderr)
            listener.close()
            self.assertEqual(launch()[0], "rebar shell\n")
            directory = os.open(self.work, os.O_RDONLY)
            try:
                fcntl.flock(directory, fcntl.LOCK_EX)
                stdout, stderr = launch()
                self.assertEqual(stdout, "")
                self.assertIn("checkout launch lock", stderr)
            finally:
                os.close(directory)

    def test_uploaded_tmuxpy_layout_uses_only_selected_outer_sessions(self):
        supplied = Path(__file__).resolve().parents[2] / "priv/tmux/configs/tmuxpy-supplied.example.yml"
        self.options.update(windows_config=str(supplied), sessions=["term0", "term1", "term2"])
        # The fixture never executes commands; home-only directories keep the
        # regression independent from the author's personal source directories.
        self.erlang('{ok,P}=tmux_py:initialize(' + term(self.options) + '), '
                    '["term0","term1","term2"]=maps:get(outer_sessions,P)')
        self.assertEqual(set(self.sessions("outer")), {"term0", "term1", "term2"})
        inner = self.sessions("inner")
        self.assertEqual(inner["system"]["windows"][0]["name"], "btop")
        self.assertEqual(inner["system"]["windows"][0]["command"], ["btop"])
        self.assertEqual(inner["damage"]["windows"][0]["command"], ["rebar3 shell"])
        self.assertEqual(inner["prod"]["windows"][0]["name"], "error")
        outer = self.sessions("outer")["term1"]["windows"]
        self.assertEqual([w["name"] for w in outer[:5]], ["dev", "bdd", "home", "doco", "damage"])
        self.assertNotIn("node0", inner)  # Explicit SSH commands stay on the outer side.

    def test_inner_public_endpoint_and_configs_are_independent_from_outer(self):
        outer = self.root / "custom-outer.conf"
        inner = self.root / "custom-inner.conf"
        outer.write_text("# outer\n")
        inner.write_text("# inner\n")
        options = dict(self.options, config_file=str(outer), inner_config_file=str(inner),
                       socket_path=str(self.sockets / "explicit-outer"),
                       inner_socket_path=str(self.sockets / "explicit-inner"))
        self.erlang('{ok,O}=tmux_py:connection_opts("outer",' + term(options) + '), '
                    '{ok,I}=tmux_py:connection_opts("inner",' + term(options) + '), '
                    + term(outer) + '=maps:get(config_file,O), '
                    + term(inner) + '=maps:get(config_file,I), '
                    + term(self.sockets / "explicit-outer") + '=maps:get(socket_path,O), '
                    + term(self.sockets / "explicit-inner") + '=maps:get(socket_path,I), '
                    '{ok,A}=tmux_py:attach_args("inner","code",' + term(options) + '), '
                    'true=lists:member(' + term(self.sockets / "explicit-inner") + ',maps:get(args,A))')
        self.assertFalse(self.log.exists())

    def test_user_configs_override_bundle_and_missing_explicit_config_is_error(self):
        bundle = Path(__file__).resolve().parents[2] / "priv/tmux"
        options = dict(self.options, bundled_config_dir=str(bundle))
        self.erlang('{ok,O}=tmux_py:connection_opts("outer",' + term(options) + '), '
                    + term(self.home / ".tmux/outer.conf") + '=maps:get(config_file,O)')
        for side in ["inner", "outer"]:
            (self.home / ".tmux" / (side + ".conf")).unlink()
        options["windows_config"] = "~/.tmux/configs/default.yml"
        self.erlang('{ok,O}=tmux_py:connection_opts("outer",' + term(options) + '), '
                    + term(bundle / "outer.conf") + '=maps:get(config_file,O), '
                    + term(bundle / "configs/default.yml") + '=maps:get(windows_config,O)')
        options["config_file"] = str(self.root / "missing-outer.conf")
        self.erlang('{error,{tmux_config_not_found,_}}=tmux_py:connection_opts("outer",'
                    + term(options) + ')')
        self.assertFalse(self.log.exists())

    def test_reinitialize_does_not_duplicate_windows_or_pane_commands(self):
        self.initialize()
        state = json.loads(self.state.read_text())
        outer = state["sockets"][str(self.sockets / "tmux_outer_socket")]["sessions"]["main"]
        outer["windows"].append({"id": "@900", "name": "manual user window", "index": 10,
                                 "command": ["preserve this running work"], "options": {}})
        self.state.write_text(json.dumps(state))
        before_state = json.loads(self.state.read_text())
        before_creates = [event for event in self.events()
                          if event["kind"] in ("create_session", "create_window", "send_keys")]
        self.initialize(twice=True)
        after_state = json.loads(self.state.read_text())
        after_creates = [event for event in self.events()
                         if event["kind"] in ("create_session", "create_window", "send_keys")]
        self.assertEqual(before_state, after_state)
        self.assertEqual(before_creates, after_creates)

    def test_custom_endpoint_is_shared_by_initializer_and_attach_arguments(self):
        options = term(self.options)
        expected = term(self.sockets / "tmux_outer_socket")
        self.erlang(
            '{ok,C}=tmux_py:connection_opts("outer",' + options + '), '
            + expected + '=maps:get(socket_path,C), '
            '{ok,A}=tmux_py:attach_args("outer","main",' + options + '), '
            'Args=maps:get(args,A), '
            + expected + '=proplists:get_value("-S",lists:zip(Args,tl(Args)++[undefined])), '
            'false=lists:member("-L",Args), false=lists:member("new-session",Args), '
            'true=lists:member("-E",Args), true=lists:member("=main",Args)')
        self.assertFalse(self.log.exists())

    def test_current_desktop_environment_is_set_before_new_windows(self):
        self.initialize()
        previous_events = len(self.events())
        self.env.update(DISPLAY=":71", XAUTHORITY=str(self.home / "xauthority"),
                        DBUS_SESSION_BUS_ADDRESS="unix:path=/test/current-bus")
        content = self.yaml.read_text()
        self.yaml.write_text(content.replace("          editor:\n", "          extra:\n"
            "            shell_command: \"printf 'new environment'\"\n          editor:\n"))
        self.initialize()
        creations = [event for event in self.events()[previous_events:] if event["kind"] == "create_window"]
        self.assertTrue(creations)
        for event in creations:
            combined = dict(event["environment"], **event["session_environment"])
            for key in ["DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS"]:
                self.assertEqual(combined.get(key), self.env[key], (key, event))

    def test_concurrent_initialization_reuses_each_session_and_window(self):
        call = "tmux_py:initialize(" + term(self.options) + ")"
        self.erlang('Parent=self(), [spawn(fun()->Parent!{done,' + call + '} end) '
                    '|| _ <- lists:seq(1,4)], '
                    '[receive {done,{ok,_}} -> ok; Other -> error(Other) '
                    'after 15000 -> error(concurrent_initialize_timeout) end || _ <- lists:seq(1,4)]')
        for server in ["inner", "outer"]:
            for session in self.sessions(server).values():
                self.assertEqual(len(session["windows"]), 10)
        self.assertEqual(len([event for event in self.events() if event["kind"] == "create_session"]), 3)

    def test_explicit_outer_command_does_not_create_an_implicit_inner_session(self):
        self.yaml.write_text("windows:\n  main:\n    windows:\n      direct:\n"
                             "        shell_command: \"printf 'direct outer command'\"\n")
        self.initialize()
        events = self.events()
        creates = [event for event in events if event["kind"] in ("create_session", "create_window")]
        self.assertTrue(creates)
        self.assertTrue(all(event["socket"].endswith("tmux_outer_socket") for event in creates))
        first = next(event for event in creates if event["kind"] == "create_session")
        self.assertEqual(first["window"]["command"], ["printf 'direct outer command'"])
        self.assertNotIn("attach-session", json.dumps(creates))

    def test_unicode_window_names_are_reused(self):
        self.yaml.write_text(self.yaml.read_text().replace("editor:", "éditeur:"))
        self.initialize(twice=True)
        windows = self.sessions("inner")["code"]["windows"]
        self.assertEqual(len(windows), 10)
        self.assertEqual([window["name"] for window in windows].count("éditeur"), 1)

    def test_supervised_initializer_bootstraps_and_coalesces_sync_requests(self):
        config = dict(self.options, enabled=True, launch_terminals=False, use_erm_display=False)
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    '{ok,Pid}=erm_tmux:start_link(), '
                    'Wait=fun F(0)->error(initializer_not_ready); F(N)->'
                    'case erm_tmux:status() of #{phase:=ready}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, Wait(500), '
                    '[erm_tmux:sync() || _ <- lists:seq(1,20)], timer:sleep(300), Wait(500), '
                    '#{outer_sessions:=["main"],phase:=ready}=erm_tmux:status(), '
                    'gen_server:stop(Pid), not_running=erm_tmux:status()')
        creates = [event for event in self.events() if event["kind"] == "create_session"]
        self.assertEqual(len(creates), 3)
        for server in ["inner", "outer"]:
            for session in self.sessions(server).values():
                self.assertEqual(len(session["windows"]), 10)

    def test_initializer_is_disabled_in_login_and_damage_contexts(self):
        config = dict(self.options, enabled=True, launch_terminals=False, use_erm_display=False)
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    'Wait=fun F(0)->error(initializer_not_disabled); F(N)->'
                    'case erm_tmux:status() of #{phase:=disabled}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, '
                    'application:set_env(erm,display_manager,#{mode=>greeter}), '
                    '{ok,P1}=erm_tmux:start_link(), Wait(100), gen_server:stop(P1), '
                    'application:set_env(erm,display_manager,#{mode=>disabled}), '
                    'persistent_term:put({erm,damage_dev_shell},true), '
                    '{ok,P2}=erm_tmux:start_link(), Wait(100), gen_server:stop(P2)')
        self.assertFalse(self.log.exists())

    def test_managed_login_waits_for_current_autostart_nonce_before_creating_sessions(self):
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "herbstclient").symlink_to(os.environ["TMUX_HC_FIXTURE_SCRIPT"])
        marker = self.root / "ready-marker"
        marker.write_text("old-login")
        hc_log = self.root / "herbst-commands.jsonl"
        self.env.update(PATH=str(bin_dir) + os.pathsep + self.env["PATH"],
                        ERM_MANAGED_SESSION="1", ERM_HLWM_SESSION_TOKEN="current-login",
                        TMUX_HC_FIXTURE_MARKER=str(marker), TMUX_HC_FIXTURE_LOG=str(hc_log))
        config = dict(self.options, enabled=True, launch_terminals=False, use_erm_display=False,
                      sessions=["main"], retry_ms=100)
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    '{ok,Pid}=erm_tmux:start_link(), '
                    'Wait=fun F(0)->error(managed_login_did_not_wait); F(N)->'
                    'case erm_tmux:status() of #{phase:=waiting,last_error:=wm_session_not_ready}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, Wait(200), '
                    '{error,enoent}=file:read_file(' + term(self.log) + '), '
                    'ok=file:write_file(' + term(marker) + ',<<"current-login">>), '
                    'Ready=fun F(0)->error(managed_login_not_ready); F(N)->'
                    'case erm_tmux:status() of #{phase:=ready}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, Ready(500), gen_server:stop(Pid)')
        self.assertEqual(set(self.sessions("outer")), {"main"})
        commands = [json.loads(line) for line in hc_log.read_text().splitlines()]
        self.assertIn(["setenv", "ERM_TMUX_OUTER_SOCKET", str(self.sockets / "tmux_outer_socket")], commands)
        self.assertIn(["setenv", "ERM_TMUX_INNER_SOCKET", str(self.sockets / "tmux_inner_socket")], commands)
        self.assertIn(["setenv", "ERM_TMUX_PATH", self.options["tmux_path"]], commands)

    def test_managed_login_defaults_match_supplied_desktop_terminal_names(self):
        self.env["ERM_MANAGED_SESSION"] = "1"
        self.erlang('["term0","term1","term2"]=maps:get(sessions,erm_tmux:options()), '
                    'application:set_env(erm,tmux,#{sessions=>["custom"]}), '
                    '["custom"]=maps:get(sessions,erm_tmux:options()), '
                    '{error,managed_session_token_unavailable}=erm_tmux:ready_environment(#{use_erm_display=>false})')
        self.assertFalse(self.log.exists())

    def test_sync_during_initialization_applies_the_new_configuration(self):
        self.env["TMUX_WORKSPACE_FIXTURE_DELAY"] = "0.12"
        config = dict(self.options, enabled=True, launch_terminals=False, use_erm_display=False)
        updated = dict(config, sessions=["replacement"])
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    '{ok,Pid}=erm_tmux:start_link(), '
                    'Started=fun F(0)->error(job_not_started); F(N)->'
                    'case maps:get(job,sys:get_state(Pid)) of undefined->timer:sleep(5),F(N-1); '
                    '_ -> ok end end, Started(200), '
                    'application:set_env(erm,tmux,' + term(updated) + '), erm_tmux:sync(), '
                    'Wait=fun F(0)->error(updated_configuration_not_applied); F(N)->'
                    'case erm_tmux:status() of #{phase:=ready,outer_sessions:=["replacement"]}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, Wait(1000), gen_server:stop(Pid)')
        self.assertIn("main", self.sessions("outer"))
        self.assertIn("replacement", self.sessions("outer"))
        self.assertIn("replacement", self.sessions("inner"))

    def test_killing_service_during_initialization_does_not_orphan_its_job(self):
        self.env["TMUX_WORKSPACE_FIXTURE_DELAY"] = "0.5"
        config = dict(self.options, enabled=True, launch_terminals=False, use_erm_display=False)
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    '{ok,Pid}=erm_tmux:start_link(), unlink(Pid), '
                    'Started=fun F(0)->error(job_not_started); F(N)->'
                    'case maps:get(job,sys:get_state(Pid)) of undefined->timer:sleep(5),F(N-1); '
                    '{_,Job,_,_}->Job end end, Job=Started(200), Ref=monitor(process,Job), '
                    'exit(Pid,kill), '
                    "receive {'DOWN',Ref,process,Job,_}->ok after 200->error(orphan_initializer) end, "
                    'false=is_process_alive(Job)')

    def test_duplicate_hlwm_requests_launch_one_terminal_on_the_shared_socket(self):
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "herbstclient").symlink_to(os.environ["TMUX_HC_FIXTURE_SCRIPT"])
        self.env["PATH"] = str(bin_dir) + os.pathsep + self.env["PATH"]
        self.env.update(DISPLAY=":88", TMUX="stale-nested-tmux", TMUX_PANE="%old")
        terminal_log = self.root / "terminals.jsonl"
        self.env["TMUX_TERMINAL_FIXTURE_LOG"] = str(terminal_log)
        config = dict(self.options, enabled=True, use_erm_display=False,
                      terminal_path=os.environ["TMUX_TERMINAL_FIXTURE_SCRIPT"])
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    'ok=hlwm_events:ensure_tmux_terminal("main"), '
                    'ok=hlwm_events:ensure_tmux_terminal("main"), '
                    'timer:sleep(150), {ok,Service}=erm_tmux:start_link(), '
                    'Wait=fun F(0)->error(terminal_marked_ready_before_wm_client); F(N)->'
                    'case erm_tmux:status() of '
                    '#{phase:=waiting,pending_terminals:=["main"],'
                    'last_error:={terminal_launch_failed,_}}->ok; '
                    '_ -> timer:sleep(10),F(N-1) end end, Wait(500), '
                    'gen_server:stop(Service), gen_server:stop(whereis(hlwm_events))')
        launches = [json.loads(line) for line in terminal_log.read_text().splitlines()]
        self.assertEqual(len(launches), 1)
        args = launches[0]["args"]
        executable = self.options["tmux_path"]
        self.assertEqual(args[args.index("-e") + 1], executable)
        self.assertEqual(args[args.index("-S") + 1], str(self.sockets / "tmux_outer_socket"))
        self.assertNotIn("-L", args)
        self.assertNotIn("new-session", args)
        self.assertEqual(args[args.index("-t", args.index("-e")) + 1], "=main")
        self.assertIn("-E", args)
        self.assertEqual(launches[0]["environment"]["DISPLAY"], ":88")
        self.assertIsNone(launches[0]["environment"]["TMUX"])
        self.assertIsNone(launches[0]["environment"]["TMUX_PANE"])

    def test_xterm_uses_correct_title_class_and_nested_attachment_arguments(self):
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "herbstclient").symlink_to(os.environ["TMUX_HC_FIXTURE_SCRIPT"])
        self.env["PATH"] = str(bin_dir) + os.pathsep + self.env["PATH"]
        terminal_log = self.root / "terminals.jsonl"
        self.env.update(DISPLAY=":88", TMUX_TERMINAL_FIXTURE_LOG=str(terminal_log))
        for terminal in ("xterm", "uxterm"):
            (bin_dir / terminal).symlink_to(os.environ["TMUX_TERMINAL_FIXTURE_SCRIPT"])
            for custom in ([], ["-tn", "xterm-direct", "-fs", "15"]):
                with self.subTest(terminal=terminal, terminal_args=custom):
                    terminal_log.unlink(missing_ok=True)
                    config = dict(self.options, enabled=True, use_erm_display=False,
                                  terminal_path=str(bin_dir / terminal), terminal_args=custom)
                    self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                                'ok=hlwm_events:launch_st_tmux("main"), timer:sleep(100)')
                    launches = [json.loads(line) for line in terminal_log.read_text().splitlines()]
                    self.assertEqual(len(launches), 1)
                    args = launches[0]["args"]
                    self.assertEqual(args[:12], ["-tn", "xterm-256color", "-fa", "Hack", "-fs", "12",
                                                "-T", "main", "-name", "main", "-class", "main"])
                    # User terminal arguments remain later than the defaults,
                    # so explicit terminal type/font choices retain precedence.
                    self.assertEqual(args[12:args.index("-e")], custom)
                    self.assertEqual(args[args.index("-e") + 1], self.options["tmux_path"])
                    self.assertEqual(args[-4:], ["attach-session", "-E", "-t", "=main"])

    def test_default_terminal_prefers_installed_st_then_packaged_xterm(self):
        bin_dir = self.root / "terminal-bin"
        bin_dir.mkdir()
        self.env["TMUX_TEST_TERMINAL_BIN"] = str(bin_dir)
        self.erlang('true=os:putenv("PATH",os:getenv("TMUX_TEST_TERMINAL_BIN")), '
                    '"xterm"=maps:get(terminal_path,tmux_py:default_opts())')
        (bin_dir / "st").symlink_to(os.environ["TMUX_TERMINAL_FIXTURE_SCRIPT"])
        self.erlang('true=os:putenv("PATH",os:getenv("TMUX_TEST_TERMINAL_BIN")), '
                    '"st"=maps:get(terminal_path,tmux_py:default_opts())')

    def test_live_terminal_is_not_duplicated_after_the_launch_cooldown(self):
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        (bin_dir / "herbstclient").symlink_to(os.environ["TMUX_HC_FIXTURE_SCRIPT"])
        self.env["PATH"] = str(bin_dir) + os.pathsep + self.env["PATH"]
        terminal_log = self.root / "terminals.jsonl"
        self.env.update(TMUX_TERMINAL_FIXTURE_LOG=str(terminal_log), TMUX_TERMINAL_FIXTURE_HOLD="8")
        config = dict(self.options, enabled=True, use_erm_display=False,
                      terminal_path=os.environ["TMUX_TERMINAL_FIXTURE_SCRIPT"])
        self.erlang('application:set_env(erm,tmux,' + term(config) + '), '
                    'ok=hlwm_events:ensure_tmux_terminal("main"), timer:sleep(5200), '
                    'ok=hlwm_events:ensure_tmux_terminal("main"), timer:sleep(100), '
                    'gen_server:stop(whereis(hlwm_events))')
        launches = terminal_log.read_text().splitlines()
        self.assertEqual(len(launches), 1)

    def test_terminal_receives_current_environment_overrides(self):
        terminal_log = self.root / "terminals.jsonl"
        self.env.update(TMUX_TERMINAL_FIXTURE_LOG=str(terminal_log), DISPLAY=":stale",
                        XAUTHORITY="/stale/authority", TMUX="stale-parent", TMUX_PANE="%old")
        options = dict(self.options, terminal_path=os.environ["TMUX_TERMINAL_FIXTURE_SCRIPT"],
                       environment={"DISPLAY": ":99", "XAUTHORITY": str(self.home / "current-authority")})
        self.erlang('{ok,Port}=tmux_py:attach("outer","main",' + term(options) + '), '
                    'true=is_port(Port), timer:sleep(100)')
        launch = json.loads(terminal_log.read_text().splitlines()[0])
        self.assertEqual(launch["environment"]["DISPLAY"], ":99")
        self.assertEqual(launch["environment"]["XAUTHORITY"], str(self.home / "current-authority"))
        self.assertIsNone(launch["environment"]["TMUX"])
        self.assertIsNone(launch["environment"]["TMUX_PANE"])

    def test_remote_status_and_local_ssh_marker_cleanup_are_preserved(self):
        self.initialize()
        local_events = self.events()
        self.assertTrue(any(event["kind"] == "command" and "status-right" in event["tokens"]
                            and "fg=black,bg=green" in event["tokens"][-1]
                            for event in local_events))
        self.assertTrue(any(event["kind"] == "command" and event["tokens"][0] == "set-environment"
                            and "-u" in event["tokens"] and "SSH_HOST_STR" in event["tokens"]
                            for event in local_events))
        previous = len(local_events)
        self.options["remote"] = True
        self.initialize()
        remote_events = self.events()[previous:]
        self.assertTrue(any(event["kind"] == "command" and "status-right" in event["tokens"]
                            and "fg=white,bg=red" in event["tokens"][-1]
                            for event in remote_events))
        self.assertFalse(any(event["kind"] == "command" and "SSH_HOST_STR" in event["tokens"]
                             for event in remote_events))

    def test_invalid_names_paths_and_non_socket_endpoint_fail_before_launch(self):
        options = term(self.options)
        self.erlang('{error,_}=tmux_py:connection_opts("bad/server",' + options + '), '
                    '{error,_}=tmux_py:start("outer","bad:name",' + options + ')')
        missing = dict(self.options, windows_config=str(self.root / "absent.yml"))
        self.erlang('{error,_}=tmux_py:initialize(' + term(missing) + ')')
        endpoint = self.sockets / "tmux_outer_socket"
        endpoint.write_text("ordinary file: must never be passed as a socket")
        self.erlang('{error,_}=tmux_py:connection_opts("outer",' + options + ')')
        self.assertFalse(self.log.exists())

    def test_custom_tmpdir_ignores_named_socket_candidate(self):
        named = self.root / "named" / ("tmux-" + str(os.getuid()))
        named.mkdir(parents=True)
        os.mknod(named / "outer", stat.S_IFSOCK | 0o600)
        expected = term(self.sockets / "tmux_outer_socket")
        self.erlang('{ok,C}=tmux_py:connection_opts("outer",' + term(self.options) + '), '
                    + expected + '=maps:get(socket_path,C)')

    def test_existing_named_server_is_reused_and_dual_servers_are_rejected(self):
        name = "ermtest-" + self.root.name
        named_parent = self.root / "named" / ("tmux-" + str(os.getuid()))
        named_parent.mkdir(parents=True, mode=0o700)
        named = named_parent / name
        legacy = Path("/tmp") / ("tmux_" + name + "_socket")
        self.addCleanup(lambda: legacy.unlink(missing_ok=True))
        os.mknod(named, stat.S_IFSOCK | 0o600)
        options = dict(self.options, tmpdir="/tmp")
        self.erlang('{ok,C}=tmux_py:connection_opts(' + term(name) + ',' + term(options) + '), '
                    + term(named) + '=maps:get(socket_path,C)')
        os.mknod(legacy, stat.S_IFSOCK | 0o600)
        self.erlang('{error,{ambiguous_tmux_servers,_,_}}=tmux_py:connection_opts('
                    + term(name) + ',' + term(options) + ')')
        explicit = dict(options, socket_path=str(named))
        self.erlang('{ok,C}=tmux_py:connection_opts(' + term(name) + ',' + term(explicit) + '), '
                    + term(named) + '=maps:get(socket_path,C)')

    def test_separate_server_units_survive_erm_reconcile_and_use_no_start_clients(self):
        self.options["systemd_servers"] = True
        self.initialize(twice=True)
        owners = [json.loads(line) for line in self.owner_log.read_text().splitlines()]
        self.assertEqual(len(owners), 2)
        self.assertEqual({args[args.index("--socket") + 1] for args in owners},
                         {str(self.sockets / "tmux_inner_socket"), str(self.sockets / "tmux_outer_socket")})
        self.assertEqual(len({next(a for a in args if a.startswith("--unit=")) for args in owners}), 2)
        for args in owners:
            self.assertIn("--user", args)
            self.assertIn("--property=PartOf=graphical-session.target", args)
            self.assertIn("--property=KillMode=control-group", args)
            self.assertIn("--property=Type=exec", args)
            self.assertIn("--property=UMask=0077", args)
            self.assertEqual(args[args.index("--") + 1], self.options["server_helper_path"])
            self.assertEqual(args[args.index("--tmux") + 1], self.options["tmux_path"])
        peer_calls = [event["args"] for event in self.events() if event["kind"] == "argv"]
        self.assertTrue(peer_calls)
        self.assertTrue(all("-N" in args for args in peer_calls))
        self.assertIn("'-N'", self.sessions("outer")["main"]["windows"][0]["command"][0])
        self.assertFalse(any("kill" in a for args in owners for a in args))

    def test_existing_server_is_adopted_without_migration_to_a_unit(self):
        self.initialize()
        self.options["systemd_servers"] = True
        self.initialize()
        self.assertFalse(self.owner_log.exists())
        self.assertEqual(len([event for event in self.events() if event["kind"] == "create_session"]), 3)

    def test_refused_owned_sockets_are_recovered_and_live_retry_is_adopted(self):
        self.options["systemd_servers"] = True
        for name in ["inner", "outer"]:
            os.mknod(self.sockets / ("tmux_" + name + "_socket"), stat.S_IFSOCK | 0o600)
        self.initialize(twice=True)
        owners = [json.loads(line) for line in self.owner_log.read_text().splitlines()]
        self.assertEqual(len(owners), 2)
        self.assertEqual(set(self.sessions("inner")), {"code", "logs"})
        self.assertEqual(set(self.sessions("outer")), {"main"})
        self.assertTrue(self.probe_log.exists())
        self.assertEqual(len([event for event in self.events() if event["kind"] == "create_session"]), 3)

    def test_probe_permission_timeout_and_unsupported_errors_never_replace_socket(self):
        self.options["systemd_servers"] = True
        endpoint = self.sockets / "tmux_inner_socket"
        os.mknod(endpoint, stat.S_IFSOCK | 0o600)
        inode = endpoint.stat().st_ino
        for reason in ["eacces", "eperm", "timeout", "enotsup"]:
            with self.subTest(reason=reason):
                Path(str(endpoint) + ".fixture-listener").write_text(reason)
                self.erlang('{error,{workspace_initialization_failed,#{cause:='
                            '{tmux_socket_probe_failed,_,' + reason + '}}}}='
                            'tmux_py:initialize(' + term(self.options) + ')')
                self.assertFalse(self.owner_log.exists())
                self.assertFalse(self.log.exists())
                self.assertEqual(endpoint.stat().st_ino, inode)

    def test_owner_socket_inode_without_accepting_listener_is_not_ready(self):
        self.options["systemd_servers"] = True
        self.env["TMUX_OWNER_FIXTURE_NO_LISTENER"] = "1"
        self.erlang('{error,{workspace_initialization_failed,#{cause:={tmux_server_owner_not_ready,_}}}}='
                    'tmux_py:initialize(' + term(self.options) + ')')
        self.assertTrue((self.sockets / "tmux_inner_socket").exists())
        self.assertTrue(self.owner_log.exists())
        self.assertFalse(self.log.exists())

    def test_standalone_user_service_uses_separate_tmux_units_without_managed_login(self):
        options = self.console_options()
        self.env.update(ERM_USER_SERVICE="1", ERM_USER_LAUNCHER=options["console_launcher"],
                        ERM_USER_RUNTIME_DIR=str(self.root / "runtime"))
        self.assertNotIn("ERM_MANAGED_SESSION", self.env)
        self.initialize(twice=True)
        owners = [json.loads(line) for line in self.owner_log.read_text().splitlines()]
        self.assertEqual(len(owners), 2)
        for args in owners:
            self.assertIn("--user", args)
            self.assertIn("--property=PartOf=graphical-session.target", args)
            self.assertIn("--property=KillMode=control-group", args)
        peer_calls = [event["args"] for event in self.events() if event["kind"] == "argv"]
        self.assertTrue(all("-N" in args for args in peer_calls))
        self.assertFalse(any("start" in args or "restart" in args for args in owners))

    def test_owner_failure_never_falls_back_to_an_erm_owned_server(self):
        self.options["systemd_servers"] = True
        self.env["TMUX_OWNER_FIXTURE_FAIL"] = "1"
        self.erlang('{error,{workspace_initialization_failed,#{cause:={tmux_server_owner_failed,_,_}}}}='
                    'tmux_py:initialize(' + term(self.options) + ')')
        self.assertTrue(self.owner_log.exists())
        self.assertFalse(self.log.exists())
        self.assertFalse(self.state.exists())

    def test_owner_success_without_socket_does_not_create_a_fallback_server(self):
        self.options["systemd_servers"] = True
        self.env["TMUX_OWNER_FIXTURE_NO_SOCKET"] = "1"
        self.erlang('{error,{workspace_initialization_failed,#{cause:={tmux_server_owner_not_ready,_}}}}='
                    'tmux_py:initialize(' + term(self.options) + ')')
        self.assertTrue(self.owner_log.exists())
        self.assertFalse(self.log.exists())
        self.assertFalse(self.state.exists())

    def test_new_default_endpoint_uses_private_user_directory(self):
        (self.root / "named").mkdir()
        name = "ermtest-" + self.root.name
        options = dict(self.options, tmpdir="/tmp")
        expected = self.root / "named" / ("tmux-" + str(os.getuid())) / name
        self.erlang('{ok,C}=tmux_py:connection_opts(' + term(name) + ',' + term(options) + '), '
                    + term(expected) + '=maps:get(socket_path,C)')
        self.assertEqual(stat.S_IMODE(expected.parent.stat().st_mode), 0o700)
        self.assertFalse(expected.exists())
        expected.parent.chmod(0o755)
        self.erlang('{error,{unsafe_tmux_directory,_}}=tmux_py:connection_opts('
                    + term(name) + ',' + term(options) + ')')

    def test_symlink_endpoint_is_rejected(self):
        actual = self.sockets / "actual.sock"
        os.mknod(actual, stat.S_IFSOCK | 0o600)
        (self.sockets / "tmux_outer_socket").symlink_to(actual)
        self.erlang('{error,{unsafe_tmux_socket,_}}=tmux_py:connection_opts("outer",'
                    + term(self.options) + ')')


if __name__ == "__main__":
    unittest.main()
