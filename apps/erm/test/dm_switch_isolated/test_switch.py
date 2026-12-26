"""Run with python3 test_switch.py. Compiles and invokes the real Erlang switch module."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


HERE = Path(__file__).resolve().parent
SRC = HERE.parents[1] / "src"
UID = os.getuid()
OTHER_UID = max(UID + 1, 1001)


def session(sid, user, uid, vt, *, active=False, locked=False, **properties):
    return dict({
        "Id": sid, "Name": user, "User": str(uid), "Seat": "seat0", "VTNr": str(vt),
        "Remote": "no", "Active": "yes" if active else "no",
        "State": "active" if active else "online", "Class": "user", "Type": "x11",
        "Service": "greetd", "LockedHint": "yes" if locked else "no",
    }, **properties)


def greeter(sid, uid, vt, *, active=False):
    name = "erm-greeter" if vt == 1 else "erm-greeter-alt"
    return session(sid, name, uid, vt, active=active, Class="greeter", Service="greetd-greeter")


class SwitchTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.build.cleanup)
        release = Path(cls.build.name) / "erm-1"
        cls.ebin = release / "ebin"
        cls.ebin.mkdir(parents=True)
        (cls.ebin / "erm.app").write_text('{application,erm,[{vsn,"1"},{modules,[]}]}.' + "\n")
        subprocess.run(["erlc", "-Werror", "-o", cls.ebin, SRC / "erm_dm_switch.erl",
                        SRC / "erm_dm_config.erl", SRC / "erm_dm_ops.erl"], check=True)
        lock = release / "priv/herbstluftwm/bin/erm-switch-lock"
        lock.parent.mkdir(parents=True)
        lock.symlink_to(HERE / "fake_command.py")
        cls.bin = release / "bin"
        cls.bin.mkdir()
        for cmd in ("loginctl", "systemctl", "xprop", "busctl"):
            (cls.bin / cmd).symlink_to(HERE / "fake_command.py")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = dict(os.environ, ERM_SWITCH_TEST_DIR=temp.name,
                        PATH=f"{self.bin}:{os.environ['PATH']}",
                        DISPLAY=":0", XAUTHORITY=str(self.root / "authority"),
                        XDG_SESSION_ID="untrusted-inherited-id", XDG_SEAT="seat9")
        (self.root / "authority").touch(mode=0o600)
        self.source = session("c1", "alice", UID, 1, active=True)
        self.target = session("c8", "bob", OTHER_UID, 8, locked=True)
        self.seat(self.source, self.target)

    def seat(self, source, *others, **options):
        self.state = dict(source=source["Id"], sessions={s["Id"]: s for s in (source, *others)},
                          xvt=source["VTNr"], service=True)
        self.state["proofs"] = {s["Id"]: s["LockedHint"] == "yes" for s in (source, *others)}
        self.state.update(options)

    def invoke(self, expression, expected):
        # 'expected' is an Erlang pattern e.g. {error,_}. The VM fails the test
        # on a crash, on an unexpected result, or on an unsupported command.
        calls = self.root / "calls.jsonl"
        calls.unlink(missing_ok=True)
        (self.root / "state.json").write_text(json.dumps(self.state))
        evaluation = (f'case ({expression}) of {expected} -> halt(0); '
                      'Other -> io:format("Unexpected result: ~p~n", [Other]), halt(1) end.')
        run = subprocess.run(["erl", "+S", "2:2", "-noshell", "-noinput", "-pa", self.ebin,
                              "-eval", evaluation], env=self.env, cwd=self.root,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30)
        self.calls = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        self.assertEqual(0, run.returncode, f"{run.stdout}\ncalls: {self.calls}")
        unexpected = self.root / "unexpected"
        self.assertFalse(unexpected.exists(), unexpected.read_text() if unexpected.exists() else "")

    def effects(self):
        return [cmd for cmd in self.calls if cmd[0] == "busctl" or
                (cmd[0] == "erm-switch-lock" and cmd[1:2] != ["--check"])]

    def assert_handoff(self, method, *target, lock=True):
        calls = self.effects()
        self.assertEqual((["erm-switch-lock"] if lock else []) + ["busctl"], [c[0] for c in calls])
        message = calls[-1]
        self.assertIn("--system", message)
        self.assertIn("org.freedesktop.login1", message)
        self.assertEqual([method, *target], message[message.index(method):])

    def test_switch_to_vacant_secondary_vt(self):
        self.seat(self.source)
        self.invoke("erm_dm_switch:switch()", "ok")
        self.assert_handoff("SwitchTo", "u", "8")

    def test_switch_to_secondary_greeter(self):
        self.seat(self.source, greeter("c8", OTHER_UID, 8))
        self.invoke("erm_dm_switch:switch()", "ok")
        self.assert_handoff("ActivateSessionOnSeat", "ss", "c8", "seat0")

    def test_bob_can_resume_parked_alice(self):
        bob = session("c8", "bob", UID, 8, active=True)
        alice = session("c1", "alice", OTHER_UID, 1, locked=True)
        self.seat(bob, alice)
        self.invoke('erm_dm_switch:targets()', '{ok,[{<<"c1">>,<<"alice">>}]}')
        self.assertEqual([], self.effects())
        self.invoke('erm_dm_switch:switch(<<"c1">>)', 'ok')
        self.assert_handoff("ActivateSessionOnSeat", "ss", "c1", "seat0")

    def test_refuse_failed_lock_or_activation(self):
        self.state["lock_error"] = True
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual(["erm-switch-lock"], [c[0] for c in self.effects()])
        self.state.update(lock_error=False, bus_error=1)
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assert_handoff("ActivateSessionOnSeat", "ss", "c8", "seat0")

    def test_refuse_unavailable_switch_service(self):
        self.seat(self.source, service=False)
        self.invoke("erm_dm_switch:switch()", "{error,_}")
        self.assertEqual([], self.effects())

    def test_refuse_unverified_current_desktop(self):
        for changed in ({"Remote": "yes"}, {"Seat": "seat1"}, {"User": str(OTHER_UID)},
                        {"VTNr": "2"}, {"Active": "no"}):
            with self.subTest(changed=changed):
                self.seat(dict(self.source, **changed), self.target)
                self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
                self.assertEqual([], self.effects())
        self.seat(self.source, self.target, xvt="8")
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual([], self.effects())

    def test_reject_unsuitable_targets(self):
        for changed in ({"Seat": "seat1"}, {"Remote": "yes"}, {"LockedHint": "no"},
                        {"State": "closing"}, {"Id": "c99"}):
            with self.subTest(changed=changed):
                self.seat(self.source, self.target)
                self.state["sessions"]["c8"] = dict(self.target, **changed)
                self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
                self.assertFalse(any(c[0] == "busctl" for c in self.calls))

    def test_session_unlocked_while_origin_locks(self):
        self.state["after_lock"] = {"c8": dict(self.target, LockedHint="no")}
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual(["erm-switch-lock"], [c[0] for c in self.effects()])

    def test_source_hint_must_confirm_the_lock(self):
        self.state["after_lock"] = {"c1": self.source}
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual(["erm-switch-lock"], [c[0] for c in self.effects()])

    def test_stale_locked_hint_cannot_expose_a_desktop(self):
        self.state["proofs"]["c8"] = False
        self.invoke("erm_dm_switch:targets()", "{ok,[]}")
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual([], self.effects())
        self.seat(greeter("c1", UID, 1, active=True), self.target, proofs={"c8": False})
        self.invoke('erm_dm_switch:greeter_action(<<"bob">>)', "{error,_}")
        self.assertEqual([], self.effects())

    def test_locker_must_still_be_running_on_both_desktops(self):
        for departed in ("c1", "c8"):
            with self.subTest(departed=departed):
                self.state["after_lock_proofs"] = {departed: False}
                self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
                self.assertEqual([["erm-switch-lock", "c1"]], self.effects())

    def test_refuse_same_user_session_on_second_vt(self):
        self.seat(self.source, dict(self.target, User=str(UID), Name="alice"))
        self.invoke('erm_dm_switch:targets()', "{ok,[]}")
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual([], self.effects())

    def test_refuse_stale_menu_target_and_empty_primary_vt(self):
        self.seat(self.source)
        self.invoke('erm_dm_switch:switch(<<"c8">>)', "{error,_}")
        self.assertEqual([], self.effects())
        self.seat(session("c8", "bob", UID, 8, active=True))
        self.invoke("erm_dm_switch:switch()", "{error,_}")
        self.assertEqual([], self.effects())

    def test_greeter_without_companion_keeps_normal_login(self):
        self.seat(greeter("c1", UID, 1, active=True), service=False)
        self.invoke('erm_dm_switch:greeter_action(<<"bob">>)', "new_login")
        self.assertEqual([], self.effects())

    def test_custom_primary_vt_keeps_normal_pam_login(self):
        self.seat(dict(greeter("c1", UID, 1, active=True), VTNr="3"))
        self.invoke('erm_dm_switch:greeter_action(<<"bob">>)', "new_login")
        self.assertEqual([], self.effects())

    def test_greeter_resumes_existing_account(self):
        self.seat(greeter("c8", UID, 8, active=True),
                  session("c1", "alice", OTHER_UID, 1, locked=True))
        self.invoke('erm_dm_switch:greeter_action(<<"alice">>)', "resumed")
        self.assert_handoff("ActivateSessionOnSeat", "ss", "c1", "seat0", lock=False)
        self.invoke('erm_dm_switch:greeter_action(<<"bob">>)', "new_login")
        self.assertEqual([], self.effects())

    def test_closing_session_with_old_lock_hint_allows_pam(self):
        self.seat(greeter("c8", UID, 8, active=True),
                  session("c1", "alice", OTHER_UID, 1, locked=True, State="closing"))
        self.invoke('erm_dm_switch:greeter_action(<<"alice">>)', "new_login")
        self.assertEqual([], self.effects())

    def test_missing_peer_requires_confirmed_removal(self):
        for refresh, expected in [(True, "new_login"), (False, "{error,logind_unavailable}")]:
            self.seat(greeter("c8", UID, 8, active=True),
                      ids=["c8", "c1"], refresh_ids=refresh)
            self.invoke('erm_dm_switch:greeter_action(<<"alice">>)', expected)
            self.assertEqual([], self.effects())

    def test_online_session_without_lock_proof_still_blocks_login(self):
        self.seat(greeter("c8", UID, 8, active=True),
                  session("c1", "alice", OTHER_UID, 1, locked=True))
        self.state["proofs"]["c1"] = False
        self.invoke('erm_dm_switch:greeter_action(<<"alice">>)', "{error,desktop_already_open}")
        self.assertEqual([], self.effects())

    def test_refuse_duplicate_login_for_unlocked_existing_account(self):
        self.seat(greeter("c8", UID, 8, active=True), session("c1", "alice", OTHER_UID, 1))
        self.invoke('erm_dm_switch:greeter_action(<<"alice">>)', "{error,_}")
        self.assertEqual([], self.effects())


if __name__ == "__main__":
    unittest.main()
