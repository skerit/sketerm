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
    \\export LC_ALL=C
    \\unset DBUS_SESSION_BUS_ADDRESS SKETERM_MUX_SOCKET SKETERM_MOUNT_TABLE
    \\mkdir -m 700 run data
    \\# job OP FROM TO [MORE JSON]: run one job to its end and say how it went.
    \\job() {
    \\  printf '{"op":"%s","src":"%s","dst":"%s","job_id":1,"journal_dir":"%s"%s}\n' \
    \\    "$1" "$PWD/$2" "$PWD/$3" "$PWD/jobs" "${4:+,$4}" | "$mux" --job | sed -n \
    \\    -e 's/.*"ev":"error".*"message":"\([^"]*\)".*/error: \1/p;t' \
    \\    -e 's/.*"ev":"done".*"text":"\([^"][^"]*\)".*/done, but \1/p;t' -e 's/.*"ev":"\(done\|canceled\)".*/\1/p'
    \\}
    \\# held VARIABLE JOB...: run a job up to where the variable holds it, or to its end; `rm hold` lets it go on.
    \\held() {
    \\  : > hold; : > said
    \\  (export "$1=$PWD/hold"; shift; job "$@") > said &
    \\  n=0; until [ -s hold ] || [ -s said ] || [ $n = 2000 ]; do n=$((n+1)); sleep .01; done
    \\}
    \\many() { mkdir -p $1; for i in $(seq 24); do echo $1$i > $1/$i; done; }
    \\
;

/// Run `script` and compare what it prints; "skip" says that something it
/// needs is not on this computer.
fn expect(script: []const u8, want: []const u8) !void {
    const mux = selfexec.binOverride() orelse return error.SkipZigTest;
    if (!platform.is_linux or c.system(unshare ++ "true 2>/dev/null") != 0) return error.SkipZigTest;
    const td = pathz.TempDir.make("odd") orelse return error.SkipZigTest;
    defer td.remove();
    var buf: [512]u8 = undefined;
    var line: [16384]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&buf, "{s}/script", .{td.path()}, 0);
    try put(file, &.{ prelude, script });
    var late_buf: [512]u8 = undefined;
    try put(try std.fmt.bufPrintSentinel(&late_buf, "{s}/latefs.py", .{td.path()}, 0), &.{@embedFile("latefs.py")});
    // The script works in its own folder, and the build names the daemon from here.
    var real: [4096]u8 = undefined;
    const daemon = c.realpath(mux, &real) orelse return error.NoDaemon;
    // A second folder is on the disk of the sources, which may be btrfs.
    var here: [4096]u8 = undefined;
    const cwd = std.mem.span(@as([*:0]const u8, @ptrCast(c.getcwd(&here, here.len) orelse return error.NoFolder)));
    const run = try std.fmt.bufPrintSentinel(&line, "timeout -k 5 60 " ++ unshare ++ "sh {s}/script {s} {s} {s}/.zig-cache/tmp/{s} 2>&1 </dev/null", .{ td.path(), td.path(), std.mem.span(@as([*:0]const u8, @ptrCast(daemon))), cwd, std.fs.path.basename(td.path()) }, 0);
    const pipe = c.popen(run.ptr, "r") orelse return error.PipeFailed;
    var got: [16384]u8 = undefined;
    const n = c.fread(&got, 1, got.len, pipe);
    _ = c.pclose(pipe);
    if (std.mem.eql(u8, got[0..n], "skip\n")) return error.SkipZigTest;
    try t.expectEqualStrings(want, got[0..n]);
}

fn put(path: [:0]const u8, parts: []const []const u8) !void {
    const out = c.fopen(path.ptr, "wb") orelse return error.CreateFailed;
    var failed = false;
    for (parts) |part| failed = c.fwrite(part.ptr, 1, part.len, out) != part.len or failed;
    if (c.fclose(out) != 0 or failed) return error.WriteFailed;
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
        \\mkdir disk; mount -t tmpfs -o size=40k none disk; cp -r old disk/old
        \\held SKETERM_FSJOB_PRE_SWAP_DELAY_MS copy new disk/old '"dir_mode":"replace"'
        \\cat /dev/zero > disk/full 2>/dev/null || :; rm hold; wait; cat said; cat "disk/old (old)/file"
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
        \\done, but the trash did not take the old folder: it is kept as old (old)
        \\new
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
        \\job copy new tree '"dir_mode":"replace"'
        \\job cross_copy tree away/tree '"delete_src":true,"no_replace":true'
        \\cat tree/sub/file tree/disk/file
        \\umount tree/disk
        \\mount --bind own tree/bound
        \\job delete_tree tree ""
        \\job delete_tree tree/bound ""
        \\cat tree/sub/file own/file
        \\umount tree/bound
        \\# A volume is in no mount table; this one refuses to go, though it is empty by then.
        \\mkdir -p odd/disk; mount -t tmpfs none odd/disk; echo old > odd/disk/file
        \\(export SKETERM_MOUNT_TABLE=/dev/null; job delete_tree odd ""); ls odd/disk; umount odd/disk
        \\job delete_tree tree ""
        \\ls away; ls -d tree 2>/dev/null || echo gone
        \\
    ,
        \\error: disk is a disk of its own; nothing was deleted
        \\error: disk, in the folder to replace, is a disk of its own; nothing was replaced
        \\error: disk is a disk of its own; copy the folder instead, nothing was moved
        \\tree/sub
        \\tree/disk
        \\error: bound is a disk of its own; nothing was deleted
        \\error: bound is a disk of its own; nothing was deleted
        \\tree/sub
        \\own
        \\error: delete disk: BUSY
        \\done
        \\gone
        \\
    );
}

/// `logged` runs a job with a record of what it and the daemon put on the disk, and `order` is what that
/// did, without the notes they make for themselves.
const traced =
    \\command -v strace >/dev/null && strace -qq -y -o log true 2>/dev/null || { echo skip; exit; }
    \\printf '#!/bin/sh\nexec strace -f -qq -y -A -e trace=/rename,/unlink,rmdir,fsync,syncfs,ioctl,fadvise64,fstatfs ${poke:+-e inject=fstatfs:poke_exit=@arg2=$poke} -o "%s/log" "%s" "$@"\n' "$PWD" "$mux" > traced
    \\chmod +x traced; mux=$PWD/traced; export SKETERM_MUX_BIN=$mux
    \\logged() { : > log; job "$@"; }
    \\order() { echo $(grep -vE '/run[/>]|/jobs[/>]' log | sed -nE 's/.*RENAME_EXCHANGE.*/swap/p;t;s/^[0-9]* *(fsync|syncfs|rename|unlink|rmdir)[a-z0-9]*\(.*/\1/p' | uniq); }
    \\
;

test "a copy of many files is on the disk before it counts, and each of a few is" {
    try expect(traced ++
        \\many new; mkdir few there on; echo a > few/a; echo old > there/7; mkdir there/far; mkdir new/far; echo b > new/far/b
        \\logged copy new to; order; logged copy new there; order; cat there/7
        \\logged copy new there '"dir_mode":"replace"'; order | sed 's/swap.*/swap/'
        \\logged copy new on '"conflict":"skip"'; order | tr ' ' '\n' | sort -u
        \\logged copy few to2; order; mkdir to3 to3/far; mount -t tmpfs none to3/far; logged copy new to3; order
        \\# What is there already is believed only as the disk has it.
        \\logged copy new to '"resume":true'; order; grep -c DONTNEED log
        \\cd "$(dirname "$3")"; mkdir "$3"; cd "$3"; trap 'cd /; rm -rf "$3"' EXIT
        \\echo 1 > a; cp --reflink=always a b 2>/dev/null || { echo done; echo 1; exit; }
        \\head -c 3000000 /dev/urandom > big; job copy big twin; grep -c 'CLONE.* = 0' "$1/log"; cmp big twin
        \\
    ,
        \\done
        \\rename syncfs fsync
        \\done
        \\rename fsync rename syncfs fsync
        \\new7
        \\done
        \\rename syncfs fsync swap
        \\done
        \\fsync
        \\rename
        \\done
        \\fsync rename fsync
        \\done
        \\fsync rename fsync rename syncfs fsync
        \\done
        \\fsync syncfs fsync
        \\25
        \\done
        \\1
        \\
    );
}

test "a cut of many files deletes nothing before the copy is on the disk" {
    try expect(traced ++
        \\(mux=$2; job cross_copy traced twin) # starts the daemon, which has a record of its own then
        \\move='"delete_src":true,"resume":true'
        \\many s/p; mkdir disk; mount -t tmpfs none disk; logged cross_copy s/p disk/p "$move,\"no_replace\":true"; order
        \\many s/p; echo old > disk/p/7; mkdir s/p/far disk/p/far; mount -t tmpfs none disk/p/far; echo f > s/p/far/f
        \\logged cross_copy s/p disk/p "$move"; order; ls -A s; cat disk/p/7 disk/p/far/f
        \\
    ,
        \\done
        \\done
        \\rename syncfs fsync rename syncfs fsync rename fsync unlink rmdir syncfs fsync
        \\done
        \\rename fsync rename fsync rename fsync syncfs fsync rename fsync unlink rmdir unlink rmdir syncfs fsync
        \\s/p7
        \\f
        \\
    );
}

test "on FAT a new name is synced with the file, and a cut into a folder copies" {
    try expect(traced ++
        \\export poke=444d000000000000; (mux=$2; job cross_copy traced twin)
        \\move='"delete_src":true,"resume":true'; mkdir d; echo a > one; echo b > two
        \\logged cross_copy one d/one "$move,\"no_replace\":true"; grep -c 'fsync([0-9]*<.*/d/one>)' log
        \\logged copy two d/two; grep -c 'fsync([0-9]*<.*/d/two>)' log
        \\mkdir -p s/p d/p; touch d/p/x; echo c > s/p/c; before=$(stat -c %i s/p/c); logged cross_copy s/p d/p "$move"
        \\[ $before = $(stat -c %i d/p/c) ] || echo copied; ls s; cat d/one d/two d/p/c
        \\# The time is not on the disk either where a power cut left a file empty.
        \\mkdir n; echo n > n/one; echo n > n/empty; : > d/empty; logged copy n d '"conflict":"skip"'; cat d/one d/empty
        \\
    ,
        \\done
        \\done
        \\1
        \\done
        \\1
        \\done
        \\copied
        \\a
        \\b
        \\c
        \\done
        \\a
        \\n
        \\
    );
}

test "a disk that can only be read all at once has not got the copy" {
    try expect(other_box ++
        \\many new; for how in ssh:box ""; do
        \\  mkdir -p to; mount -t tmpfs none to; held SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy new to/new "\"dst_host\":\"$how\""
        \\  mount -o remount,ro,bind to; rm hold; wait; sed "s,$PWD/,," said; umount -l to
        \\done
        \\
    ,
        \\error: sync to on ssh:box: sync: ROFS
        \\error: sync to on local: ROFS
        \\
    );
}

test "a copy that skips what is there does not trust what a power cut left empty" {
    try expect(
        \\mkdir new to; for i in 1 2 3 5; do echo $i > new/$i; done; : > new/4; truncate -s 2 to/5; touch -d @1700000000 new/*
        \\for i in 1 2 4; do : > to/$i; done; echo mine > to/3; for i in 1 3 4 5; do touch -r new/$i to/$i; done
        \\job copy new to '"conflict":"skip"'; head to/*
        \\# FAT keeps 2 s, exFAT 10 ms.
        \\mkdir fat; for i in 1 2 3; do echo $i > new/$i; : > fat/$i; done; touch -d @1700000001.987 new/1 new/2 new/3
        \\touch -d @1700000000 fat/1; touch -d @1700000001.98 fat/2; touch -d @1700000001.5 fat/3
        \\job copy new fat '"conflict":"skip"'; cat fat/[123]
        \\
    ,
        \\done
        \\==> to/1 <==
        \\1
        \\
        \\==> to/2 <==
        \\
        \\==> to/3 <==
        \\mine
        \\
        \\==> to/4 <==
        \\
        \\==> to/5 <==
        \\5
        \\done
        \\1
        \\2
        \\
    );
}

test "a btrfs volume inside a folder is a folder, and a read-only snapshot is named" {
    try expect(
        \\mkdir -p "$(dirname "$3")"; btrfs subvolume create "$3" >/dev/null 2>&1 || { echo skip; exit; }
        \\cd "$3"; trap 'cd /; umount "$3/disk"; btrfs property set "$3/tree/snap" ro false 2>/dev/null || :; rm -rf "$3"' EXIT
        \\volume() { for at; do btrfs subvolume create $at >/dev/null; echo $at > $at/file; done; }
        \\move='"delete_src":true,"resume":true'
        \\mkdir -p tree new disk; mount -t tmpfs none disk; echo new > new/file
        \\volume tree/sub tree/sub/deep old old/sub source
        \\job delete_tree tree ""; ls -d tree 2>/dev/null || echo gone
        \\job copy new old '"dir_mode":"replace"'; cat old/file .Trash-0/files/old/sub/file
        \\job delete_tree .Trash-0/files/old ""; ls -A .Trash-0/files
        \\mkdir -p tree disk/tree/sub; volume tree/sub; job cross_copy tree disk/tree "$move"
        \\volume whole; job cross_copy whole disk/whole "$move"
        \\cat disk/tree/sub/file disk/whole/file; ls -d tree whole 2>/dev/null || echo gone
        \\mkdir tree; echo one > tree/file; btrfs subvolume snapshot -r source tree/snap >/dev/null
        \\job delete_tree tree ""; job delete_tree tree/snap ""
        \\job cross_copy tree disk/other "$move"; job cross_copy tree/snap disk/other "$move"
        \\job cross_copy tree/snap/file disk/other "$move"
        \\cat tree/file tree/snap/file; ls -A disk
        \\
    ,
        \\done
        \\gone
        \\done
        \\new
        \\old/sub
        \\done
        \\done
        \\done
        \\tree/sub
        \\whole
        \\gone
        \\error: snap is a read-only snapshot; nothing was deleted
        \\error: snap is a read-only snapshot; nothing was deleted
        \\error: snap is a read-only snapshot; copy the folder instead, nothing was moved
        \\error: snap is a read-only snapshot; copy the folder instead, nothing was moved
        \\error: file is in a read-only snapshot or disk; copy it instead, nothing was moved
        \\one
        \\source
        \\tree
        \\whole
        \\
    );
}

/// `box` is another computer: this one, with a daemon of its own.
const other_box =
    \\mkdir -m 700 away
    \\printf '#!/bin/sh\n[ "$1" != -G ] || { echo hostname box; exit; }\nXDG_RUNTIME_DIR=%s XDG_STATE_HOME=%s exec %s --proxy\n' "$PWD/away" "$PWD/away" "$mux" > ssh
    \\chmod +x ssh; export SKETERM_SSH=$PWD/ssh
    \\killbox() { kill -9 $(basename away/sketerm/mux-daemons/*.json .json); rm away/sketerm/mux-daemons/*; }
    \\
;

/// Its folder of that name is also mounted here, at `mnt`.
const mount_box =
    \\sftp=$(ls /usr/lib/ssh/sftp-server /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server 2>/dev/null | head -1)
    \\[ -n "$sftp" ] && command -v sshfs >/dev/null || { echo skip; exit; }
    \\mkdir -m 700 box mnt
    \\printf '#!/bin/sh\nexec %s\n' "$sftp" > sftp
    \\chmod +x sftp
    \\sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp 2>/dev/null || { echo skip; exit; }
    \\
;

const as_server =
    \\server=1
    \\
;

const as_exfat =
    \\disk=b0ba112000000000
    \\
;

/// `looks` gets what the jobs and daemons with a `late_disk` ask to be told about a file.
const all_looks =
    \\export looks=$PWD/looks
    \\
;

/// `older`: from now on the daemon on `box` does not know that only names are asked for, and lists all as ever.
const older_box =
    \\older() {
    \\  printf '#!/usr/bin/env python3\nimport os\nwhile text := os.read(0, 1 << 16): os.write(1, text.replace(b"\\"only\\":", b"\\"none\\":"))\n' > strip; chmod +x strip
    \\  sed -i "s,^XDG,$PWD/strip | XDG," ssh
    \\}
    \\
;

/// `late` is a disk that takes writes late (`latefs.py`), and refuses them while the file `bad` is there. The
/// jobs, and the daemons here and on `box`, are told that it is an ext4 one, or another `disk`, but for a `server`.
const late_disk =
    \\inject=fstatfs:poke_exit=@arg2=${disk-53ef000000000000}
    \\command -v python3 >/dev/null && strace -qq -o log -e inject=$inject true 2>/dev/null || { echo skip; exit; }
    \\printf '#!/bin/sh\nexec strace -f -qq -A -o "${looks:-/dev/null}" -e trace=fstatfs${looks:+,%%%%stat} -e inject=%s "%s" "$@"\n' "$inject" "$mux" > poked
    \\chmod +x poked; [ -n "${server-}" ] || mux=$PWD/poked; mkdir late; python3 latefs.py late $PWD/bad 2>/dev/null || { echo skip; exit; }
    \\serve() {
    \\  (XDG_RUNTIME_DIR=$PWD/$1 XDG_STATE_HOME=$PWD/$1 $mux --proxy </dev/null >/dev/null 2>&1 &)
    \\  until ls $1/sketerm/mux-daemons/*.json >/dev/null 2>&1; do sleep .01; done
    \\}
    \\serve run; serve away
    \\cross='"delete_src":true,"resume":true'; k=0; files=24; at=PRE_SYNC
    \\late_cut() { many s/p; for i in $(seq $((files+1)) 24); do rm s/p/$i; done; late_go; }
    \\late_go() { held SKETERM_FSJOB_${at}_DELAY_MS cross_copy s/p late/$k "$cross,$how"; }
    \\# lose NAME: no listing shows it any more. ended: what the job said, and how many files are left.
    \\lose() { echo unlist > bad; mv "late/$k/$1" late/$k/x; mv late/$k/x "late/$k/$1"; rm bad; }
    \\ended() { rm hold; wait; words < said; find s -type f 2>/dev/null | wc -l; rm -rf s jobs; k=$((k+1)); }
    \\words() { sed "s,$PWD/,,;s/\(error: \)\?The disk refused a write, so the originals were kept\..*/kept/"; }
    \\whole() { [ "$(cat $(seq -f s/p/%g $files))" = "$(seq -f s/p%g $files)" ] || echo not whole; ls -A s; }
    \\# told: what the job said, and whether the source is whole and under its own name.
    \\told() { rm hold; wait; words < said; whole; }
    \\forget() { python3 -c 'import os, sys; [os.posix_fadvise(os.open(p, os.O_RDONLY), 0, 0, os.POSIX_FADV_DONTNEED) for p in sys.argv[1:]]' "$@"; }
    \\# retry: go on, and how many files the disk has then, whatever is in memory.
    \\retry() {
    \\  job cross_copy s/p late/$k "$cross,$how" | words; whole; [ -z "${pin-}" ] || { kill $pin; wait $pin 2>/dev/null || :; }
    \\  forget late/$k/*
    \\  echo $(($(cat late/$k/* | grep -ac '^s/p') - $(stat -f -c %d late))) on the disk; rm -r late/$k; k=$((k+1))
    \\}
    \\# pinned FILE...: another program has them mapped, which one that memory forgot cannot be.
    \\pinned() {
    \\  python3 -c 'import mmap, os, sys, time; files = [os.open(p, 0) for p in sys.argv[1:]]; kept = [mmap.mmap(f, 0, 1, 1) for f in files if os.fstat(f).st_size]; print(sum(m[0] for m in kept), flush=True); time.sleep(60)' "$@" > mapped & pin=$!
    \\  until [ -s mapped ]; do sleep .01; done
    \\}
    \\
;

// Where memory is short, the kernel may forget at any time what the disk refused. A job that still copies then hears
// of it before anybody else and stops, as in the test below, and never comes to where it is held.
test "a cut deletes nothing after a write that failed late, also when another program heard of it first" {
    try expect(other_box ++ late_disk ++
        \\for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  : > bad; late_cut
        \\  if [ -s hold ]; then ! sync -f late 2>/dev/null || echo nobody heard; fi
        \\  rm bad; sync -f late || echo heard twice; told; retry
        \\done
        \\
    ,
        \\error: sync late on ssh:box: sync: IO
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\error: sync late on local: IO
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\
    );
}

test "a cut deletes nothing when the daemon that had the disk open is gone, and what is in memory looks right" {
    try expect(other_box ++ late_disk ++
        \\how='"dst_host":"ssh:box"'; : > bad; late_cut
        \\if [ -s hold ]; then
        \\  ! sync -f late 2>/dev/null || echo nobody heard; rm bad; killbox; serve away; told
        \\else rm bad; told | sed 's,sync late on ssh:box: sync: IO,late/0/1 got lost on ssh:box together with the connection,'; fi
        \\retry
        \\
    ,
        \\error: late/0/1 got lost on ssh:box together with the connection
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\
    );
}

test "a cut that finds its copy forgotten says that the disk refused it, and keeps its source at Retry" {
    try expect(other_box ++ late_disk ++
        \\for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  echo forget > bad; late_cut; [ ! -s hold ] || echo not noticed; rm bad; told; retry
        \\done
        \\
    ,
        \\error: sync late on ssh:box: sync: IO
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\error: sync late on local: IO
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\
    );
}

test "a cut whose copies the disk refused keeps its source for good, also when they look right" {
    try expect(other_box ++ late_disk ++
        \\for files in 24 5; do for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  echo hide > bad; late_cut; rm bad; told; retry
        \\done; done
        \\
    ,
        \\error: sync late on ssh:box: sync: IO
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\error: sync late on local: IO
        \\p
        \\kept
        \\p
        \\24 on the disk
        \\error: fsync late/2/1.skpart on ssh:box: I/O error
        \\p
        \\kept
        \\p
        \\4 on the disk
        \\error: fsync late/3/1.skpart on local: I/O error
        \\p
        \\kept
        \\p
        \\4 on the disk
        \\
    );
}

test "a cut to a server that hides what its disk refused keeps its source for good" {
    try expect(as_server ++ other_box ++ late_disk ++
        \\for files in 24 5; do for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  echo hide > bad; late_cut; rm bad; told; retry
        \\done; done
        \\
    ,
        \\error: fsync late/0/1.skpart on ssh:box: I/O error
        \\p
        \\kept
        \\p
        \\23 on the disk
        \\error: fsync late/1/1.skpart on local: I/O error
        \\p
        \\kept
        \\p
        \\23 on the disk
        \\error: fsync late/2/1.skpart on ssh:box: I/O error
        \\p
        \\kept
        \\p
        \\4 on the disk
        \\error: fsync late/3/1.skpart on local: I/O error
        \\p
        \\kept
        \\p
        \\4 on the disk
        \\
    );
}

test "a cut whose copies the disk refused keeps its source, also when a program has them mapped" {
    try expect(other_box ++ late_disk ++
        \\for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  : > bad; late_cut; rm bad; told; sync late/$k/* 2>/dev/null || :; pinned late/$k/*; retry > said; grep -v disk said # but for one that memory forgot, none is there
        \\done
        \\
    ,
        \\error: sync late on ssh:box: sync: IO
        \\p
        \\kept
        \\p
        \\error: sync late on local: IO
        \\p
        \\kept
        \\p
        \\
    );
}

test "a cut of a few files hears that a folder was refused, and a text that another program heard of first" {
    try expect(other_box ++ late_disk ++
        \\files=5; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  echo names > bad; late_cut; rm bad; told; retry
        \\  at=WRITTEN; : > bad; late_cut; ! sync late/$k/* 2>/dev/null || echo nobody heard; rm bad; told; retry; at=PRE_SYNC
        \\done
        \\
    ,
        \\kept
        \\p
        \\kept
        \\p
        \\5 on the disk
        \\error: fsync late/1/1.skpart on ssh:box: I/O error
        \\p
        \\kept
        \\p
        \\5 on the disk
        \\kept
        \\p
        \\kept
        \\p
        \\5 on the disk
        \\error: fsync late/3/1.skpart on local: I/O error
        \\p
        \\kept
        \\p
        \\5 on the disk
        \\
    );
}

// The files of a new folder are on their way together: what the disk said of one counts though another failed first.
test "a cut that fails at a name hears that the disk refused the file after it" {
    try expect(other_box ++ late_disk ++
        \\mkdir fat; python3 latefs.py fat $PWD/bad fat; how='"dst_host":"ssh:box","no_replace":true'
        \\many s/p; echo odd > s/p/+:; : > bad; job cross_copy s/p fat/p "$cross,$how" | sed 's/.*\(+:.*\)/\1/'
        \\rm bad; mv s/p/+: s/p/+; job cross_copy s/p fat/p "$cross,$how" | words; ls s/p | wc -l
        \\
    ,
        \\+:.skpart on ssh:box: INVAL
        \\kept
        \\25
        \\
    );
}

test "a cut whose copies the disk refused keeps its source when the daemon starts anew" {
    try expect(other_box ++ late_disk ++
        \\record() { python3 -c 'import json, sys; r = json.load(open(sys.argv[1])); print(r["state"] + ":", r["message"])' run/sketerm/fsjobs/*/1.json; }
        \\restarted() { # with the record of the job, as if a daemon had started it and was killed when it was $1
        \\  kill -9 $(basename run/sketerm/mux-daemons/*.json .json); rm run/sketerm/mux-daemons/*; mkdir -p run/sketerm/fsjobs
        \\  sed "s/\"state\":\"[a-z]*\"/\"state\":\"$1\"/" jobs/1.json > run/sketerm/fsjobs/1.json; serve run
        \\  until [ ! -e run/sketerm/fsjobs/1.json ]; do sleep .01; done; n=0; while record | grep -q ^running && [ $n -lt 500 ]; do n=$((n+1)); sleep .01; done; record | sed "s,$PWD/,,"; whole
        \\}
        \\how='"dst_host":""'; echo hide > bad; late_cut; rm bad; told
        \\restarted failed; job cross_copy s/p late/0 "$cross,$how" | words; whole; restarted running
        \\
    ,
        \\error: sync late on local: IO
        \\p
        \\failed: sync late on local: IO
        \\p
        \\kept
        \\p
        \\failed: The disk refused a write, so the originals were kept. Unmount that disk and mount it again, on the computer it is in (a stick: take it out and put it back), before you check the copies: until then they can look right without being there. Then delete the originals yourself.
        \\p
        \\
    );
}

test "a cut stopped by a name that the target cannot have ends once the file has another one" {
    try expect(other_box ++ late_disk ++
        \\files=5; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do for name in '4:10' 'b?' 'b*' 'b!'; do
        \\  mkdir -p s/p; echo s/p > "s/p/$name"; late_cut; told > /dev/null; mv "s/p/$name" s/p/6
        \\  job cross_copy s/p late/$k "$cross,$how" | words; ls -A s; ls late/$k | wc -l; k=$((k+1))
        \\done; done | sort | uniq -c | sed 's/^ *//'
        \\
    ,
        \\8 6
        \\8 done
        \\
    );
}

test "a cut from which the names were lost, and nobody said so, deletes nothing" {
    try expect(as_exfat ++ other_box ++ late_disk ++
        \\lost() { echo unlist > bad; rm hold; wait; words < said; rm bad; whole; rm -rf jobs; k=$((k+1)); }
        \\for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  mkdir late/$k; echo unlist > bad; late_cut; lost
        \\  at=PRE_INSTALL; how="$how,\"no_replace\":true"; late_cut; lost
        \\  at=QUARANTINE; late_cut; echo unread > bad; rm hold; wait; words < said; rm bad; whole; rm -rf jobs; k=$((k+1)); at=PRE_SYNC
        \\done
        \\
    ,
        \\kept
        \\p
        \\kept
        \\p
        \\kept
        \\p
        \\kept
        \\p
        \\kept
        \\p
        \\kept
        \\p
        \\
    );
}

test "a cut leaves the source of a copy that somebody renamed or deleted, and moves the rest" {
    try expect(as_exfat ++ other_box ++ late_disk ++
        \\at=QUARANTINE; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  for what in 'rm late/$k/3' 'mv late/$k/3 late/$k/his' 'mv late/$k/sub late/$k/his' 'echo once > bad'; do
        \\    many s/p/sub; late_cut; eval "$what"; rm -f hold; wait; words < said; ls s s/p s/p/sub 2>/dev/null | xargs; rm -rf s bad jobs; k=$((k+1))
        \\  done
        \\done
        \\
    ,
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s: p s/p: 3
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s: p s/p: 3
        \\done, but 9 was not moved: it or its copy was changed meanwhile, and 23 more like it
        \\s: p s/p: sub s/p/sub: 1 10 11 12 13 14 15 16 17 18 19 2 20 21 22 23 24 3 4 5 6 7 8 9
        \\done
        \\s:
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s: p s/p: 3
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s: p s/p: 3
        \\done, but 9 was not moved: it or its copy was changed meanwhile, and 23 more like it
        \\s: p s/p: sub s/p/sub: 1 10 11 12 13 14 15 16 17 18 19 2 20 21 22 23 24 3 4 5 6 7 8 9
        \\done
        \\s:
        \\
    );
}

test "a cut finds one lost name among hundreds, and among others like it" {
    try expect(as_exfat ++ other_box ++ late_disk ++
        \\at=QUARANTINE; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  mkdir -p s/p; for i in $(seq 100 399); do echo $i > s/p/$i; done; late_cut; lose 3; ended
        \\  for names in файл%d 'Café %d.pdf'; do
        \\    mkdir -p s/p late/$k; echo his > late/$k/его; echo his > late/$k/Noël.pdf
        \\    for i in $(seq 24); do echo $i > "s/p/$(printf "$names" $i)"; done; echo unlist > bad; late_go; rm bad; ended
        \\  done
        \\  for name in Café.pdf readme; do
        \\    mkdir -p s/p late/$k; echo his > late/$k/René.pdf; echo his > late/$k/README; echo 1 > s/p/$name; late_go; lose $name; ended
        \\  done
        \\done
        \\
    ,
        \\kept
        \\324
        \\kept
        \\24
        \\kept
        \\24
        \\kept
        \\1
        \\kept
        \\1
        \\kept
        \\324
        \\kept
        \\24
        \\kept
        \\24
        \\kept
        \\1
        \\kept
        \\1
        \\
    );
}

test "a cut looks at no other file in the folder that it goes to" {
    try expect(as_exfat ++ other_box ++ all_looks ++ late_disk ++
        \\for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  mkdir late/$k; for i in $(seq 300); do : > late/$k/other$i; done; : > looks; to=late/$k; late_cut; ended
        \\  echo $(grep -c 'late/.*other' looks) of $(($(ls $to | wc -l) - 24)); grep -q 'late/.*/7"' looks || echo not traced
        \\done
        \\
    ,
        \\done
        \\0
        \\0 of 300
        \\done
        \\0
        \\0 of 300
        \\
    );
}

test "a cut onto a disk that knows no case replaces a file with the same name in other letters" {
    try expect(as_exfat ++ other_box ++ late_disk ++
        \\at=QUARANTINE; echo case > bad; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  many s/p; mkdir late/$k; for name in README Café.PDF; do echo his > late/$k/$name; done; for name in readme café.pdf; do echo 1 > s/p/$name; done
        \\  to=late/$k; late_go; ended; ls $to | wc -l; cat $to/README
        \\done
        \\
    ,
        \\done
        \\0
        \\26
        \\1
        \\done
        \\0
        \\26
        \\1
        \\
    );
}

test "a cut finds a lost folder of which one file is left out, and one that nobody may list" {
    try expect(as_exfat ++ other_box ++ late_disk ++
        \\at=QUARANTINE; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  many s/p/sub; mkdir -p late/$k/sub; cp s/p/sub/3 late/$k/sub; late_go; rm late/$k/sub/3; lose sub; ended
        \\  late_cut; echo denied > bad; ended; rm bad
        \\done
        \\
    ,
        \\kept
        \\24
        \\error: the copy is complete and installed; list late/1 on ssh:box: permission denied
        \\24
        \\kept
        \\24
        \\error: the copy is complete and installed; list late/3 on local: permission denied
        \\24
        \\
    );
}

test "a cut whose last renames never got to the disk keeps the files that are not there" {
    try expect(as_exfat ++ other_box ++ older_box ++ late_disk ++
        \\there='"dst_host":"ssh:box"'; for how in "$there" '"dst_host":""' "$there"; do
        \\  mkdir late/$k; for i in $(seq 24); do echo his > late/$k/$i; done; sleep .01; late_cut; echo back > bad; to=late/$k; ended
        \\  stat $to/*.skpart > /dev/null; echo $(cat $to/* | grep -c his) not replaced; rm bad
        \\  [ "$how" = "$there" ] || older
        \\done
        \\at=QUARANTINE; late_cut; lose 3; ended
        \\
    ,
        \\kept
        \\24
        \\24 not replaced
        \\kept
        \\24
        \\24 not replaced
        \\done, but 9 was not moved: it or its copy was changed meanwhile, and 23 more like it
        \\24
        \\24 not replaced
        \\kept
        \\24
        \\
    );
}

test "a cancelled cut does not wait for the disk of its copies" {
    try expect(traced ++ as_server ++ late_disk ++
        \\export poke=53ef000000000000; mkdir late/s to; many late/s/p; head -c 9000000 /dev/zero > late/s/p/z; sync -f late; forget late/s/p/z
        \\echo wait > bad; : > log; job cross_copy late/s/p to/p "$cross" > said &
        \\until [ -e bad.waits ]; do sleep .01; done; : > jobs/1.cancel; rm bad; wait; cat said; ls to/p | grep -vc z; grep -c syncfs log
        \\
    ,
        \\error: cancel requested; resolving the durable source state
        \\24
        \\0
        \\
    );
}

test "a cut that moved files by name before the disk refused one says how many" {
    try expect(late_disk ++
        \\mkdir -p late/a/p late/b; for i in 1 2 3 9; do echo $i > late/a/p/$i; done; cp late/a/p/9 late/b; echo sync > bad
        \\for i in 1 2; do job cross_copy late/a/p late/b "$cross" | sed "s,$PWD/,,"; ls late/a/p; ls late/b | wc -l; rm -f bad; done
        \\
    ,
        \\error: sync late/b/9 on local: IO
        \\9
        \\4
        \\error: The disk refused a write, so the originals were kept. 3 files had been moved before that. Unmount that disk and mount it again, on the computer it is in (a stick: take it out and put it back), before you check the copies: until then they can look right without being there. Then delete the originals yourself.
        \\9
        \\4
        \\
    );
}

test "a cut whose copies the disk refused leaves alone what came to its names before Retry" {
    try expect(other_box ++ late_disk ++
        \\how='"dst_host":""'; mkdir other late/his s; echo his > other/3; echo his > late/his/3
        \\for kind in "$cross,\"no_replace\":true" "$cross"; do for what in nothing file folder edit link second mount; do
        \\  rm -rf jobs; cross=$kind; mkdir -p s/p/sub; echo sub > s/p/sub/3; echo hide > bad; late_cut; rm bad; told > said
        \\  to=late/$k; in=$to; [ -d $to ] || in=$(echo late/.sketerm-copy-*)
        \\  case $what in
        \\    file) rm -rf $to; echo his > $to ;;
        \\    folder) rm -rf $to; mkdir $to; echo his > $to/3; echo his > $to/his ;;
        \\    edit) echo his > $in/3; echo his > $in/his ;;
        \\    link) rm -rf $in/sub; ln -s $PWD/late/his $in/sub ;;
        \\    second) job cross_copy other $to '"resume":true,"no_replace":true' | words ;;
        \\    mount) mount -t tmpfs none late; mkdir $to late/his; echo his > $to/3; echo his > $to/his ;;
        \\  esac
        \\  echo "$what: $(job cross_copy s/p $to "$cross,$how" | words | sed 's/-1-[0-9a-f]*/-1/g')"; whole | grep -v '^p$' || :; [ "$(cat s/p/sub/3)" = sub ] || echo not whole
        \\  echo "  $(grep -rl '^his' late 2>/dev/null | sort | sed 's/-1-[0-9a-f]*/-1/' | tr '\n' ' ')$(cat $to/* $to/sub/3 2>/dev/null | grep -Eac '^s/p|sub')"
        \\  [ $what != mount ] || umount late; rm -rf $to late/.sk*; k=$((k+1))
        \\done; done
        \\
    ,
        \\nothing: kept
        \\  late/his/3 25
        \\file: error: destination exists: late/1
        \\  late/1 late/his/3 0
        \\folder: error: destination exists: late/2
        \\  late/2/3 late/2/his late/his/3 0
        \\edit: kept
        \\  late/.sketerm-copy-1/3 late/.sketerm-copy-1/his late/his/3 25
        \\link: kept
        \\  late/his/3 25
        \\done
        \\second: error: destination exists: late/5
        \\  late/5/3 late/his/3 0
        \\mount: error: destination exists: late/6
        \\  late/6/3 late/6/his 0
        \\nothing: kept
        \\  late/his/3 25
        \\file: error: nothing was moved: sub may be a part of the source itself, reached another way
        \\  late/8 late/his/3 0
        \\folder: kept
        \\  late/9/his late/his/3 25
        \\edit: kept
        \\  late/10/his late/his/3 25
        \\link: error: destination path is not a directory: late/11/sub
        \\  late/his/3 24
        \\error: destination exists: late/12
        \\second: kept
        \\  late/his/3 25
        \\mount: kept
        \\  late/13/his 25
        \\
    );
}

test "a cut that was killed when its copies were on the disk ends at Retry, also when they are mapped" {
    try expect(other_box ++ broken_off ++ late_disk ++
        \\between='pinned late/$k/*'; for how in '"dst_host":"ssh:box"' '"dst_host":""'; do
        \\  many s/p; broken SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/p late/$k "$cross,$how"; kill $pin; ls -A s; cat late/$k/* | grep -ac '^s/p'; k=$((k+1))
        \\done
        \\
    ,
        \\done
        \\24
        \\done
        \\24
        \\
    );
}

test "a cut leaves the same file that was there before as it is, also when it is mapped" {
    try expect(late_disk ++
        \\mkdir d; mount -t tmpfs none d
        \\for to in d late/0; do
        \\  many s/p; mkdir -p $to
        \\  for i in $(seq 24); do truncate -s 1M s/p/$i; cp --sparse=always s/p/$i $to/$i; chmod 604 $to/$i; touch -d 2001-02-03 $to/$i; done; sync -f $to
        \\  facts() { stat -c '%i %a %Y %b' $to/*; sha256sum $to/*; }; facts > before; pinned $to/*
        \\  job cross_copy s/p $to "$cross"; ls -A s; facts | cmp - before; kill $pin
        \\done
        \\
    , "done\ndone\n");
}

test "a part beside its whole file does not stop a cut for good" {
    try expect(other_box ++ broken_off ++
        \\many s/p; mkdir late; between='echo part > "$(echo late/.sketerm-copy-*)/7.skpart"'
        \\broken SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy s/p late/p "$new,\"dst_host\":\"ssh:box\""; ls -A s late; ls -A late/p | wc -l
        \\
    , "done\nlate:\np\n\ns:\n24\n");
}

test "a copy to a computer that restarts meanwhile says done only if everything is there" {
    try expect(other_box ++
        \\many new; ln -s 1 new/link; mkdir to
        \\for lose in ": > to/new/7" "rm to/new/24" "rm to/new/link" "rm -r to/new" :; do
        \\  rm -rf to/new; held SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy new to/new '"dst_host":"ssh:box","resume":true'
        \\  killbox; eval "$lose"; rm hold; wait; sed "s,$PWD/,," said
        \\done
        \\rm to/new/7; job cross_copy new to/new '"dst_host":"ssh:box","resume":true'; diff -r new to/new && echo whole
        \\
    ,
        \\error: to/new/7 got lost on ssh:box together with the connection
        \\error: to/new/24 got lost on ssh:box together with the connection
        \\error: to/new/link got lost on ssh:box together with the connection
        \\error: to/new/1 got lost on ssh:box together with the connection
        \\done
        \\done
        \\whole
        \\
    );
}

test "a disk that is full says so" {
    try expect(other_box ++ mount_box ++
        \\umount mnt; mount -t tmpfs -o size=1m none box; sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp
        \\head -c 3000000 /dev/urandom > big; head -c 1040000 /dev/urandom > most; mkdir small; for i in 1 2 3 4 5; do head -c 9000 /dev/urandom > small/$i; done
        \\try() { rm -rf box/*; [ -z "${3-}" ] || job copy $3 box/$3 >/dev/null; job cross_copy $1 $2/$1 '"delete_src":true,"resume":true,"no_replace":true' | sed -E 's,[^ ]*/,,g; s/-[0-9a-f]{32}//'; ls -d $1; }
        \\try big mnt; try big box; try small mnt most; job copy big mnt/big; job copy big box/big
        \\
    ,
        \\error: big: no space left at the destination
        \\big
        \\error: write .sketerm-copy-1.skpart on local: no space left on device
        \\big
        \\error: 1: no space left at the destination
        \\small
        \\error: no space left at the destination
        \\error: no space left at the destination
        \\
    );
}

test "Replace on a network mount, which cannot swap two names" {
    try expect(other_box ++ mount_box ++
        \\mkdir new box/old; echo new > new/file; echo old > box/old/file
        \\during() {
        \\  held SKETERM_FSJOB_PRE_SWAP_DELAY_MS copy new mnt/old '"dir_mode":"replace"'
        \\  $1; rm hold; wait; cat said
        \\}
        \\during "touch box/old/added"; ls -A box/old
        \\rm box/old/added; job copy new mnt/old '"dir_mode":"replace"'
        \\ls -A box; cat box/old/file box/.Trash-*/files/old/file
        \\
    ,
        \\error: old was changed during the copy; nothing was replaced
        \\added
        \\file
        \\done
        \\.Trash-0
        \\old
        \\new
        \\old
        \\
    );
}

test "a move onto itself through a network mount moves and deletes nothing" {
    try expect(other_box ++ mount_box ++
        \\move='"src_host":"ssh:box","delete_src":true,"resume":true'
        \\mkdir -p box/tree/sub mnt2/tree; echo one > box/file; echo two > box/tree/sub/file
        \\sshfs box:$PWD/box/tree mnt2/tree -o ssh_command=$PWD/sftp
        \\seen() { find box -exec touch -d @1700000000 {} +; cat $(find mnt mnt2 near -type f) > seen || :; ls -lR mnt mnt2 near > seen || :; } 2>/dev/null
        \\seen; job cross_copy box/file mnt/file "$move"
        \\seen; job cross_copy box/tree mnt/tree "$move"
        \\seen; job cross_copy box/tree mnt2/tree "$move"
        \\mkdir -p near/tree/sub; sshfs box:$PWD/box/tree/sub near/tree/sub -o ssh_command=$PWD/sftp
        \\seen; job cross_copy box/tree near/tree "$move"
        \\umount near/tree/sub; mount --bind box/tree/sub near/tree/sub; job cross_copy box/tree near/tree "$move"
        \\mount -t tmpfs none box/tree/sub; job cross_copy box/tree near/other "$move"; umount box/tree/sub
        \\job cross_copy box/tree mnt/other "$move,\"no_replace\":true"
        \\find box -type f | sort
        \\
    ,
        \\error: nothing was moved: file may be the source itself, reached another way
        \\error: nothing was moved: tree is the source itself, reached another way
        \\error: nothing was moved: tree is the source itself, reached another way
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\error: sub is a disk of its own; copy the folder instead, nothing was moved
        \\done
        \\box/file
        \\box/other/sub/file
        \\
    );
}

test "a folder moved into one that holds a part of it, mounted there, deletes nothing" {
    try expect(
        \\mkdir -p s/p/sub/p s/p/in d/p/sub; echo x > s/p/x; echo x > s/p/sub/p/x; echo y > s/p/sub/y; echo y > s/p/in/y
        \\onto() {
        \\  mount --bind $1 $2
        \\  job cross_copy s/p d/p '"resume":true,"delete_src":true' | sed "s,$PWD/,,"
        \\  umount $2; echo $(cd s/p && find . -type f | sort) $(ls -A s d | grep sketerm)
        \\}
        \\onto s/p/sub d/p/sub
        \\onto s/p/in d/p/sub
        \\onto s d/p/sub
        \\touch d/p/x; onto s/p/x d/p/x
        \\ln s/p/x twin; onto s/p/x d/p/x
        \\grep -o '"text":"x was not moved' jobs/1.json # for whoever asks when the daemon is gone
        \\# Other names of the source's files are no part of it, on the same disk or another mount of it.
        \\cp -al s/p s/links; ln s/links/x s/links/z; mkdir -p l l2/links; cp -al s/links l; mount --bind l l2
        \\job cross_copy s/links l2/links '"resume":true,"delete_src":true'; umount l2; ls -A s; stat -c '%h %n' l/links/x l/links/z
        \\# A folder of its own name in the source, and another disk in the target.
        \\mkdir -p n/s/p/cache/p n/d/p/cache; echo c > n/s/p/cache/p/c; mount -t tmpfs none n/d/p/cache
        \\job cross_copy n/s/p n/d/p '"resume":true,"delete_src":true'; cat n/d/p/cache/p/c; umount n/d/p/cache
        \\mkdir disk; mount -t tmpfs none disk; ln -s disk to-disk; job cross_copy to-disk disk/to-disk '"delete_src":true'; readlink disk/to-disk
        \\# A folder that the target lacks says nothing about one whose name begins with the same letter.
        \\mkdir -p a/s/p/i a/s/p/in a/s/p/w a/d/p/in; for f in i in w; do echo $f > a/s/p/$f/f; done; mount --bind a/s/p/w a/d/p/in
        \\job cross_copy a/s/p a/d/p '"resume":true,"delete_src":true'; umount a/d/p/in; cat a/s/p/i/f a/s/p/in/f a/s/p/w/f; ls a/d/p
        \\mkdir -p d/p/in; onto d/p/in d/p/in 2>/dev/null
        \\cat d/p/x d/p/sub/p/x d/p/sub/y d/p/in/y
        \\
    ,
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\./in/y ./sub/p/x ./sub/y ./x
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\./in/y ./sub/p/x ./sub/y ./x
        \\error: nothing was moved: sub/p is a part of the source itself, reached another way
        \\./in/y ./sub/p/x ./sub/y ./x
        \\done, but x was not moved: it may be the same file as the one there
        \\./x
        \\done, but x was not moved: it may be the same file as the one there
        \\./x
        \\"text":"x was not moved
        \\done
        \\p
        \\4 l/links/x
        \\4 l/links/z
        \\done
        \\c
        \\done
        \\disk
        \\error: nothing was moved: in is a part of the source itself, reached another way
        \\i
        \\in
        \\w
        \\in
        \\done
        \\
        \\x
        \\x
        \\y
        \\y
        \\
    );
}

test "a cut merged on one disk moves names and copies nothing" {
    try expect(
        \\mkdir -p s/p/new/deep s/p/both d/p/both; cd s/p; echo n > new/deep/n; echo b > both/b; ln both/b both/twin; ln -s n both/l
        \\echo same > both/same; echo new > both/other; mkfifo new/pipe; ln both/b ../../d/p/both/twin; cd ../..
        \\cd d/p/both; echo same > same; echo old > other; echo mine > mine; ln -s o l; chmod 750 .; cd ../../..
        \\of() { (cd $1/p && stat -c '%i %n' new new/deep/n both/b both/other both/twin); }
        \\cut() { job cross_copy s/$1 d/$1 '"resume":true,"delete_src":true'; }
        \\before=$(of s); kept=$(stat -c %i d/p/both/same); cut p; ls s
        \\[ "$before" = "$(of d)" ] && [ $kept = $(stat -c %i d/p/both/same) ] && echo moved
        \\cd d/p; ls -R; cat both/other both/same both/mine; readlink both/l; stat -c '%a %n' both; stat -c '%h %n' both/twin; cd ../..
        \\# A file in the place of a folder is seen before anything moves.
        \\mkdir -p s/q/z d/q; touch s/q/a s/q/z/a d/q/z; cut q; echo $(ls s/q) - $(ls d/q)
        \\# What is on another disk is copied, the rest is not.
        \\mkdir -p s/r/far s/r/x d/r/far; touch s/r/far/a s/r/x/a; mount -t tmpfs none d/r/far; cut r; echo $(ls -A s) - $(ls -A d/r/*)
        \\# Killed after the last step.
        \\job cross_copy s/r d/r '"resume":true,"delete_src":true,"phase":"deleting","source_kind":"dir","source_dev":1,"source_ino":2'
        \\mkdir flat; mount -t tmpfs -o casefold none flat 2>/dev/null || exit 0
        \\cd flat; mkdir -p s/p d; echo one > s/p/Name; echo two > s/p/name; mkdir d/p; chattr +F d/p; echo old > d/p/NAME
        \\cut p | sed 's/.* \(are the same\)/\1/'; cat d/p/name s/p/[Nn]ame | sort
        \\
    ,
        \\done
        \\moved
        \\.:
        \\both
        \\new
        \\
        \\./both:
        \\b
        \\l
        \\mine
        \\other
        \\same
        \\twin
        \\
        \\./new:
        \\deep
        \\pipe
        \\
        \\./new/deep:
        \\n
        \\new
        \\same
        \\mine
        \\n
        \\750 both
        \\2 both/twin
        \\error: z is a folder on one side only, nothing was moved
        \\a z - z
        \\done
        \\q - d/r/far: a d/r/x: a
        \\done
        \\are the same name on that disk, nothing more was moved
        \\one
        \\two
        \\
    );
}

test "a cut into a network mount whose server shows parts of the source there deletes nothing" {
    try expect(other_box ++ mount_box ++
        \\mkdir -p box/s/p/e box/d/p/e links; echo g > box/s/p/e/g; echo h > box/s/p/h
        \\cut() { job cross_copy $1/s/p $2/d/p '"delete_src":true,"resume":true' | sed "s,$PWD/,,"; echo $(cd box/s/p && find . -type f | sort); }
        \\mount --bind box/s/p/e box/d/p/e; cut box mnt; cut mnt box; umount box/d/p/e
        \\linked() { sshfs box:$PWD/box links -o ssh_command=$PWD/sftp,follow_symlinks; cut box links; umount links; }
        \\rm -r box/d/p/e; ln -s ../../s/p/e box/d/p/e; linked
        \\rm box/d/p/*; ln -s ../../s/p/h box/d/p/h; linked; mkdir box/s/p/e; echo g > box/s/p/e/g
        \\rm -r box/d/p; mkdir box/d/p; mount --bind box/s/p box/d/p; cut box mnt; cut mnt box; umount box/d/p
        \\mkdir box/d/p/e; cp box/s/p/e/g box/d/p/e; touch -d @1700000000 box/d/p/e/g; job cross_copy box/s/p mnt/d/p '"delete_src":true,"resume":true'
        \\cat box/d/p/e/g box/d/p/h; stat -c %Y box/d/p/e/g; ls -A box/s box/d/p
        \\
    ,
        \\error: nothing was moved: e is a part of the source itself, reached another way
        \\./e/g ./h
        \\error: nothing was moved: e is a part of the source itself, reached another way
        \\./e/g ./h
        \\error: nothing was moved: e is a part of the source itself, reached another way
        \\./e/g ./h
        \\done, but h was not moved: it may be the same file as the one there
        \\./h
        \\error: nothing was moved: p is the source itself, reached another way
        \\./e/g ./h
        \\error: nothing was moved: p is the source itself, reached another way
        \\./e/g ./h
        \\done
        \\g
        \\h
        \\1700000000
        \\box/d/p:
        \\e
        \\h
        \\
        \\box/s:
        \\
    );
}

test "a cut into a network mount knows a file there that is the source file" {
    try expect(other_box ++ mount_box ++
        \\mkdir -p box/s/p box/d/p; echo same > box/s/p/f; echo g > box/s/p/g; echo one > box/s/one; touch box/d/p/f box/d/one
        \\mount --bind box/s/p/f box/d/p/f; mount --bind box/s/one box/d/one; touch -d @1700000000.5 box/s/p/f box/s/one
        \\cut() { job cross_copy $1/s/$3 $2/d/$3 '"delete_src":true,"resume":true' | sed "s,$PWD/,,"; echo $(cd box/s && cat p/f p/g one 2>/dev/null); }
        \\mkdir mnt2; sshfs box:$PWD/box mnt2 -o ssh_command=$PWD/sftp
        \\cut box mnt p; cut mnt box p; cut mnt mnt2 p; cut box mnt one; cut mnt box one
        \\stat -c %.1Y box/s/p/f box/s/one # which such a mount cuts to whole seconds
        \\umount box/d/p/f box/d/one mnt2
        \\# Of a file with two names one may go. The rename of a folder onto one that is
        \\# there fails on such a mount without a reason.
        \\mkdir box/s/q box/d/q; echo q > box/s/q/f; ln box/s/q/f box/d/q/f; ln box/s/q/f third; cut box mnt q; stat -c %h box/d/q/f third
        \\mkdir box/s/r box/d/r; echo r > box/s/r/f; cut mnt mnt r; cat box/d/r/f
        \\# The same text in a file of its own is a copy.
        \\echo same > box/d/p/f; echo one > box/d/one; cut box mnt p; cut mnt box one; cat box/d/p/* box/d/one
        \\
    ,
        \\done, but f was not moved: it may be the same file as the one there
        \\same one
        \\done, but f was not moved: it may be the same file as the one there
        \\same one
        \\done, but f was not moved: it may be the same file as the one there
        \\same one
        \\error: nothing was moved: one may be the source itself, reached another way
        \\same one
        \\error: nothing was moved: one may be the source itself, reached another way
        \\same one
        \\1700000000.5
        \\1700000000.5
        \\done
        \\same one
        \\2
        \\2
        \\done
        \\same one
        \\r
        \\done
        \\one
        \\done
        \\
        \\same
        \\g
        \\one
        \\
    );
}

test "a cut leaves a file whose copy may be that file, also where no numbers can tell" {
    try expect(other_box ++ mount_box ++
        \\inject=fstatfs:poke_exit=@arg2=444d000000000000
        \\command -v python3 >/dev/null && strace -qq -o log -e inject=$inject true 2>/dev/null || { echo skip; exit; }
        \\bound() { mkdir -p $1/p $2/p; echo $1 > $1/p/f; touch $2/p/f; mount --bind $1/p/f $2/p/f; }
        \\cut() { job cross_copy $2 $3 "\"delete_src\":true,\"resume\":true$4" | sed "s,$PWD/,,"; cat box/$1/p/f 2>/dev/null || echo gone; }
        \\# What is mounted on the other computer is not known here.
        \\bound box/a box/b; cut a box/a/p mnt/b/p ',"dst_host":"ssh:box"'; cut a mnt/a/p box/b/p ',"src_host":"ssh:box"'
        \\umount box/b/p/f; cp box/a/p/f box/b/p/f; cut a box/a/p mnt/b/p ',"dst_host":"ssh:box"'; cat box/b/p/f
        \\# FAT has one time for the text and for the last change.
        \\mkdir box/s; python3 latefs.py box/s $PWD/bad fat; bound box/s box/d
        \\printf '#!/bin/sh\nexec strace -f -qq -o /dev/null -P %s -e trace=fstatfs -e inject=%s "%s" "$@"\n' $PWD/box/s/p/f "$inject" "$mux" > poked
        \\chmod +x poked; mux=$PWD/poked; cut s box/s/p mnt/d/p ""
        \\
    ,
        \\done, but f was not moved: it may be the same file as the one there
        \\box/a
        \\done, but f was not moved: it may be the same file as the one there
        \\box/a
        \\done
        \\gone
        \\box/a
        \\done, but f was not moved: it may be the same file as the one there
        \\box/s
        \\
    );
}

test "a cut into an overlay over the source leaves a copy there" {
    try expect(
        \\mkdir -p s/p/e d/p/e up work; echo f > s/p/e/f; many s/p/e
        \\mount -t tmpfs none up; mkdir up/up up/work
        \\mount -t overlay -o lowerdir=s/p/e,upperdir=up/up,workdir=up/work,userxattr none d/p/e 2>/dev/null || { echo skip; exit; }
        \\job cross_copy s/p d/p '"delete_src":true,"resume":true'; ls s; cat up/up/f; cat up/up/* | wc -l
        \\
    ,
        \\done
        \\f
        \\25
        \\
    );
}

test "a cut of a folder into the one it is in replaces nothing before it is refused" {
    try expect(
        \\mkdir -p t/p/p; echo new > t/p/k; echo old > t/k; job cross_copy t/p t '"delete_src":true,"resume":true'; cat t/k t/p/k
        \\
    ,
        \\error: nothing was moved: p is a part of the source itself, reached another way
        \\old
        \\new
        \\
    );
}

/// broken VARIABLE JOB...: kill a job where the variable holds it, then start it again from its record, as Retry does.
const broken_off =
    \\move='"delete_src":true,"resume":true'; new="$move,\"no_replace\":true"
    \\killjob() { for p in /proc/[0-9]*; do ! grep -qs -- --job $p/cmdline || kill -9 ${p#/proc/}; done; }
    \\again() { job "$1" "$2" "$3" "$4$(grep -oE '"(phase|done|destination_stage|source_(quarantine|fingerprint|kind|dev|ino))":[^,}]*' jobs/1.json | sed 's/^/,/' | tr -d '\n')"; }
    \\broken() { rm -rf jobs; held "$@"; killjob; rm hold; wait; shift; eval "$between"; again "$@" | sed "s,$PWD/,,g"; }
    \\between=
    \\
;

test "a cut between network mounts that was killed can go on, wherever that was" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\mkdir box2 mnt2; sshfs box:$PWD/box2 mnt2 -o ssh_command=$PWD/sftp
        \\# What a look for the source leaves when it is killed goes too.
        \\between='find box2 -type f -name "p*" -printf "%i\n" > were; [ $k = 4 ] || [ ! -d mnt2/$k ] || mkdir mnt2/$k/.sketerm-look-1-x; [ "$how" = "$move" ] || : > mnt2/.sketerm-look-1-y'; k=0
        \\for how in "$new" "$move"; do for at in PRE_SYNC PRE_INSTALL POST_INSTALL QUARANTINE; do
        \\  [ "$how" = "$new" ] || case $at in *INSTALL) continue; esac
        \\  k=$((k+1)); mkdir box/$k; for i in $(seq 24); do echo $i > box/$k/p$i; done
        \\  echo $at: $(broken SKETERM_FSJOB_${at}_DELAY_MS cross_copy mnt/$k mnt2/$k "$how")
        \\  echo $(ls -A box2/$k | wc -l) there, $(ls -A box | wc -l) left, $(find box2/$k -type f -printf "%i\n" | grep -cxFf were) kept
        \\done; done; ls -A box2 | grep sk
        \\
    ,
        \\PRE_SYNC: done
        \\24 there, 0 left, 24 kept
        \\PRE_INSTALL: done
        \\24 there, 0 left, 24 kept
        \\POST_INSTALL: done
        \\24 there, 0 left, 24 kept
        \\QUARANTINE: done
        \\24 there, 0 left, 24 kept
        \\PRE_SYNC: done
        \\24 there, 0 left, 24 kept
        \\QUARANTINE: done
        \\24 there, 0 left, 24 kept
        \\
    );
}

test "a cut to a mount that refuses to set times can go on, and onto the same text" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\printf '#!/bin/sh\nexec %s -P setstat,fsetstat\n' "$sftp" > stubborn; chmod +x stubborn
        \\mkdir -m 700 far there; sshfs box:$PWD/far there -o ssh_command=$PWD/stubborn,follow_symlinks
        \\gone() { [ -e $1 ] || echo $1 moved; }
        \\many p; broken SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy p there/p "$new"; gone p; cat far/p/* | wc -l
        \\many q; broken SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy q there/q "$move"; gone q; cat far/q/* | wc -l
        \\many q; echo one > one; echo one > far/one; job cross_copy q there/q "$move"; job cross_copy one there/one "$move"
        \\gone q; gone one; cat far/one far/q/* | wc -l
        \\# A folder there that is the source, and files that are its file or lead to it.
        \\mkdir -p far/s/p far/d/p far/d/q far/d/r; echo f > far/s/p/f; touch -d @1700000000.5 far/s/p/f; touch far/d/q/f
        \\mount --bind far/s/p far/d/p; mount --bind far/s/p/f far/d/q/f; ln -s ../../s/p/f far/d/r/f
        \\for to in p q r; do job cross_copy far/s/p there/d/$to "$move" | sed "s,$PWD/,,"; [ $to = r ] || { cat far/s/p/f; stat -c %.1Y far/s/p/f; ls -A far/s/p; }; done
        \\gone far/s/p; cat far/d/r/f
        \\
    ,
        \\done
        \\p moved
        \\24
        \\done
        \\q moved
        \\24
        \\done
        \\done
        \\q moved
        \\one moved
        \\25
        \\error: nothing was moved: p is the source itself, reached another way
        \\f
        \\1700000000.5
        \\f
        \\done, but f was not moved: it may be the same file as the one there
        \\f
        \\1700000000.5
        \\f
        \\done, but f was not moved: it may be the same file as the one there
        \\f
        \\
    );
}

test "a cut into a network mount leaves what is the same there as it is" {
    try expect(other_box ++ mount_box ++
        \\command -v setfattr >/dev/null || { echo skip; exit; }
        \\cut() { job cross_copy $1 $2 '"delete_src":true,"resume":true'; }
        \\is() { stat -c '%a %Y %h %i' $1/a $1/b; getfattr --only-values -n user.note $1/a; echo; stat -c %Y $1; }
        \\mkdir -p s/p box/d/p; for f in a b c; do echo same > s/p/$f; echo same > box/d/p/$f; done; echo new > s/p/new; echo old > box/d/p/c
        \\setfattr -n user.note -v mine box/d/p/a 2>/dev/null || { echo skip; exit; }
        \\ln box/d/p/a twin; chmod 640 box/d/p/a; touch -d @1577836800.25 box/d/p/a box/d/p/b; is box/d/p | head -3 > before
        \\cut s/p mnt/d/p; is box/d/p | head -3 | diff before - && echo as it was; ls -A s; cat box/d/p/c box/d/p/new; ls -A box/d/p
        \\# A server that sets no times and replaces no file by a rename.
        \\printf '#!/bin/sh\nexec %s -P setstat,fsetstat,posix-rename\n' "$sftp" > poor; chmod +x poor
        \\mkdir -m 700 far there; sshfs box:$PWD/far there -o ssh_command=$PWD/poor
        \\mkdir -p far/p; many q; for f in 1 2 3; do cp q/$f far/p; done; mv q p; cut p there/p; cat far/p/* | wc -l; ls -d p 2>/dev/null || :
        \\# A folder that takes nothing: what is in it stays on both sides, and the rest goes.
        \\mkdir -p s/r/ro box/d/r/ro; echo x > s/r/ro/x; echo x > box/d/r/ro/x; echo y > s/r/y; echo y > box/d/r/y
        \\mount --bind box/d/r/ro box/d/r/ro; mount -o remount,ro,bind box/d/r/ro; cut s/r mnt/d/r; find s -type f; find box/d/r | sort; ls -A s
        \\
    ,
        \\done
        \\as it was
        \\same
        \\new
        \\a
        \\b
        \\c
        \\new
        \\done
        \\24
        \\done, but x was not moved: it may be the same file as the one there
        \\s/r/ro/x
        \\box/d/r
        \\box/d/r/ro
        \\box/d/r/ro/x
        \\box/d/r/y
        \\r
        \\
    );
}

test "a file that has another name for a moment gets its own one back" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\new() { rm -rf jobs; mkdir -p s/$1/sub box/d/$1/sub; for f in a sub/b; do echo $f > s/$1/$f; echo $f > box/d/$1/$f; done; echo c > s/$1/c; }
        \\seen() { echo $(cd box/d/$1 && find . -type f | sort | sed 's/skwas-.*/skwas/'), $(ls -A s) $([ ! -d s/$1 ] || (cd s/$1 && find . -type f | sort)); }
        \\new p; between='echo $(cd box/d/p && find . -name "*skwas*" | sed "s/skwas-.*/skwas/")'
        \\broken SKETERM_FSJOB_ASIDE_DELAY_MS cross_copy s/p mnt/d/p "$move"; seen p
        \\echo one > s/one; echo one > box/d/one; broken SKETERM_FSJOB_ASIDE_DELAY_MS cross_copy s/one mnt/d/one "$move"; ls -A s; ls -A box/d; rm box/d/one
        \\# Dropped instead of tried again.
        \\new q; between=': > jobs/1.cancel'; broken SKETERM_FSJOB_ASIDE_DELAY_MS cross_copy s/q mnt/d/q "$move"; seen q; cat box/d/q/a
        \\# Killed between the two names, where a server makes the new one first.
        \\new r; between='h=$(find box/d/r -name "*skwas*"); ln "$h" $(echo "$h" | sed "s,/\.\([^/]*\)\.skwas.*,/\1,")'
        \\broken SKETERM_FSJOB_ASIDE_DELAY_MS cross_copy s/r mnt/d/r "$move"; seen r
        \\# Somebody saves the file at that moment.
        \\new t; held SKETERM_FSJOB_ASIDE_DELAY_MS cross_copy s/t mnt/d/t "$move"
        \\echo saved > box/d/t/.new; mv box/d/t/.new box/d/t/a; rm hold; wait; sed 's/old-[0-9a-f]*/old/' said; ls box/d/t | sed 's/old-.*/old/'; cat box/d/t/a box/d/t/a.old-* s/t/a
        \\# The name of the older one is no hidden one, also of a dotfile.
        \\new u; for d in s box/d; do echo rc > $d/u/.rc; done; held SKETERM_FSJOB_ASIDE_DELAY_MS cross_copy s/u mnt/d/u "$move"
        \\echo saved > box/d/u/.new; mv box/d/u/.new box/d/u/.rc; rm hold; wait; between=; broken SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/u mnt/d/u "$move"; ls -A box/d/u | sed 's/-.*//'
        \\
    ,
        \\./.a.skwas
        \\done
        \\./a ./c ./sub/b,
        \\
        \\done
        \\one
        \\p
        \\canceled
        \\./a ./c ./sub/b, q ./a ./c ./sub/b
        \\a
        \\done
        \\./a ./c ./sub/b, q
        \\done, but a was saved by somebody meanwhile; the older one is now a.old; a was not moved: it or its copy was changed meanwhile
        \\a
        \\a.old
        \\c
        \\sub
        \\saved
        \\a
        \\a
        \\done
        \\.rc
        \\.rc.old
        \\a
        \\c
        \\sub
        \\
    );
}

test "a file gets its name back where a server allows no second name for one" {
    try expect(other_box ++ mount_box ++
        \\command -v strace >/dev/null && strace -qq -o log -e inject=link,linkat:error=EACCES true 2>/dev/null || { echo skip; exit; }
        \\for e in EACCES ENOSPC; do
        \\  printf '#!/bin/sh\nexec strace -f -qq -o /dev/null -e trace=link,linkat -e inject=link,linkat:error=%s %s\n' $e "$sftp" > no$e; chmod +x no$e
        \\  mkdir -m 700 far$e; mkdir there$e; sshfs box:$PWD/far$e there$e -o ssh_command=$PWD/no$e
        \\  mkdir -p s/p far$e/p; for f in a b; do echo $f > s/p/$f; echo $f > far$e/p/$f; done
        \\  job cross_copy s/p there$e/p '"delete_src":true,"resume":true'; ls -A far$e/p s
        \\done
        \\
    ,
        \\done
        \\farEACCES/p:
        \\a
        \\b
        \\
        \\s:
        \\done
        \\farENOSPC/p:
        \\a
        \\b
        \\
        \\s:
        \\
    );
}

test "a cut names what stays in the source and what got lost, also when its helper died after the last step" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\command -v setfattr >/dev/null || { echo skip; exit; }
        \\long=$(printf %0230d 7); mkdir -p s/p box/d/p; for f in $long b c; do echo $f > s/p/$f; done; cp s/p/* box/d/p; echo n > s/p/new
        \\setfattr -n user.note -v x s/p/new 2>/dev/null || { echo skip; exit; }
        \\ln -sf ../../../s/p/b box/d/p/b; ln -sf ../../../s/p/c box/d/p/c; umount mnt; sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp,follow_symlinks
        \\broken SKETERM_FSJOB_DONE_DELAY_MS cross_copy s/p mnt/d/p "$move" | sed 's/00*/0/g'; again cross_copy s/p mnt/d/p "$move" | sed 's/00*/0/g'; ls s/p | wc -l
        \\
    ,
        \\done, but b was not moved: it may be the same file as the one there, and 1 more like it; user.note of new was not kept
        \\done, but b was not moved: it may be the same file as the one there, and 1 more like it; user.note of new was not kept
        \\2
        \\
    );
}

test "a cut that cannot go on after the copy leaves the source its name, or says which one it has" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\hidden() { sed 's/-1-[0-9a-f]*/-1/g'; }
        \\# The server has room for the last file, and for nothing after it.
        \\mkdir s small nas; k=0; for how in "$new" "$move"; do
        \\  k=$((k+1)); mount -t tmpfs -o nr_inodes=90 none small; sshfs box:$PWD/small nas -o ssh_command=$PWD/sftp
        \\  many s/$k; [ "$how" = "$new" ] || { mkdir small/$k; echo s/${k}4 > small/$k/4; }; rm -rf jobs
        \\  held SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/$k nas/$k "$how"; i=0; while touch small/x$i 2>/dev/null; do i=$((i+1)); done
        \\  rm hold; wait; sed "s,write .*/nas/,write ,;s,$PWD/,," said | hidden; echo $(ls s/$k | wc -l) here; rm small/x*; again cross_copy s/$k nas/$k "$how"; ls -A s; cat small/$k/* | wc -l
        \\  umount nas; umount small
        \\done
        \\# The record cannot be saved.
        \\mount -t tmpfs none small; many s/p; rm -rf jobs; mkdir jobs; mount -t tmpfs -o size=8k none jobs
        \\held SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/p small/p "$new"; ls -A s | hidden; cat /dev/zero > jobs/full 2>/dev/null || :; rm hold; wait; ls -A s; umount jobs
        \\# The source may not be deleted.
        \\printf '#!/bin/sh\nexec %s -P remove\n' "$sftp" > kept; chmod +x kept; mkdir -p src far/q; echo f > far/q/f; sshfs box:$PWD/far src -o ssh_command=$PWD/kept
        \\rm -rf jobs; job cross_copy src/q small/q "$new" | sed "s,delete .*/src/,delete src/," | hidden; ls -A far | hidden; umount src; sshfs box:$PWD/far src -o ssh_command=$PWD/sftp; again cross_copy src/q small/q "$new"; ls -A far
        \\
    ,
        \\error: the copy is complete and installed; write .sketerm-look-1 on local: operation not permitted
        \\24 here
        \\done
        \\24
        \\error: the copy is complete and installed; write 2/.sketerm-look-1 on local: operation not permitted
        \\24 here
        \\done
        \\24
        \\.sketerm-move-1
        \\p
        \\error: the copy is complete and installed; delete src/.sketerm-move-1/f on local: permission denied; the source is called .sketerm-move-1 until this is tried again
        \\.sketerm-move-1
        \\done
        \\
    );
}

test "a cut that failed does not go on by itself when the daemon starts again" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\mkdir -p run/sketerm/fsjobs to src far; mount -t tmpfs none to
        \\restarted() { # with the record of the job, as if a daemon had started it
        \\  kill -9 $(basename run/sketerm/mux-daemons/*.json .json); rm run/sketerm/mux-daemons/*; cp jobs/1.json run/sketerm/fsjobs/
        \\  ($mux --proxy </dev/null >/dev/null 2>&1 &); until ls run/sketerm/mux-daemons/*.json >/dev/null 2>&1; do sleep .01; done; sleep .5
        \\}
        \\# The disk of the copy was away for a while.
        \\many s/p; held SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/p to/p "$new"; mv to/p to/q; rm hold; wait; sed "s,$PWD/,," said; mv to/q to/p
        \\restarted; echo $(ls -A s) $(ls s/p | wc -l); again cross_copy s/p to/p "$new"; ls -A s; ls to/p | wc -l
        \\# The source may not be deleted, and still has its hidden name.
        \\printf '#!/bin/sh\nexec %s -P remove\n' "$sftp" > kept; chmod +x kept; many far/q; sshfs box:$PWD/far src -o ssh_command=$PWD/kept
        \\rm -rf jobs; job cross_copy src/q to/q "$new" | sed 's/.*; //;s/-1-[0-9a-f]*/-1/'; umount src; sshfs box:$PWD/far src -o ssh_command=$PWD/sftp
        \\restarted; ls -A far | sed 's/-1-.*//'; ls far/.sk* | wc -l; again cross_copy src/q to/q "$new"; ls -A far
        \\
    ,
        \\error: nothing was moved: to/p does not keep the copy; is it the source under another name?
        \\p 24
        \\done
        \\24
        \\the source is called .sketerm-move-1 until this is tried again
        \\.sketerm-move
        \\24
        \\done
        \\
    );
}

test "a cut into an overlay whose own layer got lost begins again" {
    try expect(broken_off ++
        \\over() { mount -t tmpfs none up; mkdir up/up up/work; mount -t overlay -o lowerdir=low,upperdir=up/up,workdir=up/work,userxattr none d/p/e 2>/dev/null || { echo skip; exit; }; }
        \\mkdir -p s/p/e d/p/e up low; between='umount d/p/e up; over'
        \\for at in PRE_SYNC QUARANTINE ASIDE; do
        \\  many s/p/e; mount --bind s/p/e low; over
        \\  broken SKETERM_FSJOB_${at}_DELAY_MS cross_copy s/p d/p "$move"; cat up/up/* | wc -l; ls -A s d/p/e | grep sk || :
        \\  umount d/p/e up low
        \\done
        \\
    ,
        \\done
        \\24
        \\done
        \\24
        \\done
        \\24
        \\
    );
}

test "a cut into a network mount has its last rename on the server's disk before the source goes" {
    try expect(other_box ++ mount_box ++
        \\command -v strace >/dev/null && strace -qq -o log true 2>/dev/null || { echo skip; exit; }
        \\printf '#!/bin/sh\nexec strace -f -qq -y -e signal=none -e trace=/rename,/link,fsync -o %s/log %s\n' "$PWD" "$sftp" > noted; chmod +x noted
        \\mkdir -m 700 far there; mkdir far/other far/m; sshfs box:$PWD/far there -o ssh_command=$PWD/noted
        \\last() { : > log; job cross_copy "$@"; grep -avE 'link(at)?\(' log | sed -E 's/^[0-9]* *([a-z]*).*/\1/' | tail -${n:-2}; ls -A far/* | grep sk || :; }
        \\echo x > one; last one there/one '"delete_src":true,"resume":true,"no_replace":true'
        \\mkdir -p s/new s/m/sub; echo x > s/new/x; last s/new there/new '"delete_src":true,"resume":true,"no_replace":true'
        \\echo x > s/m/a; echo y > s/m/sub/y; echo x > far/m/a; last s/m there/m '"delete_src":true,"resume":true'; ls s
        \\
    ,
        \\done
        \\rename
        \\fsync
        \\done
        \\rename
        \\fsync
        \\done
        \\rename
        \\fsync
        \\
    );
}

test "a cut that finds the same copy under its final name has it on the disk before the source goes" {
    try expect(traced ++ broken_off ++
        \\(mux=$2; job cross_copy traced twin) # starts the daemon, which has a record of its own then
        \\mkdir d s; mount -t tmpfs none d; mkdir s/p; echo a > s/p/a; echo b > s/p/b
        \\between='rm -r d/.sketerm-copy-*; cp -r s/p d/p; : > log'; broken SKETERM_FSJOB_PRE_INSTALL_DELAY_MS cross_copy s/p d/p "$new"
        \\grep -oE 'fsync\(.*/d/p/[ab]' log | sed 's,.*/,,' | sort -u; ls -A s
        \\
    ,
        \\done
        \\done
        \\a
        \\b
        \\
    );
}

test "a cut that only gives a name puts the new one on the disk before the old one goes" {
    try expect(traced ++
        \\sed -i 's/strace -f/strace -D -f/' traced; job cross_copy traced twin; mkdir a b; echo x > a/f; : > log; job cross_copy a/f b/f '"delete_src":true,"no_replace":true'
        \\grep -oE 'fsync\(.*/[ab]>' log | sed 's,.*/,,'
        \\
    ,
        \\done
        \\done
        \\b>
        \\a>
        \\
    );
}

test "a cut from a network mount that is mounted anew can go on, wherever it was" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\mkdir to; between='umount mnt; echo $(ls -A box | sed "s/-1-.*//"); sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp; ls -l mnt > /dev/null'; k=0
        \\for how in "$new" "$move"; do for at in PRE_SYNC PRE_INSTALL POST_INSTALL QUARANTINE DELETE; do
        \\  [ "$how" = "$new" ] || case $at in *INSTALL) continue; esac
        \\  k=$((k+1)); many box/$k; [ "$how" = "$new" ] || mkdir -p to/$k
        \\  echo $at: $(broken SKETERM_FSJOB_${at}_DELAY_MS cross_copy mnt/$k to/$k "$how") $(cat to/$k/* | wc -l) there, $(ls -A box | wc -l) left
        \\done; done
        \\# The folder there gets the number that the source had before.
        \\umount mnt; sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp; many box/s/p; mkdir -p box/d/p; echo x > box/d/p/x; remember=$between
        \\between='umount mnt; sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp; stat mnt/d/p > /dev/null'
        \\broken SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy mnt/s/p mnt/d/p "$move"; ls box/s; cat box/d/p/* | wc -l; rm -r box/[sd]; between=$remember
        \\# Dropped: the source is under its own name again.
        \\many box/x; between="$between; : > jobs/1.cancel"; broken SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy mnt/x to/x "$new"; ls -A box
        \\
    ,
        \\PRE_SYNC: 1 done 24 there, 0 left
        \\PRE_INSTALL: 2 done 24 there, 0 left
        \\POST_INSTALL: 3 done 24 there, 0 left
        \\QUARANTINE: .sketerm-move done 24 there, 0 left
        \\DELETE: .sketerm-move done 24 there, 0 left
        \\PRE_SYNC: 6 done 24 there, 0 left
        \\QUARANTINE: .sketerm-move done 24 there, 0 left
        \\DELETE: .sketerm-move done 24 there, 0 left
        \\done
        \\25
        \\.sketerm-move
        \\canceled
        \\x
        \\
    );
}

test "a cut within a network mount that was killed just after its rename replaces nothing" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\undone() { sed -i 's/"phase":"source_deleted"/"phase":"rename_planned"/;s/"state":"done"/"state":"running"/' jobs/1.json; }
        \\old='touch -d 2020-01-01'; k=0
        \\for between in 'echo new > $s' 'echo edited >> $d; echo new > $s' 'mv $d $s; echo older > $d'; do
        \\  k=$((k+1)); s=box/s$k/f d=box/d$k/f; mkdir box/s$k box/d$k; echo one > $s; $old $s; echo old > $d
        \\  rm -rf jobs; job cross_copy mnt/s$k/f mnt/d$k/f "$move"; undone; eval "$between"; again cross_copy mnt/s$k/f mnt/d$k/f "$move"; echo $(cat $s 2>/dev/null || echo gone) / $(cat $d)
        \\done
        \\rm -rf jobs; mkdir box/s box/d; many box/s/p; $old box/s/p; job cross_copy mnt/s/p mnt/d/p "$move"; undone; mkdir box/s/p; echo new > box/s/p/new; again cross_copy mnt/s/p mnt/d/p "$move"; ls box/s; ls box/d/p | wc -l
        \\
    ,
        \\done
        \\done, but what is in f now was not moved
        \\new / one
        \\done
        \\error: f was changed meanwhile, and may have been moved already; nothing was replaced. To begin anew, dismiss this and cut it again
        \\new / one edited
        \\done
        \\done
        \\gone / one
        \\done
        \\done, but what is in p now was not moved
        \\p
        \\24
        \\
    );
}

test "a cut from a FAT card that was taken out meanwhile can go on" {
    try expect(broken_off ++
        \\inject=fstatfs:poke_exit=@arg2=444d000000000000
        \\strace -qq -o log -e inject=$inject true 2>/dev/null || { echo skip; exit; }
        \\printf '#!/bin/sh\nexec strace -f -qq -o /dev/null -e trace=fstatfs -e inject=%s "%s" "$@"\n' "$inject" "$mux" > poked; chmod +x poked
        \\job cross_copy poked twin # starts the daemon, which is not told
        \\mkdir card to again; for m in $mux $PWD/poked; do mux=$m
        \\rm -rf jobs to/*; mount -t tmpfs none card; many card/p; held SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy card/p to/p "$new"; mv to/p to/q; rm hold; wait; cat said | sed "s,$PWD/,,"; ls -A card; mv to/q to/p
        \\mount -t tmpfs none again; mkdir again/0 again/1 again/2; cp -a card/p again; rmdir again/[0-2]; mount --bind again card; umount again
        \\again cross_copy card/p to/p "$new"; ls -A card; ls to/p | wc -l; done
        \\
    ,
        \\done
        \\error: nothing was moved: to/p does not keep the copy; is it the source under another name?
        \\p
        \\error: p is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again
        \\p
        \\24
        \\error: nothing was moved: to/p does not keep the copy; is it the source under another name?
        \\p
        \\done
        \\24
        \\
    );
}

test "a source that is not there is no proof that it was moved" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\inject=fstatfs:poke_exit=@arg2=444d000000000000 real=$mux
        \\strace -qq -o log -e inject=$inject true 2>/dev/null || { echo skip; exit; }
        \\printf '#!/bin/sh\nexec strace -f -qq -o /dev/null -e trace=fstatfs -e inject=%s "%s" "$@"\n' "$inject" "$mux" > poked; chmod +x poked
        \\job cross_copy poked twin # starts the daemon, which is not told
        \\anew() { umount mnt; sshfs box:$PWD/box mnt -o ssh_command=$PWD/sftp; }
        \\mkdir box/disk box/to off
        \\for in in mnt box; do for at in COUNTED PRE_SYNC; do
        \\  mux=$real; [ $in = mnt ] || mux=$PWD/poked # as if it were on FAT
        \\  rm -rf box/to/p; many box/disk/p; mkdir box/to/p; echo old > box/to/p/old; touch -r box/disk/p box/to/p; anew
        \\  between='mv box/disk/p off; anew'; echo $in $at: $(broken SKETERM_FSJOB_${at}_DELAY_MS cross_copy $in/disk/p $in/to/p "$move"), $(ls off/p | wc -l) left
        \\  mv off/p box/disk; anew; again cross_copy $in/disk/p $in/to/p "$move"; ls -A box/disk; ls box/to/p | wc -l
        \\done; done
        \\# Renamed or not, before the record could say so: another file at the target is no proof.
        \\echo one > box/disk/f; rm -rf jobs; job cross_copy mnt/disk/f mnt/to/f "$move"; sed -i 's/"phase":"source_deleted"/"phase":"rename_planned"/;s/"state":"done"/"state":"running"/' jobs/1.json
        \\cp jobs/1.json saved; again cross_copy mnt/disk/f mnt/to/f "$move"; cp saved jobs/1.json; mv box/to/f off; echo other > box/to/f; anew; again cross_copy mnt/disk/f mnt/to/f "$move" | sed "s,$PWD/,,"
        \\# After a new mount any number may be the one of the source.
        \\rm -rf jobs box/to/p; many box/disk/p; mkdir box/to/p; echo old > box/to/p/old; between='mv box/disk/p off; anew; sed -i "s/\"source_dev\":[0-9]*,\"source_ino\":[0-9]*/\"source_dev\":$(stat -c %d,\"source_ino\":%i mnt/to/p)/" jobs/1.json; : > jobs/1.cancel'
        \\broken SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy mnt/disk/p mnt/to/p "$move"
        \\
    ,
        \\done
        \\mnt COUNTED: error: cannot resolve same-host move source identity: mnt/disk/p, 24 left
        \\done
        \\25
        \\mnt PRE_SYNC: error: cannot resolve same-host move source identity: mnt/disk/p, 24 left
        \\done
        \\25
        \\box COUNTED: error: cannot resolve same-host move source identity: box/disk/p, 24 left
        \\done
        \\25
        \\box PRE_SYNC: error: cannot resolve same-host move source identity: box/disk/p, 24 left
        \\done
        \\25
        \\done
        \\done
        \\error: cannot resolve same-host move source identity: mnt/disk/f
        \\error: source is missing before deletion committed; cancellation remains unresolved
        \\
    );
}

test "a cut to a network mount that broke off takes the version that was saved since" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\mkdir s; echo one > s/f; touch -d 2020-01-01 s/f; echo old > box/f
        \\between='echo new version > s/f'; broken SKETERM_FSJOB_PRE_SYNC_DELAY_MS cross_copy s/f mnt/f "$move"; ls s; cat box/f
        \\
    ,
        \\done
        \\new version
        \\
    );
}

test "a cut whose source vanished while it was deleted says where to look for it" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\mkdir -p box/s to off
        \\# Deleted, and killed before that was written down; or its disk went away on the server, also in the middle of it.
        \\for between in 'rm -r box/s/.sk*' 'mv box/s/.sk* off'; do
        \\  rm -rf to/p off/.sk*; many box/s/p; broken SKETERM_FSJOB_DELETE_DELAY_MS cross_copy mnt/s/p to/p "$new" | sed 's/-1-[0-9a-f]*/-1/'; ls to/p | wc -l; ls -A off | sed 's/-1-.*//'
        \\done
        \\rm -rf jobs; mkdir disk; mount -t tmpfs none disk; many disk/q; held SKETERM_FSJOB_DELETE_DELAY_MS cross_copy disk/q to/q "$new"; mv disk/.sk* disk/away; rm hold; wait; sed 's/-1-[0-9a-f]*/-1/' said; ls to/q | wc -l
        \\
    ,
        \\done, but the source was gone before it was deleted; if its disk went away, look for .sketerm-move-1 on it
        \\24
        \\done, but the source was gone before it was deleted; if its disk went away, look for .sketerm-move-1 on it
        \\24
        \\.sketerm-move
        \\done, but the source was gone before it was deleted; if its disk went away, look for .sketerm-move-1 on it
        \\24
        \\
    );
}

test "a folder that a cut made on a network mount keeps the time of the source" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\mkdir -p s/p/sub box/to/p; echo 1 > s/p/f; echo 2 > s/p/sub/f; touch -d 2020-01-01 s/p/sub s/p
        \\job cross_copy s/p mnt/to/p "$move"; date -r box/to/p/sub +%Y; ls -A box/to/p box/to/p/sub
        \\
    ,
        \\done
        \\2020
        \\box/to/p:
        \\f
        \\sub
        \\
        \\box/to/p/sub:
        \\f
        \\
    );
}

test "a cut whose connection is lost at its last step leaves nothing at the target" {
    try expect(other_box ++ mount_box ++ broken_off ++
        \\command -v python3 >/dev/null || { echo skip; exit; }
        \\# The connection is lost when the file that made the last rename sure is to go.
        \\cat > cut.py <<'PY'
        \\import os,subprocess,sys
        \\p=subprocess.Popen(sys.argv[1:],stdin=subprocess.PIPE)
        \\while True:
        \\    b=os.read(0,65536)
        \\    if not b: break
        \\    if b'"delete"' in b and b'.sketerm-look' in b and not os.path.exists('cut'): open('cut','w'); p.kill(); break
        \\    p.stdin.write(b); p.stdin.flush()
        \\PY
        \\sed -i "s,exec ,exec python3 $PWD/cut.py ," ssh
        \\many s/p; job cross_copy s/p mnt/p "$new,\"dst_host\":\"ssh:box\""; ls cut; ls -A s box box/p | grep sketerm || true
        \\
    ,
        \\done
        \\cut
        \\
    );
}

test "a cut whose connection is lost leaves nothing behind that it looked with" {
    try expect(other_box ++ mount_box ++
        \\command -v python3 >/dev/null || { echo skip; exit; }
        \\# The connection is lost when the folder that it looked with is to go.
        \\cat > cut.py <<'PY'
        \\import os,subprocess,sys
        \\p=subprocess.Popen(sys.argv[1:],stdin=subprocess.PIPE)
        \\while True:
        \\    b=os.read(0,65536)
        \\    if not b: break
        \\    if b'"delete"' in b and b'.sketerm-look' in b and not os.path.exists('cut'): open('cut','w'); p.kill(); break
        \\    p.stdin.write(b); p.stdin.flush()
        \\PY
        \\sed -i "s,exec ,exec python3 $PWD/cut.py ," ssh
        \\mkdir box/p; many box/p; cp -r box/p box/q; ls mnt/p > /dev/null
        \\job cross_copy mnt/p box/q '"delete_src":true,"resume":true,"dst_host":"ssh:box"'; ls cut; ls -A box box/q | grep sketerm || true
        \\
    ,
        \\done
        \\cut
        \\
    );
}

test "a cut from a computer whose old daemon cannot say what a disk is takes no other folder for the source" {
    try expect(other_box ++ broken_off ++
        \\command -v python3 >/dev/null || { echo skip; exit; }
        \\# An old daemon does not say what kind of disk a folder is on.
        \\cat > old.py <<'PY'
        \\import os,subprocess,sys
        \\p=subprocess.Popen(sys.argv[1:],stdout=subprocess.PIPE)
        \\while True:
        \\    b=os.read(p.stdout.fileno(),65536)
        \\    if not b: break
        \\    os.write(1,b.replace(b'fs_settle',b'fs_nettle').replace(b'fs-settle',b'fs-nettle'))
        \\PY
        \\printf '#!/bin/sh\n[ "$1" != -G ] || { echo hostname box; exit; }\nXDG_RUNTIME_DIR=%s XDG_STATE_HOME=%s exec python3 %s %s --proxy\n' "$PWD/away" "$PWD/away" "$PWD/old.py" "$mux" > ssh
        \\mkdir stick to real; mount -t tmpfs none real; mount --bind real stick; from=stick to=to
        \\far="$new,\"src_host\":\"ssh:box\""
        \\for at in COUNTED PRE_SYNC QUARANTINE; do
        \\  rm -rf real/* to/*; mount --bind real stick 2>/dev/null; many real/p
        \\  between='umount stick; umount stick 2>/dev/null; mkdir -p stick/p'
        \\  echo $at: $(broken SKETERM_FSJOB_${at}_DELAY_MS cross_copy stick/p to/p "$far"); ls -A stick; ls -A real | sed "s/-1-.*//"; mount --bind real stick; again cross_copy stick/p to/p "$far"; ls -A stick; cat to/p/* | wc -l
        \\done
        \\
    ,
        \\COUNTED: error: move source was replaced before copy fallback; retained it: stick/p
        \\p
        \\p
        \\done
        \\24
        \\PRE_SYNC: error: move source was replaced before copy fallback; retained it: stick/p
        \\p
        \\p
        \\done
        \\24
        \\QUARANTINE: error: p is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again
        \\p
        \\.sketerm-move
        \\done
        \\24
        \\
    );
}

/// `rounds HOW...` breaks a job off everywhere, starts it again after `$gone`, and once more after `$back`.
const everywhere =
    \\copy='"resume":true'; k=0
    \\rounds() {
    \\  for how in "$@"; do for at in COUNTED PRE_SYNC PRE_INSTALL POST_INSTALL QUARANTINE DELETE; do
    \\    case $how$at in *no_replace*) ;; *INSTALL) continue; esac
    \\    case $how$at in *delete_src*) ;; *QUARANTINE|*DELETE) continue; esac
    \\    k=$((k+1)); many $from/$k; case $how in *no_replace*) ;; *) mkdir $to/$k; echo old > $to/$k/old; esac
    \\    between=$gone; echo "$k $at: $(broken SKETERM_FSJOB_${at}_DELAY_MS cross_copy $from/$k $to/$k "$how"), $(after)"
    \\    eval "$back"; echo "  $(again cross_copy $from/$k $to/$k "$how" | sed "s,$PWD/,,g"), $(find $from -type f | wc -l) left, $(cat $to/$k/* 2>/dev/null | wc -l) there"; rm -rf $from/* $from/.sk*
    \\  done; done
    \\}
    \\
;

test "a job goes on only where its copy is, not in the folder below a disk that is not mounted" {
    try expect(broken_off ++ everywhere ++
        \\mkdir s nas real; mount -t tmpfs none real; mount --bind real nas; from=s to=nas gone='umount nas' back='mount --bind real nas'
        \\after() { echo $(find s/$k | wc -l) here, $(ls -A nas | wc -l) below; }
        \\rounds "$new" "$move" "$copy,\"no_replace\":true"
        \\# An attempt that wrote nothing left nothing to look for.
        \\rm -rf jobs; many s/x; mkdir s/x/sub; mount --bind real s/x/sub; job cross_copy s/x nas/x "$new"; umount s/x/sub; again cross_copy s/x nas/x "$new"; rm -r nas/x
        \\for what in "$new" "$copy,\"no_replace\":true" "$move"; do
        \\  case $what in *no_replace*) ;; *) mkdir nas/x; esac
        \\  rm -rf jobs; many s/x; mount -o remount,ro,bind nas; job cross_copy s/x nas/x "$what" | sed 's/.*: //'; mount -o remount,rw,bind nas
        \\  again cross_copy s/x nas/x "$what"; cat nas/x/* | wc -l; rm -r nas/x
        \\done
        \\# Another folder of that name is below.
        \\rm -rf s real/*; mkdir s; gone='umount nas; mkdir nas/$k; echo mine > nas/$k/mine; echo old > nas/$k/3'; back='rm -r nas/*; mount --bind real nas'
        \\after() { echo $(ls s/$k | wc -l) here, $(cat nas/$k/*); }
        \\rounds "$new" "$move"
        \\
    ,
        \\1 COUNTED: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 24 there
        \\2 PRE_SYNC: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 24 there
        \\3 PRE_INSTALL: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 24 there
        \\4 POST_INSTALL: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 24 there
        \\5 QUARANTINE: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 24 there
        \\6 DELETE: done, but the rest of 6 was not moved: its copy is gone; is its disk mounted?, 25 here, 0 below
        \\  done, but the rest of 6 was not moved: its copy is gone; is its disk mounted?, 24 left, 24 there
        \\7 COUNTED: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 25 there
        \\8 PRE_SYNC: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 25 there
        \\9 QUARANTINE: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 25 here, 0 below
        \\  done, 0 left, 25 there
        \\10 DELETE: done, but the rest of 10 was not moved: its copy is gone; is its disk mounted?, 25 here, 0 below
        \\  done, but the rest of 10 was not moved: its copy is gone; is its disk mounted?, 24 left, 25 there
        \\11 COUNTED: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and copy it again, 25 here, 0 below
        \\  done, 24 left, 24 there
        \\12 PRE_SYNC: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and copy it again, 25 here, 0 below
        \\  done, 24 left, 24 there
        \\13 PRE_INSTALL: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and copy it again, 25 here, 0 below
        \\  done, 24 left, 24 there
        \\14 POST_INSTALL: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and copy it again, 25 here, 0 below
        \\  done, 24 left, 24 there
        \\error: sub is a disk of its own; copy the folder instead, nothing was moved
        \\done
        \\read-only filesystem
        \\done
        \\24
        \\read-only filesystem
        \\done
        \\24
        \\read-only filesystem
        \\done
        \\24
        \\15 COUNTED: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 24 there
        \\16 PRE_SYNC: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 24 there
        \\17 PRE_INSTALL: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 24 there
        \\18 POST_INSTALL: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 24 there
        \\19 QUARANTINE: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 24 there
        \\20 DELETE: done, but the rest of 20 was not moved: its copy is gone; is its disk mounted?, 24 here, old mine
        \\  done, but the rest of 20 was not moved: its copy is gone; is its disk mounted?, 24 left, 24 there
        \\21 COUNTED: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 25 there
        \\22 PRE_SYNC: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 25 there
        \\23 QUARANTINE: error: nas is on another disk than before; is its disk mounted? Nothing was deleted. To begin anew, dismiss this and cut it again, 24 here, old mine
        \\  done, 0 left, 25 there
        \\24 DELETE: done, but the rest of 24 was not moved: its copy is gone; is its disk mounted?, 24 here, old mine
        \\  done, but the rest of 24 was not moved: its copy is gone; is its disk mounted?, 24 left, 25 there
        \\
    );
}

test "a job goes on only with its own source, not with what is below a disk that is not mounted" {
    try expect(broken_off ++ everywhere ++
        \\mkdir stick to real; mount -t tmpfs none real; mount --bind real stick; from=stick to=to gone='umount stick' back='mount --bind real stick'
        \\after() { echo $(ls -A stick | wc -l) below; }
        \\rounds "$new" "$move"
        \\rm -rf real/* to/*; gone='umount stick; mkdir stick/$k; echo mine > stick/$k/mine; echo $k > stick/$k/3'; back='rm -r stick/*; mount --bind real stick'
        \\after() { echo $(cat stick/$k/*) below; }
        \\rounds "$new" "$move" "$copy,\"no_replace\":true"
        \\
    ,
        \\1 COUNTED: error: cannot resolve same-host move source identity: stick/1, 0 below
        \\  done, 0 left, 24 there
        \\2 PRE_SYNC: error: cannot resolve same-host move source identity: stick/2, 0 below
        \\  done, 0 left, 24 there
        \\3 PRE_INSTALL: error: stat stick/3 on local: NOENT, 0 below
        \\  done, 0 left, 24 there
        \\4 POST_INSTALL: error: stat stick/4 on local: NOENT, 0 below
        \\  done, 0 left, 24 there
        \\5 QUARANTINE: error: the copy is complete and installed; stat stick/5 on local: NOENT, 0 below
        \\  done, 0 left, 24 there
        \\6 DELETE: error: what is left of 6 is not there; is its disk mounted? If it is, all of it was moved: dismiss this, 0 below
        \\  done, 0 left, 24 there
        \\7 COUNTED: error: cannot resolve same-host move source identity: stick/7, 0 below
        \\  done, 0 left, 25 there
        \\8 PRE_SYNC: error: cannot resolve same-host move source identity: stick/8, 0 below
        \\  done, 0 left, 25 there
        \\9 QUARANTINE: error: the copy is complete and installed; stat stick/9 on local: NOENT, 0 below
        \\  done, 0 left, 25 there
        \\10 DELETE: error: what is left of 10 is not there; is its disk mounted? If it is, all of it was moved: dismiss this, 0 below
        \\  done, 0 left, 25 there
        \\11 COUNTED: error: same-host move source was replaced; retained it: stick/11, 11 mine below
        \\  done, 0 left, 24 there
        \\12 PRE_SYNC: error: same-host move source was replaced; retained it: stick/12, 12 mine below
        \\  done, 0 left, 24 there
        \\13 PRE_INSTALL: error: move source was replaced before copy fallback; retained it: stick/13, 13 mine below
        \\  done, 0 left, 24 there
        \\14 POST_INSTALL: error: destination exists: to/14, 14 mine below
        \\  done, 0 left, 24 there
        \\15 QUARANTINE: error: 15 is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again, 15 mine below
        \\  done, 0 left, 24 there
        \\16 DELETE: error: what is left of 16 is not there; is its disk mounted? If it is, all of it was moved: dismiss this, 16 mine below
        \\  done, 0 left, 24 there
        \\17 COUNTED: error: same-host move source was replaced; retained it: stick/17, 17 mine below
        \\  done, 0 left, 25 there
        \\18 PRE_SYNC: error: same-host move source was replaced; retained it: stick/18, 18 mine below
        \\  done, 0 left, 25 there
        \\19 QUARANTINE: error: 19 is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again, 19 mine below
        \\  done, 0 left, 25 there
        \\20 DELETE: error: what is left of 20 is not there; is its disk mounted? If it is, all of it was moved: dismiss this, 20 mine below
        \\  done, 0 left, 25 there
        \\21 COUNTED: error: 21 is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again, 21 mine below
        \\  done, 24 left, 24 there
        \\22 PRE_SYNC: error: 22 is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again, 22 mine below
        \\  done, 24 left, 24 there
        \\23 PRE_INSTALL: error: 23 is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again, 23 mine below
        \\  done, 24 left, 24 there
        \\24 POST_INSTALL: error: destination exists: to/24, 24 mine below
        \\  done, 24 left, 24 there
        \\
    );
}

test "a cut whose source or copy was changed after the copy leaves both as they are" {
    try expect(broken_off ++
        \\mkdir s to; mount -t tmpfs none to; named="mv s/.sketerm-move-* s/p;"
        \\for how in "$new" "$move"; do for aside in "$named" ""; do
        \\  try() { rm -rf s/* to/*; many s/p; [ "$how" = "$new" ] || mkdir to/p; between="$aside cd s/*p* 2>/dev/null || cd s/.sk*; $1; cd ../.."; broken SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/p to/p "$how"; }
        \\  try "echo more >> 3; rm 4; echo saved > 5~; mv 5~ 5"; echo $(find s -type f | sort); cat s/p/* to/p/3 to/p/* | wc -l
        \\  try "echo mine > ../../to/p/3; touch -d @1 ../../to/p/3"; echo $(find s -type f); cat to/p/3
        \\done; done
        \\# What is on one side only stops it, and everything has its name back.
        \\for what in "echo x > new" "rm ../../to/p/4" "rm -r ../../to/p; mkdir ../../to/p; echo old > ../../to/p/3"; do try "$what" | sed 's/;.*//'; ls -A s; cat s/p/* | wc -l; cat to/p/* | wc -l; done
        \\# Too late to begin again: what differs gets its name back.
        \\try() { rm -rf s/* to/*; many s/p; between="cd s/.sk*; $1; cd ../.."; broken SKETERM_FSJOB_DELETE_DELAY_MS cross_copy s/p to/p "$how"; echo $(cd s && find . -type f | sort); }
        \\how=$new; try "echo more >> 3; echo x > new; rm ../../to/p/7"; try "rm -r ../../to/p" | tail -1 | wc -w
        \\
    ,
        \\done, but 3 was not moved: it or its copy was changed meanwhile, and 1 more like it
        \\s/p/3 s/p/5
        \\28
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s/p/3
        \\mine
        \\done, but 3 was not moved: it or its copy was changed meanwhile, and 1 more like it
        \\s/p/3 s/p/5
        \\28
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s/p/3
        \\mine
        \\done, but 3 was not moved: it or its copy was changed meanwhile, and 1 more like it
        \\s/p/3 s/p/5
        \\28
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s/p/3
        \\mine
        \\done, but 3 was not moved: it or its copy was changed meanwhile, and 1 more like it
        \\s/p/3 s/p/5
        \\28
        \\done, but 3 was not moved: it or its copy was changed meanwhile
        \\s/p/3
        \\mine
        \\error: to/p/new is missing
        \\p
        \\25
        \\24
        \\error: to/p/4 is missing
        \\p
        \\24
        \\23
        \\error: to/p/1 is missing
        \\p
        \\24
        \\1
        \\done, but new was not moved: it or its copy was changed meanwhile, and 2 more like it
        \\./p/3 ./p/7 ./p/new
        \\24
        \\
    );
}

test "a cut into a folder where the source is mounted deeper down changes nothing" {
    try expect(other_box ++ mount_box ++
        \\mkdir -p box/s/p/sub/x box/d/p/sub; echo f > box/s/p/f; echo other > box/s/p/sub/f; echo g > box/s/p/sub/x/g; (cd box/s; find . | sort; cat p/f p/sub/f) > before
        \\cut() { job cross_copy $1/s/p $2/d/p '"delete_src":true,"resume":true'; (cd box/s; find . | sort; cat p/f p/sub/f) | diff before - || :; }
        \\mount --bind box/s/p box/d/p/sub; cut box mnt; cut mnt box; umount box/d/p/sub
        \\rmdir box/d/p/sub; ln -s ../../s/p box/d/p/sub; mkdir links; sshfs box:$PWD/box links -o ssh_command=$PWD/sftp,follow_symlinks; cut box links
        \\rm box/d/p/sub; mkdir -p box/d/p/sub/x; mount --bind box/s/p box/d/p/sub/x; cut box mnt
        \\
    ,
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\error: nothing was moved: sub is a part of the source itself, reached another way
        \\error: nothing was moved: sub/x is a part of the source itself, reached another way
        \\
    );
}

test "a cut into a mounted folder whose path has no room for another name moves nothing and leaves nothing" {
    try expect(other_box ++ mount_box ++
        \\at=$PWD/mnt/d/p; long=; while n=$((4070 - ${#at} - ${#long})); [ $n -gt 202 ]; do long=$long/$(printf %0200d 0); done; long=$long/$(printf %0$((n - 1))d 0)
        \\mkdir -p box/s/p$long box/d/p$long; echo f > box/s/p/f; job cross_copy box/s/p mnt/d/p '"delete_src":true,"resume":true' | tr -d 0/
        \\find box -name '.*' | wc -l; cat box/s/p/f; ls -A box/d/p | tr -d 0; rm -r box/s box/d
        \\
    ,
        \\error: nothing was moved:  may be a part of the source itself, reached another way
        \\0
        \\f
        \\
        \\
    );
}

test "a copy stops when its hidden folder is gone, and begins again when that or the source was edited meanwhile" {
    try expect(broken_off ++
        \\mkdir to; mount -t tmpfs none to; stage="rm -r to/.sketerm-copy-*"
        \\for how in "$new" '"resume":true,"no_replace":true'; do
        \\  try() { between=$2; echo $(broken SKETERM_FSJOB_PRE_INSTALL_DELAY_MS cross_copy $1 to/$1 "$how"); ls -A to; }
        \\  many p; try p "$stage" | sed 's/;.*//'; ls -d p; try p 'echo x | tee to/.sketerm-copy-*/7'; cat to/p/* | wc -l; rm -r to/p; ls -d p 2>/dev/null || :
        \\  many p; try p "echo more >> p/3; echo x > p/new; rm p/4"; cat to/p/3 to/p/* | wc -l; rm -r to/p
        \\  # A program that saves a file puts a new one in its place.
        \\  echo one > one; try one "echo two > saved; mv saved one"; cat to/one; rm to/one
        \\  many p; try p "$stage; mkdir to/p; echo mine > to/p/x"; cat to/p/x; ls p | wc -l; rm -r to/p
        \\done
        \\# Begun again, the record says no longer that a copy was whole.
        \\many p; rm -r jobs; held SKETERM_FSJOB_PRE_INSTALL_DELAY_MS cross_copy p to/p "$new"; killjob; rm hold; wait; echo x > p/7
        \\: > hold; (export SKETERM_FSJOB_PRE_SYNC_DELAY_MS=$PWD/hold; again cross_copy p to/p "$new") > said & until [ -s hold ]; do sleep .01; done
        \\killjob; rm hold; wait; $stage; cp -r p to/p; again cross_copy p to/p "$new" | sed "s,$PWD/,,"; ls p | wc -l
        \\
    ,
        \\error: nothing of the copy is in to
        \\p
        \\x done
        \\p
        \\24
        \\done
        \\p
        \\27
        \\done
        \\one
        \\two
        \\error: destination exists: to/p
        \\p
        \\mine
        \\24
        \\error: nothing of the copy is in to
        \\p
        \\x done
        \\p
        \\24
        \\p
        \\done
        \\p
        \\27
        \\done
        \\one
        \\two
        \\error: destination exists: to/p
        \\p
        \\mine
        \\25
        \\error: destination exists: to/p
        \\25
        \\
    );
}

test "a cut that was killed while it looked for its source in the copy can go on" {
    try expect(
        \\killjob() { for p in /proc/[0-9]*; do ! grep -qs -- --job $p/cmdline || kill -9 ${p#/proc/}; done; }
        \\move='"delete_src":true,"resume":true'; mkdir -p s/p/e/p to; mount -t tmpfs none to; mkdir -p to/p/e
        \\echo a > s/p/e/p/a; echo b > s/p/b; cp -p s/p/b to/p/b
        \\held SKETERM_FSJOB_QUARANTINE_DELAY_MS cross_copy s/p to/p "$move"; killjob; rm hold; wait
        \\hidden=$(ls -A s); echo ${hidden%-*}; mkdir to/p/.sketerm-look-1-x to/p/e/.sketerm-look-1-x # as they are during that look
        \\job cross_copy s/p to/p "$move$(grep -oE '"(phase|source_(quarantine|fingerprint|kind|dev|ino))":[^,}]*' jobs/1.json | sed 's/^/,/' | tr -d '\n')"
        \\ls -A s; find to -mindepth 1 | sort
        \\
    ,
        \\.sketerm-move-1
        \\done
        \\to/p
        \\to/p/b
        \\to/p/e
        \\to/p/e/p
        \\to/p/e/p/a
        \\
    );
}

test "a copy whose source disk went away keeps what arrived and goes on when it is back" {
    try expect(
        \\mkdir -p tree/disk usb stick to; mount -t tmpfs none stick; mount -t tmpfs -o size=5m none to
        \\echo one > tree/one; echo two > stick/a; head -c 3000000 /dev/urandom > stick/b
        \\copy() {
        \\  job cross_copy $1 to/$1 "\"no_replace\":true,\"resume\":true$([ ! -e jobs/1.json ] ||
        \\    grep -oE '"(phase|destination_stage|source_(kind|dev|ino))":[^,}]*' jobs/1.json | sed 's/^/,/' | tr -d '\n')"
        \\}
        \\for where in usb tree/disk; do
        \\  from=${where%/disk}
        \\  mount --bind stick $where; head -c 4000000 /dev/zero > to/full
        \\  copy $from | sed 's/:.*//'; find to -name '*.skpart' -printf '%m %f\n'
        \\  umount $where; rm to/full
        \\  copy $from; cat $(find to -name a)
        \\  mount --bind stick $where; copy $from
        \\  cmp stick/b to/$where/b; ls -A to; umount $where
        \\  rm -r to/$from jobs
        \\done
        \\
    ,
        \\error
        \\600 b.skpart
        \\error: usb is not the folder this copy began with; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again
        \\two
        \\done
        \\usb
        \\error
        \\600 b.skpart
        \\error: disk is empty now; is its disk mounted? What has arrived is kept. To copy it as it is now, dismiss this and copy again
        \\two
        \\done
        \\tree
        \\
    );
}

test "a folder moved into another one leaves the rights there and takes hard links and attributes along" {
    try expect(other_box ++
        \\command -v setfattr >/dev/null || { echo skip; exit; }
        \\mkdir -p tree/both tree/new disk plain; mount -t tmpfs none disk; mount -t ramfs none plain
        \\mkdir -p disk/tree/both; chmod 700 disk/tree/both; chmod 750 tree/new
        \\echo text > tree/a; ln tree/a tree/both/b; ln tree/a tree/new/c; echo two > two
        \\setfattr -n user.note -v kept tree/a 2>/dev/null || { echo skip; exit; }
        \\setfattr -n user.note -v kept tree/new; setfattr -n user.note -v lost two
        \\command -v setfacl >/dev/null && setfacl -m u:0:rx tree/a tree/both two || { echo skip; exit; }
        \\echo plain > tree/new/plain; setfacl -d -m u:0:rx tree/new
        \\tags() { setfattr -n user.sketerm.tags -v "$1" $2; }
        \\echo same > tree/same; echo same > disk/tree/same
        \\tags red,blue tree/both; tags Blue,green disk/tree/both; tags one tree/same; tags two disk/tree/same
        \\setfattr -n user.more -v more tree/same; setfattr -n user.note -v new tree/same; setfattr -n user.note -v there disk/tree/same
        \\job cross_copy tree disk/tree '"delete_src":true,"resume":true'
        \\for at in both same; do getfattr --only-values -n user.sketerm.tags disk/tree/$at; echo; done
        \\for of in note more; do getfattr --only-values -n user.$of disk/tree/same; done; echo
        \\getfacl -cp disk/tree/a disk/tree/new disk/tree/new/c disk/tree/new/plain disk/tree/both | grep user:root
        \\cat disk/tree/a disk/tree/both/b disk/tree/new/c; stat -c '%a %n' disk/tree/both disk/tree/new
        \\for at in a new new/c; do getfattr --only-values -n user.note disk/tree/$at; done; echo
        \\job cross_copy two plain/two '"delete_src":true'
        \\ls -A | grep -E 'tree|two|sketerm' || cat plain/two
        \\echo far > far; setfacl -m u:0:rx far; job cross_copy far disk/far '"src_host":"ssh:box","delete_src":true'
        \\
    ,
        \\done, but user.note of same was not kept
        \\Blue,green,red
        \\two,one
        \\theremore
        \\user:root:r-x
        \\default:user:root:r-x
        \\user:root:r-x
        \\text
        \\text
        \\text
        \\700 disk/tree/both
        \\750 disk/tree/new
        \\keptkeptkept
        \\done, but user.note of two was not kept, and 1 more like it
        \\two
        \\done, but the access list of far was not kept
        \\
    );
}

test "a copy gives nobody more rights than its source did" {
    try expect(other_box ++
        \\command -v setfacl >/dev/null || { echo skip; exit; }
        \\mkdir -p to plain mine/in; mount -t ramfs none plain; setfacl -d -m u:0:rwx to 2>/dev/null || { echo skip; exit; }
        \\echo k > mine/key; echo 4 > mine/four; chmod 750 mine mine/in; chmod 640 mine/key; chmod 600 mine/four
        \\setfacl -m u:0:rw,g::- mine/four; cp -a mine mine2; far='"src_host":"ssh:box"'
        \\job copy mine to/a; job copy mine/key to/key; job cross_copy mine to/b "$far"; job copy mine plain/a
        \\job cross_copy mine plain/b "$far"; job cross_copy mine2 plain/c '"delete_src":true'
        \\cd to; stat -c '%a %n' key *; getfacl -cp key a a/* b b/* | grep :root; cd ..
        \\for at in to/a to/b plain/a plain/b plain/c; do echo $(cd $at && stat -c '%a %n' *); done
        \\
    ,
        \\done
        \\done
        \\done
        \\done, but the access list of four was not kept
        \\done
        \\done, but the access list of four was not kept
        \\640 key
        \\750 a
        \\750 b
        \\640 key
        \\user:root:rw-
        \\660 four 750 in 640 key
        \\600 four 750 in 640 key
        \\600 four 750 in 640 key
        \\600 four 750 in 640 key
        \\600 four 750 in 640 key
        \\
    );
}

test "what a copy cannot take along is named, and two names never become one file" {
    try expect(
        \\mkdir -p tree/sub flat disk; mount -t tmpfs none disk
        \\{ mount -t tmpfs -o casefold none flat && mkdir flat/any && chattr +F flat/any; } 2>/dev/null || { echo skip; exit; }
        \\echo one > tree/sub/README; echo two > tree/sub/readme
        \\mkdir -p link dirs/Name dirs/name; echo one > link/Name; ln -s two link/name; echo one > dirs/Name/a; echo two > dirs/name/b
        \\for op in copy cross_copy; do
        \\  for from in tree link dirs; do job $op $from flat/any/$op-$from '"resume":true' | grep -o 'are the same name' || echo $op $from; done
        \\done
        \\mkfifo tree/pipe; ln tree/sub/readme twin
        \\setfattr -n user.note -v kept tree/sub/README; touch -d @1700000000 tree/sub/README tree/sub
        \\job copy tree disk/tree; stat -c '%Y %n' disk/tree/sub disk/tree/sub/README
        \\getfattr --only-values -n user.note disk/tree/sub/README; echo
        \\truncate -s 40M holes; echo end >> holes; setfacl -m u:0:rx holes; job copy holes disk/holes
        \\cmp holes disk/holes; echo $(($(stat -c %b disk/holes) / 1000)) $(getfacl -cp disk/holes | grep user:root)
        \\job cross_copy twin tree/sub/readme '"delete_src":true' | sed 's/.*: //'; ls twin
        \\mkdir -p two/a two/b on/a on/b small; mount -t tmpfs none on/a; mount -t tmpfs none on/b
        \\echo one > two/a/file; echo two > two/b/file; for op in copy cross_copy; do job $op two on '"resume":true'; done
        \\mount -t tmpfs -o size=64k none small; head -c 200000 /dev/zero > tree/sub/big
        \\job copy tree small/tree | sed "s,$PWD/,,"
        \\
    ,
        \\are the same name
        \\are the same name
        \\are the same name
        \\are the same name
        \\are the same name
        \\are the same name
        \\done, but pipe is not a file and was left out
        \\1700000000 disk/tree/sub
        \\1700000000 disk/tree/sub/README
        \\kept
        \\done
        \\0 user:root:r-x
        \\both names are one file already
        \\twin
        \\done
        \\done
        \\error: tree/sub/big: no space left at the destination
        \\
    );
}

test "a daemon with more finished jobs than it may open files goes on" {
    try expect(
        \\mkdir -p run/sketerm/fsjobs a b; echo x > a/f; i=0
        \\while [ $i -lt 1100 ]; do i=$((i+1)); echo '{"version":5,"id":'$i',"op":"cross_copy","state":"done","src":"/a","dst":"/b","client_token":"t'$i'"}' > run/sketerm/fsjobs/$i.json; done
        \\(ulimit -n 1024; $mux --proxy </dev/null >/dev/null 2>&1 &); until ls run/sketerm/mux-daemons/*.json >/dev/null 2>&1; do sleep .01; done
        \\job cross_copy a/f b/f > said & n=0; until [ -s said ] || [ $n = 3000 ]; do n=$((n+1)); sleep .01; done
        \\[ -s said ] && cat said b/f || echo no answer; ls run/sketerm/fsjobs/*/*.json | wc -l; kill -9 $(basename run/sketerm/mux-daemons/*.json .json)
        \\
    ,
        \\done
        \\x
        \\1100
        \\
    );
}
