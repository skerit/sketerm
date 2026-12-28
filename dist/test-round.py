#!/usr/bin/env python3
"""What dist/round.py calls passed, on a tree of its own whose programs are scripts."""
import os, shutil, subprocess, sys, tempfile, unittest
from pathlib import Path

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import round as real

PACKAGES = "/var/cache/pacman/pkg/"
READY = ["gui", "mux", "mcp", "lsp-stub", "unit", "webengine", "unit-web", "unit-web-native", *real.CHECKS]
RIG = """#!/bin/sh
if [ "$1" = --list-parts ]; then printf '%b' '{parts}'; exit; fi
[ -e "fail/$SKETERM_SMOKE_PART" ] || exit 0
echo "FAIL: as the test wants"
exit 1
"""


def script(path, text):
    path.write_text(text)
    path.chmod(0o755)


class Rounds(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.bin = self.root / "zig-out/dev-bin"
        for folder in ("dist", "src", "fail", "cache/sketerm", "tools", "zig-out/dev-bin"):
            (self.root / folder).mkdir(parents=True)
        shutil.copy(HERE / "round_map.py", self.root / "dist")
        text = (HERE / "round.py").read_text()
        self.assertIn(PACKAGES, text)
        (self.root / "dist/round.py").write_text(text.replace(PACKAGES, f"{self.root}/no-packages/"))
        for name, case in (("untrusted", "WebUntrustedTests"), ("untrusted-acks", "AckTests"), ("public", "Public")):
            (self.root / f"dist/test-web-{name}.py").write_text(f"class {case}:\n    def test_01_one(self):\n        pass\n")
        for name in ("test-round-map.py", "test-round.py", "test-web-untrusted-netns.sh", "test-skew.sh"):
            (self.root / "dist" / name).write_text("")
        (self.root / "build.zig").write_text('const UBO_VERSION = "1";\n')
        for program in self.programs():
            rigs = [rig for rig, r in real.RIGS.items() if r.program == program]
            self.table(program, rigs)
            self.lists(program, rigs)
        for name in ("unit-tests", "unit-web", "unit-web-loader", "unit-web-supervisor", "zig16"):
            script(self.bin / name, "#!/bin/sh\n")
        for tool in ("rm", "bash"):  # and no systemd-run
            (self.root / "tools" / tool).symlink_to(shutil.which(tool))
        self.build(works=True)

    def programs(self):
        return sorted({r.program for r in real.RIGS.values()})

    def table(self, program, rigs):
        rows = "".join(f'    pub const @"{rig}" = @import("x.zig");\n' for rig in rigs)
        (self.root / f"src/smoke_{program.replace('-', '_')}.zig").write_text(f"const rigs = struct {{\n{rows}}};\n")

    def lists(self, program, rigs):
        parts = "".join(f"{rig} SKETERM_X ONE \\n{rig} SKETERM_X TWO \\n" if rig == "smoke-mcp" else rig + "\\n" for rig in rigs)
        for rig in (rig for rig, r in real.RIGS.items() if r.program == program):
            script(self.bin / rig, RIG.format(parts=parts))

    def build(self, works):
        ready = " ".join(f"zig-out/round/ready/{name}" for name in READY + (self.programs() if works else []))
        script(self.root / "tools/zig", f"#!/bin/sh\nfor f in {ready}; do : > $f; done\nexit {0 if works else 1}\n")

    def round(self, *asked, zig16=True):
        """The exit code of a round and what it said."""
        env = {k: v for k, v in os.environ.items() if not k.startswith("SKETERM_") and k not in ("LD_PRELOAD", "ZIG")}
        env |= {"PATH": str(self.root / "tools"), "XDG_CACHE_HOME": str(self.root / "cache")}
        if zig16:
            env["SKETERM_ZIG16"] = str(self.bin / "zig16")
        done = subprocess.run([sys.executable, "-B", self.root / "dist/round.py", *asked], env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=60)
        return done.returncode, done.stdout

    def goes(self, code, *asked, **how):
        got, said = self.round(*asked, **how)
        self.assertEqual(got, code, said)
        return said

    def test_rest_runs_what_failed_since_it_passed(self):
        self.goes(0)
        self.assertIn(f"round: {len(real.CHECKS)} passed, 0 failed", self.goes(0, "rest"))  # the build's own checks
        (self.root / "fail/TWO").write_text("")
        self.goes(1, "mcp")
        said = self.goes(1, "rest")
        self.assertIn("mcp/TWO: FAIL", said)
        self.assertNotIn("mcp/ONE", said)
        (self.root / "fail/TWO").unlink()
        self.assertRegex(self.goes(0, "rest"), r"ok .* mcp/TWO")
        self.assertNotIn("mcp/TWO", self.goes(0, "rest"))

    def test_rest_runs_what_did_not_build(self):
        self.goes(0)
        self.build(works=False)
        self.goes(1, "mcp")
        self.build(works=True)
        said = self.goes(0, "rest")
        self.assertRegex(said, r"ok .* mcp/ONE")
        self.assertNotIn("broker", said)

    def test_a_rig_that_no_program_holds_stops_the_round(self):
        core = [rig for rig, r in real.RIGS.items() if r.program == "rigs-core" and rig != "smoke-fuse"]
        self.lists("rigs-core", core)
        self.assertIn("smoke-fuse", self.goes(1))
        self.table("rigs-core", core)
        said = self.goes(1)
        self.assertIn("smoke-fuse", said)
        self.assertNotIn("the build", said)

    def test_without_the_older_zig_it_is_no_pass_unless_asked_for(self):
        said = self.goes(1, zig16=False)
        self.assertRegex(said.splitlines()[-1], "FAILED.*Zig 0.16")
        said = self.goes(0, "--no-zig16", zig16=False)
        self.assertRegex(said.splitlines()[-1], "nobody looked.*Zig 0.16.*as asked")
        self.assertRegex(self.goes(1, "rest", zig16=False).splitlines()[-1], "FAILED.*Zig 0.16")
        self.assertNotIn("Zig 0.16", self.goes(0, "mcp", zig16=False))


if __name__ == "__main__":
    unittest.main()
