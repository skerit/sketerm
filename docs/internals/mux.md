# The session daemon: reference

The rules that always apply are in `src/mux/CLAUDE.md`; daemon and pane lifecycles are in
`docs/lifecycle.md`.

## Transports, all speaking the same protocol

Transports, all speaking the same protocol:
- Local: Unix socket at `$XDG_RUNTIME_DIR/sketerm/mux.sock`.
- SSH: `ssh -T -o BatchMode=yes <host> sketerm-mux --proxy` over a socketpair
  (`src/mux/client.zig connectSsh`). `$SKETERM_SSH` overrides the ssh binary — the test rig
  fakes a remote host this way. **Every ssh/scp argv sketerm builds takes its options from
  `sshroute.Plan.args(Leg)` → `Args.options`** (client, UDP bootstrap, route hops, deploy, and
  the MCP terminal/transfer/forward/agent legs via `mcp_term.appendSshLeg`): ForwardX11=no on
  every leg, BatchMode/keepalives/forwardings/multiplexing/Tor as `Leg` fields, never a
  hand-written `-o` list. **sketerm's ControlMaster ages** (`src/mux/sshmaster.zig`): before a
  multiplexing leg connects, `prepare` reads the effective ControlPath (`ssh -G`), the master's
  pid (`-O check`) and its age (the control socket's mtime; `/proc` start times lie under
  lxcfs), and `-O stop`s sketerm's OWN master when older than `mux_ssh_master_max_age_secs`
  (`ConnectOptions.ssh_master`) or on `fresh_login`; a user_config ControlPath is only reported.
  `$SKETERM_SSH_CONTROL_DIR` moves the control dir (tests: never touch the user's
  `~/.ssh/sketerm-*`).
- Tor: `tor:<host>` forces every deployment and mux SSH leg through the built-in SOCKS5
  ProxyCommand with proxy-side destination DNS. It never probes UDP, uses UDP tickets, reuses a
  direct ControlMaster, or falls back to direct SSH; the proxy endpoint is numeric-only
  (`mux_tor_socks_endpoint`, default `127.0.0.1:9050`).
- UDP: mosh-style. SSH bootstrap runs `--udp-listen`, which announces `SKETERM-UDP <port>
  <keyhex>` and detaches; everything after runs over ChaCha20-Poly1305-sealed datagrams with a
  go-back-N stream on top (`src/mux/rudp.zig`, pure state machine with injectable clock —
  adversarial loss/replay/tamper tests live there). Roaming: peer address updates only from
  authenticated packets (BOTH sides — the client roams too). Best-effort NAT hole punch rides
  the bootstrap (`src/mux/punch.zig`): the client pre-binds its socket and sends `SKETERM-PUNCH
  <port>` on ssh stdin, the remote pre-aims its channel at the `$SSH_CONNECTION` address so its
  sealed keepalives double as punch probes; old binaries on either end ignore all of it. `zig
  build smoke-udp` proves the traversal with a wrong-announced-port stage.
- **The key of a UDP connection is never an argument.** Every user of a computer reads those. The
  remote side makes the key and it travels on the bootstrap's stdout, inside ssh, or in a
  `udp_ticket` frame. The local bridge gets `-` in its place (`rudp.KEY_ON_STDIN`) and reads
  exactly one line of 64 hex digits from stdin before the first frame. An older client passes the
  key itself: the bridge takes it and blots the argument out. An older bridge beside a newer
  client ends at once, `UdpBridgeEnded`: a plain host goes on over ssh and says why, a `udp:` one
  fails with that, and nothing puts the key back among the arguments. `smoke-udp` looks at `ps`,
  `test-skew` runs real old bridges and listeners both ways.
- **Routes** (`route:[tor:]<hop>[/<hop>...][#<instance>]`, `sshroute.RouteSpec`, the one grammar
  home; `/` and `#` cannot occur in a destination, so no bare host, `user@host`,
  `udp:`/`ssh:`/`tor:` or `sock:` spec parses as one, and a single hop without an instance is
  refused as "use the host itself"): a daemon reached THROUGH other hosts. `Conn.connectRoute`
  runs `ssh <hop1> sketerm-mux [--via <hop>]... [--instance <key>] --proxy`; each hop's proxy
  (`src/mux/proxyroute.zig`) execs THIS host's ssh (`$SKETERM_SSH` honoured exactly like the
  client's) to the next, and the last either bridges the host's per-user daemon (a plain
  `--proxy`, so an OLD last hop is fine) or, with `--instance`, a live MCP server's private
  daemon resolved from that host's registry (`mcp_registry.lookupInstance`: the key maps to a
  path only through `webpresence.instanceMuxSocket`, live = the registry flock, connect only,
  never autostart; dead/unknown/down are distinct refusals). Every hop is `sshroute.validHop`
  (the one destination rule, quoted into the remote command). Before the mux stream each routed
  hop prints ONE `SKETERM-ROUTE hop|ok|err <code> <why>` line; the client reads them byte by
  byte under one deadline, names the hop that refused (`client.routeFailure()`), and on EOF
  before `ok` reads ssh's stderr from an unlinked scratch FILE (never a pipe: an undrained pipe
  would stall ssh for the connection's life). **The route flags precede `--proxy` on every
  command line**: an older sketerm-mux dispatches `--proxy` the moment it sees it and would
  silently bridge its DEFAULT daemon; in front, it prints `unknown argument: --via` and exits,
  which the client reports as "the sketerm-mux on <host> is too old for routes" within the
  deadline. Routes always ride ssh (a route never takes a UDP ticket, and a live route's
  background UDP upgrade is refused at once). Intermediate hops need `sketerm-mux` on their
  PATH: only the first hop gets the portable deployment.
- **The daemon reports this host's assistants** (welcome capability `assistants`): the `.list`
  reply carries `assistants`, one `mcp_registry.Report` per live MCP server with a private
  instance (`instance` key, `label`, `mode`, `pid`, `agents`), read from the daemon host's
  registry on every list (best effort: an unreadable registry costs the field, never the reply).
  `agents: null` = a server that predates publishing them. A viewer derives where to watch each
  agent with `sshroute.watchSpec` (reached spec + instance + location -> `route:...#instance`,
  `route:.../B`, or locally `sock:<path>` / `B`). Old daemons omit the field: absent = none
  known.
- **UDP connection tickets**: a client with a live channel asks the daemon to mint a single-use
  sibling `--udp-listen` (frames `udp_ticket_req`/`udp_ticket`, `udp_ticket:true` welcome
  capability — never ask old daemons, their `.err` is misattributable), so a NEW process
  connects with no ssh bootstrap (`Conn.connectUdpTicket`; GUI brokering in
  `remotectl.mintUdpTicket`, spawned files get `$SKETERM_UDP_TICKET`). Every failure falls back
  to the normal transports. An ATTACHED client's mint is served by its session's WORKER via
  `Daemon.broker_sock` — the `smoke_ticket.zig` stage of smoke-mux covers exactly that hop. Gotcha that shipped once: a detached daemon has fds 0-2 closed, and
  anything its children exec that later `close(0..2)`s must park its sockets above the stdio
  range first (see `runUdpListen`).

## Browser helper bridges

`web_helper_open` spawns a `sketerm-webengine --frames-inline` on the daemon's host and relays
its protocol socket as a `web_helper` byte channel (remote browsing); `web_helper_connect`
(welcome capability `web_helper_connect`) is its connect-to-existing sibling: it joins the
helper ALREADY serving the assistant's web session beside the daemon's own socket (resolved by
`src/web/webpresence.zig`, the same resolver the local GUI uses) and relays that, which is how a
GUI watches a REMOTE assistant's browser as browser pages. A connected channel owns no process:
closing it closes one client of the helper and nothing else. Every byte relay (`tcp` channel:
forwards, LSP, both bridges) is read only while its one client has at most `CHANNEL_BACKLOG`
queued (`relayPaused`), so a slow link backs up into the helper's own socket and its frame
coalescing, not into the daemon's wbuf; a hangup seen while paused parks the fd (`peer_hup`)
until the drain reads the tail.

## Streams to any host (`stream_open`, `src/mux/daemon_stream.zig`)

A browser route `via:<host>` opens one stream per connection of every page. `getaddrinfo` blocks,
and the names are a page's, so the lookups run in a dialer process: forked for the first stream,
a thread per stream, gone after 30 s without one. It sends each connected socket back over the
control pair (`SCM_RIGHTS`). The reply is therefore sent once the connection stands or has failed,
not when it was started. A thread in the daemon itself is no way out: session workers are forks
that never exec, and would inherit whatever lock it held. `closeInheritedBrokerFds` runs in the
dialer too, or it would keep the daemon's sockets open.

On macOS a socket in transit dies once its sender has closed it (docs/lifecycle.md "Broker
restarts", *Sockets in transit*), and the dialer lives on, so nothing tells it by itself that the
daemon has one. The answer therefore carries a second descriptor there, the write end of a pipe.
The daemon closes it as soon as it has read the message, and the kernel does when the message is
dropped with the daemon's end; the thread waits for that EOF, 30 s at most, before it closes its
copy. Pipes do not die in transit. Nor does the daemon's end wake a `recv` there that waits already,
so an idle dialer looks once a second; and one whose answer is what meets the closed daemon ends
itself, because that end is reported only once.

## Debugger access is a daemon privilege (`app_debug`)

Linux Yama (`ptrace_scope=1`, the distro default) lets only an ANCESTOR trace a process, and a
headless app's ancestor is this daemon — so a caller in any other process tree gets EPERM from
`gdb -p` and a hung app is undiagnosable, while a crashed one gets a full report for free. Both
halves live here. (1) `SpawnReq.debuggable` makes the forked child call
`platform.allowAnyPtracer` (`prctl(PR_SET_PTRACER, PR_SET_PTRACER_ANY)`) BEFORE exec — verified
to survive `execve`, which is why it cannot be granted to an app that has already hung;
appdrive/MCP `launch_app` sets it, interactive panes never do, and a session without it is
refused rather than handed a gdb that can only report EPERM. (2) `app_debug` → `app_debug_data`
(`src/mux/daemon_debug.zig`) runs the debugger as a daemon SUBPROCESS whose pipe is polled per
tick exactly like a file job: an attach costs seconds and doing it inline would stall every
other session for that long. Attach-scoped, so the worker owning the session serves it. The job
is resolved back to its client BY ID (the requester can die while gdb runs), output is capped,
and a deadline SIGKILLs the debugger so the reply carries a partial dump rather than nothing.
gdb runs `-nx` — the user's `~/.gdbinit` must not change what a tool call returns.

## Wayland app forwarding (proto v2)

The compositor advertises the modern client surface (`compositor.zig globals`): core globals at
the CURRENT upstream version wherever the added messages are destructors (wl_compositor 7,
wl_shm 2, wl_data_device_manager 4, plus the `wl_fixes` registry-destructor global) or fully
implemented (wl_seat 10 — v9's `axis_relative_direction` precedes every axis event on v9+
pointer objects, gated per object exactly like axis_value120; wl_surface 7's `get_release` fires
with the buffer release, and get_release without an attach is the spec's no_buffer error), plus
primary selection, relative-pointer + pointer-constraints, text-input v3 (host IME →
`text_commit` intents), xdg-activation, presentation-time, idle-inhibit, pointer gestures, and
WITHIN-app dnd (`start_drag` state machine; the drop transfer is daemon-local via the `dnd_send`
unit). Buffers are shm plus opt-in linux-dmabuf — per session via `SpawnReq.gpu` (`sketerm app
--gpu`, MCP `launch_app gpu:true`, launcher right-click "Launch with GPU", config `gpu_apps`
list) or daemon-wide via `SKETERM_MUX_DMABUF=1`; either announces the global AND drops the forced
`LIBGL_ALWAYS_SOFTWARE`. A `gpu` session also unsets an INHERITED one, for the app and for the
worker's own importer: on the software driver the importer takes linear buffers only, as does Mesa
for an app told of another card than it draws on, and the CPU reads those out of the card's memory
at about 1 MB/s (5 s a frame, 2026-12). **DMABUF policy:** native Linux builds runtime-load
EGL/GLES (`-Ddmabuf-import`, `mux-portable` pins it off; never hard-link EGL/GLES/libdrm into
`sketerm-mux`) for modifier-backed ARGB/XRGB import, one importer per worker shared by its app
channels, its non-external modifier capabilities unioned with the guaranteed LINEAR tuples. A
LINEAR plane is classified by `DMA_BUF_IOCTL_SYNC` (`daemon.dmabufSync`): a REAL dma-buf (ioctl
succeeds; immutable size) is mmapped, and anything answering ENOTTY -- a memfd, shm or plain file
posing as a dma-buf -- is `DmabufMirror.linear_file`, read with `pread` at every commit and NEVER
mapped, for the same reason as wl_shm pools below (the app can ftruncate it; a shrunk one costs it
`wl_display.error` and its connection, not the daemon a SIGBUS). The daemon snapshots every
committed buffer into a tight BGRA staging copy before `wl_buffer.release`, so transport/replay
never reread released producer storage. **linux-dmabuf v4 feedback** is spoken whenever a main DRM
device resolves (`src/mux/drmdev.zig`: the card the importer reads on, else the first
readable+writable `/dev/dri/renderD*`; `SKETERM_MUX_DRM_DEVICE` overrides, and an importer on
another card is then not used, so only linear buffers are offered) — mpv/mesa bind v4 and learn
formats ONLY through feedback objects, so a v3-only announcement makes every GPU video output
refuse to initialize. No device or an empty format table = the announcement stays at v3 and a v4
bind is a protocol error. `format_table` carries an fd the brain cannot emit, so it rides the
`dmabuf_feedback` pipe unit and the daemon materializes the anon fd (same trick as
`wl_keyboard.keymap`). Pre-v8 replicas have no feedback interface, so `Session.native_state_min`
(6 legacy / 7 modifiers / 8 feedback) gates the native channel, keyed on the app binding dmabuf
at v4 or creating a feedback object (`Compositor.used_dmabuf_feedback` — pre-v8 tables cap the
global at 3, so the bind alone is fatal there) — advertising v4 must not exclude old viewers
until an app binds it. State-sync v7 rides mux protocol 6; v8 adds no fields and is purely that
capability signal. Fractional scaling is REAL: the GUI ships its true monitor scale as a
`set_scale` intent (scale×120); the brain answers `wp_fractional_scale` `preferred_scale`,
honors `wp_viewport` destinations as the surface's logical size (`toplevel_frame` carries
lw/lh), and re-announces all scale channels when the intent lands (apps may connect first).
Pointer events are frame-grouped (seat v5+ clients buffer input until `wl_pointer.frame`); every
advertised version's obligations are implemented. **Pointer targeting honours input regions and
stacking, and `wl_region.subtract` is exact** (`hitTest`/`acceptsInput` in `compositor.zig`):
libdecor builds its shadow subsurface's region as add(whole)+subtract(interior), and a no-op
subtract left the shadow — above the toplevel, 24/48px larger on every side — claiming every
pointer event, so a GLFW app got keyboard input and never a pointer. The region is set lazily in
the redraw the shadow's OWN pointer-enter triggers, so the brain re-runs the hit test on every
input-region commit (`refocusPointer`, never during a button hold or drag) and moves focus like
a real compositor would on the next motion; appdrive additionally places the pointer and pumps
~100ms before a press on a subsurface it was not already on (`enterSettled`), because a human
moves before clicking and the MCP click bundled enter+press into one batch — a client binding
above an advertised version gets a logged protocol error. **Advertise the highest version whose
obligations are implemented** — a client that binds unconditionally above what we advertise DIES
(JBR does this for wl_seat and wl_data_device_manager), so a destructor-only bump is never worth
withholding; a protocol we don't honour (fifo, commit-timing, drm-syncobj) is worse advertised
than absent, because the client waits instead of falling back. Every request added after
state-sync v8 latches `Compositor.used_post_v8_request`, which raises `Session.native_state_min`
to 9 so pre-v9 replicas (whose tables lack the request) stop receiving the channel instead of
dying — and BINDING a bumped global above the old tables' cap (seat 9+, compositor 7, shm 2, ddm
4, any wl_fixes) latches it too, because `bindGlobal`'s version check is not lenient and the
bind alone kills an old replica. Keyed on the app's requests, so advertising costs old viewers
nothing until an app binds high. **xdg-foreign (v2 only)** is the same story one version later:
binding `zxdg_exporter_v2`/`zxdg_importer_v2` latches `used_foreign` and raises
`native_state_min` to 10 (a v9 replica has neither interface in its tables, so the bind alone
kills it) — and since GTK4 binds them unconditionally, every forwarded GTK4 app now needs a v10
viewer. Handles are 16 bytes of `getentropy` as hex and resolve against a registry shared by
every connection of the SESSION (`Session.foreign`), because one `Compositor` serves exactly one
connection; revoking a handle queues `zxdg_imported_v2.destroyed` on a brain nobody is about to
feed, which is what `Daemon.foreign_flush_pending` + `flushPendingBrains` exist for.
**Cross-connection parenting is daemon-authoritative.** A replica re-parsing `export_toplevel`
mints its OWN handle, so the handle the app then imports never resolves there — the brain
resolves it and ships the answer as a `foreign_parent` pipe unit (child sid, parent CONNECTION
id, parent sid), daemon-injected like `toplevel_icon` and replayed on reattach from
`Native.foreign_parents`. The connection id IS `Channel.id`, which is the same number the viewer
knows the channel by, so `(conn, surface)` is a session-wide window identity needing no new id
space; the GUI resolves it through `Terminal` (every app channel of a session rides one mux
connection) into a sibling `AppHost`'s GtkWindow. `Surface.tl_parent` stays reserved for
`xdg_toplevel.set_parent`; ALL foreign relations, same-connection included, go through
`View.toplevel_foreign_parent`. An old viewer skips the unknown unit tag and simply gets no
cross-connection parenting. **xdg-dialog (`xdg_wm_dialog_v1`)** is the only modality request in
xdg-shell and GTK4 binds it for every modal dialog; binding it latches `used_dialog` and raises
`native_state_min` to 11 (a v10 replica's tables have neither interface), and state-sync v11
carries `Surface.modal` plus the live dialog objects. v12 carries the source that holds the app's
clipboard: a viewer that was behind (`native_gap`) or not there when the app copied reads it from
the replica (`appdrive` `Chan.catchUpClipboard`); the GUI is not told, or a window that attaches
again would put an old copy over the user's clipboard. Byte channels (`chan_open/data/close` wire
frames) multiplex generic streams over the mux connection — any transport, so forwarded apps
roam with UDP. There is NO waypipe: the daemon IS the session's Wayland display. It listens on a
per-session display socket (`setupWaylandHub`), sets the shell's `$WAYLAND_DISPLAY` to it, and
parses each app connection itself (`Channel.native` = `wlhost/track.zig` tracker + mmapped
shm-pool mirrors), tunneling parsed `wlhost/pipe.zig` units as `wayland_native` channels toward
the latest attached proto>=2 client. `SKETERM_MUX_NO_WAYLAND=1` disables forwarding. GUI:
`terminal.zig` feeds each `wayland_native` channel into a `wlapp.zig` `AppHost` (the `wlhost`
compositor brain) that renders the windows locally — no external compositor bridge. **App view
modes** (`app_view = window|tab`, default window): window mode attaches TABLESS
(`Window.AppSession`, no pane/tab — like a desktop launcher; a held log tab materializes only on
exit-without-window, and "Show in Tab" adopts the live terminal into a real pane via
`adoptAppSessionIntoTab` + `Pane.adoptAppHost`); a pane that DOES host an app session shows the
log + an "App window open" banner (`Terminal.on_app_window` fires on the FIRST toplevel frame —
which is also when `app_window_opened` flips; channel-open alone must NOT count, or
single-instance handoffs like pcmanfm take the wrong exit path). Tab mode reparents the primary
toplevel's overlay into the pane (fully interactive; the hidden GtkWindow is kept alive
childless so window-based paths stay valid); "Pop Out Window"/"Show in Tab" in the
Ctrl+right-click host menu switch live. A pane MUST call `detachAppHost()` (unlistPane does)
before its widget tree dies — the embedded overlay lives inside it. `Terminal.clearSinks` must
null EVERY user_ctx-consuming callback (incl. on_app_view/on_app_window); a missed one =
post-fence crash from deferred deinit. **Forwarded-app taskbar icons:** the daemon resolves the
app's icon to image BYTES on the app's host (`src/mux/icons.zig`, freedesktop lookup) when it
sees `set_app_id`, ships them as a `toplevel_icon` pipe unit (daemon-injected; cached per
app_id, replayed on reattach), and the GUI builds a GdkTexture + `gdk_toplevel_set_icon_list`
(drives xdg-toplevel-icon on Wayland / _NET_WM_ICON on X11). This is how REMOTE apps get their
real icon (Wayland's app_id->local .desktop lookup can't). `gdk-pixbuf` is GUI-only (SVG decode)
— keep it out of the mux graph. `sketerm app [-u] [-i] [--headless] [--gpu] <host> <cmd>`
(`src/remoteapp.zig`) spawns an app session and hands it to a running sketerm window to render
when one is open; without one, or with `--headless`, the app still runs against the daemon's
display and the command prints the session name for a later `sketerm mux <host> attach`. macOS
remotes have no Wayland; they stream pixels instead (`winstream`, kind 3). **Remote audio (kind
4):** the daemon is ALSO the session's PulseAudio server (`mux/pulse.zig`, hand-rolled native
protocol v15 — the sink STATE floor; v15 also adds the default channel map to GET_SERVER_INFO
and 2+3 extra bools to the create-stream request, all version-gated exactly; SHM refused;
`PULSE_SERVER` set per session, `SKETERM_MUX_NO_AUDIO=1` opts out). The v15 sink state is
session-wide: `Server.sink_running` is daemon-fed from sibling connections
(`sessionAudioRunning`) so pactl's own stream-less connection reads RUNNING during playback.
`launch_app audio_path` (SpawnReq.audio_capture) tees every stream's PCM to WAV on the daemon
host (`mux/wavcap.zig`, libc-only — mp3/ogg would need encoder libs the mux graph can't have):
daemon-side `captureUnits` peels open/pcm/close units in `paReadable`, per-stream files
`<base>.wav`/`<base>-N.wav`, finalized (RIFF sizes patched) on stream close or channel teardown;
capture forces raw pcm units (Opus is gated off — no decoder daemon-side). PCM units flow only
to viewers that sent a `subscribe` unit; streams self-clock ON REAL TIME (read_index advances at
the declared byte rate via the daemon poll loop's `pulseTick`, REQUESTs/drain replies paced and
FRAME-ALIGNED — an unaligned REQUEST leads libpulse clients into unaligned writes that kill
their stream, SDL3 zombifies the whole device; an instant-consume clock made apps that gate
logic on playback progress hang or race) until a SUBSCRIBED viewer's `consumed` report flips
them to viewer-clocked — the GUI's `audio_sink.zig` (async libpulse on the GLib loop, Linux
GUI-only dep) reports real playback as the clock; on viewer detach streams revert to the self
clock (`has_viewer` counts only subscribed viewers; appdrive deliberately never subscribes). MCP
`launch_app audio:"none"` (SpawnReq.no_audio) skips the session's hub AND unsets any inherited
PULSE_SERVER (`Pty.spawn clear_pulse_server`) so clients fall back to their own dummy drivers.
Playback only; no capture. **Opus** compresses PCM ~12x and is a RUNTIME probe: normal builds
compile it on by default and `dlopen` libopus, so GUI and daemon advertise Opus only when the
running host provides it and `sketerm-mux` keeps no ELF `libopus` dependency
(`-Daudio-opus=false` opts out, `mux-portable` pins it off; never turn the probe into a hard
link). Negotiated via subscribe flags, latched per stream, s16/48kHz-family only (44.1k stays
raw), `pcm_opus` units carry a raw-byte count so non-decoding consumers keep the clock; a
missing library, unsupported formats/rates, mixed deployments and WAV capture all fall back to
raw PCM.

## Forwarded apps draw at 60 per second

The brain answers `wl_surface.frame` and `wp_presentation` feedback at most once per
`compositor.FRAME_MS` (16 ms) per surface: at once when the surface drew nothing lately, else
when its next frame is due (`Compositor.answerFrames`, `held_frames`; `Daemon.framesTick` clamps
the poll timeout and sends them). It used to answer at commit time, and an app with any running
animation then drew as fast as the socket allows: GTK redrew a 1x19 pixel cursor strip up to 750
times a second. That cost CPU in the app, the daemon and every viewer, and an MCP viewer fell
behind far enough to pass `MCP_NATIVE_BACKLOG`, so an assistant read a picture seconds old.
60 Hz is what `wl_output.mode` and `presented.refresh` announce. Buffer releases are NOT paced
(the pixels are already copied, and a client waiting for a buffer would stall). A held callback
leaves the object table when it is held, as it does in every replica at that commit, so a
snapshot taken in between never carries an id the app is about to reuse. Only the daemon sets
`pace_frames`: a replica's answers go nowhere.

## Forwarded-app video (`pool_vtile`, see `docs/app-video.md`)

Hot + photographic shm surfaces are encoded whole in the channel's NEGOTIATED codec
(`Native.video_codec`, `videoCodecFor`): viewers list decodable codecs in the hello
(`video_codecs`, their preference order), the daemon picks the first codec of the first viewer's
list that every native viewer shares and it can encode, re-picked on every attach/detach
(`refreshVideoGates`). **An old GUI's `video: bool` means exactly `{h264}` and must keep getting
x264; a new GUI sets that bool iff it decodes H.264 so an old daemon keeps working** — both
directions are unit-tested, and `PassedClient` keeps byte 1 as the bool with the list appended.
x264, SVT-AV1 and libavcodec are all `dlopen`'d through header-only shims (`-Dvideo`,
auto-detected from pkg-config; `mux-portable` pins it off) — **never hard-link a codec library
into `sketerm-mux`**; the daemon only ever loads the two encoders (small, libc-only deps), never
libavcodec. Encoder state is keyed by (surface, POOL) because every receiver, old GUIs included,
keeps one decoder per pool; a skipped commit, a new encoder and a reattach force a keyframe, and
the receiver drops (never faults on) a tile it cannot decode. `zig build smoke-video` streams a
real mpv through every codec.

## shm pools are never mapped

A `wl_shm_pool`'s `PoolMirror` is daemon-owned anonymous memory; the client's bytes are copied
in with `pread` when a buffer is committed (`daemon_native.pullPoolRows`): the whole buffer
region on its first commit, after that the damaged rows plus the rows that changed while the
surface showed another buffer (`track.zig`, `BufferInfo.behind`). Damage describes the surface,
not the buffer, so copying the damage alone leaves a client that alternates two buffers with
stale rows in both the mirror and every viewer. Reading a `MAP_SHARED` mapping of the
client's fd is a SIGBUS the client controls (`ftruncate` after `create_pool`), and that signal
kills the daemon and every session on the host. `fdBacksBytes` is only the fast refusal for a
declared size the object cannot back; the boundary is that no page the daemon touches belongs to
the app, so a shrunk pool costs that app `wl_shm.invalid_fd` and its connection. The same
boundary covers a file-backed object posted as a LINEAR dma-buf (`DmabufMirror.linear_file`,
above): pread per commit, a short read is `error.BufferShrunk` and the app's protocol error;
only a real dma-buf, whose size cannot change, is ever mapped. Every viewer-sent unit is
classified ONCE in `daemon_native.viewerUnitKind` (exhaustive over `wlpipe.Tag`); `isSeatIntent`
and `nativeClientData` both read it. Client-named paths the daemon opens (`file_get`, `fs_op
fsync`, `fs_read`, `fs_write`) go through `daemon_fsops.openChecked`: kind refused by `stat`
BEFORE the open (a device node's open is the side effect), `O_NONBLOCK`, then an `fstat`
identity check on the fd.

Pool memory is paid for where the app drew, not where it declared (foot declares 512 MiB for
every window). A replica's pool is untouched zero pages until an update writes one, every such
write goes through `Compositor.drawIn`, and past `POOL_BYTES_MAX` (8 GiB drawn per connection)
updates are dropped and the connection lives. The daemon brain has no pixel consumer and holds
no pool bytes at all (`materialize_pools = false`), and a reattach skips chunks that are all
zero.

## Rootless Xwayland for external displays

Display create/run auto-enable X11 when both `Xwayland` and `xwayland-satellite` are in PATH;
`--xwayland` requires it and `--no-xwayland` disables it. `src/mux/xwayland.zig` stays libc-only
and owns collision-safe `/tmp/.X*-lock` allocation, filesystem + Linux abstract listeners, a
mode-0600 MIT-MAGIC-COOKIE-1 authority record, satellite's process group and
restart-on-pending-client lifecycle. Satellite is the rootless XWM and turns X windows into
ordinary xdg-shell surfaces; do not add an XCB/XWM path to the daemon. Its host Wayland channel
is marked `Channel.auxiliary`: frames/input still flow normally, but infrastructure must not
keep display TTL occupied. `DISPLAY`/`XAUTHORITY` cross spawn/list plus broker
`WorkerReady`/`WorkerMeta`, and the display CLI performs an authenticated X11 setup handshake
before reporting readiness. TCP is disabled, teardown kills the exact process group and removes
only owned lock/socket/auth files. The real-xterm stage in `smoke_display.zig` runs in
smoke-mux.

## External display sessions + the controller lease

`sketerm-mux display create [--name <n>] [--size WxH] [--isolated] [--gpu]
[--xwayland|--no-xwayland] [--kb-layout <name>] [--ttl SECS] --json` (`src/mux/display.zig`)
makes a named (or generated) app session whose child is a KEEPER (`src/mux/keep.zig`, `--keep`:
blocks on its PTY) — so an OUTSIDE process renders into the session's Wayland hub and a human
attaches the normal GUI later. `display run [same options] -- COMMAND...` is the xvfb-run-shaped
path (`sketerm run ...` in the GUI binary is sugar for it, inserting the `--` itself —
`display.runCommandStart`): generated name, native Wayland environment applied without shell
evaluation, command exit status and signal forwarding, then guarded display-only teardown.
`create --json` returns `{session, pid, output, gpu, xwayland, environment:{WAYLAND_DISPLAY,
XDG_RUNTIME_DIR, PULSE_SERVER, LIBGL_ALWAYS_SOFTWARE, ...}, unset_environment}`; **callers must
never derive `wl-w<pid>` paths** (they are named by the owning worker's pid).
`inspect`/`list`/`destroy` complete the set; create/list/inspect replies carry the effective
output geometry and GPU policy, and `Compositor.output_width/output_height` drive wl_output
mode, scale-adjusted xdg-output logical size, and configure_bounds. `SpawnReq.ttl_secs` kills a
session after N seconds unoccupied, where occupancy counts live external Wayland channels as
well as mux viewers (counted from creation if never occupied). `display_v2` gates custom
geometry and `require_display` kills against old daemons that would silently ignore those JSON
fields. The keeper is spawned as the DAEMON'S OWN binary (`/proc/self/exe --keep`) because a
client can't know the daemon host's binary path — so **any process hosting a `Daemon` must
answer `--keep`** (the smoke rigs do; without it the keeper re-runs the smoke recursively).
Spawn `.ok` and session `list` carry `wl_display`/`pulse_server`/`runtime_dir`; they ride the
worker's `'Y'` ready datagram, `Y{json}` (`WorkerReady`, bare-int still parsed). See
`docs/display.md`. **Controller lease:** all viewers SEE a forwarded app, one drives it. First
non-read-only attach takes a free lease; `control_req` (acquire/release/takeover) and
`control_state` (broadcast to every attached client, `controller` = "do YOU hold it") are the
wire surface. Enforcement is `isSeatIntent` in `nativeClientData` — non-controller input units
are DROPPED, but data-transfer replies (clip_send/clip_data/primary_data/drop_data) and
selection offers/`set_scale` are NOT gated (they answer the daemon or describe the viewer).
Controller death/detach hands the lease to the oldest eligible viewer by `Client.id` (the
clients list is `swapRemove`d — its order is not age). `mux attach` grew
`--read-only`/`--control`; appdrive attaches with `control:true`, its log side-connection and
one-shot CLI attaches read-only. Covered by `src/smoke_display.zig` in smoke-mux. **Watchers (`AttachReq.view_only`, capability `view_only`) are the terminal half
of the lease:** the seat lease never gated terminal input, and `read_only` cannot, because
one-shot `mux send`/`get-text` attach read-only precisely so they can TYPE without stealing the
lease. A `view_only` client's `.input` (keys, pastes, mouse reports, query replies) and
`.resize` are dropped at `daemon_serve` (`Client.drivesTerminal`), for terminal and app sessions
alike, and it is forced `read_only` so it never holds the seat; `control_req` acquire/takeover
ends it (that IS Take control). Watching is all it does: `Client.actsOnSession` (the one rule
`drivesTerminal` builds on) also refuses its kill, rename, cast `play_control` and `app_a11y`
with `VIEW_ONLY_REFUSAL`, and `requestHostPaste` never asks it, nor takes its paste bytes
(`clip_data`/`primary_data`; fetching the app's selection, `clip_send`, stays a read it may do).
Terminal size is last-resize-wins among the clients that drive the session, so a watcher's
window never decides the agent's size. It rides the broker's `'A'` handoff as an appended byte,
and `control_state` echoes `view_only` from the process that holds the session; the echo, not
the welcome flag, is the proof, because a new broker can front an adopted OLDER worker. A GUI
(`client.Lease.read_only` -> `AttachOptions.withLease`, the one mapping) withholds input and
resize itself whatever the daemon does, and says in the pane when no echo came ("not enforced by
this daemon").

**Reset Terminal (`reset_terminal`, 48) is the daemon's to do.** The modes live in its screen, so
a window that reset only its own copy got them back with the next snapshot (a new size, a new
attachment). `Daemon.resetTerminal` ends a half-read sequence and applies the event of `ESC c`,
which every viewer receives like any other: `Screen.fullReset` is the one list of what a reset is.
The program gets no byte and no signal. A `view_only` frame is dropped, a recording has nothing to
reset, and `control_state` says `clears:true` when the process that holds the session takes this frame
and the next; without it, for a watcher and for a recording, the window resets its own copy.

**Clearing text (`clear_text`, 49) is too.** People clear the screen to be rid of a token, so the
daemon takes it from its own screen, from the session's log (`log_get`) and from every viewer, by
applying the event a program would print: `CSI 3 J` for the scrollback, `OSC 1337;ClearScrollback`
for the screen as well, which windows without this frame know too. `Screen.clearText` is the one
list of what goes, for people and programs: links, pictures, the hidden buffer, prompts, matches.
A program's own clear leaves an APP session's log alone. Without `clears`, for a watcher and with no
connection, the window clears its own copy and says that the text can come back
(`Terminal.ClearedHere`). Not reached: a recording, which is the user's file, a
pager opened on the scrollback before, results in an open Search All Sessions window, and what an
assistant has read already.

## Host clipboard paste into forwarded apps

The brain cannot read the host clipboard, and a replica cannot resolve a receive on the brain's
server-created offer, so the daemon ASKS: `requestHostPaste` (`daemon_native.zig`) sends a
`paste_request` pipe unit (kind + mime) to one viewer whose hello said `paste_request:true` (the
lease holder first; carried to workers in the `'A'` handoff's last byte), which answers
`clip_data`/`primary_data` exactly as before. Welcome flag `app_paste_request` tells a viewer to
answer ONLY on request (`Compositor.paste_by_request`), or one paste gets two answers and the
second lands in the next paste's fd. No viewer attached = answered empty at once (never a hung
app); a legacy viewer attached = left to its old path. A viewer that leaves owing an answer has
it answered empty (`abandonPasteWaits`). A host offer (`offerSelection`/`offerPrimary`) cancels
the app's own selection source, and a replaced source is cancelled too; the GUI skips
re-offering while the host clipboard still holds its own mirror of the app's copy
(`clip_mirror`), so an app's rich selection is not cancelled for a text copy of itself.
`src/smoke_paste.zig` drives real `wl-paste`/`wl-copy` in smoke-mux.

## Cast playback sessions

(`SpawnReq.cast_path`; frames `play_control`=30 / `play_state`=94; welcome capability
`cast_playback:true`). The op set and the field each op carries are `wire.PlayCommand`
(`encode`/`decode`), the state schema is `wire.PlayState`; daemon, GUI and smoke-e2e all go
through those types, never a string literal of an op or state name. `Session.source` is a union
— `.pty` or `.cast` — and **nothing may assume `.pty`**: go through
`ptyPtr()`/`masterFd()`/`childPid()`, which degrade to null/-1 for casts. A cast session has NO
child process, keeper, PTY, shell integration or Wayland/audio/a11y hubs; client `.input` is
dropped, client `.resize` is ignored (the recording's dimensions win), and `rec_start` is
refused. Playback is timer-driven (`castTick`, the pulseTick shape) and output bytes flow
through the SAME ingestion path PTY reads use — `ingestBegin`/`ingestBytes`/`ingestFinish` in
daemon.zig, extracted from `drainSession`; never grow a second byte→events path. A cast is
UNTRUSTED input: `EventCollector.untrusted` skips the inline fetch for kitty `t=f`/`t=t`/`t=s`
APCs; Screen responses discard via the source-aware `sinkWritePty`. **A file-medium kitty APC
never crosses the wire at all, for ANY session**: `EventCollector.emit` inlines it to `t=d` or
DROPS it, because the receiving client resolves that path on ITS OWN filesystem and for `t=t`
UNLINKS it — a session on a remote host could otherwise delete a local file. `untrusted` is not
the gate for this (it is true only for casts, so every PTY session was exposed); it now only
decides whether the daemon bothers reading the file. The set {f,t,s} has ONE home,
`parser/kitty_image.isFileMedium`; the client reader (`grid/kitty_images.zig`) additionally
refuses those media outright unless `Manager.file_media` is opted in, which only the local
`replay` tool does — every GUI Screen is wire-fed, so a file-medium APC reaching one can only be
aimed at that host's disk. The cost is deliberate: a local `t=f` image over
`kitty_inline.MAX_RAW_BYTES` (10 MiB, sized so one inlined APC plus a whole drain fits
`wire.MAX_FRAME`, `comptime`-checked) is dropped rather than passed through, since the daemon
cannot tell which attached clients share its filesystem. A refusal is NOT silent and NOT leaky:
the first drop of a session is a `log.warn` naming the file, the reason and the cap (later ones
debug-gated), and `kitty_inline.rewrite` unlinks a `t=t`/`t=s` source on refusal as well as
success, since the client never receives a refused APC and would otherwise be the only thing
cleaning it up. `t=t` deletion, daemon- and client-side, honors the spec's safety rule: only a
path containing `tty-graphics-protocol` (`kitty_image.tempfileDeletable`) is ever unlinked. EOF
keeps the session ALIVE with its final screen (`state:"finished"`, never `sessionExited`); seek
resets parser + Screen and silently replays from file start in bounded chunks across ticks,
ending in one SNAPSHOT. Catch-up batches are bounded but output events are never dropped — when
behind, process a batch and re-tick immediately.

## Stale daemons self-upgrade when idle

**Only a NEWER build replaces a daemon** (`src/mux/upgrade.zig`). The welcome announces `build`
(git describe, a name), `version`, `build_time` (the NEWEST commit time in its history, because one
commit from a computer whose clock was ahead made every later build look older; 0 = not stamped by
git: a dev or tarball build, ordered by its version alone; absent = older than the announcement)
and `build_count` (the length of that history, for builds that share such a time). A client asks
only when `Build.mine` is newer, and puts its own order into `quit_idle`; the daemon
refuses whoever does not prove to be newer. Both halves are needed: up to 0.2.6 "another build"
meant "a stale build", so after an install the old windows and the new ones replaced each other's
daemon about once a second (`file_transfers` asks at EVERY connect, and each handover made the
other window connect again), and the old windows still ask today. A process asks one build at one
place a bounded number of times (`upgrade.Budget`: a remote host whose installed binary is the old
one comes back as the same build after every handover). `smoke_skew`'s reverse half sends what an
old client sends and must find the broker still there.

The welcome also announces the `quit_idle`
capability; `Conn.upgradeStaleIdle` sends one `quit_idle` frame to a daemon that advertises it,
and the daemon decides ATOMICALLY in that frame's dispatch
(`daemon_serve.handleQuitIdle`/`busyReason`: a live worker or session, a running/paused fs job,
a transfer, a debugger job or an open byte channel refuses with `ok:false`, else `.gone` to the
other clients and exit) — a session spawned between a client's probe and its request is refused,
never killed (`smoke_quit_idle.zig`, in both rigs, spawns one in exactly that window). A daemon
WITHOUT the flag gets the old probe sequence (`.list` + `job_list` over long-standing verbs,
then the ancient unconditional `.shutdown`), kept only for it and racy by construction. Runs at
GUI startup (`daemonnotice.atStart`, BEFORE the window spawns its own pane session — from
inside a running GUI the daemon is never idle) and in the browser's remote connect worker.
What a daemon answered is an `upgrade.Answer`, which puts the refusal of any build in plain words;
while something holds an older one, the window says so once and a thread asks again every 15 to
60 s. A build without a time cannot be ordered (a dev build, a tarball): it is not asked, only
named. A TERMINAL on another computer never asks: the handover would cut the connection of every
window that works there. `sketerm mux [host] handover` asks on purpose, with `by_hand`, which
skips the comparison and nothing else, so it works towards an older build too. A
daemon advertising `worker_handover` is asked to HAND OVER instead (`quit_idle
{"handover":true}`): it retires even while holding sessions, whose workers keep running and are
adopted by the replacement broker (`daemon_adopt.zig`, docs/lifecycle.md "Broker restarts");
only broker-held work (jobs, transfers, channels) or a non-adoptable worker refuses it. A BUSY
daemon without the flag is never bounced (its sessions are the user's work); the browser status
line reports it serving an older build. **Workers outlive their broker**: control EOF orphans an
adoptable worker instead of stopping it, so a broker stop that should END sessions must send
`'K'` (the run loop does, unless handing over) and empty the channel before it closes
(`daemon_control.controlDrain`): on Linux, closing over an unread datagram fails the worker's
next read before it sees the `'K'`, and an older worker then keeps its session. Harness cleanup
of orphans rests on the lifetime fence the workers keep. This is why "the fix didn't work on
<host>": a 2-day-old daemon serves 2-day-old code to every new client until something restarts
it.

## The per-user daemon runs in its own systemd scope (`src/mux/ownunit.zig`, docs/lifecycle.md "Daemon processes")

Left in the GUI launcher's unit, default `OOMPolicy=stop` answered one kernel OOM kill in any
pane by stopping the daemon, every session and the GUI; a scope needs `OOMPolicy=continue`
explicitly or it behaves the same. The move is asynchronous, so `ensure` waits for it BEFORE the
first fork, and it stays out of any daemon with `--socket` or a lifetime fence so rigs never
touch the user's systemd. `dist/test-mux-oom-unit.sh` proves it under a real user manager (run
by hand; pass `/usr/bin/sketerm-mux` to see a build without it fail).

## A daemon whose socket path was removed binds it again (`src/mux/relisten.zig`, docs/lifecycle.md "Runtime-dir removal")

logind deletes `$XDG_RUNTIME_DIR` at the last logout without linger; the daemon keeps listening
on the unlinked inode. Every second, and at once on SIGURG (`relisten.PROMPT_SIGNAL`, handled
through a `platform.Wakeup` in the poll set, never work in the handler), a broker re-binds a
missing path with `relisten.bindListener` (the one locked bind `Daemon.init` uses too) once the
socket dir's parent exists, and never takes over a path another live daemon answers; a worker
re-creates its adoption listener (`daemon_adopt.workerRelisten`). **Every autostart path calls
`relisten.reclaim` first** (`connectLocalAutostartAt`, `--proxy`, `--udp-listen`): orphans come
from `procinv` + `daemonSocket`, and only a daemon holding a locked
`$XDG_STATE_HOME/sketerm/mux-daemons/<pid>.json` (`F_GETLK` names its pid) is ever signalled.
**Never signal a daemon without that record**: older builds hold the user's shells, and the gate
(`relisten.supportOf`, unit-tested) is what keeps them safe; SIGURG's default-ignore disposition
is only the second line. The broker must never open its own record twice (closing any descriptor
drops a POSIX lock). Nothing here is wire-visible, so there is no capability flag.

## Tombstones (`src/mux/tombstones.zig`, capability `tombstones`)

The broker remembers why sessions ended (256 entries, 48 h, in memory): a worker sends `'T'`
(`tombstones.End`: `expired` from `ttlSweep`, `exited` with status/signal from `sessionExited`,
`closed` from a direct kill) BEFORE its session goes, a broker-forwarded kill sets `closed`
itself, and the record is written when the worker record is retired (`noteWorkerEnded`; no
reason known = `unknown`). Until then a killed worker is `dead` (attach and list no longer see
it) but not in the ring, so `tombstone_get` also answers from such a worker's `end`
(`endingWorker`): a client reconnecting in that window used to hear "no record".
A worker that a signal ended says nothing: `reason` stays `unknown`, which every client can read,
and `worker_signal` has the signal, with `crash_log` naming the record of a crash. The broker has
it from `waitpid`, or for an adopted worker, no child of its own, from that record
(`crashlog.recordedSignal`). A list of the whole computer names those sessions in `crashed`, with
what ran in them (`Daemon.crashed` keeps the worker records, 32 at most), so that one that is
missing from it is not taken for one that somebody ended.
`tombstone_get`/`tombstone_reply` (36/99, req-echoed, not attach-scoped) answer by lifetime id
first, else name; a worker answers `found:false`. `SpawnReq.title` is a fixed `list` title (an
MCP agent's name), ignored by older daemons.

## Foreground signals (`fg_signal`/`fg_signal_reply`, 37/100, capability `fg_signal`)

Attach-scoped, req-echoed: the worker answers with the terminal's foreground process group
(`tcgetpgrp` on the master), its program name and whether that group is the session's own child,
and signals it (`query|int|quit|term|kill`, `kill(-pgrp, sig)`) only when it is NOT the child.
The child leads its own group (setsid), so "fg == child" means nothing else is in front; a child
without job control (`ssh -tt`, `sh -c`) is always in front of what it runs, which is why the
frame cannot kill the session by accident and why a plain-ssh client never relies on it. A
view-only attachment may query but never signal (`drivesTerminal`). MCP `term_interrupt` is the
consumer; an adopted older worker leaves it unanswered, so the client bounds its wait.

## The computer and its sessions in the `.list` reply (capability `machine_facts`)

A window over many computers polls `.list` on one kept connection per computer, every few
seconds. The broker answers on the thread that serves everything else, so a fact that could wait
for a disk, a server or another process is not asked for; it stays null, and null reads "the
system does not say", never 0. The schemas are `wire.Machine`, `wire.SessionInfo` and
`wire.SessionAssistant` (re-exported by `mux_cli`), every member with a default, so a reply from
either side of a version step parses.

**`machine`** (`src/mux/machinefacts.zig`, kept between replies in `Daemon.machine`):
`hostname`, `os`, `boot_ms`, `daemon_ms`, `cores`, `load_x100` (1, 5 and 15 minutes, times 100),
`cpu_pct`, `mem_total`/`mem_available`, `swap_total`/`swap_free`, `disk_total`/`disk_free` (bytes),
`ip`.
- `boot_ms` identifies a run of the computer: equal means it did not restart. Asked anew it would
  move whenever the wall clock is set, so it is computed once and kept in `<socket>.boot` beside
  the kernel's boot id and the start of process 1; a broker that takes over reads it there. A
  container has the host's kernel, so process 1 is also what tells when a container started.
- `cpu_pct` is the busy share between the last two samples, at least 1 s apart and shared by
  everyone who asks; null until there are two.
- The disk is the one the user's home is on, looked at every 10 s. `statvfs` on a dead network
  mount hangs for minutes, and so does any lookup inside it, so the path is followed one part
  at a time and each part is checked against the mount table (`util/mounts.zig`) BEFORE it is
  touched; anything but a `LOCAL_FS` leaves the numbers null. A file system missing from that list
  is a line to add, not a reason to turn the list around.
- `ip` is the address of the interface the default route uses, IPv4 before IPv6, never a loopback
  or link-local one, and "" when that leaves none. It is looked at with the disk, from what the
  kernel keeps: no name is looked up and nothing is sent. Linux reads the main table
  (`/proc/net/route`, then `ipv6_route`), so under a VPN that has its own table or takes the
  internet in two halves it stays the address on the network the computer is in. macOS connects a
  datagram socket and asks which address it got, which is the VPN's there. `ip` has no capability
  flag: a daemon from before it leaves the member out, which reads as "" and shows nothing.
- macOS answers through sysctl, `getloadavg` and `host_statistics`; none of it has been read on
  real hardware yet.

**Per session**: `program`, `command`, `argv`, `started_ms`, `user_title`, `assistant`.
- `program` is what has the terminal, "" while the session's own shell waits for a command, and
  for an app session. `src/mux/foreground.zig` is the one home of the name, also for
  `{{ PROGRAM }}` and `fg_signal`: the terminal knows a process group, and its leader is often
  only a starter. A script goes by its file, `node cli.js` by its package, `sudo` and `sh -c` by
  what they run, and a shell script that a program took the terminal over from (raw mode) by that
  program, which is how a `claude` behind a wrapper reads `claude`. The worker looks at every
  tick, at most twice a second, and pushes a change in `'M'`. A quiet worker's tick is 5 s, so a
  change nothing printed announces shows that late; one that a typed command causes shows after
  half a second, because a worker is not quiet until it looked `SETTLE_MS` after the last output
  (a shell prints the end of the line first and starts the command after). A command line is read
  twice per process and never again: the read waits for the process's memory map, which a
  program stuck on a dead mount holds.
- `command` is the line typed at the prompt of the session's own shell that still runs, to be
  typed again after a restart. That makes a wrong line worse than none: "" is "nothing runs" and
  "not known for sure" alike, and a line over 1 KiB, with a control character other than a tab or
  a newline, or that is no UTF-8 is not known (never cut). Shells tell it with the mark for a
  command that starts: `OSC 133;C;cmdline_url=<percent-encoded>` (fish 4 by itself, and sketerm's
  script for older ones), `OSC 133;C;cmdline=<%q>` (kitty's form; sketerm's scripts for zsh and
  bash) and `OSC 633;E;<escaped>` before `633;C` (VS Code's). bash hands the line to no hook, so
  the script reads its last history entry, and says nothing when that is not this line
  (`HISTCONTROL`, `HISTIGNORE`, `set +o history`).
- **A mark does not say who printed it.** A shell inside the shell, the far side of ssh and a log
  on screen print the same ones, and Claude Code prints `133;A`, `C` and `D` at each turn, so "from
  C until the next D or A" would lose the line of every session that matters. The terminal knows
  who is in front (`Foreground.front`: the own shell, or which of its jobs), so
  `src/mux/shellcommand.zig` only collects marks while output is parsed, and judges them together
  once nothing is left to read (`Daemon.judgeCommand`, in the drain and at each look at the
  program). Marks read with the same job in front change nothing; the line ends when the shell is
  back in front and marks its prompt. A reset or the alternate screen does not end it, which is
  why the tracker is the session's and no part of `Screen`, a snapshot or an event.
- Where the marks allow two readings `command` is "" until the next prompt: a line typed ahead
  whose prompt and start were read at once, or a shell that lost its marks (`exec bash --norc`; a
  prompt that was replaced), told by its line editor having the terminal while a line "runs".
  A shell that marks nothing never has one, whatever its programs print. `fg` is listed as the
  line of the job it brings back. The test `World` in that file plays shells, jobs and readings at
  random against these rules; change them only with it.
- `argv` (`shell.listedArgv`) is what the session was spawned with, without the wrapper around
  an agent, and empty for the account's own shell in each way a client asks for that: no argv,
  the shell's path, the ssh launcher. It is cut at 4 KiB, the last member then ending in an
  ellipsis: the `'D'` record it travels in must fit the receive buffer of every broker that can
  adopt the worker, and those of old builds do not grow. It and `started_ms` ride `'Y'` and `'D'`,
  once each, not `'M'`.
- `assistant` is the peer `daemon_peers.remap` found in the session's process tree (`Told`), so
  any address counts, but only this host's. `app` is what its server registered (`claude-code`,
  not `claude`), `state` a `vocab.PeerState`. A session whose server stopped keeps its assistant
  while its hooks report (`no_mcp`), with the state they gave last; `Told.last` remembers which
  peer that was.
- `assistant.conversation` is what its conversation is resumed by (`claude --resume <id>`): eight
  sessions in one folder have one "last" conversation. It is the `session_id` that Claude Code
  gives its hooks and its status line, by the road of the other presence facts
  (`agentwait.Presence`, `mcp_peer.applyPresence`, `peermail.RegisterReq`; without a server
  `HookPresence`), null at each step meaning "not said". The newest report counts, `SessionEnd`
  excepted: it names the conversation that is over. A new server of the same client keeps what is
  known, another client starts unknown. Only a `vocab.validConversationId` is taken, since it ends
  up on a command line. opencode's is not known: its plugin sees the session of a tool call, which
  may be a subagent's.
- `assistant.note_age_ms` is how old its note is by its own computer's clock; null without a note,
  and from a daemon that does not tell.
- An older worker sends none of these after it is adopted: the defaults. `command` lives in the
  worker and rides `'M'`, so it outlives its broker.

**On an attached connection** (`src/mux/daemon_hostlist.zig`, capability `host_list`) a plain
`.list` is answered by the session's worker, which knows its own session only: `machine` and
`assistant` are null there. With the payload `{"scope":"host"}` the worker asks its broker (control
`'L'`: request id, the client's protocol), and passes on the very reply a client of the broker
would get, so a GUI needs no second connection, often a second ssh login, to see the computer it is
already on. That reply says `"scope":"host"`, as every reply of a broker does, and only that member
proves it: an older worker ignores the payload, and one without a broker, or without an answer
within `WAIT_MS` (3 s), lists its own session with no `scope`. The answer comes back as `'l'`
datagrams of at most `CHUNK` bytes (id, number, count): a list outgrows one datagram, and 0 chunks
means the broker has none, as for a list over `REPLY_MAX` (4 MiB). The broker sends without
waiting and keeps the rest in `Worker.list_answer` for the next ticks, 10 ms apart, until the
worker's patience is over anyway. A worker asks one question at a time, those who ask meanwhile
share its answer, and they are remembered by `Client.id`, since a client may be gone by then.

## Peers (`src/mux/peermail.zig` store + wire bodies, `daemon_peers.zig` wiring, capability `peers`)

Frames 38-41/46/101-104 (46 = `peer_hook_presence`: a hook whose own server is gone reports to
the broker, matched to the address by the server's registered `client_pid`; capability
`peer_hook_presence`), NOT attach-scoped, broker only (a worker answers `.err`). The table is
keyed by `Client.id` and ended in reap phase 2; every message sits in its recipient's mailbox
until `peer_ack`, pushed at most once per connection, so a reconnect redelivers under the same
ids. Durable mailboxes persist as
`$XDG_STATE_HOME/sketerm/peermail/<socketNamespace>/<address>.jsonl`; TTL is
`peer_mail_ttl_hours` (`SKETERM_MUX_PEER_TTL_MS` in rigs), swept from reap. **A message past its
TTL is not thrown away** (`Store.dueOf`, capability `peer_late_mail`; until December 2026 it was,
and the notice of that cost the same wake as the message): its live session is pushed it again
without `quiet`, or its sender hears `expired` with `kept` and it stays `LATE_KEEP_MS` as slow
mail. The recipient's daemon decides; the version of the session's server only decides how the
wake reaches it (`RegisterReq.wakes_held`). Clients go through
`peerclient.Peer`, which keeps pushes that arrive while it awaits a reply. **Federation**
(`peerlink.zig`, capability `peer_federation`, frames 42/43/105): only a `peer_hub` broker
dials, from a forked dialer child that hands the welcomed fd back (a blocking `connectRemote`
must never run in the poll loop); a member trusts a connection that completed `peer_hub_hello`
like any same-user client (the socket is private to the user; no OS-specific check) and takes
relays only on it. Per-host outbound mail is a peermail `Route` box (`+<domain>`), removed only
on the far `stored` answer; only the hub rewrites addresses. A link that is not up carries one
`vocab.PeerLinkWhy` (plus detail and the next dial) set by `peerlink` where it fails, through
`Store.linkWhy`/`linkDialing`; the dialer child classifies its own failure (`peerlink.dialWhy`)
because the transport's notes (`sshUnreachable`, `sshSaid`, `routeFailure`) are thread-locals of
that child. **Who holds a link is `peerhold.zig`'s one rule** (`Store.admit`, asked by every
hello handler BEFORE it answers or attaches): the same daemon `instance` replaces its own link,
another one is refused (`.err` `link_held`, `PeerLinkWhy.taken`, retried after `HELD_RETRY_MS`),
a holder without an instance or beats is replaced as before; liveness is `peer_link_beat` (frame
47, capability `peer_link_beat`, only to a far side that said `beat`) plus `Store.beat`'s
silence bound, and replacement/silence go out as `Out.hangup` so the owner (a client, or a
dialed `Links` entry) closes it. Never add a second "newest link wins" path: that rule is what
made two daemons of one host evict each other every 2 s. **Peer settings change in a running
daemon** (`peer_reload`, frame 52, capability `peer_reload`; `daemon_peers.handleReload`): the
client that wrote config.conf says so, the daemon watches and polls nothing. `Links.follow` keeps
the very `Link` both settings have and closes the rest, `Store.configure` does the same for the
routes, whose boxes stay. A link's connection ids are never used twice (`Links.next_id` survives an
emptied `Links`), since `Stored.delivered_to` tells by them what a link was given. **Aliases**
(capability `peer_alias`)
live in `peermail.Store` alone, kept with the address in `<address>.meta.json`: a requested alias,
else the session's own name, else its title, else its folder (`defaultAlias`, over what
`daemon_peers.sessionNames` offers: never an OSC title or a `sessname`-minted name). `AliasFrom`,
stored beside it, says what moves it: a rename moves one made of the name, nothing but another
request one that was asked for, a retitle none. A rename is told by `Box.alias_of`, the slug the
alias was made of, since the alias itself can have a suffix. An address whose worker is not known
yet is offered null, which decides nothing: a broker that just took over would otherwise take every
session for unnamed. The aliases an address gave up (`Box.former`, 8, `PeerInfo.former` in the
presence) still reach it until somebody has them; the `Moved` ring is for ADDRESSES that yielded,
in memory only. A grant of another base than the peer's alias is stale (the session was renamed
meanwhile) and dropped on both sides. A LIVE holder forces the next suffix, a
gone holder's alias is resumed and its mailbox and subject move (`yieldBox`). The hub is the one
authority across hosts: members assign from their last view and take the hub's `grants`; never
add a second registry or a second slug rule (`peeraddr.slugify` is the one).

**Taking a message back** (`peer_retract`, frames 50/51/107/108, relays `retract` and `fate`,
capability `peer_retract`). `retracted` is a promise, so only whoever could still show a message
may give it: this broker while it never left its mailbox; once pushed, the server that has it,
asked with `peer_recall`, which answers from its one `Mailbox`; over a link the far broker, asked
on the connection that carried the mail. Everything else is `not_confirmed` with a reason.

- **The ledger never decides what happens to an ordinary message** (`peerledger.zig`, `<mail
  dir>/+sent.ledger`, one line per change). The delivery path asks it one thing, `isBack`: has
  somebody asked THIS message back? It does so in two places, where a message can come in again:
  `takeMail` and the load. A message that nobody asked back is stored, pushed, relayed and dropped
  the same way when its entry is missing, wrong or from an earlier stay of its session here;
  against showing one twice there is the older `Store.seen` alone. Everything else in an entry is
  for the answer: its `State` (`waiting` here, `outbound`, `read`, `gone`), and who `Had` it
  (`nobody`, `one` process or far broker, `unclear`).
- **What is asked back leaves every mailbox at once** (`takeBack`, `forget`), before anybody is
  asked and whatever the answer will be, so there is nothing to hold back afterwards. The mailbox
  files are as before: an older daemon reads and writes them, and ignores the ledger. An answer
  `retracted` waits until the ledger is synced (`Ledger.saved`), once for all recipients of a
  message.
- **In doubt `unclear`.** An older daemon, a server without `RegisterReq.recalls`, two running
  processes that had the same mail, or a message that came in again make it so, and an `unclear`
  one is never answered `retracted`. At load, a message that did not end and is in no mailbox
  becomes `unclear` too: an older daemon ran in between (`doubtMissing`).
- **A closed connection does not say that a server ended**; its process does (`Options.procs`, pid
  and start time). A server without a daemon notes what it shows in `<address>.shown`
  (`SelfInfo.shown_file`, `mcp_peer.noteShown`), and `unseen` reads that AFTER it saw the process
  gone (one that cannot be read is no proof: `noteLeft`). Without this a server that showed a
  message during a daemon restart and then ended would leave it as unread. The note is for the
  answer too: the next server is given the message as before.
- **A wish is kept** (`Entry.wanted`) while whoever may have the message cannot be asked, and
  `settleWanted` (sweep, a registration, a link that is up) asks once per connection. What a far
  computer still has to give back is never forgotten, neither by age nor past `peerledger.MAX`.
  `settle` is the one way a message is taken back and `end` the one place where one ends, which
  tells whoever asked and the computer it came from (a `fate` goes out unasked, so the list of what
  waits stays true).
- **Nothing of it goes to an older side**: frames 50 and 107 only with the welcome flag,
  `peer_recall` only to a server that registered `recalls`, the relays only to a far side whose
  hello or welcome said so. `smoke_skew.zig` runs both directions against real old daemons.
- **Three limits are left as they are**: a detached shell of an assistant (`setsid`, an orphan) is
  not found by `sessionOf` and counts as the user; whoever registers a closed session's name or
  alias inherits what it sent; and what a daemon of 0.2.7 or older handed to a server that still
  runs may be answered `retracted`.
- `peerretract_test.zig` runs all of it as whole computers, in chosen orders and in random ones,
  and checks after every step that nothing answered `retracted` was or is shown, and that no
  message is lost that nobody asked back, with sessions that move and daemons killed between the
  ledger and the mailbox.

## Session identity and durable-job namespace compatibility

Every lifetime gets a random 128-bit lowercase-hex `origin_id`; `origin_name` is the immutable
spawn name. A session answers to its current mutable name AND to `origin_name` (a child that
captured `$SKETERM_SESSION` before a rename can still attach) and to nothing else — there is
deliberately no alias history, because an unbounded set of names one session routes under is a
hazard, not a feature. The ID crosses the broker's spawn, the worker handoff, worker-ready
validation, list/session metadata, panel-only attach, and `SKETERM_SESSION_ORIGIN_ID`. An attach
may carry that ID as a lifetime fence; broker and worker both refuse a matching name whose
current ID differs, and every reconnect attach requires it. `attach_identity` advertises the
additive identity-first GUI handshake: a panel-capable GUI requests `identity_first`, receives
`session_meta` before the initial snapshot, and passes that identity into Terminal construction;
clients that do not request it retain snapshot-first ordering. **The broker is the rename
authority**: it renames its own record and sends the worker one `R` with the new name; a worker
forwards an attached client's request as `N` and answers that client from the broker's `n`
result. No two-phase transaction, no alias cap, no kill-on-missing-ack — the broker's record is
what routes, so a worker that misses the `R` only shows a stale display name. Broker/worker
control datagrams are plain `sendmsg`; the one whose loss a client can see is the `A` client-fd
handoff, and that failure is reported to the client instead of dropping the descriptor. On macOS
a handed-over socket can also die unread, so the broker holds a copy until the worker's `H`
(`Worker.holdInTransit`, docs/lifecycle.md "Broker restarts"); any new code that passes a socket
and closes its own copy needs the same. A closed peer is reported there once, to a send as well as
a receive, so code that polls a control channel also asks `platform.controlPeerGone`. A newly
forked worker must close every inherited broker descriptor, or its duplicate can suppress client
EOF. The listener exports a physical canonical absolute socket path, resolving symlinked
existing parents while preserving a nonexistent leaf. Fs-job journals live under
`$XDG_STATE_HOME/sketerm/fsjobs/<hash of that path>`; startup still adopts the pre-state-dir
socket-sibling namespace (`migrateLegacyFsJournals`, state an older daemon wrote) and nothing
else (a journal is cheap to lose and impossible to half-migrate if the rename is the only
commit).

## Panel routing is one compatible presenter per session attachment, no binding

The daemon delivers a panel request for session S to the earliest still-attached GUI whose
negotiated `panel_rpc` is at least the panel-only requester's required version. A v1 requester
therefore keeps working through a v2 daemon with v1 or v2 presenters, while a v2 requester never
reaches a v1 presenter. There is deliberately no requester-to-presenter binding and no
stickiness: when a presenter detaches or dies, the next request simply selects whichever
compatible attachment is present then, so a GUI restart is picked up by the very next call with
no invalidate dance. A request that the presenter which leaves never took up goes to that next one
as well: one that was still queued for it, and every unanswered one when its `detach` says
`panels_unseen`. The GUI says so when it exchanges a session's ssh connection for UDP: it waits
until it has answered what it read (`Terminal.upgradeWaits`), then lets go of the old connection.
Before that, a panel that was asked for in that moment was lost, and the assistant was told not to
ask again. During that wait the screen gets ahead of the snapshot which the new connection
attached with, so it is kept, and what the new connection repeats is dropped by its number
(`Remote.replay_seq`): applied again, it rang bells and answered the program a second time. No
compatible attachment at all fails the route pre-delivery with `no_compatible_gui` (resend-safe).
The GUI registry keys relayed panels by the immutable session `origin_id` alone, not a Terminal
pointer: duplicate viewers share panels, one viewer's reconnect/close cannot close the scope, and
permanent last-viewer teardown does. GUIs that never negotiated panel_rpc remain terminal viewers
but are not compatible presenters.
