"""Real Erlang/yamerl integration with a recording, non-executing tmux peer."""
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import unittest


def term(value):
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
        self.env = dict(os.environ, HOME=str(self.home), TMUX_WORKSPACE_FIXTURE_STATE=str(self.state),
                        TMUX_WORKSPACE_FIXTURE_LOG=str(self.log), TMUX_TMPDIR=str(self.root / "named"),
                        ERL_CRASH_DUMP=str(self.root / "erl_crash.dump"))
        self.env.pop("TMUX", None)
        self.options = dict(tmux_path=os.environ["TMUX_WORKSPACE_FIXTURE_SCRIPT"],
                            windows_config=str(self.yaml), tmpdir=str(self.sockets))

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
        named_parent.mkdir(parents=True)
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

    def test_symlink_endpoint_is_rejected(self):
        actual = self.sockets / "actual.sock"
        os.mknod(actual, stat.S_IFSOCK | 0o600)
        (self.sockets / "tmux_outer_socket").symlink_to(actual)
        self.erlang('{error,{unsafe_tmux_socket,_}}=tmux_py:connection_opts("outer",'
                    + term(self.options) + ')')


if __name__ == "__main__":
    unittest.main()
