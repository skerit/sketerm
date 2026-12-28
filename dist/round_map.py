"""Which parts of the round a change can touch: the map behind `dist/round.py --changed`.

`dist/round.py --map` runs the round with coverage.c in every program and writes
down which part runs which FUNCTION of src/, with a hash of every function. Later
the hashes of the tree as it is then are compared with those: what differs is the
change, whatever git calls it, so an old map runs more and never less.
"""
import collections, glob, hashlib, importlib.util, json, os, re, subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ENGINE = "sketerm-webengine"[:15]  # as the kernel names a process
FN = re.compile(r"(\s*)(?:pub |export |inline |noinline |extern \"c\" |extern )*fn (@\"[^\"]*\"|\w+)\(")
IMPORT = re.compile(r'(?:const (@"[^"]+"|\w+)(?:: type)? = )?@import\("([^"]+\.zig)"\)')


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


def pieces():
    """{file: {function: its text without comments}} of src/."""
    root, out = ROOT / "src", {}
    for path in glob.glob(str(root) + "/**/*.zig", recursive=True):
        text = Path(path).read_text(errors="replace")
        found = collections.defaultdict(list)
        for owner, line in zip(functions(text), text.split("\n")):
            line = line.strip()
            if line and not line.startswith("//"):
                found[owner].append(line)
        out[os.path.relpath(path, root)] = {k: "\n".join(v) for k, v in found.items()}
    return out


def hashes():
    return {path: hashed(found) for path, found in pieces().items()}


def hashed(found):
    return {k: hashlib.sha1(v.encode()).hexdigest()[:12] for k, v in found.items()}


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
    """Who imports whom in src/, and under which name."""

    def __init__(self, tree):
        self.of, self.by = {}, collections.defaultdict(dict)
        for name, found in tree.items():
            self.of[name] = set()
            for text in found.values():
                for alias, target in IMPORT.findall(text):
                    to = os.path.normpath(os.path.join(os.path.dirname(name), target))
                    self.of[name].add(to)
                    self.by[to].setdefault(name, set()).add(alias)

    def below(self, name):
        """Every file a program with this root can contain."""
        seen, more = set(), [name]
        while more:
            f = more.pop()
            if f not in seen:
                seen.add(f)
                more += self.of.get(f, ())
        return seen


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
    for program in {"sketerm", "sketerm-mux", "sketerm-mcp", "unit-tests"} & set().union(*programs_of.values(), {"unit-tests"}):
        if not os.path.exists(f"{out}/{program}.lines") or not os.path.getsize(f"{out}/{program}.lines"):
            raise ValueError(f"nothing was measured of {program}")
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
    measured = set().union(*ran.values())
    names = sorted(n for n in programs_of if n in measured)  # whoever hides the library from its programs always runs
    number = {n: i for i, n in enumerate(names)}
    data = dict(names=names, programs=[programs_of[n] for n in names], hashes=hashes(), others=others(),
                code={p: sorted(f) for p, f in has_code.items()},
                ran={f"{p}\t{f}": sorted(number[n] for n in who if n in number) for (p, f), who in ran.items()})
    to.write_text(json.dumps(data))
    unit = set().union(*(l for p, l in part_lines.items() if p.startswith("unit/")), set())
    cov.OUT, cov.ONLY_THE_WINDOW_RIG = str(ROOT / "zig-out/coverage"), ""
    os.makedirs(cov.OUT, exist_ok=True)
    cov.report(src, unit, {p: l for p, l in part_lines.items() if not p.startswith("unit/")}, exist, seconds)


# What a file outside src/ can touch: the first pattern that fits, None is everything.
ELSEWHERE = (
    (r"docs/(config|mcp)\.md$", ["unit/"]),  # tests compare them with the code
    (r"(docs/|terminfo/|.*\.md$|LICENSE|\.git|dist/(PKGBUILD|install|stage|deploy|headless|macos|test-install|.*\.txt$))", []),
    (r"(vendor/(web_|cef_)|dist/test-web-(untrusted|supervisor)\.c$)", ["helper"]),
    (r"dist/test-web-untrusted-acks\.py$", ["acks/"]),
    (r"dist/(test-web-untrusted|web_untrusted_fixtures|test-web-untrusted-fixtures)", ["untrusted/", "acks/", "public/"]),
    (r"dist/test-web-public\.py$", ["public/"]),
    (r"dist/(test-skew\.sh|skew-baselines\.txt)$", ["test-skew"]),
)


class Change:
    """What differs from the tree the map was made of."""

    def __init__(self, map_file):
        self.map = json.loads(map_file.read_text())
        self.everything = None  # why everything must run
        self.parts, self.prefixes, self.files = set(), {"unit/"}, set()
        self.tree = pieces()
        self.imports = Imports(self.tree)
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
        then, now = self.map["hashes"], {path: hashed(found) for path, found in self.tree.items()}
        asked_for = set(re.findall(r'@hasDecl\([^,]+, "(\w+)"\)', "\n".join(t for found in self.tree.values() for t in found.values())))
        self.wide = set()
        for path in sorted(set(then) | set(now)):
            a, b = then.get(path, {}), now.get(path, {})
            if a == b:
                continue
            self.files.add(path)
            for name in set(a) | set(b):
                if a.get(name) == b.get(name) or name == "test":
                    continue
                who = self.map["ran"].get(f"{path}\t{name}")
                if name == "" or name in asked_for or path not in now:
                    self.declarations(path)
                    continue
                self.parts.update(who or ())
                # Worked out by the compiler, somewhere: no machine code at all, or a name that a declaration or
                # a `comptime` uses. A function that is new or gone changed those that call it, too.
                if name in a and name in b and name not in self.map["code"].get(path, ()):
                    self.declarations(path)
                for f in (path, *self.imports.by[path]):
                    used = re.compile(rf"\b{re.escape(name)}\(")
                    if f in self.tree and (used.search(self.tree[f].get("", "")) or any(
                            re.search(rf"comptime [^;]*{used.pattern}", t) for t in self.tree[f].values())):
                        self.declarations(f)

    def whole(self, path):
        for name in self.map["code"].get(path, ()):
            self.parts.update(self.map["ran"].get(f"{path}\t{name}", ()))

    def declarations(self, path):
        """What is outside of functions in `path` changed: that is all of the file, and in the files that import it the
        functions that name it; where a declaration names it, that file's declarations changed as well."""
        if path in self.wide:
            return
        self.wide.add(path)
        self.whole(path)
        for f, aliases in self.imports.by[path].items():
            if None in aliases or "" in aliases:  # imported in the middle of something
                self.declarations(f)
                continue
            names = re.compile(r"(?<![\w.])(?:" + "|".join(re.escape(a) for a in aliases) + r")\b")
            for name, text in self.tree[f].items():
                text = "\n".join(l for l in text.split("\n") if not re.match(r"const \S+ = @import\(\"[^\"]+\"\);$", l))
                if name == "" and names.search(text):
                    self.declarations(f)
                elif name != "test" and names.search(text):
                    self.parts.update(self.map["ran"].get(f"{f}\t{name}", ()))
                    if name not in self.map["code"].get(f, ()):
                        self.declarations(f)

    def below(self, root):
        """Whether a program with this root file contains anything that changed."""
        return bool(self.imports.below(root) & self.files)

    def touches(self, part):
        if self.everything:
            return True
        if any(part.startswith(p) for p in self.prefixes):
            return True
        helper = "helper" in self.prefixes or self.below("webengine.zig")
        if part.startswith("unit-web/"):
            return helper  # its programs are the helper's own files
        if part not in self.map["names"]:
            return True  # nobody has seen what it runs
        i = self.map["names"].index(part)
        if helper and ENGINE in self.map["programs"][i]:
            return True
        return i in self.parts
