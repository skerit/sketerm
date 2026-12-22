//! What the Devices section of the sidebar shows, and how a drive is
//! made safe to unplug: pure rules over what UDisks2 and the mount table
//! report. `ui/drivewatch.zig` fetches both and owns the D-Bus calls.
//!
//! A drive is listed whether or not it is mounted. A desktop that does
//! not mount a stick by itself (KDE asks first) leaves no trace of it in
//! the mount table, so a section read from there alone stays empty when
//! one is plugged in.

const std = @import("std");
const builtin = @import("builtin");
const mounts = @import("../util/mounts.zig");

/// The object path UDisks2 writes for "none".
pub const NONE = "/";

/// One UDisks2 block device: the properties the rules below read.
pub const Block = struct {
    path: []const u8,
    /// Object path of the drive it sits on; `NONE` for a mapped device.
    drive: []const u8 = NONE,
    /// For an unlocked LUKS container's mapping: the encrypted block.
    crypto_backing: []const u8 = NONE,
    label: []const u8 = "",
    /// A name the system administrator gave it (udev `UDISKS_NAME`).
    hint_name: []const u8 = "",
    size: u64 = 0,
    /// udev says no file manager should offer it (EFI partitions, ...).
    ignore: bool = false,
    /// It carries a filesystem, mounted at `mountpoints` (may be none).
    filesystem: bool = false,
    mountpoints: []const []const u8 = &.{},
    /// It is a LUKS (or similar) container ...
    encrypted: bool = false,
    /// ... whose unlocked mapping is this block; `NONE` while locked.
    cleartext: []const u8 = NONE,
};

pub const Drive = struct {
    path: []const u8,
    vendor: []const u8 = "",
    model: []const u8 = "",
    /// "usb", "sdio", "ieee1394" or "".
    bus: []const u8 = "",
    /// The kind of medium in it: "flash_sd", "optical_dvd", "thumb", ...
    media: []const u8 = "",
    /// The drive itself can be taken out (a USB disk, a stick).
    removable: bool = false,
    /// Its medium can (a card in a reader, a disc).
    media_removable: bool = false,
    ejectable: bool = false,
    can_power_off: bool = false,
    optical: bool = false,
};

pub const Kind = enum {
    disk,
    usb,
    card,
    disc,
    network,

    /// Names both Adwaita and Breeze ship.
    pub fn icon(self: Kind) [:0]const u8 {
        return switch (self) {
            .disk => "drive-harddisk-symbolic",
            .usb => "drive-removable-media-symbolic",
            .card => "media-flash-symbolic",
            .disc => "media-optical-symbolic",
            .network => "network-server-symbolic",
        };
    }
};

pub const State = enum { mounted, unmounted, locked };

/// One row of the section.
pub const Row = struct {
    name: []const u8,
    /// The hover text's first line: what it is ("SanDisk Ultra, 32 GB").
    detail: []const u8 = "",
    kind: Kind,
    state: State,
    /// Where it is mounted; "" unless `state` is `.mounted`.
    mountpoint: []const u8 = "",
    /// UDisks2 object path to mount, unlock or unmount; "" for a row the
    /// mount table alone reported, which this user cannot act on.
    block: []const u8 = "",
    /// It can be unplugged, so the row offers to make that safe.
    removable: bool = false,

    fn eql(a: Row, b: Row) bool {
        return a.kind == b.kind and a.state == b.state and a.removable == b.removable and
            std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.detail, b.detail) and
            std.mem.eql(u8, a.mountpoint, b.mountpoint) and std.mem.eql(u8, a.block, b.block);
    }
};

pub fn sameRows(a: []const Row, b: []const Row) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}

/// Rows the section shows at most.
pub const MAX_ROWS = 24;

fn some(path: []const u8) bool {
    return path.len > 0 and !std.mem.eql(u8, path, NONE);
}

fn blockAt(blocks: []const Block, path: []const u8) ?Block {
    if (!some(path)) return null;
    for (blocks) |b| if (std.mem.eql(u8, b.path, path)) return b;
    return null;
}

/// The physical drive `b` sits on, through any encryption between them.
fn driveOf(blocks: []const Block, drives: []const Drive, b: Block) ?Drive {
    var at = b;
    // A chain longer than this is a loop in what the service reported.
    for (0..8) |_| {
        if (some(at.drive)) {
            for (drives) |d| if (std.mem.eql(u8, d.path, at.drive)) return d;
            return null;
        }
        at = blockAt(blocks, at.crypto_backing) orelse return null;
    }
    return null;
}

/// Mounts that are the system's own parts. "File System" in Local Places
/// opens the first, and nobody browses a drive to reach the others.
fn systemMount(mountpoint: []const u8) bool {
    // Below /tmp is where people mount things by hand.
    if (std.mem.eql(u8, mountpoint, "/") or std.mem.eql(u8, mountpoint, "/tmp")) return true;
    for ([_][]const u8{ "/boot", "/efi", "/usr", "/var", "/etc", "/nix", "/snap", "/proc", "/sys", "/dev" }) |top| {
        if (!std.mem.startsWith(u8, mountpoint, top)) continue;
        if (mountpoint.len == top.len or mountpoint[top.len] == '/') return true;
    }
    return false;
}

/// The mountpoint a drive's row opens, or null when it holds the system.
/// One volume can be mounted many times (btrfs subvolumes): a volume
/// that is also `/` is the system disk, whatever else hangs off it.
fn browsable(mountpoints: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (mountpoints) |mp| {
        if (std.mem.eql(u8, mp, "/")) return null;
        if (systemMount(mp)) continue;
        if (best == null or mp.len < best.?.len) best = mp;
    }
    return best;
}

fn kindOf(drive: ?Drive) Kind {
    const d = drive orelse return .disk;
    if (d.optical or std.mem.startsWith(u8, d.media, "optical")) return .disc;
    if (std.mem.startsWith(u8, d.media, "flash")) return .card;
    if (std.mem.eql(u8, d.bus, "usb") or std.mem.eql(u8, d.media, "thumb")) return .usb;
    if (std.mem.eql(u8, d.bus, "sdio")) return .card;
    return .disk;
}

fn canUnplug(drive: ?Drive) bool {
    const d = drive orelse return false;
    return d.removable or d.media_removable or d.ejectable or d.can_power_off;
}

/// A size the way it is printed on the drive: decimal, no false digits.
pub fn sizeName(buf: []u8, bytes: u64) []const u8 {
    const units = [_]struct { u64, []const u8 }{
        .{ 1_000_000_000_000, "TB" }, .{ 1_000_000_000, "GB" }, .{ 1_000_000, "MB" },
    };
    for (units) |u| {
        if (bytes < u[0]) continue;
        const tenths = (@as(u128, bytes) * 10 + u[0] / 2) / u[0];
        if (tenths < 100 and tenths % 10 != 0)
            return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, u[1] }) catch "";
        return std.fmt.bufPrint(buf, "{d} {s}", .{ (tenths + 5) / 10, u[1] }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d} KB", .{bytes / 1000}) catch "";
}

fn nameOf(arena: std.mem.Allocator, b: Block, kind: Kind) ![]const u8 {
    if (b.hint_name.len > 0) return arena.dupe(u8, b.hint_name);
    const label = std.mem.trim(u8, b.label, " ");
    if (label.len > 0) return arena.dupe(u8, label);
    var buf: [32]u8 = undefined;
    return std.fmt.allocPrint(arena, "{s} {s}", .{ sizeName(&buf, b.size), switch (kind) {
        .disk, .network => "drive",
        .usb => "USB drive",
        .card => "card",
        .disc => "disc",
    } });
}

fn detailOf(arena: std.mem.Allocator, b: Block, drive: ?Drive) ![]const u8 {
    var buf: [32]u8 = undefined;
    const size = sizeName(&buf, b.size);
    const d = drive orelse return arena.dupe(u8, size);
    const vendor = std.mem.trim(u8, d.vendor, " ");
    const model = std.mem.trim(u8, d.model, " ");
    if (vendor.len == 0 and model.len == 0) return arena.dupe(u8, size);
    return std.fmt.allocPrint(arena, "{s}{s}{s}, {s}", .{
        vendor, if (vendor.len > 0 and model.len > 0) " " else "", model, size,
    });
}

/// The rows for what UDisks2 reports, drives that can be unplugged
/// first. Every string is `arena`'s.
pub fn blockRows(arena: std.mem.Allocator, blocks: []const Block, drives: []const Drive) ![]Row {
    var out: std.ArrayList(Row) = .empty;
    for ([_]bool{ true, false }) |unpluggable| {
        for (blocks) |b| {
            if (b.ignore) continue;
            // Its unlocked mapping is a block of its own, listed there.
            const locked = b.encrypted and !some(b.cleartext);
            if (!b.filesystem and !locked) continue;
            const drive = driveOf(blocks, drives, b);
            if (canUnplug(drive) != unpluggable) continue;
            var mountpoint: []const u8 = "";
            if (b.mountpoints.len > 0) mountpoint = browsable(b.mountpoints) orelse continue;
            if (out.items.len >= MAX_ROWS) return out.items;
            const kind = kindOf(drive);
            try out.append(arena, .{
                .name = try nameOf(arena, b, kind),
                .detail = try detailOf(arena, b, drive),
                .kind = kind,
                .state = if (locked) .locked else if (mountpoint.len > 0) .mounted else .unmounted,
                .mountpoint = try arena.dupe(u8, mountpoint),
                .block = try arena.dupe(u8, b.path),
                .removable = unpluggable,
            });
        }
    }
    return out.items;
}

/// Collects rows from the mount table (`mounts.forEach`): network mounts
/// always, disks only when no UDisks2 answered for them.
pub const MountRows = struct {
    arena: std.mem.Allocator,
    /// UDisks2 is not there: `/dev` mounts are all there is to list.
    disks: bool,
    rows: std.ArrayList(Row) = .empty,
    /// Source device of each disk row, so a second mount of it (a btrfs
    /// subvolume, a bind mount) adds none. "" for a network row.
    sources: std.ArrayList([]const u8) = .empty,

    fn network(fstype: []const u8) bool {
        if (std.mem.startsWith(u8, fstype, "nfs")) return true;
        // `fuse.*` is spelled out: gvfsd, the document portal and
        // sketerm's own mounts are fuse too, and nobody browses those.
        const known: []const []const u8 = if (builtin.os.tag == .macos)
            &.{ "smbfs", "afpfs", "webdav" }
        else
            &.{ "cifs", "smb3", "ceph", "davfs", "fuse.sshfs", "fuse.rclone", "fuse.davfs2" };
        for (known) |k| if (std.mem.eql(u8, fstype, k)) return true;
        return builtin.os.tag == .macos and std.mem.startsWith(u8, fstype, "fuse");
    }

    pub fn visit(self: *MountRows, e: mounts.Entry) bool {
        self.add(e) catch return false;
        return self.rows.items.len < MAX_ROWS;
    }

    fn add(self: *MountRows, e: mounts.Entry) !void {
        if (e.dont_browse) return;
        const net = network(e.fstype);
        if (!net) {
            if (!self.disks or !std.mem.startsWith(u8, e.source, "/dev/") or systemMount(e.mountpoint)) return;
            for (self.sources.items) |s| if (std.mem.eql(u8, s, e.source)) return;
        }
        const mountpoint = try self.arena.dupe(u8, e.mountpoint);
        const base = std.fs.path.basename(mountpoint);
        try self.sources.append(self.arena, if (net) "" else try self.arena.dupe(u8, e.source));
        try self.rows.append(self.arena, .{
            .name = if (base.len > 0) base else mountpoint,
            .detail = try self.arena.dupe(u8, e.source),
            .kind = if (net) .network else .disk,
            .state = .mounted,
            .mountpoint = mountpoint,
        });
    }

    /// Two mounts can end in the same folder name (`/mnt/a/data`,
    /// `/mnt/b/data`): those rows show where they are instead.
    pub fn finish(self: *MountRows) []Row {
        const rows = self.rows.items;
        for (rows, 0..) |a, i| {
            const twin = for (rows, 0..) |b, j| {
                if (i != j and std.mem.eql(u8, std.fs.path.basename(a.mountpoint), std.fs.path.basename(b.mountpoint))) break true;
            } else false;
            if (twin) rows[i].name = a.mountpoint;
        }
        return rows;
    }
};

/// One call on the way to a drive that can be unplugged.
pub const Step = struct {
    verb: enum { unmount, lock, eject, power_off },
    /// Object path the call goes to: a block, or the drive.
    object: []const u8,
};

/// Everything to undo before the drive behind `block` can go: every
/// mounted volume on it, not only the one clicked, then every unlocked
/// container, then the drive itself. A drive that stays (an internal
/// disk) gets only `block` undone. The slices borrow the arguments.
pub fn ejectSteps(arena: std.mem.Allocator, blocks: []const Block, drives: []const Drive, block: []const u8) ![]Step {
    var out: std.ArrayList(Step) = .empty;
    const target = blockAt(blocks, block) orelse return out.items;
    const drive = driveOf(blocks, drives, target);
    const whole = canUnplug(drive);
    for (blocks) |b| {
        if (!onIt(blocks, drives, b, target, drive, whole)) continue;
        // One Unmount call undoes one mount.
        for (b.mountpoints) |_| try out.append(arena, .{ .verb = .unmount, .object = b.path });
    }
    // Inner containers before the ones that hold them.
    var depth: usize = 4;
    while (depth > 0) {
        depth -= 1;
        for (blocks) |b| {
            if (!b.encrypted or !some(b.cleartext) or cryptoDepth(blocks, b) != depth) continue;
            const holds_target = std.mem.eql(u8, b.cleartext, target.path);
            if (if (whole) onIt(blocks, drives, b, target, drive, true) else holds_target)
                try out.append(arena, .{ .verb = .lock, .object = b.path });
        }
    }
    if (whole) {
        const d = drive.?;
        // Powering off takes the port away from a card reader's other
        // slots, and a disc wants its tray opened.
        const medium_only = d.optical or std.mem.startsWith(u8, d.media, "flash") or std.mem.startsWith(u8, d.media, "optical");
        if (d.can_power_off and !medium_only)
            try out.append(arena, .{ .verb = .power_off, .object = d.path })
        else if (d.ejectable)
            try out.append(arena, .{ .verb = .eject, .object = d.path });
    }
    return out.items;
}

fn onIt(blocks: []const Block, drives: []const Drive, b: Block, target: Block, drive: ?Drive, whole: bool) bool {
    if (!whole) return std.mem.eql(u8, b.path, target.path);
    const d = driveOf(blocks, drives, b) orelse return false;
    return std.mem.eql(u8, d.path, drive.?.path);
}

fn cryptoDepth(blocks: []const Block, b: Block) usize {
    var n: usize = 0;
    var at = b;
    while (n < 3) : (n += 1) at = blockAt(blocks, at.crypto_backing) orelse break;
    return n;
}

/// The volume a mounted path sits on: `path` itself or anything below.
pub fn within(path: []const u8, mountpoint: []const u8) bool {
    if (mountpoint.len == 0 or !std.mem.startsWith(u8, path, mountpoint)) return false;
    return path.len == mountpoint.len or path[mountpoint.len] == '/';
}

/// A UDisks2 (or polkit) error name in words, or null for one this does
/// not know, whose own message is the better answer.
pub fn errorPhrase(name: []const u8) ?[]const u8 {
    const prefix = "org.freedesktop.UDisks2.Error.";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const known = [_]struct { []const u8, []const u8 }{
        .{ "DeviceBusy", "something still uses it" },
        .{ "NotAuthorized", "not allowed" },
        .{ "NotAuthorizedCanObtain", "not allowed" },
        .{ "NotAuthorizedDismissed", "canceled" },
        .{ "Cancelled", "canceled" },
        .{ "Timedout", "it did not answer in time" },
        .{ "OptionNotPermitted", "a mount option is not allowed" },
    };
    for (known) |k| if (std.mem.eql(u8, name[prefix.len..], k[0])) return k[1];
    return null;
}

const t = std.testing;

const stick = Drive{
    .path = "/d/stick",
    .vendor = "SanDisk",
    .model = "Ultra",
    .bus = "usb",
    .media = "thumb",
    .removable = true,
    .media_removable = true,
    .ejectable = true,
    .can_power_off = true,
};
const ssd = Drive{ .path = "/d/ssd", .model = "990 PRO" };

test "a stick is listed before it is mounted, ahead of the fixed disks" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blocks = [_]Block{
        .{ .path = "/b/data", .drive = ssd.path, .label = "data", .filesystem = true, .size = 2_000_000_000_000, .mountpoints = &.{"/mnt/data"} },
        // The whole-disk block of a partitioned stick carries nothing.
        .{ .path = "/b/sda", .drive = stick.path, .size = 31_000_000_000 },
        .{ .path = "/b/sda1", .drive = stick.path, .size = 30_752_636_928, .filesystem = true },
    };
    const rows = try blockRows(arena.allocator(), &blocks, &.{ ssd, stick });
    try t.expectEqual(@as(usize, 2), rows.len);
    try t.expectEqualStrings("31 GB USB drive", rows[0].name);
    try t.expectEqualStrings("SanDisk Ultra, 31 GB", rows[0].detail);
    try t.expectEqual(State.unmounted, rows[0].state);
    try t.expect(rows[0].removable);
    try t.expectEqualStrings("data", rows[1].name);
    try t.expectEqualStrings("/mnt/data", rows[1].mountpoint);
    try t.expect(!rows[1].removable);
}

test "the system disk, ignored partitions and unlocked containers get no row" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blocks = [_]Block{
        // This machine: LUKS disk, btrfs mounted as / and three others.
        .{ .path = "/b/p1", .drive = ssd.path, .label = "EFI", .filesystem = true, .ignore = true, .mountpoints = &.{"/efi"} },
        .{ .path = "/b/p2", .drive = ssd.path, .encrypted = true, .cleartext = "/b/dm0" },
        .{ .path = "/b/dm0", .crypto_backing = "/b/p2", .label = "root", .filesystem = true, .mountpoints = &.{ "/home", "/", "/var/log" } },
        .{ .path = "/b/boot", .drive = ssd.path, .filesystem = true, .mountpoints = &.{"/boot"} },
        .{ .path = "/b/srv", .drive = ssd.path, .label = "srv", .filesystem = true, .mountpoints = &.{ "/var/lib/docker", "/srv/data", "/srv" } },
        .{ .path = "/b/bootleg", .drive = ssd.path, .label = "bootleg", .filesystem = true, .mountpoints = &.{"/bootleg"} },
        .{ .path = "/b/tmp", .drive = ssd.path, .filesystem = true, .mountpoints = &.{"/tmp"} },
        .{ .path = "/b/byhand", .drive = ssd.path, .label = "byhand", .filesystem = true, .mountpoints = &.{"/tmp/usb"} },
    };
    const rows = try blockRows(arena.allocator(), &blocks, &.{ssd});
    try t.expectEqual(@as(usize, 3), rows.len);
    try t.expectEqualStrings("/srv", rows[0].mountpoint);
    try t.expectEqualStrings("/bootleg", rows[1].mountpoint);
    try t.expectEqualStrings("/tmp/usb", rows[2].mountpoint);
}

test "a locked stick is one row, and its unlocked volume replaces it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var blocks = [_]Block{
        .{ .path = "/b/sda1", .drive = stick.path, .encrypted = true, .size = 16_000_000_000 },
        .{ .path = "/b/dm9", .crypto_backing = "/b/sda1", .label = "private", .filesystem = true },
    };
    const locked = try blockRows(arena.allocator(), blocks[0..1], &.{stick});
    try t.expectEqual(@as(usize, 1), locked.len);
    try t.expectEqual(State.locked, locked[0].state);
    try t.expectEqualStrings("16 GB USB drive", locked[0].name);
    blocks[0].cleartext = "/b/dm9";
    const open = try blockRows(arena.allocator(), &blocks, &.{stick});
    try t.expectEqual(@as(usize, 1), open.len);
    try t.expectEqualStrings("private", open[0].name);
    // The mapping has no drive of its own; the stick is found through it.
    try t.expect(open[0].removable);
    try t.expectEqual(Kind.usb, open[0].kind);
}

fn expectSteps(steps: []const Step, want: []const Step) !void {
    try t.expectEqual(want.len, steps.len);
    for (want, steps) |w, s| {
        try t.expectEqual(w.verb, s.verb);
        try t.expectEqualStrings(w.object, s.object);
    }
}

test "ejecting undoes everything on the drive, in order" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blocks = [_]Block{
        .{ .path = "/b/data", .drive = ssd.path, .filesystem = true, .mountpoints = &.{"/mnt/data"} },
        .{ .path = "/b/sda1", .drive = stick.path, .filesystem = true, .mountpoints = &.{ "/run/media/a", "/mnt/again" } },
        .{ .path = "/b/sda2", .drive = stick.path, .encrypted = true, .cleartext = "/b/dm9" },
        .{ .path = "/b/dm9", .crypto_backing = "/b/sda2", .filesystem = true, .mountpoints = &.{"/run/media/b"} },
        .{ .path = "/b/sda3", .drive = stick.path, .filesystem = true },
    };
    // Clicked on one volume; the other one is on the same stick.
    try expectSteps(try ejectSteps(arena.allocator(), &blocks, &.{ ssd, stick }, "/b/sda1"), &.{
        .{ .verb = .unmount, .object = "/b/sda1" },
        .{ .verb = .unmount, .object = "/b/sda1" },
        .{ .verb = .unmount, .object = "/b/dm9" },
        .{ .verb = .lock, .object = "/b/sda2" },
        .{ .verb = .power_off, .object = stick.path },
    });
    // An internal disk stays where it is.
    try expectSteps(try ejectSteps(arena.allocator(), &blocks, &.{ ssd, stick }, "/b/data"), &.{
        .{ .verb = .unmount, .object = "/b/data" },
    });
    // One that has gone meanwhile has nothing to undo.
    try expectSteps(try ejectSteps(arena.allocator(), &blocks, &.{ ssd, stick }, "/b/gone"), &.{});
}

test "a card is ejected without powering its reader off" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const reader = Drive{ .path = "/d/reader", .bus = "usb", .media = "flash_sd", .media_removable = true, .ejectable = true, .can_power_off = true };
    const blocks = [_]Block{.{ .path = "/b/card", .drive = reader.path, .label = "DCIM", .filesystem = true, .mountpoints = &.{"/run/media/DCIM"} }};
    try t.expectEqual(Kind.card, (try blockRows(arena.allocator(), &blocks, &.{reader}))[0].kind);
    try expectSteps(try ejectSteps(arena.allocator(), &blocks, &.{reader}, "/b/card"), &.{
        .{ .verb = .unmount, .object = "/b/card" },
        .{ .verb = .eject, .object = reader.path },
    });
}

test "a loop in what the service reports ends" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const blocks = [_]Block{
        .{ .path = "/b/x", .crypto_backing = "/b/y", .filesystem = true, .encrypted = true, .cleartext = "/b/y", .mountpoints = &.{"/mnt/x"} },
        .{ .path = "/b/y", .crypto_backing = "/b/x", .filesystem = true, .encrypted = true, .cleartext = "/b/x" },
    };
    _ = try blockRows(arena.allocator(), &blocks, &.{stick});
    _ = try ejectSteps(arena.allocator(), &blocks, &.{stick}, "/b/x");
}

test "the mount table gives network mounts, and disks only without UDisks2" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const table = [_]mounts.Entry{
        .{ .source = "/dev/mapper/root", .mountpoint = "/", .fstype = "btrfs" },
        .{ .source = "/dev/mapper/root", .mountpoint = "/home", .fstype = "btrfs" },
        .{ .source = "/dev/sda1", .mountpoint = "/mnt/usb", .fstype = "vfat" },
        .{ .source = "/dev/sda1", .mountpoint = "/mnt/again", .fstype = "vfat" },
        .{ .source = "//nas/alia", .mountpoint = "/mnt/nas/data", .fstype = "cifs" },
        .{ .source = "box:/srv", .mountpoint = "/mnt/box/data", .fstype = "nfs4" },
        .{ .source = "box:", .mountpoint = "/mnt/ssh", .fstype = "fuse.sshfs" },
        .{ .source = "gvfsd-fuse", .mountpoint = "/run/user/1000/gvfs", .fstype = "fuse.gvfsd-fuse" },
        .{ .source = "sketerm", .mountpoint = "/run/user/1000/sketerm/mnt/1/x", .fstype = "fuse.sketerm" },
    };
    var with: MountRows = .{ .arena = arena.allocator(), .disks = false };
    var without: MountRows = .{ .arena = arena.allocator(), .disks = true };
    for (table) |e| {
        _ = with.visit(e);
        _ = without.visit(e);
    }
    const net = with.finish();
    try t.expectEqual(@as(usize, 3), net.len);
    try t.expectEqualStrings("/mnt/nas/data", net[0].name);
    try t.expectEqualStrings("/mnt/box/data", net[1].name);
    try t.expectEqualStrings("ssh", net[2].name);
    const all = without.finish();
    try t.expectEqual(@as(usize, 5), all.len);
    try t.expectEqualStrings("home", all[0].name);
    try t.expectEqualStrings("usb", all[1].name);
}

test "sizes read as printed on the drive" {
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("16 GB", sizeName(&buf, 15_728_640_000));
    try t.expectEqualStrings("31 GB", sizeName(&buf, 30_752_636_928));
    try t.expectEqualStrings("1.9 TB", sizeName(&buf, 1_920_383_410_176));
    try t.expectEqualStrings("2 TB", sizeName(&buf, 2_000_398_934_016));
    try t.expectEqualStrings("700 MB", sizeName(&buf, 700_000_000));
    try t.expectEqualStrings("1 KB", sizeName(&buf, 1440));
    try t.expectEqualStrings("18446744 TB", sizeName(&buf, std.math.maxInt(u64)));
}

test "paths on a volume, and errors in words" {
    try t.expect(within("/run/media/a", "/run/media/a"));
    try t.expect(within("/run/media/a/b", "/run/media/a"));
    try t.expect(!within("/run/media/ab", "/run/media/a"));
    try t.expect(!within("/x", ""));
    try t.expectEqualStrings("something still uses it", errorPhrase("org.freedesktop.UDisks2.Error.DeviceBusy").?);
    try t.expect(errorPhrase("org.freedesktop.UDisks2.Error.Failed") == null);
    try t.expect(errorPhrase("org.freedesktop.DBus.Error.NoReply") == null);
}
