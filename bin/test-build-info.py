#!/usr/bin/env python3
"""Exercise the build-info hook without writing to the checkout."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


HOOK = Path(__file__).resolve().with_name("gen_build_info.sh")


class BuildInfoTest(unittest.TestCase):
    def test_build_environment(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "apps/damage/src/damage_build_info.erl"
            source.parent.mkdir(parents=True)
            for profile, explicit, expected in [
                ("", "", "dev"),
                ("", "staging", "staging"),
                ("", "prod", "prod"),
                ("default", "prod", "dev"),
                ("test", "", "dev"),
                ("preprod", "", "dev"),
                ("prod", "", "prod"),
                ("linux+prod", "", "prod"),
                ("prod+tts/", "", "prod"),
                ("prod+test", "", "dev"),
                ("dev+prod", "", "dev"),
            ]:
                with self.subTest(profile=profile, explicit=explicit):
                    env = dict(os.environ, DAMAGE_BUILD_ENV=explicit)
                    env.pop("REBAR_BUILD_DIR", None)
                    if profile:
                        env["REBAR_BUILD_DIR"] = "/prod/_build/" + profile
                    subprocess.run(["sh", HOOK], cwd=tmp, env=env, check=True)
                    self.assertIn(f'build_env() -> <<"{expected}">>.',
                                  source.read_text().splitlines())


if __name__ == "__main__":
    unittest.main()
