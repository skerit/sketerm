// Line coverage from inside the program, for `zig build coverage` (coverage.py
// starts it and reads what it leaves). Linux on x86-64 only.
//
// LD_PRELOADed, it finds in the program's own DWARF line table the address at
// which each line of the source tree begins and puts an int3 there. The first
// run of a line takes its trap away again, so everything after runs at full
// speed. The marks are in a shared mapping of a file: a killed program loses
// none, and forks and later starts add to them.
//
//   COVERAGE_OF     programs to look at, "name:name"; every other passes
//   COVERAGE_BINS   the folders they were built in, "dir:dir": what differs in
//                   size from the file of its name there passes too
//   COVERAGE_SRC    the source tree, absolute, with a / at its end
//   COVERAGE_OUT    P.addr and P.lines (one row per address, same order) go
//                   here, and PART/P.hits (one byte per row)
//   COVERAGE_TESTS  also give each unit test its own marks: P.tests names the
//                   tests by row, P.marks has {row, ms, count, rows...} for each
//   COVERAGE_PART   PART, else what SKETERM_SMOKE_PART says, else "all"
#define _GNU_SOURCE
#include <dlfcn.h>
#include <elf.h>
#include <fcntl.h>
#include <link.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

static uint64_t *addr, base;
static uint8_t *orig, *hits, *entry; // per row; `entry` marks the start of a unit test
static uint32_t *marks;
static size_t n;
static int on, marks_fd = -1;

static int (*real_sigaction)(int, const struct sigaction *, struct sigaction *);
static sighandler_t (*real_signal)(int, sighandler_t);
static int (*real_mask)(int, const sigset_t *, sigset_t *);
static int (*real_tmask)(int, const sigset_t *, sigset_t *);

// ---- the line table ----------------------------------------------------

typedef struct { uint64_t addr; uint32_t line, seq; const char *path; } Row;

static void *grow(void *old, size_t *cap, size_t size) {
    size_t was = *cap;
    *cap = was ? was * 2 : 1 << 16;
    void *new = mmap(0, *cap * size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (new == MAP_FAILED) abort();
    if (was) { memcpy(new, old, was * size); munmap(old, was * size); }
    return new;
}
static uint64_t uleb(const uint8_t **p) {
    uint64_t v = 0; int s = 0; uint8_t b;
    do { b = *(*p)++; if (s < 64) v |= (uint64_t)(b & 127) << s; s += 7; } while (b & 128);
    return v;
}
static int64_t sleb(const uint8_t **p) {
    int64_t v = 0; int s = 0; uint8_t b;
    do { b = *(*p)++; v |= (int64_t)(b & 127) << s; s += 7; } while (b & 128);
    return s < 64 && (b & 64) ? v - ((int64_t)1 << s) : v;
}
static uint64_t fixed(const uint8_t **p, int size) { uint64_t v = 0; memcpy(&v, *p, size); *p += size; return v; }

typedef struct { const char *path; uint64_t dir; } Name;

/// A directory or file list of a version 5 header: a format, then entries.
static size_t names5(const uint8_t **p, Name *out, size_t max, const char *line_str, const char *str) {
    uint64_t kind[8], form[8]; int f = *(*p)++;
    if (f > 8) return 0;
    for (int i = 0; i < f; i++) { kind[i] = uleb(p); form[i] = uleb(p); }
    size_t count = uleb(p);
    for (size_t k = 0; k < count; k++) {
        Name e = { "", 0 };
        for (int i = 0; i < f; i++) {
            const char *s = 0; uint64_t v = 0;
            switch (form[i]) {
                case 0x08: s = (const char *)*p; *p += strlen(s) + 1; break;
                case 0x1f: s = line_str + fixed(p, 4); break;
                case 0x0e: s = str + fixed(p, 4); break;
                case 0x0b: v = fixed(p, 1); break;
                case 0x05: v = fixed(p, 2); break;
                case 0x06: v = fixed(p, 4); break;
                case 0x0f: v = uleb(p); break;
                case 0x1e: *p += 16; break;
                default: return 0;
            }
            if (kind[i] == 1 && s) e.path = s;
            if (kind[i] == 2) e.dir = v;
        }
        if (k < max) out[k] = e;
    }
    return count < max ? count : max;
}

/// The same of a version 4 header (C, and what Zig builds with LLVM); both lists count from 1.
static size_t names4(const uint8_t **p, Name *out, size_t max, int files) {
    size_t k = 1; out[0] = (Name){ "", 0 };
    while (**p) {
        Name e = { (const char *)*p, 0 }; *p += strlen(e.path) + 1;
        if (files) { e.dir = uleb(p); uleb(p); uleb(p); }
        if (k < max) out[k++] = e;
    }
    ++*p;
    return k;
}

static int byAddress(const void *a, const void *b) {
    const Row *x = a, *y = b;
    return x->addr != y->addr ? (x->addr < y->addr ? -1 : 1) : x->seq < y->seq ? -1 : x->seq > y->seq;
}

/// The program's rows, sorted, one per address; paths are below `src`.
static Row *readLines(const uint8_t *elf, const char *src, size_t *count) {
    const Elf64_Ehdr *eh = (const void *)elf;
    const Elf64_Shdr *sh = (const void *)(elf + eh->e_shoff), *text = 0, *line = 0;
    const char *sn = (const char *)elf + sh[eh->e_shstrndx].sh_offset, *line_str = "", *str = "";
    for (int i = 0; i < eh->e_shnum; i++) {
        const char *s = sn + sh[i].sh_name;
        if (!strcmp(s, ".text")) text = &sh[i];
        if (!strcmp(s, ".debug_line")) line = &sh[i];
        if (!strcmp(s, ".debug_line_str")) line_str = (const char *)elf + sh[i].sh_offset;
        if (!strcmp(s, ".debug_str")) str = (const char *)elf + sh[i].sh_offset;
    }
    *count = 0;
    if (!text || !line) return 0;
    Row *rows = 0; size_t cap = 0, got = 0, src_len = strlen(src);
    enum { MAX = 1 << 14 };
    static Name dirs[MAX], files[MAX]; static const char *below[MAX];
    const uint8_t *p = elf + line->sh_offset, *end = p + line->sh_size;
    while (p + 16 < end) {
        const uint8_t *unit = p + 4 + fixed(&p, 4);
        int version = fixed(&p, 2);
        if (version < 4 || version > 5) { p = unit; continue; }
        if (version == 5) p += 2; // address and segment sizes
        const uint8_t *program = p + 4 + *(const uint32_t *)p; p += 4;
        int min = *p++; p++; int is_stmt0 = *p++; int line_base = (int8_t)*p++, range = *p++, first = *p++;
        const uint8_t *lens = p; p += first - 1;
        size_t nd, nf;
        if (version == 5) { nd = names5(&p, dirs, MAX, line_str, str); nf = names5(&p, files, MAX, line_str, str); }
        else { nd = names4(&p, dirs, MAX, 0); nf = names4(&p, files, MAX, 1); }
        for (size_t i = 0; i < nf; i++) {
            char whole[4096];
            snprintf(whole, sizeof whole, "%s/%s", files[i].dir < nd ? dirs[files[i].dir].path : "", files[i].path);
            below[i] = strncmp(whole, src, src_len) ? 0 : strdup(whole + src_len);
        }
        uint64_t a = 0, file = 1; int64_t ln = 1; int stmt = is_stmt0;
        for (p = program; p < unit;) {
            int op = *p++, row = 0;
            if (op >= first) { op -= first; a += op / range * min; ln += line_base + op % range; row = 1; }
            else switch (op) {
                case 0: {
                    uint64_t len = uleb(&p); const uint8_t *next = p + len;
                    if (*p == 1) { a = 0; file = 1; ln = 1; stmt = is_stmt0; } // the end of a sequence is no row
                    else if (*p == 2) memcpy(&a, p + 1, 8);
                    p = next; break;
                }
                case 1: row = 1; break;
                case 2: a += uleb(&p) * min; break;
                case 3: ln += sleb(&p); break;
                case 4: file = uleb(&p); break;
                case 6: stmt = !stmt; break;
                case 8: a += (255 - first) / range * min; break;
                case 9: a += fixed(&p, 2); break;
                default: for (int i = 0; i < lens[op - 1]; i++) uleb(&p);
            }
            if (!row || !stmt || ln <= 0 || file >= nf || !below[file] || a < text->sh_addr || a >= text->sh_addr + text->sh_size) continue;
            if (got == cap) rows = grow(rows, &cap, sizeof *rows);
            rows[got] = (Row){ a, ln, got, below[file] }; got++;
        }
        p = unit;
    }
    if (!got) return 0;
    qsort(rows, got, sizeof *rows, byAddress);
    size_t kept = 0;
    for (size_t i = 0; i < got; i++) if (i + 1 == got || rows[i + 1].addr != rows[i].addr) rows[kept++] = rows[i];
    *count = kept;
    return rows;
}

static size_t find(uint64_t at) {
    size_t lo = 0, hi = n;
    while (lo < hi) { size_t m = (lo + hi) / 2; if (addr[m] < at) lo = m + 1; else hi = m; }
    return lo < n && addr[lo] == at ? lo : n;
}

/// Whether the source line of `row` opens a test block: functions declared
/// inside a test carry its name in their symbols too.
static int opensTest(const char *src, Row row) {
    char text[4400]; int yes = 0; uint32_t line = 0;
    snprintf(text, sizeof text, "%s%s", src, row.path);
    FILE *f = fopen(text, "re");
    while (f && line < row.line && fgets(text, sizeof text, f)) if (strchr(text, '\n') && ++line == row.line) yes = !strncmp(text + strspn(text, " "), "test", 4);
    if (f) fclose(f);
    return yes;
}

/// Writes P.addr, P.lines and P.tests, each complete under its own name at once.
static void makeTable(const uint8_t *elf, const char *stem, const char *src) {
    size_t count; Row *rows = readLines(elf, src, &count);
    char tmp[3][4400], to[3][4400]; const char *ext[] = { "tests", "lines", "addr" }; FILE *f[3];
    for (int i = 0; i < 3; i++) {
        snprintf(to[i], sizeof to[i], "%s.%s", stem, ext[i]);
        snprintf(tmp[i], sizeof tmp[i], "%s.%s.%d", stem, ext[i], getpid());
        if (!(f[i] = fopen(tmp[i], "we"))) { perror("coverage: table"); return; }
    }
    addr = mmap(0, count * 8 + 8, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); n = count;
    for (size_t i = 0; i < count; i++) {
        addr[i] = rows[i].addr;
        fprintf(f[1], "%s:%u\n", rows[i].path, rows[i].line);
    }
    fwrite(addr, 8, count, f[2]);
    const Elf64_Ehdr *eh = (const void *)elf; const Elf64_Shdr *sh = (const void *)(elf + eh->e_shoff);
    for (int i = 0; i < eh->e_shnum; i++) if (sh[i].sh_type == SHT_SYMTAB) {
        const Elf64_Sym *s = (const void *)(elf + sh[i].sh_offset); const char *names = (const char *)elf + sh[sh[i].sh_link].sh_offset;
        for (size_t k = 0; k < sh[i].sh_size / sizeof *s; k++) {
            const char *name = names + s[k].st_name;
            if (ELF64_ST_TYPE(s[k].st_info) != STT_FUNC || !strstr(name, ".test.")) continue;
            size_t at = find(s[k].st_value);
            if (at < n && opensTest(src, rows[at])) fprintf(f[0], "%zu %s\n", at, name);
        }
    }
    for (int i = 0; i < 3; i++) { fclose(f[i]); rename(tmp[i], to[i]); } // .addr last: it says the others are there
}

// ---- the traps ---------------------------------------------------------

static void arm(size_t i) { *(volatile uint8_t *)(base + addr[i]) = 0xCC; }

/// A unit test starts at `row` (or, with `n`, the program ends): what was marked
/// since the last call belongs to the one before, and its traps go back.
static void nextTest(size_t row) {
    static uint32_t current = UINT32_MAX; static struct timespec since; static int pid;
    if (!pid) pid = getpid();
    if (pid != getpid()) return; // a fork of a test is that test
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    uint32_t count = 0;
    for (size_t w = 0; w < n; w += 8) {
        if (!*(uint64_t *)(hits + w)) continue;
        for (size_t i = w; i < w + 8 && i < n; i++) if (hits[i]) {
            hits[i] = 0; marks[3 + count++] = i;
            arm(i);
        }
    }
    marks[0] = current; marks[2] = count;
    marks[1] = (now.tv_sec - since.tv_sec) * 1000 + (now.tv_nsec - since.tv_nsec) / 1000000;
    if (write(marks_fd, marks, (3 + count) * 4) < 0) perror("coverage: marks");
    current = row; clock_gettime(CLOCK_MONOTONIC, &since);
}

static void onTrap(int sig, siginfo_t *info, void *u) {
    greg_t *r = ((ucontext_t *)u)->uc_mcontext.gregs;
    size_t i = find((uint64_t)r[REG_RIP] - 1 - base);
    if (i == n) { // not ours
        real_sigaction(SIGTRAP, &(struct sigaction){ .sa_handler = SIG_DFL }, 0);
        raise(SIGTRAP);
        return;
    }
    if (marks_fd >= 0 && entry[i]) nextTest(i);
    *(volatile uint8_t *)(base + addr[i]) = orig[i];
    hits[i] = 1;
    r[REG_RIP] -= 1;
}

static int openText(struct dl_phdr_info *info, size_t size, void *u) {
    base = info->dlpi_addr; on = 1;
    for (int k = 0; k < info->dlpi_phnum; k++) {
        const ElfW(Phdr) *p = &info->dlpi_phdr[k];
        if (p->p_type != PT_LOAD || !(p->p_flags & PF_X)) continue;
        uint64_t a = (base + p->p_vaddr) & ~4095ull, e = (base + p->p_vaddr + p->p_memsz + 4095) & ~4095ull;
        if (mprotect((void *)a, e - a, PROT_READ | PROT_WRITE | PROT_EXEC)) { perror("coverage: mprotect"); on = 0; }
    }
    return 1; // the first one is the program itself
}

static void realNames(void) {
    if (real_mask) return;
    real_sigaction = dlsym(RTLD_NEXT, "sigaction");
    real_signal = dlsym(RTLD_NEXT, "signal");
    real_tmask = dlsym(RTLD_NEXT, "pthread_sigmask");
    real_mask = dlsym(RTLD_NEXT, "sigprocmask");
}

static int listed(const char *list, const char *name) {
    size_t l = strlen(name);
    for (const char *p = list; (p = strstr(p, name)); p += l)
        if ((p == list || p[-1] == ':') && (p[l] == ':' || !p[l])) return 1;
    return 0;
}

/// Whether this process runs the file `name` of one of `dirs`, or a copy of it. An older build may run under the same
/// name (dist/test-skew.sh), and the marks are for one file only.
static int built(const char *dirs, const char *name) {
    struct stat self, it;
    char path[4400];
    if (!dirs || stat("/proc/self/exe", &self)) return 0;
    for (const char *p = dirs; *p; p += strcspn(p, ":"), p += *p == ':') {
        snprintf(path, sizeof path, "%.*s/%s", (int)strcspn(p, ":"), p, name);
        if (!stat(path, &it) && it.st_size == self.st_size) return 1;
    }
    return 0;
}

static void *openFile(const char *path, int flags, size_t *size, int prot, int how) {
    int f = open(path, flags | O_CLOEXEC, 0644); struct stat st; void *m = MAP_FAILED;
    if (f < 0) return 0;
    if (!*size && !fstat(f, &st)) *size = st.st_size;
    else if (ftruncate(f, *size)) perror("coverage: hits");
    if (*size) m = mmap(0, *size, prot, how, f, 0);
    close(f);
    return m == MAP_FAILED ? 0 : m;
}

__attribute__((constructor)) static void start(void) {
    realNames();
    const char *of = getenv("COVERAGE_OF"), *src = getenv("COVERAGE_SRC"), *out = getenv("COVERAGE_OUT"), *part = getenv("COVERAGE_PART");
    if (!part) part = getenv("SKETERM_SMOKE_PART"); // which a rig may keep from its programs
    char exe[4096], stem[4200], path[4400];
    ssize_t l = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (!of || !src || !out || l <= 0) return;
    exe[l] = 0;
    const char *name = strrchr(exe, '/') + 1;
    if (!listed(of, name)) return;
    if (!built(getenv("COVERAGE_BINS"), name)) return;
    snprintf(stem, sizeof stem, "%s/%s", out, name);
    snprintf(path, sizeof path, "%s.addr", stem);
    size_t size = 0;
    if (access(path, F_OK)) {
        void *elf = openFile("/proc/self/exe", O_RDONLY, &size, PROT_READ, MAP_PRIVATE);
        if (!elf) return;
        makeTable(elf, stem, src);
        munmap(elf, size); size = 0;
    }
    if (!(addr = openFile(path, O_RDONLY, &size, PROT_READ, MAP_PRIVATE))) return;
    n = size / 8;
    snprintf(path, sizeof path, "%s/%s", out, part ? part : "all"); mkdir(path, 0755);
    snprintf(path, sizeof path, "%s/%s/%s.hits", out, part ? part : "all", name);
    size_t room = n + 8;
    hits = openFile(path, O_RDWR | O_CREAT, &room, PROT_READ | PROT_WRITE, MAP_SHARED);
    orig = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (!hits || orig == MAP_FAILED) return;
    dl_iterate_phdr(openText, 0);
    if (!on) return;
    if (getenv("COVERAGE_TESTS")) {
        unsetenv("COVERAGE_TESTS"); // a program that starts itself again has no tests of its own
        entry = mmap(0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        marks = mmap(0, 4 * n + 12, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        snprintf(path, sizeof path, "%s.tests", stem);
        FILE *f = fopen(path, "re"); size_t row; char rest[4096];
        while (f && fscanf(f, "%zu%4095[^\n]", &row, rest) == 2) entry[row] = 1;
        if (f) fclose(f);
        snprintf(path, sizeof path, "%s.marks", stem);
        marks_fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    }
    real_sigaction(SIGTRAP, &(struct sigaction){ .sa_sigaction = onTrap, .sa_flags = SA_SIGINFO | SA_NODEFER | SA_RESTART }, 0);
    for (size_t i = 0; i < n; i++) orig[i] = *(uint8_t *)(base + addr[i]);
    for (size_t i = 0; i < n; i++) if (!hits[i]) arm(i); // an earlier start marked the others
}

__attribute__((destructor)) static void stop(void) { if (marks_fd >= 0) nextTest(n); }

// ---- the program must not take or block our signal ---------------------

int sigaction(int s, const struct sigaction *a, struct sigaction *o) {
    realNames();
    if (on && s == SIGTRAP) { if (o) memset(o, 0, sizeof *o); return 0; }
    return real_sigaction(s, a, o);
}
sighandler_t signal(int s, sighandler_t h) {
    realNames();
    return on && s == SIGTRAP ? SIG_DFL : real_signal(s, h);
}
static const sigset_t *without(int how, const sigset_t *a, sigset_t *t) {
    if (!on || !a || how == SIG_UNBLOCK) return a;
    *t = *a; sigdelset(t, SIGTRAP);
    return t;
}
int sigprocmask(int how, const sigset_t *a, sigset_t *o) { sigset_t t; realNames(); return real_mask(how, without(how, a, &t), o); }
int pthread_sigmask(int how, const sigset_t *a, sigset_t *o) { sigset_t t; realNames(); return real_tmask(how, without(how, a, &t), o); }
