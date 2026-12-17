#!/usr/bin/env python3
"""Exercise selected-release inclusion and inspect a synthetic boot artifact.

Fixture BEAMs are only inspected with beam_lib, never used to verify events.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ERL = shutil.which('erl')
ERLC = shutil.which('erlc')
ESCRIPT = shutil.which('escript')


@unittest.skipUnless(ERL and ERLC and ESCRIPT, 'Erlang compiler/runtime required')
class LensVerifierReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='erm-lens-release-')
        self.root = Path(self.temp.name)
        self.release = self.root / 'release'
        (self.release / 'bin').mkdir(parents=True)
        (self.release / 'bin' / 'erm-user').write_text('fixture\n')
        (self.release / 'releases' / '1').mkdir(parents=True)
        (self.release / 'releases' / 'start_erl.data').write_text('16.1 1\n')
        self.ebin = self.release / 'lib' / 'nostrlib-0.1.0' / 'ebin'
        self.ebin.mkdir(parents=True)

    def tearDown(self):
        self.temp.cleanup()

    def beam(self, export=True):
        source = self.root / 'nostrlib_schnorr.erl'
        # A deliberately inert fixture. This file never enters an ERM build.
        api = '-export([verify/3]).\nverify(_,_,_) -> false.\n' if export else '-export([present/0]).\npresent() -> ok.\n'
        source.write_text('-module(nostrlib_schnorr).\n' + api)
        subprocess.run([ERLC, '-o', str(self.ebin), str(source)], check=True, capture_output=True)

    def boot(self, path=True, preload=True, extra_started=''):
        instructions = ['{apply,{application,start_boot,[erm_user,permanent]}}']
        if path:
            instructions += ['{path,["$ROOT/lib/nostrlib-0.1.0/ebin"]}']
        if preload:
            instructions += ['{primLoad,[nostrlib_schnorr]}']
        if extra_started:
            instructions += ['{apply,{application,start_boot,[' + extra_started + ',permanent]}}']
        (self.release / 'releases' / '1' / 'start.script').write_text(
            '{script,{"erm_user","1"},[' + ','.join(instructions) + ']}.\n')

    def verify(self):
        return subprocess.run([ESCRIPT, str(HERE / 'verify-release.escript'), str(self.release)],
                              capture_output=True, text=True, timeout=15)

    def assert_failure(self, expected):
        result = self.verify()
        self.assertNotEqual(0, result.returncode)
        self.assertIn(expected, result.stderr)

    def test_packaged_verifier_with_api_and_boot_path_passes(self):
        self.beam()
        self.boot()
        result = self.verify()
        self.assertEqual(0, result.returncode, result.stderr)

    def test_missing_packaged_module_fails(self):
        self.boot()
        self.assert_failure('lens_verifier_missing')

    def test_missing_verify3_api_fails(self):
        self.beam(export=False)
        self.boot()
        self.assert_failure('lens_verifier_verify3_missing')

    def test_packaged_but_off_boot_path_fails(self):
        self.beam()
        self.boot(path=False)
        self.assert_failure('lens_verifier_not_on_boot_code_path')

    def test_module_excluded_from_boot_fails(self):
        self.beam()
        self.boot(preload=False)
        self.assert_failure('lens_verifier_not_in_boot_modules')

    def test_service_start_allowlist_remains_enforced(self):
        self.beam()
        self.boot(extra_started='nostr_relay')
        self.assert_failure('unexpected_started_applications')

    def evaluate_build_config(self, goals, release_form=4, selected='erm_user'):
        (self.root / 'apps' / 'erm_user').mkdir(parents=True, exist_ok=True)
        runtime = self.root / 'runtime'
        runtime.mkdir(exist_ok=True)
        stub = self.root / 'rebar_config.erl'
        stub.write_text('-module(rebar_config).\n-export([consult_file/1]).\n'
                        'consult_file(F) -> {ok,C}=file:consult(F), C.\n')
        subprocess.run([ERLC, '-o', str(runtime), str(stub)], check=True, capture_output=True)
        release = '{release,{erm_user,"1"},[' + goals + ']'
        release += ',[{include_src,true}]}' if release_form == 4 else '}'
        other = 'erm_pkg' if selected == 'erm_user' else 'erm_user'
        (self.root / 'rebar.config').write_text(
            '{profiles,[{' + selected + ',[{relx,[' + release + ']}]},'
            '{' + other + ',[{relx,[{release,{other,"1"},[kernel]}]}]}]}.\n')
        expr = '{ok,C}=file:script(' + json.dumps(str(HERE / 'build.config.script')) + '),'
        expr += 'P=proplists:get_value(profiles,C),'
        expr += 'R=proplists:get_value(relx,proplists:get_value(' + selected + ',P)),'
        expr += '[G]=[element(3,X)||X<-R,is_tuple(X),element(1,X)=:=release],'
        expr += 'true=lists:member({damage_pkg,load},G),true=lists:member({erm_pkg_graph,load},G),'
        expr += 'true=lists:member("apps/erm/packaging/userspace/erm_pkg_graph",proplists:get_value(project_app_dirs,C)),'
        expr += 'V=[X||X<-G,(X=:=nostrlib) orelse (is_tuple(X) andalso element(1,X)=:=nostrlib)],'
        expr += 'io:format("VERIFIER_GOALS=~p~n",[V]),'
        expr += 'undefined=proplists:get_value(relx,proplists:get_value(' + other + ',P)),halt().'
        env = dict(os.environ, ERM_USERSPACE_BUILD='1',
                   ERM_USERSPACE_RELEASE='erm_user' if selected == 'erm_user' else 'erm-user')
        return subprocess.run([ERL, '-noshell', '-pa', str(runtime), '-eval', expr],
                              env=env, cwd=self.root, capture_output=True, text=True, timeout=15)

    def test_selected_release_gets_code_only_verifier_goal(self):
        for form in (3, 4):
            result = self.evaluate_build_config('kernel,stdlib,{erm,load},erm_user', form)
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            self.assertIn('VERIFIER_GOALS=[{nostrlib,load}]', result.stdout)

    def test_existing_versioned_goal_is_preserved_once(self):
        result = self.evaluate_build_config('kernel,{nostrlib,"0.1.0",load},erm_user')
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn('VERIFIER_GOALS=[{nostrlib,"0.1.0",load}]', result.stdout)

    def test_existing_start_goals_become_load_without_losing_options(self):
        cases = [('nostrlib', '{nostrlib,load}'),
                 ('{nostrlib,"0.1.0"}', '{nostrlib,"0.1.0",load}'),
                 ('{nostrlib,permanent}', '{nostrlib,load}'),
                 ('{nostrlib,temporary,[]}', '{nostrlib,load,[]}'),
                 ('{nostrlib,[]}', '{nostrlib,load,[]}'),
                 ('{nostrlib,[helper]}', '{nostrlib,load,[helper]}'),
                 ('{nostrlib,"0.1.0",[]}', '{nostrlib,"0.1.0",load,[]}'),
                 ('{nostrlib,"0.1.0",transient,[helper]}', '{nostrlib,"0.1.0",load,[helper]}')]
        for goal, expected in cases:
            with self.subTest(goal=goal):
                result = self.evaluate_build_config('kernel,' + goal + ',erm_user')
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn('VERIFIER_GOALS=[' + expected + ']', result.stdout)

    def test_packaged_profile_gets_the_same_verifier_goal(self):
        result = self.evaluate_build_config('kernel,erm_user', selected='erm_pkg')
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn('VERIFIER_GOALS=[{nostrlib,load}]', result.stdout)


if __name__ == '__main__':
    unittest.main()
