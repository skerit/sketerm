"""Which parts of the round a change can touch: the map behind `dist/round.py --changed`.

`dist/round.py --map` runs the round with coverage.c in every program and writes
down which part runs which FUNCTION of src/, with a hash of every function. Later
the hashes of the tree as it is then are compared with those: what differs is the
change, whatever git calls it, so an old map runs more and never less.
"""
import collections, glob, hashlib, importlib.util, json, os, re, subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FN = re.compile(r"(\s*)(?:pub |export |inline |noinline |extern \"c\" |extern )*fn (@\"[^\"]*\"|\w+)\(")
IMPORT = re.compile(r'(pub const \S+ = )?@import\("([^"]+\.zig)"\)')


def functions(text):
    """[name of the function each line is in]: "" outside of all, "test" in a test block."""
    lines = text.split("\n")
    owner = [""] * len(lines)
    i = 0
    open_ = []  # (the line that ends it, name), innermost last
    for i, line in enumerate(lines):
        m = FN.match(line)
        test = re.match(r"test\b.*\{\s*$", line)
        if m and not line.rstrip().endswith(";"):
            if line.rstrip().endswith("}") and line.count("{") == line.count("}"):
                owner[i] = m[2]
                continue
            open_.append((m[1] + "}", m[2]))
        elif test:
            open_.append(("}", "test"))
        owner[i] = open_[-1][1] if open_ else ""
        if open_ and not m and not test and line.startswith(open_[-1][0]) and not line.rstrip().endswith("{"):
            open_.pop()
    return owner


def hashes(root=ROOT / "src"):
    """{file: {function: hash of its text without comments}} of a source tree."""
    out = {}
    for path in glob.glob(str(root) + "/**/*.zig", recursive=True):
        text = Path(path).read_text(errors="replace")
        pieces = collections.defaultdict(list)
        for owner, line in zip(functions(text), text.split("\n")):
            line = line.strip()
            if line and not line.startswith("//"):
                pieces[owner].append(line)
        out[os.path.relpath(path, root)] = {k: hashlib.sha1("\n".join(v).encode()).hexdigest()[:12] for k, v in pieces.items()}
    return out


def others():
    """{file: hash} of everything git knows or would add, but for the Zig files of src/."""
    names = subprocess.run(["git", "ls-files", "-co", "--exclude-standard", "-z"], cwd=ROOT, capture_output=True, text=True, check=True).stdout
    out = {}
    for name in filter(None, names.split("\0")):
        path = ROOT / name
        if not (name.startswith("src/") and name.endswith(".zig")) and path.is_file():
            out[name] = hashlib.sha1(path.read_bytes()).hexdigest()[:12]
    return out


class Imports:
    def __init__(self, root=ROOT / "src"):
        self.of, self.by, self.passed_on = {}, collections.defaultdict(set), collections.defaultdict(set)
        for path in glob.glob(str(root) + "/**/*.zig", recursive=True):
            name = os.path.relpath(path, root)
            self.of[name] = set()
            for public, target in IMPORT.findall(Path(path).read_text(errors="replace")):
                to = os.path.normpath(os.path.join(os.path.dirname(name), target))
                self.of[name].add(to)
                self.by[to].add(name)
                if public:
                    self.passed_on[to].add(name)

    def below(self, name):
        """Every file a program with this root can contain."""
        seen, more = set(), [name]
        while more:
            f = more.pop()
            if f not in seen:
                seen.add(f)
                more += self.of.get(f, ())
        return seen

    def users(self, name):
        """The files that see the declarations of `name`: those that import it, or a file that passes it on."""
        out, more, seen = {name}, [name], set()
        while more:
            f = more.pop()
            if f in seen:
                continue
            seen.add(f)
            out |= self.by[f]
            more += self.passed_on[f]
        return out


def coverage():
    spec = importlib.util.spec_from_file_location("sketerm_coverage", ROOT / "dist/coverage.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def write(out, programs_of, seconds, to):
    """The map from what the round with coverage left in `out`; also the report of coverage.py over all of it."""
    cov = coverage()
    src = cov.Source(str(ROOT / "src") + "/")
    owners, ran, exist, part_lines = {}, collections.defaultdict(set), set(), collections.defaultdict(set)
    has_code = collections.defaultdict(set)

    def key(row):
        path, number = row
        if path not in owners:
            owners[path] = functions((ROOT / "src" / path).read_text(errors="replace"))
        return path, owners[path][number - 1] if number <= len(owners[path]) else ""
    for table in glob.glob(out + "/*.lines"):
        rows = cov.read_rows(table)
        keys = {r: key(r) for r in set(rows)}
        good = {r for r in keys if src.counts(r)}
        exist |= good
        for path, function in keys.values():
            has_code[path].add(function)
        for hits in glob.glob(f"{glob.escape(out)}/*/{os.path.basename(table)[:-6]}.hits"):
            part = os.path.basename(os.path.dirname(hits)).replace("~", "/")
            lines = {rows[i] for i, hit in enumerate(open(hits, "rb").read()[:len(rows)]) if hit}
            part_lines[part] |= lines & good
            for r in lines:
                ran[keys[r]].add(part)
    names = sorted(programs_of)
    number = {n: i for i, n in enumerate(names)}
    data = dict(names=names, programs=[programs_of[n] for n in names], hashes=hashes(), others=others(),
                code={p: sorted(f) for p, f in has_code.items()},
                ran={f"{p}\t{f}": sorted(number[n] for n in who if n in number) for (p, f), who in ran.items()})
    to.write_text(json.dumps(data))
    unit = set().union(*(l for p, l in part_lines.items() if p.startswith("unit/")), set())
    cov.OUT = str(ROOT / "zig-out/coverage")
    os.makedirs(cov.OUT, exist_ok=True)
    cov.report(src, unit, {p: l for p, l in part_lines.items() if not p.startswith("unit/")}, exist, seconds)


# What a file outside src/ can touch: the first pattern that fits, None is everything.
ELSEWHERE = (
    (r"docs/(config|mcp)\.md$", ["unit/"]),  # tests compare them with the code
    (r"(docs/|terminfo/|.*\.md$|LICENSE|\.git|dist/(PKGBUILD|install|stage|deploy|headless|macos|test-install|.*\.txt$))", []),
    (r"dist/test-web-untrusted-acks\.py$", ["acks/"]),
    (r"dist/(test-web-untrusted|web_untrusted_fixtures|test-web-untrusted-fixtures)", ["untrusted/", "acks/", "public/"]),
    (r"dist/test-web-public\.py$", ["public/"]),
    (r"dist/(test-skew\.sh|skew-baselines\.txt)$", ["test-skew"]),
    (r"vendor/(web_|cef_)", ["helper"]),
)


class Change:
    """What differs from the tree the map was made of."""

    def __init__(self, map_file):
        self.map = json.loads(map_file.read_text())
        self.everything = None  # why everything must run
        self.parts, self.prefixes, self.files = set(), {"unit/"}, set()
        self.imports = Imports()
        then, now = self.map["others"], others()
        self.elsewhere = sorted(f for f in then.keys() | now.keys() if then.get(f) != now.get(f))
        for f in self.elsewhere:
            prefixes = next((prefixes for pattern, prefixes in ELSEWHERE if re.match(pattern, f)), None)
            if prefixes is None:
                self.everything = f
            else:
                self.prefixes.update(prefixes)
        self.compare()

    def what(self):
        text = f"{len(self.files)} Zig files and {len(self.elsewhere)} others differ from the tree of the last --map"
        return text + (f"; {self.everything} can touch everything" if self.everything else "")

    def compare(self):
        then, now = self.map["hashes"], hashes()
        asked_for = set(re.findall(r'@hasDecl\([^,]+, "(\w+)"\)', "".join(
            p.read_text(errors="replace") for p in (ROOT / "src").rglob("*.zig"))))
        for path in sorted(set(then) | set(now)):
            a, b = then.get(path, {}), now.get(path, {})
            if a == b:
                continue
            self.files.add(path)
            for name in set(a) | set(b):
                if a.get(name) == b.get(name) or name == "test":
                    continue
                who = self.map["ran"].get(f"{path}\t{name}")
                if name == "" or name in asked_for:
                    self.whole(path)
                elif who is not None:
                    self.parts.update(who)
                elif name in a and name in b and name not in self.map["code"].get(path, ()):
                    self.whole(path)  # no machine code: worked out by the compiler, somewhere
                # A function that is new or gone changed those that call it, too; one that has
                # code which no part runs is no part's.

    def whole(self, path):
        for f in self.imports.users(path):
            for name in self.map["code"].get(f, ()):
                self.parts.update(self.map["ran"].get(f"{f}\t{name}", ()))

    def below(self, root):
        """Whether a program with this root file contains anything that changed."""
        return bool(self.imports.below(root) & self.files)

    def touches(self, part):
        if self.everything:
            return True
        if any(part.startswith(p) for p in self.prefixes):
            return True
        if part not in self.map["names"]:
            return True  # nobody has seen what it runs
        i = self.map["names"].index(part)
        if "sketerm-webengin" in self.map["programs"][i] or part.startswith("unit-web"):
            if "helper" in self.prefixes or self.below("webengine.zig"):
                return True
        return i in self.parts
