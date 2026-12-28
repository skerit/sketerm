#!/usr/bin/env python3
"""The whole round of tests: `zig build round`, or `python3 dist/round.py`.

    dist/round.py              everything
    dist/round.py rest         what did not pass last time
    dist/round.py --changed    only what the change can touch (dist/round_map.py)
    dist/round.py e2e/FILES mcp   the parts whose names begin so
    dist/round.py --map        everything, writing the map for --changed and a coverage report
    dist/round.py --list       the names, with the seconds and cores of last time (and --changed: only those)

One `zig build round-build` makes every program; a part starts as soon as its
programs are there, the one that took longest last time first, while there is
room for it: processor threads, memory, windows and browser helpers. Each part
runs in a cgroup of its own, which says what it used and ends what it leaves.
The round fails when a part does, and when it takes longer than 10 minutes.
Logs: zig-out/round/logs.
"""
import argparse, contextlib, dataclasses, fcntl, glob, json, os, re, resource, shutil, signal, subprocess, sys, tempfile, time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import round_map

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "zig-out/round"
BIN = ROOT / "zig-out/dev-bin"
HELPER = ROOT / "zig-out/bin/sketerm-webengine"
CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "sketerm"
COVERAGE = OUT / "coverage"
MEMORY = CACHE / "round"  # what each part took last time, on this machine

LIMIT = 600     # seconds for everything; longer is a failure
THREADS = 12    # processor threads, never more: the rest is the user's
GIGABYTES = 16
# How many parts may have one at a time.
KINDS = {"window": 14, "helper": 10}
# A thread is half a core: with three quarters of them busy the checks still get their turn in time.
BUSY = 0.75
UNIT_SHARES = 8


@dataclasses.dataclass
class Rig:
    """One smoke rig: the program that holds it, what must be built, its arguments, what each part has."""
    program: str
    needs: str
    args: list = dataclasses.field(default_factory=list)
    kinds: str = ""


UBO = re.search(r'UBO_VERSION = "(.*)"', (ROOT / "build.zig").read_text())[1]
DRIVE = ["--bin-dir", str(BIN)]
MUX, MCP = str(BIN / "sketerm-mux"), str(BIN / "sketerm-mcp")
WINDOW = dict(program="rigs-gui", needs="gui mux", args=DRIVE, kinds="window")
RIGS = {
    "smoke-e2e": Rig("rigs-gui", "gui mux webengine", DRIVE, "window"),
    "smoke-dragout": Rig("rigs-gui", "gui mux webengine", DRIVE, "window"),
    "smoke-lsp-gui": Rig("rigs-gui", "gui mux lsp-stub", DRIVE, "window"),
    **{name: Rig(**WINDOW) for name in (
        "smoke-agents-gui", "smoke-atspi", "smoke-columns", "smoke-drives", "smoke-edsession", "smoke-files",
        "smoke-machines", "smoke-split", "smoke-tree", "smoke-usage")},
    "smoke-unit-screen": Rig("rigs-gui", "mux unit", [*DRIVE, "--tests", str(BIN / "unit-tests")], "window"),
    "smoke-stream": Rig("rigs-gui", "mux"),
    "smoke-webax": Rig("rigs-gui", ""),
    "smoke-cell": Rig("rigs-gui", ""),
    "smoke-gl-core": Rig("rigs-gui", ""),
    "smoke-image": Rig("rigs-gui", ""),
    "smoke-transparency": Rig("rigs-gui", ""),
    "smoke-editor": Rig("rigs-gui", "lsp-stub", DRIVE),
    "smoke-mcp": Rig("rigs-core", "gui mux webengine", [*DRIVE, "--web-bin", str(HELPER)]),
    "smoke-mux": Rig("rigs-core", "mux mcp", [MUX, MCP]),
    "smoke-broker": Rig("rigs-core", "mux mcp", [MUX, MCP]),
    "smoke-udp": Rig("rigs-core", "mux", [MUX]),
    "smoke-foreign": Rig("rigs-core", ""),
    "smoke-video": Rig("rigs-core", ""),
    "smoke-fs": Rig("rigs-core", ""),
    "smoke-fuse": Rig("rigs-core", ""),
    "smoke-web": Rig("rigs-web", "mux webengine", [str(HELPER), MUX, str(CACHE / f"webext-fixtures/ublock_origin-{UBO}.xpi")], "helper"),
    "test-skew": Rig("rigs-core", "mux"),
}
# Not here: smoke-a11y needs a Mac.
NOT_HERE = {"smoke-a11y-macos"}
# These are not rigs in a program of many; each name is one test in a script or a share of the unit tests.
COMPILES = ("zig16/compiles",)  # after the build, which the others wait for; how long it takes says nothing about next time
CHECKS = ("check-core", "portable-x86_64-linux-musl", "portable-aarch64-macos")


class Part:
    def __init__(self, name, argv, needs="", kinds="", env=None, alone=False):
        self.name, self.argv, self.needs, self.env = name, [str(a) for a in argv or ()], set(needs.split()), env or {}
        self.kinds, self.alone = kinds.split(), alone
        self.took = None  # {seconds, cores, megabytes} of last time
        self.process = self.group = self.started = None
        self.cpu = self.peak = 0
        self.programs, self.folders, self.seen = set(), set(), set()
        self.hidden = False  # it started a program of ours without the coverage library
        self.killed = ""

    @property
    def log(self):
        return OUT / "logs" / (self.name + ".log")

    def expected(self, what, unknown):
        return (self.took or {}).get(what, unknown)


# ---- what there is to run ---------------------------------------------------

def tests_of(script, case):
    """The test methods of one unittest class, from its text."""
    text = (ROOT / "dist" / script).read_text()
    body = re.split(r"^class ", text[re.search(rf"^class {case}\b", text, re.M).end():], maxsplit=1, flags=re.M)[0]
    return re.findall(r"^    def (test_\w+)", body, re.M)


def fixed_parts():
    """Everything whose parts are known before anything is built."""
    seed = "--seed=0x%x" % int.from_bytes(os.urandom(4))
    parts = [Part(f"unit/{i}", [BIN / "unit-tests", f"--share={i}/{UNIT_SHARES}", seed], "unit mux") for i in range(1, UNIT_SHARES + 1)]
    parts += [Part("unit-web/zig", [BIN / "unit-web", seed], "unit-web"),
              Part("unit-web/loader", [BIN / "unit-web-loader"], "unit-web-native"),
              Part("unit-web/supervisor", [BIN / "unit-web-supervisor"], "unit-web-native")]
    browser = ["--bin-dir", BIN, "--helper", HELPER, "--in-place"]
    python = [sys.executable, "-B"]
    needs = "mcp mux webengine"
    netns = ["bash", ROOT / "dist/test-web-untrusted-netns.sh", *browser]
    parts.append(Part("untrusted/rig", [*python, ROOT / "dist/test-web-untrusted.py", "--rig-only"]))
    parts += [Part("untrusted/" + t[5:], [*netns, "--test", t], needs, "helper") for t in tests_of("test-web-untrusted.py", "WebUntrustedTests")]
    parts += [Part("acks/" + t[5:], [*python, ROOT / "dist/test-web-untrusted-acks.py", *browser, "--test", t], needs, "helper")
              for t in tests_of("test-web-untrusted-acks.py", "AckTests")]
    public = tests_of("test-web-public.py", "Public")
    for some in (public[i:i + 6] for i in range(0, len(public), 6)):  # short ones, on one browser
        parts.append(Part(f"public/{some[0][5:7]}-{some[-1][5:7]}", [*python, ROOT / "dist/test-web-public.py", *browser,
                                                                    *(w for t in some for w in ("--test", t))], needs, "helper"))
    parts += [Part("round/map", [*python, ROOT / "dist/test-round-map.py"]), Part("round/rounds", [*python, ROOT / "dist/test-round.py"])]
    zig16 = older_zig()
    parts += [Part("zig16/format", zig16 and [zig16, "fmt", "--check", "src", "build.zig"]),
              Part("zig16/compiles", zig16 and [zig16, "build", "check-all", "-j4", "--summary", "failures"], env={"ZIG_PROGRESS": "0"})]
    return parts


def rig_parts(program):
    """The parts of the rigs in one built program, as it names them itself; an error when RIGS names others."""
    listed = subprocess.run([BIN / next(n for n, r in RIGS.items() if r.program == program), "--list-parts"],
                            capture_output=True, text=True, timeout=20, check=True).stdout
    lines = [(line.split() + ["", "", ""])[:4] for line in listed.splitlines()]
    check_table(program, {line[0] for line in lines}, "says --list-parts")
    parts = []
    for rig_name, variable, name, alone in lines:
        rig = RIGS[rig_name]
        short = rig_name.removeprefix("smoke-")
        needs, kinds = rig.needs + " " + rig.program, rig.kinds
        if short in ("e2e", "mcp") and "WEB" in name:
            kinds += " helper"
        argv = [BIN / rig_name, *rig.args]
        if rig_name == "test-skew":
            argv = ["bash", ROOT / "dist/test-skew.sh", os.environ.get("ZIG", "zig"), MUX, BIN / rig_name]
        env = {f"{variable}_{name}_ONLY": "1", "SKETERM_SMOKE_PART": name} if name else {"SKETERM_SMOKE_PART": short}
        parts.append(Part(short + ("/" + name if name else ""), argv, needs, kinds, env, alone == "alone"))
    return parts


def check_rigs_are_all_here():
    """A rig that nobody added to the round would never run: that is an error, not a gap."""
    files = {m[1].replace("_", "-") for f in glob.glob(str(ROOT / "src/smoke_*.zig"))
             if (m := re.search(r"/(smoke_\w+)\.zig$", f)) and re.search(r"^pub fn main\(", Path(f).read_text(), re.M)}
    files -= {"smoke-rigs-gui", "smoke-rigs-core", "smoke-rigs-web", "smoke-skew"} | NOT_HERE
    missing = files - set(RIGS)
    if missing:
        sys.exit("round: not in RIGS of dist/round.py: " + ", ".join(sorted(missing)))
    for program in {r.program for r in RIGS.values()}:
        table = ROOT / "src" / f"smoke_{program.replace('-', '_')}.zig"
        check_table(program, set(re.findall(r'^    pub const @"([\w-]+)" = @import', table.read_text(), re.M)), f"has {table.name}")
    for f in glob.glob(str(ROOT / "src/smoke_*.zig")):
        if re.search(r"^const SUITE\b", Path(f).read_text(), re.M):
            sys.exit(f"round: SUITE in {f} must be `pub`, or its parts are not seen")


def check_table(program, there, who):
    """The rigs a program holds are those that RIGS gives it, or one of them never runs."""
    ours = {name for name, r in RIGS.items() if r.program == program}
    if there != ours:
        sys.exit(f"round: {program} {who} other rigs than RIGS of dist/round.py: {', '.join(sorted(there ^ ours))}")


def older_zig():
    """Zig 0.16, which must keep compiling the tree: $SKETERM_ZIG16, or pacman's package unpacked into the cache."""
    given = os.environ.get("SKETERM_ZIG16")
    if given:
        return given
    here = CACHE / "zig16/usr/bin/zig"
    packages = glob.glob("/var/cache/pacman/pkg/zig-0.16.*-x86_64.pkg.tar.zst")
    if not here.exists() and packages:
        with tempfile.TemporaryDirectory(dir=CACHE) as d:
            subprocess.run(["tar", "-xf", sorted(packages)[-1], "-C", d, "usr"], check=True)
            shutil.rmtree(CACHE / "zig16", ignore_errors=True)
            os.rename(d, CACHE / "zig16")
            os.mkdir(d)
    return str(here) if here.exists() else None


# ---- told by the build ------------------------------------------------------

def ready(name, programs):
    """`round.py --ready NAME [PROGRAM=PATH...]`, a step of the build: put the programs in place, then say so."""
    BIN.mkdir(parents=True, exist_ok=True)
    for program, path in (p.split("=", 1) for p in programs):
        to = BIN / program
        fresh = BIN / f".{program}.{os.getpid()}"
        with open(path, "rb") as a, open(fresh, "wb") as b:
            try:
                fcntl.ioctl(b, 0x40049409, a.fileno())  # FICLONE: btrfs shares the blocks, nothing is written
            except OSError:
                shutil.copyfileobj(a, b, 1 << 20)
        os.chmod(fresh, 0o755)
        for rig, r in RIGS.items():
            if r.program == program:
                link = BIN / f".{rig}.{os.getpid()}"
                os.link(fresh, link)
                os.rename(link, BIN / rig)
        os.rename(fresh, to)
    (OUT / "ready").mkdir(parents=True, exist_ok=True)
    (OUT / "ready" / name).write_text("")


# ---- cgroups ----------------------------------------------------------------

class Groups:
    """The round's own cgroup, and one below it for each part. Without systemd or cgroup v2 there are none:
    then nothing is measured but time, and the marker in the environment finds what a part left."""

    def __init__(self):
        self.top = None
        if not os.environ.get("SKETERM_ROUND_SCOPE"):
            return
        try:
            path = Path("/sys/fs/cgroup" + next(l for l in open("/proc/self/cgroup") if l.startswith("0::"))[3:].strip())
            (path / "round").mkdir(exist_ok=True)
            (path / "round/cgroup.procs").write_text(str(os.getpid()))
            (path / "cgroup.subtree_control").write_text("+cpu +memory +pids")
            self.top = path
        except OSError as e:
            say(f"no cgroups ({e})")

    def make(self, name, weight=100):
        if not self.top:
            return None
        group = self.top / re.sub(r"[^\w.-]", ".", name)
        group.mkdir(exist_ok=True)
        (group / "cpu.weight").write_text(str(weight))
        return group


def groups_of(part):
    """The part's group, and those of its daemons that moved out of it: the daemon that serves a user (here a
    pretended one) asks systemd for a unit of its own (src/mux/ownunit.zig). The marker in the environment says whose it is."""
    if part.group:
        yield part.group
        yield from moved(part.group.parent, f"={part.name}:{os.getpid()}")


def moved(top, mark):
    for group in top.parent.glob("sketerm-mux-*.scope"):
        with contextlib.suppress(OSError):
            if any(carries(pid, mark) for pid in (group / "cgroup.procs").read_text().split()):
                yield group


def carries(pid, mark):
    """Whether a process was started below a part; the mark `:PID` alone stands for every part of that runner."""
    with contextlib.suppress(OSError):
        return any(v.startswith(b"SKETERM_ROUND_PART=") and v.endswith(mark.encode()) for v in open(f"/proc/{pid}/environ", "rb").read().split(b"\0"))
    return False


def threads_used():
    """Seconds that the round's threads have worked, for anybody."""
    ours = {f"cpu{n}" for n in os.sched_getaffinity(0)}
    rows = (l.split() for l in open("/proc/stat"))
    return sum(sum(map(int, r[1:4] + r[6:9])) for r in rows if r[0] in ours) / os.sysconf("SC_CLK_TCK")


def cpu_seconds(group):
    return int(re.search(r"usage_usec (\d+)", (group / "cpu.stat").read_text())[1]) / 1e6


def megabytes(group):
    stat = (group / "memory.stat").read_text()
    return sum(int(re.search(rf"^{k} (\d+)", stat, re.M)[1]) for k in ("anon", "shmem")) >> 20


def named_by(pid):
    """What a process was started with: whether that measures coverage (or cannot be read), and the folders in /tmp it names."""
    env, args = (open(f"/proc/{pid}/{of}", errors="replace").read() for of in ("environ", "cmdline"))
    return "COVERAGE_PART=" in env or not args, set(re.findall(r"(/tmp/(?:sk|w[a-z]-)[^/\0:=]+)/", env + args))


def look_into(part, heir):
    """Which programs the part runs, and which folders in /tmp are theirs: a rig that is killed leaves its own."""
    for pid in (part.group / "cgroup.procs").read_text().split():
        with contextlib.suppress(OSError):
            name = open(f"/proc/{pid}/comm").read().strip()
            if (pid, name) not in part.seen:
                part.seen.add((pid, name))
                heir.tell(f"pid {pid}")
                part.programs.add(name)
                marked, folders = named_by(pid)
                for folder in folders - part.folders:
                    part.folders.add(folder)
                    if os.path.basename(folder) not in part.tmp_before:
                        heir.tell(f"folder {folder}")
                if name in ("sketerm", "sketerm-mux", "sketerm-mcp") and not marked:
                    part.hidden = True


def left_behind(part):
    """The processes a finished part left: {pid: what it is}."""
    if part.group:
        pids = [pid for group in groups_of(part) for pid in (group / "cgroup.procs").read_text().split()]
    else:
        pids = [pid for pid in os.listdir("/proc") if pid.isdigit() and carries(pid, f"={part.name}:{os.getpid()}")]
    names = {}
    for pid in pids:
        with contextlib.suppress(OSError):
            if open(f"/proc/{pid}/stat").read().rpartition(")")[2].split()[0] != "Z":
                names[int(pid)] = open(f"/proc/{pid}/cmdline").read().replace("\0", " ").strip()[:120] or open(f"/proc/{pid}/comm").read().strip()
    return names


def end(part):
    """End every process of the part, and only those."""
    if part.process.poll() is None:
        with contextlib.suppress(OSError):
            os.killpg(part.process.pid, signal.SIGKILL)
    for group in groups_of(part):
        with contextlib.suppress(OSError):
            (group / "cgroup.kill").write_text("1")
    if not part.group:
        for pid in left_behind(part):
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)


# ---- the round --------------------------------------------------------------

def say(text):
    print(text, flush=True)


stopped = 0


def on_stop(number, _):
    global stopped
    stopped = number


def environment():
    """The caller's, without what a sketerm pane or an earlier rig put there."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("SKETERM_") or k in ("SKETERM_SKEW_ZIG", "SKETERM_WEB_GPU")}
    env.setdefault("SKETERM_WEB_GPU", "0")
    return env


class Round:
    def __init__(self, options):
        self.options = options
        self.env = environment()
        self.groups = Groups()
        self.heir = Heir(self.groups.top)
        self.waiting, self.running, self.done = [], [], []
        self.failed, self.notes = {}, []
        self.change, self.untouched = None, 0
        self.built = {}  # program: after how many seconds
        self.skips = {}
        self.times = json.loads((MEMORY / "times.json").read_text()) if (MEMORY / "times.json").exists() else {}
        self.began = time.monotonic()
        self.build = None
        self.build_cores = self.most_memory = self.busy = self.others = 0
        self.busy_was = None
        self.used_before = threads_used()
        self.free = min(GIGABYTES << 10, available() - 3000)

    def clock(self):
        return time.monotonic() - self.began

    def wanted(self, part):
        o = self.options
        if o.no_zig16 and part.name.startswith("zig16/"):
            return False
        if self.change and not self.change.touches(part.name):
            self.untouched += 1
            return False
        if o.rest and part.name in self.passed:
            return False
        return not o.parts or any(part.name.startswith(p.removeprefix("smoke-")) for p in o.parts)

    def add(self, parts):
        for p in parts:
            if self.options.map:
                p.needs.add("coverage")
            p.took = self.times.get(p.name)
            if round_map.ENGINE in p.expected("programs", ()) and "helper" not in p.kinds:
                p.kinds.append("helper")
            if self.wanted(p):
                self.passed.discard(p.name)
                if p.argv:
                    self.waiting.append(p)
                else:
                    self.failed[p.name] = "NOT CHECKED: no Zig 0.16 here ($SKETERM_ZIG16)"
        self.waiting.sort(key=lambda p: (p.alone, -p.expected("seconds", 45)))
        self.remember_passed()

    def remember_passed(self):
        """For `rest`: what passed and was not asked for again since, whether that then ran, failed or was cut off."""
        (OUT / "passed").write_text("".join(name + "\n" for name in sorted(self.passed)))

    # -- the build

    def programs_asked_for(self):
        """What the parts named on the command line need; nothing: build everything."""
        needs = set()
        for asked in self.options.parts:
            rig = asked.removeprefix("smoke-").split("/")[0]
            for name, r in RIGS.items():
                if name.removeprefix("smoke-").startswith(rig):
                    needs |= {*r.needs.split(), r.program}
            for part in fixed_parts():
                if part.name.startswith(asked.removeprefix("smoke-")):
                    needs |= part.needs
        return needs | {"coverage"} if needs and self.options.map else needs

    def start_build(self):
        shutil.rmtree(OUT / "ready", ignore_errors=True)
        (OUT / "ready").mkdir(parents=True)
        (OUT / "logs").mkdir(exist_ok=True)
        for rig in RIGS:
            (ROOT / "zig-out" / rig).mkdir(exist_ok=True)  # where a rig puts its pictures
        only = self.programs_asked_for()
        self.build = Part("build", [os.environ.get("ZIG", "zig"), "build", "round-build", f"-j{THREADS}", "--summary", "all",
                                    *([f"-Dround-only={','.join(sorted(only))}"] if only else [])])
        self.launch(self.build, weight=50)
        self.ready = set()

    def look_at_build(self):
        fresh = set(os.listdir(OUT / "ready")) - self.ready
        for name in sorted(fresh):
            self.built[name] = self.clock()
            if name in CHECKS:
                say(f"ok   {self.clock():5.0f} s  compiles: {name}")
                self.done.append(name)
        self.ready |= fresh
        for program in ("rigs-gui", "rigs-core", "rigs-web"):
            if program in fresh:
                self.add(rig_parts(program))
        if self.build and self.build.process.poll() is not None:
            code = self.build.process.returncode
            self.finish_numbers(self.build)
            say(f"{'ok  ' if code == 0 else 'FAIL'} {self.clock():5.0f} s  the build ({self.build.cpu:.0f} s of processor time)")
            if code:
                self.failed["build"] = failure_of(self.build.log) + f" (see {rel(self.build.log)})"
            end(self.build)
            self.running.remove(self.build)
            self.build = None
            if set(os.listdir(OUT / "ready")) - self.ready:
                self.look_at_build()
            if code:
                for name, rig in RIGS.items():
                    short = name.removeprefix("smoke-")
                    if rig.program not in self.ready and (not self.options.parts or any(short.startswith(p.split("/")[0]) for p in self.options.parts)):
                        self.failed[short] = f"not run: {rig.program} did not build"
                        self.passed -= {p for p in self.passed if p.split("/")[0] == short}
                self.remember_passed()
            for p in [p for p in self.waiting if p.needs - self.ready]:
                self.waiting.remove(p)
                self.failed[p.name] = "not run: " + ", ".join(sorted(p.needs - self.ready)) + " did not build"

    # -- the parts

    def launch(self, part, weight=100):
        part.log.parent.mkdir(parents=True, exist_ok=True)
        part.group = self.groups.make(part.name, weight)
        procs = str(part.group / "cgroup.procs") if part.group else None
        part.tmp_before = set(os.listdir("/tmp"))
        parent = os.getpid()

        def child():
            die_with(parent)
            if procs:
                with open(procs, "w") as f:
                    f.write("0")
        env = {**self.env, **part.env, "SKETERM_ROUND_PART": f"{part.name}:{parent}"}
        if self.options.map and part is not self.build and not part.name.startswith("zig16"):
            env |= {"LD_PRELOAD": str(BIN / "libcoverage.so"), "COVERAGE_SRC": str(ROOT / "src") + "/", "COVERAGE_OUT": str(COVERAGE),
                    "COVERAGE_BINS": str(BIN),
                    "COVERAGE_OF": ":".join(["sketerm", "sketerm-mux", "sketerm-mcp", "sketerm-lsp-stub", "unit-tests", *RIGS]),
                    "COVERAGE_PART": part.name.replace("/", "~")}
        with open(part.log, "wb") as log:
            part.process = subprocess.Popen(part.argv, cwd=ROOT, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                            preexec_fn=child, start_new_session=True)
        part.started = time.monotonic()
        self.running.append(part)

    def fits(self, part):
        others = [p for p in self.running if p is not self.build]
        if part.alone:
            return not self.running
        if any(p.alone for p in others) or (self.build and part.name in COMPILES):
            return False
        for kind in part.kinds:
            if sum(kind in p.kinds for p in others) >= KINDS[kind]:
                return False
        if len(others) > 1 and self.busy + 0.5 > self.room():
            return False
        cores = self.build_cores + sum(p.expected("cores", 1) for p in others)
        memory = (megabytes(self.build.group) + 1500 if self.build and self.build.group else 0) \
            + sum(max(p.peak, p.expected("megabytes", 700)) for p in others)
        return not others or (cores + part.expected("cores", 1) <= self.room()
                              and memory + part.expected("megabytes", 700) <= self.free
                              and part.expected("megabytes", 700) + 3000 <= available())

    def start_parts(self):
        for part in list(self.waiting):
            if not part.needs - self.ready and self.fits(part):
                self.waiting.remove(part)
                self.launch(part)
                self.busy += 1  # until it is measured: a start costs more than what follows

    def measure(self):
        total = 0
        for p in self.running:
            if p.group:
                with contextlib.suppress(OSError):
                    now = megabytes(p.group)
                    p.peak = max(p.peak, now)
                    total += now
                    look_into(p, self.heir)
        self.most_memory = max(self.most_memory, total)
        if self.build and self.build.group:
            cpu, at = cpu_seconds(self.build.group), time.monotonic()
            was, then = getattr(self, "build_was", (0, self.build.started))
            if at - then >= 2:
                self.build_cores = min(self.room() * 0.7, (cpu - was) / (at - then))
                self.build_was = cpu, at
        elif not self.build:
            self.build_cores = 0
        used, at = threads_used(), time.monotonic()
        ours = cpu_seconds(self.groups.top) if self.groups.top else used
        used_then, ours_then, then = self.busy_was or (used, ours, at - 1)
        self.busy = (self.busy + (ours - ours_then) / (at - then)) / 2
        self.others = (self.others * 9 + max(0, used - used_then - ours + ours_then) / (at - then)) / 10
        self.busy_was = used, ours, at

    def room(self):
        """How many threads our work may keep busy: three quarters, less beside others so that a tenth stays free,
        but never under six tenths of that. Crowded in between somebody's builds the checks run out of time, and
        with less the round does."""
        most = THREADS * self.options.load
        return min(most, max(THREADS * 0.9 - self.others, most * 0.6))

    def finish_numbers(self, part):
        part.seconds = time.monotonic() - part.started
        if part.group:
            part.cpu = cpu_seconds(part.group)

    def reap(self):
        for part in [p for p in self.running if p is not self.build]:
            seconds = time.monotonic() - part.started
            most = LIMIT if part.name in COMPILES else max(180, 5 * part.expected("seconds", 80))
            if part.process.poll() is None:
                if seconds > most and not part.killed:
                    part.killed = f"ended after {seconds:.0f} s, {most:.0f} was the limit"
                    end(part)
                continue
            self.running.remove(part)
            time.sleep(0)
            left = left_behind(part)
            if left:  # what is on its way out gets two seconds
                until = time.monotonic() + 2
                while left and time.monotonic() < until:
                    time.sleep(0.05)
                    left = left_behind(part)
            self.finish_numbers(part)
            end(part)
            if left:
                self.notes.append(f"{part.name} left running: " + "; ".join(sorted(set(left.values()))))
            sweep(part, self.notes)
            code = part.process.returncode
            why = part.killed or (code and failure_of(part.log)) or ""
            say(f"{'FAIL' if why else 'ok  '} {part.seconds:5.0f} s  {part.name}" + (f": {why}" if why else ""))
            self.skips[part.name] = skipped(part.log)
            if why:
                self.failed[part.name] = why + f" ({rel(part.log)})"
            else:
                self.done.append(part.name)
                self.passed.add(part.name)
                self.remember_passed()
                now = dict(seconds=round(part.seconds, 1))
                if part.group:
                    now |= dict(cores=round(part.cpu / max(part.seconds, 0.1), 2), megabytes=part.peak, programs=sorted(part.programs))
                self.times[part.name] = {**self.times.get(part.name, {}), **now}
            self.finished.append(part)

    def run(self):
        self.finished = []
        if self.options.changed:
            self.change = change()
        everything = not (self.options.rest or self.options.parts or self.options.changed)
        self.passed = set() if everything or not (OUT / "passed").exists() else set((OUT / "passed").read_text().split())
        if self.options.map:
            shutil.rmtree(COVERAGE, ignore_errors=True)
            COVERAGE.mkdir(parents=True)
        self.start_build()
        self.add(fixed_parts())
        late = False
        measured = 0
        try:
            while (self.waiting or self.running) and not stopped:
                self.look_at_build() if self.build else None
                self.reap()
                self.start_parts()
                if time.monotonic() - measured > 0.5:
                    self.measure()
                    measured = time.monotonic()
                if self.clock() > LIMIT and not self.options.no_limit:
                    late = True
                    break
                time.sleep(0.05)
        finally:
            cut = list(self.running)
            for p in cut:  # a rig that is asked to end removes its folders itself
                with contextlib.suppress(OSError):
                    os.killpg(p.process.pid, signal.SIGTERM)
            until = time.monotonic() + 3
            while time.monotonic() < until and any(p.process.poll() is None for p in cut):
                time.sleep(0.05)
            for p in cut:
                end(p)
                p.process.wait()
                sweep(p, [])
            self.heir.tell("bye")
        if stopped:
            say(f"round: stopped after {self.clock():.0f} s")
            return 128 + stopped
        if late:
            for p in cut + self.waiting:
                self.failed[p.name] = "not finished in time" if p in cut else "not started in time"
        if not (late or self.options.rest or self.options.parts or self.options.changed or "build" in self.failed):
            here = {p.name for p in self.finished}
            self.times = {name: t for name, t in self.times.items() if name in here}  # parts that are gone
        (MEMORY / "times.json").write_text(json.dumps(self.times, indent=0, sort_keys=True))
        code = self.report(late)
        if self.options.map and not self.options.parts:
            if self.failed:
                say("round: the map does not know the parts that failed, so --changed always runs them")
            hidden = sorted(p.name for p in self.finished if p.hidden)
            if hidden:
                say(f"round: {len(hidden)} parts keep coverage from some of their programs, so --changed always runs them: {', '.join(hidden)}")
            known = [p for p in self.finished if p.name not in self.failed and not p.hidden]
            try:
                round_map.write(str(COVERAGE), {p.name: sorted(p.programs) for p in known},
                                {p.name: round(p.seconds) for p in self.finished}, MEMORY / "map.json")
            except ValueError as e:
                say(f"round: NO NEW MAP: {e}")
                return 1
        return code

    def report(self, late):
        total = self.clock()
        for asked in self.options.parts:
            if "build" not in self.failed and not any(n.startswith(asked.removeprefix("smoke-")) for n in [*self.done, *self.failed]):
                self.failed[asked] = "no part is called so (--list says which there are)"
        slowest = sorted(self.finished, key=lambda p: -p.seconds)
        say("\nbuilt after: " + ", ".join(f"{name} {at:.0f} s" for name, at in sorted(self.built.items(), key=lambda x: x[1])))
        say("the slowest parts:  seconds  processor  memory")
        for p in slowest[:10]:
            say(f"  {p.name:28}{p.seconds:5.0f} s {p.cpu:7.0f} s {p.peak:6} MB")
        with open(OUT / "times.tsv", "w") as f:
            f.write("part\tseconds\tcpu\tMB\n" + "".join(f"{p.name}\t{p.seconds:.1f}\t{p.cpu:.1f}\t{p.peak}\n" for p in slowest))
        tests = sum(len(l) for name, l in self.skips.items() if name.startswith("unit"))
        if tests:
            say(f"note: {tests} unit tests say SKIP (they need a Mac, or a screen, which only unit-screen has): grep SKIP zig-out/round/logs/unit*/*.log")
        for name, lines in self.skips.items():
            self.notes += [f"{name}: {l}" for l in lines if not name.startswith("unit")]
        for note in self.notes:
            say("note: " + note)
        if self.failed:
            say(f"\n{len(self.failed)} FAILED (`dist/round.py rest` runs those again):")
            for name, why in sorted(self.failed.items()):
                say(f"  {name}: {why}")
        if self.change:
            say(f"\n{self.untouched} parts not run: nothing they run has changed")
        cpu = sum(p.cpu for p in self.finished)
        say(f"\nround: {len(self.done)} passed, {len(self.failed)} failed, {total:.0f} s; processor {cpu:.0f} s in the parts, "
            f"memory at most {self.most_memory / 1024:.1f} GB, {resource.getrusage(resource.RUSAGE_CHILDREN).ru_oublock / (2 << 20):.1f} GB written to disk")
        others = (threads_used() - self.used_before - cpu_seconds(self.groups.top)) / total if self.groups.top else 0
        if others > 1:
            say(f"round: others kept {others:.1f} of its {THREADS} threads busy meanwhile, so it took longer than it needs")
        if late:
            say(f"round: FAILED, it takes at most {LIMIT} s")
        if any(name.startswith("zig16/") and why.startswith("NOT CHECKED") for name, why in self.failed.items()):
            say("round: FAILED, nobody looked whether Zig 0.16 still compiles the tree (--no-zig16: go without)")
        elif self.options.no_zig16:
            say("round: nobody looked whether Zig 0.16 still compiles the tree, as asked")
        return 1 if self.failed or late else 0


def change():
    """What differs from the tree of the last --map, or None when everything has to run."""
    if not (MEMORY / "map.json").exists():
        say("round: no map yet (dist/round.py --map makes one), so everything runs")
        return None
    found = round_map.Change(MEMORY / "map.json")
    say(f"round: {found.what()}")
    return found


def available():
    return int(re.search(r"MemAvailable:\s+(\d+)", open("/proc/meminfo").read())[1]) >> 10


def rel(path):
    return os.path.relpath(path, ROOT)


def failure_of(log):
    """The last line of a log that says what failed."""
    lines = [l.strip() for l in open(log, errors="replace") if l.strip()]
    compiler = [l for l in lines if re.match(r"\S+\.(zig|c|h):\d+:\d+: error: ", l)]
    if compiler:
        return compiler[0][:300]
    for l in reversed(lines):
        if re.search(r"\bFAIL(ED)?\b|\berror:|^Traceback|Error: ", l):
            return l[:300]
    return (lines[-1][:300] if lines else "it said nothing") + " (no line says FAIL)"


def skipped(log):
    """What a part says it did not do: never silently."""
    return dict.fromkeys(l.strip()[:200] for l in open(log, errors="replace") if re.search(r"\bSKIP(PED|S)?\b", l))


def mounts_in(path):
    return [m for m in (line.split()[1] for line in open("/proc/mounts")) if m == path or m.startswith(path + "/")]


def remove(path):
    """Delete a part's folder in /tmp; False when something stays mounted in it."""
    for mount in reversed(mounts_in(path)):
        subprocess.run(["fusermount3", "-u", "-z", mount], stderr=subprocess.DEVNULL)
    if mounts_in(path):  # a pretend remote computer is the real root of this one: never delete through it
        return False
    for link in (l for depth in ("", "/*", "/*/*") for l in glob.glob(f"{glob.escape(path)}{depth}/SingletonSocket")):  # Chromium's own
        if os.path.islink(link) and re.fullmatch(r"/tmp/org\.chromium\.[\w.]+/SingletonSocket", os.readlink(link)):
            subprocess.run(["rm", "-rf", "--one-file-system", "--", os.path.dirname(os.readlink(link))])
    subprocess.run(["rm", "-rf", "--one-file-system", "--", path])
    return True


def named_after(pids):
    return {f for f in glob.glob("/tmp/sk*") if any(int(n) in pids for n in re.findall(r"\d+", f))}


def sweep(part, notes):
    """Remove what an ended part left in /tmp: the folders its own processes used, and those named after one of them."""
    for path in part.folders | named_after({part.process.pid, *(int(pid) for pid, _ in part.seen)}):
        if os.path.lexists(path) and os.path.basename(path) not in part.tmp_before and os.lstat(path).st_uid == os.getuid():
            notes.append(f"{part.name} left {path}" + ("" if remove(path) else " with something mounted in it; it stays"))


class Heir:
    """A process that outlives the round when that is killed outright, and then ends its parts and removes their folders.
    It hears of both through a pipe, whose end without a farewell is the news."""

    def __init__(self, top):
        read, self.pipe = os.pipe()
        runner = os.getpid()
        before = set(os.listdir("/tmp"))
        if os.fork():
            os.close(read)
            return
        os.close(self.pipe)
        os.setsid()
        for number in signal.SIGINT, signal.SIGTERM, signal.SIGHUP:
            signal.signal(number, signal.SIG_IGN)
        with open(read) as lines:
            heard = lines.read().split("\n")
        if "bye" not in heard:
            pids = {int(l[4:]) for l in heard if l.startswith("pid ")}
            folders = {l[7:] for l in heard if l.startswith("folder ")}
            for _ in range(2):  # a daemon may be moving out of its group right now
                for group in [g for g in top.iterdir() if g.is_dir() and g.name != "round"] + list(moved(top, f":{runner}")) if top else ():
                    with contextlib.suppress(OSError):
                        for pid in (group / "cgroup.procs").read_text().split():
                            pids.add(int(pid))
                            with contextlib.suppress(OSError):
                                folders |= named_by(pid)[1]
                        (group / "cgroup.kill").write_text("1")
                time.sleep(0.5)
            for path in folders | named_after(pids):
                if os.path.basename(path) not in before and os.path.lexists(path) and os.lstat(path).st_uid == os.getuid():
                    remove(path)
        os._exit(0)

    def tell(self, line):
        os.write(self.pipe, (line + "\n").encode())


def die_with(parent):
    import ctypes
    ctypes.CDLL(None).prctl(1, signal.SIGTERM)
    if os.getppid() != parent:
        os._exit(1)


def in_scope():
    """Start again in a scope of systemd's: behind the user's programs, on a part of the threads, with a memory limit."""
    if os.environ.get("SKETERM_ROUND_SCOPE") or not shutil.which("systemd-run"):
        return
    scope = ["systemd-run", "--user", "--scope", "--quiet", "--collect", "-p", "Delegate=yes",
             "-p", "CPUWeight=60", "-p", f"MemoryHigh={GIGABYTES}G", "-p", f"MemoryMax={GIGABYTES + 2}G", "-p", f"RuntimeMaxSec={LIMIT * 6}"]
    if subprocess.run([*scope, "true"], stderr=subprocess.DEVNULL).returncode == 0:
        os.environ["SKETERM_ROUND_SCOPE"] = "1"
        os.execvp(scope[0], [*scope, sys.executable, "-B", __file__, *sys.argv[1:]])


def main():
    if sys.argv[1:2] == ["--ready"]:
        return ready(sys.argv[2], sys.argv[3:])
    args = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    args.add_argument("parts", nargs="*", help="only the parts whose names begin so; `rest`: what did not pass last time")
    args.add_argument("--list", action="store_true", help="the names, with the numbers of last time")
    args.add_argument("--changed", action="store_true", help="only the parts the change can touch, since the last --map")
    args.add_argument("--map", action="store_true", help="run everything with coverage and write the map for --changed")
    args.add_argument("--no-zig16", action="store_true", help="do not look whether Zig 0.16 compiles the tree; without it, not finding one is a failure")
    args.add_argument("--no-limit", action="store_true", help="do not end after 10 minutes")
    args.add_argument("--load", type=float, default=BUSY, help=f"how much of the threads the parts together may need ({BUSY})")
    options = args.parse_args()
    options.rest = "rest" in options.parts
    options.parts = [p for p in options.parts if p != "rest"]
    os.chdir(ROOT)
    check_rigs_are_all_here()
    if options.list:
        times = json.loads((MEMORY / "times.json").read_text())
        found = change() if options.changed else None
        if found:
            times = {name: t for name, t in times.items() if name in found.map["names"] and found.touches(name)}
        for name, t in sorted(times.items(), key=lambda x: -x[1]["seconds"]):
            print(f"{name:52}{t['seconds']:6.0f} s{t.get('cores', 0):6.1f} cores{t.get('megabytes', 0):7} MB")
        return 0
    in_scope()
    os.nice(max(0, 8 - os.nice(0)))
    os.sched_setaffinity(0, sorted(os.sched_getaffinity(0))[-THREADS:])
    for number in signal.SIGINT, signal.SIGTERM, signal.SIGHUP:
        signal.signal(number, on_stop)
    MEMORY.mkdir(parents=True, exist_ok=True)
    with open(MEMORY / "lock", "w") as lock:
        told = False
        while not stopped:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return Round(options).run()
            except BlockingIOError:
                told = told or say("round: another one is running on this machine; waiting for it") or True
                time.sleep(1)
        return 128 + stopped


if __name__ == "__main__":
    sys.exit(main())
