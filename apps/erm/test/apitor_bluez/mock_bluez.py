"""Exercise real GDBus serialization and cancellation on a private test bus."""
import os
import select
import subprocess
import sys
import threading
import time
import unittest

from gi.repository import Gio, GLib

V = GLib.Variant
OM = "org.freedesktop.DBus.ObjectManager"
PROPS = "org.freedesktop.DBus.Properties"
ADAPTER = "org.bluez.Adapter1"
DEVICE = "org.bluez.Device1"
SERVICE = "org.bluez.GattService1"
CHAR = "org.bluez.GattCharacteristic1"
POLKIT = "org.freedesktop.PolicyKit1"
AUTHORITY = POLKIT + ".Authority"
SYSTEMD = "org.freedesktop.systemd1"
ACTION = "org.damagebdd.erm.apitor.run"
MAC = "AA:BB:CC:DD:EE:FF"
NAME = "ApitorTJ_test"
HCI = "/org/bluez/hci0"
ROBOT = HCI + "/dev_" + MAC.replace(":", "_")
OTHER = HCI + "/dev_11_22_33_44_55_66"
SVC = ROBOT + "/service0010"
TX, RX = SVC + "/char0011", SVC + "/char0013"
AUTH = b"\x55\xaa\x11\x20Cn5AtgZLJvqr8cDz"
STOP = bytes.fromhex("55 aa 03 10 00 00")
M1 = bytes.fromhex("55 aa 03 06 02 01")
M2 = bytes.fromhex("55 aa 03 07 01 03")
RED = bytes.fromhex("55 aa 04 04 01 00 00")
OFF = bytes.fromhex("55 aa 04 04 00 00 00")
INTERFACES = Gio.DBusNodeInfo.new_for_xml(f"""
<node>
  <interface name="{AUTHORITY}">
    <method name="CheckAuthorization">
      <arg type="(sa{{sv}})"/><arg type="s"/><arg type="a{{ss}}"/><arg type="u"/><arg type="s"/>
      <arg type="(bba{{ss}})" direction="out"/>
    </method>
    <method name="CancelCheckAuthorization"><arg type="s"/></method>
  </interface>
  <interface name="{SYSTEMD}.Manager">
    <method name="StartUnit"><arg type="s"/><arg type="s"/><arg type="o" direction="out"/></method>
  </interface>
  <interface name="{PROPS}">
    <method name="Set"><arg type="s"/><arg type="s"/><arg type="v"/></method>
  </interface>
  <interface name="{OM}">
    <method name="GetManagedObjects"><arg type="a{{oa{{sa{{sv}}}}}}" direction="out"/></method>
  </interface>
  <interface name="{ADAPTER}">
    <method name="SetDiscoveryFilter"><arg type="a{{sv}}"/></method>
    <method name="StartDiscovery"/><method name="StopDiscovery"/>
  </interface>
  <interface name="{DEVICE}">
    <method name="Connect"/><method name="Disconnect"/>
    <property name="Connected" type="b" access="read"/>
    <property name="ServicesResolved" type="b" access="read"/>
  </interface>
  <interface name="{CHAR}">
    <method name="StartNotify"/><method name="StopNotify"/>
    <method name="WriteValue"><arg type="ay"/><arg type="a{{sv}}"/></method>
  </interface>
</node>""")


def uuid(short):
    return V("s", "0000" + short + "-0000-1000-8000-00805f9b34fb")


def device(name, address):
    return {DEVICE: dict(Adapter=V("o", HCI), Name=V("s", name), Address=V("s", address),
                         RSSI=V("n", -62), Connected=V("b", False), ServicesResolved=V("b", False))}


def own(bus, service, enabled=True):
    name = "org.freedesktop.DBus"
    method = "RequestName" if enabled else "ReleaseName"
    args = V("(su)", (service, 4)) if enabled else V("(s)", (service,))
    reply = bus.call_sync(name, "/org/freedesktop/DBus", name, method, args,
                          GLib.VariantType.new("(u)"), Gio.DBusCallFlags.NONE, 2000, None)
    if reply.unpack()[0] not in ((1, 4) if enabled else (1,)):
        raise RuntimeError(f"failed {method} for {service} on private bus")


class BlueZ:
    def __init__(self):
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        self.objects = {
            HCI: {ADAPTER: dict(Powered=V("b", True))},
            ROBOT: device(NAME, MAC),
            OTHER: device("Unrelated", "11:22:33:44:55:66"),
            SVC: {SERVICE: dict(Device=V("o", ROBOT), UUID=uuid("f0ff"))},
            TX: {CHAR: dict(Service=V("o", SVC), UUID=uuid("f001"),
                            Flags=V("as", ["write-without-response"]))},
            RX: {CHAR: dict(Service=V("o", SVC), UUID=uuid("f002"), Flags=V("as", ["notify"]))},
        }
        self.log = []
        self.fault = None
        self.checks = []
        self.approved = set()
        self.prompt = threading.Event()
        self.cancelled = threading.Event()
        self.pending = None
        self.motor = threading.Event()
        self.errors = []
        endpoints = [("/", OM), (HCI, ADAPTER), (HCI, PROPS), (ROBOT, DEVICE), (TX, CHAR), (RX, CHAR),
                     ("/org/freedesktop/PolicyKit1/Authority", AUTHORITY),
                     ("/org/freedesktop/systemd1", SYSTEMD + ".Manager")]
        register = getattr(self.bus, "register_object_with_closures2", self.bus.register_object)
        self.ids = [register(path, INTERFACES.lookup_interface(iface), self.call, self.read, None)
                    for path, iface in endpoints]

    def close(self):
        if self.pending is not None:
            self.pending.return_value(V("((bba{ss}))", ((False, False, {}),)))
            self.pending = None
        for index in self.ids:
            self.bus.unregister_object(index)

    def read(self, _bus, _sender, path, iface, name):
        return self.objects[path][iface][name]

    def signal(self, path, iface, **values):
        self.objects[path][iface].update(values)
        self.bus.emit_signal(None, path, PROPS, "PropertiesChanged",
                             V("(sa{sv}as)", (iface, values, [])))

    def policy(self, sender, method, params, invocation):
        if method == "CancelCheckAuthorization":
            if self.checks[-1] != (sender, 1, params.unpack()[0]):
                raise ValueError("cancellation must target the pending interactive request")
            if self.pending is None:
                invocation.return_dbus_error(POLKIT + ".Error.Failed", "prompt already closed")
                return
            invocation.return_value(None)
            # Race a late affirmative reply against the abort.
            self.pending.return_value(V("((bba{ss}))", ((True, False, {}),)))
            self.pending = None
            self.cancelled.set()
            return
        subject, action, details, flags, token = params.unpack()
        if subject != ("system-bus-name", {"name": sender}) or action != ACTION or details:
            raise ValueError("incorrect polkit subject, action or details")
        interaction = invocation.get_message().get_flags() & Gio.DBusMessageFlags.ALLOW_INTERACTIVE_AUTHORIZATION
        if bool(interaction) != (flags == 1):
            raise ValueError("only the second polkit check may be interactive")
        self.checks.append((sender, flags, token))
        if (flags, token) == (0, ""):
            data = {"polkit.retains_authorization_after_challenge": "true"} if self.fault == "keep" else {}
            reply = (self.fault == "silent", self.fault not in ("silent", "no_challenge"), data)
        elif flags == 1 and token and self.checks[-2:-1] == [(sender, 0, "")]:
            if self.fault == "pending":
                self.pending = invocation
                self.prompt.set()
                return
            if self.fault in ("no_agent", "cancel"):
                code = "Failed" if self.fault == "no_agent" else "Cancelled"
                invocation.return_dbus_error(POLKIT + ".Error." + code, "mock agent")
                return
            if self.fault in ("temporary_authorization_id", "retains_authorization_after_challenge", "dismissed"):
                reply = (True, False, {"polkit." + self.fault: "true"})
            elif self.fault == "still_challenged":
                reply = (False, True, {})
            elif self.fault == "deny":
                reply = (False, False, {})
            else:
                if self.fault == "changed":
                    self.objects[ROBOT][DEVICE]["Name"] = V("s", "ApitorTJ_other")
                self.approved.add(sender)
                reply = (True, False, {})
        else:
            raise ValueError("interactive check requires a fresh challenge and cancellation ID")
        invocation.return_value(V("((bba{ss}))", (reply,)))

    def setup(self, method, params, invocation):
        flags = invocation.get_message().get_flags()
        if not flags & Gio.DBusMessageFlags.ALLOW_INTERACTIVE_AUTHORIZATION:
            raise ValueError("setup must permit interactive authorization")
        self.log.append(method)
        if method == "StartUnit" and params.unpack() == ("bluetooth.service", "replace"):
            if self.fault == "service_setup":
                invocation.return_dbus_error("org.freedesktop.DBus.Error.AccessDenied", "start denied")
                return
            own(self.bus, "org.bluez")
            invocation.return_value(V("(o)", ("/org/freedesktop/systemd1/job/1",)))
        elif method == "Set" and params.unpack() == (ADAPTER, "Powered", True):
            if self.fault == "power_setup":
                invocation.return_dbus_error("org.bluez.Error.NotAuthorized", "power denied")
                return
            self.signal(HCI, ADAPTER, Powered=V("b", True))
            invocation.return_value(None)
        else:
            raise ValueError("unexpected service or adapter operation")

    def call(self, _bus, sender, path, iface, method, params, invocation):
        try:
            if iface == AUTHORITY:
                return self.policy(sender, method, params, invocation)
            if method in ("StartUnit", "Set"):
                return self.setup(method, params, invocation)
            if iface in (DEVICE, CHAR) and sender not in self.approved:
                raise ValueError("device operation without fresh authorization for this caller")
            if method == "GetManagedObjects":
                invocation.return_value(V("(a{oa{sa{sv}}})", (self.objects,)))
                return
            if method == "WriteValue":
                data, options = params.unpack()
                if path != TX or options.get("type") != "command":
                    raise ValueError("unexpected write path or type")
                frame = bytes(data)
                self.log.append(frame)
                if (self.motor.is_set() and frame == STOP and self.fault == "stop_failed") or (
                        frame == RED and self.fault == "write"):
                    invocation.return_dbus_error("org.bluez.Error.Failed", "mock write failed")
                    return
                if frame[3] in (6, 7):
                    self.motor.set()
                    if self.fault == "low_power":
                        self.signal(RX, CHAR, Value=V("ay", bytes.fromhex("55 aa 05 80 00 00 00 02")))
                    if self.fault == "disconnected":
                        self.signal(ROBOT, DEVICE, Connected=V("b", False))
            else:
                self.log.append(method)
                if method in ("Connect", "Disconnect"):
                    active = V("b", method == "Connect")
                    self.signal(ROBOT, DEVICE, Connected=active, ServicesResolved=active)
                if method == "SetDiscoveryFilter" and params.unpack()[0].get("Transport") != "le":
                    raise ValueError("expected BLE discovery filter")
                if method in ("StartNotify", "StopNotify") and path != RX:
                    raise ValueError("unexpected notify path")
            invocation.return_value(None)
        except Exception as error:
            self.errors.append(str(error))
            invocation.return_dbus_error("org.bluez.Error.Failed", "unexpected mock method")


class Transport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        for service in ("org.bluez", POLKIT, SYSTEMD):
            own(cls.bus, service)
        cls.loop = GLib.MainLoop()
        cls.thread = threading.Thread(target=cls.loop.run, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls):
        cls.loop.quit()
        cls.thread.join(2)

    def setUp(self):
        self.mock = BlueZ()
        self.log = self.mock.log
        self.addCleanup(self.mock.close)

    def tearDown(self):
        self.assertEqual(self.mock.errors, [])

    def without(self, service):
        own(self.bus, service, False)
        self.addCleanup(own, self.bus, service)

    def launch(self, *args):
        p = subprocess.Popen([HELPER, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True)
        self.addCleanup(p.__exit__, None, None, None)
        self.addCleanup(lambda: p.kill() if p.poll() is None else None)
        return p

    def expect(self, p, error=None):
        p.wait(9)
        out = p.stdout.read().splitlines()
        self.assertEqual(p.returncode == 0, error is None, (out, p.stderr.read(), self.log))
        self.assertEqual(out[-1], "DONE" if error is None else "ERROR " + error, (out, self.log))
        return out[:-1]

    def arm(self, plan, name=NAME):
        p = self.launch("supervised", MAC, name, plan)
        for expected in ("APPROVED", "READY"):
            self.assertTrue(select.select([p.stdout], [], [], 7)[0], self.log)
            self.assertEqual(p.stdout.readline().strip(), expected, self.log)
        self.assertEqual(self.log[-4:], ["Connect", "StartNotify", AUTH, STOP])
        return p

    def go(self, plan):
        p = self.arm(plan)
        p.stdin.write("GO\n")
        p.stdin.flush()
        return p

    def test_previous_run_protocol_cannot_connect(self):
        self.expect(self.launch("run", MAC, NAME, "l1"), "protocol")
        self.assertEqual(self.log, [])
        self.assertEqual(self.mock.checks, [])

    def test_scan(self):
        self.assertEqual(self.expect(self.launch("scan")), [f"DEVICE {MAC} {NAME}"])
        self.assertEqual(self.log, ["SetDiscoveryFilter", "StartDiscovery", "StopDiscovery"])
        self.assertEqual(self.mock.checks, [])

    def test_scan_reports_models_and_unnamed_service_only(self):
        second = HCI + "/dev_22_33_44_55_66_77"
        service = HCI + "/dev_33_44_55_66_77_88"
        objects = self.mock.objects
        objects[second] = device("  apitor X/Hub!  ", "22:33:44:55:66:77")
        objects[service] = device("", "33:44:55:66:77:88")
        del objects[service][DEVICE]["Name"]
        objects[service][DEVICE]["UUIDs"] = V("as", [uuid("f0ff").unpack()])
        self.assertCountEqual(self.expect(self.launch("scan")), [
            f"DEVICE {MAC} {NAME}", "DEVICE 22:33:44:55:66:77 apitor_X_Hub_",
            "DEVICE 33:44:55:66:77:88 Unnamed"])
        self.assertEqual(self.log, ["SetDiscoveryFilter", "StartDiscovery", "StopDiscovery"])

    def test_scan_bounds_and_sanitizes_untrusted_names(self):
        self.mock.objects[ROBOT][DEVICE]["Name"] = V("s", "ApitorTJ-ü\n" + "x" * 50)
        expected = "ApitorTJ-___" + "x" * 20
        self.assertEqual(self.expect(self.launch("scan")), [f"DEVICE {MAC} {expected}"])
        self.assertEqual(self.log, ["SetDiscoveryFilter", "StartDiscovery", "StopDiscovery"])

    def test_ignore_cached_device(self):
        del self.mock.objects[ROBOT][DEVICE]["RSSI"]
        self.assertEqual(self.expect(self.launch("scan")), [])
        self.assertEqual(self.log[-1], "StopDiscovery")

    def test_powered_off_adapter(self):
        self.mock.objects[HCI][ADAPTER]["Powered"] = V("b", False)
        self.expect(self.launch("scan"), "no_adapter")
        self.assertEqual(self.log, [])

    def test_scan_cannot_start_bluetooth(self):
        self.without("org.bluez")
        self.expect(self.launch("scan"), "no_bluez")
        self.assertEqual(self.log, [])

    def test_setup_ready_only_discovers(self):
        self.assertEqual(self.expect(self.launch("setup")), ["SETTING scan", f"DEVICE {MAC} {NAME}"])
        self.assertEqual(self.log, ["SetDiscoveryFilter", "StartDiscovery", "StopDiscovery"])
        self.assertEqual(self.mock.checks, [])

    def test_setup_starts_service_then_powers_and_discovers(self):
        self.without("org.bluez")
        self.mock.objects[HCI][ADAPTER]["Powered"] = V("b", False)
        self.assertEqual(self.expect(self.launch("setup")),
                         ["SETTING service", "SETTING power", "SETTING scan", f"DEVICE {MAC} {NAME}"])
        self.assertEqual(self.log, ["StartUnit", "Set", "SetDiscoveryFilter", "StartDiscovery", "StopDiscovery"])
        self.assertEqual(self.mock.checks, [])

    def test_setup_power_denied(self):
        self.mock.objects[HCI][ADAPTER]["Powered"] = V("b", False)
        self.mock.fault = "power_setup"
        self.assertEqual(self.expect(self.launch("setup"), "power_setup"), ["SETTING power"])
        self.assertEqual(self.log, ["Set"])
        self.assertEqual(self.mock.checks, [])

    def test_setup_service_denied(self):
        self.without("org.bluez")
        self.mock.fault = "service_setup"
        self.assertEqual(self.expect(self.launch("setup"), "service_setup"), ["SETTING service"])
        self.assertEqual(self.log, ["StartUnit"])
        self.assertEqual(self.mock.checks, [])

    def test_fresh_approval_for_each_run(self):
        for _ in range(2):
            self.assertEqual(self.expect(self.go("l1")), ["STEP 1"])
        checks = self.mock.checks
        self.assertEqual([flag for _, flag, _ in checks], [0, 1, 0, 1])
        self.assertNotEqual(checks[1][0], checks[3][0])
        self.assertNotEqual(checks[1][2], checks[3][2])
        self.assertEqual(self.log.count(RED), 2)

    def test_approval_refusal_never_connects(self):
        for fault, count in [("silent", 1), ("no_challenge", 1), ("keep", 1), ("deny", 2), ("cancel", 2),
                             ("no_agent", 2), ("still_challenged", 2), ("temporary_authorization_id", 2),
                             ("retains_authorization_after_challenge", 2), ("dismissed", 2)]:
            with self.subTest(reason=fault):
                self.mock.fault = fault
                self.mock.checks.clear()
                expected = "approval_unavailable" if fault in ("no_agent", "still_challenged") else "approval_denied"
                self.assertEqual(self.expect(self.launch("supervised", MAC, NAME, "m121:500"), expected), [])
                self.assertEqual(len(self.mock.checks), count)
                self.assertEqual(self.log, [])

    def test_approval_cannot_transfer_to_changed_hub(self):
        self.mock.fault = "changed"
        self.expect(self.launch("supervised", MAC, NAME, "l1"), "not_found")
        self.assertEqual(len(self.mock.checks), 2)
        self.assertEqual(self.log, [])

    def test_authority_absent(self):
        self.without(POLKIT)
        self.assertEqual(self.expect(self.launch("supervised", MAC, NAME, "l1"), "approval_unavailable"), [])
        self.assertEqual(self.log, [])

    def test_expired_prompt_discards_late_approval(self):
        self.mock.fault = "pending"
        self.assertEqual(self.expect(self.launch("supervised", MAC, NAME, "m121:500"), "approval_timeout"), [])
        self.assertTrue(self.mock.cancelled.wait(1))
        self.assertEqual(self.log, [])

    def test_stop_during_prompt_discards_late_approval(self):
        self.mock.fault = "pending"
        p = self.launch("supervised", MAC, NAME, "m121:500")
        self.assertTrue(self.mock.prompt.wait(2))
        self.assertEqual(self.log, [])
        p.stdin.write("STOP\n")
        p.stdin.flush()
        self.assertEqual(self.expect(p, "stopped"), [])
        self.assertTrue(self.mock.cancelled.wait(1))
        self.assertEqual(self.log, [])

    def test_eof_during_prompt_cancels_approval(self):
        self.mock.fault = "pending"
        p = self.launch("supervised", MAC, NAME, "l1")
        self.assertTrue(self.mock.prompt.wait(2))
        p.stdin.close()
        self.assertEqual(self.expect(p, "stopped"), [])
        self.assertTrue(self.mock.cancelled.wait(1))
        self.assertEqual(self.log, [])

    def test_invalid_plans_never_connect(self):
        for bad in ("", "m311:500", "m101:500", "m114:500", "m111:501", "w0",
                    "l2", "s,", "s,,s", "s," * 16 + "s", "w2000," * 5 + "w500",
                    "m111:1000," * 3 + "m111:500"):
            with self.subTest(bad=bad):
                self.expect(self.launch("supervised", MAC, NAME, bad), "bad_plan")
                self.assertEqual(self.log, [])
                self.assertEqual(self.mock.checks, [])

    def test_wrong_model(self):
        self.mock.objects[OTHER] = device("ApitorX", "11:22:33:44:55:66")
        self.expect(self.launch("supervised", "11:22:33:44:55:66", "ApitorX", "l1"), "not_found")
        self.assertEqual(self.log, [])
        self.assertEqual(self.mock.checks, [])

    def test_unnamed_service_cannot_run(self):
        obj = self.mock.objects[ROBOT][DEVICE]
        obj["UUIDs"] = V("as", [uuid("f0ff").unpack()])
        del obj["Name"]
        self.expect(self.launch("supervised", MAC, "Unnamed", "m121:500"), "not_found")
        self.assertEqual(self.log, [])
        self.assertEqual(self.mock.checks, [])

    def test_name_changed_before_connect(self):
        self.mock.objects[ROBOT][DEVICE]["Name"] = V("s", "ApitorTJ_another")
        self.expect(self.launch("supervised", MAC, NAME, "m121:500"), "not_found")
        self.assertEqual(self.log, [])
        self.assertEqual(self.mock.checks, [])

    def test_trimmed_case_insensitive_model(self):
        self.mock.objects[ROBOT][DEVICE]["Name"] = V("s", "  aPiTorTJ lab  ")
        p = self.arm("l1", "aPiTorTJ_lab")
        p.stdin.write("STOP\n")
        p.stdin.flush()
        self.expect(p, "stopped")
        self.assertNotIn(RED, self.log)

    def test_ambiguous_hub(self):
        self.mock.objects[OTHER] = device(NAME, MAC)
        self.expect(self.launch("supervised", MAC, NAME, "l1"), "ambiguous")
        self.assertEqual(self.log, [])
        self.assertEqual(self.mock.checks, [])

    def test_bad_address(self):
        self.expect(self.launch("supervised", "AA:BB:CC:DD:EE:ZZ", NAME, "l1"), "bad_address")
        self.assertEqual(self.log, [])

    def test_wrong_service_owner(self):
        self.mock.objects[SVC][SERVICE]["Device"] = V("o", OTHER)
        self.expect(self.launch("supervised", MAC, NAME, "m121:500"), "service")
        self.assertEqual(self.log, ["Connect", "Disconnect"])

    def test_wrong_characteristic_flags(self):
        self.mock.objects[TX][CHAR]["Flags"] = V("as", ["read"])
        self.expect(self.launch("supervised", MAC, NAME, "m121:500"), "service")
        self.assertEqual(self.log, ["Connect", "Disconnect"])

    def test_already_connected(self):
        self.mock.objects[ROBOT][DEVICE]["Connected"] = V("b", True)
        self.expect(self.launch("supervised", MAC, NAME, "l1"), "busy")
        self.assertEqual(self.log, [])
        self.assertEqual(self.mock.checks, [])

    def test_full_sequence(self):
        p = self.go("l1,w500,m121:500,m213:500,l0,s")
        out = self.expect(p)
        self.assertEqual(out, ["STEP %d" % n for n in range(1, 7)])
        self.assertEqual(self.log[:10], ["Connect", "StartNotify", AUTH, STOP,
                                          RED, M1, STOP, M2, STOP, OFF])
        self.assertIn(STOP, self.log[10:])
        self.assertEqual(self.log[-2:], ["StopNotify", "Disconnect"])

    def test_no_go_expires(self):
        self.expect(self.arm("m121:500"), "expired")
        self.assertNotIn(M1, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])

    def test_early_go_refused(self):
        p = self.launch("supervised", MAC, NAME, "m121:500")
        p.stdin.write("GO\n")
        p.stdin.flush()
        self.expect(p, "protocol")
        self.assertNotIn(M1, self.log)

    def test_changed_hub_while_awaiting_go(self):
        p = self.arm("m121:500")
        self.mock.objects[ROBOT][DEVICE]["Name"] = V("s", "ApitorTJ_other")
        p.stdin.write("GO\n")
        p.stdin.flush()
        self.expect(p, "disconnected")
        self.assertNotIn(M1, self.log)

    def test_changed_gatt_while_awaiting_go(self):
        p = self.arm("m121:500")
        self.mock.objects[RX][CHAR]["Service"] = V("o", OTHER)
        p.stdin.write("GO\n")
        p.stdin.flush()
        self.expect(p, "service")
        self.assertNotIn(M1, self.log)

    def test_cancel_before_go(self):
        p = self.arm("m121:500")
        p.stdin.write("STOP\n")
        p.stdin.flush()
        self.expect(p, "stopped")
        self.assertNotIn(M1, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])

    def test_led_mapping(self):
        self.expect(self.go("l1,l3,l4,l6,l0"))
        self.assertEqual(self.log[4:9], [bytes([85, 170, 4, 4, c, 0, 0])
                                         for c in (1, 3, 4, 6, 0)])

    def test_cancel_active_pulse(self):
        p = self.go("m121:1000,l1")
        self.assertTrue(self.mock.motor.wait(2))
        start = time.monotonic()
        p.stdin.write("STOP\n")
        p.stdin.flush()
        self.expect(p, "stopped")
        self.assertLess(time.monotonic() - start, 0.85)
        self.assertNotIn(RED, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])

    def test_parent_lost(self):
        p = self.go("m121:1000,l1")
        self.assertTrue(self.mock.motor.wait(2))
        p.stdin.close()
        self.expect(p, "stopped")
        self.assertNotIn(RED, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])

    def test_sigterm(self):
        p = self.go("m121:1000,l1")
        self.assertTrue(self.mock.motor.wait(2))
        p.terminate()
        self.expect(p, "stopped")
        self.assertNotIn(RED, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])

    def test_low_battery(self):
        self.mock.fault = "low_power"
        self.expect(self.go("m121:500,l1"), "low_power")
        self.assertNotIn(RED, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])

    def test_disconnected(self):
        self.mock.fault = "disconnected"
        self.expect(self.go("m121:500,l1"), "disconnected")
        self.assertNotIn(RED, self.log)
        self.assertIn(STOP, self.log[self.log.index(M1)+1:])

    def test_stop_write_failure(self):
        self.mock.fault = "stop_failed"
        self.expect(self.go("m121:500,l1"), "stop_failed")
        self.assertNotIn(RED, self.log)
        self.assertIn(STOP, self.log[self.log.index(M1)+1:])

    def test_write_error(self):
        self.mock.fault = "write"
        self.expect(self.go("l1,m121:500"), "write")
        self.assertNotIn(M1, self.log)
        self.assertEqual(self.log[-3:], [STOP, "StopNotify", "Disconnect"])


if __name__ == "__main__":
    HELPER = sys.argv.pop(1)
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS") or not os.environ.get(
            "DBUS_SYSTEM_BUS_ADDRESS", "").endswith("/no-system-bus"):
        sys.exit("Use run.sh with a private D-Bus session")
    unittest.main(verbosity=2)
