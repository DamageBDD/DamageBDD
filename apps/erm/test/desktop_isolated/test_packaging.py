#!/usr/bin/env python3
"""Check the fixed desktop launcher and real release staging in private trees."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2]
PACKAGE = APP / "packaging" / "desktop"
APPEARANCE_MODULES = ("erm_theme", "erm_appearance")
ROBOTICS_MODULES = ("erm_launcher_catalog", "erm_robotics_sup", "erm_robotics_app", "erm_robotics_view",
                    "erm_robotics_kit", "erm_robotics_trial", "erm_robotics_journal", "erm_robotics_live",
                    "erm_robotics_link")
GYM_MODULES = ("erm_gym_editor", "erm_gym_planner",
               "erm_gym", "erm_gym_ui", "erm_gym_session", "erm_gym_store", "erm_gym_program", "gymapp_gtkgs")
SHOP_MODULES = ("erm_shop", "erm_shop_ui", "erm_shop_model", "erm_shop_store",
                "erm_shop_catalogue", "erm_shop_catalogue_http", "erm_shop_off", "erm_shop_off_bulk", "erm_shop_estimate",
                "erm_shop_woocommerce", "erm_shop_cln", "erm_shop_rest", "erm_shop_qr")
ERL = os.environ.get("ERL", shutil.which("erl"))
ESCRIPT = os.environ.get("ESCRIPT", shutil.which("escript"))
DESK_MODULES = ("erm_desk", "erm_desk_weather")
SHOT_MODULES = ("erm_shot", "erm_shot_x11", "erm_shot_export")
HERBST_EXECUTABLES = ("autostart", "bin/display-layout", "bin/erm-switch-lock", "bin/session-menu", "bin/term.sh",
                      "bin/screenshot.sh", "bin/erm-desk",
                      "bin/focus-term.sh", "bin/focus-tag.sh", "bin/window-index", "bin/x11-env", "bin/erm-menu")
MENU_MODULES = ("erm_menu", "erm_menu_session", "erm_menu_exec", "erm_menu_model", "erm_menu_view", "erm_menu_x11",
                "erm_window_layout", "erm_appmenu", "erm_clipmenu", "erm_passmenu",
                "erm_panel_kdeconnect", "erm_panel_devices", "erm_panel_file",
                "erm_panel_wifi", "erm_panel_wifi_ui", "erm_panel_wifi_nm", "erm_panel_wifi_scan",
                "erm_panel_keyboard", "erm_panel_sup", "erm_panel_hlwm", "erm_panel_x11", "erm_panel_x11_wire")
PORTAL_MODULES = ("erm_portal", "erm_portal_backend", "erm_portal_files", "erm_portal_dialog",
                  "erm_portal_view", "erm_portal_x11", "erm_panel_dbus", "erm_panel_dbus_wire")


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm desktop release ")
        self.root = Path(self.tmp.name)
        for part in ("bin", "releases/0.1.0", "erts-1.2.3/bin", "lib/erm-0.1.0/ebin", "runtime"):
            (self.root / part).mkdir(parents=True, exist_ok=True)
        (self.root / "runtime").chmod(0o700)
        self.launcher = self.root / "bin/erm-desktop"
        shutil.copyfile(PACKAGE / "erm-desktop", self.launcher)
        self.launcher.chmod(0o755)
        (self.root / "releases/start_erl.data").write_text("1.2.3 0.1.0")
        (self.root / "releases/0.1.0/desktop_clean.boot").touch()
        stub = self.root / "erts-1.2.3/bin/erlexec"
        stub.write_text('#!/bin/sh\nprintf "%s\\n" "${ERL_FLAGS-unset}" "${ERL_AFLAGS-unset}" '
                        '"${ERL_ZFLAGS-unset}" "$HOME" "${ERM_DM_DESKTOP_HOME-unset}" "$PWD" "$@"\n')
        stub.chmod(0o755)
        for name in ("beam.smp", "run_erl", "to_erl"):
            tool = self.root / "erts-1.2.3/bin" / name
            tool.write_text('#!/bin/sh\nexit 99\n')
            tool.chmod(0o755)
        owner = self.root / "bin/erm-tty-owner"
        owner.write_text('#!/bin/sh\n[ "$1" = --host ] && [ "$3" = -- ] || exit 64\n'
                         'printf "%s\\n" "$1" "$2" "$3" > "$ERM_TEST_OWNER_LOG"\n'
                         'shift 3\nexec "$@"\n')
        owner.chmod(0o755)
        xorg = self.root / "bin/Xorg"
        xorg.write_text('#!/bin/sh\nexit 0\n')
        xorg.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def run_launcher(self, *args, **env):
        return subprocess.run([str(self.launcher), *args], text=True, capture_output=True,
                              env={**os.environ, "XDG_RUNTIME_DIR": str(self.root / "runtime"),
                                   "ERM_DM_XORG_EXECUTABLE": str(self.root / "bin/Xorg"),
                                   "ERM_TEST_OWNER_LOG": str(self.root / "owner.log"), **env})

    def test_panel_restart_reads_current_wm_settings_as_data(self):
        tools = self.root / 'erts-1.2.3/bin'
        client = tools / 'herbstclient'
        client.write_text('#!/bin/sh\n[ "$1" = getenv ] || exit 1\n'
                          'case "$2" in ERM_PANEL_CONFIG_HEIGHT) cat "$HOME/height";; '
                          'ERM_PANEL_CONFIG_ZONES) echo "Europe/London, City With Spaces";; '
                          '*) exit 1;; esac\n')
        client.chmod(0o755)
        (tools / 'erlexec').write_text('#!/bin/sh\nprintf "%s\\n" "$ERM_PANEL_HEIGHT" '
                                      '"$ERM_PANEL_ZONES" "${ERM_PANEL_EDGE-unset}"\n')
        for height in ('45', '60'):
            (self.root / 'height').write_text(height)
            result = self.run_launcher('panel', HOME=str(self.root), ERM_PANEL_MANAGED='1',
                                       ERM_PANEL_HEIGHT='stale', ERM_PANEL_EDGE='bottom')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.splitlines(), [height, 'Europe/London, City With Spaces', 'unset'])

    def test_greeter_uses_private_home_clean_boot_and_fixed_entry(self):
        p = self.run_launcher("greeter", ERL_FLAGS="-name damage@localhost",
                              ERL_AFLAGS="-eval hostile", ERL_ZFLAGS="-setcookie shared")
        self.assertEqual(p.returncode, 0, p.stderr)
        args = p.stdout.splitlines()
        self.assertEqual(args[:3], ["unset"] * 3)
        home = Path(args[3])
        self.assertEqual(home.parent, self.root / "runtime/erm-dm")
        self.assertEqual(home.stat().st_mode & 0o777, 0o700)
        self.assertEqual(args[4], os.environ["HOME"])
        self.assertEqual(args[5], str(home))
        self.assertEqual(args[args.index("-boot") + 1], str(self.root / "releases/0.1.0/desktop_clean"))
        self.assertEqual(args[-4:], ["-run", "erm_desktop", "main", "greeter"])
        self.assertNotIn("-args_file", args)
        self.assertNotIn("-config", args)
        self.assertEqual((self.root / "owner.log").read_text().splitlines(),
                         ["--host", str(self.root / "bin/Xorg"), "--"])

    def test_session_uses_distinct_fixed_role(self):
        p = self.run_launcher("session")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.splitlines()[-4:], ["-run", "erm_desktop", "main", "session"])

    def test_standalone_menu_keeps_stdin_and_has_only_fixed_modes(self):
        for mode in ("apps", "windows", "tabs", "session", "index", "dmenu", "passmenu", "passcopy", "clipmenu", "serve"):
            with self.subTest(mode=mode):
                result = self.run_launcher("menu", mode, ERL_FLAGS="-name hostile@localhost")
                self.assertEqual(result.returncode, 0, result.stderr)
                args = result.stdout.splitlines()
                self.assertEqual(args[:3], ["unset"] * 3)
                self.assertEqual(args[-6:], ["-noshell", "-s", "erm_menu", "main", "-extra", mode])
                self.assertNotIn("-noinput", args)
        for args in (("menu",), ("menu", "-eval"), ("menu", "unknown"), ("menu", "apps", "extra")):
            self.assertEqual(self.run_launcher(*args).returncode, 64)
        self.assertFalse((self.root / "owner.log").exists())

    def test_desk_uses_clean_boot_and_preserves_the_session_path(self):
        command = Path(shutil.copy2(APP / "priv/herbstluftwm/bin/erm-desk", self.root / "bin"))
        path = str(self.root / "login bin") + os.pathsep + os.environ["PATH"]
        env = dict(os.environ, ERL_FLAGS="-name hostile@localhost", PATH=path)
        for mode in ("start", "settings", "stop", "preview"):
            with self.subTest(mode=mode):
                result = subprocess.run([command, mode], env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                args = result.stdout.splitlines()
                self.assertEqual(args[:3], ["unset"] * 3)
                self.assertEqual(args[args.index("-boot") + 1], str(self.root / "releases/0.1.0/desktop_clean"))
                self.assertEqual(args[-7:], ["-noshell", "-noinput", "-s", "erm_desk", "main", "-extra", mode])
        for args in ((), ("-eval",), ("other",), ("start", "extra")):
            self.assertEqual(self.run_launcher("desk", *args).returncode, 64)
        self.assertFalse((self.root / "owner.log").exists())
        (self.root / "erts-1.2.3/bin/erlexec").write_text('#!/bin/sh\necho "$ERM_DESK_PATH"\n')
        result = subprocess.run([command], env=env, capture_output=True, text=True, check=True)
        self.assertEqual(result.stdout.rstrip(), path)

    def test_desk_development_launcher_resolves_compiled_checkout(self):
        tools = self.root / "bin"
        erl = tools / "erl"
        erl.write_text('#!/bin/sh\nprintf "%s\\n" "${ERL_AFLAGS-unset}" "$@"\n')
        erl.chmod(0o755)
        ebin = self.root / "_build/default/lib/erm/ebin"
        ebin.mkdir(parents=True)
        for name in DESK_MODULES:
            (ebin / (name + ".beam")).touch()
        directory = self.root / "apps/erm/priv/herbstluftwm/bin"
        directory.mkdir(parents=True)
        command = shutil.copy2(APP / "priv/herbstluftwm/bin/erm-desk", directory)
        env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                   ERM_DESKTOP_RELEASE="", ERL_AFLAGS="-eval hostile")
        result = subprocess.run([command], env=env, capture_output=True, text=True, check=True)
        args = result.stdout.splitlines()
        self.assertEqual(args[0], "unset")
        self.assertEqual(args[args.index("-pa") + 1], str(ebin))
        self.assertEqual(args[-5:], ["-s", "erm_desk", "main", "-extra", "start"])
        # A profile's priv/ is often a symlink into apps/erm. Use that
        # profile's BEAMs even when a stale release path was inherited.
        profile = self.root / "_build/prod+erm_user"
        built = profile / "lib/erm"
        shutil.copytree(ebin, built / "ebin")
        (built / "priv").symlink_to(self.root / "apps/erm/priv", target_is_directory=True)
        env["ERM_DESKTOP_RELEASE"] = str(self.root / "old")
        for entry, extra in [(built / "priv/herbstluftwm/bin/erm-desk", {}),
                             (command, {"REBAR_BUILD_DIR": str(profile)})]:
            args = subprocess.check_output([entry], env=dict(env, **extra), text=True).splitlines()
            self.assertEqual(args[args.index("-pa") + 1], str(built / "ebin"))
        for extra in (("-eval",), ("start", "extra")):
            self.assertEqual(subprocess.run([command, *extra], env=env, capture_output=True).returncode, 64)

    def test_desk_status_verifies_properties_and_wm_ownership(self):
        tools = self.root / "bin"
        command = shutil.copy2(APP / "priv/herbstluftwm/bin/erm-desk", tools)
        env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"])
        hc = tools / "herbstclient"
        hc.write_text("""#!/bin/sh
case "$*" in
    'getenv ERM_DESK_WINDOWS') echo '0x11 0x21' ;;
    list_clients) echo "${CLIENT:-0x15}" ;;
    *) exit 1 ;;
esac
""")
        xp = tools / "xprop"
        xp.write_text("""#!/bin/sh
echo 'WM_CLASS(STRING) = "erm-desk", "Main.py"'
echo "_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_${TYPE:-DESKTOP}"
echo '_NET_WM_STATE(ATOM) = _NET_WM_STATE_BELOW, _NET_WM_STATE_STICKY, _NET_WM_STATE_SKIP_PAGER, _NET_WM_STATE_SKIP_TASKBAR'
""")
        for tool in (hc, xp):
            tool.chmod(0o755)
        result = subprocess.check_output([command, "status"], env=env, text=True)
        self.assertEqual(result.count("unmanaged"), 2)
        for bad in ({"TYPE": "NORMAL"}, {"CLIENT": "0x21"}):
            self.assertEqual(subprocess.run([command, "status"], env=dict(env, **bad),
                                            capture_output=True).returncode, 1)

    def test_shot_is_a_standalone_fixed_mode_clean_boot(self):
        for mode in ("region", "window", "full"):
            result = self.run_launcher("shot", mode, ERL_FLAGS="-name other@localhost")
            self.assertEqual(result.returncode, 0, result.stderr)
            args = result.stdout.splitlines()
            self.assertEqual(args[:3], ["unset"] * 3)
            self.assertEqual(args[args.index("-boot") + 1], str(self.root / "releases/0.1.0/desktop_clean"))
            self.assertEqual(args[-7:], ["-noshell", "-noinput", "-s", "erm_shot", "main", "-extra", mode])
        for args in ((), ("-eval",), ("unknown",), ("full", "extra")):
            self.assertEqual(self.run_launcher("shot", *args).returncode, 64)
        self.assertFalse((self.root / "owner.log").exists())

    def test_shot_prefers_built_editor_and_never_falls_back_on_exit(self):
        tools = self.root / "bin"
        env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                   ERM_DESKTOP_RELEASE=str(self.root))
        shot = APP / "priv/herbstluftwm/bin/screenshot.sh"
        fallback = tools / "flameshot"
        fallback.write_text('#!/bin/sh\necho fallback "$@"\n')
        fallback.chmod(0o755)

        def run(*args):
            return subprocess.run([shot, *args], env=env, text=True, capture_output=True)

        self.assertEqual(run("--probe").stdout.strip(), "flameshot")
        self.assertEqual(run().stdout.strip(), "fallback gui")
        self.assertEqual(run("window").returncode, 69)
        self.assertEqual(run("-eval").returncode, 64)
        for name in (*SHOT_MODULES, "erm_panel_x11_wire"):
            (self.root / f"lib/erm-0.1.0/ebin/{name}.beam").touch()
        self.assertEqual(run("--probe").stdout.strip(), "erm")
        self.assertEqual(run().stdout.splitlines()[-1], "region")
        self.assertEqual(run("full").stdout.splitlines()[-1], "full")
        (self.root / "erts-1.2.3/bin/erlexec").write_text("#!/bin/sh\nexit 17\n")
        self.assertEqual(run().returncode, 17)

    def test_portal_is_a_fixed_clean_vm_without_a_display_owner(self):
        p = self.run_launcher("portal", ERL_FLAGS="-name hostile@localhost",
                              ERL_AFLAGS="-eval hostile", ERL_ZFLAGS="-setcookie shared")
        self.assertEqual(p.returncode, 0, p.stderr)
        args = p.stdout.splitlines()
        self.assertEqual(args[:3], ["unset"] * 3)
        self.assertEqual(args[3], os.environ["HOME"])
        self.assertEqual(args[args.index("-boot") + 1], str(self.root / "releases/0.1.0/desktop_clean"))
        self.assertEqual(args[-5:], ["-noshell", "-noinput", "-s", "erm_portal", "main"])
        self.assertFalse((self.root / "owner.log").exists())
        self.assertEqual(self.run_launcher("portal", "-eval").returncode, 64)

    def test_erm_wm_publishes_portal_desktop_once_even_on_reload(self):
        for desktop, expected in [("", "ERM:herbstluftwm"), ("herbstluftwm", "ERM:herbstluftwm"),
                                  ("Example:Other", "ERM:Example:Other"), ("ERM", "ERM")]:
            with self.subTest(desktop=desktop):
                code = 'exists() { return 1; }; source "$1"; source "$1"; printenv XDG_CURRENT_DESKTOP'
                result = subprocess.run(["bash", "-c", code, "test",
                                         str(APP / "priv/herbstluftwm/conf.d/10-environment.sh")],
                                        capture_output=True, text=True, check=True,
                                        env=dict(os.environ, XDG_CURRENT_DESKTOP=desktop, PLATFORM="desktop",
                                                 TOUCH_MODE="0"))
                self.assertEqual(result.stdout.strip(), expected)

    def test_check_needs_no_graphical_runtime_and_creates_no_cookie_home(self):
        p = self.run_launcher("check", XDG_RUNTIME_DIR="")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.splitlines()[4], "unset")
        self.assertFalse((self.root / "runtime/erm-dm").exists())
        self.assertFalse((self.root / "owner.log").exists())

    def test_arbitrary_roles_or_additional_arguments_rejected(self):
        for args in [("rpc",), ("greeter", "-eval", "hostile"), (), ("session", "foreground")]:
            with self.subTest(args=args):
                p = self.run_launcher(*args)
                self.assertEqual(p.returncode, 64)
                self.assertEqual(p.stdout, "")

    def test_switch_commands_use_the_bundled_cli_without_starting_a_desktop(self):
        for args in (("switch-targets",), ("switch-user",), ("switch-user", "c8")):
            with self.subTest(args=args):
                p = self.run_launcher(*args)
                self.assertEqual(p.returncode, 0, p.stderr)
                invocation = p.stdout.splitlines()
                self.assertEqual(invocation[invocation.index("-run"):],
                                 ["-run", "erm_dm_switch", "cli", *args])
        self.assertFalse((self.root / "owner.log").exists())

    def test_switch_commands_reject_runtime_options_and_extra_arguments(self):
        for args in (("switch-user", "-eval"), ("switch-user", "self"),
                     ("switch-user", "c8", "c1"), ("switch-targets", "c8")):
            with self.subTest(args=args):
                self.assertEqual(self.run_launcher(*args).returncode, 64)

    def test_public_and_symlink_runtime_rejected(self):
        runtime = self.root / "runtime/erm-dm"
        runtime.mkdir()
        runtime.chmod(0o755)  # mkdir's mode is filtered by the caller's umask.
        self.assertEqual(self.run_launcher("greeter").returncode, 73)
        runtime.rmdir()
        runtime.symlink_to(self.root / "runtime", target_is_directory=True)
        self.assertEqual(self.run_launcher("session").returncode, 73)

    def test_release_path_escape_rejected(self):
        for text in ("../../usr 1.0", "1.0 ../../tmp", "1.0 1.0 injected"):
            (self.root / "releases/start_erl.data").write_text(text)
            self.assertEqual(self.run_launcher("check").returncode, 65)

    def test_missing_cleaned_boot_rejected_before_exec(self):
        (self.root / "releases/0.1.0/desktop_clean.boot").unlink()
        result = self.run_launcher("greeter")
        self.assertEqual(result.returncode, 66)
        self.assertIn(str(self.root / "releases/0.1.0/desktop_clean.boot"), result.stderr)
        self.assertEqual(result.stdout, "")

    def prepare_public_release(self):
        # This fixture normally places a private runtime alongside the release.
        # It is not a release payload and must not be made public or packaged.
        (self.root / "runtime").rmdir()
        # Model the staged release even when umask restricted files and
        # intermediate directories. Keep the root private until it is ready.
        for path in self.root.rglob("*"):
            if path.is_symlink():
                continue
            if path.is_dir():
                path.chmod(0o755)
            elif path.is_file():
                path.chmod(0o755 if path.stat().st_mode & 0o111 else 0o644)
        self.root.chmod(0o755)

    def test_check_release_never_boots_erl_or_creates_runtime(self):
        self.prepare_public_release()
        result = self.run_launcher("check-release", XDG_RUNTIME_DIR="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('layout and public permissions are valid', result.stdout)
        self.assertNotIn('-run', result.stdout)
        self.assertFalse((self.root / "runtime").exists())
        self.assertFalse((self.root / "owner.log").exists())

    def test_check_release_rejects_private_boot_directory_and_executable(self):
        self.prepare_public_release()
        for relative, mode in (("releases/0.1.0", 0o700),
                               ("releases/0.1.0/desktop_clean.boot", 0o600),
                               ("erts-1.2.3/bin/erlexec", 0o700)):
            path = self.root / relative
            before = path.stat().st_mode & 0o777
            path.chmod(mode)
            try:
                result = self.run_launcher("check-release")
                self.assertEqual(result.returncode, 66, result.stderr)
                self.assertIn(str(path), result.stderr)
                self.assertEqual(path.stat().st_mode & 0o777, mode)
                self.assertEqual(result.stdout, "")
            finally:
                path.chmod(before)

    def test_missing_runtime_reports_exact_path(self):
        path = self.root / "erts-1.2.3/bin/beam.smp"
        path.unlink()
        result = self.run_launcher("greeter")
        self.assertEqual(result.returncode, 66)
        self.assertIn(str(path), result.stderr)
        self.assertEqual(result.stdout, "")

    def test_unreadable_boot_rejected_before_runtime_exec(self):
        if os.getuid() == 0:
            self.skipTest("root bypasses DAC readability; public-mode test covers privileged preflight")
        path = self.root / "releases/0.1.0/desktop_clean.boot"
        path.chmod(0)
        try:
            result = self.run_launcher("greeter")
            self.assertEqual(result.returncode, 66)
            self.assertIn(str(path), result.stderr)
            self.assertEqual(result.stdout, "")
        finally:
            path.chmod(0o644)


@unittest.skipUnless(ERL and ESCRIPT, "Erlang/escript required for release staging tests")
class StagingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm stage ")
        self.release = Path(self.tmp.name)
        for part in ("bin", "releases/0.1.0", "erts-1.2.3/bin", "lib/erm-0.1.0/ebin",
                     "lib/erm_pkg_graph-0.1.0/ebin",
                     "share/erm-user/systemd/user",
                     "lib/erm-0.1.0/priv/bin", "lib/erm-0.1.0/priv/tmux",
                     "lib/yamerl-0.10.0/ebin"):
            (self.release / part).mkdir(parents=True, exist_ok=True)
        (self.release / "releases/start_erl.data").write_text("1.2.3 0.1.0")
        for name in ("bin/erm-user", "erts-1.2.3/bin/erlexec", "erts-1.2.3/bin/beam.smp", "erts-1.2.3/bin/run_erl",
                     "erts-1.2.3/bin/to_erl", "lib/erm-0.1.0/ebin/erm.app",
                     "lib/erm_pkg_graph-0.1.0/ebin/ecai_locate.beam",
                     "share/erm-user/systemd/user/erm-user.service", "lib/erm-0.1.0/priv/erm_tty_owner",
                     "lib/erm-0.1.0/priv/erm_greetd_auth", "lib/erm-0.1.0/priv/bin/gtknode4",
                     "lib/erm-0.1.0/priv/tmux/outer.conf",
                     "lib/yamerl-0.10.0/ebin/yamerl.app"):
            (self.release / name).touch()
        for name in ("bin/erm-user", "erts-1.2.3/bin/erlexec", "erts-1.2.3/bin/beam.smp", "erts-1.2.3/bin/run_erl",
                     "erts-1.2.3/bin/to_erl", "lib/erm-0.1.0/priv/erm_tty_owner",
                     "lib/erm-0.1.0/priv/erm_greetd_auth", "lib/erm-0.1.0/priv/bin/gtknode4"):
            (self.release / name).chmod(0o755)
        self.herbst = self.release / "lib/erm-0.1.0/priv/herbstluftwm"
        shutil.copytree(APP / "priv/herbstluftwm", self.herbst)
        shutil.copy2(APP / "priv/menu.css", self.release / "lib/erm-0.1.0/priv/menu.css")
        shutil.copy2(APP / "priv/portal.css", self.release / "lib/erm-0.1.0/priv/portal.css")
        shutil.copytree(APP / "priv/desk", self.release / "lib/erm-0.1.0/priv/desk")
        shutil.copytree(APP / "priv/shop", self.release / "lib/erm-0.1.0/priv/shop")
        shutil.copytree(APP / "priv/applications", self.release / "lib/erm-0.1.0/priv/applications")
        shutil.copytree(APP / "priv/tmux", self.release / "lib/erm-0.1.0/priv/tmux",
                        dirs_exist_ok=True)
        shutil.copytree(APP / "priv/erm_gym", self.release / "lib/erm-0.1.0/priv/erm_gym")
        for name in (*GYM_MODULES, *APPEARANCE_MODULES, *ROBOTICS_MODULES):
            (self.release / f"lib/erm-0.1.0/ebin/{name}.beam").touch()
        shutil.copy2(APP / "priv/bin/erm_tmux_server",
                     self.release / "lib/erm-0.1.0/priv/bin/erm_tmux_server")
        for name in ("erm_desktop", "erm_dm_sup", "erm_dm_switch", "erm_dm_session_host", "erm_tmux", "tmux_py",
                     "erm_mpv", "erm_mpv_proc", "erm_mpv_service",
                     *SHOP_MODULES, *MENU_MODULES, *SHOT_MODULES, *DESK_MODULES, *PORTAL_MODULES,
                     "erm_cli", "erm_cli_server", "erm_cli_apps", "erm_locate",
                     "erm_locate_watch", "erm_locate_schedule"):
            (self.release / f"lib/erm-0.1.0/ebin/{name}.beam").touch()
        (self.release / "releases/0.1.0/start.script").write_text(
            '{script,{"fixture","1"},[{primLoad,[yamerl_constr,' + ",".join(ROBOTICS_MODULES) + ']}]}.\n')
        self.make_clean_boot()

    def tearDown(self):
        self.tmp.cleanup()

    def make_clean_boot(self, extra=""):
        path = self.release / "releases/0.1.0/start_clean.boot"
        expr = ('P=os:getenv("ERM_TEST_BOOT"), S={script,{"fixture","1"},'
                '[{apply,{application,start_boot,[kernel,permanent]}},'
                '{apply,{application,start_boot,[stdlib,permanent]}},'
                '{apply,{c,erlangrc,[]}}' + extra + ']},'
                'ok=file:write_file(P,term_to_binary(S)), halt().')
        subprocess.run([ERL, "+S", "2", "-noshell", "-eval", expr], check=True,
                       capture_output=True, env={**os.environ, "ERM_TEST_BOOT": str(path)})

    def stage(self, **options):
        return subprocess.run([ESCRIPT, str(PACKAGE / "stage-release.escript"),
                               str(self.release), str(APP.parents[1])], text=True, capture_output=True,
                              **options)

    def test_restrictive_umask_and_cached_payload_modes_are_normalized(self):
        # ERM terminals inherit the user runtime's UMask=0077. Model both
        # already-cached relx output and the current staging process's mask.
        for path in [self.release, *self.release.rglob("*")]:
            mode = path.stat().st_mode
            path.chmod(0o700 if path.is_dir() or mode & 0o111 else 0o600)
        p = self.stage(umask=0o077)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        for path in [self.release, *self.release.rglob("*")]:
            with self.subTest(path=path.relative_to(self.release)):
                mode = path.stat().st_mode & 0o7777
                self.assertEqual(mode, 0o755 if path.is_dir() or mode & 0o111 else 0o644)
        for name in ("desktop_clean.boot", "desktop_clean.script"):
            self.assertEqual((self.release / "releases/0.1.0" / name).stat().st_mode & 0o777, 0o644)

    def test_internal_relative_symlink_is_retained(self):
        link = self.release / "lib/current-erm"
        link.symlink_to("erm-0.1.0", target_is_directory=True)
        p = self.stage(umask=0o077)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertTrue(link.is_symlink())
        self.assertEqual(os.readlink(link), "erm-0.1.0")
        self.assertEqual(link.stat().st_mode & 0o777, 0o755)

    def test_directory_manifest_covers_staged_payload_and_excludes_links(self):
        link = self.release / "lib/current-erm"
        link.symlink_to("erm-0.1.0", target_is_directory=True)
        (self.release / "!fixture").mkdir()
        (self.release / "share/fixture with spaces/écran").mkdir(parents=True)
        p = self.stage(umask=0o077)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        manifest = self.release / "share/erm-desktop/public-directories.manifest"
        expected = ["."] + sorted(str(path.relative_to(self.release))
                                  for path in self.release.rglob("*")
                                  if path.is_dir() and not path.is_symlink())
        self.assertEqual(manifest.read_text(encoding="utf-8"),
                         "".join(name + "\n" for name in expected))
        self.assertEqual(manifest.stat().st_mode & 0o777, 0o644)
        self.assertIn("postinst.d", expected)
        self.assertIn("share/erm-desktop/postinst.d", expected)
        self.assertNotIn("lib/current-erm", manifest.read_text(encoding="utf-8"))
        original = manifest.read_bytes()
        again = self.stage(umask=0o077)
        self.assertEqual(again.returncode, 0, again.stdout + again.stderr)
        self.assertEqual(manifest.read_bytes(), original)

    def test_manifest_rejects_ambiguous_directory_names(self):
        (self.release / "share/invalid\nentry").mkdir()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertFalse((self.release / "share/erm-desktop/public-directories.manifest").exists())

    def test_manifest_cannot_overwrite_a_linked_release_file(self):
        directory = self.release / "share/erm-desktop"
        directory.mkdir()
        target = self.release / "lib/manifest-target"
        target.write_text("preserve this release file\n")
        manifest = directory / "public-directories.manifest"
        manifest.symlink_to("../../lib/manifest-target")
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("invalid_directory_manifest", p.stderr)
        self.assertEqual(target.read_text(), "preserve this release file\n")

    def test_external_symlink_is_rejected_without_changing_its_target(self):
        with tempfile.TemporaryDirectory(prefix="erm private source ") as outside:
            target = Path(outside) / "private.data"
            target.write_text("private fixture; never publish")
            target.chmod(0o600)
            link = self.release / "external.data"
            for value in (str(target), os.path.relpath(target, self.release)):
                with self.subTest(target=value):
                    link.symlink_to(value)
                    try:
                        p = self.stage()
                        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                        self.assertIn("external_release_symlink", p.stderr)
                        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
                        self.assertEqual(target.read_text(), "private fixture; never publish")
                        self.assertFalse((self.release / "releases/0.1.0/desktop_clean.boot").exists())
                    finally:
                        link.unlink()

    def test_runtime_cookie_is_rejected_without_publicizing_it(self):
        cookie = self.release / ".erlang.cookie"
        cookie.write_text("isolated fixture")
        cookie.chmod(0o600)
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("runtime_cookie_in_release", p.stderr)
        self.assertEqual(cookie.stat().st_mode & 0o777, 0o600)
        self.assertFalse((self.release / "bin/erm-desktop").exists())

    def test_shared_hardlink_is_rejected_without_changing_its_target(self):
        with tempfile.TemporaryDirectory(prefix="erm private source ") as outside:
            target = Path(outside) / "private.data"
            target.write_text("private fixture; never publish")
            target.chmod(0o600)
            os.link(target, self.release / "shared.data")
            p = self.stage()
            self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
            self.assertIn("shared_hardlink_in_release", p.stderr)
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertFalse((self.release / "bin/erm-desktop").exists())

    def test_stages_launchers_and_removes_user_rc_hook(self):
        p = self.stage()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        cleaned = (self.release / "releases/0.1.0/desktop_clean.script").read_text()
        self.assertNotIn("erlangrc", cleaned)
        self.assertIn("kernel", cleaned)
        self.assertTrue(os.access(self.release / "bin/erm-desktop", os.X_OK))
        self.assertTrue((self.release / "share/erm-desktop/erm_session").is_file())
        for name in ("erm.portal", "erm-portals.conf", "org.freedesktop.impl.portal.desktop.erm.service",
                     "xdg-desktop-portal-erm.service"):
            self.assertEqual((self.release / "share/erm-desktop" / name).read_bytes(),
                             (PACKAGE / name).read_bytes())
        for name in ("erm", "erm-shell", "erm-setup", "erm-login-manager", "erm-session", "erm-session-ready",
                     "erm-session-menu", "erm-menu", "erm-desk", "erm-shot"):
            self.assertTrue(os.access(self.release / "bin" / name, os.X_OK), name)
        self.assertEqual(os.readlink(self.release / "bin/erm-shell"), "erm")
        self.assertEqual((self.release / "bin/erm").read_bytes(),
                         (APP / "packaging/userspace/erm").read_bytes())
        self.assertEqual((self.release / "bin/erm-session-menu").read_bytes(),
                         (self.herbst / "bin/session-menu").read_bytes())
        self.assertEqual((self.release / "bin/erm-menu").read_bytes(),
                         (self.herbst / "bin/erm-menu").read_bytes())
        self.assertEqual((self.release / "bin/erm-desk").read_bytes(),
                         (self.herbst / "bin/erm-desk").read_bytes())
        entry = self.release / "share/erm-desktop/erm-desk.desktop"
        self.assertEqual(entry.read_bytes(), (APP / "priv/applications/erm-desk.desktop").read_bytes())
        self.assertIn("Exec=erm-desk settings", entry.read_text().splitlines())
        self.assertEqual((self.release / "bin/erm-shot").read_bytes(),
                         (self.herbst / "bin/screenshot.sh").read_bytes())
        for name in ("erm-autostart.desktop", "erm-herbstluftwm.desktop"):
            self.assertTrue((self.release / "share/erm-user" / name).is_file(), name)
        unit = (self.release / "share/erm-user/systemd/user/erm-user.service").read_text()
        self.assertIn("ExecCondition=/opt/erm-user/bin/erm-session-ready", unit)
        self.assertEqual((self.release / "share/erm-user/systemd/user/erm-panel.service").read_bytes(),
                         (APP / "packaging/userspace/erm-panel.service").read_bytes())
        self.assertTrue(os.access(self.release / "share/erm-desktop/postinst.d/40-erm-setup.sh", os.X_OK))
        self.assertTrue(os.access(self.release / "postinst.d/40-erm-setup.sh", os.X_OK))
        self.assertEqual((self.release / "postinst.d/40-erm-setup.sh").read_bytes(),
                         (self.release / "share/erm-desktop/postinst.d/40-erm-setup.sh").read_bytes())
        self.assertTrue((self.release / "share/erm-user/shell-and-media.md").is_file())
        self.assertTrue((self.release / "share/erm-user/cli.md").is_file())

    def test_runtime_and_console_transport_must_be_bundled(self):
        for tool in ("beam.smp", "run_erl", "to_erl"):
            path = self.release / "erts-1.2.3/bin" / tool
            path.unlink()
            p = self.stage()
            self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
            self.assertIn(tool, p.stderr)
            path.touch()
            path.chmod(0o755)

    def test_missing_display_and_terminal_helpers_fail_before_launchers_are_staged(self):
        for name in HERBST_EXECUTABLES:
            with self.subTest(helper=name):
                path = self.herbst / name
                content = path.read_bytes()
                mode = path.stat().st_mode & 0o777
                path.unlink()
                try:
                    p = self.stage()
                    self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                    self.assertIn(str(path), p.stderr)
                    self.assertFalse((self.release / "bin/erm-desktop").exists())
                finally:
                    path.write_bytes(content)
                    path.chmod(mode)

    def test_nonexecutable_display_and_terminal_helpers_fail_staging(self):
        for name in HERBST_EXECUTABLES:
            with self.subTest(helper=name):
                path = self.herbst / name
                mode = path.stat().st_mode & 0o777
                path.chmod(0o644)
                try:
                    p = self.stage()
                    self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                    self.assertIn("not_executable", p.stderr)
                    self.assertIn(str(path), p.stderr)
                    self.assertFalse((self.release / "bin/erm-desktop").exists())
                finally:
                    path.chmod(mode)

    def test_monitor_configuration_must_be_bundled(self):
        (self.herbst / "conf.d/70-monitors.sh").unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("70-monitors.sh", p.stderr)
        self.assertFalse((self.release / "bin/erm-desktop").exists())

    def test_every_nested_tmux_config_must_be_bundled(self):
        for name in ("outer.conf", "inner.conf", "common.conf", "configs/default.yml"):
            with self.subTest(config=name):
                path = self.release / "lib/erm-0.1.0/priv/tmux" / name
                content = path.read_bytes()
                path.unlink()
                try:
                    p = self.stage()
                    self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                    self.assertIn(str(path), p.stderr)
                    self.assertFalse((self.release / "bin/erm-desktop").exists())
                finally:
                    path.write_bytes(content)

    def test_tmux_server_helper_must_be_bundled_and_executable(self):
        path = self.release / "lib/erm-0.1.0/priv/bin/erm_tmux_server"
        content = path.read_bytes()
        for mode in (None, 0o644):
            with self.subTest(mode=mode):
                if mode is None:
                    path.unlink()
                else:
                    path.write_bytes(content)
                    path.chmod(mode)
                p = self.stage()
                self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                self.assertIn(str(path), p.stderr)
                self.assertFalse((self.release / "bin/erm-desktop").exists())
        path.chmod(0o755)
        p = self.stage()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertEqual(path.read_bytes(), content)
        self.assertTrue(os.access(path, os.X_OK))

    def test_media_service_module_must_be_staged(self):
        (self.release / "lib/erm-0.1.0/ebin/erm_mpv_service.beam").unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("erm_mpv_service.beam", p.stderr)

    def test_robotics_is_integrated_in_the_desktop(self):
        result = self.stage()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        for destination, source in [
                ("erm-desktop/erm-robotics.desktop", "priv/applications/erm-robotics.desktop"),
                ("erm-desktop/org.damagebdd.erm.apitor.policy", "packaging/desktop/org.damagebdd.erm.apitor.policy"),
                ("erm-user/ecai_robotics_lab.md", "doc/ecai_robotics_lab.md")]:
            staged = self.release / "share" / destination
            self.assertEqual((APP / source).read_bytes(), staged.read_bytes())
            self.assertEqual(0o644, staged.stat().st_mode & 0o777)
            self.assertFalse(staged.is_symlink())

    def test_robotics_requires_the_launcher_and_embedded_modules(self):
        app = self.release / "lib/erm-0.1.0"
        for path in (app / "priv/applications/erm-robotics.desktop", app / "ebin/erm_robotics_link.beam"):
            with self.subTest(path=path):
                original = path.read_bytes()
                path.unlink()
                try:
                    result = self.stage()
                    self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                    self.assertIn(path.name, result.stderr)
                finally:
                    path.write_bytes(original)
        boot = self.release / "releases/0.1.0/start.script"
        boot.write_text(boot.read_text().replace("erm_robotics_live,", ""))
        result = self.stage()
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("robotics_module_missing_from_boot", result.stderr)
        self.assertIn("erm_robotics_live", result.stderr)

    def test_gym_desktop_assets_and_modules_are_required(self):
        priv = self.release / "lib/erm-0.1.0/priv"
        entry = priv / "applications/erm-gym.desktop"
        self.assertIn("Exec=erm gym", entry.read_text().splitlines())
        beams = [priv.parent / "ebin" / f"{name}.beam" for name in GYM_MODULES]
        for path in (entry, priv / "erm_gym/gym.css", *beams):
            with self.subTest(file=path.name):
                content = path.read_bytes()
                path.unlink()
                try:
                    result = self.stage()
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn(path.name, result.stderr)
                    self.assertFalse((self.release / "bin/erm").exists())
                finally:
                    path.write_bytes(content)

    def test_gym_workbook_importer_and_guide_are_staged(self):
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        share = self.release / "share/erm-user"
        importer = share / "erm_gym_import.py"
        self.assertEqual(importer.read_bytes(), (APP / "tools/erm_gym_import.py").read_bytes())
        self.assertTrue(os.access(importer, os.X_OK))
        self.assertEqual((share / "erm_gym.md").read_bytes(), (APP / "doc/erm_gym.md").read_bytes())

    def test_appearance_entry_and_guide(self):
        entry = self.release / "lib/erm-0.1.0/priv/applications/erm-appearance.desktop"
        self.assertIn("Exec=erm appearance", entry.read_text().splitlines())
        result = self.stage()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        guide = self.release / "share/erm-user/erm_appearance.md"
        self.assertEqual(guide.read_bytes(), (APP / "doc/erm_appearance.md").read_bytes())
        entry.unlink()
        result = self.stage()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(entry.name, result.stderr)

    def test_appearance_modules_are_required(self):
        for module in APPEARANCE_MODULES:
            with self.subTest(module=module):
                beam = self.release / f"lib/erm-0.1.0/ebin/{module}.beam"
                beam.unlink()
                try:
                    result = self.stage()
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn(beam.name, result.stderr)
                    self.assertFalse((self.release / "bin/erm").exists())
                finally:
                    beam.touch()

    def test_shop_desktop_entry_launches_the_bundled_cli_app(self):
        path = self.release / "lib/erm-0.1.0/priv/applications/erm-shop.desktop"
        self.assertIn("Exec=erm shop", path.read_text().splitlines())
        path.unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("erm-shop.desktop", p.stderr)

    def test_woocommerce_starter_is_staged(self):
        path = self.release / "lib/erm-0.1.0/priv/shop/woocommerce-au.json"
        path.unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("woocommerce-au.json", p.stderr)

    def test_shop_starter_catalogue_is_staged(self):
        path = self.release / "lib/erm-0.1.0/priv/shop/off-au.jsonl"
        path.unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("off-au.jsonl", p.stderr)

    def test_shop_product_illustrations_are_staged(self):
        path = self.release / "lib/erm-0.1.0/priv/shop/mug.svg"
        path.unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("mug.svg", p.stderr)

    def test_missing_picker_stylesheet_fails_staging(self):
        for name in ("menu.css", "portal.css"):
            with self.subTest(stylesheet=name):
                style = self.release / "lib/erm-0.1.0/priv" / name
                style.unlink()
                try:
                    result = self.stage()
                    self.assertEqual(result.returncode, 1)
                    self.assertIn(name, result.stderr)
                finally:
                    shutil.copy2(APP / "priv" / name, style)

    def test_desk_renderer_assets_are_required(self):
        for name in ("main.py", "files.py", "scenery.py", "controls.py", "art.py", "style.css"):
            with self.subTest(name=name):
                asset = self.release / "lib/erm-0.1.0/priv/desk" / name
                asset.unlink()
                try:
                    result = self.stage()
                    self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                    self.assertIn(name, result.stderr)
                finally:
                    shutil.copy2(APP / "priv/desk" / name, asset)

    def test_all_cli_shop_menu_shot_and_portal_modules_must_be_staged(self):
        for module in ("erm_cli", "erm_cli_server", "erm_cli_apps", "erm_locate",
                       "erm_locate_watch", "erm_locate_schedule",
                       *SHOP_MODULES, *MENU_MODULES, *SHOT_MODULES, *DESK_MODULES, *PORTAL_MODULES):
            with self.subTest(module=module):
                beam = self.release / f"lib/erm-0.1.0/ebin/{module}.beam"
                beam.unlink()
                try:
                    p = self.stage()
                    self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
                    self.assertIn(module + ".beam", p.stderr)
                    self.assertFalse((self.release / "bin/erm").exists())
                finally:
                    beam.touch()

    def test_repeated_staging_keeps_relative_shell_alias(self):
        for _ in range(2):
            p = self.stage()
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertEqual(os.readlink(self.release / "bin/erm-shell"), "erm")

    def test_staging_rejects_conflicting_shell_alias(self):
        (self.release / "bin/erm-shell").write_text("another command")
        p = self.stage()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("conflicting_command_alias", p.stderr)
        self.assertEqual((self.release / "bin/erm-shell").read_text(), "another command")

    def test_dependency_files_without_embedded_preload_fail(self):
        (self.release / "releases/0.1.0/start.script").write_text('{script,{"fixture","1"},[]}.\n')
        p = self.stage()
        self.assertEqual(p.returncode, 1)
        self.assertIn("yamerl_not_in_boot", p.stderr)

    def test_missing_yamerl_release_dependency_fails(self):
        (self.release / "lib/yamerl-0.10.0/ebin/yamerl.app").unlink()
        p = self.stage()
        self.assertEqual(p.returncode, 1)
        self.assertIn("missing_yamerl", p.stderr)

    def test_clean_boot_cannot_start_system_application(self):
        self.make_clean_boot(',{apply,{application,start_boot,[damage,permanent]}}')
        p = self.stage()
        self.assertEqual(p.returncode, 1)
        self.assertFalse((self.release / "bin/erm-desktop").exists())


if __name__ == "__main__":
    unittest.main()
