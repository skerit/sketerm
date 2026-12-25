//! File jobs where the disk is not one ordinary disk: one mounted inside the
//! folder, one that cannot swap two names, one that knows no upper case, a
//! network mount that answers from memory. Each test is a shell script in
//! namespaces of its own, so what it mounts and starts ends with it.

const std = @import("std");
const c = @import("../../c.zig").c;
const t = std.testing;
const pathz = @import("../../util/pathz.zig");
const platform = @import("../../util/platform.zig");
const selfexec = @import("../selfexec.zig");

const unshare = "unshare -Urmpf --mount-proc --kill-child ";

const prelude =
    \\set -eu
    \\cd "$1"; mux=$2; export SKETERM_MUX_BIN=$2
    \\export HOME=$1 XDG_RUNTIME_DIR=$1/run XDG_STATE_HOME=$1/run XDG_CONFIG_HOME=$1/run XDG_CACHE_HOME=$1/run XDG_DATA_HOME=$1/data
    \\unset DBUS_SESSION_BUS_ADDRESS SKETERM_MUX_SOCKET SKETERM_MOUNT_TABLE
    \\mkdir -m 700 run data
    \\# job OP FROM TO [MORE JSON]: run one job to its end and say how it went.
    \\job() {
    \\  printf '{"op":"%s","src":"%s","dst":"%s","job_id":1,"journal_dir":"%s"%s}\n' \
    \\    "$1" "$PWD/$2" "$PWD/$3" "$PWD/jobs" "${4:+,$4}" | "$mux" --job | sed -n \
    \\    -e 's/.*"ev":"error".*"message":"\([^"]*\)".*/error: \1/p' -e 's/.*"ev":"\(done\|canceled\)".*/\1/p'
    \\}
    \\# held VARIABLE JOB...: run a job up to where the variable holds it; `rm hold` lets it go on.
    \\held() {
    \\  : > hold; at=$1; shift
    \\  (export "$at=$PWD/hold"; job "$@") > said &
    \\  n=0; until [ -s hold ] || [ $n = 300 ]; do n=$((n+1)); sleep .01; done
    \\}
    \\
;

/// Run `script` and compare what it prints.
fn expect(script: []const u8, want: []const u8) !void {
    const mux = selfexec.binOverride() orelse return error.SkipZigTest;
    if (!platform.is_linux or c.system(unshare ++ "true 2>/dev/null") != 0) return error.SkipZigTest;
    const td = pathz.TempDir.make("odd") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    var line: [8192]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&buf, "{s}/script", .{td.path()}, 0);
    const out = c.fopen(file.ptr, "wb") orelse return error.CreateFailed;
    const wrote = c.fwrite(prelude, 1, prelude.len, out) + c.fwrite(script.ptr, 1, script.len, out);
    if (c.fclose(out) != 0 or wrote != prelude.len + script.len) return error.WriteFailed;
    // The script works in its own folder, and the build names the daemon from here.
    var real: [4096]u8 = undefined;
    const daemon = c.realpath(mux, &real) orelse return error.NoDaemon;
    const run = try std.fmt.bufPrintSentinel(&line, "timeout 60 " ++ unshare ++ "sh {s}/script {s} {s} 2>&1 </dev/null", .{ td.path(), td.path(), std.mem.span(@as([*:0]const u8, @ptrCast(daemon))) }, 0);
    const pipe = c.popen(run.ptr, "r") orelse return error.PipeFailed;
    var got: [8192]u8 = undefined;
    const n = c.fread(&got, 1, got.len, pipe);
    _ = c.pclose(pipe);
    try t.expectEqualStrings(want, got[0..n]);
}

test "a Replace stops when somebody writes into the old folder, and leaves the old one in the trash" {
    try expect(
        \\mkdir new old; echo new > new/file; echo old > old/file
        \\during() {
        \\  held $1 copy new old '"dir_mode":"replace"'
        \\  echo added > old/added; rm hold; wait
        \\  cat said; echo $(ls -A old) $(ls -A | grep sketerm); rm -f old/added
        \\}
        \\during SKETERM_FSJOB_PRE_INSTALL_DELAY_MS
        \\during SKETERM_FSJOB_PRE_SWAP_DELAY_MS
        \\job copy new old '"dir_mode":"replace"'
        \\cat old/file data/Trash/files/old/file
        \\grep -c "Path=$PWD/old$" data/Trash/info/old.trashinfo
        \\
    ,
        \\error: old was changed during the copy; nothing was replaced
        \\added file
        \\error: old was changed during the copy; nothing was replaced
        \\added file
        \\done
        \\new
        \\old
        \\1
        \\
    );
}

test "a folder that holds another disk is not deleted, replaced or moved elsewhere" {
    try expect(
        \\mkdir -p tree/sub tree/disk tree/bound own new away
        \\mount -t tmpfs none away
        \\mount -t tmpfs none tree/disk
        \\for f in tree/sub tree/disk own; do echo "$f" > $f/file; done
        \\job delete_tree tree ""
        \\(export SKETERM_MOUNT_TABLE=/dev/null; job delete_tree tree "") # a btrfs volume is in no mount table
        \\job copy new tree '"dir_mode":"replace"'
        \\job cross_copy tree away/tree '"delete_src":true,"no_replace":true'
        \\cat tree/sub/file tree/disk/file
        \\umount tree/disk
        \\mount --bind own tree/bound
        \\job delete_tree tree ""
        \\job delete_tree tree/bound ""
        \\cat tree/sub/file own/file
        \\umount tree/bound
        \\job delete_tree tree ""
        \\ls away; ls -d tree 2>/dev/null || echo gone
        \\
    ,
        \\error: disk is a disk of its own; nothing was deleted
        \\error: disk is a disk of its own; nothing was deleted
        \\error: disk, in the folder to replace, is a disk of its own; nothing was replaced
        \\error: disk is a disk of its own; copy the folder instead, nothing was moved
        \\tree/sub
        \\tree/disk
        \\error: bound is a disk of its own; nothing was deleted
        \\error: bound is a disk of its own; nothing was deleted
        \\tree/sub
        \\own
        \\done
        \\gone
        \\
    );
}
