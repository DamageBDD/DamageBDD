#!/usr/bin/env python3
"""A two-VT logind seat. Record every external effect for the caller to assert."""
import json
import os
from pathlib import Path
import sys


root = Path(os.environ["ERM_SWITCH_TEST_DIR"])
state_path = root / "state.json"
state = json.loads(state_path.read_text())
name = Path(sys.argv[0]).name
args = sys.argv[1:]
with (root / "calls.jsonl").open("a") as calls:
    print(json.dumps([name, *args]), file=calls)


def unexpected():
    with (root / "unexpected").open("a") as f:
        print([name, *args], file=f)
    sys.exit(2)


if name == "loginctl" and "show-session" in args:
    session_id = args[args.index("show-session") + 1]
    if session_id == "self":
        session_id = state["source"]
    session = state["sessions"].get(session_id)
    if session is None:
        sys.exit(1)
    # loginctl omits unrequested properties, including when several names are
    # given as a comma-separated list to a single --property option.
    properties = []
    for i, arg in enumerate(args):
        if arg.startswith("--property="):
            properties.extend(arg.partition("=")[2].split(","))
        elif arg in ("-p", "--property"):
            properties.extend(args[i + 1].split(","))
    for key, value in session.items():
        if not properties or key in properties:
            print(value if "--value" in args else f"{key}={value}")
elif name == "loginctl" and "show-seat" in args:
    if args[args.index("show-seat") + 1] != "seat0":
        unexpected()
    print(" ".join(state.get("ids", state["sessions"])))
    if state.pop("refresh_ids", False):
        state.pop("ids")
        state_path.write_text(json.dumps(state))
elif name == "xprop" and args == ["-root", "XFree86_VT"]:
    print(f'XFree86_VT(INTEGER) = {state["xvt"]}')
elif name == "systemctl" and "is-active" in args and args[-1] == "erm-greetd-switch.service":
    sys.exit(0 if state["service"] else 3)
elif name == "erm-switch-lock":
    if len(args) == 3 and args[0] == "--check":
        uid, sid = args[1:]
        if state["sessions"].get(sid, {}).get("User") != uid:
            unexpected()
        sys.exit(0 if state["proofs"].get(sid) else 1)
    if args != [state["source"]]:
        unexpected()
    if state.get("lock_error"):
        sys.exit(1)
    state["sessions"][state["source"]]["LockedHint"] = "yes"
    state["sessions"].update(state.get("after_lock", {}))
    state["proofs"][state["source"]] = True
    state["proofs"].update(state.get("after_lock_proofs", {}))
    state_path.write_text(json.dumps(state))
elif name == "busctl" and "call" in args:
    if not ("ActivateSessionOnSeat" in args or "SwitchTo" in args):
        unexpected()
    sys.exit(state.get("bus_error", 0))
else:
    unexpected()
