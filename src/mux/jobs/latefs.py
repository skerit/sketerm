# A disk in memory at argv[1] that takes writes from the kernel's page cache, late, as a real one does, for
# `oddfs_test.zig`. While the file argv[2] exists it refuses them, and appends the names to argv[2].refused. What is
# in argv[2] changes that:
#   forget  the kernel also has to forget at once what was refused, as it may when memory is short (only for files of
#           one page: this waits until none of it is being written, and it is who writes)
#   hide    whoever reads the file sees what was refused, as with a server that has it in its own memory. `stat -f`
#           shows as free inodes how many files the disk does not have like that.
#   unlist  whoever opens or asks for a name made since then finds it, but no listing of its folder shows it
#   once    the next listing of each folder does not show the name 3
#   unread  no folder in it can be opened to list it, and with `denied` nobody may
#   back    the last rename over each file never got to the disk: a listing has both names, and once somebody asks for
#           the older one, the file that was there before is back under its own
#   case    names are looked for without a look at the case
#   wait    whoever reads a file of more than one page waits until this is over, and argv[2].waits is there
#   names   only the sync of a folder is refused, with `sync` only that of a file
# It refuses some names, as FAT or a folder that may not be changed does: see `unwanted`.
# With a third argument it takes them at once, and has one time for the text of a file and the last change, like FAT.
# Speaks the protocol of <linux/fuse.h> itself, since no library for it can be counted on.
import ctypes, errno, os, stat, struct, sys, time

point, bad = sys.argv[1:3]
late = 1 << 16 if len(sys.argv) == 3 else 0
dev = os.open("/dev/fuse", os.O_RDWR)
libc = ctypes.CDLL(None, use_errno=True)
options = "fd=%d,rootmode=40000,user_id=%d,group_id=%d" % (dev, os.getuid(), os.getgid())
if libc.mount(b"late", point.encode(), b"fuse", 0, options.encode()) != 0:
    sys.exit("mount: " + os.strerror(ctypes.get_errno()))
if os.fork() != 0:
    os._exit(0)


class Node:
    def __init__(self, mode, target=b""):
        self.mode, self.data, self.below, self.links = mode, bytearray(target), {}, 1
        self.times = [0, 0, 0, 0]  # atime, its ns, mtime, its ns
        self.lost, self.unlisted, self.skipped, self.over = False, set(), False, {}
        nodes.append(self)
        self.ino = len(nodes) - 1


nodes = [None]
Node(stat.S_IFDIR | 0o700)


def how():
    try:
        with open(bad) as f:
            return f.read().strip() or "refuse"
    except FileNotFoundError:
        return ""


def lost(n):
    return n.lost + sum(lost(b) for b in n.below.values())


def attr(n):
    a, an, m, mn = n.times
    return struct.pack("<QQQQQQIIIIIIIIII", n.ino, len(n.data), len(n.data) // 512, a, m, m, an, mn, mn, n.mode, n.links, 0, 0, 0, 4096, 0)


def entry(n, folder, name):
    # The kernel has to ask each time for a name that may lead to another file later.
    replaces = name.endswith(b".skpart") and name[:-7] in folder.below
    keep = 0 if replaces or name in folder.over or how() == "case" else 3600
    return struct.pack("<QQQQII", n.ino, 0, keep, 3600, 0, 0) + attr(n)


def spelled(folder, name):
    alike = [b for b in folder.below if b.lower() == name.lower()] if how() == "case" else []
    return alike[0] if alike else name


def child(n, name):
    name = spelled(n, name)
    if name not in n.below:
        raise OSError(errno.ENOENT, "")
    return n.below[name]


def look_up(n, name):
    for final, (older, was) in list(n.over.items()) if how() == "back" else []:
        if older == name:
            n.below[older], n.below[final] = n.below[final], was
            del n.over[final]
    return child(n, name)


unwanted = {b":": errno.EINVAL, b"?": errno.EILSEQ, b"*": errno.EBADMSG, b"!": errno.EPERM}


def named(folder, name):
    (folder.unlisted.add if how() == "unlist" else folder.unlisted.discard)(name)


def make(parent, name, mode, target=b""):
    for letter, why in unwanted.items():
        if letter in name:
            raise OSError(why, "")
    name = spelled(parent, name)
    named(parent, name)
    if name in parent.below:
        raise OSError(errno.EEXIST, "")
    parent.below[name] = Node(mode, target)
    return parent.below[name]


def move(source, folder, body, flags):
    old, new = body.split(b"\0")[:2]
    n = child(source, old)
    if flags & 1 and new in folder.below:
        raise OSError(errno.EEXIST, "")
    if flags & 2:
        source.below[old], folder.below[new] = child(folder, new), n
        return b""
    if new in folder.below and folder.below[new].below:
        raise OSError(errno.ENOTEMPTY, "")
    new = spelled(folder, new)
    named(folder, new)
    if new in folder.below and source is folder:
        folder.over[new] = old, folder.below[new]
    folder.below[new] = n
    del source.below[old]
    return b""


def remove(n, name, folder):
    gone = child(n, name)
    if folder and gone.below:
        raise OSError(errno.ENOTEMPTY, "")
    gone.links -= 1
    del n.below[name]
    n.over.pop(name, None)
    return b""


def setattr(n, b):
    valid, _, _, size, _, a, m, _, an, mn, _, mode = struct.unpack_from("<IIQQQQQQIIII", b)
    if valid & 1:
        n.mode = stat.S_IFMT(n.mode) | (mode & 0o7777)
    if valid & 8:
        n.data = n.data[:size].ljust(size, b"\0")
    if valid & 16:
        n.times[0:2] = a, an
    if valid & 32:
        n.times[2:4] = m, mn
    return struct.pack("<QII", 3600, 0, 0) + attr(n)


def write(n, b):
    _, at, size = struct.unpack_from("<QQI", b)
    refused = how() in ("refuse", "forget", "hide", "sync")
    if refused:
        with open(bad + ".refused", "a") as f:
            f.write("%d\n" % n.ino)
        if how() != "hide":
            raise OSError(errno.EIO, "")
    n.lost = refused
    if len(n.data) < at:
        n.data.extend(bytes(at - len(n.data)))
    n.data[at : at + size] = b[40 : 40 + size]
    if refused:
        raise OSError(errno.EIO, "")
    return struct.pack("<II", size, 0)


def sync(n, b):
    if how() == ("names" if stat.S_ISDIR(n.mode) else "sync"):
        raise OSError(errno.EIO, "")
    return b""


def read(n, b):
    _, at, size = struct.unpack_from("<QQI", b)
    while how() == "wait" and len(n.data) > 4096:
        open(bad + ".waits", "w").close()
        time.sleep(0.01)
    return bytes(n.data[at : at + size])


def open_folder(n, b):
    if how() in ("unread", "denied") and n is not nodes[1]:
        raise OSError(errno.EIO if how() == "unread" else errno.EACCES, "")
    return bytes(16)


def listing(n, b):
    _, at, size = struct.unpack_from("<QQI", b)
    out = b""
    once = at == 0 and how() == "once" and not n.skipped
    n.skipped = n.skipped or once
    older = [(old, n.below[new]) for new, (old, _) in n.over.items() if how() == "back"]
    for i, (name, c) in enumerate((list(n.below.items()) + older)[at:], at + 1):
        if name in n.unlisted or once and name == b"3":
            continue
        one = struct.pack("<QQII", c.ino, i, len(name), stat.S_IFMT(c.mode) >> 12) + name
        one = one.ljust((len(one) + 7) & ~7, b"\0")
        if len(out) + len(one) > size:
            break
        out += one
    return out


def create(n, b):
    mode = struct.unpack_from("<II", b)[1]
    return entry(make(n, b[16:-1], stat.S_IFREG | (mode & 0o7777)), n, b[16:-1]) + opened


# Nobody else asks about it, so what the kernel remembers is always right; also what it could not write.
opened = struct.pack("<QII", 0, 2, 0)
answers = {
    1: lambda n, b: entry(look_up(n, b[:-1]), n, b[:-1]),
    3: lambda n, b: struct.pack("<QII", 3600, 0, 0) + attr(n),
    4: setattr,
    5: lambda n, b: bytes(n.data),
    6: lambda n, b: entry(make(n, b.split(b"\0")[0], stat.S_IFLNK | 0o777, b.split(b"\0")[1]), n, b.split(b"\0")[0]),
    8: lambda n, b: entry(make(n, b[16:-1], struct.unpack_from("<I", b)[0]), n, b[16:-1]),
    9: lambda n, b: entry(make(n, b[8:-1], stat.S_IFDIR | (struct.unpack_from("<I", b)[0] & 0o7777)), n, b[8:-1]),
    10: lambda n, b: remove(n, b[:-1], False),
    11: lambda n, b: remove(n, b[:-1], True),
    12: lambda n, b: move(n, nodes[struct.unpack_from("<Q", b)[0]], b[8:], 0),
    14: lambda n, b: opened,
    15: read,
    16: write,
    17: lambda n, b: struct.pack("<QQQQQIIII", 1 << 30, 1 << 30, 1 << 30, 1 << 30, lost(nodes[1]), 4096, 255, 4096, 0) + bytes(24),
    18: lambda n, b: b"",
    20: sync,
    25: lambda n, b: b"",
    26: lambda n, b: struct.pack("<IIIIHHIIHHIIHH", 7, 31, 1 << 17, late | 1 << 5 | 1, 16, 12, 1 << 17, 1, 0, 0, 0, 0, 0, 0) + bytes(20),
    27: open_folder,
    28: listing,
    29: lambda n, b: b"",
    30: sync,
    45: lambda n, b: move(n, nodes[struct.unpack_from("<QI", b)[0]], b[16:], struct.unpack_from("<QI", b)[1]),
}
while True:
    try:
        request = os.read(dev, 1 << 18)
    except OSError as e:
        if e.errno == errno.ENODEV:
            break
        continue
    size, op, unique, ino = struct.unpack_from("<IIQQ", request)
    if op in (2, 36, 42):  # forget, interrupt
        continue
    try:
        if op not in answers:
            raise OSError(errno.ENOSYS, "")
        body, code = answers[op](nodes[ino] if ino else None, request[40:size]), 0
    except OSError as e:
        body, code = b"", -e.errno
    os.write(dev, struct.pack("<IiQ", 16 + len(body), code, unique) + body)
    if op == 16 and code != 0 and how() == "forget":  # before anybody who opens the file has an answer
        os.write(dev, struct.pack("<IiQQqq", 40, 2, 0, ino, 0, 4096))
