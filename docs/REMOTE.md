# Remote sessions (sketerm-mux)

Durable shells on a remote host, rendered as native sketerm tabs.
The remote side is one lean binary, `sketerm-mux` (libc only, no
GTK), which owns the PTYs so sessions survive disconnects, GUI
restarts, and suspends. `docs/computers.md` describes the window that
lists all of them, over every computer, and brings them back after a
reboot.

## Automatic deployment

Sketerm automatically deploys its **portable** mux when connecting to a
supported Linux or Apple Silicon macOS host with key or agent authentication.
The local artifacts are SHA-256 hashed, the remote platform (`uname -s:uname
-m`) picks which one applies, and the binary is uploaded atomically under
`$HOME/.cache/sketerm/mux/`. Content-addressed names let old and new binaries
coexist, so an upgrade never overwrites a binary that may still back durable
sessions.

Packages carry the Linux artifact of the package host architecture
(`/usr/lib/sketerm/sketerm-mux-portable`: x86_64 packages an x86_64 one,
aarch64 packages an aarch64 one) plus `sketerm-mux-portable-aarch64-macos`
beside it. The target set is declared once in `src/mux/portable.zig`; each
file is classified by its ELF or Mach-O header, never by its name. Zig's
linker ad-hoc signs the Mach-O, which Apple Silicon requires to run it. An
explicit artifact can be selected with `SKETERM_MUX_PORTABLE` (one file,
header-checked the same way). If no artifact matches, the server platform is
unsupported, neither `sha256sum` nor `shasum` exists, or deployment is
prohibited, Sketerm falls back to `sketerm-mux` on the remote non-interactive
PATH.

Deployment is independent of the remote login shell (fish, csh, anything):
the ssh command is always a single word — `sh` with the script on stdin for
the check, or the staged uploader's bare path for the upload — so no shell
dialect ever parses script text. The binary payload never shares a stream
with script text either (dash buffers stdin scripts), riding a dedicated
connection into an exact-count `head -c`. One check script covers every
artifact (it answers which one matched in its exit status), so several
artifacts cost no extra round trip. Remote requirements are just a POSIX
`sh` (macOS's bash 3.2 included), `head`/`wc`, and `sha256sum` or
`shasum -a 256`.

`SKETERM_SSH` transport wrappers retain their historical argv by default. Set
`SKETERM_MUX_PORTABLE` explicitly to opt such a wrapper into deployment.

Opening a terminal never replaces a remote daemon that already runs: that
would cut the connection of every window that works there. The newly deployed
binary is used when no daemon is running, such as after a reboot, or when the
old daemon hands over to it. The file manager asks an older daemon for that when
it connects; `sketerm mux server handover` asks on purpose, also a newer one,
and says what it did or what is in the way.

Sessions run on through a handover: each has a process of its own, which the new
daemon takes over and which keeps the build it was started with until it ends.
A daemon stays while it does work itself that would be lost, such as a copy or a
port forward, and one from before handovers existed goes only when it is idle.
`docs/lifecycle.md` ("Broker restarts") has the details.

Manual deployment remains available when automatic deployment is unsuitable.
The portable build is one static binary that runs on any Linux host matching
its architecture, regardless of CPU generation or libc:

```
scp /usr/lib/sketerm/sketerm-mux-portable server:/tmp/
ssh server sudo install -m755 /tmp/sketerm-mux-portable /usr/local/bin/sketerm-mux
```

(From the repo instead: `zig build mux-portable`, artifact at
`zig-out/bin/sketerm-mux-portable`. That direct command defaults to x86_64;
pass `-Dportable-target=aarch64-linux-musl` for aarch64, or
`-Dportable-target=aarch64-macos` for
`zig-out/bin/sketerm-mux-portable-aarch64-macos`.)

Do NOT copy `/usr/bin/sketerm-mux`: the default build is optimized
for the CPU it was built on, so a binary from a recent machine dies
with "Illegal instruction" on an older server (e.g. Zen 4 → Zen 2,
which lacks AVX-512). It is also dynamically linked against the
build host's glibc. The portable build (baseline CPU, static musl)
has neither problem.

`/usr/local/bin` (or any directory on the default non-interactive
PATH) matters: the GUI reaches the binary by running
`ssh server sketerm-mux --proxy`, which is a **non-login,
non-interactive** shell. `~/.bashrc` often exits early for
non-interactive shells before extending PATH, and `~/.profile` is
not read at all — so `~/bin` installs tend to produce
"sketerm-mux: command not found" even though logging in works.
Check with:

```
ssh server sketerm-mux --help
```

Cross-compiling for a different server architecture works from the
repo: `zig build mux-portable -Dportable-target=aarch64-linux-musl`.

## Authentication

Key or agent auth is required. The SSH pipe carries a binary
protocol, so the GUI runs ssh with `BatchMode=yes` — a password
prompt would corrupt the stream, so password-only hosts fail
instead of prompting. Test with `ssh -o BatchMode=yes server true`.

## Usage

```
sketerm ssh server          # automatic UDP, with SSH fallback
sketerm ssh -u server       # force encrypted UDP (mosh-style)
sketerm mux server          # TUI picker: list/attach/create/kill sessions
sketerm mux ssh:server      # force the SSH-pipe transport
sketerm mux tor:server      # force an SSH leg routed through Tor (below)
sketerm mux server list     # scriptable variants: list | attach <name> | new | kill <name>
sketerm mux server handover # replace the running daemon, keep its sessions
```

The remote daemon is one process per user per host, started on demand by
the first `ssh server sketerm-mux --proxy`; every session then runs in a
worker process it forks, so one crashing shell or app never takes down
the others.

Closing the tab, killing the GUI, or losing the network leaves the
session running; reattach with `sketerm mux server` and the screen
plus scrollback come back exactly.

Named endpoints go in `~/.config/sketerm/config.conf`:

```
[domain.devbox]
host = user@192.168.1.2
transport = auto       # auto (default) | ssh | udp | tor
```

after which `sketerm ssh devbox` works, and the command palette
gains a "New Tab on devbox" entry.

## UDP transport and firewalls

Bare hosts select UDP automatically and fall back to the SSH pipe when
the probe cannot complete. Interactive GUI connections bootstrap over
SSH so the UDP probe cannot add a multi-second main-loop stall, then
move the live attachment to UDP in the background. `sketerm ssh -u` (or
`transport = udp`) forces UDP: it does one SSH round to start
the bootstrap, then switches to ChaCha20-Poly1305-sealed datagrams:
lower latency, loss recovery by retransmission, and roaming — the
session survives IP changes (Wi-Fi → LTE, suspend/resume) without
reconnecting.

By default the remote end binds an **ephemeral** UDP port, which a
strict firewall will drop. Pin a range and open it for UDP, like
mosh's 60000-61000:

```
# ~/.config/sketerm/config.conf (client side)
mux_udp_port_range = 60000:61000
```

The remote bootstrap then binds the first free port in that range
(`sketerm-mux --udp-listen --udp-port 60000:61000`). If the UDP
path is blocked, automatic mode continues over SSH (CLI commands also
report the fallback, with the reason). Forced UDP prints a warning
after 5 s and gives up after 15 s.

### Where UDP goes

The UDP leg targets whatever `ssh -G <host>` resolves the spec to, not
the string you typed, so `Host` aliases, `HostName` overrides and
`Match` blocks in `~/.ssh/config` are honoured — `sketerm ssh vastai`
sends its datagrams to the alias's real `HostName`. A host reached
through `ProxyJump`/`ProxyCommand` has no directly reachable address,
so UDP is skipped immediately and the connection goes over SSH rather
than burning the probe timeout.

### NAT hole punching

The bootstrap carries a best-effort, infrastructure-free hole punch.
The client binds its UDP socket before ssh even starts and announces
that port over the ssh channel (`SKETERM-PUNCH <port>` on stdin); the
remote combines it with the client address in `$SSH_CONNECTION` and
starts sending sealed keepalives at that endpoint immediately. That
outbound probe opens the server-side NAT (the conntrack entry the
client's retransmitted hello then rides in on), and since only
AUTHENTICATED packets may move a peer address — the same rule roaming
already enforces — both sides safely latch onto whatever endpoints
the punch actually established, even when SNAT rewrote the ports.

This traverses full/restricted-cone NAT and Docker-style masquerade
with no STUN server, no relay, and no configuration. It cannot beat
symmetric or port-randomizing NAT (nothing without a relay can); the
connection then falls back to SSH and names that reason. Both sides
must be current: an old binary on either end simply ignores the punch
and behaves as before.

Containers behind NAT port-mapping (Vast.ai, Docker `-p`, most cloud
sandboxes) where the punch cannot help — provider drops outbound UDP,
or symmetric NAT — need the pinned range above **and** an identity
mapping: the bootstrap announces the port it bound *inside* the
container, and nothing tells the client that the outside world
reaches it on a different number. Map the range straight through
(`-p 60000-61000:60000-61000/udp`) or UDP will announce a port that
is not reachable and quietly fall back to SSH.

Typing feel on high-latency links: printable keystrokes are echoed
predictively (underlined until the server confirms), mosh-style.
This activates only when measured RTT exceeds ~60 ms and never at
echo-off prompts (passwords).

## Tor routes

`tor:<host>` (and `transport = tor` in a `[domain.<name>]` section) forces
every SSH leg of a connection, deployment included, through the built-in
SOCKS5 ProxyCommand with proxy-side destination DNS, so the host name
never leaves the Tor circuit. A Tor route never probes UDP, never uses a
UDP ticket, never reuses a direct ControlMaster and never falls back to
direct SSH; the proxy endpoint is numeric-only (`mux_tor_socks_endpoint`,
default `127.0.0.1:9050`).

## Lifecycle and limits

- Sessions live in the remote daemon. They survive everything on
  the client side, but not the daemon's own death: a server reboot
  or `kill -9` of `sketerm-mux` ends the shells (same boundary as
  tmux).
- The daemon starts on demand and listens on
  `$XDG_RUNTIME_DIR/sketerm/mux.sock` (0700 runtime dir is the
  local trust boundary; nothing listens on the network except the
  per-connection UDP bootstrap, which requires the key announced
  over SSH).
- Kitty-graphics placements are snapshotted (12 MB retention budget
  per session, oldest evicted) and come back on reattach.

## Remote GUI apps (Wayland forwarding)

Any Wayland app started inside a durable session shows up as a
native window on the client desktop — `$WAYLAND_DISPLAY` in the
session points at the daemon itself, which relays the protocol over
the mux connection (so forwarded apps roam with UDP transports and
survive reattach like everything else). **Nothing extra to install
on either end**: the daemon is the display server, the sketerm GUI
is the compositor.

Supported today: windows (resizable, titled, with the app's icon),
keyboard + mouse, menus/popups, text clipboard both ways, within-app
drag and drop, fractional scaling. Damage tracking + zstd keep buffer
traffic reasonable over a network.

Pixel transport accepts shm and opt-in linux-dmabuf (`--gpu`, or the
`gpu_apps` config list). The daemon never maps memory the app can
shrink: shm pools are copied out with `pread` at each commit, a LINEAR
plane that is a real dma-buf (its size is immutable) is mapped, a
file-backed object posted as one (a memfd) is read per commit like a
pool, and tiled/modifier-backed buffers are imported through
runtime-loaded EGL/GLES (`-Ddmabuf-import`, off in the portable build)
and normalized to BGRA before crossing the mux transport. Missing
runtime GPU import support leaves the safe software/shm default
unchanged. Formats are ARGB8888/XRGB8888 plus modifier-defined
auxiliary planes; when the daemon host has a readable render node the
compositor speaks linux-dmabuf v4 with format feedback (mpv and Mesa
learn formats only that way), otherwise v3. Importability still depends
on the app and the session worker selecting compatible GPUs.
`SKETERM_MUX_NO_WAYLAND=1` disables forwarding entirely.

`sketerm app [-u] [-i] [--headless] [--gpu] <host> <cmd>` is the
one-shot form: it spawns the app in a fresh durable session and hands it
to a running sketerm window to render. Without a window open, or with
`--headless`, the app still runs against the daemon's display; the
command prints the session name and `sketerm mux <host> attach <name>`
shows its windows later.

## Remote audio

The daemon is also each session's PulseAudio server: `PULSE_SERVER` in a
forwarded session points at a per-session socket the daemon serves
itself (native protocol, no PulseAudio installed on the host), and every
stream an app plays reaches the attached viewer as PCM units on the same
mux connection, so audio roams with UDP and survives reattach like
everything else. Playback only, no capture. When both ends have libopus
the streams are Opus-compressed (about 12x); otherwise raw PCM.
`SKETERM_MUX_NO_AUDIO=1` on the daemon host, or `launch_app audio:"none"`
through MCP, opts a session out. On a macOS client the
audio is currently consumed but not played (no CoreAudio sink yet).

`-i` (isolate) runs the session under a private `XDG_RUNTIME_DIR` with
the inherited D-Bus session bus dropped. Use it for **single-instance**
apps (pcmanfm and other libfm tools, anything built on
`GApplication` uniqueness): without it, a second `sketerm app <host>
<same-app>` from a different client finds the first copy already
running for that remote user and hands its window to it — so the new
window pops up on the *first* client's desktop, not yours. Isolation
gives the second copy its own session so it renders where it was
launched. The cost is that an isolated session no longer shares the
remote login's audio / notifications / portals; leave `-i` off for apps
that aren't single-instance (e.g. `weston-terminal`, most editors).

## Remote macOS apps (window streaming)

macOS apps have no forwardable display protocol (they speak private
Mach IPC to WindowServer), so a macOS host streams **pixels**: the
daemon captures each app window with ScreenCaptureKit and the
client renders it as a native window, with keyboard/mouse/scroll
injected back via CGEvents. App sessions on a Mac use this
automatically — same wire, same transports (ssh / mux socket /
roaming UDP), nothing to choose.

> **Setting up a Mac host?** `docs/macos-winstream-setup.md` is the
> complete copy-paste runbook (cert, deploy script, grants,
> troubleshooting). The summary below covers the same ground.

Setup is a one-time dance with three non-obvious macOS constraints
(all validated on hardware — frames + input + window-close confirmed
end to end). `dist/deploy-macos.sh` automates the repeatable part.

1. **A capture-capable daemon.** `zig build mux` ON the Mac.
   `sketerm-mux-portable` does not include capture (cross builds
   have no macOS SDK); neither does a Linux-built binary.
2. **A stable code-signing identity (do this once).** TCC pins a
   Screen Recording / Accessibility grant to the binary's *code
   signature*. Zig binaries are ad-hoc signed, so a rebuild changes
   the hash and the grant goes stale — re-granting every build.
   Fix it by signing with a self-signed cert, which pins the CERT
   (rebuilds re-signed with it keep the grant). Create it once:
   **Keychain Access → Certificate Assistant → Create a Certificate**
   → name `sketerm-dev`, **Self-Signed Root**, **Code Signing**.
   (Self-signed roots you create are trusted for your user
   automatically.)
3. **Deploy as a GUI-session LaunchAgent.** Run `dist/deploy-macos.sh`
   **from a Terminal in your GUI session** (not over SSH). It builds,
   signs with `sketerm-dev`, writes `~/Library/LaunchAgents/
   dev.sker.sketerm-mux.plist`, and bootstraps it into your session.
   Two constraints force this exact shape:
   - **WindowServer.** Capture's `SCContentFilter` makes in-process
     WindowServer calls. A daemon must run in the Aqua login session
     or it aborts (`CGS_REQUIRE_INIT`). An agent bootstrapped over
     SSH lands in the wrong audit session; one bootstrapped from your
     own session does not. (The daemon also self-promotes to a
     UIElement app to establish the connection — no Dock icon.)
   - **TCC attribution.** TCC blames the "responsible process". A
     daemon launched from a shell is attributed to the *terminal*
     (no grant → denied); a launchd agent is attributed to
     sketerm-mux itself. So it must be an agent, never a shell job.
4. **One-time TCC grants** (not scriptable, by design). The first
   capture attempt registers `sketerm-mux` — DISABLED — under
   System Settings → Privacy & Security → **Screen Recording**;
   the first input injection does the same under **Accessibility**.
   Enable both. Screen Recording takes effect on restart; only run
   `launchctl kickstart -k gui/$UID/dev.sker.sketerm-mux` after
   `sketerm mux list` confirms there are no sessions, because `-k`
   destroys them. Until granted, the client shows a notice
   window titled with these instructions and the daemon logs the
   exact failure — no silent hangs. If an entry was created against
   an *older* binary (stale hash), remove it with the **−** button
   first so the cert-signed binary re-registers.

After this, rebuilds are just `dist/deploy-macos.sh` again. It builds,
re-signs, and updates the LaunchAgent definition without replacing a
loaded daemon; the new binary applies after its natural exit or reboot.
No re-grant is needed because the grants ride the certificate.

Caveats: system apps (Calculator, TextEdit, …) carry launch
constraints on modern macOS and cannot be spawned as PTY children —
launch third-party apps or your own binaries directly, e.g.
`/Applications/Foo.app/Contents/MacOS/Foo`, from inside the
session. Windows are matched to the session by pid ancestry and by
controlling terminal, so apps launched from the session shell are
picked up even after re-parenting; apps launched via `open` (which
hands off to launchd) are not. Minimized windows close client-side
and re-open when restored. `SKETERM_WINSTREAM=stub` (test pattern)
and `=sck` (capture every session, not just app sessions) exist
for testing.
