//! Mux wire format: framing + Event (de)serialization.
//!
//! THE compatibility surface between sketerm-mux daemon and clients
//! (possibly different builds on different hosts). Rules:
//!   - little-endian, length-prefixed frames and payloads
//!   - frame tag values are append-only; readers skip unknown frames
//!   - the legacy event stream is frozen because events lack lengths
//!   - optional features use independent frames/capabilities, not a
//!     mandatory core-version bump
//!
//! Pure code, no GTK, no sockets — unit-tested headless.

const std = @import("std");
const reflect = @import("../util/reflect.zig");
const Event = @import("../parser/event.zig").Event;
const framing = @import("../util/framing.zig");

/// Version 2 adds the byte-channel frame envelope. Individual channel
/// kinds remain gated until the profile that defined their payload.
/// Version 3 adds the file-transfer frames (file_*):
/// the GUI streams a local file to the daemon, which writes it into
/// the session shell's working directory — so "upload to remote"
/// works over any transport (local/SSH/UDP) with no shell help.
/// Clients advertise their newest protocol and daemons only emit
/// features they implement. A client may accept older daemon versions
/// whose snapshots and channel state it can still decode.
/// Version 4 widens the snapshot frame header from [seq:u64] to
/// [seq:u64][app:u8], so an attaching client learns whether the
/// session is a forwarded GUI app (`sketerm app`) and can hold the
/// pane open on app exit instead of detaching to a shell.
/// Version 5 moves the Wayland compositor brain into the daemon:
/// wayland_native channels broadcast to every attached client
/// (passive replicas), viewers drive input via seat-intent pipe
/// units, and attach replays pool bytes + a state_sync unit so app
/// windows survive detach/reattach (durable GUI apps).
/// Version 6 extends the native-channel state_sync blob with complete
/// linux-dmabuf plane metadata. Daemons gate that state on the selected
/// profile while newer clients retain older state decoders.
pub const PROTO_VERSION: u32 = 6;
/// Protocol 1 shipped with three indistinguishable snapshot revisions, so a
/// current daemon cannot safely choose a snapshot for an unmodified v1 client.
pub const MIN_SERVER_PROTO: u32 = 2;
pub const NATIVE_STATE_PROTO_VERSION: u32 = 6;
pub const LEGACY_NATIVE_STATE_VERSION: u8 = 6;
pub const NATIVE_STATE_VERSION: u8 = 12;
/// State-sync version a replica needs to parse a session whose
/// compositor advertises modifier-backed dmabufs.
pub const DMABUF_MODIFIER_STATE_VERSION: u8 = 7;
/// ... and one advertising linux-dmabuf v4 feedback objects.
pub const DMABUF_FEEDBACK_STATE_VERSION: u8 = 8;
/// ... and one whose app used a core request added after v8
/// (wl_compositor/wl_shm/wl_data_device_manager release, wl_fixes,
/// wl_surface.get_release).
pub const CORE_BUMP_STATE_VERSION: u8 = 9;
/// ... and one whose app bound an xdg-foreign global (zxdg_exporter_v2
/// / zxdg_importer_v2 are absent from a v9 replica's tables).
pub const FOREIGN_STATE_VERSION: u8 = 10;
/// ... and one whose app bound xdg_wm_dialog_v1 (neither
/// xdg_wm_dialog_v1 nor xdg_dialog_v1 exists in a v10 replica's
/// tables, so the bind alone kills it). v11 also carries the
/// per-surface modality flag.
pub const DIALOG_STATE_VERSION: u8 = 11;
pub const WINSTREAM_PROTO_VERSION: u32 = 5;

/// Select the newest core profile both advertised ranges share, or zero.
pub fn negotiateProtocol(peer_min: u32, peer_max: u32) u32 {
    const selected = @min(peer_max, PROTO_VERSION);
    return if (selected >= @max(peer_min, MIN_SERVER_PROTO)) selected else 0;
}

/// `stream_reply.why` of a `public` stream refused for where it would have gone.
pub const STREAM_NOT_PUBLIC = "not_public";

/// Frame types. Append-only.
pub const FrameType = enum(u8) {
    // client → daemon
    hello = 1,
    attach = 2,
    spawn = 3,
    input = 4,
    resize = 5,
    detach = 6,
    list = 7,
    kill = 8,
    // client → daemon (continued; append-only)
    shutdown = 9,
    rename = 10,
    // File upload (client → daemon). A transfer is a JSON `file_open`
    // (name + size), a run of `file_data` chunks ([u32 xfer | bytes]),
    // then `file_close` ([u32 xfer]). The daemon answers each with a
    // JSON `file_reply` carrying cumulative-written for flow control.
    file_open = 11,
    file_data = 12,
    file_close = 13,
    // File download (client → daemon): JSON `file_get` ({xfer, path}).
    // The daemon answers `file_reply` "ready" (with size + basename),
    // streams `file_data` chunks the OTHER way (daemon → client), then
    // `file_reply` "done". `file_data` is thus bidirectional — the
    // receiver's context (upload vs download xfer) tells the directions
    // apart.
    file_get = 14,
    // Remote directory browse (client → daemon): JSON `file_list`
    // ({xfer, path}). The daemon answers `file_listing` (a JSON
    // directory listing) so the GUI can offer a remote file picker.
    file_list = 15,
    // Installed-app discovery (client → daemon): empty payload. The
    // daemon scans its own $XDG_DATA_DIRS/applications/*.desktop and
    // answers `app_listing`, so a client can offer a launcher for the
    // apps on the session's host (the remote, over SSH/UDP).
    app_list = 16,
    /// AT-SPI request for the attached app session. Empty payload (or
    /// {op:"tree"}) = tree walk; {op:"action"|"set_text"|"set_value",
    /// id, index?/text?/value?} performs the op on one node. Answered
    /// with app_a11y_tree ({tree}, {ok:true}, or {error}).
    app_a11y = 17,
    /// Start recording the ATTACHED session's raw PTY output as an
    /// asciicast v2 file on the daemon's host. JSON { path }.
    /// Answered with ok / err. Recording survives detach; a second
    /// rec_start replaces the previous recording.
    rec_start = 18,
    /// Stop the attached session's recording. Empty payload; ok/err.
    rec_stop = 19,
    /// Search the ATTACHED session's scrollback + live grid. JSON
    /// { pattern, max? } (case-insensitive substring). Answered with
    /// `search_hits`. Attach-scoped so it reaches the worker that
    /// owns the Screen in broker mode.
    search = 20,
    /// Open a TCP forward: JSON { port } — the daemon connects to
    /// 127.0.0.1:port ON ITS HOST and answers with a `chan_open`
    /// (kind tcp_forward) owned by the requesting client; raw bytes
    /// then flow as chan_data both ways. No attach required.
    forward_open = 21,
    /// Fetch lines from the ATTACHED session's indexed log ring
    /// (escape-free PTY output, one monotonically-increasing id per
    /// line). JSON { tail?, from_id?, id?, max_chars? }; answered
    /// with `log_data`. Attach-scoped so it reaches the worker that
    /// owns the Session in broker mode.
    log_get = 22,
    /// File-service control op (fsserve). JSON { req, op, ... } where
    /// op selects the verb (open_view/close_view/list/stat/read/
    /// mkdir/rename/delete/symlink) — extending the service is a new
    /// op string, not a new frame type. NOT attach-scoped: served by
    /// whichever process owns the client connection (the broker, in
    /// broker mode — fs clients never attach). Every op is answered
    /// by `fs_reply` frames echoing `req` (listings arrive as a chunk
    /// run, `more:true` until the last), reads additionally stream
    /// `fs_data`. A directory VIEW (open_view) stays subscribed:
    /// daemon-side inotify pushes `fs_delta` until close_view / the
    /// client disconnects. This is the file browser's daemon surface
    /// (src/ui/browser/CLAUDE.md).
    fs_op = 23,
    /// File write (fsserve), binary — the one fs verb whose payload
    /// is bulk bytes: [u32 req][u64 off][u8 flags][u16 path_len]
    /// [path][data]. flags bit0=create bit1=truncate bit2=append
    /// bit3=exclusive. With capability `fs_create_mode` also bit4=a u32
    /// with the permissions of a file it creates stands before the data,
    /// bit5=the writer opened the file before it became read-only.
    /// Answered with `fs_reply` { req, written }.
    fs_write = 24,
    /// Controller-lease request for the ATTACHED session's Wayland
    /// seat: JSON { op } where op ∈ acquire|release|takeover.
    /// `acquire` only succeeds while nobody holds the lease;
    /// `takeover` evicts the current controller. Answered by a
    /// `control_state` broadcast (never an ok/err — the state IS the
    /// answer, and every viewer needs it anyway). `acquire`/`takeover`
    /// also end a `view_only` attach: that is how a watcher takes control.
    control_req = 25,
    /// Mint a sibling UDP listener on the daemon's host, so a NEW
    /// client can reach this daemon over UDP without its own ssh
    /// bootstrap (connection-ticket brokering). JSON { range? }
    /// (optional "lo:hi" port pin, like --udp-port). Answered with
    /// `udp_ticket`. Only sent to daemons whose welcome advertises
    /// `udp_ticket:true` — older daemons would answer `.err`, which
    /// a multiplexed GUI connection could misattribute to another
    /// pending request.
    udp_ticket_req = 26,
    /// Ask an IDLE daemon (no sessions, no running jobs or transfers)
    /// to exit so the next connect autostarts the freshly deployed
    /// binary. JSON { handover?, version?, build_time?, build_count?, by_hand? };
    /// answered `.ok` { ok, error? } — ok:false = busy, or the client did
    /// not prove with version, time and count that its build is newer and
    /// no person asked (`by_hand`; upgrade.zig; until
    /// 0.2.6 no client sent them), and nothing happens. Only sent to
    /// daemons whose welcome advertises `quit_idle:true`; older daemons
    /// never see the frame.
    quit_idle = 27,
    /// Spawn a language server NEAR THE FILES (on this daemon's host)
    /// and bridge its stdio as a byte channel. JSON { req, dir,
    /// servers: [{name, command, args, root_files}] } — an ordered
    /// candidate list from the CLIENT's config; the daemon picks the
    /// first whose command resolves on ITS PATH, resolves the workspace
    /// root by walking `dir` up for `root_files` markers on ITS
    /// filesystem (falling back to `dir`, same semantics as the local
    /// client), spawns it, and answers `chan_open` (kind lsp) +
    /// `lsp_reply`. Raw Content-Length-framed JSON-RPC then flows as
    /// chan_data both ways — the daemon never parses it. NOT
    /// attach-scoped (like fs_op): served by whichever process owns
    /// the client connection. Only sent to daemons whose welcome
    /// advertises `lsp:true`.
    lsp_open = 28,
    /// Debugger request against the ATTACHED session's own child (the
    /// daemon IS its parent, so it can grant a tracer what a caller in
    /// another process tree cannot get past Yama). JSON
    /// { op:"backtrace", timeout_ms? }. Answered with `app_debug_data`.
    /// Attach-scoped: served by the worker owning the session.
    app_debug = 29,
    /// Playback control for the ATTACHED cast-playback session. JSON
    /// { op, ms?, speed?, on? }; the ops and the field each one carries
    /// are `PlayCommand`, the one home both ends encode and decode with.
    /// Silently ignored for PTY sessions and by older daemons — only
    /// sent when the welcome advertises `cast_playback:true`. Answered
    /// by a `play_state` broadcast, never ok/err.
    play_control = 30,
    /// Correlated native-panel RPC request with [u64 id little-endian]
    /// [opaque JSON], rewritten to a daemon route id for one presenter.
    panel_request = 31,
    /// Web-store op (browsing history / bookmarks / per-site settings
    /// persisted on the DAEMON's host, so browsing state follows the
    /// host you attach to). JSON { req, op, ... } where op selects the
    /// verb (history_add/history_title/history_query/history_delete/
    /// history_clear/bookmark_add/bookmark_remove/bookmark_update/
    /// bookmark_list/history_import/bookmark_import/site_get/site_set)
    /// — extending the store is a new
    /// op string, not a new frame type (the fs_op shape). NOT
    /// attach-scoped: served by whichever process owns the client
    /// connection. Answered by `web_reply` echoing `req`. Only sent to
    /// daemons whose welcome advertises `web_store:true` — an older
    /// daemon would answer `.err`, misattributable on a multiplexed
    /// connection.
    ///
    /// The profile ops (profile_open/profile_ensure/profile_list/
    /// profile_touch/profile_retire, each with `instance` and answered
    /// by `web_reply`) ride the same frame but are gated on the
    /// SEPARATE `web_profiles` welcome capability: they move the
    /// headless browser-profile store's flock and id allocation into
    /// the daemon, so N concurrent MCP clients of one instance share
    /// one store instead of the second being refused. Served ONLY by
    /// the broker — a worker answers with a described error, because
    /// the store is process-exclusive and the broker is the process
    /// that outlives every client.
    web_op = 32,
    /// Open a TCP stream to an ARBITRARY host:port FROM the daemon's
    /// host, with the hostname resolved at the daemon's end (remote
    /// DNS). JSON { req, host, port }. Answered with `stream_reply`
    /// echoing `req` and, on ok, a `chan_open` (kind tcp_forward) whose
    /// raw bytes flow as chan_data both ways — the egress primitive
    /// behind per-container "browse via server X". Unlike `forward_open`
    /// (loopback-only, port-only) this reaches any host the daemon can.
    /// Only sent to daemons whose welcome advertises `stream_open:true`.
    ///
    /// `public:true` (only to `stream_open_public:true`) lets the daemon
    /// connect to public addresses and nothing else (`util/publicdial.zig`,
    /// judged on its host); a name with none is refused with `why`
    /// `STREAM_NOT_PUBLIC`.
    stream_open = 33,
    /// Spawn a `sketerm-webengine` browser helper ON the daemon's host
    /// and bridge its protocol socket as a byte channel — the remote
    /// browsing primitive: the helper renders where the daemon runs and
    /// its frames ride the mux wire in-band (the helper is launched
    /// with `--frames-inline`, so no descriptor ever needs to cross).
    /// JSON { req }. Answered with `web_helper_reply` echoing `req`
    /// and, on ok, preceded by a `chan_open` (kind web_helper) whose
    /// chan_data is the raw helper protocol byte stream, 1:1 with the
    /// requesting client. The helper DIES with the channel (client
    /// disconnect included), exactly like an lsp child. NOT
    /// attach-scoped: served by whichever process owns the client
    /// connection. Only sent to daemons whose welcome advertises
    /// `web_helper:true` — an old daemon would answer `.err`,
    /// misattributable on a multiplexed connection.
    web_helper_open = 34,
    /// CONNECT to a browser helper already serving on THIS host and
    /// bridge it exactly as `web_helper_open` bridges a spawned one:
    /// how a GUI observes a REMOTE assistant's browser (capability
    /// "observe" on the helper wire) through the assistant's daemon.
    /// JSON { req, session }: `session` names the assistant's web
    /// session, resolved to the helper socket through the `web*.json`
    /// presence files beside the daemon's own socket (the MCP
    /// instance layout, `src/ipc/webdrive.zig`); an empty session
    /// means the direct route's `web.sock`. Answered with
    /// `web_helper_reply` + `chan_open` like the spawn form; the
    /// channel closes when either side does and kills no process.
    /// Only sent to daemons whose welcome advertises
    /// `web_helper_connect:true`.
    web_helper_connect = 35,
    /// Ask the daemon why a session ended (`tombstones.Query`: name and an
    /// optional lifetime id). NOT attach-scoped: the broker keeps the
    /// record. Answered by `tombstone_reply`. Only sent to daemons whose
    /// welcome advertises `tombstones:true`.
    tombstone_get = 36,
    /// Query, or signal, the foreground process group of the attached
    /// session's terminal (`FgSignalReq`). Attach-scoped; a view-only
    /// attachment may query but never signal. Answered by
    /// `fg_signal_reply`. Only sent to daemons whose welcome advertises
    /// `fg_signal:true`.
    fg_signal = 37,
    /// Peer frames (`peermail.zig` bodies), all NOT attach-scoped: the
    /// broker keeps the peer table, a worker refuses them with `.err`.
    /// Only sent to daemons whose welcome advertises `peers:true`.
    /// Announce this connection as a peer (`peermail.RegisterReq`); re-sent
    /// whenever a field changes, ended by the connection closing. Answered
    /// by an unsolicited `peer_list` with req 0 carrying `self`.
    peer_register = 38,
    /// Every known peer (`peermail.ListReq`); answered by `peer_list`.
    peer_list_req = 39,
    /// One message (`peermail.SendReq`); answered by `peer_send_reply`.
    peer_send = 40,
    /// Ids handed to the client (`peermail.AckReq`); no reply.
    peer_ack = 41,
    /// Federation (`peermail.HubHello`), sent by a peer hub's link right
    /// after the welcome, only to daemons advertising `peer_federation`;
    /// on a call-in link the hub sends it back as the answer to
    /// `peer_member_hello`. No reply; a member that refuses it answers `.err`.
    peer_hub_hello = 42,
    /// One federation item from the hub (`peermail.Relay`), accepted only on
    /// the connection that completed `peer_hub_hello`, whichever side dialed.
    peer_hub_relay = 43,
    /// Ask, set or clear a peer's user-set subject (`peermail.SubjectReq`),
    /// only to daemons advertising `peer_subject`. On a broker connection
    /// it names the address and is answered by `peer_subject_reply`; on a
    /// connection attached to a session (address empty) the worker hands
    /// it to the broker for the peer running in that session's process
    /// tree, and the answer is the `session_meta` `peer` push that follows.
    peer_subject = 44,
    /// A call-in member's link announces itself (`peermail.MemberHello`),
    /// only to hubs advertising `peer_callin`. Answered by `peer_hub_hello`
    /// on the same connection, or `.err` naming why it was refused. From
    /// then on `peer_hub_relay` comes back and `peer_member_relay` goes out.
    peer_member_hello = 45,
    /// A session's hook or status line found no live server of its own
    /// (`peermail.HookPresence`), only to daemons advertising
    /// `peer_hook_presence`. No reply.
    peer_hook_presence = 46,
    /// Federation: a link is alive (`peerhold`), no body, no reply. Sent
    /// on a link either way, only to a far broker that said it takes them
    /// (welcome `peer_link_beat`, or `beat` in its hello).
    peer_link_beat = 47,
    /// Reset the ATTACHED session's terminal as `ESC c` does, for all who
    /// watch it: the daemon drops a half-read sequence, resets its own
    /// screen and sends every viewer that same event. The program is told
    /// nothing. No body, no reply; a view-only attachment's is dropped.
    /// Only sent to a session whose `control_state` said `clears:true`,
    /// never on the welcome's word: a newer broker keeps older workers.
    reset_terminal = 48,
    /// Take the scrollback of the ATTACHED session away, or its screen too,
    /// from all who watch it, from snapshots to come and from its log. Body:
    /// one byte, `Screen.ClearWhat`. No reply; dropped and offered as
    /// `reset_terminal` is.
    clear_text = 49,
    /// Take a sent message back, or list what still waits
    /// (`peermail.RetractReq`); answered by `peer_retract_reply`. Only to
    /// daemons advertising `peer_retract`; NOT attach-scoped, broker only.
    peer_retract = 50,
    /// The answer to a `peer_recall` (`peermail.Recalled`); no reply.
    peer_recalled = 51,
    /// The peer settings in config.conf changed (`sketerm peer hub`, `join`,
    /// `leave`): take them over now. No body; answered by `.ok` once they
    /// are, or `.err`. Only to daemons advertising `peer_reload`; NOT
    /// attach-scoped, broker only.
    peer_reload = 52,
    // daemon → client
    welcome = 64,
    snapshot = 65,
    events = 66,
    exit = 67,
    gone = 68,
    ok = 69,
    err = 70,
    /// JSON status for an in-flight upload: { xfer, status, written,
    /// path?, message? }. status ∈ ready|progress|done|error.
    file_reply = 71,
    /// JSON directory listing answering `file_list`: { xfer, path,
    /// entries: [{name, dir, size}], error?, truncated? }.
    file_listing = 72,
    /// JSON app listing answering `app_list`: { apps: [{name, exec,
    /// icon, terminal}], truncated? }.
    app_listing = 73,
    /// JSON attach roster for the client's session, pushed whenever
    /// it changes: { total, guis, drivers } (drivers = headless MCP
    /// clients). Lets viewers show an "assistant is driving" badge.
    peer_info = 74,
    /// JSON AT-SPI tree answering app_a11y: { tree: <node> } or
    /// { error: "..." }. Node = { role, name, states, rect?, children? }.
    app_a11y_tree = 75,
    /// JSON answer to `search`: { hits: [{back, text}], total } —
    /// `back` = display lines up from the bottom of the live grid,
    /// `total` = matches found (hits capped at the request's max).
    search_hits = 76,
    /// JSON answer to `log_get`: { next_id, dropped, lines: [{id, t,
    /// text, truncated?, cut?, marker?}] }. `t` = epoch ms on the
    /// daemon's host; `truncated` = stored line was capped at ingest;
    /// `cut` = shortened to the request's max_chars in this reply.
    log_data = 77,
    /// Pushed to every attached client when the session's child emits
    /// the sketerm marker escape (OSC 5522 ; label): JSON { id, label,
    /// t } where `id` is the marker's log-ring line id. Viewers may
    /// stash a screenshot of the app's current frame against it.
    marker = 78,
    // Byte channels (both directions). Generic multiplexed streams
    // riding the mux connection — used to tunnel a session's app
    // protocol, so forwarded apps inherit whatever transport the
    // terminal uses (incl. roaming UDP). The daemon initiates with
    // chan_open; chan_data/chan_close flow both ways.
    chan_open = 80,
    chan_data = 81,
    chan_close = 82,
    /// Daemon → MCP client: native app-channel streaming toward this
    /// client is PAUSED (its outbound queue crossed the backlog cap).
    /// A replay of every native channel, rebuilt from the daemon's
    /// live mirrors and terminated by `native_sync`, follows once the
    /// client fully drains. Empty payload.
    native_gap = 83,
    /// Daemon → MCP client: the post-drain native replay is complete;
    /// the client's replicas now reflect the live mirrors. Empty.
    native_sync = 84,
    /// JSON answer to `fs_op`/`fs_write`, always echoing the request's
    /// `req` IN THE HEADER (the log_get nonce lesson: never match
    /// replies by arrival order). { req, ok, error?, ... } with
    /// op-specific fields: listings { path, entries, more, truncated }
    /// (chunk run — accumulate until more=false), stat { entry },
    /// read { size, eof } (closes the fs_data run), write { written }.
    fs_reply = 85,
    /// Pushed change on an open directory view: JSON { view, changes:
    /// [{op:"upsert", entry} | {op:"del", name}], gone?, resync? }.
    /// `gone` = the watched directory itself vanished (view is dead);
    /// `resync` = the kernel dropped events (queue overflow) — the
    /// client must re-list, deltas alone are no longer sufficient.
    /// Coalesced per poll tick; upserts are idempotent (an entry may
    /// arrive both in the initial listing and as a delta).
    fs_delta = 86,
    /// Bulk bytes answering an fs_op read: [u32 req][u64 off][data].
    /// A terminating `fs_reply` carries size/eof.
    fs_data = 87,
    /// Pushed job event (fs_op copy/delete_tree/hash/disk_usage verbs): JSON
    /// { job, ev:"progress"|"done"|"error", done, total, hash?,
    /// resumed_from?, message?, state? }. Durable jobs survive the
    /// requesting client; events flow to the owner while it lives and
    /// job_list serves any client afterwards. disk_usage adds
    /// streaming `usage` records with path/kind/size/allocated/items/
    /// errors/skipped/mtime_ms and remains ephemeral.
    fs_job = 88,
    /// Controller lease state for the client's session, pushed to
    /// EVERY attached client on every change (attach, release,
    /// takeover, controller death): JSON { controller, read_only,
    /// controller_label, viewers, view_only }. `controller` is "do I hold
    /// it" — each recipient gets its own view, so a viewer that asked for
    /// control and did not get it learns so without polling. `view_only`
    /// is present only from a daemon that ENFORCES it (capability
    /// `view_only`); its absence means an old process holds the session.
    /// `clears` says that process takes `reset_terminal` and `clear_text`.
    control_state = 89,
    /// Daemon-authoritative metadata for the attached session. JSON
    /// `{cwd}` follows every snapshot so a newly attached GUI does not
    /// depend on having witnessed an earlier OSC 7 event.
    session_meta = 90,
    /// Answer to `udp_ticket_req`: JSON { ok, port?, key?, error? }.
    /// `key` is the rudp key as hex; the listener is single-use (the
    /// mosh-server model: one instance per connection) and retires
    /// itself when no client authenticates within its grace window.
    udp_ticket = 91,
    /// Answer to `lsp_open`, ALWAYS echoing the request's `req` (fs_op
    /// nonce discipline): JSON { req, ok, chan?, name?, root?, error? }.
    /// ok:false = no candidate server is installed on this host (or the
    /// spawn failed) — the client degrades silently, exactly like a
    /// missing local server. On ok:true a `chan_open` (kind lsp) for
    /// `chan` precedes this frame.
    lsp_reply = 92,
    /// JSON answer to `app_debug`: { ok, pid, tool, text, truncated?,
    /// timed_out? } or { error }. `text` is the debugger's raw output
    /// (thread backtraces); the request is served ASYNCHRONOUSLY — the
    /// debugger runs as a daemon subprocess whose pipe is polled like a
    /// file job, so a 10-second attach never stalls the poll loop.
    app_debug_data = 93,
    /// Playback state of a cast-playback session, pushed to every
    /// attached client on state changes and throttled (>=500ms apart)
    /// while playing. JSON schema: `PlayState`. Sent once per attach.
    play_state = 94,
    /// Correlated native-panel RPC result accepted only from the selected
    /// presenter and restored to the requester's original caller id.
    panel_reply = 95,
    /// JSON answer to `web_op`, ALWAYS echoing the request's `req`
    /// (fs_op nonce discipline): { req, ok, error?, ... } with
    /// op-specific fields — history_query { hits:[{url,title,visits,
    /// last_ms,score}] }, bookmark_add { id }, bookmark_list
    /// { bookmarks:[{id,url,title,folder}] }, site_get { origin,
    /// site:{zoom_x100,popup,block,perms:[{name,decision}]}|null }.
    web_reply = 96,
    /// Answer to `stream_open`, ALWAYS echoing the request's `req`
    /// (fs_op nonce discipline): JSON { req, ok, chan?, error? }. On
    /// ok:true a `chan_open` (kind tcp_forward) for `chan` precedes this
    /// frame; ok:false carries the failure (bad request, DNS miss,
    /// connect refused) so a SOCKS bridge can answer its client.
    stream_reply = 97,
    /// Answer to `web_helper_open`, ALWAYS echoing the request's `req`
    /// (fs_op nonce discipline): JSON { req, ok, chan?, error? }. On
    /// ok:true a `chan_open` (kind web_helper) for `chan` precedes this
    /// frame; ok:false carries the failure ("sketerm-webengine is not
    /// installed on this host", spawn failure) so the GUI can show a
    /// described error instead of a hang.
    web_helper_reply = 98,
    /// Answer to `tombstone_get`, ALWAYS echoing `req` (`tombstones.Reply`):
    /// `found` false = no ended session of that name or lifetime is
    /// remembered here (never ended, or longer ago than the daemon keeps).
    tombstone_reply = 99,
    /// Answer to `fg_signal`, ALWAYS echoing `req` (`FgSignalReply`).
    fg_signal_reply = 100,
    /// `peermail.ListReply`, echoing `peer_list_req.req`; req 0 answers a
    /// `peer_register` and carries `self`.
    peer_list = 101,
    /// `peermail.SendReply`, echoing `peer_send.req`.
    peer_send_reply = 102,
    /// One message for this connection (`peermail.Deliver`), pushed at
    /// most once per connection; it stays queued until `peer_ack`.
    peer_deliver = 103,
    /// What became of a message this connection's address sent
    /// (`peermail.Event`); acked like a delivery.
    peer_event = 104,
    /// One federation item from a member to its hub (`peermail.Relay`),
    /// only on the connection that sent `peer_hub_hello`.
    peer_member_relay = 105,
    /// `peermail.SubjectReply`, echoing `peer_subject.req`.
    peer_subject_reply = 106,
    /// `peermail.RetractReply`, echoing `peer_retract.req`.
    peer_retract_reply = 107,
    /// A message this connection was pushed and has not acked is taken back
    /// (`peermail.Recall`); answered by `peer_recalled`. Only to a server
    /// that registered `recalls`.
    peer_recall = 108,
    _,
};

/// chan_open payload kinds. Append-only — 1 (legacy waypipe bridge)
/// is retired and never emitted.
pub const ChannelKind = enum(u8) {
    /// Sketerm-native app pipe: chan_data carries wlhost/pipe.zig
    /// units (Wayland messages + shm pool side-band). The GUI
    /// compositor brain consumes it directly.
    wayland_native = 2,
    /// Window pixel stream (winstream/proto.zig units): remotes
    /// with no forwardable display protocol — macOS capture agent;
    /// the stub backend tests the pipeline anywhere.
    winstream = 3,
    /// Remote audio (mux/pulse.zig units): the daemon is the
    /// session's PulseAudio server; PCM streams toward the viewer,
    /// consumed/latency reports flow back as the playback clock.
    audio = 4,
    /// Raw TCP forward (answering `forward_open`): chan_data carries
    /// unframed socket bytes; 1:1 with the requesting client.
    tcp_forward = 5,
    /// Language-server stdio bridge (answering `lsp_open`): chan_data
    /// carries the server's raw Content-Length-framed JSON-RPC bytes;
    /// 1:1 with the requesting client, and the daemon-side child DIES
    /// with the channel (client disconnect included) — an LSP session
    /// cannot be re-attached mid-`initialize`, so a durable server
    /// process would only leak memory on the remote host.
    lsp = 6,
    /// Browser-helper protocol bridge (answering `web_helper_open`):
    /// chan_data carries the raw sketerm-web protocol byte stream of a
    /// `sketerm-webengine --frames-inline` spawned on the daemon's
    /// host; 1:1 with the requesting client, and the helper dies with
    /// the channel (the lsp lifecycle).
    web_helper = 7,
    _,
};

/// chan_open: u32 channel id + u8 kind.
pub fn encodeChanOpen(buf: *[5]u8, id: u32, kind: ChannelKind) []const u8 {
    std.mem.writeInt(u32, buf[0..4], id, .little);
    buf[4] = @intFromEnum(kind);
    return buf[0..5];
}

pub fn decodeChanOpen(payload: []const u8) ?struct { id: u32, kind: ChannelKind } {
    if (payload.len < 5) return null;
    return .{
        .id = std.mem.readInt(u32, payload[0..4], .little),
        .kind = @enumFromInt(payload[4]),
    };
}

/// chan_data: u32 channel id + raw bytes. chan_close: u32 id only.
pub fn putChanHeader(buf: *[4]u8, id: u32) []const u8 {
    std.mem.writeInt(u32, buf[0..4], id, .little);
    return buf[0..4];
}

pub fn decodeChanId(payload: []const u8) ?u32 {
    if (payload.len < 4) return null;
    return std.mem.readInt(u32, payload[0..4], .little);
}

/// What a READER will accept. Deliberately larger than what any writer
/// here will produce (`MAX_SEND_FRAME`), because the two bounds answer
/// different questions and sharing one number is what made a session
/// permanently unreachable.
///
/// A daemon that predates the snapshot body budget emits snapshots as
/// large as its screen state happens to be. When the reader's bound was
/// also 16 MiB, such a frame was refused at its header and the session
/// could not be attached by ANY client — with no way to recover it that
/// did not involve restarting the daemon and losing every session on the
/// host. Accepting a frame we would not have sent costs one bounded
/// allocation; refusing it costs the user their work.
pub const MAX_FRAME = 64 << 20;

/// What a WRITER here may produce, and the bound every producer-side
/// check and budget is measured against. Stays at the shared default:
/// being generous about what we accept must not make us sloppy about
/// what we emit, or old peers start refusing OUR frames.
pub const MAX_SEND_FRAME = framing.max_frame;

/// u32 length (counting the type byte) + u8 frame type.
pub const header_size = framing.header_size;

const Framing = framing.Framing(FrameType, MAX_FRAME);

/// Independent capability version for panel RPC; it does not alter the
/// terminal snapshot/event profile selected by PROTO_VERSION.
pub const PANEL_RPC_VERSION: u8 = 2;

/// Lifetime-unique session incarnation identity as it appears on the wire:
/// 32 lowercase hex digits. Minting lives daemon-side (needs entropy);
/// validation lives here so stores and clients need no daemon import.
pub const SESSION_ORIGIN_ID_BYTES: usize = 16;
pub const SESSION_ORIGIN_ID_LEN: usize = SESSION_ORIGIN_ID_BYTES * 2;
pub const SessionOriginId = [SESSION_ORIGIN_ID_LEN]u8;
pub const MAX_SESSION_NAME: usize = 64;

pub fn validSessionOriginId(id: []const u8) bool {
    if (id.len != SESSION_ORIGIN_ID_LEN) return false;
    for (id) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

test "session origin id validation accepts exactly 32 lowercase hex digits" {
    try std.testing.expect(validSessionOriginId("00000000000000000000000000000001"));
    try std.testing.expect(!validSessionOriginId("0000000000000000000000000000001")); // 31
    try std.testing.expect(!validSessionOriginId("0000000000000000000000000000000A")); // uppercase
    try std.testing.expect(!validSessionOriginId(""));
}
/// Panel documents can be 1 MiB and outer JSON escaping may expand them.
/// The envelope remains comfortably below MAX_SEND_FRAME, including its tag.
pub const PANEL_JSON_MAX: usize = 4 << 20;
pub const PANEL_ENVELOPE_HEADER: usize = @sizeOf(u64);
pub const PANEL_ENVELOPE_MAX: usize = PANEL_ENVELOPE_HEADER + PANEL_JSON_MAX;

comptime {
    if (PANEL_ENVELOPE_MAX + 1 >= MAX_SEND_FRAME)
        @compileError("panel envelope must remain below MAX_SEND_FRAME");
}

pub const PanelEnvelope = struct {
    id: u64,
    json: []const u8,
};

pub const PanelEnvelopeError = error{ Truncated, EmptyJson, TooLong };

/// Decode only the correlation id, including from an otherwise malformed or
/// oversized envelope so the daemon can fail its live route immediately.
pub fn decodePanelEnvelopeId(payload: []const u8) ?u64 {
    if (payload.len < PANEL_ENVELOPE_HEADER) return null;
    return std.mem.readInt(u64, payload[0..PANEL_ENVELOPE_HEADER], .little);
}

/// Validate and split a panel RPC envelope without interpreting its JSON.
pub fn decodePanelEnvelope(payload: []const u8) PanelEnvelopeError!PanelEnvelope {
    if (payload.len < PANEL_ENVELOPE_HEADER) return error.Truncated;
    const json = payload[PANEL_ENVELOPE_HEADER..];
    if (json.len == 0) return error.EmptyJson;
    if (json.len > PANEL_JSON_MAX) return error.TooLong;
    return .{
        .id = decodePanelEnvelopeId(payload).?,
        .json = json,
    };
}

/// Append one validated panel envelope to `out`.
pub fn appendPanelEnvelope(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u64, json: []const u8) !void {
    if (json.len == 0) return error.EmptyJson;
    if (json.len > PANEL_JSON_MAX) return error.TooLong;
    var header: [PANEL_ENVELOPE_HEADER]u8 = undefined;
    std.mem.writeInt(u64, &header, id, .little);
    try out.appendSlice(allocator, &header);
    try out.appendSlice(allocator, json);
}

/// Drop `consumed` leading bytes from a stream buffer, sliding the
/// unread tail down in place (capacity retained).
pub fn compactConsumed(list: *std.ArrayList(u8), consumed: usize) void {
    if (consumed == 0) return;
    const rem = list.items.len - consumed;
    @memmove(list.items[0..rem], list.items[consumed..]);
    list.shrinkRetainingCapacity(rem);
}

/// Taken prefix below which `dropTaken` leaves a receive buffer alone.
pub const COMPACT_MIN: usize = 64 * 1024;

/// Drop the taken prefix `head.*` of a receive buffer once it is all of
/// it, or large and at least half of it, so a drain of N buffered frames
/// moves each byte O(1) times instead of sliding the tail per frame.
/// An emptied buffer holding over 4 MiB is freed: one big frame must not
/// pin its high-water capacity for the connection's lifetime.
pub fn dropTaken(list: *std.ArrayList(u8), allocator: std.mem.Allocator, head: *usize) void {
    if (head.* == list.items.len) {
        list.clearRetainingCapacity();
        head.* = 0;
        if (list.capacity > (4 << 20)) list.clearAndFree(allocator);
        return;
    }
    if (head.* < COMPACT_MIN or head.* < list.items.len - head.*) return;
    compactConsumed(list, head.*);
    head.* = 0;
}

test "dropTaken compacts only a dominant prefix and frees an emptied big buffer" {
    const t = std.testing;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(t.allocator);
    try list.appendNTimes(t.allocator, 'a', COMPACT_MIN);
    try list.appendNTimes(t.allocator, 'b', COMPACT_MIN + 1);
    // A big prefix that is not yet half the buffer stays in place.
    var head: usize = COMPACT_MIN;
    dropTaken(&list, t.allocator, &head);
    try t.expectEqual(@as(usize, COMPACT_MIN), head);
    head += 1;
    dropTaken(&list, t.allocator, &head);
    try t.expectEqual(@as(usize, 0), head);
    try t.expectEqual(@as(usize, COMPACT_MIN), list.items.len);
    for (list.items) |b| try t.expectEqual(@as(u8, 'b'), b);
    try list.appendNTimes(t.allocator, 'c', 5 << 20);
    head = list.items.len;
    dropTaken(&list, t.allocator, &head);
    try t.expectEqual(@as(usize, 0), list.capacity);
}

/// Frozen legacy event schema: records have no length, so adding a tag
/// would desynchronize older readers; new optional data belongs in a mux
/// frame until a negotiated length-delimited event schema exists.
const EventTag = enum(u8) {
    print = 1,
    print_byte = 2,
    print_run = 3,
    execute = 4,
    csi = 5,
    esc_final = 6,
    osc = 7,
    apc = 8,
    dcs = 9,
    child_eof = 10,
    parse_error = 11,
    _,
};

pub const Writer = struct {
    buf: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Writer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Writer) void {
        self.buf.deinit(self.allocator);
    }

    fn putInt(self: *Writer, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, .little);
        try self.buf.appendSlice(self.allocator, &tmp);
    }

    fn putBytes(self: *Writer, b: []const u8) !void {
        try self.putInt(u32, @intCast(b.len));
        try self.buf.appendSlice(self.allocator, b);
    }

    /// Serialize one Event.
    pub fn putEvent(self: *Writer, ev: Event) !void {
        const start = self.buf.items.len;
        errdefer self.buf.shrinkRetainingCapacity(start);
        switch (ev) {
            .print => |cp| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.print));
                try self.putInt(u32, cp);
            },
            .print_byte => |b| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.print_byte));
                try self.buf.append(self.allocator, b);
            },
            .print_run => |r| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.print_run));
                try self.buf.append(self.allocator, r.len);
                try self.buf.appendSlice(self.allocator, r.bytes[0..r.len]);
            },
            .execute => |b| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.execute));
                try self.buf.append(self.allocator, b);
            },
            .csi => |csi| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.csi));
                try self.buf.append(self.allocator, csi.n_params);
                for (csi.params[0..csi.n_params]) |p| try self.putInt(u16, p);
                try self.putInt(u16, csi.is_sub_bits);
                try self.buf.append(self.allocator, csi.n_intermediates);
                try self.buf.appendSlice(self.allocator, csi.intermediates[0..csi.n_intermediates]);
                try self.buf.append(self.allocator, csi.private);
                try self.buf.append(self.allocator, csi.final);
            },
            .esc_final => |e| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.esc_final));
                try self.buf.append(self.allocator, e.n_intermediates);
                try self.buf.appendSlice(self.allocator, e.intermediates[0..e.n_intermediates]);
                try self.buf.append(self.allocator, e.final);
            },
            .osc => |o| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.osc));
                try self.putBytes(o.bytes);
            },
            .apc => |o| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.apc));
                try self.putBytes(o.bytes);
            },
            .dcs => |d| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.dcs));
                try self.buf.append(self.allocator, d.proto.n_params);
                for (d.proto.params[0..d.proto.n_params]) |p| try self.putInt(u16, p);
                try self.buf.append(self.allocator, d.proto.n_intermediates);
                try self.buf.appendSlice(self.allocator, d.proto.intermediates[0..d.proto.n_intermediates]);
                try self.buf.append(self.allocator, d.proto.final);
                try self.putBytes(d.body);
            },
            .child_eof => |status| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.child_eof));
                try self.putInt(i32, status);
            },
            .parse_error => |pe| {
                try self.buf.append(self.allocator, @intFromEnum(EventTag.parse_error));
                try self.buf.append(self.allocator, @intFromEnum(pe.kind));
            },
        }
    }
};

pub const ReadError = error{ Truncated, BadTag, TooLong, OutOfMemory };

pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) Reader {
        return .{ .bytes = bytes };
    }

    pub fn atEnd(self: *const Reader) bool {
        return self.pos >= self.bytes.len;
    }

    fn take(self: *Reader, n: usize) ReadError![]const u8 {
        if (self.pos + n > self.bytes.len) return error.Truncated;
        const s = self.bytes[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn getInt(self: *Reader, comptime T: type) ReadError!T {
        const s = try self.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    fn getByte(self: *Reader) ReadError!u8 {
        return (try self.take(1))[0];
    }

    /// Length-prefixed bytes; the returned slice is HEAP-OWNED by
    /// `allocator` (events transfer payload ownership, mirroring the
    /// parser's own allocation contract).
    fn getOwnedBytes(self: *Reader, allocator: std.mem.Allocator) ReadError![]u8 {
        const len = try self.getInt(u32);
        if (len > MAX_FRAME) return error.TooLong;
        const s = try self.take(len);
        return allocator.dupe(u8, s) catch return error.OutOfMemory;
    }

    /// Deserialize one Event. OSC/APC/DCS payloads are allocated from
    /// `allocator`; caller owns the Event (free via Event.deinit).
    pub fn getEvent(self: *Reader, allocator: std.mem.Allocator) ReadError!Event {
        const tag_byte = try self.getByte();
        const tag: EventTag = @enumFromInt(tag_byte); // non-exhaustive; switch `_` rejects
        switch (tag) {
            .print => return .{ .print = try self.getInt(u32) },
            .print_byte => return .{ .print_byte = try self.getByte() },
            .print_run => {
                var r: Event.PrintRun = .{};
                r.len = try self.getByte();
                if (r.len > r.bytes.len) return error.Truncated;
                @memcpy(r.bytes[0..r.len], try self.take(r.len));
                return .{ .print_run = r };
            },
            .execute => return .{ .execute = try self.getByte() },
            .csi => {
                var csi: Event.Csi = .{};
                csi.n_params = try self.getByte();
                if (csi.n_params > csi.params.len) return error.Truncated;
                for (0..csi.n_params) |i| csi.params[i] = try self.getInt(u16);
                csi.is_sub_bits = try self.getInt(u16);
                csi.n_intermediates = try self.getByte();
                if (csi.n_intermediates > csi.intermediates.len) return error.Truncated;
                @memcpy(csi.intermediates[0..csi.n_intermediates], try self.take(csi.n_intermediates));
                csi.private = try self.getByte();
                csi.final = try self.getByte();
                return .{ .csi = csi };
            },
            .esc_final => {
                var e: Event.EscFinal = .{};
                e.n_intermediates = try self.getByte();
                if (e.n_intermediates > e.intermediates.len) return error.Truncated;
                @memcpy(e.intermediates[0..e.n_intermediates], try self.take(e.n_intermediates));
                e.final = try self.getByte();
                return .{ .esc_final = e };
            },
            .osc => return .{ .osc = .{ .bytes = try self.getOwnedBytes(allocator) } },
            .apc => return .{ .apc = .{ .bytes = try self.getOwnedBytes(allocator) } },
            .dcs => {
                var proto: Event.Dcs = .{};
                proto.n_params = try self.getByte();
                if (proto.n_params > proto.params.len) return error.Truncated;
                for (0..proto.n_params) |i| proto.params[i] = try self.getInt(u16);
                proto.n_intermediates = try self.getByte();
                if (proto.n_intermediates > proto.intermediates.len) return error.Truncated;
                @memcpy(proto.intermediates[0..proto.n_intermediates], try self.take(proto.n_intermediates));
                proto.final = try self.getByte();
                const body = try self.getOwnedBytes(allocator);
                return .{ .dcs = .{ .proto = proto, .body = body } };
            },
            .child_eof => return .{ .child_eof = try self.getInt(i32) },
            .parse_error => {
                const kind = std.enums.fromInt(Event.ParseError.Kind, try self.getByte()) orelse return error.BadTag;
                return .{ .parse_error = .{ .kind = kind } };
            },
            _ => return error.BadTag,
        }
    }
};

pub const EventFrameError = ReadError || error{
    SequenceMismatch,
    CountMismatch,
    SequenceOverflow,
};

/// EVENTS payload prefix: first sequence number (u64), event count (u32).
pub const EVENTS_HEADER = 8 + 4;
/// Serialized events one EVENTS frame may carry. Past `MAX_SEND_FRAME` an
/// older client drops the connection, and past `MAX_FRAME` every client does.
pub const MAX_EVENTS_BODY: usize = MAX_SEND_FRAME - header_size - EVENTS_HEADER;

/// Decode and visit one sequence-stamped EVENTS payload.
pub fn applyEventFrame(
    payload: []const u8,
    expected_seq: u64,
    allocator: std.mem.Allocator,
    ctx: anytype,
    apply: fn (@TypeOf(ctx), Event) void,
) EventFrameError!u64 {
    if (payload.len < 12) return error.Truncated;
    const base = std.mem.readInt(u64, payload[0..8], .little);
    if (base != expected_seq) return error.SequenceMismatch;
    const count = std.mem.readInt(u32, payload[8..12], .little);
    const next_seq = std.math.add(u64, base, count) catch return error.SequenceOverflow;

    var reader = Reader.init(payload[12..]);
    var decoded: u32 = 0;
    while (decoded < count) : (decoded += 1) {
        if (reader.atEnd()) return error.CountMismatch;
        var ev = try reader.getEvent(allocator);
        apply(ctx, ev);
        ev.deinit(allocator);
    }
    if (!reader.atEnd()) return error.CountMismatch;
    return next_seq;
}

/// Write one frame (type + payload) to a buffer: u32 len, u8 type,
/// payload. `len` covers type + payload.
pub fn appendFrame(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ftype: FrameType, payload: []const u8) !void {
    try Framing.append(out, allocator, ftype, payload);
}

/// `appendFrame` for a payload held in pieces.
pub fn appendFrameParts(out: *std.ArrayList(u8), allocator: std.mem.Allocator, ftype: FrameType, parts: []const []const u8) !void {
    try Framing.appendParts(out, allocator, ftype, parts);
}

/// Parsed frame view into the input buffer (payload not copied).
pub const Frame = struct {
    ftype: FrameType,
    payload: []const u8,
};

/// Try to split one frame off `bytes`. Returns null when incomplete.
/// On success, `consumed` is the total size to drop from the stream.
pub fn peelFrame(bytes: []const u8) error{ TooLong, Malformed }!?struct { frame: Frame, consumed: usize } {
    const p = (try Framing.peel(bytes)) orelse return null;
    return .{
        .frame = .{ .ftype = p.tag, .payload = p.payload },
        .consumed = p.consumed,
    };
}

/// Progress of a PARTIALLY buffered frame: bytes the frame declares
/// vs bytes arrived. Null when the buffer is empty or holds a
/// complete frame — only useful for "stuck at N of M" diagnostics.
pub fn partialInfo(bytes: []const u8) ?struct { expected: usize, have: usize } {
    if (bytes.len == 0) return null;
    if (bytes.len < header_size) return .{ .expected = header_size, .have = bytes.len };
    const len = std.mem.readInt(u32, bytes[0..4], .little);
    if (bytes.len >= 4 + @as(usize, len)) return null; // complete
    return .{ .expected = 4 + @as(usize, len), .have = bytes.len };
}

// ── tests ───────────────────────────────────────────────────────

fn roundtrip(allocator: std.mem.Allocator, ev: Event) !Event {
    var w = Writer.init(allocator);
    defer w.deinit();
    try w.putEvent(ev);
    var r = Reader.init(w.buf.items);
    const out = try r.getEvent(allocator);
    try std.testing.expect(r.atEnd());
    return out;
}

fn runPutEventAllocationFailure(fail_index: ?usize) !usize {
    const t = std.testing;
    var failing_config: t.FailingAllocator.Config = .{};
    if (fail_index) |index| failing_config.fail_index = index;
    var failing = t.FailingAllocator.init(@import("../util/testalloc.zig").no_resize, failing_config);

    var writer = Writer.init(failing.allocator());
    defer writer.buf.deinit(t.allocator);
    try writer.buf.ensureTotalCapacityPrecise(t.allocator, 4);
    try writer.buf.appendSlice(t.allocator, "seed");

    var proto: Event.Dcs = .{};
    proto.n_params = proto.params.len;
    for (&proto.params, 0..) |*param, i| param.* = @intCast(i + 1);
    proto.n_intermediates = proto.intermediates.len;
    @memcpy(&proto.intermediates, "$+! ");
    proto.final = 'q';
    var body: [256]u8 = @splat('x');
    const event: Event = .{ .dcs = .{ .proto = proto, .body = &body } };

    if (fail_index) |_| {
        try t.expectError(error.OutOfMemory, writer.putEvent(event));
        try t.expect(failing.has_induced_failure);
        try t.expectEqualStrings("seed", writer.buf.items);

        // Retained capacity from any successful prefix append remains reusable.
        writer.allocator = t.allocator;
        try writer.putEvent(event);
        var reader = Reader.init(writer.buf.items[4..]);
        var decoded = try reader.getEvent(t.allocator);
        defer decoded.deinit(t.allocator);
        try t.expect(reader.atEnd());
        try t.expectEqualStrings(&body, decoded.dcs.body);
    } else {
        try writer.putEvent(event);
        try t.expect(!failing.has_induced_failure);
    }
    return failing.alloc_index;
}

test "wire: event serialization rolls back every allocation failure" {
    const t = std.testing;
    const allocations = try runPutEventAllocationFailure(null);
    try t.expect(allocations > 1);
    for (0..allocations) |fail_index| {
        _ = try runPutEventAllocationFailure(fail_index);
    }
}

fn runAppendFrameAllocationFailure(fail_index: ?usize) !usize {
    const t = std.testing;
    var failing_config: t.FailingAllocator.Config = .{};
    if (fail_index) |index| failing_config.fail_index = index;
    var failing = t.FailingAllocator.init(@import("../util/testalloc.zig").no_resize, failing_config);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try out.ensureTotalCapacityPrecise(t.allocator, 4);
    try out.appendSlice(t.allocator, "seed");
    const payload = @as([256]u8, @splat('p'));

    if (fail_index) |_| {
        try t.expectError(error.OutOfMemory, appendFrame(&out, failing.allocator(), .events, &payload));
        try t.expect(failing.has_induced_failure);
        try t.expectEqualStrings("seed", out.items);

        try appendFrame(&out, t.allocator, .events, &payload);
        const peeled = (try peelFrame(out.items[4..])).?;
        try t.expectEqual(FrameType.events, peeled.frame.ftype);
        try t.expectEqualSlices(u8, &payload, peeled.frame.payload);
        try t.expectEqual(out.items.len - 4, peeled.consumed);
    } else {
        try appendFrame(&out, failing.allocator(), .events, &payload);
        try t.expect(!failing.has_induced_failure);
    }
    return failing.alloc_index;
}

test "wire: frame serialization rolls back every allocation failure" {
    const t = std.testing;
    const allocations = try runAppendFrameAllocationFailure(null);
    try t.expect(allocations > 1);
    for (0..allocations) |fail_index| {
        _ = try runAppendFrameAllocationFailure(fail_index);
    }
}

const EventFrameProbe = struct {
    count: u32 = 0,
    last: u32 = 0,

    fn apply(self: *EventFrameProbe, ev: Event) void {
        self.count += 1;
        if (ev == .print) self.last = ev.print;
    }
};

test "wire: event frames validate sequence count and complete records" {
    const t = std.testing;
    const a = t.allocator;
    var records = Writer.init(a);
    defer records.deinit();
    try records.putEvent(.{ .print = 'A' });
    try records.putEvent(.{ .print = 'B' });

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(a);
    var header: [12]u8 = undefined;
    std.mem.writeInt(u64, header[0..8], 41, .little);
    std.mem.writeInt(u32, header[8..12], 2, .little);
    try payload.appendSlice(a, &header);
    try payload.appendSlice(a, records.buf.items);

    var probe = EventFrameProbe{};
    try t.expectEqual(@as(u64, 43), try applyEventFrame(payload.items, 41, a, &probe, EventFrameProbe.apply));
    try t.expectEqual(@as(u32, 2), probe.count);
    try t.expectEqual(@as(u32, 'B'), probe.last);

    probe = .{};
    try t.expectError(error.SequenceMismatch, applyEventFrame(payload.items, 40, a, &probe, EventFrameProbe.apply));
    try t.expectEqual(@as(u32, 0), probe.count);

    std.mem.writeInt(u32, payload.items[8..12], 1, .little);
    try t.expectError(error.CountMismatch, applyEventFrame(payload.items, 41, a, &probe, EventFrameProbe.apply));
    std.mem.writeInt(u32, payload.items[8..12], 3, .little);
    try t.expectError(error.CountMismatch, applyEventFrame(payload.items, 41, a, &probe, EventFrameProbe.apply));

    std.mem.writeInt(u64, payload.items[0..8], std.math.maxInt(u64), .little);
    std.mem.writeInt(u32, payload.items[8..12], 2, .little);
    try t.expectError(error.SequenceOverflow, applyEventFrame(payload.items, std.math.maxInt(u64), a, &probe, EventFrameProbe.apply));
}

test "wire: simple events round-trip" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 0x1F600), (try roundtrip(a, .{ .print = 0x1F600 })).print);
    try std.testing.expectEqual(@as(u8, 'x'), (try roundtrip(a, .{ .print_byte = 'x' })).print_byte);
    try std.testing.expectEqual(@as(u8, 0x07), (try roundtrip(a, .{ .execute = 0x07 })).execute);
    try std.testing.expectEqual(@as(i32, 42), (try roundtrip(a, .{ .child_eof = 42 })).child_eof);

    var run: Event.PrintRun = .{};
    const txt = "hello world";
    @memcpy(run.bytes[0..txt.len], txt);
    run.len = txt.len;
    const out = try roundtrip(a, .{ .print_run = run });
    try std.testing.expectEqualStrings(txt, out.print_run.bytes[0..out.print_run.len]);
}

test "wire: csi round-trips params, sub-bits, intermediates, private" {
    const a = std.testing.allocator;
    var csi: Event.Csi = .{};
    csi.params = .{ 38, 2, 255, 128, 0 } ++ @as([11]u16, @splat(0));
    csi.n_params = 5;
    csi.setSub(1, true);
    csi.setSub(2, true);
    csi.intermediates[0] = '$';
    csi.n_intermediates = 1;
    csi.private = '?';
    csi.final = 'm';
    const out = (try roundtrip(a, .{ .csi = csi })).csi;
    try std.testing.expectEqual(csi.n_params, out.n_params);
    try std.testing.expectEqualSlices(u16, csi.params[0..5], out.params[0..5]);
    try std.testing.expectEqual(csi.is_sub_bits, out.is_sub_bits);
    try std.testing.expectEqual(@as(u8, '$'), out.intermediates[0]);
    try std.testing.expectEqual(@as(u8, '?'), out.private);
    try std.testing.expectEqual(@as(u8, 'm'), out.final);
}

test "wire: owned payloads round-trip (osc / apc / dcs)" {
    const a = std.testing.allocator;

    const osc_src = try a.dupe(u8, "0;my title");
    defer a.free(osc_src);
    var osc_out = try roundtrip(a, .{ .osc = .{ .bytes = osc_src } });
    defer osc_out.deinit(a);
    try std.testing.expectEqualStrings("0;my title", osc_out.osc.bytes);

    const apc_src = try a.dupe(u8, "Gf=32,s=2,v=2;AAAA");
    defer a.free(apc_src);
    var apc_out = try roundtrip(a, .{ .apc = .{ .bytes = apc_src } });
    defer apc_out.deinit(a);
    try std.testing.expectEqualStrings("Gf=32,s=2,v=2;AAAA", apc_out.apc.bytes);

    var proto: Event.Dcs = .{};
    proto.params[0] = 1;
    proto.n_params = 1;
    proto.final = 'q';
    const body_src = try a.dupe(u8, "#0;2;0;0;0sixels");
    defer a.free(body_src);
    var dcs_out = try roundtrip(a, .{ .dcs = .{ .proto = proto, .body = body_src } });
    defer dcs_out.deinit(a);
    try std.testing.expectEqual(@as(u16, 1), dcs_out.dcs.proto.params[0]);
    try std.testing.expectEqual(@as(u8, 'q'), dcs_out.dcs.proto.final);
    try std.testing.expectEqualStrings("#0;2;0;0;0sixels", dcs_out.dcs.body);
}

test "wire: parse_error round-trips every kind" {
    const a = std.testing.allocator;
    for ([_]Event.ParseError.Kind{ .dcs_truncated, .osc_truncated, .apc_truncated }) |kind| {
        const out = try roundtrip(a, .{ .parse_error = .{ .kind = kind } });
        try std.testing.expectEqual(kind, out.parse_error.kind);
    }
    // Unknown kind byte is rejected, not panicked.
    var r = Reader.init(&[_]u8{ @intFromEnum(EventTag.parse_error), 99 });
    try std.testing.expectError(error.BadTag, r.getEvent(a));
}

test "wire: corrupt input errors, never panics" {
    const a = std.testing.allocator;
    // Unknown tag.
    var r1 = Reader.init(&[_]u8{255});
    try std.testing.expectError(error.BadTag, r1.getEvent(a));
    // Truncated CSI.
    var r2 = Reader.init(&[_]u8{ @intFromEnum(EventTag.csi), 5, 1, 0 });
    try std.testing.expectError(error.Truncated, r2.getEvent(a));
    // print_run with absurd length byte.
    var r3 = Reader.init(&[_]u8{ @intFromEnum(EventTag.print_run), 200 });
    try std.testing.expectError(error.Truncated, r3.getEvent(a));
    // OSC with length larger than buffer.
    var r4 = Reader.init(&[_]u8{ @intFromEnum(EventTag.osc), 0xFF, 0xFF, 0xFF, 0x7F });
    try std.testing.expectError(error.TooLong, r4.getEvent(a));
}

test "wire: frame peel handles partial + complete + unknown type" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendFrame(&out, a, .input, "ls\n");
    try appendFrame(&out, a, @enumFromInt(200), "future");

    // Partial: only half the first frame.
    try std.testing.expectEqual(@as(?@TypeOf((try peelFrame(out.items)).?), null), try peelFrame(out.items[0..3]));

    const p1 = (try peelFrame(out.items)).?;
    try std.testing.expectEqual(FrameType.input, p1.frame.ftype);
    try std.testing.expectEqualStrings("ls\n", p1.frame.payload);

    // Unknown frame type still peels cleanly (skippable by caller).
    const rest = out.items[p1.consumed..];
    const p2 = (try peelFrame(rest)).?;
    try std.testing.expectEqualStrings("future", p2.frame.payload);
    try std.testing.expectEqual(p1.consumed + p2.consumed, out.items.len);

    // Zero-length frame is malformed.
    const zero = [_]u8{ 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.Malformed, peelFrame(&zero));
}

test "wire: append-only frame and event values include panel RPC" {
    try std.testing.expectEqual(@as(u8, 30), @intFromEnum(FrameType.play_control));
    try std.testing.expectEqual(@as(u8, 31), @intFromEnum(FrameType.panel_request));
    try std.testing.expectEqual(@as(u8, 32), @intFromEnum(FrameType.web_op));
    try std.testing.expectEqual(@as(u8, 34), @intFromEnum(FrameType.web_helper_open));
    try std.testing.expectEqual(@as(u8, 35), @intFromEnum(FrameType.web_helper_connect));
    try std.testing.expectEqual(@as(u8, 98), @intFromEnum(FrameType.web_helper_reply));
    try std.testing.expectEqual(@as(u8, 36), @intFromEnum(FrameType.tombstone_get));
    try std.testing.expectEqual(@as(u8, 99), @intFromEnum(FrameType.tombstone_reply));
    try std.testing.expectEqual(@as(u8, 38), @intFromEnum(FrameType.peer_register));
    try std.testing.expectEqual(@as(u8, 39), @intFromEnum(FrameType.peer_list_req));
    try std.testing.expectEqual(@as(u8, 40), @intFromEnum(FrameType.peer_send));
    try std.testing.expectEqual(@as(u8, 41), @intFromEnum(FrameType.peer_ack));
    try std.testing.expectEqual(@as(u8, 101), @intFromEnum(FrameType.peer_list));
    try std.testing.expectEqual(@as(u8, 102), @intFromEnum(FrameType.peer_send_reply));
    try std.testing.expectEqual(@as(u8, 103), @intFromEnum(FrameType.peer_deliver));
    try std.testing.expectEqual(@as(u8, 104), @intFromEnum(FrameType.peer_event));
    try std.testing.expectEqual(@as(u8, 42), @intFromEnum(FrameType.peer_hub_hello));
    try std.testing.expectEqual(@as(u8, 43), @intFromEnum(FrameType.peer_hub_relay));
    try std.testing.expectEqual(@as(u8, 105), @intFromEnum(FrameType.peer_member_relay));
    try std.testing.expectEqual(@as(u8, 44), @intFromEnum(FrameType.peer_subject));
    try std.testing.expectEqual(@as(u8, 106), @intFromEnum(FrameType.peer_subject_reply));
    try std.testing.expectEqual(@as(u8, 45), @intFromEnum(FrameType.peer_member_hello));
    try std.testing.expectEqual(@as(u8, 46), @intFromEnum(FrameType.peer_hook_presence));
    try std.testing.expectEqual(@as(u8, 47), @intFromEnum(FrameType.peer_link_beat));
    try std.testing.expectEqual(@as(u8, 50), @intFromEnum(FrameType.peer_retract));
    try std.testing.expectEqual(@as(u8, 51), @intFromEnum(FrameType.peer_recalled));
    try std.testing.expectEqual(@as(u8, 52), @intFromEnum(FrameType.peer_reload));
    try std.testing.expectEqual(@as(u8, 107), @intFromEnum(FrameType.peer_retract_reply));
    try std.testing.expectEqual(@as(u8, 108), @intFromEnum(FrameType.peer_recall));
    try std.testing.expectEqual(@as(u8, 7), @intFromEnum(ChannelKind.web_helper));
    try std.testing.expectEqual(@as(u8, 64), @intFromEnum(FrameType.welcome));
    try std.testing.expectEqual(@as(u8, 94), @intFromEnum(FrameType.play_state));
    try std.testing.expectEqual(@as(u8, 95), @intFromEnum(FrameType.panel_reply));
    try std.testing.expectEqual(@as(u8, 96), @intFromEnum(FrameType.web_reply));
    try std.testing.expectEqual(@as(u8, 1), @intFromEnum(EventTag.print));
    try std.testing.expectEqual(@as(u8, 11), @intFromEnum(EventTag.parse_error));
}

test "wire: panel envelope is little-endian, opaque, and bounded" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try appendPanelEnvelope(&bytes, a, 0x0807060504030201, "{\"document\":\"opaque\"}");
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, bytes.items[0..8]);
    const decoded = try decodePanelEnvelope(bytes.items);
    try std.testing.expectEqual(@as(u64, 0x0807060504030201), decoded.id);
    try std.testing.expectEqualStrings("{\"document\":\"opaque\"}", decoded.json);

    try std.testing.expectError(error.Truncated, decodePanelEnvelope("short"));
    try std.testing.expectEqual(@as(?u64, null), decodePanelEnvelopeId("short"));
    try std.testing.expectError(error.EmptyJson, decodePanelEnvelope(&(@as([8]u8, @splat(0)))));
    const too_large = try a.alloc(u8, PANEL_ENVELOPE_MAX + 1);
    defer a.free(too_large);
    try std.testing.expectError(error.TooLong, decodePanelEnvelope(too_large));
    try std.testing.expectError(error.EmptyJson, appendPanelEnvelope(&bytes, a, 1, ""));
    try std.testing.expectError(error.TooLong, appendPanelEnvelope(&bytes, a, 1, too_large));
}

test "partialInfo reports expected-vs-buffered for a half frame" {
    const t2 = std.testing;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t2.allocator);
    try appendFrame(&out, t2.allocator, .events, "hello world");
    // Complete frame → null.
    try t2.expectEqual(@as(?@TypeOf(partialInfo("").?), null), partialInfo(out.items));
    // Half a frame → declared total vs buffered so far.
    const half = out.items[0 .. out.items.len - 4];
    const p = partialInfo(half).?;
    try t2.expectEqual(out.items.len, p.expected);
    try t2.expectEqual(half.len, p.have);
    // Empty buffer → null.
    try t2.expectEqual(@as(?@TypeOf(p), null), partialInfo(""));
}

test "protocol negotiation selects the highest shared historical profile" {
    try std.testing.expectEqual(@as(u32, PROTO_VERSION), negotiateProtocol(1, PROTO_VERSION + 10));
    try std.testing.expectEqual(@as(u32, 5), negotiateProtocol(3, 5));
    try std.testing.expectEqual(@as(u32, 0), negotiateProtocol(PROTO_VERSION + 1, PROTO_VERSION + 10));
    try std.testing.expectEqual(@as(u32, 0), negotiateProtocol(1, 1));
    try std.testing.expectEqual(@as(u32, 0), negotiateProtocol(1, 0));
}

// ─── control payloads ───────────────────────────────────────────
//
// JSON payload schemas of the control frames (spawn/attach/kill/…).
// They live here rather than in daemon.zig because they are part of
// the compatibility surface: a client build encodes them against a
// daemon build it did not ship with. Fields are append-only with
// defaults, exactly like frame tags.

/// Virtual Wayland output mode defaults, shared by SpawnReq/SessionInfo
/// and the wlhost compositor (which re-exports them).
pub const DEFAULT_OUTPUT_WIDTH: u32 = 1920;
pub const DEFAULT_OUTPUT_HEIGHT: u32 = 1080;

/// Terminal grids are bounded independently per axis and by total cell count.
///
/// The per-axis bound only has to be wider than any grid real hardware can
/// produce; the CELL bound is the one that caps what the daemon allocates.
/// 1000 columns rejected real displays — a 5120px-wide panel at a 5px cell
/// is 1024 columns, and a window spanning two 4K panels is worse. 4096 is
/// the bound the cast reader and the snapshot decoder already used, so
/// every grid limit in the tree can now be this one number.
///
/// 1 Mi cells is an 8 MB active grid (Cell is 8 bytes flat). A window
/// spanning three 4K panels at a tiny 5x10 cell is ~500k cells, so this
/// clears real hardware with headroom while still refusing a 4096x4096
/// cast header (16.7 Mi cells, ~134 MB of grid plus scrollback).
pub const MAX_TERMINAL_AXIS: u16 = 4096;
pub const MAX_TERMINAL_CELLS: u32 = 1024 * 1024;
pub const TERMINAL_SIZE_PROTOCOL_ERROR = std.fmt.comptimePrint(
    "bad terminal size (rows and cols must each be 1..{d} and total cells must not exceed {d})",
    .{ MAX_TERMINAL_AXIS, MAX_TERMINAL_CELLS },
);

pub fn validateTerminalSize(rows: u16, cols: u16) error{InvalidTerminalSize}!void {
    if (rows == 0 or cols == 0) return error.InvalidTerminalSize;
    if (rows > MAX_TERMINAL_AXIS or cols > MAX_TERMINAL_AXIS) return error.InvalidTerminalSize;
    if (@as(u32, rows) * @as(u32, cols) > MAX_TERMINAL_CELLS) return error.InvalidTerminalSize;
}

test "terminal dimensions are bounded per axis and by total cells" {
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(0, 80));
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(24, 0));
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(MAX_TERMINAL_AXIS + 1, 1));
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(1, MAX_TERMINAL_AXIS + 1));
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(65535, 1));
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(1, 65535));
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(1025, 1024));
    try validateTerminalSize(1024, 1024);
    try validateTerminalSize(MAX_TERMINAL_AXIS, 1);
    // Grids real hardware produces must not be refused: a 5120px panel at
    // a 5px cell, and a window spanning two 4K panels at 5x10 cells.
    try validateTerminalSize(60, 1024);
    try validateTerminalSize(216, 1536);
    // A 4096x4096 cast header is still far past the cell bound.
    try std.testing.expectError(error.InvalidTerminalSize, validateTerminalSize(4096, 4096));
    try std.testing.expectEqualStrings(
        "bad terminal size (rows and cols must each be 1..4096 and total cells must not exceed 1048576)",
        TERMINAL_SIZE_PROTOCOL_ERROR,
    );
}

pub const SpawnReq = struct {
    name: []const u8 = "",
    argv: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    /// Extra child environment, "KEY=VALUE" strings applied after the
    /// daemon's own exports (so they win).
    env: []const []const u8 = &.{},
    rows: u16 = 24,
    cols: u16 = 80,
    /// One-shot forwarded GUI app (`sketerm app -u`), not an
    /// interactive shell — listed differently by clients.
    app: bool = false,
    /// Force the window-stream backend for this session (the
    /// explicit form of SKETERM_WINSTREAM; what `sketerm app`
    /// toward capture-only remotes will set).
    winstream: bool = false,
    /// Run the session under a private XDG_RUNTIME_DIR with the shared
    /// D-Bus session bus dropped (`sketerm app -i`). Isolates
    /// single-instance apps so each forwarded copy renders on its own
    /// client instead of coalescing into the first one.
    isolated: bool = false,
    /// GPU rendering for this session (`sketerm app --gpu`): skip the
    /// LIBGL_ALWAYS_SOFTWARE force and announce linux-dmabuf on the
    /// session's compositor. LINEAR buffers use mmap; modifier-backed
    /// buffers use runtime-loaded EGL/GLES when available.
    gpu: bool = false,
    /// Skip this session's PulseAudio hub (`launch_app audio:"none"`):
    /// PULSE_SERVER stays unset, so clients fall back to their own
    /// null/dummy audio drivers instead of sketerm's sink.
    no_audio: bool = false,
    /// Capture the session's audio to WAV on the DAEMON's host
    /// (`launch_app audio_path`): path base — the first stream lands
    /// at "<base>.wav", later ones at "<base>-N.wav". The sink still
    /// paces/forwards normally; this only tees the PCM. "" = off.
    audio_capture: []const u8 = "",
    /// GUI pane id + IPC socket to export into the child env as
    /// SKETERM_PANE_ID / SKETERM_SOCKET so `sketerm cli --pane self` works
    /// from inside a daemon-backed pane. The GUI passes its own values; they
    /// reflect the spawning client (may go stale after a cross-GUI reattach —
    /// acceptable for the common case). 0 / "" = don't export.
    pane_id: u32 = 0,
    socket: []const u8 = "",
    /// Child TERM / COLORTERM. Empty → Pty.spawn defaults. The GUI passes its
    /// profile's term_env/color_term_env so a daemon-backed local pane gets
    /// the same environment an in-process pane would.
    term: []const u8 = "",
    color_term: []const u8 = "",
    /// xkb layout for forwarded-app keyboards (wlhost/keymaps.zig
    /// names; "" = us). Must match whoever drives the seat.
    kb_layout: []const u8 = "",
    /// Spawn argv[0] as a login shell (leading `-`).
    login_shell: bool = false,
    /// GUI-owned LOCAL session sharing the user's desktop: skip the
    /// wlhost Wayland hub so child GUI apps talk to the real desktop
    /// compositor directly (via `host_wayland_display`) instead of
    /// sketerm's embedded one. Remote/durable sessions leave this
    /// false and get the forwarding hub (which roams with the
    /// session). Only the local ephemeral pane factory sets it.
    local: bool = false,
    /// The GUI's own $WAYLAND_DISPLAY, applied to the child when
    /// `local` is set — the daemon's inherited value may be stale
    /// (it outlives the GUI that started it) or absent. Empty leaves
    /// the child to inherit the daemon's env (X11 / no Wayland).
    host_wayland_display: []const u8 = "",
    /// Auto shell-integration (OSC 7/133 without rc edits). All paths are on
    /// the daemon host; the GUI only fills this for the LOCAL daemon, where
    /// the integration scripts exist. null = off.
    shell_integration: ?SpawnShellIntegration = null,
    /// External display session (`sketerm-mux display create`): the
    /// child is a trivial keeper process (this daemon's own binary,
    /// `--keep`) that just blocks, so the session exists purely to own
    /// a Wayland/PulseAudio hub some OUTSIDE process renders into. The
    /// daemon builds the keeper argv itself — a client cannot know the
    /// daemon host's binary path, and a version mismatch would be a
    /// silent instant exit. Any argv the client sent is ignored.
    display: bool = false,
    /// Rootless X11 compatibility for an external display session or a
    /// headless app session (`app` set): the child gets DISPLAY and
    /// XAUTHORITY, and X toplevels surface as ordinary app windows.
    xwayland: bool = false,
    /// Fail session creation instead of degrading to Wayland-only when the
    /// optional Xwayland runtime is unavailable or cannot start.
    require_xwayland: bool = false,
    /// Virtual Wayland output mode in physical pixels. These are separate
    /// from the keeper PTY's rows/cols and do not force a window size.
    output_width: u32 = DEFAULT_OUTPUT_WIDTH,
    output_height: u32 = DEFAULT_OUTPUT_HEIGHT,
    /// Seconds with no attached viewer or external Wayland client after
    /// which the daemon kills this session. Counted from creation when it
    /// has never been occupied. 0 = live forever.
    ttl_secs: u32 = 0,
    /// A fixed title `list` reports instead of the one the app sets (an
    /// MCP agent's name). Older daemons ignore it.
    title: []const u8 = "",
    /// Allow `app_debug` to take a backtrace of this session's child:
    /// the child relaxes Yama's ptrace restriction before exec, because
    /// the gdb the daemon spawns is the app's SIBLING and Yama's default
    /// scope only lets ancestors trace. Set by headless automation
    /// (appdrive/MCP `launch_app`), never by interactive panes.
    debuggable: bool = false,
    /// Asciicast playback session: replay this daemon-host file
    /// (absolute or ~-relative) instead of spawning a child. argv/
    /// cwd/env are ignored; the session has NO PTY, no child process
    /// and no Wayland/audio hubs, its size comes from the cast
    /// header, and client input/resize are rejected. "" = normal
    /// PTY session.
    cast_path: []const u8 = "",
};

pub const SpawnShellIntegration = struct {
    kind: []const u8 = "", // "zsh" | "fish" | "bash"
    script: []const u8 = "",
    shim_dir: []const u8 = "",
};

pub const AttachReq = struct {
    name: []const u8 = "",
    /// Optional lifetime fence: current panel clients send the inherited ID so
    /// a reused name can never attach them to a replacement session.
    origin_id: []const u8 = "",
    /// Client self-identification for the peer roster: "gui", "cli",
    /// "mcp" (headless assistant driver) or "" (unknown).
    kind: []const u8 = "",
    /// Never drive the session's Wayland seat: this viewer stays out of
    /// the controller lease entirely (it neither acquires a free lease
    /// nor is eligible for the controller-death handover).
    read_only: bool = false,
    /// Force the controller lease on attach, evicting whoever holds it.
    /// Without this an attach only acquires a FREE lease.
    control: bool = false,
    /// A watcher: the daemon drops this client's `.input` and `.resize`
    /// for the session (terminal AND app sessions) and never lets it take
    /// the seat lease, until a `control_req` acquire/takeover. Distinct
    /// from `read_only`, which one-shot `mux send` attaches set while typing.
    view_only: bool = false,
    /// Attach for correlated panel RPC only: no snapshot, terminal events,
    /// native channels, audio, controller lease, or viewer occupancy.
    panel_only: bool = false,
    /// Panel presenter/requester capability for this attachment. It is
    /// clamped to the independently negotiated hello capability.
    panel_rpc: u8 = 0,
    /// Request identity metadata before the initial snapshot. Honored only for
    /// panel-capable GUI attachments, preserving legacy snapshot-first order.
    identity_first: bool = false,
};

/// The body of `detach`, which may be empty; a daemon from before it reads none.
pub const DetachReq = struct {
    /// A panel request that this client did not answer is one that it never read, so another may carry it out.
    panels_unseen: bool = false,
};

pub const KillReq = struct {
    name: []const u8 = "",
    /// Optional lifetime fence: callers that know the immutable session
    /// identity must not kill a same-name replacement.
    origin_id: []const u8 = "",
    /// Display CLI safety fence: never let `display destroy` kill a shell
    /// session that happens to share the requested name.
    require_display: bool = false,
    /// Optional identity fence used by display teardown. A name can be
    /// destroyed and reused between list/create and kill; never kill the
    /// replacement when either expected value no longer matches.
    expected_pid: i32 = 0,
    expected_wl_display: []const u8 = "",
};

/// What `fg_signal` does: `query` reports the foreground group only.
pub const FgSignal = enum { query, int, quit, term, kill };

/// `fg_signal` request; `signal` is an `FgSignal` tag name.
pub const FgSignalReq = struct {
    req: u32 = 0,
    signal: []const u8 = "query",
};

/// `fg_signal_reply`. The session's child leads its own process group,
/// so a foreground group equal to `shell_pid` means nothing but that
/// child is in the foreground, and nothing is signalled then: the
/// child is the session itself (killing it is `kill`), and a child
/// without job control (`ssh`, `sh -c`) is always in front of whatever
/// it runs, which this frame cannot tell apart from an idle shell.
pub const FgSignalReply = struct {
    req: u32 = 0,
    ok: bool = false,
    @"error": []const u8 = "",
    shell_pid: i32 = 0,
    fg_pgrp: i32 = 0,
    fg_program: []const u8 = "",
    shell_in_foreground: bool = false,
    signalled: bool = false,
};

/// `control_req` payload. Unknown ops are ignored (append-only).
pub const ControlReq = struct {
    op: []const u8 = "",
};

/// `log_get` request. Exactly one selector applies, in this order:
/// `id` (one line, full bytes) > `from_id` (up to 500 lines from that
/// id) > `tail` (last N lines). `max_chars` bounds each line in the
/// reply (0 = full stored bytes).
pub const LogGetReq = struct {
    tail: u32 = 100,
    from_id: u64 = 0,
    id: u64 = 0,
    max_chars: u32 = 300,
    /// Echoed in the reply header (when nonzero) so a client can match
    /// replies to requests — a reply buried behind a frame backlog can
    /// surface during a LATER request's wait.
    nonce: u64 = 0,
};

pub const RenameReq = struct {
    name: []const u8 = "",
    new_name: []const u8 = "",
};

/// `play_state.state` of a cast-playback session.
pub const PlayKind = enum { playing, paused, seeking, finished };

/// `play_state` payload: the one schema the daemon writes and every client
/// parses.
pub const PlayState = struct {
    pub const Kind = PlayKind;
    /// `[ms, label]` on the wire.
    pub const Marker = struct { u64, []const u8 };

    state: Kind,
    position_ms: u64 = 0,
    /// Null until the daemon's background scan or playback reaches EOF.
    duration_ms: ?u64 = null,
    speed: f64 = 1.0,
    skip_silence: bool = false,
    /// Screen-changing events applied so far: the frame `step_forward`
    /// and `step_back` move from.
    frame: u64 = 0,
    markers: []const Marker = &.{},
};

/// One `play_control` request; the tag is the JSON `op`.
pub const PlayCommand = union(enum) {
    play,
    pause,
    restart,
    /// One frame (screen-changing event) forward.
    step_forward,
    step_back,
    /// Cast time, JSON `ms`.
    seek: u64,
    /// JSON `speed`; the daemon clamps it to [0.1, 10].
    speed: f64,
    /// JSON `on`.
    skip_silence: bool,

    /// Render the payload into `buf`: the op plus its own field only.
    pub fn encode(self: PlayCommand, buf: []u8) ?[]const u8 {
        const op = @tagName(self);
        return switch (self) {
            .seek => |ms| std.fmt.bufPrint(buf, "{{\"op\":\"{s}\",\"ms\":{d}}}", .{ op, ms }),
            .speed => |x| std.fmt.bufPrint(buf, "{{\"op\":\"{s}\",\"speed\":{d}}}", .{ op, x }),
            .skip_silence => |on| std.fmt.bufPrint(buf, "{{\"op\":\"{s}\",\"on\":{}}}", .{ op, on }),
            .play, .pause, .restart, .step_forward, .step_back => std.fmt.bufPrint(buf, "{{\"op\":\"{s}\"}}", .{op}),
        } catch null;
    }

    /// Parse a payload.
    /// @return null for an op this build does not know, which the daemon
    /// ignores rather than answers (play_control is never answered with
    /// ok/err, and ops are append-only).
    pub fn decode(allocator: std.mem.Allocator, payload: []const u8) error{BadRequest}!?PlayCommand {
        const Raw = struct { op: []const u8 = "", ms: u64 = 0, speed: f64 = 1.0, on: bool = false };
        const parsed = std.json.parseFromSlice(Raw, allocator, payload, .{
            .ignore_unknown_fields = true,
        }) catch return error.BadRequest;
        defer parsed.deinit();
        const raw = parsed.value;
        const tag = std.meta.stringToEnum(std.meta.Tag(PlayCommand), raw.op) orelse return null;
        return switch (tag) {
            .seek => .{ .seek = raw.ms },
            .speed => .{ .speed = raw.speed },
            .skip_silence => .{ .skip_silence = raw.on },
            inline .play, .pause, .restart, .step_forward, .step_back => |t| @unionInit(PlayCommand, @tagName(t), {}),
        };
    }
};

test "every play_control op round-trips, carrying only its own field" {
    const t = std.testing;
    var buf: [96]u8 = undefined;
    inline for (reflect.fields(PlayCommand)) |f| {
        const cmd = @unionInit(PlayCommand, f.name, switch (f.type) {
            void => {},
            u64 => 12_500,
            f64 => 2.5,
            bool => true,
            else => @compileError("give play_control op '" ++ f.name ++ "' a sample value"),
        });
        const payload = cmd.encode(&buf).?;
        try t.expectEqual(cmd, (try PlayCommand.decode(t.allocator, payload)).?);
    }
    try t.expectEqualStrings("{\"op\":\"seek\",\"ms\":12500}", (PlayCommand{ .seek = 12_500 }).encode(&buf).?);
    try t.expectEqualStrings("{\"op\":\"speed\",\"speed\":2}", (PlayCommand{ .speed = 2.0 }).encode(&buf).?);
    try t.expectEqualStrings("{\"op\":\"skip_silence\",\"on\":true}", (PlayCommand{ .skip_silence = true }).encode(&buf).?);
    try t.expectEqualStrings("{\"op\":\"step_back\"}", (PlayCommand{ .step_back = {} }).encode(&buf).?);
    // Unknown ops are ignored, malformed payloads are an error.
    try t.expectEqual(@as(?PlayCommand, null), try PlayCommand.decode(t.allocator, "{\"op\":\"warp\"}"));
    try t.expectError(error.BadRequest, PlayCommand.decode(t.allocator, "not json"));
}

test "play_state carries the state as its name and markers as [ms, label]" {
    const t = std.testing;
    var aw: std.Io.Writer.Allocating = .init(t.allocator);
    defer aw.deinit();
    const markers = [_]PlayState.Marker{.{ 1500, "half" }};
    try std.json.Stringify.value(PlayState{
        .state = .seeking,
        .position_ms = 900,
        .duration_ms = 30_000,
        .frame = 3,
        .markers = &markers,
    }, .{}, &aw.writer);
    const json = aw.written();
    try t.expect(std.mem.indexOf(u8, json, "\"state\":\"seeking\"") != null);
    try t.expect(std.mem.indexOf(u8, json, "\"markers\":[[1500,\"half\"]]") != null);

    const back = try std.json.parseFromSlice(PlayState, t.allocator, json, .{ .ignore_unknown_fields = true });
    defer back.deinit();
    try t.expectEqual(PlayKind.seeking, back.value.state);
    try t.expectEqual(@as(?u64, 30_000), back.value.duration_ms);
    try t.expectEqual(@as(u64, 3), back.value.frame);
    try t.expectEqualStrings("half", back.value.markers[0][1]);
    // A state name this build does not know fails the parse.
    if (std.json.parseFromSlice(PlayState, t.allocator, "{\"state\":\"warping\"}", .{})) |p| {
        p.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
}

/// Bounded per-stream audio identity reported by a session's internal
/// PulseAudio server (re-exported by pulse.zig, which fills it).
pub const AudioInfo = struct {
    application: []const u8 = "",
    binary: []const u8 = "",
    media: []const u8 = "",
    icon: []const u8 = "",
    pid: u32 = 0,
    running: bool = false,
};

/// `.list` request. An empty payload, which is all it had once, names no scope.
pub const ListReq = struct {
    /// `HOST_SCOPE` asks a connection attached to one session for the whole
    /// computer (capability `host_list`).
    scope: []const u8 = "",
};

/// `ListReq.scope`, and the `scope` member of a reply that lists every
/// session of the daemon. A reply without one is a worker's, of its own.
pub const HOST_SCOPE = "host";

/// One of `crashed` in a list of `HOST_SCOPE`: a session that ended because its worker did, by a signal. The
/// texts say what `SessionInfo` said of it last.
pub const CrashedSession = struct {
    name: []const u8 = "",
    origin_id: []const u8 = "",
    /// Since it ended, by the daemon's clock.
    ago_ms: i64 = 0,
    title: []const u8 = "",
    user_title: []const u8 = "",
    cwd: []const u8 = "",
    program: []const u8 = "",
    command: []const u8 = "",
    argv: []const []const u8 = &.{},
    started_ms: i64 = 0,
};

/// The daemon's computer in the `.list` reply (`mux/machinefacts.zig`,
/// capability `machine_facts`). Null = the system does not say.
pub const Machine = struct {
    hostname: []const u8 = "",
    /// The system's readable name ("Arch Linux", "macOS 15.2"), "" = unknown.
    os: []const u8 = "",
    /// Wall ms the computer (or the container) started: one number until it
    /// starts again, also from another daemon on the same socket.
    boot_ms: ?i64 = null,
    /// Wall ms the answering broker started.
    daemon_ms: ?i64 = null,
    /// Logical processors.
    cores: ?u32 = null,
    /// The load averages of 1, 5 and 15 minutes, times 100.
    load_x100: ?[3]u32 = null,
    /// The share of all processors that was busy between the last two
    /// samples, 0..100; null until there are two.
    cpu_pct: ?u8 = null,
    /// Bytes, as all below.
    mem_total: ?u64 = null,
    mem_available: ?u64 = null,
    swap_total: ?u64 = null,
    swap_free: ?u64 = null,
    /// Of the file system that holds the user's home; null for one on a
    /// network. `disk_free` is what the user may still write.
    disk_total: ?u64 = null,
    disk_free: ?u64 = null,
    /// Its address on its own network, of the interface its default route
    /// uses: IPv4 before IPv6, never a loopback or link-local one. "" = it
    /// has none, or its daemon is older than this member.
    ip: []const u8 = "",
};

/// The coding assistant that runs in a session, as it registered with the
/// session's daemon (`mux/peermail.zig`).
pub const SessionAssistant = struct {
    /// The client name its server registered ("claude-code", "opencode").
    app: []const u8 = "",
    /// A `vocab.PeerState` by name: as an enum, a state added later would
    /// cost an older client the whole reply.
    state: []const u8 = "unknown",
    alias: []const u8 = "",
    /// What its user says it works on.
    subject: []const u8 = "",
    /// What it says itself that it is doing now.
    note: []const u8 = "",
    /// How long ago it said so (a clock elsewhere tells another time); null
    /// without a note, or from an older daemon.
    note_age_ms: ?i64 = null,
    model: []const u8 = "",
    /// What its conversation is resumed by; "" = not known.
    conversation: []const u8 = "",
    /// How full its context is, 0..100.
    context_pct: ?u8 = null,
};

pub const SessionInfo = struct {
    name: []const u8,
    /// Immutable spawn-time name retained as display/legacy metadata. It may
    /// remain an attach alias after `name` changes, but is not persistence
    /// identity because a later same-name session can reuse it.
    origin_name: []const u8 = "",
    /// Lifetime-unique immutable persistence identity. Added compatibly: old
    /// clients ignore it and old daemons omit it.
    origin_id: []const u8 = "",
    rows: u16,
    cols: u16,
    clients: u32,
    exited: bool,
    title: []const u8 = "",
    app: bool = false,
    /// Milliseconds since this session last produced output, computed on the
    /// daemon's own clock at list time (never a client-vs-daemon timestamp
    /// diff — a remote daemon's monotonic clock differs from the caller's).
    idle_ms: i64 = 0,
    /// Child's current working directory (from /proc, daemon-resolved). Empty
    /// if unavailable. Lets `list` show it and gives layout-save a cwd source
    /// for daemon-backed panes (which have no local pid).
    cwd: []const u8 = "",
    /// The program that has the terminal, by the name its user would call
    /// it (`mux/foreground.zig`); "" while the session's own shell waits for
    /// a command, for an app session, and when unknown.
    program: []const u8 = "",
    /// The command line typed at the prompt of the session's own shell that
    /// still runs (`mux/shellcommand.zig`), to be typed again after a
    /// restart; "" = none, or not known for sure.
    command: []const u8 = "",
    /// The command it was spawned with; empty for the account's own login
    /// shell. One that ends in an ellipsis was cut (`shell.listedArgv`).
    argv: []const []const u8 = &.{},
    /// Wall ms it was created; 0 = unknown.
    started_ms: i64 = 0,
    /// The name a person gave the session or its tab, else the one its
    /// spawner did ("" = neither); `title` may be the running program's.
    user_title: []const u8 = "",
    assistant: ?SessionAssistant = null,
    /// The session child's pid ON THE DAEMON'S HOST (0 = unknown). For a
    /// string-command spawn this is the wrapping `/bin/sh`, not the app.
    pid: i32 = 0,
    /// An uncorked audio stream is playing right now — how a viewer finds
    /// WHICH session is making sound without attaching to each in turn.
    audio: bool = false,
    /// Bounded per-stream identities reported by the session's internal
    /// PulseAudio server. Empty when an older daemon has only `audio`.
    audio_streams: []const AudioInfo = &.{},
    /// External display session (`display create`) — its child is the
    /// keeper, so the "terminal" is meaningless; what matters is the
    /// environment below.
    display: bool = false,
    xwayland: bool = false,
    x_display: []const u8 = "",
    xauthority: []const u8 = "",
    gpu: bool = false,
    output_width: u32 = DEFAULT_OUTPUT_WIDTH,
    output_height: u32 = DEFAULT_OUTPUT_HEIGHT,
    /// Absolute path of the session's Wayland display socket, its
    /// PULSE_SERVER value and its private runtime dir (empty = none).
    /// An external renderer needs these and must never guess them.
    wl_display: []const u8 = "",
    pulse_server: []const u8 = "",
    runtime_dir: []const u8 = "",
    /// No-viewer TTL in seconds (0 = none).
    ttl_secs: u32 = 0,
    /// Attached viewers, and a label for the one holding the controller
    /// lease ("" = nobody). The label is "<kind>#<client id>" — stable
    /// for the life of the connection, meaningless across daemons.
    viewers: u32 = 0,
    controller: []const u8 = "",
    /// Build id (git describe) of the binary serving this session: an
    /// adopted worker keeps its old one. "" = a daemon predating the field.
    worker_build: []const u8 = "",
};

test "the reader accepts frames larger than any writer here will produce" {
    const t = std.testing;
    // Not the same number, and in this order. Collapsing them is what
    // made a real session permanently unattachable: a daemon predating
    // the snapshot budget emitted 24.83 MiB, and every client refused it
    // at the header with no recovery short of restarting that daemon and
    // losing every session it owned.
    try t.expect(MAX_FRAME > MAX_SEND_FRAME);

    // A frame the size that daemon actually sent peels rather than
    // erroring, once its header says so.
    const oversized_for_a_writer = (24 << 20) + 1;
    try t.expect(oversized_for_a_writer > MAX_SEND_FRAME);
    var hdr: [header_size]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], @intCast(oversized_for_a_writer + 1), .little);
    hdr[4] = @intFromEnum(FrameType.snapshot);
    // Only the header is present, so this is "need more bytes" (null),
    // NOT error.TooLong — which is exactly the distinction that matters.
    try t.expectEqual(@as(?@TypeOf((try peelFrame(&.{})).?), null), try peelFrame(&hdr));

    // Past the reader's own bound it is still refused.
    std.mem.writeInt(u32, hdr[0..4], @intCast(MAX_FRAME + 2), .little);
    try t.expectError(error.TooLong, peelFrame(&hdr));
}

test "frame header bytes are the frozen 5-byte layout" {
    // Hand-written, NOT derived from the encoder: this is the wire
    // format, and moving the framing into util/framing.zig must not
    // have moved a single byte.
    const t = std.testing;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);

    try appendFrame(&out, t.allocator, .input, "hi");
    try t.expectEqualSlices(u8, &.{
        0x03, 0x00, 0x00, 0x00, // u32 LE length, counting the type byte
        0x04, // FrameType.input
        'h',
        'i',
    }, out.items);

    // An empty payload is length 1, and peels back identically.
    out.clearRetainingCapacity();
    try appendFrame(&out, t.allocator, .detach, "");
    try t.expectEqualSlices(u8, &.{ 0x01, 0x00, 0x00, 0x00, 0x06 }, out.items);
    const p = (try peelFrame(out.items)).?;
    try t.expectEqual(FrameType.detach, p.frame.ftype);
    try t.expectEqual(@as(usize, header_size), p.consumed);
}
