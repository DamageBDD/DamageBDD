"""Exercise the real release verifier against generated OTP boot scripts."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


APP = Path(__file__).resolve().parents[2]
VERIFIER = APP / "packaging/userspace/verify-release.escript"


class ReleaseVerifierTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="erm verifier ")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "erm user"
        self.script = self.root / "releases/0.1.0/start.script"
        self.script.parent.mkdir(parents=True)
        (self.root / "releases/start_erl.data").write_text("15.2 0.1.0\n")
        (self.root / "bin").mkdir()
        (self.root / "bin/erm-user").write_text("#!/bin/sh\n")
        # Inert packaging fixture: inspected, never used for cryptography.
        self.verifier_ebin = self.root / "lib/nostrlib-0.1.0/ebin"
        self.verifier_ebin.mkdir(parents=True)
        source = Path(self.tmp.name) / "nostrlib_schnorr.erl"
        source.write_text('-module(nostrlib_schnorr).\n-export([verify/3]).\nverify(_,_,_) -> false.\n')
        subprocess.run([os.environ.get("ERLC", "erlc"), "-o", str(self.verifier_ebin), str(source)],
                       check=True, capture_output=True)
        (self.verifier_ebin / "nostrlib.app").write_text(
            '{application,nostrlib,[{vsn,"0.1.0"},{description,"Verifier fixture"},'
            '{modules,[nostrlib_schnorr]},{registered,[]},{applications,[kernel,stdlib]}]}.\n'
        )

    def boot(self, started, loaded=()):
        instructions = [
            "{apply,{application,start_boot,[%s,permanent]}}" % app
            for app in started
        ]
        instructions += [
            "{apply,{application,load,[{application,%s,[]}]}}" % app
            for app in loaded
        ]
        instructions += ['{path,["$ROOT/lib/nostrlib-0.1.0/ebin"]}',
                         '{primLoad,[nostrlib_schnorr]}']
        self.script.write_text(
            '{script,{"erm_user","0.1.0"},[' + ",".join(instructions) + "]}.\n"
        )

    def verify(self, *args):
        return subprocess.run(
            [os.environ.get("ESCRIPT", "escript"), str(VERIFIER), *map(str, args)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=15,
            check=False,
        )

    def test_runtime_compiler_is_an_allowed_local_dependency(self):
        self.boot(["kernel", "stdlib", "compiler", "crypto", "erm_user"])
        result = self.verify(self.root)
        self.assertEqual(0, result.returncode, result.stdout)
        self.assertIn("boot graph verified", result.stdout)
        self.assertIn("compiler", result.stdout)

    def test_compiler_free_release_remains_supported(self):
        self.boot(["kernel", "stdlib", "erm_user"])
        result = self.verify(self.root)
        self.assertEqual(0, result.returncode, result.stdout)

    def test_real_systools_compiler_boot_graph_is_accepted(self):
        ebin = self.root / "lib/erm_user-0.1.0/ebin"
        ebin.mkdir(parents=True)
        (ebin / "erm_user.app").write_text(
            '{application,erm_user,[{vsn,"0.1.0"},{description,"Verifier fixture"},'
            '{modules,[]},{registered,[]},{applications,[kernel,stdlib,compiler]}]}.\n'
        )
        # Generate the actual OTP start.script using the installed libraries;
        # only the tiny user application is a fixture. Paths stay argv values.
        code = '''
            [Root,Ebin,VerifierEbin] = init:get_plain_arguments(),
            lists:foreach(fun(A) -> application:load(A) end,[kernel,stdlib,sasl,compiler]),
            Version = fun(A) -> {ok,V}=application:get_key(A,vsn), V end,
            Release = {release,{"erm_user","0.1.0"},
                       {erts,erlang:system_info(version)},
                       [{A,Version(A)} || A <- [kernel,stdlib,sasl,compiler]] ++
                       [{nostrlib,"0.1.0",load},{erm_user,"0.1.0"}]},
            Base = filename:join([Root,"releases","0.1.0","start"]),
            ok = file:write_file(Base++".rel",io_lib:format("~p.~n",[Release])),
            case systools:make_script(Base,[{path,[Ebin,VerifierEbin]},silent]) of
                {ok,_,[]} -> halt(0);
                Other -> io:format("~p~n",[Other]), halt(1)
            end.
        '''
        generated = subprocess.run(
            [os.environ.get("ERL", "erl"), "-noshell", "-eval", code,
             "-extra", str(self.root), str(ebin), str(self.verifier_ebin)],
            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            timeout=30, check=False,
        )
        self.assertEqual(0, generated.returncode, generated.stdout)
        self.assertTrue(self.script.is_file())
        result = self.verify(self.root)
        self.assertEqual(0, result.returncode, result.stdout)
        self.assertIn("compiler", result.stdout)

    def test_system_and_unknown_services_still_fail_closed(self):
        for app in ["damage", "ecai", "mnesia", "unexpected_service"]:
            with self.subTest(app=app):
                self.boot(["kernel", "compiler", "erm_user", app])
                result = self.verify(self.root)
                self.assertEqual(1, result.returncode, result.stdout)
                self.assertIn("unexpected_started_applications", result.stdout)
                self.assertIn(app, result.stdout)

    def test_loaded_code_does_not_count_as_started_application(self):
        self.boot(["kernel", "stdlib", "compiler", "erm_user"], ["damage", "ecai"])
        result = self.verify(self.root)
        self.assertEqual(0, result.returncode, result.stdout)

    def test_application_start_instruction_is_also_checked(self):
        self.boot(["kernel", "erm_user"])
        self.script.write_text(self.script.read_text().replace(
            "{application,start_boot,[erm_user,permanent]}",
            "{application,start,[damage,permanent]}",
        ))
        result = self.verify(self.root)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("unexpected_started_applications", result.stdout)
        self.assertIn("damage", result.stdout)

    def test_missing_user_application_has_clear_diagnostic(self):
        self.boot(["kernel", "stdlib", "compiler"])
        result = self.verify(self.root)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("erm_user_not_started", result.stdout)

    def test_missing_launcher_still_rejects_incomplete_release(self):
        self.boot(["kernel", "stdlib", "erm_user"])
        (self.root / "bin/erm-user").unlink()
        result = self.verify(self.root)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("missing_userspace_launcher", result.stdout)

    def test_malformed_boot_script_fails_verification(self):
        self.script.write_text("broken boot script\n")
        result = self.verify(self.root)
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("verification failed", result.stdout)

    def test_missing_arguments_use_usage_exit(self):
        result = self.verify()
        self.assertEqual(64, result.returncode, result.stdout)
        self.assertIn("usage:", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
