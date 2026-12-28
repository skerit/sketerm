"""`zig build coverage`: which lines of src/ the unit tests and the window rig run.

    zig build coverage                         unit tests and the whole window rig
    zig build coverage -Dcoverage=unit         the unit tests alone
    zig build coverage -Dcoverage=FILES,QUAKE  the rig's parts whose names begin so
    zig build coverage -Dcoverage=tests        the unit tests, and every test's own lines
    python3 dist/coverage.py lost BEFORE AFTER...  lines that ran in BEFORE and in no AFTER

BEFORE and AFTER are copies of zig-out/coverage/lines.txt, which knows a line by
its text: tests may change in between, the code under test may not.
coverage.c does the measuring and says how.
"""
import argparse, bisect, collections, glob, os, re, shutil, struct, subprocess, sys, time

OUT = "zig-out/coverage"
PART = re.compile(r": (?:ok  |FAIL) +(\d+) s  (\w+)")  # what src/smoke/parts.zig says of one
LEFT_OUT = """\
How it is counted: a line exists when a measured program has machine code for it,
and it ran when any of that code did. Test blocks and the rigs (src/smoke*) are
not counted. Left out: code no measured program contains (sketerm-webengine,
macOS, functions nothing uses). A line that ran is not a line that was checked.
"""
ONLY_THE_WINDOW_RIG = "What only the other rigs run (smoke-mcp, smoke-web, ...) counts as not run here: see dist/round.py --map."


class Source:
    """src/, without its test blocks."""

    def __init__(self, root):
        self.root, self.files = root, {}

    def file(self, path):
        if path not in self.files:
            text = open(os.path.join(self.root, path), errors="replace").read().split("\n")
            test, i = set(), 0
            while i < len(text):
                if re.match(r"test\b.*\{\s*$", text[i]):
                    begin = i
                    while i < len(text) - 1 and text[i] != "}":
                        i += 1
                    test.update(range(begin + 1, i + 2))
                i += 1
            functions = [(i + 1, m[1]) for i, t in enumerate(text)
                         if (m := re.match(r"\s*(?:pub |export |inline )*fn (\w+)\(", t)) and i + 1 not in test]
            self.files[path] = text, test, functions
        return self.files[path]

    def counts(self, line):
        path, number = line
        if path.startswith(("smoke", "test_runner")):
            return False
        text, test, _ = self.file(path)
        return number <= len(text) and number not in test

    def function(self, line):
        path, number = line
        functions = self.file(path)[2]
        i = bisect.bisect(functions, (number, "~")) - 1
        return f"{path} {functions[i][1] if i >= 0 else '(top)'}"

    def by_text(self, lines):
        """{line: (path, text, which of the lines with that text)}"""
        keys = {}
        for path in {p for p, _ in lines}:
            text, test, _ = self.file(path)
            seen = collections.Counter()
            for number, t in enumerate(text, 1):
                if number not in test:
                    t = t.strip()
                    seen[t] += 1
                    if (path, number) in lines:
                        keys[path, number] = path, t, seen[t]
        return keys


def measure(out, lib, src, programs, bins, command, **env):
    """Runs `command`; {part: lines}, the lines that exist, the output, whether it passed."""
    os.makedirs(out)
    env = {**os.environ, **env, "LD_PRELOAD": lib, "COVERAGE_OF": ":".join(programs), "COVERAGE_SRC": src.root,
           "COVERAGE_BINS": ":".join(os.path.abspath(b) for b in bins), "COVERAGE_OUT": os.path.abspath(out)}
    log = out + "/output.log"  # no pipe: a daemon that outlives the tests would hold it open
    with open(log, "w") as to, open(log, errors="replace") as back:
        p = subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL, stdout=to, stderr=to)
        while p.poll() is None:
            time.sleep(0.5)
            print("".join(l for l in back.readlines() if PART.search(l)), end="", flush=True)
    output = open(log, errors="replace").readlines()
    parts, exist = collections.defaultdict(set), set()
    for table in glob.glob(out + "/*.lines"):
        rows = read_rows(table)
        good = {r for r in set(rows) if src.counts(r)}
        exist |= good
        for hits in glob.glob(f"{out}/*/{os.path.basename(table)[:-6]}.hits"):
            ran = {rows[i] for i, hit in enumerate(open(hits, "rb").read()[:len(rows)]) if hit}
            parts[os.path.basename(os.path.dirname(hits))] |= ran & good
    if not exist:
        sys.exit("coverage: nothing was measured\n" + "".join(output[-20:]))
    return parts, exist, output, p.returncode == 0


def read_rows(table):
    with open(table) as f:
        return [(p, int(n)) for p, _, n in (l.rstrip("\n").rpartition(":") for l in f)]


def per_test(out, src, program):
    """Writes each unit test's time, lines, and how many of those no other test runs; all the lines."""
    rows = read_rows(f"{out}/{program}.lines")
    counts = {r: src.counts(r) for r in set(rows)}
    names = dict(l.rstrip("\n").split(" ", 1) for l in open(f"{out}/{program}.tests"))
    data, at, tests = open(f"{out}/{program}.marks", "rb").read(), 0, []
    while at < len(data):
        row, ms, count = struct.unpack_from("3I", data, at)
        lines = {rows[i] for i in struct.unpack_from(f"{count}I", data, at + 12)}
        at += 12 + 4 * count
        if str(row) in names:
            tests.append((rows[row], names[str(row)].split(".test.", 1)[-1], ms, {l for l in lines if counts[l]}))
    times = collections.Counter(l for *_, lines in tests for l in lines)
    runs = collections.defaultdict(list)
    for i, t in enumerate(tests):
        for l in t[3]:
            runs[l].append(i)
    with open(out + "/../tests.txt", "w") as f:
        f.write("ms\tlines\tonly here\ttest\tname\tanother test that runs all of its lines\n")
        for i, (where, name, ms, lines) in enumerate(tests):
            only = sum(times[l] == 1 for l in lines)
            inside = ""
            if lines and not only:
                rare = min(lines, key=lambda l: times[l])
                over = [k for k in runs[rare] if k != i and lines <= tests[k][3]]
                if over:
                    k = min(over, key=lambda k: (tests[k][0][0] != where[0], len(tests[k][3])))
                    inside = "%s:%d %s" % (*tests[k][0], tests[k][1])
            f.write(f"{ms}\t{len(lines)}\t{only}\t{where[0]}:{where[1]}\t{name}\t{inside}\n")
    print(f"{len(tests)} tests, each with its time and lines: {OUT}/tests.txt")
    return set(runs)


def report(src, unit, rig, exist, seconds):
    """The report, most interesting first; the caller prints the beginning of each table."""
    ran = unit | set().union(*rig.values())
    window = set().union(*rig.values())
    folders = collections.defaultdict(set)
    for line in exist:
        folders[os.path.dirname(line[0]) or "(src)"].add(line)
    in_window = {l for l in exist if l[0].startswith(("ui/", "render/"))}
    rows = [("window code (ui, render)", in_window), ("all other code", exist - in_window), ("everything", exist)]
    rows += sorted(folders.items(), key=lambda x: -len(x[1]))
    share = lambda some, all: f"{100 * len(some & all) / max(1, len(all)):8.1f}%" if some else "        -"
    tables = [("folder                       lines     unit   window     both  nothing runs",
               [f"{name:26}{len(l):8}{share(unit, l)}{share(window, l)}{share(ran, l)}{len(l - ran):14}" for name, l in rows], 45)]
    missed, size = collections.Counter(), collections.Counter()
    for line in exist:
        for name in src.function(line), line[0]:
            size[name] += 1
            missed[name] += line not in ran
    for what, wanted in ("files", False), ("functions", True):
        tables.append((f"the {what} with the most lines that nothing runs",
                       [f"{n:6} of {size[name]:5}  {name}" for name, n in missed.most_common() if n and (" " in name) == wanted], 20))
    if rig:
        parts_of = collections.Counter(l for lines in rig.values() for l in lines)
        def part(name):
            only = {l for l in rig[name] if parts_of[l] == 1}
            return f"{name:20}{seconds.get(name, '?'):>6}{len(rig[name]):8}{len(only):16}{len(only - unit):24}"
        tables.append(("part                seconds   lines  only this part  and not the unit tests",
                       [part(p) for p in sorted(rig, key=lambda p: -int(seconds.get(p, 0)))], 12))
    with open(OUT + "/report.txt", "w") as f:
        for title, lines, _ in tables:
            f.write("\n".join([title, *lines, "", ""]))
        f.write(f"{LEFT_OUT}{ONLY_THE_WINDOW_RIG}\n")
    with open(OUT + "/lines.txt", "w") as f:
        for line, (path, text, which) in sorted(src.by_text(exist).items()):
            f.write(f"{'+' if line in ran else '-'}\t{path}\t{which}\t{text}\n")
    for title, lines, count in tables:
        print("\n".join(["", title, *lines[:count]]))
    print(f"\n{LEFT_OUT}{ONLY_THE_WINDOW_RIG}\nAll of it: {OUT}/report.txt; every line, + when it ran: {OUT}/lines.txt")


def lost(before, *after):
    read = lambda path: {tuple(l.rstrip("\n").split("\t", 3)[1:]): l[0] for l in open(path)}
    then, now = read(before), collections.defaultdict(lambda: "gone")
    for path in after:
        for key, mark in read(path).items():
            now[key] = mark if now[key] != "+" else "+"
    missing = [(key, now[key]) for key, mark in then.items() if mark == "+" and now[key] != "+"]
    for (path, _, text), mark in missing:
        print(f"{path}: {text}" + ("   (no program has code for it any more)" if mark == "gone" else ""))
    print(f"{len(missing)} lines ran before and do not now, {sum(m == '+' and then.get(k) != '+' for k, m in now.items())} the other way round")
    return bool(missing)


def main():
    if sys.argv[1:2] == ["lost"] and len(sys.argv) > 3:
        return lost(*sys.argv[2:])
    args = argparse.ArgumentParser()
    for name in "--lib", "--src", "--unit", "--rig", "--bin-dir", "--parts":
        args.add_argument(name, default="")
    args.add_argument("--each-test", action="store_true")
    args = args.parse_args()
    lib, src = os.path.abspath(args.lib), Source(os.path.realpath(args.src) + "/")
    shutil.rmtree(OUT, ignore_errors=True)
    unit, rig, exist, seconds, passed = set(), {}, set(), {}, True
    if args.unit:
        print("coverage: the unit tests", flush=True)
        program = os.path.basename(args.unit)
        parts, exist, output, passed = measure(OUT + "/unit", lib, src, [program, "sketerm-mux"],
                                               [os.path.dirname(args.unit), args.bin_dir], [os.path.abspath(args.unit)],
                                               **({"COVERAGE_TESTS": "1"} if args.each_test else {}))
        unit = set().union(*parts.values())
        print("".join(l for l in output if re.search(r"\.\.\.FAIL|^\d+ passed|^All \d+ tests", l)), end="")
        if args.each_test:
            unit |= per_test(OUT + "/unit", src, program)
    if args.rig:
        print("coverage: the window rig", flush=True)
        rig, more, output, ok = measure(OUT + "/window", lib, src, ["sketerm", "sketerm-mux"], [args.bin_dir],
                                        [os.path.abspath(args.rig), "--bin-dir", args.bin_dir], SKETERM_SMOKE_E2E=args.parts)
        exist, passed = exist | more, passed and ok
        seconds = {m[2]: m[1] for l in output if (m := PART.search(l))}
        print("".join(l for l in output if " parts in " in l), end="")
    report(src, unit, rig, exist, seconds)
    if not passed:
        print(f"coverage: something FAILED, so lines may be missing above; see the output.log files below {OUT}")
    return not passed


if __name__ == "__main__":
    sys.exit(main())
