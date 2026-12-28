#!/usr/bin/env python3
"""What dist/round_map.py lets a change touch, on a small tree of its own."""
import json, subprocess, sys, tempfile, unittest
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent))
import round_map

FILES = {
    "src/limits.zig": "pub const MOST = 5;\n",
    "src/all.zig": 'pub const limits = @import("limits.zig");\n',
    "src/a.zig": '''const limits = @import("all.zig").limits;

/// Says one.
pub fn one() u8 {
    return limits.MOST;
}

fn two(
    x: u8,
) u8 {
    const inner = struct {
        fn three() u8 {
            return 3;
        }
    };
    return x + inner.three();
}

inline fn worked_out() u8 {
    return 4;
}

const TABLE = [_]u8{ 1, 2 };

test "one" {
    _ = one();
}
''',
    "src/web/engine.zig": "pub fn page() void {\n    paint();\n}\n",
    "src/webengine.zig": 'const engine = @import("web/engine.zig");\n',
    "src/hook.zig": 'const yes = @hasDecl(T, "magic");\n',
    "src/config.zig": 'const limits = @import("limits.zig");\npub const Config = struct {\n    most: u8 = limits.MOST,\n};\n',
    "src/uses.zig": 'const config = @import("config.zig");\nfn uses() void {\n    _ = config.Config{};\n}\nfn not() void {\n    go();\n}\n',
    "src/other.zig": "pub fn other() void {\n    go();\n}\n",
    "docs/guide.md": "hello\n",
    "build.zig": "build\n",
}
RAN = {"src": {"a.zig\tone": ["p/one"], "a.zig\ttwo": ["p/two"], "a.zig\tthree": ["p/two"], "other.zig\tother": ["p/other"],
               "uses.zig\tuses": ["p/uses"], "uses.zig\tnot": ["p/other"]}}
PARTS = ["p/one", "p/other", "p/two", "p/uses", "p/web"]


class Map(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = round_map.ROOT = Path(self.temporary.name)
        for name, text in FILES.items():
            self.write(name, text)
        subprocess.run(["git", "init", "-q", self.root], check=True)
        self.map = self.root / ".git/map.json"
        self.map.write_text(json.dumps(dict(
            names=PARTS, programs=[[], [], [], [], [round_map.ENGINE]], hashes=round_map.hashes(), others=round_map.others(),
            code={"a.zig": ["one", "three", "two"], "other.zig": ["other"], "uses.zig": ["uses", "not"]},
            ran={k: [PARTS.index(p) for p in who] for k, who in RAN["src"].items()})))

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def change(self, name, old, new):
        self.write(name, FILES[name].replace(old, new, 1))
        found = round_map.Change(self.map)
        self.assertTrue(found.touches("unit/1") and found.touches("p/never-seen"))
        return [p for p in PARTS if found.touches(p)]

    def test_nothing(self):
        self.assertEqual(self.change("src/a.zig", "one", "one"), [])

    def test_a_comment_is_no_change(self):
        self.assertEqual(self.change("src/a.zig", "/// Says one.", "/// Says five."), [])

    def test_a_function_brings_the_parts_that_run_it(self):
        self.assertEqual(self.change("src/a.zig", "return limits.MOST", "return 1 + limits.MOST"), ["p/one"])

    def test_a_function_inside_a_function(self):
        self.assertEqual(self.change("src/a.zig", "return 3", "return 4"), ["p/two"])
        self.assertEqual(self.change("src/a.zig", "return x +", "return x -"), ["p/two"])

    def test_a_signature_over_several_lines(self):
        self.assertEqual(self.change("src/a.zig", "    x: u8,", "    x: u16,"), ["p/two"])

    def test_what_is_outside_of_functions_brings_the_whole_file(self):
        self.assertEqual(self.change("src/a.zig", "{ 1, 2 }", "{ 1, 3 }"), ["p/one", "p/two"])

    def test_a_function_without_machine_code_brings_the_whole_file(self):
        self.assertEqual(self.change("src/a.zig", "return 4", "return 5"), ["p/one", "p/two"])

    def test_a_constant_brings_its_users_through_the_files_that_pass_it_on(self):
        self.assertEqual(self.change("src/limits.zig", "5", "6"), ["p/one", "p/two", "p/uses"])

    def test_a_function_that_the_compiler_runs_for_a_table(self):
        self.write("src/table.zig", 'const other = @import("other.zig");\nconst T = other.other();\n')
        self.map.write_text(json.dumps(dict(json.loads(self.map.read_text()), hashes=round_map.hashes(),
                                            code={"other.zig": ["other"], "table.zig": ["look"]},
                                            ran={"other.zig\tother": [1], "table.zig\tlook": [3]})))
        self.assertEqual(self.change("src/other.zig", "go", "stay"), ["p/other", "p/uses"])

    def test_a_test_alone_brings_only_the_unit_tests(self):
        self.assertEqual(self.change("src/a.zig", "_ = one();", "_ = two(1);"), [])

    def test_a_new_function_that_something_asks_for_by_name(self):
        self.assertEqual(self.change("src/other.zig", "pub fn other", "pub fn magic() void {}\n\npub fn other"), ["p/other"])

    def test_the_browser_helper_brings_every_part_that_starts_one(self):
        self.assertEqual(self.change("src/web/engine.zig", "paint", "draw"), ["p/web"])
        self.assertTrue(round_map.Change(self.map).touches("unit-web/zig"))
        self.write("src/web/engine.zig", FILES["src/web/engine.zig"])
        self.assertFalse(round_map.Change(self.map).touches("unit-web/zig"))

    def test_words_and_the_build(self):
        self.assertEqual(self.change("docs/guide.md", "hello", "bye"), [])
        self.assertEqual(self.change("build.zig", "build", "built"), PARTS)

    def test_a_file_that_is_gone(self):
        (self.root / "src/other.zig").unlink()
        found = round_map.Change(self.map)
        self.assertEqual([p for p in PARTS if found.touches(p)], ["p/other"])


if __name__ == "__main__":
    unittest.main()
