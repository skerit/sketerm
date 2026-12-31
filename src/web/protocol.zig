//! sketerm-web wire protocol v1: framing plus payload (de)serialization.
//!
//! THE compatibility surface between the GUI and a browser helper, and
//! deliberately engine-agnostic: no CEF type, id or enum may ever appear
//! here, so a future Servo/Ladybird helper can speak it unchanged. Rules
//! (same as src/mux/wire.zig, whose discipline this follows):
//!   - little-endian, length-prefixed frames and payloads
//!   - tag values are APPEND-ONLY; readers skip unknown frames
//!   - optional features are new frames gated by capabilities, never a
//!     version bump
//!
//! Pure code: std only, no CEF, no GTK, no sockets. Unit-tested headless
//! in both test roots.

const std = @import("std");
const repeat = @import("../util/repeat.zig").repeat;
const reflect = @import("../util/reflect.zig");
const navhistory = @import("navhistory.zig");

/// Protocol revision carried by `hello`/`hello_ack`.
pub const PROTO_VERSION: u32 = 1;

/// Capabilities a v1 helper may advertise; `Cap` below is the one list
/// every client parses them through.
pub const CAP_FRAMES_SHM = "frames-shm";
/// Frames delivered as dma-buf planes (`frame_dmabuf`) instead of a
/// memfd of pixels. Advertised only when the helper actually got a GPU
/// process; a client must keep handling `frame_damage` regardless,
/// because the engine falls back to software compositing on its own.
pub const CAP_FRAMES_DMABUF = "frames-dmabuf";
pub const CAP_INPUT = "input";
pub const CAP_NAVIGATION = "navigation";
pub const CAP_SEMANTIC = "semantic";
/// The helper accepts `view_create_url`: a view created directly AT a
/// url, so no blank document is ever minted for it. A client without
/// this capability keeps using `view_create` + `navigate`, which mints
/// two documents (about:blank, then the page) and lets a settle that
/// watches "some url loaded" answer for the blank one.
pub const CAP_VIEW_CREATE_URL = "view-create-url";
/// The helper accepts `view_discard`: a view whose browser is destroyed
/// outright while its ID and address survive, revived on the next
/// `view_show`, navigation or input. A client without this capability
/// keeps sending `view_hide`, which only stops the painting.
pub const CAP_DISCARD = "discard";
/// The helper accepts `devtools_show`: the engine's own inspector,
/// opened as ANOTHER windowless view the client presents like any
/// other. No remote debugging port is ever opened.
pub const CAP_DEVTOOLS = "devtools";
/// The helper accepts `print_pdf`: render a view to a PDF file at a
/// path IT can write, on the helper's own host. An `untrusted-web`
/// helper accepts only a staged print (`untrustedRefusesPrint`).
pub const CAP_PRINT_PDF = "print-pdf";
/// The helper honours `PrintPdf.stage`: it prints into a private file
/// of its own choosing and names it in `EvPrintPdfDone.staged`, which is
/// how a client on ANOTHER host gets the PDF (it fetches the staged file
/// through the daemon's file service) and how an untrusted helper prints
/// at all (the file lands in its private root; the client moves it).
/// Without it a remote helper can only write a path on its own host, so
/// a client must not offer the verb for a remote view.
pub const CAP_PRINT_PDF_STAGING = "print-pdf-staging";
/// The helper honours `print_flag_css_page_size` (an `@page { size }`
/// rule decides the sheet, `paper`/landscape apply only to a document
/// that declares none) and `print_flag_no_margins` (the engine adds no
/// margin of its own). An older helper ignores unknown flag bits and
/// prints on the named paper, so a client sets them only when this is
/// advertised.
pub const CAP_PRINT_PDF_CSS_PAGE = "print-pdf-css-page";
/// The helper accepts `input_paste` and `clipboard_read`, and answers
/// the latter with `ev_clipboard_text`.
///
/// The client owns the system clipboard and the helper owns insertion,
/// because a windowless browser's own `ui::Clipboard` is not backed by
/// the session selection in any configuration this product reaches, and
/// CEF's C API exposes no clipboard read or write to prime it with.
/// Without this the engine runs a real Paste against an empty clipboard
/// — which not only inserts nothing but REPLACES the selection, so
/// select-all then paste wipes the field.
///
/// Note what it puts on the wire: a `route on:<host>` connection carries
/// clipboard text to a REMOTE helper, the same reach the cookie-sync
/// block below documents for cookies.
pub const CAP_CLIPBOARD = "clipboard";
/// The helper accepts `find`/`find_stop` and answers with
/// `ev_find_result`.
pub const CAP_FIND = "find";
/// The helper accepts `set_zoom` (user zoom, on top of any DPR zoom).
pub const CAP_ZOOM = "zoom";
/// The helper suppresses the engine's own context menu and posts
/// `ev_context_menu` instead.
pub const CAP_CONTEXT_MENU = "context-menu";
/// The helper runs an in-process network filter engine and accepts the
/// 0x80-block interception frames. Blocking decisions NEVER round-trip
/// to the client — the client only configures, polls the bounded
/// request log, and receives coalesced per-view counters.
pub const CAP_INTERCEPT = "intercept";
/// The helper enforces per-view network POLICY (0x86 block): host
/// allow-lists, scheme/type masks, private-address refusal and budgets
/// (requests/bytes/navigations/deadline), decided inline in
/// `on_before_resource_load` before a request leaves the process. A
/// `net_policy_set` must arrive BEFORE the `view_create*` naming the
/// view (ACK-capable clients also await installation) — a client on a
/// helper without this capability REFUSES a policied open rather than
/// opening an unpoliced view.
pub const CAP_NET_POLICY = "net-policy";
/// Policy installs/replacements acknowledge their serial with active=1 on success or active=0 on fail-closed refusal.
pub const CAP_NET_POLICY_ACK = "net-policy-ack";
/// Exact HTTPS navigation/iframe rules, loopback refusal and background-network
/// blocking carried by the optional NetPolicySet.navigation_guard tail.
pub const CAP_NAVIGATION_GUARD = "navigation-guard";
/// `NetPolicySet`'s host lists may be `*` alone: any host (`netpolicy.ANY_HOST`). An older helper refuses such a policy.
pub const CAP_POLICY_ANY_HOST = "policy-any-host";
/// The helper knows `NetPolicySet.flag_public_sub`: a page's own files may come from any public host.
pub const CAP_PUBLIC_SUBRESOURCES = "public-subresources";
/// THIS helper checks the address of every connection it makes (`--public-only`, `web/publicproxy.zig`), and
/// answers `net_policy_req` with `ev_public_egress` too. Without it a public view opens only on a route whose
/// proxy resolves the names, and no client may say that addresses are checked.
pub const CAP_PUBLIC_EGRESS = "public-egress";
/// The helper takes `--languages` and `--timezone` (`web/pagelocale.zig`) and serves nothing when the engine made
/// something else of the languages. A client that needs either opens nothing on a helper without this.
pub const CAP_PAGE_LOCALE = "page-locale";
/// `intercept_log` and `net_log` carry a trailing `NetDetail` block: per
/// entry the response content type and status text, the net error a load
/// ended with, whether the hop ended in a server redirect, and the seq of
/// the previous hop of the same request. Without it a client knows
/// status/size only and cannot tell a redirect chain from separate loads.
pub const CAP_NET_LOG_DETAIL = "net-log-detail";
/// Log entries keep urls whole up to `LOG_URL_MAX` bytes and flag a
/// longer one (`NetDetail.URL_TRUNCATED`); without it a helper cut every
/// url at `LEGACY_LOG_URL_MAX` bytes and said nothing.
pub const CAP_NET_LOG_LONG_URLS = "net-log-long-urls";
/// The longest url a `net-log-long-urls` helper logs whole.
pub const LOG_URL_MAX = UNTRUSTED_URL_CAP;
/// What an older helper cut every logged url to, silently.
pub const LEGACY_LOG_URL_MAX = 256;
/// Entries one view's request log ring holds (the helper's `NLOG`): a
/// pull with this `max` returns every entry above its cursor.
pub const NET_LOG_ENTRIES = 512;
/// The helper captures response BODIES per view (0x8B block): a
/// `capture_set` installs a filter (hosts, url substring/regex,
/// resource types, methods, mime prefixes) and byte caps, and matching
/// exchanges are kept with their request body, response headers and the
/// decoded body the page received. Nothing is streamed: the client
/// pages metadata with `capture_list_req` and pulls bodies in chunks
/// with `capture_body_req`. Like `net_policy_set`, the install must
/// travel BEFORE the `view_create*` naming the view, so the capture is
/// live for the view's first request; a client on a helper without this
/// capability refuses a captured open rather than opening an uncaptured
/// view.
pub const CAP_CAPTURE = "capture";
/// The helper can REALLY open a popup — a child browser that keeps its
/// `window.opener` relationship — instead of cancelling it and asking
/// the client to open an unrelated tab.
///
/// It exists because an opener is not cosmetic: OAuth and federated
/// sign-in deliver their result with `window.opener.postMessage`, so a
/// cancelled popup makes the whole flow throw at the last step. And the
/// cancel is visible earlier too — `window.open` evaluating to null is
/// what makes a page take its popup-blocked fallback and ask twice.
///
/// Blocking therefore has to become state the client PUSHES ahead of
/// time (`popup_policy_set`), never a round trip: `on_before_popup` is
/// synchronous and cannot wait for an answer. The default is BLOCK, so
/// a client that never pushes gets the old behaviour byte for byte.
pub const CAP_POPUP_OPEN = "popup-open";
/// The helper reports certificate errors as `ev_cert_error` and waits
/// for a `cert_decision` instead of failing the load. A client without
/// it sees only the generic `ev_load_error` an older helper produced,
/// which is exactly the pre-interstitial behaviour.
pub const CAP_TLS = "tls";
/// The helper hands permission prompts to the client (`ev_permission` /
/// `permission_decision`) instead of letting the engine's default
/// handling deny them.
pub const CAP_PERMISSIONS = "permissions";
/// The helper reports file downloads: an `ev_download_offer` HOLDS the
/// engine's target decision until a `download_decide` answers it, then
/// coalesced `ev_download_progress` frames follow, and a
/// `download_cancel` aborts a running one. A client without it never
/// sees a download at all (the engine cancels them without a handler),
/// which is the pre-downloads behaviour.
pub const CAP_DOWNLOADS = "downloads";
/// The helper accepts `download_start`: the client asks for a URL to be
/// downloaded THROUGH the view's own browser (its cookies, its session,
/// its route), and the resulting `ev_download_offer` carries the
/// client's `req` back so the answer can be routed to the caller that
/// asked. Without it a client can only observe downloads a page starts.
pub const CAP_DOWNLOAD_START = "download-start";
/// Helper-owned staging for downloads whose destination is on another host.
pub const CAP_DOWNLOAD_STAGING = "download-staging";
pub const CAP_DOWNLOAD_ERRORS = "download-errors";
/// The helper puts files a client armed (`upload_arm`) into the file
/// input whose chooser the page opens next, and reports the outcome as
/// `ev_upload`. Without it a client cannot upload a local file at all:
/// the engine has no chooser of its own for a windowless view.
pub const CAP_UPLOAD = "upload";
/// The helper allocates a private directory for files a client on
/// ANOTHER host delivers before arming them (`upload_stage`), and removes
/// it with the view. Without it such a client has nowhere to put them.
pub const CAP_UPLOAD_STAGING = "upload-staging";
/// The helper accepts `a11y_enable` and, for a view it was enabled on,
/// streams the engine's accessibility tree as `ev_a11y_tree` /
/// `ev_a11y_loc` / `ev_a11y_event` frames (the 0x70 block). Nothing is
/// streamed for a view that never asked: engine-side accessibility is
/// not free, and an unsolicited stream would break the backlog rule.
pub const CAP_A11Y = "a11y";
/// The helper additionally streams `ev_a11y_caret` for an a11y-enabled
/// view: the document's caret and selection endpoints, which the
/// read-only tree cannot express. A client without it projects no
/// `org.a11y.atspi.Text` caret and a braille display cannot follow the
/// cursor; nothing else degrades. Rides the same `a11y_enable` gate —
/// there is no separate enable, so an old CLIENT simply skips the tag.
pub const CAP_A11Y_CARET = "a11y-caret";
/// The helper accepts the 0xC0 user-content frames: `us_script_set`
/// (userscripts, raw source with a `==UserScript==` block, injected
/// per navigation by run-at) and `us_style_set` (per-site user CSS,
/// applied instantly to live matching views AND at every navigation).
/// Both are REPLACE-ALL sets, so a client re-sends the whole enabled
/// set after any edit and the helper holds no partial state. An older
/// helper skips the frames and pages simply get no user content.
pub const CAP_USERSCRIPTS = "userscripts";
/// Userscripts get a real GM_* API — GM_getValue/setValue/deleteValue/
/// listValues (persisted by the helper, merged across route instances),
/// GM_addStyle, GM_info, GM_xmlhttpRequest through the page's own
/// request context with `@connect` enforced, and the `GM.*` promise
/// forms — each only when `@grant`ed, and injected CSP-SAFE (the source
/// travels compiled into the command; nothing is eval'd). Same frames
/// as `userscripts`; an older helper runs scripts with `GM_info` only,
/// and not at all on a page whose CSP forbids eval.
pub const CAP_USERSCRIPTS_GM = "userscripts-gm";
/// The helper accepts `context_create`/`context_destroy`: per-tab
/// identity contexts (separate cookie jars / caches), each optionally
/// pointed at a proxy. A view's `context` field then selects one
/// (0 = the shared default context). A client without this capability
/// keeps sending `context = 0` and every view shares one jar.
pub const CAP_CONTEXTS = "contexts";
/// The helper creates proxied contexts transactionally and refuses a view
/// whose nonzero context does not exist, reporting `ev_view_create_failed`.
/// Egress clients require this in addition to `CAP_CONTEXTS`; an older helper
/// may otherwise resolve a failed or unknown context through the direct global
/// request context.
pub const CAP_CONTEXTS_FAIL_CLOSED = "contexts-fail-closed";
/// The helper accepts the 0xC8-block site-data frames: enumerate the
/// cookies a site can see (`cookies_req` -> `ev_cookies`), delete one
/// (`cookie_delete`), clear them all (`cookies_clear`), and clear the
/// origin's storage (`sitedata_clear`), each answered by
/// `ev_sitedata_done`. Everything is scoped to the VIEW, so the work
/// lands in that view's container/request context and never in the
/// shared jar. A client without this capability shows no cookie or
/// site-data section at all — there is nothing it could ask.
///
/// COOKIE VALUES NEVER CROSS THE WIRE. The enumeration carries names,
/// scopes, flags and the value's LENGTH, which is what a site-data
/// panel displays; shipping the values themselves would put every
/// session token of every open tab into the GUI's address space for a
/// panel that never renders them.
pub const CAP_SITEDATA = "sitedata";

/// The helper answers `flush_req` with `ev_flushed` after forcing every
/// persistent context's cookies/storage to disk, and flushes them on a
/// periodic cadence of its own while it lingers past its last client.
pub const CAP_FLUSH = "flush-store";

/// The periodic jar flush of a `flush-store` helper (`Server.step`),
/// declared here so the MCP side can state it as a fact.
pub const FLUSH_INTERVAL_MS: i64 = 20_000;

/// The helper reports `ev_scroll` and accepts `scroll_to` (0xC2 block),
/// which is what lets session restore put a page back where it was.
pub const CAP_SCROLL = "scroll";
/// The helper fetches subscribed filter lists itself (0xC4).
pub const CAP_FILTER_SUBSCRIBE = "filter-subscribe";

/// The helper accepts `frame_mode` and, in inline mode, delivers frames
/// as `frame_inline` pixel payloads ON the protocol socket itself — no
/// memfd, no dma-buf, no SCM_RIGHTS. This is the frame family a REMOTE
/// helper uses: the socket may be bridged over a mux connection where a
/// descriptor cannot travel. A client that needs inline frames and does
/// not see this capability must fail loudly (an old helper would keep
/// posting `frame_buffer` frames whose descriptors were silently eaten
/// by the bridge, i.e. a black pane forever).
pub const CAP_FRAMES_INLINE = "frames-inline";
/// The helper accepts `frame_encode` for a view that receives in-band
/// pixels (an owner's inline view, or an observer alias) and from then on
/// sends that view as `frame_encoded` logical frames instead of
/// `frame_inline`: lossless pixcodec regions, or one video tile in a codec
/// the client listed, each logical frame ended by `last` and acknowledged
/// with `frame_ack`. At most `ENCODED_WINDOW` logical frames are ever
/// unacknowledged and damage merges while the window is full, so a slow
/// link sees fewer, newer frames instead of a growing queue.
pub const CAP_FRAMES_ENCODED = "frames-encoded";
/// The helper hosts MV2-flavor WebExtensions: it accepts the 0xB0-block
/// frames (`webext_set`/`webext_remove`/`webext_list_req`), loads an
/// unpacked extension directory, runs its background scripts in a hidden
/// off-screen page, injects its content scripts into matching pages
/// through a per-extension isolated bridge, and bridges the `browser.*`
/// promise API (runtime/storage/tabs/i18n). It reports each extension's
/// state as `ev_webext_state`. A client without this capability never
/// loads an extension and the helper hosts none.
pub const CAP_WEBEXT = "webext";

/// The helper accepts `webext_tabs` (0xB6): the client's whole tab list,
/// which is what makes `browser.tabs` and `sender.tab` real instead of
/// empty. Separate from `webext` because a client that hosts extensions
/// need not own a tab set at all (`webdrive` does not), and an extension
/// seeing NO tabs is honest where seeing invented ones is not.
pub const CAP_WEBEXT_TABS = "webext-tabs";

/// The helper accepts `sem_read_ids` and answers with
/// `sem_read_ids_result`: reader-mode markdown plus structured entities
/// whose stable ids belong to the same semantic space as `sem_act`.
/// `sem_act_guarded` additionally requires the document generation and
/// revision from that result, so stale reader output is refused instead
/// of being resolved against a later page. A client without this
/// capability keeps using the legacy `sem_read` / `sem_read_result` pair.
pub const CAP_READER_IDS = "reader-ids";
pub const CAP_REVIEW = "review";
/// A tree query (`SemQuery.readsLiveTree`) solicits a fresh walk whenever
/// no MutationObserver keeps the live tree current for the CURRENT
/// document, and arms the observer. Without it a query after a navigation
/// answered from the previous page's tree, and one after a late render
/// from a tree that never saw it, both as "0 matches"; a client of such a
/// helper walks first (`SnapMode.peek`).
pub const CAP_QUERY_LIVE = "query-live";
/// A tree query asks the page first whether anything changed since the last
/// walk, and gets a walk if so. Without it a query within 120 ms of a change
/// answered from before it, and one after a change that is no mutation of
/// the document (a field's value, a shadow root) never saw it.
pub const CAP_QUERY_CURRENT = "query-current";
/// The helper answers `sem_query` kind `page`: JSON options in, one JSON
/// reply out (`web/pageread.zig`): text of a CSS-selected scope with or
/// without the page chrome, a subtree's markup, every link with the page
/// area it sits in, every script and iframe. Read straight off the live
/// DOM; no snapshot base is consumed and nothing is installed in the page.
pub const CAP_PAGE_READ = "page-read";
/// The helper accepts `sem_request`, which wraps one existing semantic
/// request with a client-minted id, and answers with a correlated
/// `sem_result`. Existing semantic frame layouts remain unchanged.
pub const CAP_SEMANTIC_REQUEST_IDS = "semantic-request-ids";
/// The helper's extension host consults EVERY extension whose filters
/// match a blocking webRequest (folded cancel > redirect > header edits,
/// Chrome's precedence) instead of the first one only, delivers the
/// webRequest notifications (`onSendHeaders`, `onResponseStarted`,
/// `onCompleted`, `onErrorOccurred`) and `webNavigation` events, and
/// answers `tabs.executeScript`/`insertCSS`/`removeCSS`/`getZoom`,
/// `webNavigation.getFrame(s)`, `windows.get*`, `permissions` and
/// `commands.getAll`. Nothing new crosses the wire: a client reports it
/// and never has to fingerprint an older helper's behaviour.
pub const CAP_WEBEXT_EVENTS = "webext-events";
/// The helper reports the enabled browser actions for the active page,
/// accepts trusted toolbar activations, and presents declared popups as
/// dedicated extension-page views (0xB7-0xB9).
pub const CAP_WEBEXT_ACTION = "webext-action";
/// The helper validates and quiesces an extension before the GUI swaps its
/// staged package, then returns a correlated result after loading the commit.
pub const CAP_WEBEXT_TRANSACTION = "webext-transaction";
/// The helper serves several concurrent clients on one socket: each
/// connection keeps its own view/context id namespace and its own
/// outbound queue, view-scoped events reach only the connection that
/// owns the view, and the engine exits when the LAST client leaves.
/// Without this capability the helper serves exactly one client and
/// exits when it disconnects.
pub const CAP_MULTI_CLIENT = "multi-client";
/// The helper presents every OSR view as a Wayland toplevel on the
/// session hub it was started against (`src/web/presenter.zig`), so an
/// attached viewer sees the assistant's pages and can drive them.
/// Advertised only when the presenter actually came up; a client never
/// infers it from `WAYLAND_DISPLAY` or session mode.
pub const CAP_PRESENTER = "presenter";
/// The environment variable that arms the presenter in a helper; only
/// a launcher that started the helper as a hub's client may set it.
pub const PRESENTER_ENV = "SKETERM_WEB_PRESENTER";

/// Cross-instance cookie SYNCHRONISATION (0xE0 block).
///
/// sketerm runs one helper process per network route, each with its
/// own profile directory and therefore its own cookie jar. A login
/// must nevertheless follow the user between routes, so one helper
/// OBSERVES its jar changing and the client fans the change out to the
/// others, which APPLY it.
///
/// This is the one block on this wire that carries cookie VALUES, and
/// it is a deliberate contrast with the 0xC8 `sitedata` block, which
/// never does: a site-data PANEL needs names and scopes, while a jar
/// REPLICA is worthless without the value. The value is why the
/// capability is separate and why nothing streams before
/// `cookie_sync_enable` — a client that does not synchronise jars
/// never has a cookie value cross its socket.
///
/// Three verbs plus one event: subscribe (`cookie_sync_enable` ->
/// `ev_cookie_change`), apply one cookie (`cookie_apply` ->
/// `ev_cookie_apply_done`), and seed a fresh instance from a running
/// one (`cookie_dump_req` -> paged `ev_cookie_dump`).
pub const CAP_COOKIE_SYNC = "cookie-sync";

/// Cross-connection view OBSERVATION (0xF0 block).
///
/// Under `multi-client` a view is owner-scoped: its events reach the
/// connection that created it and nobody else. This block lets another
/// connection of the SAME helper watch, and optionally drive, a view it
/// does not own — how a GUI shows an assistant's pages as ordinary
/// browser pages, as a second client of the assistant's own helper.
///
/// `observe_enable` turns on announcements: one `ev_observe_view` per
/// presentable page of every OTHER connection (url, title, geometry,
/// owner), then one per page created or destroyed from there on.
/// `observe_subscribe` names one announced view by its `target` (the
/// engine-global id the announcement carried) and an observer-minted
/// `view` id in the observer's own namespace; from the acknowledging
/// `ev_observe_state` onward the observer receives that view's frames
/// and events under ITS id, exactly as if it were the observer's own
/// view. Frames for an observed view are ALWAYS in-band (`frame_inline`,
/// or `frame_encoded` once the observer sends `frame_encode`), whatever
/// frame family the observer's own views use: nothing to share a memfd
/// or dma-buf with, and identical over a bridged remote helper.
///
/// An observer may send `frame_request`, `view_show`/`view_hide` (its
/// own pause; the owner's view keeps painting) and `view_destroy` (an
/// UNSUBSCRIBE, never a destroy) for its alias. Input, navigation, find
/// and scrolling need `control = 1`, asked at subscribe time or flipped
/// with `observe_control`; a read-only observer's input is DROPPED
/// helper-side. Everything else (resize, discard, zoom, contexts,
/// semantic, a11y, devtools, ...) is refused for an alias regardless:
/// geometry and identity belong to the owner. `observerAllows` is the
/// one home for that gate.
///
/// The owner learns only HOW MANY observers watch each of its views
/// (`observe-notify`), never who. A view the owner destroys ends every
/// subscription with `ev_observe_state{state = ended}`; an observer
/// disconnecting leaves the owner's views untouched.
pub const CAP_OBSERVE = "observe";
/// The owner of a view is told how many observers watch it and how many
/// of those hold control (`ev_view_watchers`, 0xF5), whenever either
/// count changes. An owner that closes idle views must never close one
/// a person is watching or driving; without this capability it cannot
/// tell, and must not guess.
pub const CAP_OBSERVE_NOTIFY = "observe-notify";
/// The helper re-issues a main-frame load ONCE when it fails with
/// `ERR_NETWORK_CHANGED` (the local interface list changed under the
/// engine: a container starting, a VPN coming up) and reports that as
/// `ev_load_retry` instead of `ev_load_error`; the retried load's own
/// failure is reported as the ordinary error. Without this capability
/// every such blink is an `ev_load_error` the client has to retry
/// itself. `web/loadretry.zig` is the rule.
pub const CAP_LOAD_RETRY = "load-retry";
pub const CAP_UNTRUSTED_WEB = "untrusted-web";
pub const CAP_WEB_EMULATION = "web-emulation";
/// `view_emulation` honours its optional trailing `scrollbars` byte
/// (`Scrollbars`): a hidden view paints no scrollbar and lays its page
/// out over the full viewport width (DevTools
/// `Emulation.setScrollbarsHidden`, acknowledged before the first
/// document like the media features). An older helper skips the byte and
/// paints classic scrollbars, so a client must refuse instead of sending it.
pub const CAP_HIDE_SCROLLBARS = "hide-scrollbars";
/// DevTools-protocol performance ops on one view (`perf_req`/`ev_perf_result`,
/// 0xA6/0xA7): metrics samples, CPU throttling and the sampling CPU profiler.
/// The helper attaches a DevTools agent to a view only once one of these is
/// asked for, and never sends `Runtime.enable` or `Debugger.enable`.
pub const CAP_WEB_PERF = "web-perf";
/// `perf_req` also serves `trace_start`/`trace_stop` (`Tracing.*` into a
/// staged `{"traceEvents":[...]}` file). Its own token because a
/// `web-perf` helper predating it answers those ops as unknown.
pub const CAP_WEB_TRACE = "web-trace";
/// The helper pushes one view's pixels, cursor and (with
/// `stream-audio`) audio over a private per-view socket and takes input
/// back on it (0xF8 block, `src/web/stream.zig` is the V1 stream format).
/// `stream_open` answers with the socket path and a single-use token;
/// the helper's own poll loop serves the stream, so a client blocked on
/// a control-socket reply never stalls the stream, nor the other way round.
pub const CAP_WEB_STREAM = "web-stream";
/// Streams can carry the page's audio as 20ms Opus packets. Advertised
/// only when libopus loaded at runtime. The engine decides capture when
/// a page turns audible, so a page already playing at `stream_open` is
/// captured from its next inaudible->audible edge (>100ms of silence or
/// a paused output stream); a captured page is MUTED on the
/// helper's own output until it has been quiet for 2s after the stream
/// closes. See docs/internals/web.md.
pub const CAP_STREAM_AUDIO = "stream-audio";
/// `stream_open` honours its optional trailing `encoding`/`codecs`: an
/// `encoded` stream carries `frame_encoded` payloads (stream tag
/// `ENCODED`) instead of raw DAMAGE bands and FRAME_END, under the same
/// two-frame ACK window. `ev_stream_open` then reports `encoding` and the
/// negotiated video codec. A helper without it streams raw whatever was
/// asked, and its reply carries no encoding (raw).
pub const CAP_STREAM_ENCODED = "stream-encoded";
/// The helper selected SwiftShader WebGL with CPU compositing
/// (`ozone.gpu_less_webgl == .software` on a GPU-less host).
pub const CAP_SOFTWARE_WEBGL = "software-webgl";
/// A CPU-frame helper (`SKETERM_WEB_FRAMES=cpu`) left its GPU process on
/// the host's render node, so WebGL renders on the real GPU while paints
/// stay CPU-readable. None of the three WebGL capabilities: the helper
/// predates them, or is not a CPU-frame helper (the GUI's).
pub const CAP_WEBGL_GPU = "webgl-gpu";
/// A CPU-frame helper gives pages no WebGL or WebGL2 context (policy
/// `off`, or `hardware` on a host with no usable GPU).
pub const CAP_WEBGL_OFF = "webgl-off";
/// `stream_open` honours its optional trailing `popups`: a page popup
/// opened from a streamed view gets its own raw stream, announced on the
/// opener's stream (`stream.Tag.popup`) and by an `ev_stream_open` with
/// `req` 0. Without it a popup is a new view no stream peer hears of.
pub const CAP_STREAM_POPUPS = "stream-popups";
/// What a window last said of a view's focus (`input_focus`, a stream's
/// FOCUS) decides about every page the view shows next. An action, or input
/// after `InputFocus.FOR_INPUT`, focuses the page it is for all the same.
/// Without it a page after the first may have no focus until the client
/// blurs and refocuses.
pub const CAP_FOCUS_KEPT = "focus-kept";
pub const CAP_VIEW_MAX_FPS = "view-max-fps";
/// `view_create_url` honours its optional trailing `flags` byte
/// (`ViewCreateUrl.FLAG_*`): a BACKGROUND view is never presented,
/// never announced to observers and opens no popups; a NO_REDIRECT view
/// refuses its main frame's server redirects, logging the refused hop
/// with reason `redirect_refused`. A client must not send the byte to a
/// helper without this capability.
pub const CAP_VIEW_FLAGS = "view-flags";
/// The helper replays recorded human motion (0xE8 block). A client sends
/// a validated motion pack once per connection (`motion_pack`, bounded
/// chunks, answered by `ev_motion_pack`); afterwards a `sem_act` /
/// `sem_act_guarded` whose optional trailing `motion` byte asks for
/// `Motion.replay` reaches its target along a warped recorded path,
/// presses for a recorded time, and types `set_value` text with
/// recorded key timing, and `motion_scroll` scrolls in recorded wheel
/// bursts (`ev_motion_done`). Replies to a replayed action carry
/// `motion = replayed` and the duration. Without a loaded pack a replay
/// request FAILS; it never falls back to direct input.
pub const CAP_MOTION_REPLAY = "motion-replay";
/// The helper replays recorded IDLE DRIFT (an idling user's pointer) on
/// a view that opted in with `motion_drift`, from the sending
/// connection's motion pack, only between actions on that view. A
/// client must not send `motion_drift` to a helper without it: an older
/// helper skips the unknown frame, so the client refuses instead.
pub const CAP_MOTION_DRIFT = "motion-drift";
/// The helper accepts `view_screen`: the REAL monitor, toplevel and view
/// position a client reports, served to pages as `screen.*`,
/// `outerWidth`/`outerHeight`, `screenX`/`screenY` and the view's screen
/// origin. Without the frame (an older client) a page keeps seeing its
/// view as the whole screen, at the origin. The headless MCP lane sends
/// synthesized geometry (`screengeom.headless`).
pub const CAP_VIEW_SCREEN = "view-screen";
/// The helper HOLDS a `view_screen` that names a view it has not created
/// yet and applies it when that view is created, so the view's first
/// document is laid out on it. Without it a report sent before
/// `view_create*` is dropped, and a client sends it after the create
/// instead (where the first navigation can race it).
pub const CAP_VIEW_SCREEN_EARLY = "view-screen-early";
/// The helper accepts `input_drag`: an external drag-and-drop over a
/// view, played into the engine as its own drag-target sequence, so the
/// page gets real `dragenter`/`dragover`/`drop` events with `File`
/// objects, and what the page leaves unhandled the engine handles as a
/// browser does (a dropped file or link is opened). Without it a client
/// can only open what was dropped itself.
pub const CAP_DRAG_DROP = "drag-drop";
/// The helper accepts `frame_repaint` and answers each one with
/// `ev_frame_repainted` carrying the same token. A client without it
/// cannot tell a still page from a paint still on its way, so it waits
/// out a grace period instead.
pub const CAP_FRAME_REPAINT = "frame-repaint";
/// The helper presents federated sign-in (FedCM, `navigator.credentials.get({identity})`) through the client:
/// `ev_fedcm_dialog` names what the engine is waiting on (an account choice, a sign-in in progress, a confirmation
/// or a failure), `fedcm_decision` answers it and `ev_fedcm_closed` withdraws it. The engine keeps every network
/// step and the token; only the choice crosses the wire, to the view's OWNER alone. A client without it is never
/// asked, and the page's request then waits until it navigates, which is the fail-closed outcome.
pub const CAP_FEDCM = "fedcm";
/// The helper says when a page puts an element on full screen or takes it
/// back (`ev_fullscreen`), and `fullscreen_exit` ends it. A windowless
/// engine has no screen: the page fills its view, and the rest is the
/// client's.
pub const CAP_FULLSCREEN = "fullscreen";
/// The helper accepts `desktop_scheme`: whether the desktop is dark, which a
/// windowless engine does not find out, for `prefers-color-scheme`.
pub const CAP_DESKTOP_SCHEME = "desktop-scheme";
/// The helper says what the pointer is over (`ev_hover_text`): the address
/// of a link, and the text of a tooltip, which a windowless engine leaves
/// to its client to show.
pub const CAP_HOVER_TEXT = "hover-text";
/// A key sent with `InputKey.ask` comes back as `ev_key_unused` when the
/// page made nothing of it, so that a page's own Ctrl+F goes before the
/// browser's.
pub const CAP_KEY_UNUSED = "key-unused";
/// `site_icon_req` is answered with the picture of the icon a page named
/// (`ev_favicon`), as pixels.
pub const CAP_SITE_ICON = "site-icon";
/// A semantic request for a document that may run no scripts (sandboxed
/// without `allow-scripts`) is refused at once, and `SemResult.refusal`
/// says so. An older helper answers it only at its own deadline.
pub const CAP_SCRIPTS_BLOCKED = "scripts-blocked";
/// Half of a surrogate pair in a page's strings arrives as U+FFFD. An older
/// helper drops an answer that holds one, and passes an eval result on as
/// JSON that no strict parser reads.
pub const CAP_LONE_SURROGATES = "lone-surrogates";
/// The helper says when a page has not answered for 10 seconds after input,
/// and when it does again (`ev_page_hung`); `page_hung_answer` ends its
/// script or waits on. With an older helper only closing the view helps.
pub const CAP_PAGE_HUNG = "page-hung";
/// `SemEval` takes `eval_flag_whole`: a value of any length, bounded by the
/// size of its JSON text. An older helper ignores the flag and cuts lists,
/// keys, depth and strings at the inline limits, each cut with its marker.
pub const CAP_EVAL_WHOLE = "eval-whole";
/// After `login_watch` the helper says which login somebody typed into a page
/// and sent (`ev_login_used`), for a client that offers to save it.
pub const CAP_LOGIN_WATCH = "login-watch";
/// `nav_history_set` gives a view pages to go back and forward to that its
/// engine never loaded, and asks for `ev_nav_history`, the whole list whenever
/// it changes. A discarded view keeps its list too.
pub const CAP_NAV_HISTORY = "nav-history";
/// `motion_click` replays a recorded reach and press onto a box of the
/// viewport (`MotionClick`), where a `sem_act` needs a node: a frame of
/// another site has none. An older helper skips the frame unanswered, so a
/// client refuses instead of sending it.
pub const CAP_MOTION_CLICK = "motion-click";
/// `engine_facts_req` asks the ENGINE about a view (`EngineFact`), over the
/// view's DevTools session: no script runs in the page, so a page that watches
/// its own functions sees nothing of it, and a closed shadow root hides nothing.
pub const CAP_ENGINE_FACTS = "engine-facts";
pub const MAX_VIEW_FPS: u16 = 240;
pub const DEFAULT_HEADLESS_FPS: u16 = 60;

/// Every capability this protocol names, as one enum: the declaring home
/// every client tracks a helper's `hello_ack` through (`Caps`,
/// `parseCaps`) and the helper advertises from. A member's wire name is
/// the `CAP_*` constant of the same name, resolved at comptime, and the
/// check below refuses a constant without a member, so a capability can
/// never again be added to one hand-kept flag list and missed in another.
pub const Cap = enum {
    frames_shm,
    frames_dmabuf,
    input,
    navigation,
    semantic,
    view_create_url,
    discard,
    devtools,
    print_pdf,
    print_pdf_staging,
    print_pdf_css_page,
    clipboard,
    find,
    zoom,
    context_menu,
    intercept,
    net_policy,
    capture,
    popup_open,
    tls,
    permissions,
    downloads,
    download_start,
    download_staging,
    download_errors,
    a11y,
    a11y_caret,
    userscripts,
    userscripts_gm,
    contexts,
    contexts_fail_closed,
    sitedata,
    flush,
    scroll,
    filter_subscribe,
    frames_inline,
    frames_encoded,
    webext,
    webext_tabs,
    reader_ids,
    review,
    query_live,
    page_read,
    semantic_request_ids,
    webext_action,
    webext_events,
    webext_transaction,
    multi_client,
    presenter,
    cookie_sync,
    observe,
    observe_notify,
    load_retry,
    untrusted_web,
    web_emulation,
    hide_scrollbars,
    net_policy_ack,
    net_log_detail,
    net_log_long_urls,
    web_stream,
    stream_audio,
    stream_encoded,
    software_webgl,
    webgl_gpu,
    webgl_off,
    stream_popups,
    view_max_fps,
    view_flags,
    navigation_guard,
    motion_replay,
    public_subresources,
    public_egress,
    view_screen,
    motion_drift,
    view_screen_early,
    drag_drop,
    web_perf,
    web_trace,
    upload,
    upload_staging,
    frame_repaint,
    fedcm,
    fullscreen,
    desktop_scheme,
    hover_text,
    key_unused,
    site_icon,
    policy_any_host,
    scripts_blocked,
    page_locale,
    page_hung,
    login_watch,
    nav_history,
    lone_surrogates,
    query_current,
    eval_whole,
    focus_kept,
    motion_click,
    engine_facts,

    /// The wire name `hello_ack` carries.
    pub fn name(self: Cap) []const u8 {
        return switch (self) {
            inline else => |tag| @field(protocol, capConstName(@tagName(tag))),
        };
    }

    /// The member a wire name denotes; null for a name this build does
    /// not know (a newer helper's capability is not an error).
    pub fn fromName(wire: []const u8) ?Cap {
        inline for (reflect.fields(Cap)) |f| {
            const cap: Cap = @enumFromInt(f.value);
            if (std.mem.eql(u8, wire, cap.name())) return cap;
        }
        return null;
    }
};

/// The capabilities one connection's helper advertised.
pub const Caps = std.EnumSet(Cap);

/// A `hello_ack` capability list as a set; unknown names are skipped.
pub fn parseCaps(names: []const []const u8) Caps {
    var set = Caps.empty;
    for (names) |n| {
        if (Cap.fromName(n)) |cap| set.insert(cap);
    }
    return set;
}

const protocol = @This();

/// `frames_shm` -> `CAP_FRAMES_SHM`.
fn capConstName(comptime tag: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10_000);
        var buf: [tag.len + 4]u8 = undefined;
        @memcpy(buf[0..4], "CAP_");
        for (tag, 0..) |ch, i| buf[4 + i] = std.ascii.toUpper(ch);
        const out = buf;
        return &out;
    }
}

comptime {
    // Every `CAP_*` constant is a member: a new capability that skips
    // the enum fails the build here instead of never being parsed.
    @setEvalBranchQuota(200_000);
    var n: usize = 0;
    for (reflect.declNames(protocol)) |decl| {
        if (!std.mem.startsWith(u8, decl, "CAP_")) continue;
        n += 1;
        var found = false;
        for (reflect.fields(Cap)) |f| {
            if (std.mem.eql(u8, capConstName(f.name), decl)) {
                found = true;
                break;
            }
        }
        if (!found) @compileError(decl ++ " has no member in protocol.Cap");
    }
    if (n != reflect.fields(Cap).len) @compileError("protocol.Cap and the CAP_* constants disagree");
}

test "every capability round-trips through its wire name and parseCaps skips unknowns" {
    inline for (reflect.fields(Cap)) |f| {
        const cap: Cap = @enumFromInt(f.value);
        try std.testing.expectEqual(cap, Cap.fromName(cap.name()).?);
    }
    const set = parseCaps(&.{ CAP_DISCARD, "from-the-future", CAP_TLS });
    try std.testing.expect(set.contains(.discard));
    try std.testing.expect(set.contains(.tls));
    try std.testing.expectEqual(@as(usize, 2), set.count());
    try std.testing.expectEqualStrings("contexts-fail-closed", Cap.contexts_fail_closed.name());
}

test "view creation frame-rate tails retain legacy decoding and reject a partial cap" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    const legacy = ViewCreate{ .view = 1, .w = 800, .h = 600, .scale_x1000 = 2000, .context = 7 };
    try encodePayload(gpa, &bytes, legacy);
    try std.testing.expectEqual(@as(usize, 14), bytes.items.len);
    try std.testing.expectEqual(@as(u16, 0), (try decode(ViewCreate, bytes.items)).max_fps);
    try putU16(gpa, &bytes, 30);
    try std.testing.expectEqual(@as(u16, 30), (try decode(ViewCreate, bytes.items)).max_fps);
    try std.testing.expectError(error.Truncated, decode(ViewCreate, bytes.items[0..15]));
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, ViewCreateUrl{ .view = 1, .w = 800, .h = 600, .scale_x1000 = 1000, .context = 0, .url = "about:blank", .max_fps = 15 });
    try std.testing.expectEqual(@as(u16, 15), (try decode(ViewCreateUrl, bytes.items)).max_fps);
    try std.testing.expectEqual(@as(u16, 0), (try decode(ViewCreateUrl, bytes.items[0 .. bytes.items.len - 2])).max_fps);
    // Flags ride after the frame-rate slot, which they force onto the wire.
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, ViewCreateUrl{ .view = 1, .w = 800, .h = 600, .scale_x1000 = 1000, .context = 0, .url = "about:blank", .flags = ViewCreateUrl.FLAG_BACKGROUND | ViewCreateUrl.FLAG_NO_REDIRECT });
    const flagged = try decode(ViewCreateUrl, bytes.items);
    try std.testing.expectEqual(@as(u16, 0), flagged.max_fps);
    try std.testing.expectEqual(@as(u8, 3), flagged.flags);
    try std.testing.expectEqual(@as(u8, 0), (try decode(ViewCreateUrl, bytes.items[0 .. bytes.items.len - 1])).flags);
    try std.testing.expectEqualStrings("view-flags", Cap.view_flags.name());
}

/// Per-connection id window under `multi-client`: connection k owns
/// client-minted view ids translated into globals by adding
/// `k * CONN_ID_WINDOW`, so two clients both minting id 1 never
/// collide. Client-minted ids must stay below the window; ids at or
/// above `ENGINE_VIEW_BASE` are engine-minted and pass through
/// untranslated. Wire-adjacent for the same reason MAX_POLICY_VIEWS
/// is: both sides size their refusals from it.
pub const CONN_ID_WINDOW: u32 = 0x0010_0000;

/// The context id space is PARTITIONED, not windowed: ids below this
/// line are persisted profile ids allocated by ONE store per engine
/// (the broker's, or the single flock holder's), so they form a SHARED
/// namespace — two connections publishing the same persisted id mean
/// the same identity context, which is exactly how two clients share a
/// named profile's live session. Ids at or above it are ephemeral,
/// minted client-locally and translated per connection like view ids.
/// `webprofiles.EPHEMERAL_BASE` derives from this constant; the jar
/// directory `profile-<name>-<id>` carries the persisted id verbatim,
/// which is why it must never be window-shifted.
pub const EPHEMERAL_CTX_BASE: u32 = 0x4000_0000;

/// One past the last ephemeral context id a client may mint. A helper
/// under `multi-client` drops the whole connection for an id at or past
/// it (every page of that client with it), so minting stops here.
pub const EPHEMERAL_CTX_END: u32 = EPHEMERAL_CTX_BASE + CONN_ID_WINDOW;

/// The next client-minted ephemeral context id from counter `next`
/// (which starts at `EPHEMERAL_CTX_BASE`), or null once the window is
/// spent.
pub fn mintEphemeralCtx(next: *u32) ?u32 {
    if (next.* < EPHEMERAL_CTX_BASE or next.* >= EPHEMERAL_CTX_END) return null;
    const id = next.*;
    next.* += 1;
    return id;
}

test "ephemeral context ids stay inside the window a helper accepts" {
    var next: u32 = EPHEMERAL_CTX_BASE;
    try std.testing.expectEqual(@as(?u32, EPHEMERAL_CTX_BASE), mintEphemeralCtx(&next));
    try std.testing.expectEqual(@as(?u32, EPHEMERAL_CTX_BASE + 1), mintEphemeralCtx(&next));
    next = EPHEMERAL_CTX_END - 1;
    try std.testing.expectEqual(@as(?u32, EPHEMERAL_CTX_END - 1), mintEphemeralCtx(&next));
    try std.testing.expectEqual(@as(?u32, null), mintEphemeralCtx(&next));
    // The GUI once minted from 0x8000_0000, past the window: every
    // incognito tab made the helper drop the GUI's whole connection.
    next = 0x8000_0000;
    try std.testing.expectEqual(@as(?u32, null), mintEphemeralCtx(&next));
}

/// Refuse to buffer a frame larger than this; a peer claiming more is
/// desynchronised, not ambitious.
pub const MAX_FRAME: u32 = 16 * 1024 * 1024;

/// Largest `sem_eval_result` JSON a helper will frame — `MAX_FRAME`
/// with room for the payload wrapper and the `sem_result` envelope. A
/// result past it is answered as an ERROR naming its size, never
/// dropped: an unframeable reply that is silently discarded costs the
/// caller its whole 120s deadline and reports nothing.
pub const MAX_EVAL_JSON: usize = MAX_FRAME - (1 << 20);

/// Ceiling on `SemEval.max_str`, the per-string serialization budget.
/// Well under `MAX_EVAL_JSON` so a single maximal string still frames
/// after JSON escaping.
pub const MAX_EVAL_STR: u32 = 4 * 1024 * 1024;

/// Bytes of JSON text of a whole value (`eval_flag_whole`), the ceiling on its
/// `max_str`: under `MAX_EVAL_JSON` by what the markers of the last cuts take.
pub const MAX_EVAL_WHOLE: u32 = 14 * 1024 * 1024;

/// Frame tags, allocated in per-family blocks (see the spec's reserved
/// ranges). Non-exhaustive because an unknown tag must be a value, not
/// a decode failure.
pub const Tag = enum(u8) {
    hello = 0x01,
    hello_ack = 0x02,
    view_create = 0x10,
    view_destroy = 0x11,
    view_resize = 0x12,
    view_show = 0x13,
    view_hide = 0x14,
    view_max_fps = 0x15,
    view_create_url = 0x16,
    view_discard = 0x17,
    navigate = 0x18,
    nav_action = 0x19,
    nav_history_set = 0x1E,
    ev_nav_history = 0x1F,
    view_emulation = 0x1A,
    input_pointer = 0x20,
    input_scroll = 0x21,
    input_key = 0x22,
    input_ime = 0x23,
    input_focus = 0x24,
    input_paste = 0x25,
    clipboard_read = 0x26,
    input_drag = 0x28,
    fullscreen_exit = 0x1B,
    desktop_scheme = 0x1C,
    site_icon_req = 0x1D,
    ev_fullscreen = 0x4C,
    ev_hover_text = 0x4D,
    ev_key_unused = 0x4E,
    ev_site_icon = 0x4F,
    ev_clipboard_text = 0x27,
    frame_buffer = 0x30,
    frame_damage = 0x31,
    frame_release = 0x32,
    frame_request = 0x33,
    frame_dmabuf = 0x34,
    frame_repaint = 0x35,
    ev_frame_repainted = 0x36,
    ev_load = 0x40,
    ev_load_error = 0x41,
    ev_title = 0x42,
    ev_favicon = 0x43,
    ev_nav_state = 0x44,
    ev_popup_request = 0x45,
    ev_cursor = 0x46,
    ev_console = 0x47,
    ev_crashed = 0x48,
    popup_policy_set = 0x49,
    ev_page_popup = 0x4A,
    ev_load_retry = 0x4B,
    find = 0x50,
    find_stop = 0x51,
    set_zoom = 0x52,
    ev_find_result = 0x53,
    ev_context_menu = 0x54,
    ev_cert_error = 0x55,
    cert_decision = 0x56,
    ev_permission = 0x57,
    permission_decision = 0x58,
    // Capability "fedcm" (see CAP_FEDCM): the rest of the held-decision block.
    ev_fedcm_dialog = 0x59,
    fedcm_decision = 0x5A,
    ev_fedcm_closed = 0x5B,
    // Capability "page-hung" (see CAP_PAGE_HUNG), a held decision too.
    ev_page_hung = 0x5C,
    page_hung_answer = 0x5D,
    login_watch = 0x5E,
    ev_login_used = 0x5F,
    sem_snapshot_req = 0x60,
    sem_snapshot = 0x61,
    sem_act = 0x62,
    sem_act_result = 0x63,
    sem_expand = 0x64,
    sem_expand_result = 0x65,
    sem_query = 0x66,
    sem_query_result = 0x67,
    sem_read = 0x68,
    sem_read_result = 0x69,
    // Append-only continuation of the semantic family, capability
    // "reader-ids". 0x6A was deliberately left free when sem_eval was
    // placed in the 0xA0 debugging block.
    sem_read_ids = 0x6A,
    sem_read_ids_result = 0x6B,
    sem_act_guarded = 0x6C,
    sem_request = 0x6D,
    sem_result = 0x6E,
    a11y_enable = 0x70,
    ev_a11y_tree = 0x71,
    ev_a11y_loc = 0x72,
    ev_a11y_event = 0x73,
    ev_a11y_caret = 0x76,
    ev_download_offer = 0x78,
    download_decide = 0x79,
    ev_download_progress = 0x7A,
    download_cancel = 0x7B,
    download_start = 0x7C,
    // Capability "upload" (see CAP_UPLOAD): the rest of the downloads block.
    upload_arm = 0x7D,
    ev_upload = 0x7E,
    upload_watch = 0x7F,
    intercept_set = 0x80,
    intercept_lists = 0x81,
    intercept_status_req = 0x82,
    intercept_status = 0x83,
    intercept_log_req = 0x84,
    intercept_log = 0x85,
    net_policy_set = 0x86,
    net_policy_req = 0x87,
    ev_net_policy = 0x88,
    net_log_req = 0x89,
    net_log = 0x8A,
    // Response-body capture, capability "capture" (see CAP_CAPTURE).
    capture_set = 0x8B,
    capture_list_req = 0x8C,
    capture_list = 0x8D,
    capture_body_req = 0x8E,
    capture_body = 0x8F,
    context_create = 0x90,
    context_destroy = 0x91,
    ev_view_create_failed = 0x92,
    ev_route_refused = 0x93,
    /// A request this helper withholds (an untrusted helper's dropped
    /// capabilities); always answered, never silently ignored.
    ev_request_refused = 0x94,
    /// Capability "public-egress" (see CAP_PUBLIC_EGRESS).
    ev_public_egress = 0x95,
    sem_eval = 0xA0,
    sem_eval_result = 0xA1,
    devtools_show = 0xA2,
    ev_devtools_view = 0xA3,
    print_pdf = 0xA4,
    ev_print_pdf_done = 0xA5,
    // Capability "web-perf" (see CAP_WEB_PERF).
    perf_req = 0xA6,
    ev_perf_result = 0xA7,
    webext_set = 0xB0,
    webext_remove = 0xB1,
    webext_list_req = 0xB2,
    ev_webext_state = 0xB3,
    webext_wreq_stats_req = 0xB4,
    ev_webext_wreq_stats = 0xB5,
    webext_tabs = 0xB6,
    ev_webext_actions = 0xB7,
    webext_action_activate = 0xB8,
    ev_webext_popup = 0xB9,
    ev_webext_open_popup = 0xBA,
    webext_open_popup_result = 0xBB,
    webext_install_prepare = 0xBC,
    ev_webext_install_prepared = 0xBD,
    webext_install_commit = 0xBE,
    ev_webext_install_committed = 0xBF,
    //
    // NOTE for anyone reading the 0xB4-0xBF reservation as originally
    // written: there is deliberately NO `webext_request` /
    // `webext_request_decision` pair on this wire. A blocking
    // webRequest decision is answered by the extension's BACKGROUND
    // PAGE, which is a hidden windowless browser INSIDE the helper —
    // the round trip is browser-process -> renderer -> back and never
    // leaves the process, so routing it out to the GUI and back would
    // add a socket hop, a GUI main-loop turn and a whole new "the
    // client died mid-decision" failure mode to the latency-critical
    // path. What DOES cross the wire is observability only: the client
    // asks for counters and gets them.
    us_script_set = 0xC0,
    us_style_set = 0xC1,
    ev_scroll = 0xC2,
    scroll_to = 0xC3,
    intercept_subscribe = 0xC4,
    ev_intercept_subscribe_done = 0xC5,
    cookies_req = 0xC8,
    ev_cookies = 0xC9,
    cookie_delete = 0xCA,
    cookies_clear = 0xCB,
    sitedata_clear = 0xCC,
    ev_sitedata_done = 0xCD,
    flush_req = 0xCE,
    ev_flushed = 0xCF,
    // 0xD0-0xD7: inline (in-band) frame family, capability
    // "frames-inline" — the historically reserved remote-helper block.
    frame_mode = 0xD0,
    frame_inline = 0xD1,
    // Encoded + acknowledged frames, capability "frames-encoded".
    frame_encode = 0xD2,
    frame_encoded = 0xD3,
    frame_ack = 0xD4,
    // Capability "engine-facts" (see CAP_ENGINE_FACTS); 0xD5-0xD7 stay with
    // the inline frames.
    engine_facts_req = 0xD8,
    ev_engine_facts = 0xD9,
    // 0xE0-0xE7: cross-instance cookie synchronisation, capability
    // "cookie-sync". A fresh block rather than a 0xC8 continuation:
    // 0xC6/0xC7 are the only gaps left in the 0xC0 block and the
    // family needs six, and these frames carry cookie VALUES while
    // every 0xC8 frame deliberately does not.
    cookie_sync_enable = 0xE0,
    ev_cookie_change = 0xE1,
    cookie_apply = 0xE2,
    ev_cookie_apply_done = 0xE3,
    cookie_dump_req = 0xE4,
    ev_cookie_dump = 0xE5,
    // Capability "upload-staging": the upload family's overflow (0x7D-0x7F is full).
    upload_stage = 0xED,
    ev_upload_staged = 0xEE,
    // 0xF0-0xF7: cross-connection view observation, capability
    // "observe" (see CAP_OBSERVE).
    observe_enable = 0xF0,
    ev_observe_view = 0xF1,
    observe_subscribe = 0xF2,
    ev_observe_state = 0xF3,
    observe_control = 0xF4,
    // Capability "observe-notify" (see CAP_OBSERVE_NOTIFY).
    ev_view_watchers = 0xF5,
    // 0xF8-0xFB: pushed per-view binary stream, capability "web-stream"
    // (see CAP_WEB_STREAM). 0xF6-0xF7 stay with the observe block.
    stream_open = 0xF8,
    ev_stream_open = 0xF9,
    stream_close = 0xFA,
    ev_stream_closed = 0xFB,
    // 0xE8-0xEC and 0xEF: recorded-motion replay, capabilities
    // "motion-replay", "motion-drift" and "motion-click" (see
    // CAP_MOTION_REPLAY, CAP_MOTION_DRIFT, CAP_MOTION_CLICK).
    // 0xE6-0xE7 stay with cookie sync.
    motion_pack = 0xE8,
    ev_motion_pack = 0xE9,
    motion_scroll = 0xEA,
    ev_motion_done = 0xEB,
    motion_drift = 0xEC,
    motion_click = 0xEF,
    // 0xFC-0xFF: real presentation geometry, capability "view-screen"
    // (see CAP_VIEW_SCREEN).
    view_screen = 0xFC,
    _,

    /// Whether this build knows the frame; unknown tags are skipped.
    pub fn known(self: Tag) bool {
        return switch (self) {
            _ => false,
            else => true,
        };
    }
};

/// The observer gate (capability "observe"): which client frames a
/// connection may send for a view it only OBSERVES. `control` is the
/// subscription's lease. Frames absent here are dropped for an alias,
/// whatever the lease — geometry, identity, discard, the semantic and
/// a11y families and the engine chrome all belong to the owner. The
/// observe family's own frames are not listed: `observe_subscribe`
/// mints the alias and `observe_control` addresses it directly.
pub fn observerAllows(tag: Tag, control: bool) bool {
    return switch (tag) {
        // Any observer: its own pacing, pause and unsubscribe, and how
        // it receives the pixels it is already allowed to see.
        .frame_request, .frame_release, .view_show, .view_hide, .view_destroy, .frame_encode, .frame_ack => true,
        // A controlling observer drives the page as the owner would.
        .input_pointer,
        .input_scroll,
        .input_key,
        .input_ime,
        .input_paste,
        .input_focus,
        .clipboard_read,
        // Answering the file chooser its own click opened.
        .upload_arm,
        .upload_stage,
        .navigate,
        .nav_action,
        .find,
        .find_stop,
        .scroll_to,
        .input_drag,
        .fullscreen_exit,
        => control,
        else => false,
    };
}

test "observerAllows: read-only observers pace and pause, control drives, geometry stays the owner's" {
    try std.testing.expect(observerAllows(.frame_request, false));
    try std.testing.expect(observerAllows(.view_destroy, false));
    try std.testing.expect(!observerAllows(.input_pointer, false));
    try std.testing.expect(!observerAllows(.navigate, false));
    try std.testing.expect(observerAllows(.input_pointer, true));
    try std.testing.expect(observerAllows(.input_key, true));
    try std.testing.expect(observerAllows(.navigate, true));
    try std.testing.expect(observerAllows(.find, true));
    try std.testing.expect(observerAllows(.frame_encode, false));
    try std.testing.expect(observerAllows(.frame_ack, false));
    // Never, whatever the lease.
    try std.testing.expect(!observerAllows(.view_resize, true));
    try std.testing.expect(!observerAllows(.view_discard, true));
    try std.testing.expect(!observerAllows(.set_zoom, true));
    try std.testing.expect(!observerAllows(.sem_snapshot_req, true));
    try std.testing.expect(!observerAllows(.a11y_enable, true));
    try std.testing.expect(!observerAllows(.devtools_show, true));
    try std.testing.expect(!observerAllows(.cert_decision, true));
    // An account choice is the owner's alone, like a certificate decision.
    try std.testing.expect(!observerAllows(.fedcm_decision, true));
    try std.testing.expect(!observerAllows(.page_hung_answer, true));
    try std.testing.expect(!observerAllows(.login_watch, true));
    try std.testing.expect(!observerAllows(.nav_history_set, true));
}

/// `nav_action` action byte.
pub const NavAct = enum(u8) {
    back = 0,
    forward = 1,
    reload = 2,
    stop = 3,
    reload_no_cache = 4,
    _,
};

/// `input_pointer` kind byte.
pub const PointerKind = enum(u8) { move = 0, down = 1, up = 2, leave = 3, _ };

/// `input_key` kind byte.
pub const KeyKind = enum(u8) { down = 0, up = 1, _ };

/// `input_ime` kind byte.
pub const ImeKind = enum(u8) { compose = 0, commit = 1, cancel = 2, _ };

/// `ev_load` state byte. `failed` ends a load as `finished` does: the engine's
/// error page after it has no `finished` of its own.
pub const LoadState = enum(u8) { started = 0, committed = 1, finished = 2, failed = 3 };

/// `ev_popup_request` disposition byte. The `link_*` ones are a link the
/// USER opened elsewhere (middle click, Ctrl or Shift with a click), and
/// reach only a client that set `PopupPolicySet.links`.
pub const Disposition = enum(u8) {
    new_tab = 0,
    new_window = 1,
    popup = 2,
    link_background = 3,
    link_tab = 4,
    link_window = 5,
};

/// `ev_cursor` cursor byte: a deliberately small CSS-cursor subset;
/// anything else resolves to `default`.
pub const Cursor = enum(u8) {
    default = 0,
    pointer = 1,
    text = 2,
    wait = 3,
    crosshair = 4,
    not_allowed = 5,
    grab = 6,
    grabbing = 7,
    ew_resize = 8,
    ns_resize = 9,
};

/// Modifier bits shared by every input frame.
pub const mod_shift: u32 = 1;
pub const mod_ctrl: u32 = 2;
pub const mod_alt: u32 = 4;
pub const mod_super: u32 = 8;
pub const mod_capslock: u32 = 16;
pub const mod_numlock: u32 = 32;
/// Mouse buttons that are down while the pointer moves, on pointer and wheel
/// frames: without them a page takes a drag for a hover (`event.buttons`). An
/// older helper ignores the bits.
pub const mod_button_left: u32 = 64;
pub const mod_button_middle: u32 = 128;
pub const mod_button_right: u32 = 256;

/// The bit of an `InputPointer.button`.
pub fn buttonMod(button: u8) u32 {
    return switch (button) {
        1 => mod_button_middle,
        2 => mod_button_right,
        else => mod_button_left,
    };
}

pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

/// A u32-length payload, distinct from a `str` (u16) because a semantic
/// snapshot of a real page routinely exceeds 64KB. Wrapped in a struct
/// so the generic encoder can tell the two apart by field TYPE.
pub const Text = struct { s: []const u8 };

/// `sem_snapshot_req` mode byte (append-only values).
///
/// `auto` answers with ONE coalesced delta from the tree as the client
/// last CONSUMED it straight to the current tree — spontaneous
/// mutations are folded helper-side and never pushed, so intermediate
/// churn cancels out. `full` restates the whole tree. `history` opts
/// back into the per-revision replay of every fold since the last
/// consume (bounded helper-side), for debugging pages whose changes
/// appear and vanish between snapshots. `peek` folds a fresh walk and
/// answers with the revision ONLY — nothing is consumed, so a wait that
/// polls the page cannot silently eat the delta the client is owed.
pub const SnapMode = enum(u8) { auto = 0, full = 1, history = 2, peek = 3, _ };

/// `sem_snapshot_req` detail byte.
pub const SnapDetail = enum(u8) { minimal = 0, normal = 1, full_text = 2, _ };

/// `sem_snapshot` kind byte; mirrors `semantic.Kind`.
pub const SnapKind = enum(u8) { full = 0, delta = 1, _ };

/// `sem_act` action byte. `click` and `hover` are synthesized through
/// the ORDINARY input path at the element centre, never scripted, so
/// the page sees `isTrusted`.
pub const SemAct = enum(u8) {
    click = 0,
    focus = 1,
    set_value = 2,
    scroll_into_view = 3,
    hover = 4,
    _,
};

/// `sem_query` kind byte (append-only values).
///
/// `visible` is the link-hints request: `arg` is "<vw> <vh>" (logical
/// px), and unlike the other kinds the helper answers it AFTER a fresh
/// DOM walk — hint rects must reflect the current scroll position,
/// which mutation observation alone never sees. The reply payload is
/// the tab-separated format of `semantic.View.renderHints`; the walk
/// folds into the live tree and deliberately does NOT advance the
/// consumed base.
/// `within_text` (capability-free: an older helper answers an unknown
/// kind with the find_text arm, whose header a client can tell apart)
/// takes a JSON `{text, name, role}` argument and answers the
/// candidates named `name` under the smallest node whose subtree also
/// contains `text` — "the Edit button in the row that says 10.47.1.106".
pub const SemQuery = enum(u8) {
    find_text = 0,
    subtree = 1,
    focused = 2,
    visible = 3,
    within_text = 4,
    /// Every form control in the live tree (optionally under the node
    /// id in the argument) with its value and states: what Apply would
    /// submit, without a DOM script.
    form = 5,
    /// Bounded live DOM review; JSON options and JSON result, no snapshot base consumed.
    review = 6,
    /// Page reading (capability `page-read`): `pageread.Options` as JSON
    /// in, `pageread.Reply` as JSON out, read off the live DOM.
    page = 7,
    _,

    /// Answered from the live shadow tree (`semantic.View.query`), which
    /// is what `web_query` exposes and what capability `query-live` keeps
    /// current. The others walk or read the DOM themselves.
    pub fn readsLiveTree(self: SemQuery) bool {
        return switch (self) {
            .find_text, .subtree, .focused, .within_text, .form => true,
            .visible, .review, .page => false,
            _ => false,
        };
    }

    /// The kinds a client may name in a `web_query`, read off this enum
    /// so a new kind is one edit here: the live-tree ones.
    pub fn fromName(name: []const u8) ?SemQuery {
        const qk = fromOperationName(name) orelse return null;
        return if (qk.readsLiveTree()) qk else null;
    }

    /// Internal review orchestration uses the query transport, not the public
    /// web_query vocabulary (whose results describe the cached semantic tree).
    pub fn fromOperationName(name: []const u8) ?SemQuery {
        const qk = std.meta.stringToEnum(SemQuery, name) orelse return null;
        return if (qk == .visible) null else qk;
    }
};

test "SemQuery.fromName reads the enum and withholds the hints walk" {
    try std.testing.expectEqual(SemQuery.find_text, SemQuery.fromName("find_text").?);
    try std.testing.expectEqual(SemQuery.within_text, SemQuery.fromName("within_text").?);
    try std.testing.expect(SemQuery.fromName("visible") == null);
    try std.testing.expect(SemQuery.fromName("bogus") == null);
    try std.testing.expect(SemQuery.fromName("page") == null);
    try std.testing.expect(SemQuery.fromName("review") == null);
    try std.testing.expectEqual(SemQuery.page, SemQuery.fromOperationName("page").?);
}

// ---------------------------------------------------------------------
// Frame payload types. Field ORDER is the wire order; every type carries
// its tag. Slice fields borrow from the decoded payload buffer.
// ---------------------------------------------------------------------

pub const Hello = struct {
    pub const tag: Tag = .hello;
    proto: u32,
    client_name: []const u8,
};

pub const HelloAck = struct {
    pub const tag: Tag = .hello_ack;
    proto: u32,
    engine_name: []const u8,
    engine_version: []const u8,
    caps: []const []const u8,

    pub fn encodeTo(self: HelloAck, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.proto);
        try putStr(gpa, out, self.engine_name);
        try putStr(gpa, out, self.engine_version);
        try putU16(gpa, out, @intCast(self.caps.len));
        for (self.caps) |cap| try putStr(gpa, out, cap);
    }

    /// Caller owns the returned `caps` slice (the strings themselves
    /// still borrow from `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !HelloAck {
        var cur = Cur{ .buf = payload };
        const proto = try cur.readU32();
        const name = try cur.readStr();
        const ver = try cur.readStr();
        const n = try cur.readU16();
        const caps = try gpa.alloc([]const u8, n);
        errdefer gpa.free(caps);
        for (caps) |*cap| cap.* = try cur.readStr();
        return .{ .proto = proto, .engine_name = name, .engine_version = ver, .caps = caps };
    }
};

/// THE SCALE CONTRACT, for every frame that carries geometry: `w`/`h` are
/// LOGICAL pixels, `scale_x1000` the real fractional device scale, and
/// the buffer the helper announces back is PHYSICAL,
/// `ceil(logical * scale)`. Input coordinates stay logical.
pub const ViewCreate = struct {
    pub const tag: Tag = .view_create;
    pub const optional_from = "max_fps";
    view: u32,
    w: u16,
    h: u16,
    scale_x1000: u16,
    context: u32,
    /// Optional trailing cap; zero preserves the GUI's monitor-driven policy.
    max_fps: u16 = 0,

    pub fn encodeTo(self: ViewCreate, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU16(gpa, out, self.w);
        try putU16(gpa, out, self.h);
        try putU16(gpa, out, self.scale_x1000);
        try putU32(gpa, out, self.context);
        if (self.max_fps != 0) try putU16(gpa, out, self.max_fps);
    }
};

/// `view_create` with the first url built in, gated by
/// `CAP_VIEW_CREATE_URL`.
///
/// It is a NEW frame rather than a url field on `ViewCreate` because the
/// wire is append-only: adding a field would change an existing frame's
/// layout, and an older peer would decode the next frame's bytes as
/// part of this one. The two frames are mutually exclusive per view —
/// send exactly one.
///
/// An empty `url` means the same as `view_create` (a blank document).
/// The point of the frame is that a NON-empty url produces exactly ONE
/// document: create-then-navigate always produced two (about:blank plus
/// the page), so a "did the load settle" test could be satisfied by the
/// blank one and hand back a snapshot of an empty page.
pub const ViewCreateUrl = struct {
    pub const tag: Tag = .view_create_url;
    pub const optional_from = "max_fps";
    view: u32,
    w: u16,
    h: u16,
    scale_x1000: u16,
    context: u32,
    url: []const u8,
    max_fps: u16 = 0,
    /// `FLAG_*` bits, gated by `CAP_VIEW_FLAGS`. Nonzero flags force the
    /// `max_fps` slot onto the wire (0 there still means "no cap").
    flags: u8 = 0,

    pub const FLAG_BACKGROUND: u8 = 1;
    pub const FLAG_NO_REDIRECT: u8 = 2;

    pub fn encodeTo(self: ViewCreateUrl, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU16(gpa, out, self.w);
        try putU16(gpa, out, self.h);
        try putU16(gpa, out, self.scale_x1000);
        try putU32(gpa, out, self.context);
        try putStr(gpa, out, self.url);
        if (self.max_fps != 0 or self.flags != 0) try putU16(gpa, out, self.max_fps);
        if (self.flags != 0) try putU8(gpa, out, self.flags);
    }
};

pub const ViewDestroy = struct {
    pub const tag: Tag = .view_destroy;
    view: u32,
};

pub const ColorScheme = enum(u8) { unchanged = 0, light = 1, dark = 2 };
pub const ReducedMotion = enum(u8) { unchanged = 0, reduce = 1, no_preference = 2 };
pub const Scrollbars = enum(u8) { unchanged = 0, hidden = 1, shown = 2 };

/// Sent before view creation; zero fields leave the engine's defaults unchanged.
pub const ViewEmulation = struct {
    pub const tag: Tag = .view_emulation;
    pub const optional_from = "scrollbars";
    view: u32,
    color_scheme: u8 = 0,
    reduced_motion: u8 = 0,
    scale_x1000: u16 = 0,
    /// A `Scrollbars` value, gated by `CAP_HIDE_SCROLLBARS`.
    scrollbars: u8 = 0,

    pub fn valid(self: ViewEmulation) bool {
        return self.color_scheme <= 2 and self.reduced_motion <= 2 and self.scrollbars <= 2 and
            (self.scale_x1000 == 0 or (self.scale_x1000 >= 500 and self.scale_x1000 <= 4000));
    }
};

/// Destroy a view's BROWSER while keeping the view (capability
/// `discard`): the id, its logical geometry, its scale and its current
/// address survive, everything the engine held for it does not.
///
/// Distinct from `view_hide`, which only stops the painting: after this
/// the page is gone from memory entirely. The next `view_show`,
/// `navigate`, `nav_action` or input frame for the id recreates the
/// browser at the stored address, so a client sees nothing but a
/// reload. NAVIGATION HISTORY IS LOST — back/forward start empty again,
/// as does any unsubmitted form state, which is the price of the
/// memory and the reason this is a deliberate client decision rather
/// than something the helper does on its own.
///
/// Discarding a view that has no browser is a no-op, so a client may
/// send it twice.
pub const ViewDiscard = struct {
    pub const tag: Tag = .view_discard;
    view: u32,
};

pub const ViewResize = struct {
    pub const tag: Tag = .view_resize;
    view: u32,
    w: u16,
    h: u16,
    scale_x1000: u16,
};

/// The real geometry around a view, in LOGICAL pixels (capability
/// `view-screen`): the monitor it is on (`screen`), what of it windows
/// may use (`avail`), its toplevel (`window`, origin included) and the
/// view's own top-left inside that toplevel. Owner-only; a later report
/// replaces the earlier one whole.
pub const ViewScreen = struct {
    pub const tag: Tag = .view_screen;
    view: u32,
    screen_x: i32 = 0,
    screen_y: i32 = 0,
    screen_w: u16,
    screen_h: u16,
    avail_x: i32 = 0,
    avail_y: i32 = 0,
    avail_w: u16,
    avail_h: u16,
    window_x: i32 = 0,
    window_y: i32 = 0,
    window_w: u16,
    window_h: u16,
    view_x: i32 = 0,
    view_y: i32 = 0,

    /// Every rect non-empty and the view's origin inside its window.
    pub fn valid(self: ViewScreen) bool {
        return self.screen_w != 0 and self.screen_h != 0 and self.avail_w != 0 and self.avail_h != 0 and
            self.window_w != 0 and self.window_h != 0 and
            self.view_x >= 0 and self.view_y >= 0 and self.view_x <= self.window_w and self.view_y <= self.window_h;
    }
};

pub const ViewShow = struct {
    pub const tag: Tag = .view_show;
    view: u32,
};

pub const ViewHide = struct {
    pub const tag: Tag = .view_hide;
    view: u32,
};

pub const Navigate = struct {
    pub const tag: Tag = .navigate;
    view: u32,
    url: []const u8,
};

fn putVisits(gpa: std.mem.Allocator, out: *std.ArrayList(u8), visits: []const navhistory.Visit) !void {
    try putU16(gpa, out, @intCast(visits.len));
    for (visits) |v| {
        try putStr(gpa, out, v.url);
        try putStr(gpa, out, v.title);
    }
}

/// @return visits whose text borrows from the payload; the caller frees the slice.
fn readVisits(cur: *Cur, gpa: std.mem.Allocator) ![]navhistory.Visit {
    const visits = try gpa.alloc(navhistory.Visit, try cur.readU16());
    errdefer gpa.free(visits);
    for (visits) |*v| v.* = .{ .url = try cur.readStr(), .title = try cur.readStr() };
    return visits;
}

/// The page of the view is `visits[at]`; the client navigates to it itself.
pub const NavHistorySet = NavHistory(.nav_history_set);

/// Where the view has been and can go; its page is `visits[at]`.
pub const EvNavHistory = NavHistory(.ev_nav_history);

fn NavHistory(comptime which: Tag) type {
    return struct {
        pub const tag: Tag = which;
        view: u32,
        at: u16,
        visits: []const navhistory.Visit,

        pub fn encodeTo(self: @This(), gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
            try putU32(gpa, out, self.view);
            try putU16(gpa, out, self.at);
            try putVisits(gpa, out, self.visits);
        }

        /// The caller frees `visits`; its text borrows from `payload`.
        pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !@This() {
            var cur = Cur{ .buf = payload };
            const view = try cur.readU32();
            const at = try cur.readU16();
            return .{ .view = view, .at = at, .visits = try readVisits(&cur, gpa) };
        }
    };
}

pub const NavAction = struct {
    pub const tag: Tag = .nav_action;
    view: u32,
    action: u8,
};

pub const InputPointer = struct {
    pub const tag: Tag = .input_pointer;
    view: u32,
    kind: u8,
    x: i32,
    y: i32,
    button: u8,
    clicks: u8,
    mods: u32,
};

pub const InputScroll = struct {
    pub const tag: Tag = .input_scroll;
    view: u32,
    x: i32,
    y: i32,
    dx: i32,
    dy: i32,
    mods: u32,
};

pub const InputKey = struct {
    pub const tag: Tag = .input_key;
    pub const optional_from = "ask";
    view: u32,
    kind: u8,
    keyval: u32,
    keycode: u32,
    mods: u32,
    text: []const u8,
    /// 1 = answer with `ev_key_unused` when the page has no use for it.
    ask: u8 = 0,
};

pub const InputIme = struct {
    pub const tag: Tag = .input_ime;
    view: u32,
    kind: u8,
    text: []const u8,
    cursor: i32,
};

pub const InputFocus = struct {
    pub const tag: Tag = .input_focus;
    /// `focused` for an assistant that is about to type: the page it types
    /// into gets the focus, and no window's word changes (`focus-kept`). A
    /// helper without that capability takes it for a plain 1.
    pub const FOR_INPUT: u8 = 2;
    view: u32,
    focused: u8,
};

/// `clipboard_read` mode byte (append-only values).
pub const ClipboardMode = enum(u8) { copy = 0, cut = 1, _ };

/// Insert clipboard text at the caret of `view`'s focused editable.
///
/// The CLIENT reads its own system clipboard and pushes the text; the
/// HELPER owns how it is inserted. That split is forced twice over: a
/// windowless browser's `ui::Clipboard` is not backed by the session
/// selection in any configuration this product can reach, and CEF's C
/// API exposes no clipboard read or write at all (`cef_frame_t`'s
/// cut/copy/paste are editor COMMANDS over that same empty clipboard).
/// `Text`, not `str`: `putStr` caps at 65535 and the client's `post`
/// swallows the overflow silently, so a large paste would vanish.
pub const InputPaste = struct {
    pub const tag: Tag = .input_paste;
    view: u32,
    text: Text,
};

/// Ask for `view`'s current selection text; answered by
/// `ev_clipboard_text` carrying the same `seq`. `mode = cut` also
/// deletes the selection helper-side, AFTER the answer is posted, so
/// copy-then-delete ordering cannot race a client round trip.
pub const ClipboardRead = struct {
    pub const tag: Tag = .clipboard_read;
    view: u32,
    seq: u32,
    mode: u8,
};

/// The answer to `clipboard_read`. `seq` echoes the request so a reply
/// that arrives after the user moved on is discardable.
pub const EvClipboardText = struct {
    pub const tag: Tag = .ev_clipboard_text;
    view: u32,
    seq: u32,
    text: Text,
};

/// `input_drag` kind byte (append-only values).
pub const DragKind = enum(u8) { enter = 0, over = 1, leave = 2, drop = 3, _ };

/// `InputDrag.ops` bits: the operations the drag's source allows.
pub const drag_op_copy: u8 = 1;
pub const drag_op_link: u8 = 2;
pub const drag_op_move: u8 = 4;

/// One step of an external drag over `view` (capability "drag-drop").
///
/// `enter` carries the drag's data; `over` and `leave` carry none. A
/// `drop` with `FLAG_DATA` REPLACES the data `enter` carried: the client
/// learned the real files only at the drop (remote entries staged on
/// demand), and the helper re-enters with them before dropping, so the
/// page sees one `dragleave`/`dragenter` pair more than usual. `files`
/// are absolute paths on the HELPER's host, so a client never sends its
/// own paths to a helper on another host. Coordinates are logical, as
/// in `input_pointer`.
pub const InputDrag = struct {
    pub const tag: Tag = .input_drag;
    pub const FLAG_DATA: u8 = 1;
    /// Most paths one frame carries; a longer list is truncated.
    pub const MAX_FILES: usize = 1024;

    view: u32,
    kind: u8,
    x: i32,
    y: i32,
    mods: u32,
    ops: u8,
    flags: u8 = 0,
    files: []const []const u8 = &.{},
    url: []const u8 = "",
    text: Text = .{ .s = "" },

    pub fn encodeTo(self: InputDrag, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU8(gpa, out, self.kind);
        try putI32(gpa, out, self.x);
        try putI32(gpa, out, self.y);
        try putU32(gpa, out, self.mods);
        try putU8(gpa, out, self.ops);
        try putU8(gpa, out, self.flags);
        const n: u16 = @intCast(@min(self.files.len, MAX_FILES));
        try putU16(gpa, out, n);
        for (self.files[0..n]) |f| try putStr(gpa, out, f);
        try putStr(gpa, out, self.url);
        try putText(gpa, out, self.text);
    }

    /// Caller frees `files` (`freeLists`); strings borrow from `payload`.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !InputDrag {
        var cur = Cur{ .buf = payload };
        var out: InputDrag = .{ .view = 0, .kind = 0, .x = 0, .y = 0, .mods = 0, .ops = 0 };
        out.view = try cur.readU32();
        out.kind = try cur.readU8();
        out.x = try cur.readI32();
        out.y = try cur.readI32();
        out.mods = try cur.readU32();
        out.ops = try cur.readU8();
        out.flags = try cur.readU8();
        out.files = try readStrList(&cur, gpa);
        errdefer gpa.free(out.files);
        out.url = try cur.readStr();
        out.text = try cur.readText();
        return out;
    }

    pub fn freeLists(self: InputDrag, gpa: std.mem.Allocator) void {
        gpa.free(self.files);
    }
};

pub const FrameBuffer = struct {
    pub const tag: Tag = .frame_buffer;
    view: u32,
    buf_id: u32,
    w: u16,
    h: u16,
    stride: u32,
};

/// Byte length of a frame with this geometry, or null when the helper
/// described one no consumer may map: a stride narrower than the row
/// makes any full-height walk read past the end of the mapping.
pub fn frameSize(w: u16, h: u16, stride: u32) ?usize {
    if (w == 0 or h == 0) return null;
    if (stride < @as(u32, w) * 4) return null;
    const size = @as(usize, stride) * @as(usize, h);
    if (size == 0) return null;
    return size;
}

test "frame geometry refuses a stride narrower than the row" {
    try std.testing.expectEqual(@as(?usize, 4096), frameSize(64, 16, 256));
    try std.testing.expect(frameSize(64, 16, 255) == null);
    try std.testing.expect(frameSize(0, 16, 256) == null);
    try std.testing.expect(frameSize(64, 0, 256) == null);
}

pub const FrameDamage = struct {
    pub const tag: Tag = .frame_damage;
    view: u32,
    buf_id: u32,
    gen: u32,
    rects: []const Rect,

    pub fn encodeTo(self: FrameDamage, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.buf_id);
        try putU32(gpa, out, self.gen);
        try putU16(gpa, out, @intCast(self.rects.len));
        for (self.rects) |r| {
            try putU16(gpa, out, r.x);
            try putU16(gpa, out, r.y);
            try putU16(gpa, out, r.w);
            try putU16(gpa, out, r.h);
        }
    }

    /// Caller owns the returned `rects` slice.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !FrameDamage {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const buf_id = try cur.readU32();
        const gen = try cur.readU32();
        const n = try cur.readU16();
        const rects = try gpa.alloc(Rect, n);
        errdefer gpa.free(rects);
        for (rects) |*r| {
            r.x = try cur.readU16();
            r.y = try cur.readU16();
            r.w = try cur.readU16();
            r.h = try cur.readU16();
        }
        return .{ .view = view, .buf_id = buf_id, .gen = gen, .rects = rects };
    }
};

pub const FrameRelease = struct {
    pub const tag: Tag = .frame_release;
    view: u32,
    buf_id: u32,
};

/// Ask the engine to produce ONE frame ("external begin frame"). The
/// client's request rate IS the view's frame rate, so a client that
/// stops asking gets a still page — see the helper's watchdog, which
/// keeps a self-paced floor under exactly that case.
///
/// There is deliberately no per-request acknowledgement: whether a
/// request produced pixels is already observable as a `frame_damage`
/// for the view, and an ack frame would double the socket traffic of
/// the whole path to say something the client can count.
pub const FrameRequest = struct {
    pub const tag: Tag = .frame_request;
    view: u32,
    /// Reserved, must be 0. Room for future per-request hints (force a
    /// full repaint, "this one is a resize settle", …) without a tag.
    flags: u8,
};

/// Client -> helper (capability "frame-repaint"): repaint the view now
/// and say so with `ev_frame_repainted{token}`. Unlike `frame_request`
/// this one IS acknowledged: the answer is a fence, and a paint alone
/// cannot say whether it was drawn before or after the request.
pub const FrameRepaint = struct {
    pub const tag: Tag = .frame_repaint;
    view: u32,
    /// Client-chosen; echoed by the answer.
    token: u32,
};

/// What a `frame_repaint` achieved; the one vocabulary both sides read.
pub const RepaintOutcome = enum(u8) {
    /// The renderer drew the view after it received the request, and
    /// that frame reached this connection before this answer.
    painted = 0,
    /// No such view on this connection.
    no_view = 1,
    /// Hidden, discarded or browserless: nothing is drawn until shown.
    not_drawing = 2,
    /// The engine refused or did not finish the repaint in time.
    failed = 3,
    /// The view's frames travel in-band (`frame_inline`/`frame_encoded`),
    /// which leave on the flush's schedule: this fence does not cover them.
    in_band = 4,
    _,
};

/// Helper -> client: the answer to one `frame_repaint`, sent exactly once.
pub const EvFrameRepainted = struct {
    pub const tag: Tag = .ev_frame_repainted;
    view: u32,
    token: u32,
    /// A `RepaintOutcome`.
    outcome: u8,
};

/// Client -> helper: cap this view's frame production at `fps` (0 =
/// engine maximum). With the engine's own scheduler pacing paints —
/// the default since external begin frames measured a fixed ~30ms of
/// added input latency — this is how `browser_max_fps` and the display's
/// real refresh rate reach the engine (`set_windowless_frame_rate`).
pub const ViewMaxFps = struct {
    pub const tag: Tag = .view_max_fps;
    view: u32,
    fps: u16,
};

/// Max planes in a `frame_dmabuf`; matches CEF's
/// kAcceleratedPaintMaxPlanes and DRM's own limit.
pub const MAX_PLANES = 4;

/// One dma-buf plane: where it sits in the object its fd names.
pub const Plane = struct { stride: u32, offset: u32 };

/// A GPU frame: the planes of a dma-buf the engine just rendered into,
/// with one SCM_RIGHTS descriptor per plane attached to the frame.
///
/// `buf_id` identifies the underlying BUFFER, not the paint: the engine
/// renders into a small pool and cycles through it, so a client that
/// caches its imported texture per `buf_id` imports each pool member
/// once instead of once per frame. The descriptors are sent every time
/// anyway (a stateless sender is worth four `dup`s a frame); a client
/// that already has the buffer just closes them.
///
/// There are deliberately no damage rects: the import is zero-copy, so
/// there is nothing for the client to upload selectively. `gen` is the
/// same monotonic per-view paint counter `frame_damage` carries.
///
/// Buffer contents are NOT owned by the client: the engine writes into
/// the pool again as soon as it comes round, which is the same benign
/// tearing the memfd path documents.
pub const FrameDmabuf = struct {
    pub const tag: Tag = .frame_dmabuf;
    view: u32,
    buf_id: u32,
    gen: u32,
    /// PHYSICAL pixels, like `frame_buffer`'s w/h.
    w: u16,
    h: u16,
    /// DRM FourCC (`DRM_FORMAT_ARGB8888` and friends), not a CEF enum.
    fourcc: u32,
    /// DRM format modifier; 0 is LINEAR.
    modifier: u64,
    nplanes: u8,
    planes: [MAX_PLANES]Plane,

    pub fn encodeTo(self: FrameDmabuf, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.buf_id);
        try putU32(gpa, out, self.gen);
        try putU16(gpa, out, self.w);
        try putU16(gpa, out, self.h);
        try putU32(gpa, out, self.fourcc);
        try putU32(gpa, out, @truncate(self.modifier));
        try putU32(gpa, out, @truncate(self.modifier >> 32));
        try putU8(gpa, out, self.nplanes);
        for (self.planes[0..self.nplanes]) |p| {
            try putU32(gpa, out, p.stride);
            try putU32(gpa, out, p.offset);
        }
    }

    /// Not `decodeAlloc`: the plane count is bounded, so the frame
    /// decodes into a fixed array and needs no allocator.
    pub fn decodeFrom(payload: []const u8) !FrameDmabuf {
        var cur = Cur{ .buf = payload };
        var out: FrameDmabuf = .{
            .view = try cur.readU32(),
            .buf_id = try cur.readU32(),
            .gen = try cur.readU32(),
            .w = try cur.readU16(),
            .h = try cur.readU16(),
            .fourcc = try cur.readU32(),
            .modifier = 0,
            .nplanes = 0,
            .planes = @splat(.{ .stride = 0, .offset = 0 }),
        };
        const lo = try cur.readU32();
        const hi = try cur.readU32();
        out.modifier = @as(u64, lo) | (@as(u64, hi) << 32);
        const n = try cur.readU8();
        if (n == 0 or n > MAX_PLANES) return error.BadPlaneCount;
        out.nplanes = n;
        for (out.planes[0..n]) |*p| {
            p.stride = try cur.readU32();
            p.offset = try cur.readU32();
        }
        return out;
    }
};

/// Client -> helper: select the frame family (capability
/// "frames-inline"). mode 0 = shm/dma-buf (the default), 1 = inline.
/// Applies to every buffer allocated AFTER it lands, so a client that
/// wants inline frames sends it right after `hello`, before any view
/// exists. There is deliberately no per-view granularity: one client is
/// either descriptor-capable or it is not.
pub const FrameMode = struct {
    pub const tag: Tag = .frame_mode;
    mode: u8,
};

pub const frame_mode_shm: u8 = 0;
pub const frame_mode_inline: u8 = 1;

/// `InlineRect.enc`: raw BGRA rows (w*h*4 bytes), or a raw-deflate
/// stream of exactly those bytes (`wlhost/zpool.zig`, the same codec
/// pool updates on the native app pipe use). Append-only values.
pub const inline_enc_raw: u8 = 0;
pub const inline_enc_deflate: u8 = 1;

/// One damaged rect of an inline frame, pixels included. `data` borrows
/// from the decoded payload buffer.
pub const InlineRect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    enc: u8,
    data: []const u8,
};

/// Helper -> client, capability "frames-inline": damaged rects of a
/// paint, pixels carried IN-BAND (`Text`-sized: a full frame is far
/// beyond a `str`). w/h are the PHYSICAL surface size, rect coordinates
/// are physical too — the same contract as `frame_buffer`/`frame_damage`
/// with the memfd replaced by the payload. One paint may arrive as
/// SEVERAL frame_inline messages (large damage is banded so no single
/// frame approaches MAX_FRAME); each is self-contained and presentable
/// on receipt. `gen` is the same monotonic per-view paint counter the
/// other families carry.
pub const FrameInline = struct {
    pub const tag: Tag = .frame_inline;
    view: u32,
    gen: u32,
    w: u16,
    h: u16,
    rects: []const InlineRect,

    pub fn encodeTo(self: FrameInline, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.gen);
        try putU16(gpa, out, self.w);
        try putU16(gpa, out, self.h);
        try putU16(gpa, out, @intCast(self.rects.len));
        for (self.rects) |r| {
            try putU16(gpa, out, r.x);
            try putU16(gpa, out, r.y);
            try putU16(gpa, out, r.w);
            try putU16(gpa, out, r.h);
            try putU8(gpa, out, r.enc);
            try putText(gpa, out, .{ .s = r.data });
        }
    }

    /// Caller owns the returned `rects` slice; each rect's `data` still
    /// borrows from `payload`.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !FrameInline {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const gen = try cur.readU32();
        const w = try cur.readU16();
        const h = try cur.readU16();
        const n = try cur.readU16();
        const rects = try gpa.alloc(InlineRect, n);
        errdefer gpa.free(rects);
        for (rects) |*r| {
            r.x = try cur.readU16();
            r.y = try cur.readU16();
            r.w = try cur.readU16();
            r.h = try cur.readU16();
            r.enc = try cur.readU8();
            r.data = (try cur.readText()).s;
        }
        return .{ .view = view, .gen = gen, .w = w, .h = h, .rects = rects };
    }
};

/// Logical `frame_encoded` frames a helper keeps unacknowledged at most,
/// per view; damage merges while the window is full.
pub const ENCODED_WINDOW = 2;

/// Payload bytes one `frame_encoded` message carries at most; a larger
/// logical frame is split across messages, only the final one `last`.
pub const ENCODED_MSG_BUDGET: usize = 4 << 20;

/// Client -> helper, capability "frames-encoded": receive `view` (an
/// owned inline view or an observer alias) as `frame_encoded` from now
/// on. `codecs` lists the `vcodec.Codec` ids the client decodes, in its
/// preference order; empty means lossless only. Sending it again changes
/// the list and restarts the stream at a keyframe of the whole surface,
/// which is also how a client recovers a stream it could not decode.
pub const FrameEncode = struct {
    pub const tag: Tag = .frame_encode;
    view: u32,
    codecs: []const u8,
};

/// `EncodedPart.kind`: a pixcodec body (`wlhost/pixcodec.zig`
/// `appendBody`) decoding to `w*h*4` tight BGRA at x,y, or one
/// length-prefixed vcodec tile (`vcodec.appendTile`) for the whole
/// surface. Append-only values.
pub const encoded_lossless: u8 = 0;
pub const encoded_video: u8 = 1;

/// One piece of an encoded frame; `data` borrows from the payload.
pub const EncodedPart = struct {
    kind: u8,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    data: []const u8,
};

/// Helper -> client, capability "frames-encoded": one message of logical
/// frame `serial` for `view` (in the receiver's namespace, as
/// `frame_inline`). w/h are the physical surface; `gen` the paint
/// counter. A logical frame spans one or more messages sharing `serial`,
/// the final one with `last = 1`, which is what `frame_ack` answers.
pub const FrameEncoded = struct {
    pub const tag: Tag = .frame_encoded;
    view: u32,
    serial: u64,
    gen: u32,
    w: u16,
    h: u16,
    last: u8,
    parts: []const EncodedPart,

    pub fn encodeTo(self: FrameEncoded, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU64(gpa, out, self.serial);
        try putU32(gpa, out, self.gen);
        try putU16(gpa, out, self.w);
        try putU16(gpa, out, self.h);
        try putU8(gpa, out, self.last);
        try putU16(gpa, out, @intCast(self.parts.len));
        for (self.parts) |p| {
            try putU8(gpa, out, p.kind);
            try putU16(gpa, out, p.x);
            try putU16(gpa, out, p.y);
            try putU16(gpa, out, p.w);
            try putU16(gpa, out, p.h);
            try putText(gpa, out, .{ .s = p.data });
        }
    }

    /// Caller owns the returned `parts` slice; each part's `data` still
    /// borrows from `payload`. Bytes past the parts are a newer helper's
    /// trailing fields and are ignored.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !FrameEncoded {
        var cur = Cur{ .buf = payload };
        var out: FrameEncoded = .{
            .view = try cur.readU32(),
            .serial = try cur.readU64(),
            .gen = try cur.readU32(),
            .w = try cur.readU16(),
            .h = try cur.readU16(),
            .last = try cur.readU8(),
            .parts = &.{},
        };
        const n = try cur.readU16();
        const parts = try gpa.alloc(EncodedPart, n);
        errdefer gpa.free(parts);
        for (parts) |*p| {
            p.kind = try cur.readU8();
            p.x = try cur.readU16();
            p.y = try cur.readU16();
            p.w = try cur.readU16();
            p.h = try cur.readU16();
            p.data = (try cur.readText()).s;
        }
        out.parts = parts;
        return out;
    }
};

/// Client -> helper, capability "frames-encoded": logical frame `serial`
/// of `view` was applied. Cumulative: it retires every older serial too.
/// A serial the helper no longer waits for is ignored.
pub const FrameAck = struct {
    pub const tag: Tag = .frame_ack;
    view: u32,
    serial: u64,
};

pub const EvLoad = struct {
    pub const tag: Tag = .ev_load;
    view: u32,
    state: u8,
    url: []const u8,
};

pub const EvLoadError = struct {
    pub const tag: Tag = .ev_load_error;
    view: u32,
    code: i32,
    url: []const u8,
    msg: []const u8,
};

/// Helper -> client, capability `load-retry`: the main-frame load of
/// `url` failed with `code` (`msg` its symbolic name) and the helper is
/// loading it again on its own. No `ev_load_error` is posted for the
/// failed attempt; the retried load then reports as any load does.
pub const EvLoadRetry = struct {
    pub const tag: Tag = .ev_load_retry;
    view: u32,
    code: i32,
    url: []const u8,
    msg: []const u8,
};

pub const EvTitle = struct {
    pub const tag: Tag = .ev_title;
    view: u32,
    title: []const u8,
};

/// A document named its icon, or a script changed it.
pub const EvFavicon = struct {
    pub const tag: Tag = .ev_favicon;
    view: u32,
    url: []const u8,
};

/// Fetch that icon, as the page would. Answered by one `ev_site_icon`, or by
/// none when the page names another one or goes before it is there.
pub const SiteIconReq = struct {
    pub const tag: Tag = .site_icon_req;
    view: u32,
};

/// The icon as premultiplied BGRA rows without a gap, or nothing (0 by 0)
/// when there is none to be had.
pub const EvSiteIcon = struct {
    pub const tag: Tag = .ev_site_icon;
    view: u32,
    w: u16,
    h: u16,
    pixels: []const u8,

    /// The size and the rows agree, and it is no larger than was agreed on.
    pub fn valid(self: EvSiteIcon) bool {
        if (self.w == 0 or self.h == 0 or self.w > SITE_ICON_PX or self.h > SITE_ICON_PX) return false;
        return self.pixels.len == @as(usize, self.w) * self.h * 4;
    }
};
/// No larger one is sent, or taken.
pub const SITE_ICON_PX = 64;

pub const EvNavState = struct {
    pub const tag: Tag = .ev_nav_state;
    view: u32,
    can_back: u8,
    can_fwd: u8,
    loading: u8,
    url: []const u8,
};

/// A page asked for a popup. The helper never opens one: it cancels
/// and reports, so the client decides between a tab, a window and a
/// refusal.
///
/// `user_gesture` is an OPTIONAL TRAILING field (a defaulted field, see
/// `decode`): a payload that ends before it reads as "field absent"
/// instead of `error.Truncated`. It defaults to 1 (a gesture) when
/// absent, so a client with a popup policy keeps a pre-gesture helper's
/// popups working exactly as before rather than blocking all of them.
/// Nothing may be appended after it unless it has a default too, and
/// no EXISTING field may ever be widened or reordered.
pub const EvPopupRequest = struct {
    pub const tag: Tag = .ev_popup_request;
    pub const optional_from = "user_gesture";
    view: u32,
    url: []const u8,
    disposition: u8,
    /// 1 when the page asked from inside a real user interaction.
    user_gesture: u8 = 1,
};

/// The page put something on full screen (`on` = 1), or it is over.
pub const EvFullscreen = struct {
    pub const tag: Tag = .ev_fullscreen;
    view: u32,
    on: u8,
};

/// End it from outside, as Escape does in a browser: the page hears it as
/// `fullscreenchange`. Answered by `ev_fullscreen`.
pub const FullscreenExit = struct {
    pub const tag: Tag = .fullscreen_exit;
    view: u32,
};

/// Whether the desktop is dark, for every page of this helper.
pub const DesktopScheme = struct {
    pub const tag: Tag = .desktop_scheme;
    dark: u8,
};

/// What the pointer is over, "" when it is over nothing of the kind.
pub const EvHoverText = struct {
    pub const tag: Tag = .ev_hover_text;
    view: u32,
    kind: u8,
    text: []const u8,
};
/// `EvHoverText.kind`: the address a click would open. It is the engine's
/// word, not the page's.
pub const hover_link: u8 = 1;
/// A tooltip: the page's own text.
pub const hover_tip: u8 = 2;

/// The page left this key alone (`InputKey.ask`).
pub const EvKeyUnused = struct {
    pub const tag: Tag = .ev_key_unused;
    view: u32,
    keyval: u32,
    mods: u32,
};

/// Popup blocking, pushed AHEAD of the decision.
///
/// `on_before_popup` must answer synchronously, so the helper cannot
/// ask the client at decision time; the client instead keeps the
/// helper's copy of the policy current. `view == 0` sets the
/// connection default; any other value is that view's override, which
/// is how a per-site "allow popups here" reaches the engine.
/// Unset = BLOCK, so a client that never sends this is unchanged.
pub const PopupPolicySet = struct {
    pub const tag: Tag = .popup_policy_set;
    pub const optional_from = "links";
    view: u32,
    mode: u8,
    /// 1 = this client opens links the user sends to a new tab or window
    /// (`Disposition.link_*`). Without it the engine follows them in place.
    links: u8 = 0,
};

pub const popup_mode_block: u8 = 0;
pub const popup_mode_allow: u8 = 1;

pub const page_popup_opened: u8 = 1;
pub const page_popup_closed: u8 = 2;

/// A popup the engine really opened, keeping its opener relationship.
///
/// Deliberately has NO field named `view`: the id translation layer
/// keys on that name, and an engine-minted `view` would make it treat
/// the whole frame as untranslatable and skip `owner_view` — which IS
/// a client id and must be translated. `EvWebextPopup` is the shape
/// this copies.
///
/// `chromeless` reports that the page asked for a popup-shaped window
/// (`cef_popup_features_t.isPopup`), so the client can present it as
/// one instead of as a full-size tab.
pub const EvPagePopup = struct {
    pub const tag: Tag = .ev_page_popup;
    owner_view: u32,
    popup_view: u32,
    state: u8,
    disposition: u8,
    user_gesture: u8,
    chromeless: u8,
    w: u16,
    h: u16,
    url: []const u8,
    frame_name: []const u8,
    /// Null is a legacy announcement; an empty snapshot explicitly means no enforced policy.
    policy: ?Text = null,
    block_ads: u8 = 1,

    pub fn encodeTo(self: EvPagePopup, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.owner_view);
        try putU32(gpa, out, self.popup_view);
        try putU8(gpa, out, self.state);
        try putU8(gpa, out, self.disposition);
        try putU8(gpa, out, self.user_gesture);
        try putU8(gpa, out, self.chromeless);
        try putU16(gpa, out, self.w);
        try putU16(gpa, out, self.h);
        try putStr(gpa, out, self.url);
        try putStr(gpa, out, self.frame_name);
        if (self.policy) |snapshot| {
            try putU8(gpa, out, self.block_ads);
            try putText(gpa, out, snapshot);
        }
    }

    pub fn decodeFrom(payload: []const u8) !EvPagePopup {
        var cur = Cur{ .buf = payload };
        var ev = EvPagePopup{
            .owner_view = try cur.readU32(),
            .popup_view = try cur.readU32(),
            .state = try cur.readU8(),
            .disposition = try cur.readU8(),
            .user_gesture = try cur.readU8(),
            .chromeless = try cur.readU8(),
            .w = try cur.readU16(),
            .h = try cur.readU16(),
            .url = try cur.readStr(),
            .frame_name = try cur.readStr(),
        };
        if (cur.pos < payload.len) {
            ev.block_ads = try cur.readU8();
            ev.policy = try cur.readText();
        }
        return ev;
    }
};

pub const EvCursor = struct {
    pub const tag: Tag = .ev_cursor;
    view: u32,
    cursor: u8,
};

pub const EvConsole = struct {
    pub const tag: Tag = .ev_console;
    view: u32,
    level: u8,
    msg: []const u8,
};

pub const EvCrashed = struct {
    pub const tag: Tag = .ev_crashed;
    view: u32,
};

pub const EvPageHung = struct {
    pub const tag: Tag = .ev_page_hung;
    view: u32,
    /// 0 = the page answers again; whatever was asked is moot.
    hung: u8,
};

/// Per view, and it outlives a navigation. Off unless asked for.
pub const LoginWatch = struct {
    pub const tag: Tag = .login_watch;
    view: u32,
    on: u8,
};

/// Holds a password: a client keeps it only as long as it asks its user, and
/// no log may have it.
pub const EvLoginUsed = struct {
    pub const tag: Tag = .ev_login_used;
    view: u32,
    /// The site it was typed into, as the browser process knows it.
    origin: []const u8,
    /// Empty when the page has no field that looks like the name.
    login: []const u8,
    password: []const u8,
};

pub const PageHungAnswer = struct {
    pub const tag: Tag = .page_hung_answer;
    view: u32,
    /// 1 = end the script; a page that still does not answer, or hangs a
    /// second time, loses its process (`ev_crashed`). 0 = wait, and say so
    /// again if it still hangs 10 seconds from now.
    stop: u8,
};

// -- find / zoom / context menu (0x50 block, caps "find"/"zoom"/
//    "context-menu") --------------------------------------------------

/// Find-in-page. `find_next = 0` starts a NEW search for `text`
/// (highlighting every match; CEF 158 goes to none of them); `find_next = 1`
/// steps through the current search's matches in `forward` direction.
pub const Find = struct {
    pub const tag: Tag = .find;
    view: u32,
    forward: u8,
    match_case: u8,
    find_next: u8,
    text: []const u8,
};

/// End the search. `clear_selection = 1` also drops the highlight the
/// active match left behind.
pub const FindStop = struct {
    pub const tag: Tag = .find_stop;
    view: u32,
    clear_selection: u8,
};

/// USER zoom for a view, as the engine's log-scale zoom LEVEL x100:
/// factor = 1.2 ^ (level_x100 / 100), so +100 is one conventional
/// browser zoom step (120%) and 0 resets. Distinct from the DPR zoom
/// the helper applies internally — the helper adds
/// the two, so the client only ever speaks user intent.
pub const SetZoom = struct {
    pub const tag: Tag = .set_zoom;
    view: u32,
    level_x100: i32,
};

/// Match count for the current search. Several non-final updates may
/// precede the `final = 1` one as the engine keeps counting.
pub const EvFindResult = struct {
    pub const tag: Tag = .ev_find_result;
    view: u32,
    /// Total matches found so far.
    count: i32,
    /// 1-based ordinal of the active match, 0 when there is none.
    active: i32,
    final: u8,
};

/// `ev_context_menu` flags bit: the hit test found a link, and
/// `link_url` carries it.
pub const ctx_flag_link: u8 = 1;
/// `ev_context_menu` flags bit: the hit test is an editable field.
pub const ctx_flag_editable: u8 = 2;
/// `ev_context_menu` flags bit: the hit test found an image, and
/// `src_url` carries its source.
pub const ctx_flag_image: u8 = 4;
/// `ev_context_menu` flags bit: text is selected, and
/// `selection_text` carries it.
pub const ctx_flag_selection: u8 = 8;

/// The page asked for a context menu (the engine's own menu is
/// suppressed). x/y are LOGICAL view coordinates, same space as
/// `input_pointer`.
///
/// `src_url` and `selection_text` are OPTIONAL TRAILING fields under
/// the same rule `EvPopupRequest.user_gesture` established: a payload
/// that ends early reads as "absent" (empty), existing fields are
/// never widened or reordered, and anything appended later must keep
/// the rule.
pub const EvContextMenu = struct {
    pub const tag: Tag = .ev_context_menu;
    pub const optional_from = "src_url";
    view: u32,
    x: i32,
    y: i32,
    flags: u8,
    link_url: []const u8,
    /// Image/media source under the click (`ctx_flag_image`).
    src_url: []const u8 = "",
    /// Selected text at menu time (`ctx_flag_selection`), truncated
    /// by the helper to a sane length for a menu row.
    selection_text: []const u8 = "",
};

// -- TLS interstitials (capability "tls") -----------------------------

/// The engine refused a certificate and is HOLDING the request. Exactly
/// one `cert_decision` for the same view resolves it; until then the
/// load is neither committed nor failed, so a client that never answers
/// leaves the page hanging (view destruction cancels it helper-side).
///
/// `code` is the engine's own error number, the same space
/// `ev_load_error` uses, and `msg` its symbolic name. `fingerprint` is
/// the certificate's SHA-256 as lowercase hex, or empty when the engine
/// gave no certificate to hash — never trust it to be present.
pub const EvCertError = struct {
    pub const tag: Tag = .ev_cert_error;
    view: u32,
    code: i32,
    /// The url whose request is held.
    url: []const u8,
    /// Host of `url`, extracted helper-side so every client agrees on
    /// what the interstitial names.
    host: []const u8,
    msg: []const u8,
    subject: []const u8,
    issuer: []const u8,
    fingerprint: []const u8,
};

/// Answer to `ev_cert_error`. `proceed = 1` continues the request with
/// the certificate accepted FOR THIS REQUEST only — nothing is
/// remembered helper-side, deliberately: a persisted exception is a
/// stored security decision and belongs to whoever owns site settings,
/// not to a stateless render helper.
pub const CertDecision = struct {
    pub const tag: Tag = .cert_decision;
    view: u32,
    proceed: u8,
};

// -- permission prompts (capability "permissions") --------------------

/// Permission bits, deliberately OUR OWN numbering: an engine's
/// permission enum is not part of this wire. Anything the helper cannot
/// map lands in `perm_other`, which a client must still be able to name
/// and prompt for.
pub const perm_geolocation: u32 = 1 << 0;
pub const perm_notifications: u32 = 1 << 1;
pub const perm_camera: u32 = 1 << 2;
pub const perm_microphone: u32 = 1 << 3;
pub const perm_midi: u32 = 1 << 4;
pub const perm_clipboard: u32 = 1 << 5;
pub const perm_pointer_lock: u32 = 1 << 6;
pub const perm_idle_detection: u32 = 1 << 7;
pub const perm_storage_access: u32 = 1 << 8;
pub const perm_window_management: u32 = 1 << 9;
pub const perm_protected_media: u32 = 1 << 10;
pub const perm_local_fonts: u32 = 1 << 11;
pub const perm_file_system: u32 = 1 << 12;
pub const perm_downloads: u32 = 1 << 13;
pub const perm_sensors: u32 = 1 << 14;
pub const perm_vr: u32 = 1 << 15;
pub const perm_other: u32 = 1 << 31;

/// A page asked for a permission and the engine is HOLDING the request.
/// `prompt` identifies it for the matching `permission_decision`; ids
/// are unique per helper process, not per view.
pub const EvPermission = struct {
    pub const tag: Tag = .ev_permission;
    view: u32,
    prompt: u64,
    /// Origin as the engine reports it ("https://example.com").
    origin: []const u8,
    /// One or more `perm_*` bits; a single prompt can carry several
    /// (a call asking for camera AND microphone is one decision).
    types: u32,
};

/// Answer to `ev_permission`. An id the helper no longer holds — the
/// page navigated away, the view went — is ignored, so a client may
/// always answer late.
pub const PermissionDecision = struct {
    pub const tag: Tag = .permission_decision;
    view: u32,
    prompt: u64,
    allow: u8,
};

// -- federated sign-in (capability "fedcm") ----------------------------

/// What an `ev_fedcm_dialog` asks of the client.
pub const FedcmKind = enum(u8) {
    /// Choose one of `accounts`, or dismiss.
    accounts = 0,
    /// The engine is already signing `accounts[0]` in (a returning account); only a dismiss can stop it.
    auto_signin = 1,
    /// The provider wants the user signed in to IT first; `proceed` opens its sign-in page as a page popup.
    confirm_login = 2,
    /// The provider refused the sign-in; a dismiss acknowledges it.
    failed = 3,
    /// The provider's sign-in popup went away with nobody signed in and the engine cannot end the page's request
    /// from outside: `proceed` opens the sign-in page again, and only a navigation of the view ends the wait.
    login_abandoned = 4,
    _,
};

/// `FedcmAccount.flags`: the account has not been used on this site, so the provider will share its name,
/// email address and picture with the site; `terms_url`/`privacy_url` are the site's own, when it named any.
pub const fedcm_account_new: u8 = 1;

/// One account of an `ev_fedcm_dialog`, addressed by its INDEX in `accounts`. The provider's own account id
/// never crosses the wire.
pub const FedcmAccount = struct {
    name: []const u8,
    email: []const u8,
    given_name: []const u8,
    picture_url: []const u8,
    /// The identity provider's config url, which names who vouches for the account.
    idp: []const u8,
    terms_url: []const u8,
    privacy_url: []const u8,
    flags: u8,
};

/// The engine is HOLDING a federated sign-in of `view` on the client. `dialog` identifies it for the matching
/// `fedcm_decision` and is unique per helper process; a newer dialog for the same view replaces an older one.
/// Sent to the view's owner only: account names and addresses are never fanned out to an observer.
pub const EvFedcmDialog = struct {
    pub const tag: Tag = .ev_fedcm_dialog;
    view: u32,
    dialog: u32,
    /// A `FedcmKind`.
    kind: u8,
    /// The engine's own wording of what is asked ("Sign in to example.com"); may be empty.
    title: []const u8,
    subtitle: []const u8,
    accounts: []const FedcmAccount,

    pub fn encodeTo(self: EvFedcmDialog, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.dialog);
        try putU8(gpa, out, self.kind);
        try putStr(gpa, out, self.title);
        try putStr(gpa, out, self.subtitle);
        try putU16(gpa, out, @intCast(self.accounts.len));
        for (self.accounts) |a| {
            try putStr(gpa, out, a.name);
            try putStr(gpa, out, a.email);
            try putStr(gpa, out, a.given_name);
            try putStr(gpa, out, a.picture_url);
            try putStr(gpa, out, a.idp);
            try putStr(gpa, out, a.terms_url);
            try putStr(gpa, out, a.privacy_url);
            try putU8(gpa, out, a.flags);
        }
    }

    /// @return a dialog whose `accounts` slice the caller frees; its strings borrow from `payload`.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !EvFedcmDialog {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const dialog = try cur.readU32();
        const kind = try cur.readU8();
        const title = try cur.readStr();
        const subtitle = try cur.readStr();
        const n = try cur.readU16();
        const accounts = try gpa.alloc(FedcmAccount, n);
        errdefer gpa.free(accounts);
        for (accounts) |*a| {
            a.name = try cur.readStr();
            a.email = try cur.readStr();
            a.given_name = try cur.readStr();
            a.picture_url = try cur.readStr();
            a.idp = try cur.readStr();
            a.terms_url = try cur.readStr();
            a.privacy_url = try cur.readStr();
            a.flags = try cur.readU8();
        }
        return .{ .view = view, .dialog = dialog, .kind = kind, .title = title, .subtitle = subtitle, .accounts = accounts };
    }
};

/// `dialog` of `view` is no longer waiting: answered, ended by a navigation, or replaced by a newer one.
pub const EvFedcmClosed = struct {
    pub const tag: Tag = .ev_fedcm_closed;
    view: u32,
    dialog: u32,
};

/// `fedcm_decision` action byte.
pub const FedcmAct = enum(u8) {
    /// Withdraw without a verdict on the site (a client that cannot ask anybody, a pane going away).
    dismiss = 0,
    /// Sign in with `accounts[account]`.
    select = 1,
    /// The USER closed the dialog; the engine may hold the site back from asking again for a while.
    close = 2,
    /// `confirm_login` and `login_abandoned`: open the provider's sign-in page.
    proceed = 3,
    _,
};

/// Answer to `ev_fedcm_dialog`. It names ONE dialog: an id the helper no longer holds is ignored, so a late
/// answer can never approve a later request, and nothing about it is remembered on either side.
pub const FedcmDecision = struct {
    pub const tag: Tag = .fedcm_decision;
    view: u32,
    dialog: u32,
    /// A `FedcmAct`.
    action: u8,
    /// `select`: the index into the dialog's `accounts`.
    account: u32,
};

// -- downloads (0x78 block, capability "downloads") -------------------

/// The page started a download and the engine is HOLDING its target
/// decision. Exactly one `download_decide` for the same id resolves it;
/// until then the bytes may already be streaming into the engine's own
/// staging, but nothing lands anywhere the user can see. `id` is the
/// ENGINE's download id, unique per helper process. View destruction
/// (and `view_discard`) cancels every held or running download of the
/// view helper-side, so a client that never answers leaks nothing.
///
/// `total` is 0 when the server sent no length. `mime` may be empty.
///
/// `req` is the OPTIONAL TRAILING field (the `ev_popup_request` shape):
/// it echoes the `download_start.req` of the client request that asked
/// for this download, and is 0 for one the page started by itself. A
/// short payload from an older helper decodes as 0, which is exactly
/// "the page started it" — the only behaviour that helper had.
pub const EvDownloadOffer = struct {
    pub const tag: Tag = .ev_download_offer;
    pub const optional_from = "req";
    view: u32,
    id: u32,
    total: u64,
    url: []const u8,
    /// Engine-suggested file name, never a path.
    name: []const u8,
    mime: []const u8,
    req: u32 = 0,
};

/// Ask the view's browser to download `url` itself, so the fetch
/// carries that browser's cookies, session and route. The download then
/// follows the ordinary path — an `ev_download_offer` echoing `req`,
/// answered by a `download_decide` naming the target path — because the
/// client, not the engine, decides where bytes land.
///
/// `req` is client-minted and non-zero; the helper only echoes it.
pub const DownloadStart = struct {
    pub const tag: Tag = .download_start;
    view: u32,
    req: u32,
    url: []const u8,
};

/// Answer to `ev_download_offer`. A non-empty `path` continues the
/// download INTO that path (helper-side, same machine as the client in
/// v1; existing bytes there are overwritten). An empty `path` cancels
/// it. An id the helper no longer holds is ignored, so a client may
/// always answer late.
pub const DownloadDecide = struct {
    pub const tag: Tag = .download_decide;
    pub const optional_from = "stage";
    view: u32,
    id: u32,
    path: []const u8,
    /// Allocate a private helper-side staging file; progress reports its path.
    stage: u8 = 0,
};

/// Coalesced progress for a decided download: at most one frame per
/// poll iteration per download, however often the engine updates.
/// Exactly one terminal frame (`done` or `failed`) ends every decided
/// download — including one the client cancelled, and one whose view
/// went away mid-flight.
/// `req` is the OPTIONAL TRAILING field: the `download_start.req` this
/// download answers, 0 for a page-initiated one. It also carries the
/// ONE shape a start can fail in before any download exists — `id = 0`,
/// `failed = 1`, `req` naming the request — so a client that asked for
/// a url gets an answer even when the view was gone by the time the
/// frame arrived, instead of waiting out its deadline for an offer that
/// can never come.
pub const EvDownloadProgress = struct {
    pub const tag: Tag = .ev_download_progress;
    pub const optional_from = "req";
    view: u32,
    id: u32,
    received: u64,
    /// 0 while unknown; the engine may learn it mid-download.
    total: u64,
    done: u8,
    /// Canceled or interrupted. `done` and `failed` are exclusive.
    failed: u8,
    req: u32 = 0,
    path: []const u8 = "",
    interrupt_reason: i32 = 0,
};

/// Abort a running download. Unknown ids are ignored (the download may
/// have finished in flight).
pub const DownloadCancel = struct {
    pub const tag: Tag = .download_cancel;
    view: u32,
    id: u32,
};

/// Arm `view` with files for the NEXT file chooser its page opens: the
/// helper sets them on that chooser's file input and reports the outcome
/// as `ev_upload` echoing `req`. One arm answers one chooser. Empty
/// `paths` disarms, and a client whose chooser never opened must disarm.
///
/// `paths` is the absolute paths joined by NUL (a path can hold any
/// other byte), on the helper's machine. `req` is client-minted, non-zero.
///
/// `chooser` is the OPTIONAL TRAILING field: non-zero answers a chooser
/// that ALREADY opened unarmed (the `EvUpload.chooser` of its report)
/// instead of arming, which is how a person's pick reaches the page. A
/// stale one answers `upload_failed`.
///
/// A controlling observer may send it. Its `req` must carry
/// `upload_req_observer`, so its outcome can never be taken for the
/// answer to an arm of the view's owner, who sees the same `ev_upload`.
pub const UploadArm = struct {
    pub const tag: Tag = .upload_arm;
    pub const optional_from = "chooser";
    view: u32,
    req: u32,
    paths: []const u8,
    chooser: u32 = 0,
};

/// The `UploadArm.req` bit an observer's requests carry.
pub const upload_req_observer: u32 = 0x8000_0000;

/// `EvUpload.outcome`: a chooser opened with nothing armed (`req` 0);
/// only a view under `upload_watch` reports these. It was intercepted,
/// so the page goes on, with no files.
pub const upload_unanswered: u8 = 0;
/// The files were set on the page's file input.
pub const upload_answered: u8 = 1;
/// Nothing set: several files were armed for an input that takes one.
pub const upload_too_many: u8 = 2;
/// Nothing set: the helper could not arm or answer (no DevTools session,
/// a trace holding its events, the engine refusing the files).
pub const upload_failed: u8 = 3;
/// Nothing set: the input takes a FOLDER (`webkitdirectory`), which this
/// engine cannot fill (it would answer success and set nothing).
pub const upload_folder_input: u8 = 4;

/// The outcome of the `upload_arm` whose `req` this echoes, or (`req` 0)
/// a chooser nobody armed.
pub const EvUpload = struct {
    pub const tag: Tag = .ev_upload;
    pub const optional_from = "chooser";
    view: u32,
    req: u32,
    outcome: u8,
    /// The chooser takes several files.
    multiple: u8,
    /// Files set; 0 unless `outcome` is answered.
    count: u32,
    /// With `upload_unanswered`: what an `upload_arm.chooser` names to
    /// answer this chooser after the fact; 0 = it cannot be answered (the
    /// page asked through `showOpenFilePicker()` or a sibling, which has no
    /// input to fill). The OPTIONAL TRAILING field.
    chooser: u32 = 0,
};

/// Report every file chooser of `view` as `ev_upload` (`enabled` != 0),
/// armed or not, or stop. The helper intercepts them either way; one older
/// than 2026-12-22 does so only while asked, and ends when a page opens one
/// it does not intercept, so a client asks for every view it holds.
pub const UploadWatch = struct {
    pub const tag: Tag = .upload_watch;
    view: u32,
    enabled: u8,
};

/// Most files one `upload_stage` makes room for.
pub const upload_stage_max: u32 = 32;

/// Ask for a private directory on the helper's machine holding `count`
/// empty subdirectories `0`..`count-1`, one per file to deliver, so two
/// files of one name never collide and each keeps its name. Answered by
/// `ev_upload_staged`. The helper removes the tree when the view goes
/// away, never earlier: a page reads a file it was handed lazily. A
/// controlling observer may send it, its `req` carrying `upload_req_observer`.
pub const UploadStage = struct {
    pub const tag: Tag = .upload_stage;
    view: u32,
    req: u32,
    count: u32,
};

/// The answer to `upload_stage`; an empty `dir` is a refusal.
pub const EvUploadStaged = struct {
    pub const tag: Tag = .ev_upload_staged;
    view: u32,
    req: u32,
    dir: []const u8,
};

// -- accessibility (0x70 block, capability "a11y") --------------------
//
// The engine's accessibility tree, streamed to the client so a
// PLATFORM projection (AT-SPI on Linux, NSAccessibility on macOS) can
// re-expose the page to a screen reader. Shape rules:
//
//   - Nothing flows until the client sends `a11y_enable` for a view;
//     engine-side accessibility costs real CPU and the stream would
//     otherwise violate the backlog rule.
//   - `ev_a11y_tree` is an INCREMENTAL update, mirroring how engines
//     produce them: a list of nodes that changed (with their full new
//     content and child lists), not a restatement of the whole tree.
//     The first update after enabling restates everything reachable.
//   - Node ids are engine-assigned, stable for the lifetime of a
//     document, and only unique WITHIN a view. Only the root frame's
//     tree is streamed in v1; child-frame (iframe) trees are dropped,
//     so a child id naming a node that never arrives must be treated
//     as an absent child, not an error.
//   - Roles are lowercase tokens: the WAI-ARIA role name where one
//     exists ("button", "heading", "link", "checkbox", ...), plus a
//     small documented extension set ("text" for a static text run,
//     "document" for the root, "generic" for a plain container).
//     Unknown roles must be presented as a generic node, not dropped.

/// Enable (1) or disable (0) accessibility streaming for a view.
/// Idempotent; disabling also stops the engine-side tree production.
pub const A11yEnable = struct {
    pub const tag: Tag = .a11y_enable;
    view: u32,
    enabled: u8,
};

/// One incremental tree update. `nodes` is a sequence of
/// `A11yNode`-encoded records (see `A11yNodeWriter`/`A11yNodeIter`).
/// `node_id_to_clear` names a node whose CHILDREN should be dropped
/// before applying the node list (0 = none); `root_id` is the current
/// root node id; `focus_id` the currently focused node (0 = none).
pub const EvA11yTree = struct {
    pub const tag: Tag = .ev_a11y_tree;
    view: u32,
    root_id: u32,
    node_id_to_clear: u32,
    focus_id: u32,
    nodes: Text,
};

/// Pure geometry deltas (scrolling, layout shifts): a sequence of
/// `A11yLoc` records (see `putA11yLoc`/`A11yLocIter`). Split from
/// `ev_a11y_tree` because scrolling produces them at frame rate and a
/// client that only mirrors structure may skip them cheaply.
pub const EvA11yLoc = struct {
    pub const tag: Tag = .ev_a11y_loc;
    view: u32,
    locs: Text,
};

/// A discrete accessibility event on one node. `event` is a lowercase
/// token from a deliberately small set ("focus", "load-complete");
/// helpers map their engine's vocabulary onto it and DROP what has no
/// mapping, so unknown tokens are new protocol, not engine leakage.
pub const EvA11yEvent = struct {
    pub const tag: Tag = .ev_a11y_event;
    view: u32,
    id: u32,
    event: []const u8,
};

/// The document's caret and selection, which the node tree cannot
/// express: a selection is a pair of (node, character offset) endpoints
/// that may straddle nodes, not a property of any one node.
///
/// `anchor_*` is where the selection STARTED and `focus_*` is where the
/// caret now is, matching the DOM's own vocabulary — so a collapsed
/// caret is `anchor == focus` and the caret offset a braille display
/// follows is always `focus_offset`. A backward selection (dragged
/// right-to-left) is therefore anchor > focus and NOT an error; a
/// consumer wanting an ordered range must sort the two. `focus_id == 0`
/// means the document has no caret at all (nothing focused, or focus is
/// on a node with no text).
///
/// Offsets are UTF-16 CODE UNITS into the node's text. That is not an
/// engine detail leaking: UTF-16 is the unit the DOM itself defines
/// text offsets in (`Selection`, `Range`, `textContent.length`), so
/// every engine produces it already and none has to be asked to
/// convert. Translating to the CHARACTER offsets a platform
/// accessibility API wants happens in the consumer that mirrors the
/// node TEXT, because that is the only place both numbers are known —
/// a producer would have to ship the text a second time just to count
/// it.
///
/// Consequence worth knowing: a caret may name a node whose text the
/// consumer has not received yet, so an offset is clamped and
/// converted at READ time and never trusted as an index.
pub const EvA11yCaret = struct {
    pub const tag: Tag = .ev_a11y_caret;
    view: u32,
    anchor_id: u32,
    anchor_offset: i32,
    focus_id: u32,
    focus_offset: i32,
};

/// `A11yNode.state` bits — OUR numbering, engine enums never cross the
/// wire. Append-only: a bit once assigned is never reused.
pub const ax_focusable: u64 = 1 << 0;
pub const ax_focused: u64 = 1 << 1;
pub const ax_disabled: u64 = 1 << 2;
pub const ax_editable: u64 = 1 << 3;
pub const ax_checked: u64 = 1 << 4;
pub const ax_checked_mixed: u64 = 1 << 5;
pub const ax_selected: u64 = 1 << 6;
pub const ax_expanded: u64 = 1 << 7;
pub const ax_collapsed: u64 = 1 << 8;
pub const ax_invisible: u64 = 1 << 9;
pub const ax_ignored: u64 = 1 << 10;
pub const ax_required: u64 = 1 << 11;
pub const ax_readonly: u64 = 1 << 12;
pub const ax_busy: u64 = 1 << 13;
pub const ax_modal: u64 = 1 << 14;
pub const ax_multiline: u64 = 1 << 15;
pub const ax_protected: u64 = 1 << 16;
pub const ax_hovered: u64 = 1 << 17;
pub const ax_default: u64 = 1 << 18;
pub const ax_visited: u64 = 1 << 19;
pub const ax_multiselectable: u64 = 1 << 20;
pub const ax_autofill_available: u64 = 1 << 21;

/// One node of an `ev_a11y_tree` payload as the decoder yields it.
/// Rect coordinates are CSS pixels RELATIVE to `offset_container`
/// (0 = the tree root / no container); child ids and attribute pairs
/// stay in their raw encoded form so decoding allocates nothing.
pub const A11yNode = struct {
    id: u32,
    state: u64,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    offset_container: u32,
    role: []const u8,
    name: []const u8,
    value: []const u8,
    description: []const u8,
    nchildren: u16,
    child_bytes: []const u8,
    nattrs: u16,
    attr_bytes: []const u8,

    pub fn childAt(self: *const A11yNode, i: usize) u32 {
        return std.mem.readInt(u32, self.child_bytes[i * 4 ..][0..4], .little);
    }

    pub fn attrs(self: *const A11yNode) A11yAttrIter {
        return .{ .cur = .{ .buf = self.attr_bytes }, .left = self.nattrs };
    }
};

pub const A11yAttr = struct { key: []const u8, value: []const u8 };

pub const A11yAttrIter = struct {
    cur: Cur,
    left: u16,

    pub fn next(self: *A11yAttrIter) !?A11yAttr {
        if (self.left == 0) return null;
        self.left -= 1;
        const k = try self.cur.readStr();
        const v = try self.cur.readStr();
        return .{ .key = k, .value = v };
    }
};

/// What a producer hands `A11yNodeWriter.put` — same fields as
/// `A11yNode`, with the lists as real slices.
pub const A11yNodeSpec = struct {
    id: u32,
    state: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    offset_container: u32 = 0,
    role: []const u8 = "",
    name: []const u8 = "",
    value: []const u8 = "",
    description: []const u8 = "",
    children: []const u32 = &.{},
    attributes: []const A11yAttr = &.{},
};

/// Appends `A11yNode` records to a buffer that becomes an
/// `EvA11yTree.nodes` payload. Shared by the helper and the tests so
/// the encoding cannot fork.
pub const A11yNodeWriter = struct {
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    count: u32 = 0,

    pub fn put(self: *A11yNodeWriter, n: A11yNodeSpec) !void {
        if (n.children.len > std.math.maxInt(u16)) return error.TooManyChildren;
        if (n.attributes.len > std.math.maxInt(u16)) return error.TooManyAttrs;
        try putU32(self.gpa, self.buf, n.id);
        try putU64(self.gpa, self.buf, n.state);
        try putI32(self.gpa, self.buf, n.x);
        try putI32(self.gpa, self.buf, n.y);
        try putI32(self.gpa, self.buf, n.w);
        try putI32(self.gpa, self.buf, n.h);
        try putU32(self.gpa, self.buf, n.offset_container);
        try putStr(self.gpa, self.buf, n.role);
        try putStr(self.gpa, self.buf, n.name);
        try putStr(self.gpa, self.buf, n.value);
        try putStr(self.gpa, self.buf, n.description);
        try putU16(self.gpa, self.buf, @intCast(n.children.len));
        for (n.children) |id| try putU32(self.gpa, self.buf, id);
        try putU16(self.gpa, self.buf, @intCast(n.attributes.len));
        for (n.attributes) |a| {
            try putStr(self.gpa, self.buf, a.key);
            try putStr(self.gpa, self.buf, a.value);
        }
        self.count += 1;
    }
};

/// Walks an `EvA11yTree.nodes` payload. Slices borrow from the
/// payload; nothing allocates.
pub const A11yNodeIter = struct {
    cur: Cur,

    pub fn init(payload: []const u8) A11yNodeIter {
        return .{ .cur = .{ .buf = payload } };
    }

    pub fn next(self: *A11yNodeIter) !?A11yNode {
        if (self.cur.pos >= self.cur.buf.len) return null;
        var n: A11yNode = undefined;
        n.id = try self.cur.readU32();
        n.state = try self.cur.readU64();
        n.x = try self.cur.readI32();
        n.y = try self.cur.readI32();
        n.w = try self.cur.readI32();
        n.h = try self.cur.readI32();
        n.offset_container = try self.cur.readU32();
        n.role = try self.cur.readStr();
        n.name = try self.cur.readStr();
        n.value = try self.cur.readStr();
        n.description = try self.cur.readStr();
        n.nchildren = try self.cur.readU16();
        const cb = @as(usize, n.nchildren) * 4;
        if (self.cur.pos + cb > self.cur.buf.len) return error.Truncated;
        n.child_bytes = self.cur.buf[self.cur.pos..][0..cb];
        self.cur.pos += cb;
        n.nattrs = try self.cur.readU16();
        const attr_start = self.cur.pos;
        var i: u16 = 0;
        while (i < n.nattrs) : (i += 1) {
            _ = try self.cur.readStr();
            _ = try self.cur.readStr();
        }
        n.attr_bytes = self.cur.buf[attr_start..self.cur.pos];
        return n;
    }
};

/// One geometry delta of an `ev_a11y_loc` payload.
pub const A11yLoc = struct {
    id: u32,
    offset_container: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

pub fn putA11yLoc(gpa: std.mem.Allocator, out: *std.ArrayList(u8), l: A11yLoc) !void {
    try putU32(gpa, out, l.id);
    try putU32(gpa, out, l.offset_container);
    try putI32(gpa, out, l.x);
    try putI32(gpa, out, l.y);
    try putI32(gpa, out, l.w);
    try putI32(gpa, out, l.h);
}

pub const A11yLocIter = struct {
    cur: Cur,

    pub fn init(payload: []const u8) A11yLocIter {
        return .{ .cur = .{ .buf = payload } };
    }

    pub fn next(self: *A11yLocIter) !?A11yLoc {
        if (self.cur.pos >= self.cur.buf.len) return null;
        return .{
            .id = try self.cur.readU32(),
            .offset_container = try self.cur.readU32(),
            .x = try self.cur.readI32(),
            .y = try self.cur.readI32(),
            .w = try self.cur.readI32(),
            .h = try self.cur.readI32(),
        };
    }
};

// -- semantic layer (capability "semantic") ---------------------------

pub const SemSnapshotReq = struct {
    pub const tag: Tag = .sem_snapshot_req;
    view: u32,
    mode: u8,
    detail: u8,
    /// 0 = whole document, else the stable id of a subtree root.
    scope: u32,
};

pub const SemSnapshot = struct {
    pub const tag: Tag = .sem_snapshot;
    view: u32,
    doc_gen: u32,
    rev: u32,
    kind: u8,
    payload: Text,
};

pub const SemAction = struct {
    pub const tag: Tag = .sem_act;
    pub const optional_from = "motion";
    view: u32,
    id: u32,
    action: u8,
    arg: []const u8,
    /// Optional trailing `Motion` byte (capability `motion-replay`);
    /// written only for a replay, so a direct action keeps the legacy
    /// bytes.
    motion: u8 = 0,

    pub fn encodeTo(self: SemAction, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.id);
        try putU8(gpa, out, self.action);
        try putStr(gpa, out, self.arg);
        if (self.motion != 0) try putU8(gpa, out, self.motion);
    }
};

/// How an action's input is produced (`SemAction.motion`).
pub const Motion = enum(u8) {
    /// Today's synthesized input: one move, press and release at once.
    direct = 0,
    /// Recorded human motion from the connection's motion pack.
    replay = 1,
    _,
};

/// What a replayed action reports back (`SemActResult.motion`).
pub const MotionResult = enum(u8) { absent = 0, direct = 1, replayed = 2, _ };

pub const SemActResult = struct {
    pub const tag: Tag = .sem_act_result;
    pub const optional_from = "motion";
    view: u32,
    id: u32,
    ok: u8,
    msg: []const u8,
    /// Optional trailing `MotionResult` and replay duration, written only
    /// by a `motion-replay` helper answering a replayed action.
    motion: u8 = 0,
    duration_ms: u32 = 0,

    pub fn encodeTo(self: SemActResult, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.id);
        try putU8(gpa, out, self.ok);
        try putStr(gpa, out, self.msg);
        if (self.motion != 0) {
            try putU8(gpa, out, self.motion);
            try putU32(gpa, out, self.duration_ms);
        }
    }
};

// -- motion replay (0xE8 block, capability "motion-replay") -----------

/// Largest pack chunk a client sends in one `motion_pack`.
pub const MOTION_CHUNK: usize = 1 << 20;
/// Largest whole pack a helper assembles (mirrors `motion/pack.zig`).
pub const MOTION_PACK_MAX: u32 = 32 << 20;

/// One chunk of the connection's motion pack, in order: `offset` is
/// where `chunk` starts in the `total`-byte pack, and the chunk that
/// completes it makes the helper validate and install the pack, then
/// answer `ev_motion_pack` with `serial`. `total` 0 clears the pack.
/// A new `serial` restarts assembly.
pub const MotionPack = struct {
    pub const tag: Tag = .motion_pack;
    serial: u32,
    total: u32,
    offset: u32,
    chunk: Text,
};

/// The helper's verdict on a whole pack: `ok` 1 with its counts, or 0
/// with why (the connection then has NO pack, never a partial one).
pub const EvMotionPack = struct {
    pub const tag: Tag = .ev_motion_pack;
    serial: u32,
    ok: u8,
    reaches: u32,
    keys: u32,
    scroll: u32,
    msg: []const u8,
};

/// Scroll (`dx`, `dy`) logical px in recorded wheel bursts at (`x`, `y`)
/// (the helper prefers the replayed pointer's own position); answered by
/// `ev_motion_done` with the same `req`.
pub const MotionScroll = struct {
    pub const tag: Tag = .motion_scroll;
    view: u32,
    req: u32,
    x: i32,
    y: i32,
    dx: i32,
    dy: i32,
};

/// Click inside a box of the viewport (its top left corner, logical px) with a
/// recorded reach and press; a point is a box of no size. Answered by
/// `ev_motion_done` with the same `req` (capability `motion-click`).
pub const MotionClick = struct {
    pub const tag: Tag = .motion_click;
    view: u32,
    req: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

pub const EvMotionDone = struct {
    pub const tag: Tag = .ev_motion_done;
    view: u32,
    req: u32,
    ok: u8,
    duration_ms: u32,
    msg: []const u8,
};

/// Turn idle drift on (`on` 1) or off (0) for `view`, from this
/// connection's motion pack (capability `motion-drift`); answered by
/// `ev_motion_done` with the same `req`. Enabling FAILS when the
/// connection has no pack or the pack holds no replayable drift.
pub const MotionDrift = struct {
    pub const tag: Tag = .motion_drift;
    view: u32,
    req: u32,
    on: u8,
};

test "motion trailing fields keep legacy bytes and decode short payloads as absent" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try encodePayload(gpa, &bytes, SemAction{ .view = 1, .id = 2, .action = 0, .arg = "x" });
    try std.testing.expectEqual(@as(usize, 4 + 4 + 1 + 2 + 1), bytes.items.len);
    try std.testing.expectEqual(@as(u8, 0), (try decode(SemAction, bytes.items)).motion);
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, SemAction{ .view = 1, .id = 2, .action = 0, .arg = "x", .motion = @intFromEnum(Motion.replay) });
    try std.testing.expectEqual(@as(u8, 1), (try decode(SemAction, bytes.items)).motion);
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, SemActResult{ .view = 1, .id = 2, .ok = 1, .msg = "click" });
    const legacy = try decode(SemActResult, bytes.items);
    try std.testing.expectEqual(@as(u8, 0), legacy.motion);
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, SemActResult{ .view = 1, .id = 2, .ok = 1, .msg = "click", .motion = @intFromEnum(MotionResult.replayed), .duration_ms = 640 });
    const replayed = try decode(SemActResult, bytes.items);
    try std.testing.expectEqual(@as(u8, 2), replayed.motion);
    try std.testing.expectEqual(@as(u32, 640), replayed.duration_ms);
    try std.testing.expectError(error.Truncated, decode(SemActResult, bytes.items[0 .. bytes.items.len - 1]));
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, SemActGuarded{ .view = 1, .doc_gen = 2, .rev = 3, .id = 4, .guard = 5, .action = 0, .arg = "", .motion = 1 });
    try std.testing.expectEqual(@as(u8, 1), (try decode(SemActGuarded, bytes.items)).motion);
    try std.testing.expectEqualStrings("motion-replay", Cap.motion_replay.name());
    try std.testing.expectEqual(@as(u8, 0xE8), @intFromEnum(Tag.motion_pack));
    try std.testing.expectEqualStrings("motion-drift", Cap.motion_drift.name());
    try std.testing.expectEqual(@as(u8, 0xEC), @intFromEnum(Tag.motion_drift));
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, MotionDrift{ .view = 3, .req = 4, .on = 1 });
    const drift = try decode(MotionDrift, bytes.items);
    try std.testing.expectEqual(@as(u8, 1), drift.on);
    try std.testing.expectEqual(@as(u32, 4), drift.req);
}

pub const SemExpand = struct {
    pub const tag: Tag = .sem_expand;
    view: u32,
    id: u32,
    off: u32,
    len: u32,
};

/// `total` is the OPTIONAL TRAILING field: the node's whole text length in
/// the page's UTF-16 units, so a client tells a cut from the end. It is
/// `EXPAND_TOTAL_UNKNOWN` from an older helper and on a reply that is a
/// message rather than the node's text (discarded, navigating, unknown id).
pub const SemExpandResult = struct {
    pub const tag: Tag = .sem_expand_result;
    pub const optional_from = "total";
    view: u32,
    id: u32,
    off: u32,
    text: []const u8,
    total: u32 = EXPAND_TOTAL_UNKNOWN,
};

/// `SemExpandResult.total` when the length is not known.
pub const EXPAND_TOTAL_UNKNOWN: u32 = std.math.maxInt(u32);

pub const SemQueryReq = struct {
    pub const tag: Tag = .sem_query;
    view: u32,
    kind: u8,
    arg: []const u8,
};

pub const SemQueryResult = struct {
    pub const tag: Tag = .sem_query_result;
    view: u32,
    payload: Text,
};

pub const SemRead = struct {
    pub const tag: Tag = .sem_read;
    view: u32,
};

pub const SemReadResult = struct {
    pub const tag: Tag = .sem_read_result;
    view: u32,
    markdown: Text,
};

/// Rich reader request, gated by `CAP_READER_IDS`.
pub const SemReadIds = struct {
    pub const tag: Tag = .sem_read_ids;
    view: u32,
};

/// One reader entity. `id` is a stable semantic id; `kind` describes
/// how the entity is represented in the markdown without interpreting
/// page-authored text as protocol instructions.
pub const ReaderEntity = struct {
    id: u32,
    /// Helper-computed action identity (element/role/name/value/target).
    /// Clients round-trip it but do not interpret or display it.
    guard: u64,
    kind: []const u8,
    text: []const u8,
    url: []const u8,
};

/// Reader markdown plus entities from one exact semantic revision.
/// The entity strings borrow from the frame payload; only the returned
/// `entities` slice is allocated by `decodeAlloc`.
pub const SemReadIdsResult = struct {
    pub const tag: Tag = .sem_read_ids_result;
    view: u32,
    doc_gen: u32,
    rev: u32,
    markdown: Text,
    entities: []const ReaderEntity,

    pub fn encodeTo(self: SemReadIdsResult, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.doc_gen);
        try putU32(gpa, out, self.rev);
        try putText(gpa, out, self.markdown);
        if (self.entities.len > std.math.maxInt(u16)) return error.TooManyEntities;
        try putU16(gpa, out, @intCast(self.entities.len));
        for (self.entities) |entity| {
            try putU32(gpa, out, entity.id);
            try putU64(gpa, out, entity.guard);
            try putStr(gpa, out, entity.kind);
            try putStr(gpa, out, entity.text);
            try putStr(gpa, out, entity.url);
        }
    }

    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !SemReadIdsResult {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const doc_gen = try cur.readU32();
        const rev = try cur.readU32();
        const markdown = try cur.readText();
        const n = try cur.readU16();
        const entities = try gpa.alloc(ReaderEntity, n);
        errdefer gpa.free(entities);
        for (entities) |*entity| {
            entity.* = .{
                .id = try cur.readU32(),
                .guard = try cur.readU64(),
                .kind = try cur.readStr(),
                .text = try cur.readStr(),
                .url = try cur.readStr(),
            };
        }
        return .{
            .view = view,
            .doc_gen = doc_gen,
            .rev = rev,
            .markdown = markdown,
            .entities = entities,
        };
    }
};

/// `sem_act` with an exact reader-result revision guard. The result is
/// the existing `sem_act_result`; a stale guard answers `ok = 0`.
pub const SemActGuarded = struct {
    pub const tag: Tag = .sem_act_guarded;
    pub const optional_from = "motion";
    view: u32,
    doc_gen: u32,
    rev: u32,
    id: u32,
    guard: u64,
    action: u8,
    arg: []const u8,
    /// Optional trailing `Motion` byte, as on `SemAction`.
    motion: u8 = 0,

    pub fn encodeTo(self: SemActGuarded, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.doc_gen);
        try putU32(gpa, out, self.rev);
        try putU32(gpa, out, self.id);
        try putU64(gpa, out, self.guard);
        try putU8(gpa, out, self.action);
        try putStr(gpa, out, self.arg);
        if (self.motion != 0) try putU8(gpa, out, self.motion);
    }
};

/// Correlated wrapper around one existing client-to-helper semantic
/// payload, gated by `CAP_SEMANTIC_REQUEST_IDS`.
pub const SemRequest = struct {
    pub const tag: Tag = .sem_request;
    request: u32,
    kind: u8,
    payload: Text,

    /// The view the wrapped request names. Every semantic request starts
    /// with it, so it can be known without decoding one per kind. Zero for
    /// a payload too short to hold any.
    pub fn view(self: SemRequest) u32 {
        const bytes = self.payload.s;
        return if (bytes.len < 4) 0 else std.mem.readInt(u32, bytes[0..4], .little);
    }
};

/// Correlated wrapper around one existing helper-to-client semantic
/// result payload.
pub const SemResult = struct {
    pub const tag: Tag = .sem_result;
    pub const optional_from = "refusal";
    request: u32,
    kind: u8,
    payload: Text,
    /// Optional trailing reason the page was never asked (capability
    /// `scripts-blocked`); the payload is then a sentence of ours, never
    /// text of the page.
    refusal: SemRefusal = .none,

    pub fn encodeTo(self: SemResult, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.request);
        try putU8(gpa, out, self.kind);
        try putText(gpa, out, self.payload);
        if (self.refusal != .none) try putU8(gpa, out, @intFromEnum(self.refusal));
    }
};

/// Why the page was not asked (`SemResult.refusal`).
pub const SemRefusal = enum(u8) {
    none = 0,
    /// The main document may run no scripts, so ours cannot answer either.
    scripts_blocked = 1,
    _,
};

test "a refusal trails a semantic result and an ordinary one keeps its bytes" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try encodePayload(gpa, &bytes, SemResult{ .request = 7, .kind = 1, .payload = .{ .s = "x" } });
    try std.testing.expectEqual(@as(usize, 4 + 1 + 4 + 1), bytes.items.len);
    try std.testing.expectEqual(SemRefusal.none, (try decode(SemResult, bytes.items)).refusal);
    bytes.clearRetainingCapacity();
    try encodePayload(gpa, &bytes, SemResult{ .request = 7, .kind = 1, .payload = .{ .s = "x" }, .refusal = .scripts_blocked });
    const refused = try decode(SemResult, bytes.items);
    try std.testing.expectEqual(SemRefusal.scripts_blocked, refused.refusal);
    try std.testing.expectEqualStrings("x", refused.payload.s);
    try std.testing.expectEqualStrings("scripts-blocked", Cap.scripts_blocked.name());
}

/// Encode `value` into `payload` and wrap it as a correlated
/// `sem_request`; the returned frame borrows `payload`'s bytes.
pub fn semRequestWrap(gpa: std.mem.Allocator, payload: *std.ArrayList(u8), request: u32, value: anytype) !SemRequest {
    try encodePayload(gpa, payload, value);
    return .{
        .request = request,
        .kind = @intFromEnum(@TypeOf(value).tag),
        .payload = .{ .s = payload.items },
    };
}

/// The wrapped result's inner payload as an ordinary frame (bytes
/// still borrow from the wrapper).
pub fn semResultUnwrap(result: SemResult) Frame {
    return .{ .tag = @enumFromInt(result.kind), .payload = result.payload.s };
}

// -- script evaluation (0xA0 block, capability "semantic") ------------

/// Evaluate `code` in the view's main frame. `flags` bit 0 = resolve a
/// returned promise before answering; `timeout_ms` bounds that wait
/// helper-side so a never-settling promise still produces one reply.
///
/// `max_str` is the OPTIONAL TRAILING field: how many characters of a
/// STRING inside the result the page-side serializer may emit before it
/// cuts (0 = the serializer's own default). It exists because that cut
/// used to be a silent 4000-character slice — a 40KB string came back
/// as 4046 bytes of perfectly valid JSON, so `total_chars`, `strict`
/// and `web_expand` all reported the CUT length as the whole length and
/// the rest was unreachable by any route. A cut is now MARKED
/// (`__kind:"string"` with `total_chars`) and its budget is the
/// caller's. A short payload from an older helper reads as 0.
pub const SemEval = struct {
    pub const tag: Tag = .sem_eval;
    pub const optional_from = "max_str";
    view: u32,
    flags: u8,
    timeout_ms: u32,
    code: Text,
    max_str: u32 = 0,
};

/// `flags` bit of `SemEval`: await a thenable result.
pub const eval_flag_await: u8 = 1;
/// `flags` bit of `SemEval` (capability `eval-whole`): no limit on strings,
/// lists and keys; `max_str` is then the budget of the whole JSON text in
/// bytes (0 = `MAX_EVAL_WHOLE`).
pub const eval_flag_whole: u8 = 2;

pub fn evalFlags(want_await: bool, whole: bool) u8 {
    return @as(u8, if (want_await) eval_flag_await else 0) | (if (whole) eval_flag_whole else 0);
}

/// `ok = 0` means the page threw (or the await timed out): `json` is
/// then `{"error":...,"stack":...}`. Otherwise `json` is the serialized
/// value, always valid JSON — never raw JS.
pub const SemEvalResult = struct {
    pub const tag: Tag = .sem_eval_result;
    view: u32,
    ok: u8,
    json: Text,
};

// -- request interception (0x80 block, capability "intercept") --------

/// The `rtype` byte's classes; decoders read it via `NetResource.fromWire`.
pub const NetResource = @import("resource.zig").Resource;

/// Enable/disable blocking. `view` 0 is the process-wide default; a
/// nonzero view carries the per-view (per-site, as the client sees it)
/// override. Effective = global AND per-view. The filter lists stay
/// loaded either way — disabling only stops the verdicts.
pub const InterceptSet = struct {
    pub const tag: Tag = .intercept_set;
    view: u32,
    enabled: u8,
};

/// Reload the filter set: the built-in seed list plus the helper's
/// `$XDG_CONFIG_HOME/sketerm/filters/*.txt` plus every path named
/// here (absolute paths, read helper-side). An empty list just
/// re-reads seed + config dir. No network fetching, by design.
pub const InterceptLists = struct {
    pub const tag: Tag = .intercept_lists;
    paths: []const []const u8,

    pub fn encodeTo(self: InterceptLists, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU16(gpa, out, @intCast(self.paths.len));
        for (self.paths) |p| try putStr(gpa, out, p);
    }

    /// Caller owns the returned `paths` slice (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !InterceptLists {
        var cur = Cur{ .buf = payload };
        const n = try cur.readU16();
        const paths = try gpa.alloc([]const u8, n);
        errdefer gpa.free(paths);
        for (paths) |*p| p.* = try cur.readStr();
        return .{ .paths = paths };
    }
};

/// Filter lists the client wants kept up to date.
///
/// REPLACE-ALL, like `us_script_set`: the helper reconciles its cache
/// directory against exactly this set, so dropping a subscription
/// removes its cached file too and no incremental protocol can
/// desynchronise. An empty list therefore means "subscribe to nothing",
/// and the helper makes no network request at all.
pub const InterceptSubscribe = struct {
    pub const tag: Tag = .intercept_subscribe;
    /// Refetch interval in hours; 0 keeps whatever is on disk forever.
    update_hours: u32,
    urls: []const []const u8,

    /// At most 65535 urls travel; a config with more is CLAMPED rather
    /// than wrapped. `@intCast` on an oversized length is silent
    /// truncation in ReleaseFast, which would send a short count and
    /// then a payload the reader walks off the end of.
    pub fn encodeTo(self: InterceptSubscribe, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        const n: u16 = @intCast(@min(self.urls.len, std.math.maxInt(u16)));
        try putU32(gpa, out, self.update_hours);
        try putU16(gpa, out, n);
        for (self.urls[0..n]) |u| try putStr(gpa, out, u);
    }

    /// Caller owns the returned `urls` slice (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !InterceptSubscribe {
        var cur = Cur{ .buf = payload };
        const hours = try cur.readU32();
        const n = try cur.readU16();
        const urls = try gpa.alloc([]const u8, n);
        errdefer gpa.free(urls);
        for (urls) |*u| u.* = try cur.readStr();
        return .{ .update_hours = hours, .urls = urls };
    }
};

/// Completion of one subscription reconcile batch. A reply is emitted
/// only after every fetch in that batch has completed and any accepted
/// files have been reloaded into the live filter engine.
pub const EvInterceptSubscribeDone = struct {
    pub const tag: Tag = .ev_intercept_subscribe_done;
    serial: u32,
    active: u16,
    fetched: u16,
    updated: u16,
    failed: u16,
    rules: u32,
};

pub const InterceptStatusReq = struct {
    pub const tag: Tag = .intercept_status_req;
    view: u32,
};

/// Per-view counters. Answered on `intercept_status_req` AND pushed
/// unsolicited when they change — coalesced helper-side (dirty flag,
/// one frame per poll iteration at most) so a busy page never streams
/// a frame per request. `rules` is the loaded-rule count (global).
pub const InterceptStatus = struct {
    pub const tag: Tag = .intercept_status;
    view: u32,
    enabled: u8,
    rules: u32,
    blocked: u32,
    total: u32,
};

/// Pull entries with seq > `since` from the view's bounded ring (the
/// MCP backlog rule: the log is polled, never streamed).
pub const InterceptLogReq = struct {
    pub const tag: Tag = .intercept_log_req;
    view: u32,
    since: u32,
    max: u16,
};

/// One observed request. `done` = the load finished and
/// `status`/`size`/`dur_ms` are real; a blocked entry is complete at
/// birth (it never touches the network). `size` is the received body
/// length, clamped.
pub const NetEntry = struct {
    seq: u32,
    blocked: u8,
    rtype: u8,
    done: u8,
    status: u16,
    dur_ms: u32,
    size: u32,
    method: []const u8,
    url: []const u8,
};

/// What `net-log-detail` adds to one log entry. It travels as a trailing
/// block after ALL entries (a u16 count, then one per entry in order),
/// never inside `NetEntry`: both log frames decode entries positionally
/// with no per-entry length, so only a tail is invisible to an older peer.
pub const NetDetail = struct {
    /// `REDIRECT`: the hop ended in a server redirect; its `status` is the
    /// redirect's and the next hop names this one in `prev_seq`.
    flags: u8 = 0,
    /// Chromium net error the load ended with (`netErrorName`); 0 = none.
    err: i32 = 0,
    /// Seq of the previous hop of the same request; 0 = the first hop.
    prev_seq: u32 = 0,
    /// Response content type without parameters; "" when none arrived.
    mime: []const u8 = "",
    status_text: []const u8 = "",

    pub const REDIRECT: u8 = 1;
    /// The url was longer than `LOG_URL_MAX`; the entry holds its head.
    pub const URL_TRUNCATED: u8 = 2;

    pub fn redirect(self: NetDetail) bool {
        return self.flags & REDIRECT != 0;
    }
};

fn putNetDetails(gpa: std.mem.Allocator, out: *std.ArrayList(u8), details: ?[]const NetDetail) !void {
    const ds = details orelse return;
    try putU16(gpa, out, @intCast(ds.len));
    for (ds) |d| {
        try putU8(gpa, out, d.flags);
        try putI32(gpa, out, d.err);
        try putU32(gpa, out, d.prev_seq);
        try putStr(gpa, out, d.mime);
        try putStr(gpa, out, d.status_text);
    }
}

/// The trailing detail block, or null when the sender wrote none (a
/// helper without `net-log-detail`). A count that disagrees with the
/// entries is malformed. Caller owns the slice; strings borrow.
fn readNetDetails(cur: *Cur, gpa: std.mem.Allocator, entries: usize) !?[]NetDetail {
    if (cur.pos >= cur.buf.len) return null;
    const n = try cur.readU16();
    if (n != entries) return error.Malformed;
    const ds = try gpa.alloc(NetDetail, n);
    errdefer gpa.free(ds);
    for (ds) |*d| d.* = .{
        .flags = try cur.readU8(),
        .err = try cur.readI32(),
        .prev_seq = try cur.readU32(),
        .mime = try cur.readStr(),
        .status_text = try cur.readStr(),
    };
    return ds;
}

/// Chromium's `net::ERR_*` spelling for the codes a page actually
/// meets; anything else keeps its number, never a made-up name.
pub fn netErrorName(buf: []u8, code: i32) []const u8 {
    const name: []const u8 = switch (code) {
        -2 => "FAILED",
        -3 => "ABORTED",
        -7 => "TIMED_OUT",
        -20 => "BLOCKED_BY_CLIENT",
        -21 => "NETWORK_CHANGED",
        -100 => "CONNECTION_CLOSED",
        -101 => "CONNECTION_RESET",
        -102 => "CONNECTION_REFUSED",
        -105 => "NAME_NOT_RESOLVED",
        -106 => "INTERNET_DISCONNECTED",
        -109 => "ADDRESS_UNREACHABLE",
        -118 => "CONNECTION_TIMED_OUT",
        -120 => "SOCKS_CONNECTION_FAILED",
        -121 => "SOCKS_CONNECTION_HOST_UNREACHABLE",
        -200 => "CERT_COMMON_NAME_INVALID",
        -201 => "CERT_DATE_INVALID",
        -202 => "CERT_AUTHORITY_INVALID",
        else => return std.fmt.bufPrint(buf, "net::ERROR_{d}", .{code}) catch "net::ERR_FAILED",
    };
    return std.fmt.bufPrint(buf, "net::ERR_{s}", .{name}) catch "net::ERR_FAILED";
}

pub const InterceptLog = struct {
    pub const tag: Tag = .intercept_log;
    view: u32,
    /// One past the newest seq in the ring; the client's next `since`.
    next_seq: u32,
    entries: []const NetEntry,
    /// `net-log-detail`: one per entry; null from an older helper.
    details: ?[]const NetDetail = null,

    pub fn encodeTo(self: InterceptLog, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.next_seq);
        try putU16(gpa, out, @intCast(self.entries.len));
        for (self.entries) |e| try putNetEntry(gpa, out, e);
        try putNetDetails(gpa, out, self.details);
    }

    /// Caller owns the returned `entries` and `details` slices (strings
    /// borrow from `payload`); `freeDecoded` releases both.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !InterceptLog {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const next_seq = try cur.readU32();
        const n = try cur.readU16();
        const entries = try gpa.alloc(NetEntry, n);
        errdefer gpa.free(entries);
        for (entries) |*e| e.* = try readNetEntry(&cur);
        const details = try readNetDetails(&cur, gpa, n);
        return .{ .view = view, .next_seq = next_seq, .entries = entries, .details = details };
    }

    pub fn freeDecoded(self: InterceptLog, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        if (self.details) |d| gpa.free(d);
    }
};

fn putNetEntry(gpa: std.mem.Allocator, out: *std.ArrayList(u8), e: NetEntry) !void {
    try putU32(gpa, out, e.seq);
    try putU8(gpa, out, e.blocked);
    try putU8(gpa, out, e.rtype);
    try putU8(gpa, out, e.done);
    try putU16(gpa, out, e.status);
    try putU32(gpa, out, e.dur_ms);
    try putU32(gpa, out, e.size);
    try putStr(gpa, out, e.method);
    try putStr(gpa, out, e.url);
}

fn readNetEntry(cur: *Cur) !NetEntry {
    var e: NetEntry = undefined;
    e.seq = try cur.readU32();
    e.blocked = try cur.readU8();
    e.rtype = try cur.readU8();
    e.done = try cur.readU8();
    e.status = try cur.readU16();
    e.dur_ms = try cur.readU32();
    e.size = try cur.readU32();
    e.method = try cur.readStr();
    e.url = try cur.readStr();
    return e;
}

/// Render log entries as one newline-free JSON object — the shared
/// presentation both clients (the GUI face's `web-network` command and
/// the headless webdrive) hand to the `web_network` MCP tool. Kept
/// here because both already depend on this module and a third copy of
/// the format is how the two would drift. Caller frees.
/// `long_urls`: the helper advertised `net-log-long-urls`; false marks
/// every url at the legacy cut as possibly truncated.
pub fn netLogJson(gpa: std.mem.Allocator, log: InterceptLog, long_urls: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"next_seq\":{d},\"detail\":{},\"entries\":[", .{ log.next_seq, log.details != null });
    for (log.entries, 0..) |e, i| {
        if (i != 0) try w.writeByte(',');
        // The legacy frame carries no reason byte; the only thing that
        // could block one of its entries is the filter engine.
        try writeNetEntryJson(w, e, if (e.blocked != 0) .filter_list else .none, if (log.details) |d| d[i] else null, long_urls);
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

/// `netLogJson` over reason-carrying entries (the `net_log` frame).
pub fn netLogJson2(gpa: std.mem.Allocator, log: NetLog, long_urls: bool) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"next_seq\":{d},\"detail\":{},\"entries\":[", .{ log.next_seq, log.details != null });
    for (log.entries, 0..) |e, i| {
        if (i != 0) try w.writeByte(',');
        try writeNetEntryJson(w, e.entry, @enumFromInt(e.reason), if (log.details) |d| d[i] else null, long_urls);
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

fn writeNetEntryJson(w: *std.Io.Writer, e: NetEntry, reason: NetReason, detail: ?NetDetail, long_urls: bool) !void {
    const rt_name = @tagName(NetResource.fromWire(e.rtype));
    try w.print("{{\"seq\":{d},\"blocked\":{s},\"type\":\"{s}\",\"method\":", .{
        e.seq,
        if (e.blocked != 0) "true" else "false",
        rt_name,
    });
    try std.json.Stringify.value(e.method, .{}, w);
    try w.writeAll(",\"url\":");
    try std.json.Stringify.value(e.url, .{}, w);
    const cut = if (long_urls)
        (if (detail) |d| d.flags & NetDetail.URL_TRUNCATED != 0 else false)
    else
        e.url.len >= LEGACY_LOG_URL_MAX;
    if (cut) try w.writeAll(",\"url_truncated\":true");
    if (e.blocked == 0) {
        if (e.done != 0) {
            try w.print(",\"status\":{d},\"duration_ms\":{d},\"size\":{d}", .{ e.status, e.dur_ms, e.size });
        } else {
            try w.writeAll(",\"pending\":true");
        }
    } else {
        try w.print(",\"reason\":\"{s}\"", .{reasonName(reason)});
    }
    if (detail) |d| {
        if (d.redirect()) try w.writeAll(",\"redirect\":true");
        if (d.prev_seq != 0) try w.print(",\"prev_seq\":{d}", .{d.prev_seq});
        if (d.mime.len > 0) {
            try w.writeAll(",\"mime\":");
            try std.json.Stringify.value(d.mime, .{}, w);
        }
        if (d.status_text.len > 0) {
            try w.writeAll(",\"status_text\":");
            try std.json.Stringify.value(d.status_text, .{}, w);
        }
        if (d.err != 0) {
            var nb: [48]u8 = undefined;
            try w.print(",\"error_code\":{d},\"error\":\"{s}\"", .{ d.err, netErrorName(&nb, d.err) });
        }
    }
    try w.writeByte('}');
}

// -- per-view network policy (0x86 block, capability "net-policy") ----

/// Why a request was refused (or which budget latched). A wire byte AND
/// the name `web_network`/`web_policy` render — ONE vocabulary, so a
/// second naming cannot drift.
pub const NetReason = enum(u8) {
    none = 0,
    /// The EasyList-subset filter engine cancelled it (the pre-policy
    /// `blocked` flag's only meaning).
    filter_list = 1,
    top_host = 2,
    sub_host = 3,
    resource_type = 4,
    private_address = 5,
    scheme = 6,
    /// A server redirect's target failed the host test. Detected in the
    /// SAME pre-request gate: CEF re-enters `on_before_resource_load`
    /// for the redirected request with the request identifier UNCHANGED
    /// (measured on CEF 151), so a denied request whose id is already in
    /// the ring is a redirect hop.
    redirect_host = 7,
    request_cap = 8,
    byte_cap = 9,
    nav_cap = 10,
    deadline = 11,
    resolved_private_address = 12,
    untrusted_http = 13,
    untrusted_transport = 14,
    untrusted_broker = 15,
    policy_refused = 16,
    /// The url is longer than the untrusted broker can carry (`UNTRUSTED_URL_CAP`).
    url_too_long = 17,
    /// The url's authority could not be parsed (e.g. a malformed port).
    malformed_url = 18,
    /// The untrusted broker's deadline for one load passed, or the load waited
    /// too long for a free job (then nothing was sent, and its row is blocked).
    untrusted_timeout = 19,
    /// Every untrusted broker job was busy and the view's wait queue was full.
    untrusted_queue_full = 20,
    /// A `FLAG_NO_REDIRECT` view's main frame was redirected; the
    /// re-issued hop (its url is where the redirect pointed) is refused.
    redirect_refused = 21,
    _,
};

/// Reasons a `denied` counter array carries, indexed by `NetReason`.
pub const NREASONS = reflect.fields(NetReason).len;

/// The counters an `EvNetPolicy` carried before the untrusted reasons were appended.
pub const NREASONS_LEGACY = 12;

/// Every counter count an `EvNetPolicy` ever shipped with, oldest first;
/// the last is `NREASONS`. A decoder accepts exactly these.
pub const NREASONS_SHIPPED = [_]usize{ NREASONS_LEGACY, 21, NREASONS };

pub fn reasonName(r: NetReason) []const u8 {
    return std.enums.tagName(NetReason, r) orelse "unknown";
}

// Untrusted HTTP broker limits, mirrored from `vendor/web_untrusted.h`
// (`SK_WEB_UNTRUSTED_*`) because the MCP server must report them and
// cannot include a CEF header; the helper's test root drift-tests the
// pair, so neither side can change alone.
pub const UNTRUSTED_MAX_JOBS = 16;
pub const UNTRUSTED_QUEUE_CAP = 2048;
pub const UNTRUSTED_QUEUE_BYTES = 256 * 1024 * 1024;
pub const UNTRUSTED_QUEUE_WAIT_MS = 60_000;
pub const UNTRUSTED_TIMEOUT_MS = 15_000;
pub const UNTRUSTED_URL_CAP = 8192;
pub const UNTRUSTED_UPLOAD_CAP = 1024 * 1024;
pub const UNTRUSTED_BODY_CAP = 16 * 1024 * 1024;

/// How many loads of one untrusted view may wait for a job: never fewer than
/// its policy lets it make, so that the queue is not what refuses them.
pub fn untrustedQueueCap(max_requests: u32) u32 {
    return @max(UNTRUSTED_QUEUE_CAP, max_requests);
}

/// Helper slots that can hold a policy (and a log ring). A client must
/// refuse a POLICIED open past this many concurrent views rather than
/// open an unpoliced one; an unpoliced view past it merely loses its
/// log, as before.
pub const MAX_POLICY_VIEWS = 32;

/// ACK-capable clients await this serial before creating the view or committing a monotone replacement.
pub const NetPolicySet = struct {
    pub const tag: Tag = .net_policy_set;
    pub const flag_allow_private: u32 = 1;
    pub const flag_untrusted: u32 = 2;
    /// A page's own files may come from any public host; the top-level page still follows `allow_top`.
    /// Refused unless this helper checks addresses (CAP_PUBLIC_EGRESS) or `flag_proxy_resolves` is set.
    pub const flag_public_sub: u32 = 4;
    /// The client knows that this helper's proxy resolves every name, so nobody here can check an address.
    pub const flag_proxy_resolves: u32 = 8;

    view: u32,
    serial: u32,
    flags: u32,
    /// `filter.RType`-indexed bit mask of resource classes to refuse.
    block_types: u16,
    /// `netpolicy.Scheme`-indexed bit mask of schemes to allow.
    allow_schemes: u16,
    max_requests: u32,
    max_bytes: u64,
    max_navigations: u32,
    deadline_ms: u32,
    allow_top: []const []const u8,
    allow_sub: []const []const u8,
    navigation_guard: []const u8 = "",

    /// Host lists clamp at u16 (the client validates a far lower cap);
    /// a silent `@intCast` wrap would send a short count and a payload
    /// the reader walks off the end of.
    pub fn encodeTo(self: NetPolicySet, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.serial);
        try putU32(gpa, out, self.flags);
        try putU16(gpa, out, self.block_types);
        try putU16(gpa, out, self.allow_schemes);
        try putU32(gpa, out, self.max_requests);
        try putU64(gpa, out, self.max_bytes);
        try putU32(gpa, out, self.max_navigations);
        try putU32(gpa, out, self.deadline_ms);
        const nt: u16 = @intCast(@min(self.allow_top.len, std.math.maxInt(u16)));
        try putU16(gpa, out, nt);
        for (self.allow_top[0..nt]) |h| try putStr(gpa, out, h);
        const ns: u16 = @intCast(@min(self.allow_sub.len, std.math.maxInt(u16)));
        try putU16(gpa, out, ns);
        for (self.allow_sub[0..ns]) |h| try putStr(gpa, out, h);
        if (self.navigation_guard.len > 0) try putStr(gpa, out, self.navigation_guard);
    }

    /// Caller frees BOTH returned slices (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !NetPolicySet {
        var cur = Cur{ .buf = payload };
        var out: NetPolicySet = undefined;
        out.view = try cur.readU32();
        out.serial = try cur.readU32();
        out.flags = try cur.readU32();
        out.block_types = try cur.readU16();
        out.allow_schemes = try cur.readU16();
        out.max_requests = try cur.readU32();
        out.max_bytes = try cur.readU64();
        out.max_navigations = try cur.readU32();
        out.deadline_ms = try cur.readU32();
        const nt = try cur.readU16();
        const top = try gpa.alloc([]const u8, nt);
        errdefer gpa.free(top);
        for (top) |*h| h.* = try cur.readStr();
        const ns = try cur.readU16();
        const sub = try gpa.alloc([]const u8, ns);
        errdefer gpa.free(sub);
        for (sub) |*h| h.* = try cur.readStr();
        out.allow_top = top;
        out.allow_sub = sub;
        out.navigation_guard = if (cur.pos < payload.len) try cur.readStr() else "";
        return out;
    }
};

/// ACK-capable helpers echo a nonzero query serial instead of the installed policy serial.
pub const NetPolicyReq = struct {
    pub const tag: Tag = .net_policy_req;
    pub const optional_from = "serial";
    view: u32,
    serial: u32 = 0,

    pub fn encodeTo(self: NetPolicyReq, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        if (self.serial != 0) try putU32(gpa, out, self.serial);
    }
};

/// Per-view policy accounting. Answered on `net_policy_req` AND pushed
/// coalesced when it changes (at most one frame per view per poll
/// iteration, like `intercept_status`).
pub const EvNetPolicy = struct {
    pub const tag: Tag = .ev_net_policy;
    view: u32,
    /// Installed/rejected policy serial, or the nonzero serial of the status query being answered.
    serial: u32,
    active: u8,
    /// `NetReason` byte; nonzero once a budget latched.
    exhausted: u8,
    requests: u32,
    bytes: u64,
    navigations: u32,
    /// Milliseconds left of `deadline_ms`; 0 when none is set OR when
    /// it ran out (`exhausted` disambiguates).
    ms_left: u32,
    denied: [NREASONS]u32,

    pub fn encodeTo(self: EvNetPolicy, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.serial);
        try putU8(gpa, out, self.active);
        try putU8(gpa, out, self.exhausted);
        try putU32(gpa, out, self.requests);
        try putU64(gpa, out, self.bytes);
        try putU32(gpa, out, self.navigations);
        try putU32(gpa, out, self.ms_left);
        for (self.denied) |d| try putU32(gpa, out, d);
    }

    pub fn decodeFrom(payload: []const u8) !EvNetPolicy {
        var cur = Cur{ .buf = payload };
        var out: EvNetPolicy = undefined;
        out.view = try cur.readU32();
        out.serial = try cur.readU32();
        out.active = try cur.readU8();
        out.exhausted = try cur.readU8();
        out.requests = try cur.readU32();
        out.bytes = try cur.readU64();
        out.navigations = try cur.readU32();
        out.ms_left = try cur.readU32();
        out.denied = @splat(0);
        for (&out.denied, 0..) |*d, i| {
            // An older helper sends exactly one of the shipped counts.
            if (cur.buf.len == cur.pos and std.mem.indexOfScalar(usize, &NREASONS_SHIPPED, i) != null) break;
            d.* = try cur.readU32();
        }
        return out;
    }
};

/// What a `--public-only` helper's own proxy let through and refused, over ALL its views and every lane, those
/// no view can be named for included (service workers, WebSockets). Sent right before the `ev_net_policy` that
/// answers a `net_policy_req`; `view` is that request's.
pub const EvPublicEgress = struct {
    pub const tag: Tag = .ev_public_egress;
    view: u32,
    connections: u32,
    /// Refused because the address was not public.
    refused: u32,
};

/// Pull reason-carrying log entries, exactly like `intercept_log_req`.
pub const NetLogReq = struct {
    pub const tag: Tag = .net_log_req;
    view: u32,
    since: u32,
    max: u16,
};

/// `NetEntry` plus the refusal reason. A NEW entry shape rather than a
/// grown `NetEntry`: `InterceptLog` decodes positionally with no
/// per-entry length, so a trailing byte there would corrupt an older
/// peer. The old pair stays for the GUI face.
pub const NetEntry2 = struct {
    entry: NetEntry,
    reason: u8,
};

pub const NetLog = struct {
    pub const tag: Tag = .net_log;
    view: u32,
    next_seq: u32,
    entries: []const NetEntry2,
    /// `net-log-detail`: one per entry; null from an older helper.
    details: ?[]const NetDetail = null,

    pub fn encodeTo(self: NetLog, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.next_seq);
        try putU16(gpa, out, @intCast(self.entries.len));
        for (self.entries) |e| {
            try putNetEntry(gpa, out, e.entry);
            try putU8(gpa, out, e.reason);
        }
        try putNetDetails(gpa, out, self.details);
    }

    /// Caller owns the returned `entries` and `details` slices (strings
    /// borrow from `payload`); `freeDecoded` releases both.
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !NetLog {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const next_seq = try cur.readU32();
        const n = try cur.readU16();
        const entries = try gpa.alloc(NetEntry2, n);
        errdefer gpa.free(entries);
        for (entries) |*e| {
            e.entry = try readNetEntry(&cur);
            e.reason = try cur.readU8();
        }
        const details = try readNetDetails(&cur, gpa, n);
        return .{ .view = view, .next_seq = next_seq, .entries = entries, .details = details };
    }

    pub fn freeDecoded(self: NetLog, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        if (self.details) |d| gpa.free(d);
    }
};

// -- response-body capture (0x8B block, capability "capture") --------

/// What one `capture_set` does to a view's capture.
pub const CaptureOp = enum(u8) {
    /// Install (or replace) the capture. Anything held is discarded.
    install = 1,
    /// Free held exchanges: every one whose list cursor is at or below
    /// `upto`, or everything (in-flight ones included) when `upto` is 0.
    clear = 2,
    /// Stop capturing new exchanges; what is held stays readable.
    disable = 3,
    _,
};

/// Install, clear or disable a view's capture. An install travels
/// BEFORE the `view_create*` naming the view (frame order is the
/// guarantee, as for `net_policy_set`); the helper answers a refused
/// install (no free slot) with an unsolicited `capture_list` whose state
/// is `refused`. Empty lists and strings mean "no restriction" and a
/// zero `types` means every resource class; the client sends explicit
/// defaults.
pub const CaptureSet = struct {
    pub const tag: Tag = .capture_set;
    view: u32,
    serial: u32,
    /// `CaptureOp` byte.
    op: u8,
    /// `clear` only.
    upto: u32,
    /// `filter.RType`-indexed bit mask.
    types: u16,
    max_body: u32,
    max_total: u64,
    url_contains: []const u8,
    /// `util/pattern.zig` syntax, compiled helper-side.
    url_regex: []const u8,
    hosts: []const []const u8,
    methods: []const []const u8,
    mime_prefixes: []const []const u8,

    pub fn encodeTo(self: CaptureSet, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.serial);
        try putU8(gpa, out, self.op);
        try putU32(gpa, out, self.upto);
        try putU16(gpa, out, self.types);
        try putU32(gpa, out, self.max_body);
        try putU64(gpa, out, self.max_total);
        try putStr(gpa, out, self.url_contains);
        try putStr(gpa, out, self.url_regex);
        inline for (.{ self.hosts, self.methods, self.mime_prefixes }) |list| {
            // Clamped, never wrapped: a silent `@intCast` wrap would send
            // a short count and a payload the reader walks off the end of.
            const n: u16 = @intCast(@min(list.len, std.math.maxInt(u16)));
            try putU16(gpa, out, n);
            for (list[0..n]) |s| try putStr(gpa, out, s);
        }
    }

    /// Caller frees `hosts`, `methods` and `mime_prefixes` (strings
    /// borrow from `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !CaptureSet {
        var cur = Cur{ .buf = payload };
        var out: CaptureSet = undefined;
        out.view = try cur.readU32();
        out.serial = try cur.readU32();
        out.op = try cur.readU8();
        out.upto = try cur.readU32();
        out.types = try cur.readU16();
        out.max_body = try cur.readU32();
        out.max_total = try cur.readU64();
        out.url_contains = try cur.readStr();
        out.url_regex = try cur.readStr();
        out.hosts = try readStrList(&cur, gpa);
        errdefer gpa.free(out.hosts);
        out.methods = try readStrList(&cur, gpa);
        errdefer gpa.free(out.methods);
        out.mime_prefixes = try readStrList(&cur, gpa);
        return out;
    }

    pub fn freeLists(self: CaptureSet, gpa: std.mem.Allocator) void {
        gpa.free(self.hosts);
        gpa.free(self.methods);
        gpa.free(self.mime_prefixes);
    }
};

fn readStrList(cur: *Cur, gpa: std.mem.Allocator) ![]const []const u8 {
    const n = try cur.readU16();
    const list = try gpa.alloc([]const u8, n);
    errdefer gpa.free(list);
    for (list) |*s| s.* = try cur.readStr();
    return list;
}

/// Page through a view's FINISHED exchanges: those whose list cursor is
/// above `since`, oldest cursor first, at most `max`. With
/// `flag_in_flight` the unfinished ones follow them (cursor 0), which
/// never moves the cursor.
pub const CaptureListReq = struct {
    pub const tag: Tag = .capture_list_req;
    pub const flag_in_flight: u8 = 1;
    view: u32,
    since: u32,
    max: u16,
    flags: u8,
};

/// A view's capture as a whole.
pub const CaptureState = enum(u8) {
    none = 0,
    active = 1,
    disabled = 2,
    /// The helper could not hold the capture (its slot table is full).
    refused = 3,
    _,
};

/// Why an exchange that matched the filter was not recorded at all.
/// Indexes `CaptureList.dropped`.
pub const CaptureDrop = enum(u8) {
    /// Too many matching requests awaited their response at once.
    pending_full = 0,
    /// `max_total` was already spent when the response began.
    total_full = 1,
    /// The per-view exchange table was full.
    entries_full = 2,
    no_memory = 3,
};
pub const NCAPTURE_DROPS = 4;

/// Why a stored body is shorter than what the engine delivered.
pub const CaptureTrunc = enum(u8) {
    none = 0,
    body_cap = 1,
    total_cap = 2,
    no_memory = 3,
    _,
};

/// One recorded exchange's metadata. `seq` is the view's network-log
/// seq for the same request (the `web_network` join key); `cursor` is
/// the list position, assigned when the exchange FINISHED, because
/// responses finish out of request order and a seq cursor would skip a
/// slow one.
pub const CaptureEntry = struct {
    pub const flag_complete: u8 = 1;
    pub const flag_failed: u8 = 2;
    /// The request body had parts that are not bytes (a file upload);
    /// only the byte parts were kept.
    pub const flag_req_nonbytes: u8 = 4;
    pub const flag_headers_truncated: u8 = 8;

    seq: u32,
    cursor: u32,
    rtype: u8,
    flags: u8,
    status: u16,
    /// Engine net error (0 = none), for a failed exchange.
    err: i32,
    /// `CaptureTrunc` bytes for the response and request bodies.
    trunc: u8,
    req_trunc: u8,
    body_len: u64,
    /// Bytes the engine delivered, stored or not.
    body_seen: u64,
    req_len: u32,
    req_total: u32,
    /// Wall clock, ms since the epoch.
    started_ms: u64,
    dur_ms: u32,
    method: []const u8,
    mime: []const u8,
    charset: []const u8,
    url: Text,
};

pub const CaptureList = struct {
    pub const tag: Tag = .capture_list;
    view: u32,
    serial: u32,
    /// `CaptureState` byte.
    state: u8,
    /// More finished exchanges past the last one listed: page on from
    /// `next_cursor`.
    more: u8,
    max_body: u32,
    max_total: u64,
    /// Body bytes held right now, request bodies included.
    stored: u64,
    /// Exchanges whose response began and has not finished.
    in_flight: u32,
    /// The cursor of the last entry listed (or `since` when none): the
    /// next request's `since`.
    next_cursor: u32,
    /// The newest cursor assigned so far (0 = none): what "after now"
    /// means to a waiter.
    head_cursor: u32,
    dropped: [NCAPTURE_DROPS]u32,
    entries: []const CaptureEntry,

    pub fn encodeTo(self: CaptureList, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.serial);
        try putU8(gpa, out, self.state);
        try putU8(gpa, out, self.more);
        try putU32(gpa, out, self.max_body);
        try putU64(gpa, out, self.max_total);
        try putU64(gpa, out, self.stored);
        try putU32(gpa, out, self.in_flight);
        try putU32(gpa, out, self.next_cursor);
        try putU32(gpa, out, self.head_cursor);
        for (self.dropped) |d| try putU32(gpa, out, d);
        try putU16(gpa, out, @intCast(self.entries.len));
        for (self.entries) |e| {
            try putU32(gpa, out, e.seq);
            try putU32(gpa, out, e.cursor);
            try putU8(gpa, out, e.rtype);
            try putU8(gpa, out, e.flags);
            try putU16(gpa, out, e.status);
            try putI32(gpa, out, e.err);
            try putU8(gpa, out, e.trunc);
            try putU8(gpa, out, e.req_trunc);
            try putU64(gpa, out, e.body_len);
            try putU64(gpa, out, e.body_seen);
            try putU32(gpa, out, e.req_len);
            try putU32(gpa, out, e.req_total);
            try putU64(gpa, out, e.started_ms);
            try putU32(gpa, out, e.dur_ms);
            try putStr(gpa, out, e.method);
            try putStr(gpa, out, e.mime);
            try putStr(gpa, out, e.charset);
            try putText(gpa, out, e.url);
        }
    }

    /// Caller owns the returned `entries` slice (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !CaptureList {
        var cur = Cur{ .buf = payload };
        var out: CaptureList = undefined;
        out.view = try cur.readU32();
        out.serial = try cur.readU32();
        out.state = try cur.readU8();
        out.more = try cur.readU8();
        out.max_body = try cur.readU32();
        out.max_total = try cur.readU64();
        out.stored = try cur.readU64();
        out.in_flight = try cur.readU32();
        out.next_cursor = try cur.readU32();
        out.head_cursor = try cur.readU32();
        for (&out.dropped) |*d| d.* = try cur.readU32();
        const n = try cur.readU16();
        const entries = try gpa.alloc(CaptureEntry, n);
        errdefer gpa.free(entries);
        for (entries) |*e| {
            e.seq = try cur.readU32();
            e.cursor = try cur.readU32();
            e.rtype = try cur.readU8();
            e.flags = try cur.readU8();
            e.status = try cur.readU16();
            e.err = try cur.readI32();
            e.trunc = try cur.readU8();
            e.req_trunc = try cur.readU8();
            e.body_len = try cur.readU64();
            e.body_seen = try cur.readU64();
            e.req_len = try cur.readU32();
            e.req_total = try cur.readU32();
            e.started_ms = try cur.readU64();
            e.dur_ms = try cur.readU32();
            e.method = try cur.readStr();
            e.mime = try cur.readStr();
            e.charset = try cur.readStr();
            e.url = try cur.readText();
        }
        out.entries = entries;
        return out;
    }
};

/// Which body of an exchange a `capture_body_req` reads.
pub const CapturePart = enum(u8) { response = 0, request = 1, _ };

/// Largest body chunk one `capture_body` carries; a client pages on with
/// `offset` past it.
pub const MAX_CAPTURE_CHUNK: u32 = 4 * 1024 * 1024;

/// Read up to `max` bytes (clamped to `MAX_CAPTURE_CHUNK`) of one body,
/// starting at `offset`.
pub const CaptureBodyReq = struct {
    pub const tag: Tag = .capture_body_req;
    view: u32,
    seq: u32,
    /// `CapturePart` byte.
    part: u8,
    offset: u64,
    max: u32,
};

/// One chunk of one body. `found = 0` means the exchange is not held
/// (never captured, cleared, or the view has no capture). `headers` is
/// the response's header list as JSON (`[{"name":..,"value":..}]`), sent
/// with a response chunk at offset 0 only.
pub const CaptureBody = struct {
    pub const tag: Tag = .capture_body;
    view: u32,
    seq: u32,
    part: u8,
    found: u8,
    /// The exchange finished; while 0 the body may still grow.
    complete: u8,
    /// `CaptureTrunc` byte for this part.
    trunc: u8,
    /// Stored length of this part.
    total: u64,
    /// Bytes of this part the engine delivered, stored or not.
    seen: u64,
    offset: u64,
    status: u16,
    /// The response's mime type and charset, whichever part is read:
    /// how the body is presented depends on them.
    mime: []const u8,
    charset: []const u8,
    headers: Text,
    data: Text,
};

// -- devtools (0xA2 block, capability "devtools") ---------------------

/// Open the engine's inspector for `view`. The helper answers with
/// exactly one `ev_devtools_view`, whether or not it could open one.
///
/// The inspector is a NORMAL view: the helper creates it windowless,
/// gives it a view id of its own and paints, resizes, inputs and
/// destroys it through the frames every other view uses. There is
/// deliberately no debugging PORT anywhere in this design — nothing
/// listens on TCP, and the inspector is only reachable through this
/// socket.
///
/// `x`/`y` are LOGICAL coordinates in the SOURCE view to inspect
/// ("inspect element at"); both 0 means "just open it".
pub const DevToolsShow = struct {
    pub const tag: Tag = .devtools_show;
    view: u32,
    x: i32,
    y: i32,
};

/// The inspector view for `view`, or `devtools = 0` when there is no
/// view to present.
///
/// The id is allocated by the HELPER, not by the client, so it comes
/// from a range client-allocated ids never reach (see
/// `ENGINE_VIEW_BASE`). A client must treat it as an ordinary view
/// id from then on: resize it, show/hide it, and `view_destroy` it
/// when the surface presenting it goes away.
///
/// `reason` explains a zero, because the outcomes are not equivalent
/// and a client says different things about them. It is a short
/// machine-readable token, empty on success:
///   - `windowed` — the inspector IS open, in a window of the ENGINE's
///     own making, because the engine refused to render it off-screen.
///     Nothing was lost; there is simply no view to put in a pane.
///     (CEF 151 always answers this — see `Host.adoptBrowser`.)
///   - `no such view` / `no browser` / `unsupported` — nothing opened.
pub const EvDevToolsView = struct {
    pub const tag: Tag = .ev_devtools_view;
    view: u32,
    devtools: u32,
    reason: []const u8,
};

/// First view id a helper may mint ITSELF, for a view the client did
/// not ask for: an inspector, or a page popup the engine opened. Client
/// ids are allocated from 1 upwards, so the two ranges cannot collide
/// without a client opening two billion views first.
///
/// One range and one counter for both, because the property every
/// consumer actually depends on is "the helper minted this id, so do
/// not translate it" — not which feature minted it.
pub const ENGINE_VIEW_BASE: u32 = 0x4000_0000;

// -- print to PDF (0xA4 block, capability "print-pdf") ----------------

/// Render `view` to a PDF at `path`. The path is interpreted by the
/// HELPER, on its own host; the helper never creates directories and
/// never overwrites anything the engine's own writer would not.
pub const PrintPdf = struct {
    pub const tag: Tag = .print_pdf;
    pub const optional_from = "stage";
    view: u32,
    /// `print_flag_*` bits; a bit this helper does not know is ignored.
    flags: u8,
    /// `Paper` value; anything unknown means the engine default.
    paper: u8,
    path: []const u8,
    /// Optional trailing field (capability `print-pdf-staging`): nonzero
    /// prints into a private file of the helper's choosing, reported in
    /// `EvPrintPdfDone.staged`; `path` is then only the correlation key.
    /// An older helper ignores the byte and writes `path` itself, which
    /// is why a client sends it only when the capability is advertised.
    stage: u8 = 0,
    /// The sheet in tenths of a millimetre, in place of `paper`; 0 = none. An
    /// older helper uses `paper`, and a printer scales what comes out.
    sheet_w: u16 = 0,
    sheet_h: u16 = 0,
};

/// `PrintPdf.flags` bits.
pub const print_flag_landscape: u8 = 1;
pub const print_flag_background: u8 = 2;
/// Capability `print-pdf-css-page`: the document's `@page { size }` wins
/// over `paper` and `print_flag_landscape`.
pub const print_flag_css_page_size: u8 = 4;
/// Capability `print-pdf-css-page`: no engine default margins, which a
/// document without an `@page` margin rule otherwise gets.
pub const print_flag_no_margins: u8 = 8;

/// `PrintPdf.paper` presets, in the engine-agnostic terms every
/// engine has: a named sheet, not a driver's page-setup blob.
pub const Paper = enum(u8) { default = 0, a4 = 1, letter = 2, legal = 3, _ };

/// A sheet in INCHES — the unit both CDP's `Page.printToPDF` and
/// CEF's settings struct speak.
pub const PaperSize = struct { w: f64, h: f64 };

/// Paper size for a preset, or null for "let the engine decide".
pub fn paperInches(paper: u8) ?PaperSize {
    return switch (@as(Paper, @enumFromInt(paper))) {
        .a4 => .{ .w = 8.27, .h = 11.69 },
        .letter => .{ .w = 8.5, .h = 11.0 },
        .legal => .{ .w = 8.5, .h = 14.0 },
        else => null,
    };
}

/// The print finished (or failed). `path` echoes the request, so a
/// client with several prints in flight can tell them apart without
/// keeping a correlation id.
pub const EvPrintPdfDone = struct {
    pub const tag: Tag = .ev_print_pdf_done;
    pub const optional_from = "staged";
    view: u32,
    ok: u8,
    path: []const u8,
    /// Optional trailing field: where a STAGED print is, on the helper's
    /// host; empty for an unstaged print or a failure (a failed staging
    /// file is removed by the helper).
    staged: []const u8 = "",
};

// -- performance (0xA6 block, capability "web-perf") -------------------

/// THE perf op vocabulary; an op a helper does not know is answered `ok = 0`.
pub const PerfOp = enum(u8) {
    /// `Performance.getMetrics`; the result's `text` is its JSON.
    metrics = 1,
    /// `Emulation.setCPUThrottlingRate` with `arg / 100`, kept across navigations.
    throttle = 2,
    /// `Profiler.start` sampling every `arg` microseconds, auto-stopped after `limit_ms`.
    profile_start = 3,
    /// `Profiler.stop`; the profile JSON lands in the helper-private file `staged`.
    profile_stop = 4,
    /// `Tracing.start` (capability `web-trace`) with `arg` = `TRACE_*` flags, auto-ended after `limit_ms`.
    trace_start = 5,
    /// End the trace; `staged` is a `{"traceEvents":[...]}` file and `text` is `TraceStop` JSON.
    trace_stop = 6,
    _,

    /// The capability a helper must advertise before a client sends this op.
    pub fn capability(self: PerfOp) Cap {
        return switch (self) {
            .trace_start, .trace_stop => .web_trace,
            else => .web_perf,
        };
    }
};

/// `trace_start` flag: add the expensive selector-statistics category.
pub const TRACE_SELECTOR_STATS: u32 = 1;

/// The `text` of a successful `trace_stop`: JSON, so the answer frame stays the one `EvPerfResult`.
pub const TraceStop = struct {
    /// The helper stopped collecting at its size cap (or the engine never said the trace was complete).
    truncated: bool = false,
    /// Bytes of the staged file.
    bytes: u64 = 0,
    /// Why the trace ended early or is partial; empty otherwise.
    note: []const u8 = "",
};

/// Highest CPU throttling rate x100 a helper applies.
pub const PERF_THROTTLE_MAX: u32 = 2000;
/// Shortest sampling interval, in microseconds.
pub const PERF_INTERVAL_MIN_US: u32 = 100;

pub const PerfReq = struct {
    pub const tag: Tag = .perf_req;
    view: u32,
    /// Client correlation id, echoed by the answer.
    req: u32,
    op: u8,
    /// throttle: rate x100 (100 = off); profile_start: interval in microseconds.
    arg: u32 = 0,
    /// profile_start: the helper stops the profiler itself after this many ms.
    limit_ms: u32 = 0,
};

/// Every `perf_req` is answered exactly once with this.
pub const EvPerfResult = struct {
    pub const tag: Tag = .ev_perf_result;
    view: u32,
    req: u32,
    op: u8,
    ok: u8,
    /// The view's CPU throttling rate x100 after this op (100 = off).
    throttle: u32,
    /// Paints of the view since its browser was created.
    paints: u32,
    /// Main-frame loads started since the profiler started (profile_stop only).
    navigations: u32,
    /// metrics: the `getMetrics` result JSON; a failure: the reason; profile_stop: a note.
    text: []const u8,
    /// profile_stop: the helper-private file holding the profile JSON, on the helper's host.
    staged: []const u8,
};

// -- engine facts (0xD8 block, capability "engine-facts") --------------

/// THE vocabulary of `engine_facts_req`; what a helper does not know is
/// answered `ok = 0`.
pub const EngineFact = enum(u8) {
    /// The frames of the page and where they stand: `enginefacts.FrameBox` rows.
    frames = 1,
    /// The cookies the view's profile holds for the address `arg`, values
    /// included: `enginefacts.Cookie` rows. They go to the asking client only,
    /// and never into a log.
    cookies = 2,
    _,
};

pub const EngineFactsReq = struct {
    pub const tag: Tag = .engine_facts_req;
    view: u32,
    /// Client correlation id, echoed by the answer.
    req: u32,
    what: u8,
    arg: []const u8 = "",
};

/// Every `engine_facts_req` is answered exactly once with this.
pub const EvEngineFacts = struct {
    pub const tag: Tag = .ev_engine_facts;
    view: u32,
    req: u32,
    what: u8,
    ok: u8,
    /// The rows as JSON, or why there are none.
    text: Text,
};

test "engine facts and the motion click round-trip on their own tags" {
    try roundTrip(EngineFactsReq, .{ .view = 3, .req = 9, .what = @intFromEnum(EngineFact.cookies), .arg = "https://a.example/x" });
    try roundTrip(EvEngineFacts, .{ .view = 3, .req = 9, .what = @intFromEnum(EngineFact.frames), .ok = 1, .text = .{ .s = "[]" } });
    try roundTrip(MotionClick, .{ .view = 3, .req = 9, .x = 201, .y = 325, .w = 24, .h = 24 });
    try std.testing.expectEqual(@as(u8, 0xD8), @intFromEnum(Tag.engine_facts_req));
    try std.testing.expectEqual(@as(u8, 0xEF), @intFromEnum(Tag.motion_click));
    // A cookie's value is the owner's alone, whatever lease an observer holds.
    try std.testing.expect(!observerAllows(.engine_facts_req, true));
    try std.testing.expect(!observerAllows(.motion_click, true));
}

// -- scroll position (0xC2 block, capability "scroll") ----------------

/// Where the document is scrolled, straight from Chromium's own
/// `OnScrollOffsetChanged`. The units are whatever that callback
/// reports and they are never interpreted on the way through: the same
/// numbers go back out as `ScrollTo`, so a restore lands where the save
/// happened by construction rather than by our arithmetic agreeing with
/// the engine's.
pub const EvScroll = struct {
    pub const tag: Tag = .ev_scroll;
    view: u32,
    x: i32,
    y: i32,
};

/// Put a page back where it was. Applied after the load settles, since
/// a document still growing would clamp the offset to its current
/// height and land short.
pub const ScrollTo = struct {
    pub const tag: Tag = .scroll_to;
    view: u32,
    x: i32,
    y: i32,
};

// -- user content (0xC0 block, capability "userscripts") --------------

/// One userscript: RAW source including its `==UserScript==` block.
/// The HELPER parses the metadata (src/web/userscript.zig) — the wire
/// carries no digest of it, so parser fixes never need a wire change.
/// `id` is the client's stable identity for the script (store id).
pub const UsScript = struct {
    id: u32,
    source: Text,
};

/// Replace the COMPLETE set of enabled userscripts. The client sends
/// only enabled scripts; disabling one is re-sending the set without
/// it. Injection happens per navigation by each script's `@run-at`.
pub const UsScriptSet = struct {
    pub const tag: Tag = .us_script_set;
    scripts: []const UsScript,

    pub fn encodeTo(self: UsScriptSet, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU16(gpa, out, @intCast(self.scripts.len));
        for (self.scripts) |s| {
            try putU32(gpa, out, s.id);
            try putText(gpa, out, s.source);
        }
    }

    /// Caller owns the returned `scripts` slice (sources borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !UsScriptSet {
        var cur = Cur{ .buf = payload };
        const n = try cur.readU16();
        const scripts = try gpa.alloc(UsScript, n);
        errdefer gpa.free(scripts);
        for (scripts) |*s| {
            s.id = try cur.readU32();
            s.source = try cur.readText();
        }
        return .{ .scripts = scripts };
    }
};

/// One userstyle: user CSS scoped to `host` ("" = every page; a named
/// host also covers its subdomains). `id` is the client's identity.
pub const UsStyle = struct {
    id: u32,
    host: []const u8,
    css: Text,
};

/// Replace the COMPLETE set of enabled userstyles. Applied instantly
/// to live views whose current host matches, and injected again at
/// every navigation — a style is the user's own choice, so it is NOT
/// gated by the content-blocking shield.
pub const UsStyleSet = struct {
    pub const tag: Tag = .us_style_set;
    styles: []const UsStyle,

    pub fn encodeTo(self: UsStyleSet, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU16(gpa, out, @intCast(self.styles.len));
        for (self.styles) |s| {
            try putU32(gpa, out, s.id);
            try putStr(gpa, out, s.host);
            try putText(gpa, out, s.css);
        }
    }

    /// Caller owns the returned `styles` slice (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !UsStyleSet {
        var cur = Cur{ .buf = payload };
        const n = try cur.readU16();
        const styles = try gpa.alloc(UsStyle, n);
        errdefer gpa.free(styles);
        for (styles) |*s| {
            s.id = try cur.readU32();
            s.host = try cur.readStr();
            s.css = try cur.readText();
        }
        return .{ .styles = styles };
    }
};

// -- containers / identity contexts (0x90 block, capability "contexts") --

/// Create a per-tab identity context: its own cookie jar and cache,
/// optionally routed through `proxy`. A view created with a matching
/// `context` id then lives entirely inside it — cookies, storage and
/// egress are isolated from every other context.
///
/// `id` is CLIENT-allocated (like a view id) and must be nonzero;
/// context 0 is the shared default and is never created or destroyed.
/// Re-creating a live id is a no-op.
///
/// `ephemeral = 1` gives the context a throwaway cache directory wiped
/// when the context is destroyed (or the helper exits) — the "incognito"
/// shape. `ephemeral = 0` persists under the profile dir keyed by `name`,
/// so a named container's cookies survive a helper restart.
///
/// `proxy` is IGNORED by the helper since routes became whole helper
/// instances (`src/web/route.zig`): a route's proxy arrives as the
/// instance's `--proxy` argument and applies to every context, so a
/// per-context proxy could only re-route a container out of its
/// instance. The field stays on the wire for frame compatibility and
/// is always sent empty.
pub const ContextCreate = struct {
    pub const tag: Tag = .context_create;
    id: u32,
    ephemeral: u8,
    name: []const u8,
    proxy: []const u8,
};

/// Destroy a context and everything it held. Views still bound to it
/// keep their live browsers (CEF holds its own reference) but no new
/// view may name the id afterwards; an ephemeral context's cache dir is
/// wiped here. Destroying an unknown id is a no-op.
pub const ContextDestroy = struct {
    pub const tag: Tag = .context_destroy;
    id: u32,
};

/// A view was not created because its requested context was unavailable.
/// The helper keeps serving other views; retrying may recreate the context
/// first and then submit the same client-owned view id again.
pub const EvViewCreateFailed = struct {
    pub const tag: Tag = .ev_view_create_failed;
    view: u32,
    context: u32,
    reason: []const u8,
};

/// This ROUTED helper instance serves nothing: its engine is not on the
/// route's proxy (or the WebRTC policy that keeps UDP inside it), so it
/// fails closed. Posted right after `hello_ack` on every connection; a
/// client that predates the frame skips it and still sees every view it
/// asks for refused with the same sentence (`ev_view_create_failed`).
pub const EvRouteRefused = struct {
    pub const tag: Tag = .ev_route_refused;
    reason: []const u8,
};

/// The answer to a request frame the helper refuses to serve at all.
pub const EvRequestRefused = struct {
    pub const tag: Tag = .ev_request_refused;
    /// The refused frame's `Tag` byte.
    request: u8,
    reason: []const u8,
};

/// Capabilities an untrusted helper leaves out of `hello_ack`; `untrustedWithheld` refuses their frames.
pub fn untrustedWithholdsCap(cap: Cap) bool {
    return switch (cap) {
        .devtools, .clipboard, .popup_open, .downloads, .download_start, .download_staging, .download_errors, .upload, .upload_staging, .userscripts, .userscripts_gm, .webext, .webext_tabs, .webext_action, .webext_events, .webext_transaction, .filter_subscribe, .cookie_sync, .observe, .observe_notify, .drag_drop, .fedcm, .login_watch => true,
        else => false,
    };
}

/// Whether an untrusted helper refuses this print: it serves only a STAGED one, written into its own
/// private root, because a client-named path would let page-driven output land anywhere its user can write.
pub fn untrustedRefusesPrint(req: PrintPdf) bool {
    return req.stage == 0;
}

/// Request frames an untrusted helper refuses at dispatch: the families behind
/// every capability it withholds from `hello_ack`, so hiding one is never the
/// only barrier.
pub fn untrustedWithheld(tag: Tag) bool {
    return switch (tag) {
        .devtools_show,
        .clipboard_read,
        .input_drag,
        .popup_policy_set,
        .download_decide,
        .download_cancel,
        .download_start,
        .upload_arm,
        .upload_stage,
        .upload_watch,
        .us_script_set,
        .us_style_set,
        .webext_set,
        .webext_remove,
        .webext_list_req,
        .webext_wreq_stats_req,
        .webext_tabs,
        .webext_install_prepare,
        .webext_install_commit,
        .webext_action_activate,
        .webext_open_popup_result,
        .intercept_subscribe,
        .cookie_sync_enable,
        .cookie_apply,
        .cookie_dump_req,
        .observe_enable,
        .observe_subscribe,
        .observe_control,
        .fedcm_decision,
        .login_watch,
        => true,
        else => false,
    };
}

// -- cookies + site data (0xC8 block, capability "sitedata") ----------

/// Most cookies one `ev_cookies` carries. A site with more is not
/// mis-reported: `total` still counts every match, only `entries` is
/// truncated, and a panel that lists a couple of hundred rows has
/// already told the user everything a list can tell them.
pub const MAX_COOKIE_ENTRIES: usize = 200;

/// `CookieEntry.flags` bits.
pub const cookie_secure: u8 = 1;
pub const cookie_httponly: u8 = 2;
/// No expiry: the cookie dies with the session.
pub const cookie_session: u8 = 4;
/// The cookie is a DOMAIN cookie (stored with a leading dot, visible
/// to sub-domains) rather than a host cookie.
pub const cookie_domain_scoped: u8 = 8;

/// `CookieEntry.same_site` (append-only values, mirroring every
/// engine's SameSite attribute rather than any one engine's enum).
pub const SameSite = enum(u8) { unspecified = 0, none = 1, lax = 2, strict = 3, _ };

/// Ask for the cookies visible to `url` in this VIEW's cookie jar —
/// the container's jar when the view lives in one, the shared jar
/// otherwise. An empty `url` means the view's current address.
///
/// `req` is client-allocated and echoed back on `ev_cookies`, because
/// the answer is asynchronous (the engine visits its cookie store on
/// its own thread) and a panel may have moved on by the time it lands.
pub const CookiesReq = struct {
    pub const tag: Tag = .cookies_req;
    view: u32,
    req: u32,
    url: []const u8,
};

/// One cookie, WITHOUT its value (see `CAP_SITEDATA`).
pub const CookieEntry = struct {
    name: []const u8,
    domain: []const u8,
    path: []const u8,
    /// `cookie_*` bits.
    flags: u8,
    /// A `SameSite` value.
    same_site: u8,
    /// Expiry in milliseconds since the Unix epoch, 0 when
    /// `cookie_session` is set.
    expires_ms: u64,
    /// Byte length of the value that was NOT sent, so a panel can say
    /// how much is stored without ever holding it.
    value_len: u32,
};

pub const EvCookies = struct {
    pub const tag: Tag = .ev_cookies;
    view: u32,
    req: u32,
    /// 0 when the cookie store could not be reached at all, which is
    /// NOT the same as a site with no cookies.
    ok: u8,
    /// Every match, even the ones `entries` was truncated past.
    total: u32,
    entries: []const CookieEntry,

    pub fn encodeTo(self: EvCookies, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.req);
        try putU8(gpa, out, self.ok);
        try putU32(gpa, out, self.total);
        try putU16(gpa, out, @intCast(self.entries.len));
        for (self.entries) |e| {
            try putStr(gpa, out, e.name);
            try putStr(gpa, out, e.domain);
            try putStr(gpa, out, e.path);
            try putU8(gpa, out, e.flags);
            try putU8(gpa, out, e.same_site);
            try putU64(gpa, out, e.expires_ms);
            try putU32(gpa, out, e.value_len);
        }
    }

    /// Caller owns the returned `entries` slice (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !EvCookies {
        var cur = Cur{ .buf = payload };
        const view = try cur.readU32();
        const req = try cur.readU32();
        const ok = try cur.readU8();
        const total = try cur.readU32();
        const n = try cur.readU16();
        const entries = try gpa.alloc(CookieEntry, n);
        errdefer gpa.free(entries);
        for (entries) |*e| {
            e.name = try cur.readStr();
            e.domain = try cur.readStr();
            e.path = try cur.readStr();
            e.flags = try cur.readU8();
            e.same_site = try cur.readU8();
            e.expires_ms = try cur.readU64();
            e.value_len = try cur.readU32();
        }
        return .{ .view = view, .req = req, .ok = ok, .total = total, .entries = entries };
    }
};

/// Delete every cookie visible to `url` whose name is exactly `name`.
/// Matching is by NAME, not by (name, domain, path): the panel row a
/// user clicks names one cookie as the page sees it, and two entries
/// sharing a name across scopes are one thing to delete as far as that
/// user is concerned.
pub const CookieDelete = struct {
    pub const tag: Tag = .cookie_delete;
    view: u32,
    req: u32,
    url: []const u8,
    name: []const u8,
};

/// Delete every cookie visible to `url`, host and domain cookies alike.
pub const CookiesClear = struct {
    pub const tag: Tag = .cookies_clear;
    view: u32,
    req: u32,
    url: []const u8,
};

/// `SitedataClear.what` bits. They are independent: a client asking
/// for storage alone keeps the cookies.
pub const sitedata_cookies: u32 = 1;
/// The origin's script-visible storage: localStorage, sessionStorage,
/// IndexedDB and the Cache Storage API.
pub const sitedata_storage: u32 = 2;
/// The request context's HTTP cache. NOT per-origin on any engine that
/// exposes only a whole-cache clear — see `EvSitedataDone.detail`.
pub const sitedata_cache: u32 = 4;

/// Clear site data for `url`'s origin in this view's context.
pub const SitedataClear = struct {
    pub const tag: Tag = .sitedata_clear;
    view: u32,
    req: u32,
    url: []const u8,
    what: u32,
};

/// `EvSitedataDone.kind`: which request this answers.
pub const SitedataKind = enum(u8) { cookie_delete = 0, cookies_clear = 1, sitedata_clear = 2, _ };

/// One answer for every mutating 0xC8-block frame. `removed` counts
/// cookies actually deleted (0 for a pure storage/cache clear).
///
/// `detail` is a short, machine-readable, comma-separated list of what
/// the helper could NOT do exactly as asked — empty when everything
/// was. The only value v1 produces is `cache-whole-context`, because
/// no engine here exposes a per-origin HTTP cache clear; a client
/// showing "site data cleared" is expected to read it.
pub const EvSitedataDone = struct {
    pub const tag: Tag = .ev_sitedata_done;
    view: u32,
    req: u32,
    ok: u8,
    /// A `SitedataKind` value.
    kind: u8,
    removed: u32,
    detail: []const u8,
};

/// Force every persistent context's cookie jar and storage to disk NOW
/// (capability "flush-store"). Chromium otherwise commits cookies on a
/// ~30s cadence and localStorage within ~15s, so a long-lived engine
/// that dies uncleanly loses that window; an explicit flush closes it
/// before an intentional reap or after a login worth keeping. Answered
/// by `ev_flushed` with the same token once the engine's flush
/// callbacks have all completed.
pub const FlushReq = struct {
    pub const tag: Tag = .flush_req;
    token: u32,
};

pub const EvFlushed = struct {
    pub const tag: Tag = .ev_flushed;
    token: u32,
};

// -- cross-instance cookie sync (0xE0 block, capability "cookie-sync")

/// Cookies one `ev_cookie_dump` page carries. The seed of a big jar is
/// PAGED rather than capped: a client keeps asking with the cursor the
/// previous page handed back until `more` is 0, so nothing is silently
/// missing and no single frame approaches `MAX_FRAME`.
pub const SYNC_DUMP_PAGE: usize = 128;

/// Byte budget for one page's cookie records. Reached before
/// `SYNC_DUMP_PAGE` when the jar holds large values, so a page is
/// bounded in BOTH dimensions; the cursor makes an early cut free.
pub const SYNC_DUMP_PAGE_BYTES: usize = 512 * 1024;

/// `SyncCookie.priority`. CEF counts -1/0/1, every other engine counts
/// something else; the wire counts up from zero like every other enum
/// here.
pub const CookiePriority = enum(u8) { low = 0, medium = 1, high = 2, _ };

/// Why a change was observed, so a client can tell a header-driven
/// write from one only the reconcile could see. Purely informational —
/// applying a change never depends on it.
pub const CookieCause = enum(u8) {
    /// A `Set-Cookie` response header, seen as it was saved.
    response_header = 0,
    /// The jar was found to differ from the last reconcile: a
    /// `document.cookie` / `CookieStore` write, or any other change no
    /// response header carried.
    reconcile = 1,
    _,
};

/// One cookie, WITH its value and every attribute needed to recreate
/// it byte-for-byte in another instance's jar (see `CAP_COOKIE_SYNC`
/// for why this block carries values and `CookieEntry` does not).
///
/// `creation_ms` / `last_access_ms` are carried because a faithful
/// replica keeps them, but they are NOT part of what makes a cookie
/// "changed": `last_access_ms` moves on every request the cookie is
/// sent with, so diffing on it would emit a change per page load
/// forever. `flags`/`same_site`/`priority`/`expires_ms`/`value` are.
pub const SyncCookie = struct {
    name: []const u8,
    value: []const u8,
    domain: []const u8,
    path: []const u8,
    /// `cookie_*` bits, the same ones `CookieEntry.flags` uses.
    flags: u8,
    /// A `SameSite` value.
    same_site: u8,
    /// A `CookiePriority` value.
    priority: u8,
    /// Milliseconds since the Unix epoch; 0 when unknown.
    creation_ms: u64,
    last_access_ms: u64,
    /// 0 when `cookie_session` is set. A cookie whose expiry is in the
    /// PAST is a deletion, and `ev_cookie_change` says so in `removed`
    /// rather than making every client rediscover it.
    expires_ms: u64,

    /// `pub` so `encodePayload`'s `@hasDecl` sees it: Zig 0.17 hides
    /// non-`pub` declarations from `@hasDecl` even within this file.
    pub fn encodeTo(self: SyncCookie, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putStr(gpa, out, self.name);
        try putStr(gpa, out, self.value);
        try putStr(gpa, out, self.domain);
        try putStr(gpa, out, self.path);
        try putU8(gpa, out, self.flags);
        try putU8(gpa, out, self.same_site);
        try putU8(gpa, out, self.priority);
        try putU64(gpa, out, self.creation_ms);
        try putU64(gpa, out, self.last_access_ms);
        try putU64(gpa, out, self.expires_ms);
    }

    fn readFrom(cur: *Cur) !SyncCookie {
        var ck: SyncCookie = undefined;
        ck.name = try cur.readStr();
        ck.value = try cur.readStr();
        ck.domain = try cur.readStr();
        ck.path = try cur.readStr();
        ck.flags = try cur.readU8();
        ck.same_site = try cur.readU8();
        ck.priority = try cur.readU8();
        ck.creation_ms = try cur.readU64();
        ck.last_access_ms = try cur.readU64();
        ck.expires_ms = try cur.readU64();
        return ck;
    }
};

/// Subscribe this CONNECTION to cookie-change events. Nothing streams
/// before it, for the same reason the a11y stream waits to be asked:
/// observing a jar costs a periodic full walk of it, and cookie values
/// must not cross a socket that never asked for them. Disabling stops
/// the stream and the walk again.
pub const CookieSyncEnable = struct {
    pub const tag: Tag = .cookie_sync_enable;
    enable: u8,
};

/// One observed jar change in the helper's own instance. `context` is
/// the identity context whose jar changed (0 = the shared jar). `url`
/// is the request url the write came with for a response header, and
/// a reconstructed `scheme://domain path` for a reconciled one — it is
/// what `cookie_apply` wants back as its own `url`.
pub const EvCookieChange = struct {
    pub const tag: Tag = .ev_cookie_change;
    context: u32,
    /// A `CookieCause` value.
    cause: u8,
    /// 1 when the cookie is GONE (deleted, or expired in the past).
    /// Its `cookie` fields still identify what to remove.
    removed: u8,
    url: []const u8,
    cookie: SyncCookie,

    pub fn encodeTo(self: EvCookieChange, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.context);
        try putU8(gpa, out, self.cause);
        try putU8(gpa, out, self.removed);
        try putStr(gpa, out, self.url);
        try self.cookie.encodeTo(gpa, out);
    }

    pub fn decodeFrom(payload: []const u8) !EvCookieChange {
        var cur = Cur{ .buf = payload };
        const context = try cur.readU32();
        const cause = try cur.readU8();
        const removed = try cur.readU8();
        const url = try cur.readStr();
        return .{
            .context = context,
            .cause = cause,
            .removed = removed,
            .url = url,
            .cookie = try SyncCookie.readFrom(&cur),
        };
    }
};

/// Write one cookie into `context`'s jar, or remove it when `remove`
/// is 1. Answered by `ev_cookie_apply_done` with the same `req`.
///
/// A cookie applied this way must NOT come back as an
/// `ev_cookie_change`, or two instances ping-pong forever. That is
/// structural in the helper, not a suppression window: the reconcile
/// emits on a DIFF against its shadow of the jar, and an apply updates
/// that shadow as part of writing the jar, so there is no diff left to
/// emit. Nothing here has to be timed.
pub const CookieApply = struct {
    pub const tag: Tag = .cookie_apply;
    req: u32,
    context: u32,
    remove: u8,
    url: []const u8,
    cookie: SyncCookie,

    pub fn encodeTo(self: CookieApply, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.req);
        try putU32(gpa, out, self.context);
        try putU8(gpa, out, self.remove);
        try putStr(gpa, out, self.url);
        try self.cookie.encodeTo(gpa, out);
    }

    pub fn decodeFrom(payload: []const u8) !CookieApply {
        var cur = Cur{ .buf = payload };
        const req = try cur.readU32();
        const context = try cur.readU32();
        const remove = try cur.readU8();
        const url = try cur.readStr();
        return .{
            .req = req,
            .context = context,
            .remove = remove,
            .url = url,
            .cookie = try SyncCookie.readFrom(&cur),
        };
    }
};

/// The correlated answer to one `cookie_apply`. `reason` is empty on
/// success and a short machine-readable token otherwise
/// (`no-context`, `bad-url`, `engine-refused`, `set-failed`) — a
/// silently dropped cookie is a login that does not follow the user,
/// so every apply is answered exactly once.
pub const EvCookieApplyDone = struct {
    pub const tag: Tag = .ev_cookie_apply_done;
    req: u32,
    context: u32,
    ok: u8,
    reason: []const u8,
};

/// Ask for a page of every cookie in `context`'s jar, so a helper that
/// just started can seed itself from a running one. `cursor` is 0 for
/// the first page and afterwards whatever the previous page's
/// `next_cursor` said.
pub const CookieDumpReq = struct {
    pub const tag: Tag = .cookie_dump_req;
    req: u32,
    context: u32,
    cursor: u32,
};

/// One page of a jar dump.
///
/// `total` counts the whole jar as this walk saw it, so a client can
/// show progress; it is not a promise that the jar held still. The
/// cursor is an INDEX into the engine's own visit order (longest path,
/// then earliest creation), so a cookie written between two pages can
/// shift the tail by one — a seed is a starting point that the change
/// stream then keeps current, never a transactional snapshot, and
/// saying so here is cheaper than a snapshot nothing can provide.
pub const EvCookieDump = struct {
    pub const tag: Tag = .ev_cookie_dump;
    req: u32,
    context: u32,
    /// 0 when the cookie store could not be reached at all.
    ok: u8,
    /// The cursor this page answers.
    cursor: u32,
    /// Pass this as the next request's `cursor` while `more` is 1.
    next_cursor: u32,
    more: u8,
    total: u32,
    cookies: []const SyncCookie,

    pub fn encodeTo(self: EvCookieDump, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.req);
        try putU32(gpa, out, self.context);
        try putU8(gpa, out, self.ok);
        try putU32(gpa, out, self.cursor);
        try putU32(gpa, out, self.next_cursor);
        try putU8(gpa, out, self.more);
        try putU32(gpa, out, self.total);
        try putU16(gpa, out, @intCast(self.cookies.len));
        for (self.cookies) |ck| try ck.encodeTo(gpa, out);
    }

    /// Caller owns the returned `cookies` slice (strings borrow from
    /// `payload`).
    pub fn decodeAlloc(payload: []const u8, gpa: std.mem.Allocator) !EvCookieDump {
        var cur = Cur{ .buf = payload };
        const req = try cur.readU32();
        const context = try cur.readU32();
        const ok = try cur.readU8();
        const cursor = try cur.readU32();
        const next_cursor = try cur.readU32();
        const more = try cur.readU8();
        const total = try cur.readU32();
        const n = try cur.readU16();
        const cookies = try gpa.alloc(SyncCookie, n);
        errdefer gpa.free(cookies);
        for (cookies) |*ck| ck.* = try SyncCookie.readFrom(&cur);
        return .{
            .req = req,
            .context = context,
            .ok = ok,
            .cursor = cursor,
            .next_cursor = next_cursor,
            .more = more,
            .total = total,
            .cookies = cookies,
        };
    }
};

// -- cross-connection observation (0xF0 block, capability "observe") --
//
// See CAP_OBSERVE for the model. `target` fields carry ENGINE-GLOBAL
// view ids verbatim (they name another connection's view, which no
// window arithmetic of the observer's could express); `view` fields
// are the observer's own alias ids and translate like every other
// view-naming field.

/// Client -> helper: start (1) or stop (0) announcing other
/// connections' pages. Starting replays every current one as
/// `ev_observe_view{state = present}`; stopping ends the announcements
/// only — live subscriptions are unaffected.
pub const ObserveEnable = struct {
    pub const tag: Tag = .observe_enable;
    enable: u8,
};

/// `ObserveView.state` values.
pub const observe_view_gone: u8 = 0;
pub const observe_view_present: u8 = 1;

/// Helper -> client: a page of another connection exists (`present`)
/// or was destroyed (`gone`). `owner` is the owning connection's id
/// (stable for its life, never reused), `opener` the target id of the
/// page that opened this one as a popup (0 otherwise), `w`/`h` the
/// LOGICAL size and `scale_x1000` the DPR the page is laid out at.
/// `url`/`title` are what the helper knows at that moment; a subscriber
/// receives every later change as `ev_nav_state`/`ev_title`.
pub const EvObserveView = struct {
    pub const tag: Tag = .ev_observe_view;
    target: u32,
    owner: u32,
    state: u8,
    opener: u32,
    w: u16,
    h: u16,
    scale_x1000: u16,
    url: []const u8,
    title: []const u8,
};

/// Client -> helper: observe `target` under the observer-minted alias
/// `view` (client namespace, like `view_create`'s id; it must not name
/// a view of the observer's own). `control = 1` asks to drive it.
/// Answered by exactly one `ev_observe_state`.
pub const ObserveSubscribe = struct {
    pub const tag: Tag = .observe_subscribe;
    view: u32,
    target: u32,
    control: u8,
};

/// Client -> helper: change the lease of an existing alias. Answered
/// by one `ev_observe_state` (`state = subscribed` with the new lease,
/// or `refused` for an unknown alias).
pub const ObserveControl = struct {
    pub const tag: Tag = .observe_control;
    view: u32,
    control: u8,
};

/// `EvObserveState.state` values.
pub const observe_refused: u8 = 0;
pub const observe_subscribed: u8 = 1;
/// The target was destroyed (or its owner left): the alias is gone
/// and nothing further arrives under it.
pub const observe_ended: u8 = 2;

/// Helper -> client: the alias `view`'s subscription state. Sent once
/// per `observe_subscribe`/`observe_control`, again whenever the
/// target's geometry changes (so the observer can keep its
/// letterbox right), and finally as `ended`. `w`/`h`/`scale_x1000`
/// describe the TARGET's logical size and DPR; `reason` explains a
/// refusal or an ending in words.
pub const EvObserveState = struct {
    pub const tag: Tag = .ev_observe_state;
    view: u32,
    target: u32,
    state: u8,
    control: u8,
    w: u16,
    h: u16,
    scale_x1000: u16,
    reason: []const u8,
};

/// Helper -> OWNER (capability "observe-notify"): `view` (the owner's own
/// id) is now watched by `watchers` observers, `controllers` of which
/// hold control. Sent whenever either count changes, 0/0 included.
pub const EvViewWatchers = struct {
    pub const tag: Tag = .ev_view_watchers;
    view: u32,
    watchers: u16,
    controllers: u16,
};

test "round-trip: observe frames" {
    try roundTrip(EvViewWatchers, .{ .view = 7, .watchers = 2, .controllers = 1 });
    try roundTrip(ObserveEnable, .{ .enable = 1 });
    try roundTrip(EvObserveView, .{
        .target = 0x0010_0003,
        .owner = 1,
        .state = observe_view_present,
        .opener = 0x0010_0001,
        .w = 1024,
        .h = 768,
        .scale_x1000 = 1500,
        .url = "https://example.com/",
        .title = "Example",
    });
    try roundTrip(ObserveSubscribe, .{ .view = 9, .target = 0x0010_0003, .control = 1 });
    try roundTrip(ObserveControl, .{ .view = 9, .control = 0 });
    try roundTrip(EvObserveState, .{
        .view = 9,
        .target = 0x0010_0003,
        .state = observe_ended,
        .control = 0,
        .w = 1024,
        .h = 768,
        .scale_x1000 = 1000,
        .reason = "the owner destroyed the view",
    });
}

test "observe tags occupy the 0xF0 block and leave 0xE6 free" {
    try std.testing.expectEqual(@as(u8, 0xF0), @intFromEnum(Tag.observe_enable));
    try std.testing.expectEqual(@as(u8, 0xF1), @intFromEnum(Tag.ev_observe_view));
    try std.testing.expectEqual(@as(u8, 0xF2), @intFromEnum(Tag.observe_subscribe));
    try std.testing.expectEqual(@as(u8, 0xF3), @intFromEnum(Tag.ev_observe_state));
    try std.testing.expectEqual(@as(u8, 0xF4), @intFromEnum(Tag.observe_control));
    try std.testing.expectEqual(@as(u8, 0xF5), @intFromEnum(Tag.ev_view_watchers));
    try std.testing.expect(!@as(Tag, @enumFromInt(0xE6)).known());
}

// -- pushed per-view stream (0xF8 block, capability "web-stream") ------
//
// The control socket only negotiates; pixels, cursor, audio and input
// travel on the stream socket named in `ev_stream_open`, in the V1
// format of `stream.zig`. A view has at most one stream. It ends when
// the client closes it (`stream_close`), the view is destroyed, the
// owning connection leaves, the stream peer disconnects or misbehaves,
// or nobody authenticated within `STREAM_CONNECT_MS`; every end is
// announced once with `ev_stream_closed`.

/// How long an opened stream waits for its client to connect and
/// authenticate before it is closed and its token is spent.
pub const STREAM_CONNECT_MS: i64 = 10_000;

/// How a stream carries pixels. Append-only values; the MCP `encoding`
/// argument and result use the tag names.
pub const StreamEncoding = enum(u8) {
    /// DAMAGE bands of raw premultiplied BGRA closed by FRAME_END (V1).
    raw = 0,
    /// ENCODED frames: `frame_encoded` payloads (lossless pixcodec
    /// regions or one video tile), capability `stream-encoded`.
    encoded = 1,
    _,
};

/// Client -> helper: open the stream of `view`. `req` is echoed in the
/// reply; `audio = 1` asks for the page's audio (only honoured with
/// `stream-audio`). Optional trailing `encoding` + `codecs` (capability
/// `stream-encoded`): `encoded` with the `vcodec.Codec` ids the client
/// decodes in its preference order, empty = lossless only. They are
/// written only for a non-raw request, so a raw open is byte-identical to
/// the V1 frame; a helper without the capability ignores them and
/// streams raw. Optional trailing `popups` (capability `stream-popups`,
/// written only when set, after `encoding`/`codecs`): every popup the
/// view opens gets a raw stream of its own, announced on THIS stream as a
/// `POPUP` frame and to the client as an unsolicited `ev_stream_open`
/// (`req` 0). Answered by exactly one `ev_stream_open`.
pub const StreamOpen = struct {
    pub const tag: Tag = .stream_open;
    pub const optional_from = "encoding";
    view: u32,
    req: u32,
    audio: u8,
    encoding: StreamEncoding = .raw,
    codecs: []const u8 = "",
    popups: u8 = 0,

    pub fn encodeTo(self: StreamOpen, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.req);
        try putU8(gpa, out, self.audio);
        if (self.encoding == .raw and self.codecs.len == 0 and self.popups == 0) return;
        try putU8(gpa, out, @intFromEnum(self.encoding));
        try putStr(gpa, out, self.codecs);
        if (self.popups == 0) return;
        try putU8(gpa, out, self.popups);
    }
};

/// Helper -> client: the answer to `stream_open`. Success has an empty
/// `err`, a 0600 unix socket `path` beside the helper's own socket and a
/// single-use `token` (32 lowercase hex characters) the stream client
/// must send as its first frame. A refusal has empty `path`/`token` and
/// says why in `err`. Optional trailing `audio` is 1 only when the stream's
/// Opus encoder started (absent from an older helper: 0). Optional
/// trailing `encoding` and `codec` (capability `stream-encoded`) say how
/// the stream carries pixels and which `vcodec.Codec` its video tiles use
/// (0 = lossless only); written only for an encoded stream, so absent
/// means raw.
pub const EvStreamOpen = struct {
    pub const tag: Tag = .ev_stream_open;
    pub const optional_from = "audio";
    view: u32,
    req: u32,
    path: []const u8,
    token: []const u8,
    err: []const u8,
    audio: u8 = 0,
    encoding: StreamEncoding = .raw,
    codec: u8 = 0,

    pub fn encodeTo(self: EvStreamOpen, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try putU32(gpa, out, self.view);
        try putU32(gpa, out, self.req);
        try putStr(gpa, out, self.path);
        try putStr(gpa, out, self.token);
        try putStr(gpa, out, self.err);
        try putU8(gpa, out, self.audio);
        if (self.encoding == .raw) return;
        try putU8(gpa, out, @intFromEnum(self.encoding));
        try putU8(gpa, out, self.codec);
    }
};

/// Client -> helper: end `view`'s stream. Unanswered except by the
/// `ev_stream_closed` every end posts; a view with no stream is a no-op.
pub const StreamClose = struct {
    pub const tag: Tag = .stream_close;
    view: u32,
};

/// Helper -> client: `view`'s stream ended, and why. Sent once per
/// successful `stream_open`; the view may then open a new stream.
pub const EvStreamClosed = struct {
    pub const tag: Tag = .ev_stream_closed;
    view: u32,
    reason: []const u8,
};

test "round-trip: stream frames" {
    try roundTrip(StreamOpen, .{ .view = 3, .req = 77, .audio = 1 });
    try roundTrip(EvStreamOpen, .{
        .view = 3,
        .req = 77,
        .path = "/run/user/1000/sketerm/ws-0003-1a2b3c4d.sock",
        .token = "0123456789abcdef0123456789abcdef",
        .err = "",
    });
    try roundTrip(EvStreamOpen, .{ .view = 3, .req = 78, .path = "", .token = "", .err = "this view already has a stream" });
    try roundTrip(EvStreamOpen, .{ .view = 3, .req = 79, .path = "/p", .token = "t", .err = "", .audio = 1 });
    // An older helper sends no audio byte: no audio.
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(std.testing.allocator);
    try encodePayload(std.testing.allocator, &old, EvStreamOpen{ .view = 3, .req = 80, .path = "/p", .token = "t", .err = "", .audio = 1 });
    try std.testing.expectEqual(@as(u8, 0), (try decode(EvStreamOpen, old.items[0 .. old.items.len - 1])).audio);
    try roundTrip(StreamClose, .{ .view = 3 });
    try roundTrip(EvStreamClosed, .{ .view = 3, .reason = "the stream client disconnected" });

    // Encoded opens: the trailing choice round-trips, and a raw open is
    // byte-identical to the V1 frame an older client sends.
    try roundTrip(StreamOpen, .{ .view = 3, .req = 81, .audio = 0, .encoding = .encoded, .codecs = &.{ 2, 1 } });
    try roundTrip(StreamOpen, .{ .view = 3, .req = 82, .audio = 1, .encoding = .encoded });
    try roundTrip(StreamOpen, .{ .view = 3, .req = 83, .audio = 1, .popups = 1 });
    try roundTrip(StreamOpen, .{ .view = 3, .req = 84, .audio = 0, .encoding = .encoded, .codecs = &.{2}, .popups = 1 });
    var raw_open: std.ArrayList(u8) = .empty;
    defer raw_open.deinit(std.testing.allocator);
    try encodePayload(std.testing.allocator, &raw_open, StreamOpen{ .view = 3, .req = 83, .audio = 1 });
    try std.testing.expectEqual(@as(usize, 9), raw_open.items.len);
    // An older helper's generic decode reads the V1 fields and ignores the tail.
    var enc_open: std.ArrayList(u8) = .empty;
    defer enc_open.deinit(std.testing.allocator);
    try encodePayload(std.testing.allocator, &enc_open, StreamOpen{ .view = 3, .req = 84, .audio = 1, .encoding = .encoded, .codecs = &.{1} });
    var v1 = Cur{ .buf = enc_open.items };
    try std.testing.expectEqual(@as(u32, 3), try v1.readU32());
    try std.testing.expectEqual(@as(u32, 84), try v1.readU32());
    try std.testing.expectEqual(@as(u8, 1), try v1.readU8());
    try std.testing.expectEqual(StreamEncoding.encoded, (try decode(StreamOpen, enc_open.items)).encoding);
    // A reply without the trailing encoding (any raw stream, any older
    // helper) reads as raw; an encoded reply names its codec.
    try roundTrip(EvStreamOpen, .{ .view = 3, .req = 85, .path = "/p", .token = "t", .err = "", .audio = 0, .encoding = .encoded, .codec = 1 });
    var raw_reply: std.ArrayList(u8) = .empty;
    defer raw_reply.deinit(std.testing.allocator);
    try encodePayload(std.testing.allocator, &raw_reply, EvStreamOpen{ .view = 3, .req = 86, .path = "/p", .token = "t", .err = "", .audio = 1 });
    try std.testing.expectEqual(old.items.len, raw_reply.items.len);
    try std.testing.expectEqual(StreamEncoding.raw, (try decode(EvStreamOpen, raw_reply.items)).encoding);
    try std.testing.expectEqualStrings("stream-encoded", Cap.stream_encoded.name());
    try std.testing.expectEqual(@as(u8, 0xF8), @intFromEnum(Tag.stream_open));
    try std.testing.expectEqual(@as(u8, 0xFB), @intFromEnum(Tag.ev_stream_closed));
    try std.testing.expectEqualStrings("web-stream", Cap.web_stream.name());
    try std.testing.expectEqualStrings("stream-audio", Cap.stream_audio.name());
    // An observer can never open the owner's stream.
    try std.testing.expect(!observerAllows(.stream_open, true));
}

// -- WebExtensions (0xB0 block, capability "webext") ------------------
//
// The GUI owns the extension FILES (it installs an unpacked dir or an
// XPI it unpacks under `$XDG_DATA_HOME/sketerm/webext/<id>/`, lists them
// and removes them); the helper LOADS those directories, hosts the
// background page and content scripts, and persists per-extension
// storage. These frames carry the load/enable/remove commands and the
// state reports — everything else (content<->background messaging,
// storage round trips, the browser.* dispatch) stays entirely inside
// the helper, reusing its existing renderer<->browser bridge.

/// Load-and-enable, or disable, one extension. `dir` is the absolute
/// path of its unpacked directory (helper and client are the same
/// machine in v1); the helper parses `dir/manifest.json`, and on
/// `enabled = 1` spins up its background page and arms its content
/// scripts, on `enabled = 0` tears them down but keeps the record.
/// Sending it again with a changed `enabled` toggles in place.
pub const WebextSet = struct {
    pub const tag: Tag = .webext_set;
    /// Stable extension id (the GUI's, derived or from the manifest).
    id: []const u8,
    dir: []const u8,
    enabled: u8,
};

/// Unload an extension entirely: its background page and content
/// scripts go, and the helper forgets the id. The GUI deletes the files
/// separately; a `webext_remove` for an unknown id is a no-op.
pub const WebextRemove = struct {
    pub const tag: Tag = .webext_remove;
    id: []const u8,
};

/// Ask the helper to (re)report every loaded extension's state — one
/// `ev_webext_state` per extension. A client sends it after the
/// handshake to learn what a durable helper already had loaded.
pub const WebextListReq = struct {
    pub const tag: Tag = .webext_list_req;
};

/// One extension's state, pushed on every change and in answer to
/// `webext_list_req`. `ok = 0` means loading failed and `err` says why
/// (a bad manifest, a missing file); `enabled` reflects the last
/// `webext_set`. `name`/`version` come from the parsed manifest, empty
/// when it would not parse.
pub const EvWebextState = struct {
    pub const tag: Tag = .ev_webext_state;
    id: []const u8,
    name: []const u8,
    version: []const u8,
    enabled: u8,
    ok: u8,
    err: []const u8,
};

/// Validate a staged package without changing the live extension. On success
/// the helper quiesces the old instance before acknowledging the request.
pub const WebextInstallPrepare = struct {
    pub const tag: Tag = .webext_install_prepare;
    req: u32,
    id: []const u8,
    dir: []const u8,
    version: []const u8,
};

pub const EvWebextInstallPrepared = struct {
    pub const tag: Tag = .ev_webext_install_prepared;
    req: u32,
    id: []const u8,
    ok: u8,
    err: []const u8,
};

/// Load the live path after the GUI atomically installed the prepared tree.
pub const WebextInstallCommit = struct {
    pub const tag: Tag = .webext_install_commit;
    req: u32,
    id: []const u8,
    dir: []const u8,
    version: []const u8,
    enabled: u8,
};

pub const EvWebextInstallCommitted = struct {
    pub const tag: Tag = .ev_webext_install_committed;
    req: u32,
    id: []const u8,
    ok: u8,
    err: []const u8,
};

/// Ask for one `ev_webext_wreq_stats` per extension that has ever
/// registered a blocking-webRequest listener.
pub const WebextWreqStatsReq = struct {
    pub const tag: Tag = .webext_wreq_stats_req;
};

/// Blocking-webRequest counters for one extension. This is the ONLY
/// thing the held-request path sends to a client: the decision itself
/// never crosses this socket (see the Tag block's note).
///
/// `failed_open` is the number the operator should watch — every one of
/// them is a request that was HELD and then let through unfiltered
/// because the extension could not answer (timed out, background page
/// gone, extension removed mid-flight). A fail-open is a deliberate
/// policy, not an error: a broken extension must not be able to wedge
/// the browser.
pub const EvWebextWreqStats = struct {
    pub const tag: Tag = .ev_webext_wreq_stats;
    id: []const u8,
    /// Requests a RequestFilter matched (blocking or observational).
    matched: u32,
    /// Requests actually HELD waiting for a blocking decision.
    held: u32,
    cancelled: u32,
    redirected: u32,
    /// Held requests whose decision changed request headers.
    headers_modified: u32,
    /// `onHeadersReceived` decisions the engine could not apply — see
    /// the measured limitation in `docs/internals/web.md`.
    headers_received_dropped: u32,
    timed_out: u32,
    failed_open: u32,
    /// Round-trip latency of the held decision, in MICROSECONDS,
    /// measured helper-side from the hold to its answer.
    us_p50: u32,
    us_p95: u32,
    us_max: u32,
    samples: u32,
};

/// The client's WHOLE tab list, replacing whatever the helper held.
///
/// REPLACE-ALL, like `us_script_set`, and for the same reason: the
/// helper DIFFS it to synthesise MV2's `onCreated`/`onUpdated`/
/// `onRemoved`/`onActivated`, so the events an extension sees are
/// derived from state rather than from a sequence a dropped frame could
/// desynchronise. Post it whenever the tab set changes.
///
/// The payload is a JSON array rather than a repeated binary record,
/// because this wire has no repeated-field encoding and adding one for a
/// frame sent a few times a minute would be the wrong trade. Each
/// element is
/// `{id, view, windowId, index, active, focusedWindow, url, title, loading}`;
/// `view` is the helper VIEW rendering that tab, or 0 for a tab that
/// shows no web view at all (a terminal tab), which is how
/// `sender.tab` is resolved.
pub const WebextTabs = struct {
    pub const tag: Tag = .webext_tabs;
    tabs_json: []const u8,
};

/// Replace-all action list for one active client view. `actions_json` is
/// an array of `{id,title,icon,badge,enabled,popup}` objects.
pub const EvWebextActions = struct {
    pub const tag: Tag = .ev_webext_actions;
    view: u32,
    actions_json: []const u8,
};

/// A trusted GTK toolbar click. The helper validates the extension and
/// active mirrored tab before opening its popup or firing onClicked.
pub const WebextActionActivate = struct {
    pub const tag: Tag = .webext_action_activate;
    view: u32,
    id: []const u8,
    popup_view: u32,
    w: u16,
    h: u16,
    scale_x1000: u16,
};

/// Popup lifecycle. `state` is `opened`, `closed` or `error`; `detail`
/// names the extension-page URL on open and the failure on error.
pub const EvWebextPopup = struct {
    pub const tag: Tag = .ev_webext_popup;
    owner_view: u32,
    popup_view: u32,
    state: u8,
    detail: []const u8,
};

/// An extension page called `browserAction.openPopup()`. The GUI owns
/// the native toolbar/popover and performs the same activation path as
/// a trusted toolbar click. `req` is helper-minted correlation; the
/// extension call remains pending until `webext_open_popup_result`.
pub const EvWebextOpenPopup = struct {
    pub const tag: Tag = .ev_webext_open_popup;
    view: u32,
    id: []const u8,
    req: u32,
};

/// The GUI attempted a programmatic popup request. `ok` means the
/// native toolbar created its popover and posted the ordinary trusted
/// activation; otherwise `detail` explains why no popup was created.
pub const WebextOpenPopupResult = struct {
    pub const tag: Tag = .webext_open_popup_result;
    view: u32,
    id: []const u8,
    req: u32,
    ok: u8,
    detail: []const u8,
};

pub const webext_popup_opened: u8 = 1;
pub const webext_popup_closed: u8 = 2;
pub const webext_popup_error: u8 = 3;

/// First client-minted extension popup id. Background pages start at
/// 0x50000000, so this range cannot alias helper-owned hidden views.
pub const WEBEXT_POPUP_VIEW_BASE: u32 = 0x6000_0000;

// ---------------------------------------------------------------------
// Primitive writers
// ---------------------------------------------------------------------

fn putU8(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u8) !void {
    try out.append(gpa, v);
}

fn putU16(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u16) !void {
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, v)));
}

fn putU32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u32) !void {
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
}

fn putU64(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: u64) !void {
    try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u64, v)));
}

fn putI32(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: i32) !void {
    try putU32(gpa, out, @bitCast(v));
}

fn putStr(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    if (s.len > std.math.maxInt(u16)) return error.StringTooLong;
    try putU16(gpa, out, @intCast(s.len));
    try out.appendSlice(gpa, s);
}

fn putText(gpa: std.mem.Allocator, out: *std.ArrayList(u8), t: Text) !void {
    if (t.s.len > MAX_FRAME) return error.FrameTooLarge;
    try putU32(gpa, out, @intCast(t.s.len));
    try out.appendSlice(gpa, t.s);
}

// ---------------------------------------------------------------------
// Primitive reader
// ---------------------------------------------------------------------

/// Payload cursor. Every accessor fails with `error.Truncated` rather
/// than reading past the frame, so a malformed peer cannot walk memory.
pub const Cur = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn readU8(self: *Cur) !u8 {
        if (self.pos + 1 > self.buf.len) return error.Truncated;
        defer self.pos += 1;
        return self.buf[self.pos];
    }

    pub fn readU16(self: *Cur) !u16 {
        if (self.pos + 2 > self.buf.len) return error.Truncated;
        defer self.pos += 2;
        return std.mem.readInt(u16, self.buf[self.pos..][0..2], .little);
    }

    pub fn readU32(self: *Cur) !u32 {
        if (self.pos + 4 > self.buf.len) return error.Truncated;
        defer self.pos += 4;
        return std.mem.readInt(u32, self.buf[self.pos..][0..4], .little);
    }

    pub fn readU64(self: *Cur) !u64 {
        if (self.pos + 8 > self.buf.len) return error.Truncated;
        defer self.pos += 8;
        return std.mem.readInt(u64, self.buf[self.pos..][0..8], .little);
    }

    pub fn readI32(self: *Cur) !i32 {
        return @bitCast(try self.readU32());
    }

    pub fn readStr(self: *Cur) ![]const u8 {
        const n = try self.readU16();
        if (self.pos + n > self.buf.len) return error.Truncated;
        defer self.pos += n;
        return self.buf[self.pos..][0..n];
    }

    pub fn readText(self: *Cur) !Text {
        const n = try self.readU32();
        if (self.pos + n > self.buf.len) return error.Truncated;
        defer self.pos += n;
        return .{ .s = self.buf[self.pos..][0..n] };
    }
};

// ---------------------------------------------------------------------
// Generic frame (de)serialization
// ---------------------------------------------------------------------

/// Append one complete frame ([len:u32][tag:u8][payload]) for `value`.
pub fn encode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) !void {
    const T = @TypeOf(value);
    const start = out.items.len;
    try out.appendSlice(gpa, &[_]u8{ 0, 0, 0, 0 });
    try putU8(gpa, out, @intFromEnum(T.tag));
    try encodePayload(gpa, out, value);
    const len = out.items.len - start - 4;
    if (len > MAX_FRAME) return error.FrameTooLarge;
    std.mem.writeInt(u32, out.items[start..][0..4], @intCast(len), .little);
}

/// Append only a value's payload, for append-only wrapper frames whose
/// inner tag is carried separately.
pub fn encodePayload(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype) !void {
    const T = @TypeOf(value);
    if (@hasDecl(T, "encodeTo")) {
        try value.encodeTo(gpa, out);
    } else {
        inline for (reflect.fields(T)) |f| {
            const v = @field(value, f.name);
            switch (f.type) {
                u8 => try putU8(gpa, out, v),
                u16 => try putU16(gpa, out, v),
                u32 => try putU32(gpa, out, v),
                u64 => try putU64(gpa, out, v),
                i32 => try putI32(gpa, out, v),
                []const u8 => try putStr(gpa, out, v),
                Text => try putText(gpa, out, v),
                else => {
                    wireEnum(f.type);
                    try putU8(gpa, out, @intFromEnum(v));
                },
            }
        }
    }
}

/// Decode a payload into `T`. String fields BORROW from `payload`.
/// Types with list fields provide `decodeAlloc` instead; a type with a
/// `decodeFrom` (a bounded array, an optional or nested field) owns its
/// own reader and is routed to it, so callers never have to know which
/// shape a frame has.
///
/// A frame that GREW names its first added field in a pub
/// `optional_from` declaration: from that field on, every field has a
/// default and the payload may end before any of them, which then reads
/// as its default, so an older peer's shorter frame still decodes. A
/// partial trailing field is still `error.Truncated`, and a frame
/// without the declaration has no optional field at all.
pub fn decode(comptime T: type, payload: []const u8) !T {
    if (@hasDecl(T, "decodeAlloc")) @compileError(@typeName(T) ++ " needs decodeAlloc");
    if (@hasDecl(T, "decodeFrom")) return T.decodeFrom(payload);
    const first_optional = comptime optionalFrom(T);
    var cur = Cur{ .buf = payload };
    var out: T = undefined;
    inline for (reflect.fields(T), 0..) |f, i| {
        @field(out, f.name) = if (comptime i < first_optional)
            try readField(f.type, &cur)
        else if (cur.pos == payload.len)
            comptime f.defaultValue().?
        else
            try readField(f.type, &cur);
    }
    return out;
}

fn readField(comptime F: type, cur: *Cur) !F {
    return switch (F) {
        u8 => cur.readU8(),
        u16 => cur.readU16(),
        u32 => cur.readU32(),
        u64 => cur.readU64(),
        i32 => cur.readI32(),
        []const u8 => cur.readStr(),
        Text => cur.readText(),
        else => blk: {
            wireEnum(F);
            break :blk std.enums.fromInt(F, try cur.readU8()) orelse error.BadEnum;
        },
    };
}

/// A generic wire enum is one byte; an unknown value is `error.BadEnum` unless the enum is non-exhaustive.
fn wireEnum(comptime E: type) void {
    comptime {
        const info = @typeInfo(E);
        if (info != .@"enum" or info.@"enum".tag_type != u8)
            @compileError("unsupported wire field type " ++ @typeName(E));
    }
}

/// The index of `T.optional_from` (the field count without one); every field from it on must have a default.
fn optionalFrom(comptime T: type) usize {
    comptime {
        const all = reflect.fields(T);
        if (!@hasDecl(T, "optional_from")) return all.len;
        for (all, 0..) |f, i| if (std.mem.eql(u8, f.name, T.optional_from)) {
            for (all[i..]) |g| if (g.defaultValue() == null)
                @compileError(@typeName(T) ++ "." ++ g.name ++ " is an optional trailing wire field without a default");
            return i;
        };
        @compileError(@typeName(T) ++ ".optional_from names no field");
    }
}

// ---------------------------------------------------------------------
// Stream framing
// ---------------------------------------------------------------------

pub const Frame = struct { tag: Tag, payload: []const u8 };

/// What precedes a frame's payload: its u32 length and its tag.
pub const FRAME_HEADER = 5;

/// Length-prefix framer over an accumulated byte stream.
///
/// `next` returns null when the buffer holds no COMPLETE frame yet, and
/// silently drops frames whose tag this build does not know (the
/// append-only rule: a newer peer's extra frames must cost nothing).
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Reader {
        return .{ .buf = buf };
    }

    pub fn next(self: *Reader) !?Frame {
        while (true) {
            if (self.pos + 4 > self.buf.len) return null;
            const len = std.mem.readInt(u32, self.buf[self.pos..][0..4], .little);
            if (len == 0 or len > MAX_FRAME) return error.BadFrame;
            if (self.pos + 4 + len > self.buf.len) return null;
            const tag: Tag = @enumFromInt(self.buf[self.pos + 4]);
            const payload = self.buf[self.pos + 5 ..][0 .. len - 1];
            self.pos += 4 + len;
            if (!tag.known()) continue;
            return .{ .tag = tag, .payload = payload };
        }
    }

    /// Bytes consumed so far — what the caller may drop from its
    /// accumulation buffer.
    pub fn consumed(self: Reader) usize {
        return self.pos;
    }
};

// ---------------------------------------------------------------------
// Outbox
// ---------------------------------------------------------------------

/// One queued message: encoded frame bytes plus the descriptors to
/// attach with it (SCM_RIGHTS — one memfd for `frames-shm`, one per
/// plane for `frames-dmabuf`). Pure data: the fds are integers here and
/// sending them is the server's job.
pub const Message = struct {
    bytes: []u8,
    fds: [MAX_PLANES]i32 = @splat(-1),
    nfds: u8 = 0,

    pub fn one(bytes: []u8, fd: ?i32) Message {
        var m = Message{ .bytes = bytes };
        if (fd) |f| {
            m.fds[0] = f;
            m.nfds = 1;
        }
        return m;
    }

    /// The descriptors still attached, as a slice.
    pub fn fdSlice(self: *const Message) []const i32 {
        return self.fds[0..self.nfds];
    }
};

/// FIFO of messages awaiting transmission, with a partial-write cursor.
///
/// It owns the bytes and, until sent, the fd: `deinit` closes nothing,
/// so a caller that abandons an outbox with pending fds must drain them.
pub const Outbox = struct {
    gpa: std.mem.Allocator,
    queue: std.ArrayList(Message) = .empty,
    head: usize = 0,
    sent: usize = 0,
    /// Bytes of every queued-but-undelivered message, the wedged-client
    /// signal: frames cannot be dropped mid-protocol, so a reader that
    /// stopped consuming is cut off on this number instead.
    bytes: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Outbox {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Outbox) void {
        for (self.queue.items[self.head..]) |m| self.gpa.free(m.bytes);
        self.queue.deinit(self.gpa);
    }

    /// Queue `value` as a frame, optionally carrying `fd`.
    pub fn post(self: *Outbox, value: anytype, fd: ?i32) !void {
        return self.postFds(value, if (fd) |f| &[_]i32{f} else &.{});
    }

    /// Queue `value` carrying every descriptor in `fds` (SCM_RIGHTS
    /// takes them as one array, so they ride the same message).
    pub fn postFds(self: *Outbox, value: anytype, fds: []const i32) !void {
        if (fds.len > MAX_PLANES) return error.TooManyFds;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.gpa);
        try encode(self.gpa, &buf, value);
        var m = Message{ .bytes = try buf.toOwnedSlice(self.gpa), .nfds = @intCast(fds.len) };
        for (fds, 0..) |f, i| m.fds[i] = f;
        try self.queue.append(self.gpa, m);
        self.bytes += m.bytes.len;
    }

    pub fn empty(self: *const Outbox) bool {
        return self.head >= self.queue.items.len;
    }

    /// Messages still awaiting transmission — the backpressure signal
    /// for a producer whose frames pin descriptors.
    pub fn pending(self: *const Outbox) usize {
        return self.queue.items.len - self.head;
    }

    /// The unsent remainder of the front message, or null when drained.
    /// Descriptors ride the FIRST write only; a partial write must not
    /// send them twice.
    pub fn front(self: *const Outbox) ?Message {
        if (self.empty()) return null;
        const m = self.queue.items[self.head];
        var out = Message{ .bytes = m.bytes[self.sent..] };
        if (self.sent == 0) {
            out.fds = m.fds;
            out.nfds = m.nfds;
        }
        return out;
    }

    /// Record `n` bytes of the front message as written.
    pub fn advance(self: *Outbox, n: usize) void {
        if (self.empty()) return;
        const m = self.queue.items[self.head];
        self.sent += n;
        if (self.sent < m.bytes.len) return;
        self.bytes -= m.bytes.len;
        self.gpa.free(m.bytes);
        self.sent = 0;
        self.head += 1;
        if (self.empty()) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
        }
    }
};

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

fn roundTrip(comptime T: type, value: T) !void {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, value);

    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(T.tag, frame.tag);
    try std.testing.expectEqual(buf.items.len, r.consumed());
    const got = try decode(T, frame.payload);
    inline for (reflect.fields(T)) |f| {
        if (f.type == []const u8) {
            try std.testing.expectEqualStrings(@field(value, f.name), @field(got, f.name));
        } else if (f.type == Text) {
            try std.testing.expectEqualStrings(@field(value, f.name).s, @field(got, f.name).s);
        } else {
            try std.testing.expectEqual(@field(value, f.name), @field(got, f.name));
        }
    }
}

test "page popup policy trailer distinguishes legacy absent and known unpolicied states" {
    const t = std.testing;
    var ev = EvPagePopup{
        .owner_view = 7,
        .popup_view = ENGINE_VIEW_BASE + 1,
        .state = page_popup_opened,
        .disposition = 0,
        .user_gesture = 1,
        .chromeless = 1,
        .w = 400,
        .h = 500,
        .url = "https://popup.test",
        .frame_name = "",
    };
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(t.allocator);
    try encodePayload(t.allocator, &payload, ev);
    const legacy_len = payload.items.len;
    try t.expect((try decode(EvPagePopup, payload.items)).policy == null);
    ev.policy = .{ .s = "exact policy bytes" };
    ev.block_ads = 0;
    payload.clearRetainingCapacity();
    try encodePayload(t.allocator, &payload, ev);
    const got = try decode(EvPagePopup, payload.items);
    try t.expectEqualStrings("exact policy bytes", got.policy.?.s);
    try t.expectEqual(@as(u8, 0), got.block_ads);
    try t.expect((try decode(EvPagePopup, payload.items[0..legacy_len])).policy == null);
    for (legacy_len + 1..payload.items.len) |end| {
        if (decode(EvPagePopup, payload.items[0..end])) |_| return error.AcceptedTruncatedPopupPolicy else |_| {}
    }
    ev.policy = .{ .s = "" };
    payload.clearRetainingCapacity();
    try encodePayload(t.allocator, &payload, ev);
    try t.expectEqualStrings("", (try decode(EvPagePopup, payload.items)).policy.?.s);
}

test "round-trip: scalar and string frames" {
    try roundTrip(Hello, .{ .proto = 1, .client_name = "sketerm-gui" });
    try roundTrip(ViewCreate, .{ .view = 7, .w = 800, .h = 600, .scale_x1000 = 1000, .context = 0 });
    try roundTrip(ViewCreateUrl, .{
        .view = 7,
        .w = 800,
        .h = 600,
        .scale_x1000 = 1000,
        .context = 0,
        .url = "https://example.com/",
    });
    try roundTrip(ViewDestroy, .{ .view = 7 });
    try roundTrip(ViewDiscard, .{ .view = 7 });
    try roundTrip(ViewResize, .{ .view = 7, .w = 1024, .h = 768, .scale_x1000 = 1500 });
    try roundTrip(ViewShow, .{ .view = 7 });
    try roundTrip(ViewHide, .{ .view = 7 });
    try roundTrip(Navigate, .{ .view = 7, .url = "https://example.com/" });
    try roundTrip(NavAction, .{ .view = 7, .action = 2 });
    try roundTrip(InputPointer, .{
        .view = 7,
        .kind = 1,
        .x = -3,
        .y = 400,
        .button = 0,
        .clicks = 2,
        .mods = mod_ctrl | mod_shift,
    });
    try roundTrip(InputScroll, .{ .view = 7, .x = 10, .y = 20, .dx = 0, .dy = -120, .mods = 0 });
    try roundTrip(InputKey, .{
        .view = 7,
        .kind = 0,
        .keyval = 0xff0d,
        .keycode = 36,
        .mods = 0,
        .text = "",
    });
    try roundTrip(InputIme, .{ .view = 7, .kind = 1, .text = "ê", .cursor = 1 });
    // `Text`, not `str`: a paste is document-sized, and a `str`
    // overflow is swallowed silently by the client's `post`.
    try roundTrip(InputPaste, .{ .view = 7, .text = .{ .s = "hello\nworld" } });
    try roundTrip(ClipboardRead, .{ .view = 7, .seq = 3, .mode = 1 });
    {
        const gpa = std.testing.allocator;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        try encode(gpa, &bytes, InputDrag{
            .view = 7,
            .kind = @intFromEnum(DragKind.drop),
            .x = -3,
            .y = 40,
            .mods = mod_shift,
            .ops = drag_op_copy | drag_op_link,
            .flags = InputDrag.FLAG_DATA,
            .files = &.{ "/tmp/a b.txt", "/srv/report \u{e9}.pdf" },
            .url = "https://example.org/",
            .text = .{ .s = "dropped\ntext" },
        });
        var reader = Reader.init(bytes.items);
        const frame = (try reader.next()).?;
        try std.testing.expectEqual(Tag.input_drag, frame.tag);
        const got = try InputDrag.decodeAlloc(frame.payload, gpa);
        defer got.freeLists(gpa);
        try std.testing.expectEqual(@as(u32, 7), got.view);
        try std.testing.expectEqual(DragKind.drop, @as(DragKind, @enumFromInt(got.kind)));
        try std.testing.expectEqual(@as(i32, -3), got.x);
        try std.testing.expectEqual(InputDrag.FLAG_DATA, got.flags);
        try std.testing.expectEqual(@as(usize, 2), got.files.len);
        try std.testing.expectEqualStrings("/srv/report \u{e9}.pdf", got.files[1]);
        try std.testing.expectEqualStrings("https://example.org/", got.url);
        try std.testing.expectEqualStrings("dropped\ntext", got.text.s);
        // A data-less step is what `over`/`leave` send.
        bytes.clearRetainingCapacity();
        try encodePayload(gpa, &bytes, InputDrag{ .view = 1, .kind = @intFromEnum(DragKind.over), .x = 1, .y = 2, .mods = 0, .ops = drag_op_copy });
        const bare = try InputDrag.decodeAlloc(bytes.items, gpa);
        defer bare.freeLists(gpa);
        try std.testing.expectEqual(@as(usize, 0), bare.files.len);
        try std.testing.expectEqual(@as(u8, 0), bare.flags);
        try std.testing.expectError(error.Truncated, InputDrag.decodeAlloc(bytes.items[0 .. bytes.items.len - 1], gpa));
    }
    try roundTrip(EvClipboardText, .{ .view = 7, .seq = 3, .text = .{ .s = "selected ê" } });
    try roundTrip(PopupPolicySet, .{ .view = 0, .mode = popup_mode_allow });
    try roundTrip(PopupPolicySet, .{ .view = 7, .mode = popup_mode_block, .links = 1 });
    try roundTrip(EvFullscreen, .{ .view = 7, .on = 1 });
    try roundTrip(FullscreenExit, .{ .view = 7 });
    try roundTrip(DesktopScheme, .{ .dark = 1 });
    try roundTrip(EvHoverText, .{ .view = 7, .kind = hover_link, .text = "https://x/ê" });
    try roundTrip(EvKeyUnused, .{ .view = 7, .keyval = 'f', .mods = mod_ctrl });
    try roundTrip(SiteIconReq, .{ .view = 7 });
    try roundTrip(EvSiteIcon, .{ .view = 7, .w = 1, .h = 2, .pixels = "abcdefgh" });
    try std.testing.expect((EvSiteIcon{ .view = 7, .w = 1, .h = 2, .pixels = "abcdefgh" }).valid());
    try std.testing.expect(!(EvSiteIcon{ .view = 7, .w = 2, .h = 2, .pixels = "abcdefgh" }).valid());
    try std.testing.expect(!(EvSiteIcon{ .view = 7, .w = 0, .h = 0, .pixels = "" }).valid());
    const wide: [(SITE_ICON_PX + 1) * 4]u8 = @splat(0);
    try std.testing.expect(!(EvSiteIcon{ .view = 7, .w = SITE_ICON_PX + 1, .h = 1, .pixels = &wide }).valid());
    try roundTrip(InputKey, .{ .view = 7, .kind = 0, .keyval = 'f', .keycode = 41, .mods = mod_ctrl, .text = "", .ask = 1 });
    try roundTrip(EvPagePopup, .{
        .owner_view = 7,
        .popup_view = ENGINE_VIEW_BASE + 2,
        .state = page_popup_opened,
        .disposition = 2,
        .user_gesture = 1,
        .chromeless = 1,
        .w = 400,
        .h = 500,
        .url = "https://accounts.example/oauth",
        .frame_name = "gischan1",
    });
    try roundTrip(InputFocus, .{ .view = 7, .focused = 1 });
    try roundTrip(InputFocus, .{ .view = 7, .focused = InputFocus.FOR_INPUT });
    try roundTrip(FrameBuffer, .{ .view = 7, .buf_id = 3, .w = 800, .h = 600, .stride = 3200 });
    try roundTrip(FrameRelease, .{ .view = 7, .buf_id = 2 });
    try roundTrip(FrameRequest, .{ .view = 7, .flags = 0 });
    try roundTrip(FrameRepaint, .{ .view = 7, .token = 41 });
    try roundTrip(EvFrameRepainted, .{ .view = 7, .token = 41, .outcome = @intFromEnum(RepaintOutcome.painted) });
    try roundTrip(ViewMaxFps, .{ .view = 7, .fps = 144 });
    try roundTrip(EvLoad, .{ .view = 7, .state = 2, .url = "about:blank" });
    try roundTrip(EvLoadError, .{ .view = 7, .code = -105, .url = "http://x/", .msg = "NAME_NOT_RESOLVED" });
    try roundTrip(EvLoadRetry, .{ .view = 7, .code = -21, .url = "http://x/", .msg = "ERR_NETWORK_CHANGED" });
    try roundTrip(EvTitle, .{ .view = 7, .title = "hello" });
    try roundTrip(EvFavicon, .{ .view = 7, .url = "http://x/favicon.ico" });
    try roundTrip(EvScroll, .{ .view = 3, .x = 0, .y = 1840 });
    try roundTrip(ScrollTo, .{ .view = 3, .x = 12, .y = -1 });
    try roundTrip(EvNavState, .{ .view = 7, .can_back = 1, .can_fwd = 0, .loading = 0, .url = "http://x/" });
    try roundTrip(EvPopupRequest, .{ .view = 7, .url = "http://x/p", .disposition = 0, .user_gesture = 1 });
    try roundTrip(EvPopupRequest, .{ .view = 7, .url = "http://x/p", .disposition = 2, .user_gesture = 0 });
    try roundTrip(EvCursor, .{ .view = 7, .cursor = 1 });
    try roundTrip(EvConsole, .{ .view = 7, .level = 2, .msg = "boom" });
    try roundTrip(EvCrashed, .{ .view = 7 });
    try roundTrip(EvPageHung, .{ .view = 7, .hung = 1 });
    try roundTrip(PageHungAnswer, .{ .view = 7, .stop = 1 });
    try roundTrip(LoginWatch, .{ .view = 7, .on = 1 });
    const visits = [_]navhistory.Visit{ .{ .url = "https://a.example/", .title = "A" }, .{ .url = "https://b.example/" } };
    inline for (.{ NavHistorySet, EvNavHistory }) |T| {
        const gpa = std.testing.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodePayload(gpa, &out, T{ .view = 7, .at = 1, .visits = &visits });
        const got = try T.decodeAlloc(out.items, gpa);
        defer gpa.free(got.visits);
        try std.testing.expectEqual(@as(u16, 1), got.at);
        try std.testing.expectEqualStrings("A", got.visits[0].title);
        try std.testing.expectEqualStrings("https://b.example/", got.visits[1].url);
        try std.testing.expectError(error.Truncated, T.decodeAlloc(out.items[0 .. out.items.len - 1], gpa));
    }
    try roundTrip(EvLoginUsed, .{ .view = 7, .origin = "https://a.example", .login = "jo", .password = "p" });
    try roundTrip(Find, .{ .view = 7, .forward = 1, .match_case = 0, .find_next = 0, .text = "needle" });
    try roundTrip(FindStop, .{ .view = 7, .clear_selection = 1 });
    try roundTrip(SetZoom, .{ .view = 7, .level_x100 = -300 });
    try roundTrip(EvFindResult, .{ .view = 7, .count = 12, .active = 3, .final = 1 });
    try roundTrip(EvContextMenu, .{
        .view = 7,
        .x = 40,
        .y = 220,
        .flags = ctx_flag_link,
        .link_url = "https://example.com/a",
    });
    try roundTrip(EvContextMenu, .{
        .view = 7,
        .x = 40,
        .y = 220,
        .flags = ctx_flag_link | ctx_flag_image | ctx_flag_selection,
        .link_url = "https://example.com/a",
        .src_url = "https://example.com/a.png",
        .selection_text = "picked words",
    });
}

test "EvContextMenu: optional trailing fields absent reads as empty" {
    // A pre-extension helper's payload ends after link_url; the
    // decoder must answer "" for both trailing strings, never
    // error.Truncated (the optional-trailing-field rule).
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try putU32(gpa, &out, 7);
    try putI32(gpa, &out, 40);
    try putI32(gpa, &out, 220);
    try putU8(gpa, &out, ctx_flag_link);
    try putStr(gpa, &out, "https://example.com/a");
    const ev = try decode(EvContextMenu, out.items);
    try std.testing.expectEqualStrings("https://example.com/a", ev.link_url);
    try std.testing.expectEqualStrings("", ev.src_url);
    try std.testing.expectEqualStrings("", ev.selection_text);
}

test "round-trip: tls and permission frames" {
    try roundTrip(EvCertError, .{
        .view = 7,
        .code = -202,
        .url = "https://self-signed.example/",
        .host = "self-signed.example",
        .msg = "CERT_AUTHORITY_INVALID",
        .subject = "self-signed.example",
        .issuer = "self-signed.example",
        .fingerprint = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
    });
    try roundTrip(CertDecision, .{ .view = 7, .proceed = 1 });
    try roundTrip(EvPermission, .{
        .view = 7,
        .prompt = 0xdead_beef_0000_0001,
        .origin = "https://example.com",
        .types = perm_camera | perm_microphone,
    });
    try roundTrip(PermissionDecision, .{ .view = 7, .prompt = 0xdead_beef_0000_0001, .allow = 0 });
}

test "round-trip: federated sign-in frames keep every account and refuse a cut list" {
    const gpa = std.testing.allocator;
    try roundTrip(FedcmDecision, .{ .view = 7, .dialog = 3, .action = @intFromEnum(FedcmAct.select), .account = 1 });
    try roundTrip(EvFedcmClosed, .{ .view = 7, .dialog = 3 });
    const accounts = [_]FedcmAccount{
        .{ .name = "Alice Example", .email = "alice@idp.test", .given_name = "Alice", .picture_url = "", .idp = "https://idp.test/config.json", .terms_url = "https://rp.test/tos", .privacy_url = "https://rp.test/pp", .flags = fedcm_account_new },
        .{ .name = "Bob", .email = "bob@idp.test", .given_name = "", .picture_url = "https://idp.test/b.png", .idp = "https://idp.test/config.json", .terms_url = "", .privacy_url = "", .flags = 0 },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, EvFedcmDialog{ .view = 7, .dialog = 3, .kind = @intFromEnum(FedcmKind.accounts), .title = "Sign in to rp.test", .subtitle = "", .accounts = &accounts });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.ev_fedcm_dialog, frame.tag);
    const got = try EvFedcmDialog.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.accounts);
    try std.testing.expectEqual(@as(u32, 3), got.dialog);
    try std.testing.expectEqualStrings("Sign in to rp.test", got.title);
    try std.testing.expectEqual(@as(usize, 2), got.accounts.len);
    try std.testing.expectEqualStrings("alice@idp.test", got.accounts[0].email);
    try std.testing.expectEqual(fedcm_account_new, got.accounts[0].flags);
    try std.testing.expectEqualStrings("https://idp.test/b.png", got.accounts[1].picture_url);
    try std.testing.expectError(error.Truncated, EvFedcmDialog.decodeAlloc(frame.payload[0 .. frame.payload.len - 1], gpa));
}

test "round-trip: download frames" {
    try roundTrip(DownloadDecide, .{ .view = 7, .id = 41, .path = "report.pdf", .stage = 1 });
    try roundTrip(EvDownloadProgress, .{ .view = 7, .id = 41, .received = 3, .total = 0, .done = 0, .failed = 1, .path = "/tmp/sketerm-webdl-test", .interrupt_reason = 3 });
    try roundTrip(EvDownloadOffer, .{
        .view = 7,
        .id = 41,
        .total = 5_000_000_000,
        .url = "https://example.com/big.iso",
        .name = "big.iso",
        .mime = "application/octet-stream",
    });
    try roundTrip(EvDownloadOffer, .{ .view = 7, .id = 42, .total = 0, .url = "data:,x", .name = "x", .mime = "" });
    try roundTrip(DownloadDecide, .{ .view = 7, .id = 41, .path = "/home/x/Downloads/big.iso" });
    try roundTrip(DownloadDecide, .{ .view = 7, .id = 41, .path = "" });
    try roundTrip(UploadArm, .{ .view = 7, .req = 3, .paths = "/home/x/id front.png\x00/home/x/id-back.png" });
    try roundTrip(UploadArm, .{ .view = 7, .req = 4, .paths = "" });
    try roundTrip(EvUpload, .{ .view = 7, .req = 3, .outcome = upload_answered, .multiple = 1, .count = 2 });
    try roundTrip(EvUpload, .{ .view = 7, .req = 4, .outcome = upload_failed, .multiple = 0, .count = 0 });
    try roundTrip(EvUpload, .{ .view = 7, .req = 0, .outcome = upload_unanswered, .multiple = 1, .count = 0 });
    try roundTrip(UploadWatch, .{ .view = 7, .enabled = 1 });
    try roundTrip(UploadArm, .{ .view = 7, .req = upload_req_observer | 2, .paths = "/home/x/a.png", .chooser = 5 });
    try roundTrip(EvUpload, .{ .view = 7, .req = 0, .outcome = upload_unanswered, .multiple = 0, .count = 0, .chooser = 5 });
    try roundTrip(UploadStage, .{ .view = 7, .req = upload_req_observer | 3, .count = 2 });
    try roundTrip(EvUploadStaged, .{ .view = 7, .req = upload_req_observer | 3, .dir = "/tmp/sketerm-webup-abc123" });
    try roundTrip(EvUploadStaged, .{ .view = 7, .req = 9, .dir = "" });
    try roundTrip(EvDownloadProgress, .{
        .view = 7,
        .id = 41,
        .received = 1_234_567_890_123,
        .total = 5_000_000_000_000,
        .done = 0,
        .failed = 0,
    });
    try roundTrip(EvDownloadProgress, .{ .view = 7, .id = 41, .received = 10, .total = 10, .done = 1, .failed = 0 });
    try roundTrip(EvDownloadProgress, .{ .view = 7, .id = 41, .received = 3, .total = 0, .done = 0, .failed = 1 });
    try roundTrip(DownloadCancel, .{ .view = 7, .id = 41 });
    try roundTrip(DownloadStart, .{ .view = 7, .req = 9, .url = "https://example.com/big.iso" });
    try roundTrip(EvDownloadOffer, .{
        .view = 7,
        .id = 43,
        .total = 12,
        .url = "https://example.com/asked-for.bin",
        .name = "asked-for.bin",
        .mime = "",
        .req = 9,
    });
}

// The download offer grows the same way `ev_popup_request` does: a
// helper that predates `download_start` sends six fields, and a client
// built with seven must read that as "the page started this one"
// (req = 0) rather than as a truncated frame it drops — dropping it is
// how a download ends up held forever with nothing on disk.
test "an ev_download_offer without the trailing req still decodes" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    try putU32(gpa, &out, 7);
    try putU32(gpa, &out, 41);
    try putU64(gpa, &out, 0);
    try putStr(gpa, &out, "https://example.com/x.bin");
    try putStr(gpa, &out, "x.bin");
    try putStr(gpa, &out, "");
    const ev = try decode(EvDownloadOffer, out.items);
    try std.testing.expectEqual(@as(u32, 0), ev.req);
    try std.testing.expectEqualStrings("x.bin", ev.name);
}

test "legacy download decisions and progress default staging and errors" {
    const a = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try putU32(a, &bytes, 7);
    try putU32(a, &bytes, 41);
    try putStr(a, &bytes, "/tmp/file.bin");
    const decision = try decode(DownloadDecide, bytes.items);
    try std.testing.expectEqual(@as(u8, 0), decision.stage);
    bytes.clearRetainingCapacity();
    try putU32(a, &bytes, 7);
    try putU32(a, &bytes, 41);
    try putU64(a, &bytes, 10);
    try putU64(a, &bytes, 10);
    try putU8(a, &bytes, 1);
    try putU8(a, &bytes, 0);
    const progress = try decode(EvDownloadProgress, bytes.items);
    try std.testing.expectEqual(@as(u32, 0), progress.req);
    try std.testing.expectEqualStrings("", progress.path);
    try std.testing.expectEqual(@as(i32, 0), progress.interrupt_reason);
}

test "a sem_eval without the trailing max_str decodes as the serializer default" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    try putU32(gpa, &out, 7);
    try putU8(gpa, &out, eval_flag_await);
    try putU32(gpa, &out, 5000);
    try putText(gpa, &out, .{ .s = "1+1" });
    const ev = try decode(SemEval, out.items);
    try std.testing.expectEqual(@as(u32, 0), ev.max_str);
    try std.testing.expectEqualStrings("1+1", ev.code.s);
    try roundTrip(SemEval, .{ .view = 7, .flags = 0, .timeout_ms = 5000, .code = .{ .s = "1+1" }, .max_str = 60_000 });
}

test "generic decode: defaulted fields are optional trailers, a partial one is truncated" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // A V1 stream_open: three fields, every trailer at its default.
    try putU32(gpa, &out, 7);
    try putU32(gpa, &out, 9);
    try putU8(gpa, &out, 1);
    const v1 = try decode(StreamOpen, out.items);
    try std.testing.expectEqual(StreamEncoding.raw, v1.encoding);
    try std.testing.expectEqualStrings("", v1.codecs);
    try std.testing.expectEqual(@as(u8, 0), v1.popups);
    // An encoding byte this build does not name still decodes (non-exhaustive enum).
    try putU8(gpa, &out, 7);
    const newer = try decode(StreamOpen, out.items);
    try std.testing.expectEqual(@as(u8, 7), @intFromEnum(newer.encoding));
    try std.testing.expectEqualStrings("", newer.codecs);
    // Half of the codecs length prefix is a broken frame, not an absent field.
    try putU8(gpa, &out, 3);
    try std.testing.expectError(error.Truncated, decode(StreamOpen, out.items));
}

// The one growable frame on this wire: a helper that predates the
// gesture flag sends three fields, and a client built with four must
// read that as "a gesture" rather than as a truncated frame — the
// difference between an old helper behaving as it always did and one
// whose every popup is silently blocked.
test "print frames: the staging fields are optional trailers both ways" {
    const gpa = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    // A new client's request, read by this build: the stage byte lands.
    try encodePayload(gpa, &body, PrintPdf{ .view = 3, .flags = print_flag_background, .paper = 0, .path = "/tmp/a.pdf", .stage = 1 });
    const req = try decode(PrintPdf, body.items);
    try std.testing.expectEqual(@as(u8, 1), req.stage);
    try std.testing.expectEqualStrings("/tmp/a.pdf", req.path);
    // An OLD client's request stops at the path: no stage, no error.
    body.clearRetainingCapacity();
    try putU32(gpa, &body, 3);
    try putU8(gpa, &body, 0);
    try putU8(gpa, &body, 0);
    try putStr(gpa, &body, "/tmp/b.pdf");
    try std.testing.expectEqual(@as(u8, 0), (try decode(PrintPdf, body.items)).stage);
    // An OLD helper's answer has no staged path.
    body.clearRetainingCapacity();
    try putU32(gpa, &body, 3);
    try putU8(gpa, &body, 1);
    try putStr(gpa, &body, "/tmp/b.pdf");
    const old = try decode(EvPrintPdfDone, body.items);
    try std.testing.expectEqualStrings("", old.staged);
    // A new helper's answer carries it.
    body.clearRetainingCapacity();
    try encodePayload(gpa, &body, EvPrintPdfDone{ .view = 3, .ok = 1, .path = "/tmp/a.pdf", .staged = "/tmp/sketerm-webpdf-x" });
    try std.testing.expectEqualStrings("/tmp/sketerm-webpdf-x", (try decode(EvPrintPdfDone, body.items)).staged);
}

test "an ev_popup_request without the trailing gesture byte still decodes" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    // Hand-built in the OLD layout: [view][url][disposition], no more.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try putU32(gpa, &body, 7);
    try putStr(gpa, &body, "http://x/p");
    try putU8(gpa, &body, 1);
    try putU32(gpa, &buf, @intCast(body.items.len + 1));
    try putU8(gpa, &buf, @intFromEnum(Tag.ev_popup_request));
    try buf.appendSlice(gpa, body.items);

    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    const got = try decode(EvPopupRequest, frame.payload);
    try std.testing.expectEqualStrings("http://x/p", got.url);
    try std.testing.expectEqual(@as(u8, 1), got.disposition);
    try std.testing.expectEqual(@as(u8, 1), got.user_gesture);
}

test "round-trip: container/context frames" {
    try roundTrip(ContextCreate, .{
        .id = 3,
        .ephemeral = 1,
        .name = "Work",
        .proxy = "socks5://127.0.0.1:19180",
    });
    try roundTrip(ContextCreate, .{ .id = 4, .ephemeral = 0, .name = "", .proxy = "" });
    try roundTrip(ContextDestroy, .{ .id = 3 });
    try roundTrip(EvViewCreateFailed, .{ .view = 7, .context = 3, .reason = "requested browser context does not exist" });
}

test "round-trip: webext frames" {
    try roundTrip(WebextSet, .{ .id = "abc123", .dir = "/home/x/.local/share/sketerm/webext/abc123", .enabled = 1 });
    try roundTrip(WebextSet, .{ .id = "abc123", .dir = "", .enabled = 0 });
    try roundTrip(WebextInstallPrepare, .{ .req = 7, .id = "abc123", .dir = "/tmp/.abc123.stage", .version = "2" });
    try roundTrip(EvWebextInstallPrepared, .{ .req = 7, .id = "abc123", .ok = 1, .err = "" });
    try roundTrip(WebextInstallCommit, .{ .req = 7, .id = "abc123", .dir = "/data/abc123", .version = "2", .enabled = 1 });
    try roundTrip(EvWebextInstallCommitted, .{ .req = 7, .id = "abc123", .ok = 0, .err = "refused" });
    try roundTrip(WebextRemove, .{ .id = "abc123" });
    try roundTrip(WebextListReq, .{});
    try roundTrip(EvWebextState, .{
        .id = "abc123",
        .name = "uBlock Origin",
        .version = "1.0",
        .enabled = 1,
        .ok = 1,
        .err = "",
    });
    try roundTrip(EvWebextState, .{ .id = "bad", .name = "", .version = "", .enabled = 0, .ok = 0, .err = "bad manifest" });
    try roundTrip(WebextTabs, .{ .tabs_json = "[]" });
    try roundTrip(WebextTabs, .{
        .tabs_json =
        \\[{"id":3,"view":1,"windowId":0,"index":0,"active":true,"focusedWindow":true,"url":"https://a.test/","title":"A","loading":false}]
        ,
    });
    try roundTrip(EvWebextActions, .{ .view = 7, .actions_json = "[{\"id\":\"ext\"}]" });
    try roundTrip(WebextActionActivate, .{
        .view = 7,
        .id = "ext",
        .popup_view = WEBEXT_POPUP_VIEW_BASE + 1,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1500,
    });
    try roundTrip(EvWebextPopup, .{
        .owner_view = 7,
        .popup_view = WEBEXT_POPUP_VIEW_BASE + 1,
        .state = webext_popup_opened,
        .detail = "sketerm-extension://0123456789abcdef/popup.html",
    });
    try roundTrip(EvWebextOpenPopup, .{ .view = 7, .id = "action@example", .req = 19 });
    try roundTrip(WebextOpenPopupResult, .{ .view = 7, .id = "action@example", .req = 19, .ok = 1, .detail = "" });
    try roundTrip(WebextWreqStatsReq, .{});
    try roundTrip(EvWebextWreqStats, .{
        .id = "abc123",
        .matched = 900,
        .held = 120,
        .cancelled = 40,
        .redirected = 3,
        .headers_modified = 7,
        .headers_received_dropped = 2,
        .timed_out = 1,
        .failed_open = 1,
        .us_p50 = 640,
        .us_p95 = 1900,
        .us_max = 20_000,
        .samples = 120,
    });
}

test "round-trip: semantic layer frames" {
    try roundTrip(SemSnapshotReq, .{ .view = 7, .mode = 1, .detail = 2, .scope = 0 });
    try roundTrip(SemSnapshot, .{
        .view = 7,
        .doc_gen = 3,
        .rev = 12,
        .kind = @intFromEnum(SnapKind.delta),
        .payload = .{ .s = "delta rev 11->12\n~ [4] button \"Go\"\n" },
    });
    try roundTrip(SemAction, .{
        .view = 7,
        .id = 4,
        .action = @intFromEnum(SemAct.set_value),
        .arg = "hello",
    });
    try roundTrip(SemActResult, .{ .view = 7, .id = 4, .ok = 1, .msg = "click at 40,20" });
    try roundTrip(SemExpand, .{ .view = 7, .id = 4, .off = 160, .len = 4096 });
    try roundTrip(SemExpandResult, .{ .view = 7, .id = 4, .off = 160, .text = "the rest of it" });
    try roundTrip(SemExpandResult, .{ .view = 7, .id = 4, .off = 160, .text = "the rest of it", .total = 9000 });
    try roundTrip(SemQueryReq, .{ .view = 7, .kind = @intFromEnum(SemQuery.subtree), .arg = "4" });
    try roundTrip(SemQueryResult, .{ .view = 7, .payload = .{ .s = "query subtree [4]\n" } });
    try roundTrip(SemRead, .{ .view = 7 });
    try roundTrip(SemReadResult, .{ .view = 7, .markdown = .{ .s = "# Heading\n\ntext\n" } });
    try roundTrip(SemReadIds, .{ .view = 7 });
    const entities = [_]ReaderEntity{
        .{ .id = 4, .guard = 44, .kind = "heading", .text = "Heading", .url = "" },
        .{ .id = 9, .guard = 99, .kind = "link", .text = "Next", .url = "https://example.test/next" },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try encode(std.testing.allocator, &buf, SemReadIdsResult{
        .view = 7,
        .doc_gen = 3,
        .rev = 12,
        .markdown = .{ .s = "# Heading\n\n[Next](https://example.test/next)\n" },
        .entities = &entities,
    });
    var reader = Reader.init(buf.items);
    const rich_frame = (try reader.next()).?;
    const rich = try SemReadIdsResult.decodeAlloc(rich_frame.payload, std.testing.allocator);
    defer std.testing.allocator.free(rich.entities);
    try std.testing.expectEqual(@as(u32, 3), rich.doc_gen);
    try std.testing.expectEqualStrings("# Heading\n\n[Next](https://example.test/next)\n", rich.markdown.s);
    try std.testing.expectEqual(@as(usize, 2), rich.entities.len);
    try std.testing.expectEqual(@as(u32, 9), rich.entities[1].id);
    try std.testing.expectEqual(@as(u64, 99), rich.entities[1].guard);
    try std.testing.expectEqualStrings("https://example.test/next", rich.entities[1].url);
    try roundTrip(SemActGuarded, .{
        .view = 7,
        .doc_gen = 3,
        .rev = 12,
        .id = 9,
        .guard = 99,
        .action = @intFromEnum(SemAct.click),
        .arg = "",
    });
    try roundTrip(SemRequest, .{
        .request = 41,
        .kind = @intFromEnum(Tag.sem_read_ids),
        .payload = .{ .s = "request bytes" },
    });
    try roundTrip(SemResult, .{
        .request = 41,
        .kind = @intFromEnum(Tag.sem_read_ids_result),
        .payload = .{ .s = "result bytes" },
    });
    try roundTrip(SemEval, .{
        .view = 7,
        .flags = eval_flag_await,
        .timeout_ms = 5000,
        .code = .{ .s = "document.title" },
    });
    try roundTrip(SemEvalResult, .{ .view = 7, .ok = 1, .json = .{ .s = "{\"value\":\"x\"}" } });
}

test "round-trip: a11y frames" {
    try roundTrip(A11yEnable, .{ .view = 7, .enabled = 1 });
    try roundTrip(EvA11yTree, .{
        .view = 7,
        .root_id = 1,
        .node_id_to_clear = 0,
        .focus_id = 4,
        .nodes = .{ .s = "" },
    });
    try roundTrip(EvA11yLoc, .{ .view = 7, .locs = .{ .s = "" } });
    try roundTrip(EvA11yEvent, .{ .view = 7, .id = 4, .event = "focus" });
    try roundTrip(EvA11yCaret, .{
        .view = 7,
        .anchor_id = 4,
        .anchor_offset = 2,
        .focus_id = 4,
        .focus_offset = 9,
    });
    // A BACKWARD selection: anchor past focus is legal, not an error,
    // so the signed fields must survive rather than clamp.
    try roundTrip(EvA11yCaret, .{
        .view = 7,
        .anchor_id = 9,
        .anchor_offset = 12,
        .focus_id = 4,
        .focus_offset = 0,
    });
}

test "a11y node list round-trips through writer and iterator" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var w = A11yNodeWriter{ .gpa = gpa, .buf = &buf };
    try w.put(.{
        .id = 1,
        .state = ax_busy,
        .x = 0,
        .y = 0,
        .w = 800,
        .h = 600,
        .role = "document",
        .name = "Example page",
        .children = &[_]u32{ 2, 3 },
    });
    try w.put(.{
        .id = 2,
        .state = 0,
        .x = 8,
        .y = 8,
        .w = 200,
        .h = 32,
        .offset_container = 1,
        .role = "heading",
        .name = "Hello",
        .attributes = &[_]A11yAttr{.{ .key = "level", .value = "1" }},
    });
    try w.put(.{
        .id = 3,
        .state = ax_focusable | ax_focused,
        .x = 8,
        .y = 48,
        .w = 80,
        .h = 24,
        .offset_container = 1,
        .role = "button",
        .name = "Go",
        .value = "",
        .description = "submits the form",
    });
    try std.testing.expectEqual(@as(u32, 3), w.count);

    var it = A11yNodeIter.init(buf.items);
    const n1 = (try it.next()).?;
    try std.testing.expectEqual(@as(u32, 1), n1.id);
    try std.testing.expectEqualStrings("document", n1.role);
    try std.testing.expectEqual(@as(u16, 2), n1.nchildren);
    try std.testing.expectEqual(@as(u32, 2), n1.childAt(0));
    try std.testing.expectEqual(@as(u32, 3), n1.childAt(1));
    const n2 = (try it.next()).?;
    try std.testing.expectEqualStrings("heading", n2.role);
    try std.testing.expectEqualStrings("Hello", n2.name);
    var attrs = n2.attrs();
    const a = (try attrs.next()).?;
    try std.testing.expectEqualStrings("level", a.key);
    try std.testing.expectEqualStrings("1", a.value);
    try std.testing.expectEqual(@as(?A11yAttr, null), try attrs.next());
    const n3 = (try it.next()).?;
    try std.testing.expectEqual(ax_focusable | ax_focused, n3.state);
    try std.testing.expectEqualStrings("submits the form", n3.description);
    try std.testing.expectEqual(@as(u32, 1), n3.offset_container);
    try std.testing.expectEqual(@as(?A11yNode, null), try it.next());

    // A truncated payload is an error, never a read past the buffer.
    var short = A11yNodeIter.init(buf.items[0 .. buf.items.len - 3]);
    _ = try short.next();
    _ = try short.next();
    try std.testing.expectError(error.Truncated, short.next());
}

test "a11y location list round-trips" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try putA11yLoc(gpa, &buf, .{ .id = 4, .offset_container = 1, .x = -2, .y = 300, .w = 80, .h = 24 });
    try putA11yLoc(gpa, &buf, .{ .id = 5, .offset_container = 0, .x = 0, .y = 0, .w = 800, .h = 600 });
    var it = A11yLocIter.init(buf.items);
    const l1 = (try it.next()).?;
    try std.testing.expectEqual(@as(i32, -2), l1.x);
    try std.testing.expectEqual(@as(u32, 1), l1.offset_container);
    const l2 = (try it.next()).?;
    try std.testing.expectEqual(@as(u32, 5), l2.id);
    try std.testing.expectEqual(@as(?A11yLoc, null), try it.next());
}

test "round-trip: interception frames" {
    try roundTrip(InterceptSet, .{ .view = 0, .enabled = 0 });
    try roundTrip(InterceptSet, .{ .view = 7, .enabled = 1 });
    try roundTrip(InterceptStatusReq, .{ .view = 7 });
    try roundTrip(InterceptStatus, .{ .view = 7, .enabled = 1, .rules = 1234, .blocked = 5, .total = 61 });
    try roundTrip(InterceptLogReq, .{ .view = 7, .since = 41, .max = 50 });
}

test "round-trip: intercept_lists path list" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const paths = [_][]const u8{ "/tmp/a.txt", "/home/x/.config/sketerm/filters/easylist.txt" };
    try encode(gpa, &buf, InterceptLists{ .paths = &paths });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.intercept_lists, frame.tag);
    const got = try InterceptLists.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.paths);
    try std.testing.expectEqual(@as(usize, 2), got.paths.len);
    try std.testing.expectEqualStrings(paths[1], got.paths[1]);
}

test "round-trip: intercept_subscribe url list" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const urls = [_][]const u8{
        "https://easylist.to/easylist/easylist.txt",
        "https://secure.fanboy.co.nz/fanboy-annoyance.txt",
    };
    try encode(gpa, &buf, InterceptSubscribe{ .update_hours = 6, .urls = &urls });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.intercept_subscribe, frame.tag);
    const got = try InterceptSubscribe.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.urls);
    try std.testing.expectEqual(@as(u32, 6), got.update_hours);
    try std.testing.expectEqual(@as(usize, 2), got.urls.len);
    try std.testing.expectEqualStrings(urls[0], got.urls[0]);
    try std.testing.expectEqualStrings(urls[1], got.urls[1]);

    // Subscribing to nothing is a legal, meaningful frame: it is how a
    // client says "stop, and drop the caches".
    var b2: std.ArrayList(u8) = .empty;
    defer b2.deinit(gpa);
    try encode(gpa, &b2, InterceptSubscribe{ .update_hours = 0, .urls = &.{} });
    var r2 = Reader.init(b2.items);
    const f2 = (try r2.next()).?;
    const none = try InterceptSubscribe.decodeAlloc(f2.payload, gpa);
    defer gpa.free(none.urls);
    try std.testing.expectEqual(@as(usize, 0), none.urls.len);
    try roundTrip(EvInterceptSubscribeDone, .{
        .serial = 9,
        .active = 4,
        .fetched = 4,
        .updated = 1,
        .failed = 3,
        .rules = 27,
    });
    try std.testing.expectEqual(@as(u8, 0xC4), @intFromEnum(Tag.intercept_subscribe));
    try std.testing.expectEqual(@as(u8, 0xC5), @intFromEnum(Tag.ev_intercept_subscribe_done));
}

test "round-trip: user content sets (0xC0 block)" {
    const gpa = std.testing.allocator;
    // Tag values are append-only wire facts.
    try std.testing.expectEqual(@as(u8, 0xC0), @intFromEnum(Tag.us_script_set));
    try std.testing.expectEqual(@as(u8, 0xC1), @intFromEnum(Tag.us_style_set));

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const scripts = [_]UsScript{
        .{ .id = 3, .source = .{ .s = "// ==UserScript==\n// @name a\n// ==/UserScript==\nx()" } },
        .{ .id = 9, .source = .{ .s = "" } },
    };
    try encode(gpa, &buf, UsScriptSet{ .scripts = &scripts });
    const styles = [_]UsStyle{
        .{ .id = 1, .host = "example.com", .css = .{ .s = "body{color:red}" } },
        .{ .id = 2, .host = "", .css = .{ .s = "*{}" } },
    };
    try encode(gpa, &buf, UsStyleSet{ .styles = &styles });

    var r = Reader.init(buf.items);
    const f1 = (try r.next()).?;
    try std.testing.expectEqual(Tag.us_script_set, f1.tag);
    const got_s = try UsScriptSet.decodeAlloc(f1.payload, gpa);
    defer gpa.free(got_s.scripts);
    try std.testing.expectEqual(@as(usize, 2), got_s.scripts.len);
    try std.testing.expectEqual(@as(u32, 3), got_s.scripts[0].id);
    try std.testing.expectEqualStrings(scripts[0].source.s, got_s.scripts[0].source.s);
    try std.testing.expectEqual(@as(usize, 0), got_s.scripts[1].source.s.len);

    const f2 = (try r.next()).?;
    try std.testing.expectEqual(Tag.us_style_set, f2.tag);
    const got_y = try UsStyleSet.decodeAlloc(f2.payload, gpa);
    defer gpa.free(got_y.styles);
    try std.testing.expectEqual(@as(usize, 2), got_y.styles.len);
    try std.testing.expectEqualStrings("example.com", got_y.styles[0].host);
    try std.testing.expectEqualStrings("body{color:red}", got_y.styles[0].css.s);
    try std.testing.expectEqualStrings("", got_y.styles[1].host);

    // Empty replace-all sets are valid frames (clear everything).
    buf.clearRetainingCapacity();
    try encode(gpa, &buf, UsScriptSet{ .scripts = &.{} });
    var r2 = Reader.init(buf.items);
    const f3 = (try r2.next()).?;
    const got_e = try UsScriptSet.decodeAlloc(f3.payload, gpa);
    defer gpa.free(got_e.scripts);
    try std.testing.expectEqual(@as(usize, 0), got_e.scripts.len);
}

test "round-trip: intercept_log entry list" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const entries = [_]NetEntry{
        .{ .seq = 40, .blocked = 1, .rtype = @intFromEnum(NetResource.image), .done = 1, .status = 0, .dur_ms = 0, .size = 0, .method = "GET", .url = "https://ads.example/px.gif" },
        .{ .seq = 41, .blocked = 0, .rtype = @intFromEnum(NetResource.script), .done = 1, .status = 200, .dur_ms = 12, .size = 4096, .method = "GET", .url = "https://site.example/app.js" },
    };
    try encode(gpa, &buf, InterceptLog{ .view = 7, .next_seq = 42, .entries = &entries });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.intercept_log, frame.tag);
    const got = try InterceptLog.decodeAlloc(frame.payload, gpa);
    defer got.freeDecoded(gpa);
    try std.testing.expect(got.details == null);
    try std.testing.expectEqual(@as(u32, 42), got.next_seq);
    try std.testing.expectEqual(@as(usize, 2), got.entries.len);
    try std.testing.expectEqual(@as(u8, 1), got.entries[0].blocked);
    try std.testing.expectEqualStrings("https://site.example/app.js", got.entries[1].url);
    try std.testing.expectEqual(@as(u16, 200), got.entries[1].status);
}

test "round-trip: cookie sync carries every attribute, values included" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    const ck = SyncCookie{
        .name = "sid",
        .value = "s3cr3t-value",
        .domain = ".site.example",
        .path = "/app",
        .flags = cookie_secure | cookie_httponly | cookie_domain_scoped,
        .same_site = @intFromEnum(SameSite.strict),
        .priority = @intFromEnum(CookiePriority.high),
        .creation_ms = 1_700_000_000_000,
        .last_access_ms = 1_700_000_500_000,
        .expires_ms = 1_800_000_000_000,
    };

    try encode(gpa, &buf, EvCookieChange{
        .context = 0,
        .cause = @intFromEnum(CookieCause.response_header),
        .removed = 0,
        .url = "https://site.example/app/login",
        .cookie = ck,
    });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.ev_cookie_change, frame.tag);
    const got = try decode(EvCookieChange, frame.payload);
    try std.testing.expectEqualStrings("https://site.example/app/login", got.url);
    try std.testing.expectEqual(@as(u8, 0), got.removed);
    // Every attribute survives: a dropped HttpOnly or SameSite is a
    // security regression, a dropped expiry turns a persistent cookie
    // into a session one.
    try std.testing.expectEqualStrings("sid", got.cookie.name);
    try std.testing.expectEqualStrings("s3cr3t-value", got.cookie.value);
    try std.testing.expectEqualStrings(".site.example", got.cookie.domain);
    try std.testing.expectEqualStrings("/app", got.cookie.path);
    try std.testing.expect(got.cookie.flags & cookie_secure != 0);
    try std.testing.expect(got.cookie.flags & cookie_httponly != 0);
    try std.testing.expect(got.cookie.flags & cookie_domain_scoped != 0);
    try std.testing.expect(got.cookie.flags & cookie_session == 0);
    try std.testing.expectEqual(@intFromEnum(SameSite.strict), got.cookie.same_site);
    try std.testing.expectEqual(@intFromEnum(CookiePriority.high), got.cookie.priority);
    try std.testing.expectEqual(@as(u64, 1_700_000_000_000), got.cookie.creation_ms);
    try std.testing.expectEqual(@as(u64, 1_700_000_500_000), got.cookie.last_access_ms);
    try std.testing.expectEqual(@as(u64, 1_800_000_000_000), got.cookie.expires_ms);

    // The apply direction is the same record with a target context.
    buf.clearRetainingCapacity();
    try encode(gpa, &buf, CookieApply{
        .req = 91,
        .context = EPHEMERAL_CTX_BASE + 3,
        .remove = 1,
        .url = "https://site.example/app",
        .cookie = ck,
    });
    var r2 = Reader.init(buf.items);
    const f2 = (try r2.next()).?;
    const ap = try decode(CookieApply, f2.payload);
    try std.testing.expectEqual(@as(u32, 91), ap.req);
    try std.testing.expectEqual(EPHEMERAL_CTX_BASE + 3, ap.context);
    try std.testing.expectEqual(@as(u8, 1), ap.remove);
    try std.testing.expectEqualStrings("s3cr3t-value", ap.cookie.value);

    try roundTrip(CookieSyncEnable, .{ .enable = 1 });
    try roundTrip(CookieDumpReq, .{ .req = 4, .context = 0, .cursor = 128 });
    try roundTrip(EvCookieApplyDone, .{ .req = 91, .context = 0, .ok = 0, .reason = "engine-refused" });
    try roundTrip(EvCookieApplyDone, .{ .req = 92, .context = 0, .ok = 1, .reason = "" });
}

test "round-trip: cookie dump pages and reports its own bound" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const cookies = [_]SyncCookie{
        .{
            .name = "a",
            .value = "1",
            .domain = "site.example",
            .path = "/",
            .flags = 0,
            .same_site = @intFromEnum(SameSite.lax),
            .priority = @intFromEnum(CookiePriority.medium),
            .creation_ms = 7,
            .last_access_ms = 8,
            .expires_ms = 0,
        },
        .{
            .name = "b",
            .value = "",
            .domain = ".site.example",
            .path = "/x",
            .flags = cookie_session | cookie_domain_scoped,
            .same_site = @intFromEnum(SameSite.unspecified),
            .priority = @intFromEnum(CookiePriority.low),
            .creation_ms = 0,
            .last_access_ms = 0,
            .expires_ms = 0,
        },
    };
    try encode(gpa, &buf, EvCookieDump{
        .req = 5,
        .context = 0,
        .ok = 1,
        .cursor = 0,
        .next_cursor = 2,
        .more = 1,
        .total = 300,
        .cookies = &cookies,
    });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.ev_cookie_dump, frame.tag);
    const got = try EvCookieDump.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.cookies);
    try std.testing.expectEqual(@as(u32, 300), got.total);
    try std.testing.expectEqual(@as(u8, 1), got.more);
    try std.testing.expectEqual(@as(u32, 2), got.next_cursor);
    try std.testing.expectEqual(@as(usize, 2), got.cookies.len);
    try std.testing.expectEqualStrings("a", got.cookies[0].name);
    try std.testing.expectEqualStrings("", got.cookies[1].value);
    try std.testing.expect(got.cookies[1].flags & cookie_session != 0);

    // An empty final page is a valid frame: it is how a dump ENDS.
    buf.clearRetainingCapacity();
    try encode(gpa, &buf, EvCookieDump{
        .req = 5,
        .context = 0,
        .ok = 1,
        .cursor = 300,
        .next_cursor = 300,
        .more = 0,
        .total = 300,
        .cookies = &.{},
    });
    var r2 = Reader.init(buf.items);
    const f2 = (try r2.next()).?;
    const last = try EvCookieDump.decodeAlloc(f2.payload, gpa);
    defer gpa.free(last.cookies);
    try std.testing.expectEqual(@as(usize, 0), last.cookies.len);
    try std.testing.expectEqual(@as(u8, 0), last.more);
}

test "round-trip: site-data request frames" {
    try roundTrip(CookiesReq, .{ .view = 7, .req = 3, .url = "https://site.example/a" });
    // An empty url means "the view's current address".
    try roundTrip(CookiesReq, .{ .view = 7, .req = 4, .url = "" });
    try roundTrip(CookieDelete, .{ .view = 7, .req = 5, .url = "https://site.example/", .name = "sid" });
    try roundTrip(CookiesClear, .{ .view = 7, .req = 6, .url = "https://site.example/" });
    try roundTrip(SitedataClear, .{
        .view = 7,
        .req = 7,
        .url = "https://site.example/",
        .what = sitedata_cookies | sitedata_storage | sitedata_cache,
    });
    try roundTrip(EvSitedataDone, .{ .view = 7, .req = 7, .ok = 1, .kind = @intFromEnum(SitedataKind.sitedata_clear), .removed = 3, .detail = "cache-whole-context" });
    try roundTrip(EvSitedataDone, .{ .view = 7, .req = 5, .ok = 0, .kind = @intFromEnum(SitedataKind.cookie_delete), .removed = 0, .detail = "" });
    try roundTrip(FlushReq, .{ .token = 41 });
    try roundTrip(EvFlushed, .{ .token = 41 });
}

test "round-trip: ev_cookies entry list carries metadata, never values" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const entries = [_]CookieEntry{
        .{
            .name = "sid",
            .domain = "site.example",
            .path = "/",
            .flags = cookie_secure | cookie_httponly,
            .same_site = @intFromEnum(SameSite.lax),
            .expires_ms = 1_800_000_000_000,
            .value_len = 64,
        },
        .{
            .name = "theme",
            .domain = ".site.example",
            .path = "/app",
            .flags = cookie_session | cookie_domain_scoped,
            .same_site = @intFromEnum(SameSite.unspecified),
            .expires_ms = 0,
            .value_len = 4,
        },
    };
    // `total` is the whole match count, `entries` may be truncated.
    try encode(gpa, &buf, EvCookies{ .view = 7, .req = 9, .ok = 1, .total = 205, .entries = &entries });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.ev_cookies, frame.tag);
    const got = try EvCookies.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.entries);
    try std.testing.expectEqual(@as(u32, 9), got.req);
    try std.testing.expectEqual(@as(u8, 1), got.ok);
    try std.testing.expectEqual(@as(u32, 205), got.total);
    try std.testing.expectEqual(@as(usize, 2), got.entries.len);
    try std.testing.expectEqualStrings("sid", got.entries[0].name);
    try std.testing.expect(got.entries[0].flags & cookie_secure != 0);
    try std.testing.expect(got.entries[0].flags & cookie_session == 0);
    try std.testing.expectEqual(@as(u64, 1_800_000_000_000), got.entries[0].expires_ms);
    try std.testing.expectEqual(@as(u32, 64), got.entries[0].value_len);
    try std.testing.expectEqualStrings(".site.example", got.entries[1].domain);
    try std.testing.expect(got.entries[1].flags & cookie_session != 0);
    try std.testing.expectEqual(@as(u64, 0), got.entries[1].expires_ms);

    // No value field exists to leak: the encoded frame carries the
    // names and scopes and nothing that could be a token.
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, buf.items, "SECRET"));

    // An empty answer is still an answer.
    var buf2: std.ArrayList(u8) = .empty;
    defer buf2.deinit(gpa);
    try encode(gpa, &buf2, EvCookies{ .view = 7, .req = 10, .ok = 1, .total = 0, .entries = &.{} });
    var r2 = Reader.init(buf2.items);
    const f2 = (try r2.next()).?;
    const got2 = try EvCookies.decodeAlloc(f2.payload, gpa);
    defer gpa.free(got2.entries);
    try std.testing.expectEqual(@as(usize, 0), got2.entries.len);
    try std.testing.expectEqual(@as(u32, 0), got2.total);
}

test "netLogJson is one newline-free JSON object" {
    const gpa = std.testing.allocator;
    const entries = [_]NetEntry{
        .{ .seq = 1, .blocked = 1, .rtype = @intFromEnum(NetResource.image), .done = 1, .status = 0, .dur_ms = 0, .size = 0, .method = "GET", .url = "https://ads.example/px.gif" },
        .{ .seq = 2, .blocked = 0, .rtype = @intFromEnum(NetResource.script), .done = 0, .status = 0, .dur_ms = 0, .size = 0, .method = "GET", .url = "https://site.example/a\njs" },
        .{ .seq = 3, .blocked = 0, .rtype = 99, .done = 1, .status = 404, .dur_ms = 7, .size = 11, .method = "POST", .url = "https://site.example/api" },
    };
    const json = try netLogJson(gpa, .{ .view = 1, .next_seq = 4, .entries = &entries }, true);
    defer gpa.free(json);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfScalar(u8, json, '\n'));
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 4), obj.get("next_seq").?.integer);
    const arr = obj.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expect(arr[0].object.get("blocked").?.bool);
    try std.testing.expect(arr[1].object.get("pending").?.bool);
    // An unknown wire type byte renders as "other", not a crash.
    try std.testing.expectEqualStrings("other", arr[2].object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 404), arr[2].object.get("status").?.integer);
}

test "round-trip: net-policy frames" {
    const gpa = std.testing.allocator;

    // A full host-list round trip, at the wire's practical width.
    var names: [64][]const u8 = undefined;
    var name_bufs: [64][16]u8 = undefined;
    for (&names, 0..) |*n, i| n.* = try std.fmt.bufPrint(&name_bufs[i], "h{d}.example", .{i});
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, NetPolicySet{
        .view = 9,
        .serial = 3,
        .flags = NetPolicySet.flag_allow_private,
        .block_types = 1 << @intFromEnum(NetResource.image),
        .allow_schemes = 0b11,
        .max_requests = 500,
        .max_bytes = 10 << 20,
        .max_navigations = 4,
        .deadline_ms = 30_000,
        .allow_top = names[0..64],
        .allow_sub = names[0..2],
    });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.net_policy_set, frame.tag);
    const got = try NetPolicySet.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.allow_top);
    defer gpa.free(got.allow_sub);
    try std.testing.expectEqual(@as(usize, 64), got.allow_top.len);
    try std.testing.expectEqualStrings("h63.example", got.allow_top[63]);
    try std.testing.expectEqual(@as(usize, 2), got.allow_sub.len);
    try std.testing.expectEqual(@as(u64, 10 << 20), got.max_bytes);
    try std.testing.expect(got.flags & NetPolicySet.flag_allow_private != 0);

    try roundTrip(NetPolicyReq, .{ .view = 9 });
    try roundTrip(NetLogReq, .{ .view = 9, .since = 7, .max = 50 });

    var denied: [NREASONS]u32 = @splat(0);
    denied[@intFromEnum(NetReason.sub_host)] = 5;
    denied[@intFromEnum(NetReason.request_cap)] = 2;
    var buf2: std.ArrayList(u8) = .empty;
    defer buf2.deinit(gpa);
    try encode(gpa, &buf2, EvNetPolicy{
        .view = 9,
        .serial = 3,
        .active = 1,
        .exhausted = @intFromEnum(NetReason.request_cap),
        .requests = 500,
        .bytes = 123_456,
        .navigations = 2,
        .ms_left = 0,
        .denied = denied,
    });
    var r2 = Reader.init(buf2.items);
    const f2 = (try r2.next()).?;
    try std.testing.expectEqual(Tag.ev_net_policy, f2.tag);
    const ev = try decode(EvNetPolicy, f2.payload);
    try std.testing.expectEqual(@as(u32, 5), ev.denied[@intFromEnum(NetReason.sub_host)]);
    try std.testing.expectEqual(@intFromEnum(NetReason.request_cap), ev.exhausted);
    try std.testing.expectEqual(@as(u64, 123_456), ev.bytes);
}

test "round-trip: net_log carries the reason the old frame cannot" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const entries = [_]NetEntry2{
        .{ .entry = .{ .seq = 1, .blocked = 1, .rtype = @intFromEnum(NetResource.xhr), .done = 1, .status = 0, .dur_ms = 0, .size = 0, .method = "GET", .url = "https://other.example/x" }, .reason = @intFromEnum(NetReason.sub_host) },
        .{ .entry = .{ .seq = 2, .blocked = 0, .rtype = @intFromEnum(NetResource.document), .done = 1, .status = 200, .dur_ms = 9, .size = 512, .method = "GET", .url = "https://site.example/" }, .reason = @intFromEnum(NetReason.none) },
    };
    try encode(gpa, &buf, NetLog{ .view = 4, .next_seq = 3, .entries = &entries });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.net_log, frame.tag);
    const got = try NetLog.decodeAlloc(frame.payload, gpa);
    defer got.freeDecoded(gpa);
    try std.testing.expectEqual(@as(usize, 2), got.entries.len);
    try std.testing.expectEqual(@intFromEnum(NetReason.sub_host), got.entries[0].reason);
    try std.testing.expectEqualStrings("https://site.example/", got.entries[1].entry.url);

    // The one JSON renderer names the reason; a lifted legacy entry can
    // only ever say filter_list.
    const json = try netLogJson2(gpa, .{ .view = 4, .next_seq = 3, .entries = &entries }, true);
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"reason\":\"sub_host\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"detail\":false") != null);
    const legacy = [_]NetEntry{entries[0].entry};
    const lifted = try netLogJson(gpa, .{ .view = 4, .next_seq = 2, .entries = &legacy }, true);
    defer gpa.free(lifted);
    try std.testing.expect(std.mem.indexOf(u8, lifted, "\"reason\":\"filter_list\"") != null);
}

test "round-trip: net-log-detail rides after the entries and an older peer never sees it" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const entries = [_]NetEntry2{
        .{ .entry = .{ .seq = 5, .blocked = 0, .rtype = @intFromEnum(NetResource.document), .done = 1, .status = 301, .dur_ms = 3, .size = 0, .method = "GET", .url = "http://a.example/old" }, .reason = 0 },
        .{ .entry = .{ .seq = 6, .blocked = 0, .rtype = @intFromEnum(NetResource.document), .done = 1, .status = 200, .dur_ms = 4, .size = 77, .method = "GET", .url = "http://a.example/new" }, .reason = 0 },
        .{ .entry = .{ .seq = 7, .blocked = 0, .rtype = @intFromEnum(NetResource.image), .done = 1, .status = 0, .dur_ms = 1, .size = 0, .method = "GET", .url = "http://a.example/x.png" }, .reason = 0 },
    };
    const details = [_]NetDetail{
        .{ .flags = NetDetail.REDIRECT, .mime = "text/html", .status_text = "Moved Permanently" },
        .{ .prev_seq = 5, .mime = "text/html", .status_text = "OK" },
        .{ .err = -102 },
    };
    try encode(gpa, &buf, NetLog{ .view = 9, .next_seq = 8, .entries = &entries, .details = &details });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    const got = try NetLog.decodeAlloc(frame.payload, gpa);
    defer got.freeDecoded(gpa);
    const d = got.details.?;
    try std.testing.expect(d[0].redirect() and !d[1].redirect());
    try std.testing.expectEqual(@as(u32, 5), d[1].prev_seq);
    try std.testing.expectEqualStrings("Moved Permanently", d[0].status_text);
    try std.testing.expectEqual(@as(i32, -102), d[2].err);
    const json = try netLogJson2(gpa, got, true);
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"redirect\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"prev_seq\":5") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"error\":\"net::ERR_CONNECTION_REFUSED\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"mime\":\"text/html\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\n") == null);

    // The same bytes through an OLDER decoder, which stops after the
    // entries: the trailer is simply never read.
    var cur = Cur{ .buf = frame.payload };
    _ = try cur.readU32();
    _ = try cur.readU32();
    const n = try cur.readU16();
    for (0..n) |_| {
        _ = try readNetEntry(&cur);
        _ = try cur.readU8();
    }
    try std.testing.expect(cur.pos < frame.payload.len);

    // A trailer whose count disagrees with the entries is malformed.
    var bad: std.ArrayList(u8) = .empty;
    defer bad.deinit(gpa);
    try (NetLog{ .view = 9, .next_seq = 8, .entries = entries[0..2], .details = &details }).encodeTo(gpa, &bad);
    try std.testing.expectError(error.Malformed, NetLog.decodeAlloc(bad.items, gpa));

    var nb: [48]u8 = undefined;
    try std.testing.expectEqualStrings("net::ERR_ABORTED", netErrorName(&nb, -3));
    try std.testing.expectEqualStrings("net::ERROR_-999", netErrorName(&nb, -999));
}

test "a url past the log bound is marked url_truncated; an older helper's cut is suspect" {
    const gpa = std.testing.allocator;
    const head = &@as([LOG_URL_MAX]u8, @splat('a'));
    const entries = [_]NetEntry2{
        .{ .entry = .{ .seq = 1, .blocked = 0, .rtype = @intFromEnum(NetResource.document), .done = 1, .status = 302, .dur_ms = 1, .size = 0, .method = "GET", .url = head }, .reason = 0 },
        .{ .entry = .{ .seq = 2, .blocked = 0, .rtype = @intFromEnum(NetResource.document), .done = 1, .status = 200, .dur_ms = 1, .size = 0, .method = "GET", .url = head[0..3000] }, .reason = 0 },
    };
    const details = [_]NetDetail{ .{ .flags = NetDetail.REDIRECT | NetDetail.URL_TRUNCATED }, .{} };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, NetLog{ .view = 1, .next_seq = 3, .entries = &entries, .details = &details });
    var r = Reader.init(buf.items);
    const got = try NetLog.decodeAlloc((try r.next()).?.payload, gpa);
    defer got.freeDecoded(gpa);
    try std.testing.expectEqual(@as(usize, LOG_URL_MAX), got.entries[0].entry.url.len);
    const json = try netLogJson2(gpa, got, true);
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const arr = parsed.value.object.get("entries").?.array.items;
    try std.testing.expect(arr[0].object.get("url_truncated").?.bool);
    try std.testing.expect(arr[0].object.get("redirect").?.bool);
    try std.testing.expect(arr[1].object.get("url_truncated") == null);
    try std.testing.expectEqual(@as(usize, 3000), arr[1].object.get("url").?.string.len);
    // An older helper cut at 256 bytes and flagged nothing.
    const legacy = try netLogJson2(gpa, got, false);
    defer gpa.free(legacy);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, legacy, "\"url_truncated\":true"));
}

test "round-trip: capture_set carries the whole filter, lists clamped not wrapped" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, CaptureSet{
        .view = 5,
        .serial = 2,
        .op = @intFromEnum(CaptureOp.install),
        .upto = 0,
        .types = 0x80,
        .max_body = 1 << 20,
        .max_total = 1 << 26,
        .url_contains = "/pathfinder/",
        .url_regex = "operationName=fetch.*",
        .hosts = &.{ "spotify.com", "spclient.wg.spotify.com" },
        .methods = &.{ "GET", "POST" },
        .mime_prefixes = &.{"application/json"},
    });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.capture_set, frame.tag);
    const got = try CaptureSet.decodeAlloc(frame.payload, gpa);
    defer got.freeLists(gpa);
    try std.testing.expectEqual(@as(u32, 5), got.view);
    try std.testing.expectEqual(CaptureOp.install, @as(CaptureOp, @enumFromInt(got.op)));
    try std.testing.expectEqual(@as(u64, 1 << 26), got.max_total);
    try std.testing.expectEqualStrings("operationName=fetch.*", got.url_regex);
    try std.testing.expectEqual(@as(usize, 2), got.hosts.len);
    try std.testing.expectEqualStrings("spclient.wg.spotify.com", got.hosts[1]);
    try std.testing.expectEqualStrings("POST", got.methods[1]);
    try std.testing.expectEqualStrings("application/json", got.mime_prefixes[0]);

    // A truncated payload is an error, never a read past the frame.
    try std.testing.expectError(error.Truncated, CaptureSet.decodeAlloc(frame.payload[0 .. frame.payload.len - 3], gpa));
    try roundTrip(CaptureListReq, .{ .view = 5, .since = 9, .max = 100, .flags = CaptureListReq.flag_in_flight });
    try roundTrip(CaptureBodyReq, .{ .view = 5, .seq = 41, .part = 1, .offset = 4096, .max = MAX_CAPTURE_CHUNK });
}

test "round-trip: capture_list entries and capture_body chunks" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const long_url = "https://api.example/v1/items?" ++ repeat("q=", 40000);
    const entries = [_]CaptureEntry{.{
        .seq = 41,
        .cursor = 3,
        .rtype = 7,
        .flags = CaptureEntry.flag_complete | CaptureEntry.flag_headers_truncated,
        .status = 200,
        .err = 0,
        .trunc = @intFromEnum(CaptureTrunc.body_cap),
        .req_trunc = 0,
        .body_len = 1 << 20,
        .body_seen = 3 << 20,
        .req_len = 17,
        .req_total = 17,
        .started_ms = 1_790_000_000_000,
        .dur_ms = 120,
        .method = "POST",
        .mime = "application/json",
        .charset = "utf-8",
        // Past u16: a url is Text, so a long query string still frames.
        .url = .{ .s = long_url },
    }};
    try encode(gpa, &buf, CaptureList{
        .view = 5,
        .serial = 2,
        .state = @intFromEnum(CaptureState.active),
        .more = 1,
        .max_body = 1 << 20,
        .max_total = 1 << 26,
        .stored = 1 << 20,
        .in_flight = 2,
        .next_cursor = 3,
        .head_cursor = 5,
        .dropped = .{ 0, 4, 0, 0 },
        .entries = &entries,
    });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.capture_list, frame.tag);
    const got = try CaptureList.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.entries);
    try std.testing.expectEqual(@as(u32, 2), got.in_flight);
    try std.testing.expectEqual(@as(u32, 5), got.head_cursor);
    try std.testing.expectEqual(@as(u32, 4), got.dropped[@intFromEnum(CaptureDrop.total_full)]);
    try std.testing.expectEqual(@as(usize, 1), got.entries.len);
    const e = got.entries[0];
    try std.testing.expectEqual(@as(u32, 41), e.seq);
    try std.testing.expectEqual(@as(u64, 3 << 20), e.body_seen);
    try std.testing.expectEqualStrings(long_url, e.url.s);
    try std.testing.expectEqualStrings("utf-8", e.charset);

    try roundTrip(CaptureBody, .{
        .view = 5,
        .seq = 41,
        .part = 0,
        .found = 1,
        .complete = 1,
        .trunc = 0,
        .total = 9,
        .seen = 9,
        .offset = 0,
        .status = 200,
        .mime = "application/json",
        .charset = "",
        .headers = .{ .s = "[{\"name\":\"content-type\",\"value\":\"application/json\"}]" },
        .data = .{ .s = "{\"a\":[1]}" },
    });
}

test "round-trip: devtools and print-to-pdf frames" {
    try roundTrip(DevToolsShow, .{ .view = 7, .x = 0, .y = 0 });
    try roundTrip(DevToolsShow, .{ .view = 7, .x = 120, .y = -4 });
    try roundTrip(EvDevToolsView, .{ .view = 7, .devtools = ENGINE_VIEW_BASE + 1, .reason = "" });
    try roundTrip(EvDevToolsView, .{ .view = 7, .devtools = 0, .reason = "windowed" });
    try roundTrip(PrintPdf, .{
        .view = 7,
        .flags = print_flag_landscape | print_flag_background | print_flag_css_page_size | print_flag_no_margins,
        .paper = @intFromEnum(Paper.a4),
        .path = "/tmp/page.pdf",
    });
    try roundTrip(EvPrintPdfDone, .{ .view = 7, .ok = 1, .path = "/tmp/page.pdf" });
    try roundTrip(EvPrintPdfDone, .{ .view = 7, .ok = 0, .path = "" });
}

test "a helper-minted devtools id cannot collide with a client-minted one" {
    // Clients allocate from 1 upwards; the helper's range starts far
    // above anything a session reaches.
    try std.testing.expect(ENGINE_VIEW_BASE > 1_000_000);
    try std.testing.expectEqual(@as(?PaperSize, null), paperInches(@intFromEnum(Paper.default)));
    try std.testing.expectEqual(@as(f64, 8.27), paperInches(@intFromEnum(Paper.a4)).?.w);
    // An unknown preset from a newer client is the engine default, not
    // a decode failure.
    try std.testing.expectEqual(@as(?PaperSize, null), paperInches(200));
}

test "a text payload carries more than a str's u16 length" {
    const gpa = std.testing.allocator;
    const big = try gpa.alloc(u8, 200_000);
    defer gpa.free(big);
    @memset(big, 'x');
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, SemSnapshot{
        .view = 1,
        .doc_gen = 1,
        .rev = 1,
        .kind = 0,
        .payload = .{ .s = big },
    });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    const got = try decode(SemSnapshot, frame.payload);
    try std.testing.expectEqual(big.len, got.payload.s.len);
}

test "round-trip: hello_ack capability list" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const caps = [_][]const u8{ CAP_FRAMES_SHM, CAP_INPUT, CAP_NAVIGATION };
    try encode(gpa, &buf, HelloAck{
        .proto = PROTO_VERSION,
        .engine_name = "cef",
        .engine_version = "151",
        .caps = &caps,
    });

    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.hello_ack, frame.tag);
    const got = try HelloAck.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.caps);
    try std.testing.expectEqual(PROTO_VERSION, got.proto);
    try std.testing.expectEqualStrings("cef", got.engine_name);
    try std.testing.expectEqualStrings("151", got.engine_version);
    try std.testing.expectEqual(@as(usize, 3), got.caps.len);
    try std.testing.expectEqualStrings(CAP_INPUT, got.caps[1]);
}

test "round-trip: frame_damage rect list" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const rects = [_]Rect{ .{ .x = 0, .y = 0, .w = 800, .h = 600 }, .{ .x = 4, .y = 8, .w = 16, .h = 32 } };
    try encode(gpa, &buf, FrameDamage{ .view = 1, .buf_id = 5, .gen = 42, .rects = &rects });

    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    const got = try FrameDamage.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.rects);
    try std.testing.expectEqual(@as(u32, 42), got.gen);
    try std.testing.expectEqual(@as(usize, 2), got.rects.len);
    try std.testing.expectEqual(@as(u16, 32), got.rects[1].h);
}

test "reader skips unknown tags" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, EvTitle{ .view = 1, .title = "a" });
    // A frame from a newer peer: an unassigned tag in the a11y block.
    try buf.appendSlice(gpa, &[_]u8{ 3, 0, 0, 0, 0x77, 0xAA, 0xBB });
    try encode(gpa, &buf, EvCrashed{ .view = 2 });

    var r = Reader.init(buf.items);
    const first = (try r.next()).?;
    try std.testing.expectEqual(Tag.ev_title, first.tag);
    const second = (try r.next()).?;
    try std.testing.expectEqual(Tag.ev_crashed, second.tag);
    try std.testing.expectEqual(@as(u32, 2), (try decode(EvCrashed, second.payload)).view);
    try std.testing.expectEqual(@as(?Frame, null), try r.next());
    try std.testing.expectEqual(buf.items.len, r.consumed());
}

test "reader holds back partial frames" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, Navigate{ .view = 1, .url = "https://example.com/" });

    // Every prefix short of the whole frame yields nothing and consumes
    // nothing, so the caller keeps accumulating.
    var cut: usize = 0;
    while (cut < buf.items.len) : (cut += 1) {
        var r = Reader.init(buf.items[0..cut]);
        try std.testing.expectEqual(@as(?Frame, null), try r.next());
        try std.testing.expectEqual(@as(usize, 0), r.consumed());
    }
    var full = Reader.init(buf.items);
    try std.testing.expect((try full.next()) != null);
}

test "truncated payload is an error, not a read past the frame" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, Navigate{ .view = 1, .url = "https://example.com/" });
    // Claim a 4-byte payload for a frame that needs far more.
    var short: [9]u8 = undefined;
    std.mem.writeInt(u32, short[0..4], 5, .little);
    short[4] = @intFromEnum(Tag.navigate);
    @memcpy(short[5..9], buf.items[9..13]);
    var r = Reader.init(&short);
    const frame = (try r.next()).?;
    try std.testing.expectError(error.Truncated, decode(Navigate, frame.payload));

    var bad = Reader.init(&[_]u8{ 0, 0, 0, 0, 1 });
    try std.testing.expectError(error.BadFrame, bad.next());
}

test "outbox drains in order with partial writes" {
    const gpa = std.testing.allocator;
    var ob = Outbox.init(gpa);
    defer ob.deinit();
    try ob.post(EvTitle{ .view = 1, .title = "one" }, null);
    try ob.post(EvCrashed{ .view = 2 }, 7);
    try std.testing.expect(!ob.empty());

    const first = ob.front().?;
    try std.testing.expectEqual(@as(u8, 0), first.nfds);
    ob.advance(1);
    try std.testing.expectEqual(first.bytes.len - 1, ob.front().?.bytes.len);
    ob.advance(first.bytes.len - 1);

    const second = ob.front().?;
    try std.testing.expectEqualSlices(i32, &[_]i32{7}, second.fdSlice());
    ob.advance(second.bytes.len);
    try std.testing.expect(ob.empty());
}

test "inline frame round-trips rects, encodings and pixel payloads" {
    const gpa = std.testing.allocator;
    try roundTrip(FrameMode, .{ .mode = frame_mode_inline });

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const px_a = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const px_b = [_]u8{ 0xAA, 0xBB };
    const rects = [_]InlineRect{
        .{ .x = 0, .y = 0, .w = 2, .h = 1, .enc = inline_enc_raw, .data = &px_a },
        .{ .x = 10, .y = 20, .w = 30, .h = 40, .enc = inline_enc_deflate, .data = &px_b },
    };
    try encode(gpa, &buf, FrameInline{ .view = 7, .gen = 99, .w = 640, .h = 480, .rects = &rects });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.frame_inline, frame.tag);
    const got = try FrameInline.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.rects);
    try std.testing.expectEqual(@as(u32, 99), got.gen);
    try std.testing.expectEqual(@as(u16, 640), got.w);
    try std.testing.expectEqual(@as(usize, 2), got.rects.len);
    try std.testing.expectEqualSlices(u8, &px_a, got.rects[0].data);
    try std.testing.expectEqual(inline_enc_deflate, got.rects[1].enc);
    try std.testing.expectEqual(@as(u16, 40), got.rects[1].h);
    try std.testing.expectEqualSlices(u8, &px_b, got.rects[1].data);

    // Truncated rect list errors instead of reading past the frame.
    try std.testing.expectError(error.Truncated, FrameInline.decodeAlloc(frame.payload[0 .. frame.payload.len - 1], gpa));
}

test "encoded frames round-trip parts, tolerate a newer helper's tail and pin their tags" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(u8, 0xD2), @intFromEnum(Tag.frame_encode));
    try std.testing.expectEqual(@as(u8, 0xD3), @intFromEnum(Tag.frame_encoded));
    try std.testing.expectEqual(@as(u8, 0xD4), @intFromEnum(Tag.frame_ack));
    try std.testing.expectEqualStrings("frames-encoded", Cap.frames_encoded.name());
    try roundTrip(FrameEncode, .{ .view = 3, .codecs = &.{ 2, 1 } });
    try roundTrip(FrameEncode, .{ .view = 3, .codecs = "" });
    try roundTrip(FrameAck, .{ .view = 3, .serial = 1 << 40 });

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const body = [_]u8{ 9, 8, 7 };
    const parts = [_]EncodedPart{
        .{ .kind = encoded_lossless, .x = 4, .y = 5, .w = 6, .h = 7, .data = &body },
        .{ .kind = encoded_video, .x = 0, .y = 0, .w = 640, .h = 480, .data = "" },
    };
    try encode(gpa, &buf, FrameEncoded{ .view = 7, .serial = 12, .gen = 99, .w = 640, .h = 480, .last = 1, .parts = &parts });
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.frame_encoded, frame.tag);
    const got = try FrameEncoded.decodeAlloc(frame.payload, gpa);
    defer gpa.free(got.parts);
    try std.testing.expectEqual(@as(u64, 12), got.serial);
    try std.testing.expectEqual(@as(u8, 1), got.last);
    try std.testing.expectEqual(@as(usize, 2), got.parts.len);
    try std.testing.expectEqualSlices(u8, &body, got.parts[0].data);
    try std.testing.expectEqual(@as(u16, 7), got.parts[0].h);
    try std.testing.expectEqual(encoded_video, got.parts[1].kind);

    try std.testing.expectError(error.Truncated, FrameEncoded.decodeAlloc(frame.payload[0 .. frame.payload.len - 1], gpa));
    // A trailing field from a newer helper is skipped, not an error.
    var longer: std.ArrayList(u8) = .empty;
    defer longer.deinit(gpa);
    try longer.appendSlice(gpa, frame.payload);
    try longer.appendSlice(gpa, &.{ 1, 2, 3 });
    const tail = try FrameEncoded.decodeAlloc(longer.items, gpa);
    defer gpa.free(tail.parts);
    try std.testing.expectEqual(@as(usize, 2), tail.parts.len);
}

test "reader ids extend the semantic family and leave 0xD0 reserved" {
    try std.testing.expectEqual(@as(u8, 0x68), @intFromEnum(Tag.sem_read));
    try std.testing.expectEqual(@as(u8, 0x69), @intFromEnum(Tag.sem_read_result));
    try std.testing.expectEqual(@as(u8, 0x6A), @intFromEnum(Tag.sem_read_ids));
    try std.testing.expectEqual(@as(u8, 0x6B), @intFromEnum(Tag.sem_read_ids_result));
    try std.testing.expectEqual(@as(u8, 0x6C), @intFromEnum(Tag.sem_act_guarded));
    try std.testing.expectEqual(@as(u8, 0x6D), @intFromEnum(Tag.sem_request));
    try std.testing.expectEqual(@as(u8, 0x6E), @intFromEnum(Tag.sem_result));
    try std.testing.expectEqual(@as(u8, 0xD0), @intFromEnum(Tag.frame_mode));
    try std.testing.expectEqual(@as(u8, 0xD1), @intFromEnum(Tag.frame_inline));
    // 0xD2-0xD4 went to the same family (frames-encoded); the rest wait.
    try std.testing.expectEqual(@as(u8, 0xD4), @intFromEnum(Tag.frame_ack));
    for (0xD5..0xD8) |raw| {
        try std.testing.expect(!(@as(Tag, @enumFromInt(raw))).known());
    }
}

test "a correlated semantic request wraps and unwraps losslessly" {
    const gpa = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    const wrapped = try semRequestWrap(gpa, &payload, 42, SemRead{ .view = 7 });
    try std.testing.expectEqual(@as(u32, 42), wrapped.request);
    try std.testing.expectEqual(@intFromEnum(Tag.sem_read), wrapped.kind);
    const frame = semResultUnwrap(.{ .request = 42, .kind = wrapped.kind, .payload = wrapped.payload });
    try std.testing.expectEqual(Tag.sem_read, frame.tag);
    const inner = try decode(SemRead, frame.payload);
    try std.testing.expectEqual(@as(u32, 7), inner.view);
}

test "a dma-buf frame round-trips its planes" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const sent = FrameDmabuf{
        .view = 3,
        .buf_id = 9,
        .gen = 1234,
        .w = 3840,
        .h = 2160,
        .fourcc = 0x34325241, // DRM_FORMAT_ARGB8888
        .modifier = 0x0100000000000005,
        .nplanes = 2,
        .planes = .{
            .{ .stride = 15360, .offset = 0 },
            .{ .stride = 7680, .offset = 33_177_600 },
            .{ .stride = 0, .offset = 0 },
            .{ .stride = 0, .offset = 0 },
        },
    };
    try encode(gpa, &buf, sent);
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectEqual(Tag.frame_dmabuf, frame.tag);
    const got = try FrameDmabuf.decodeFrom(frame.payload);
    try std.testing.expectEqual(sent.modifier, got.modifier);
    try std.testing.expectEqual(sent.fourcc, got.fourcc);
    try std.testing.expectEqual(@as(u8, 2), got.nplanes);
    try std.testing.expectEqual(@as(u32, 15360), got.planes[0].stride);
    try std.testing.expectEqual(@as(u32, 33_177_600), got.planes[1].offset);
    try std.testing.expectEqual(@as(u16, 2160), got.h);
}

test "a dma-buf frame with an impossible plane count is refused" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(gpa, &buf, FrameDmabuf{
        .view = 1,
        .buf_id = 1,
        .gen = 1,
        .w = 8,
        .h = 8,
        .fourcc = 0,
        .modifier = 0,
        .nplanes = 1,
        .planes = @splat(.{ .stride = 32, .offset = 0 }),
    });
    // The plane count sits right after the 8 modifier bytes.
    const n_off = 4 + 1 + 4 + 4 + 4 + 2 + 2 + 4 + 8;
    buf.items[n_off] = 7;
    var r = Reader.init(buf.items);
    const frame = (try r.next()).?;
    try std.testing.expectError(error.BadPlaneCount, FrameDmabuf.decodeFrom(frame.payload));
}

test "one message carries a descriptor per plane, and only on the first write" {
    const gpa = std.testing.allocator;
    var ob = Outbox.init(gpa);
    defer ob.deinit();
    try ob.postFds(EvCrashed{ .view = 1 }, &[_]i32{ 11, 12, 13 });
    const m = ob.front().?;
    try std.testing.expectEqualSlices(i32, &[_]i32{ 11, 12, 13 }, m.fdSlice());
    ob.advance(2);
    try std.testing.expectEqual(@as(u8, 0), ob.front().?.nfds);
    ob.advance(m.bytes.len - 2);
    try std.testing.expect(ob.empty());
    try std.testing.expectError(error.TooManyFds, ob.postFds(EvCrashed{ .view = 1 }, &[_]i32{ 1, 2, 3, 4, 5 }));
}

test "emulation frame is append-only and validates wire values" {
    try std.testing.expectEqual(@as(u8, 0x1A), @intFromEnum(Tag.view_emulation));
    try roundTrip(ViewEmulation, .{ .view = 4, .color_scheme = 2, .reduced_motion = 1, .scale_x1000 = 1500, .scrollbars = 1 });
    try std.testing.expect((ViewEmulation{ .view = 1 }).valid());
    try std.testing.expect(!(ViewEmulation{ .view = 1, .color_scheme = 3 }).valid());
    try std.testing.expect(!(ViewEmulation{ .view = 1, .scale_x1000 = 499 }).valid());
    try std.testing.expect(!(ViewEmulation{ .view = 1, .scrollbars = 3 }).valid());
    // An older client's frame ends before `scrollbars`: it reads as unchanged.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try encodePayload(std.testing.allocator, &bytes, ViewEmulation{ .view = 4, .color_scheme = 2, .scrollbars = 1 });
    const short = try decode(ViewEmulation, bytes.items[0 .. bytes.items.len - 1]);
    try std.testing.expectEqual(@as(u8, 0), short.scrollbars);
    try std.testing.expectEqual(@as(u8, 2), short.color_scheme);
    try std.testing.expectEqualStrings("hide-scrollbars", Cap.hide_scrollbars.name());
    try std.testing.expectEqualStrings("untrusted-web", Cap.untrusted_web.name());
    try std.testing.expectEqualStrings("web-emulation", Cap.web_emulation.name());
    try std.testing.expectEqual(@as(u32, 2), NetPolicySet.flag_untrusted);
    try std.testing.expect(!observerAllows(.view_emulation, true));
}

test "perf frames are a fresh append-only pair with one op vocabulary" {
    try std.testing.expectEqual(@as(u8, 0xA6), @intFromEnum(Tag.perf_req));
    try std.testing.expectEqual(@as(u8, 0xA7), @intFromEnum(Tag.ev_perf_result));
    try std.testing.expectEqualStrings("web-perf", Cap.web_perf.name());
    try std.testing.expectEqualStrings("web-trace", Cap.web_trace.name());
    try std.testing.expectEqual(@as(u8, 4), @intFromEnum(PerfOp.profile_stop));
    try std.testing.expectEqual(@as(u8, 5), @intFromEnum(PerfOp.trace_start));
    try std.testing.expectEqual(@as(u8, 6), @intFromEnum(PerfOp.trace_stop));
    try std.testing.expectEqual(Cap.web_perf, PerfOp.profile_stop.capability());
    try std.testing.expectEqual(Cap.web_trace, PerfOp.trace_start.capability());
    try std.testing.expectEqual(Cap.web_trace, PerfOp.trace_stop.capability());
    try roundTrip(PerfReq, .{ .view = 3, .req = 10, .op = @intFromEnum(PerfOp.trace_start), .arg = TRACE_SELECTOR_STATS, .limit_ms = 30_000 });
    try roundTrip(PerfReq, .{ .view = 3, .req = 9, .op = @intFromEnum(PerfOp.profile_start), .arg = 1000, .limit_ms = 120_000 });
    try roundTrip(EvPerfResult, .{ .view = 3, .req = 9, .op = 4, .ok = 1, .throttle = 400, .paints = 12, .navigations = 1, .text = "auto-stopped", .staged = "/tmp/sketerm-cpuprofile-x" });
    try std.testing.expect(!observerAllows(.perf_req, true));
    try std.testing.expect(!untrustedWithheld(.perf_req));
    // A trace_stop's text is JSON a newer helper may extend: unknown members are skipped, absent ones default.
    const gpa = std.testing.allocator;
    const stop = try std.json.parseFromSlice(TraceStop, gpa, "{\"truncated\":true,\"bytes\":42,\"note\":\"cap\",\"later\":1}", .{ .ignore_unknown_fields = true });
    defer stop.deinit();
    try std.testing.expect(stop.value.truncated);
    try std.testing.expectEqual(@as(u64, 42), stop.value.bytes);
    const bare = try std.json.parseFromSlice(TraceStop, gpa, "{}", .{ .ignore_unknown_fields = true });
    defer bare.deinit();
    try std.testing.expect(!bare.value.truncated);
    // An op this build does not know stays representable, so a helper refuses it instead of failing to decode.
    try std.testing.expect(std.enums.fromInt(PerfOp, 77) != null);
}

test "an untrusted helper refuses the request frames of every capability it withholds" {
    const families = [_]struct { cap: Cap, tags: []const Tag }{
        .{ .cap = .devtools, .tags = &.{.devtools_show} },
        .{ .cap = .clipboard, .tags = &.{.clipboard_read} },
        .{ .cap = .popup_open, .tags = &.{.popup_policy_set} },
        .{ .cap = .downloads, .tags = &.{ .download_decide, .download_cancel } },
        .{ .cap = .download_start, .tags = &.{.download_start} },
        .{ .cap = .userscripts, .tags = &.{ .us_script_set, .us_style_set } },
        .{ .cap = .webext, .tags = &.{ .webext_set, .webext_remove, .webext_list_req, .webext_wreq_stats_req, .webext_install_prepare, .webext_install_commit } },
        .{ .cap = .webext_tabs, .tags = &.{.webext_tabs} },
        .{ .cap = .webext_action, .tags = &.{ .webext_action_activate, .webext_open_popup_result } },
        .{ .cap = .filter_subscribe, .tags = &.{.intercept_subscribe} },
        .{ .cap = .cookie_sync, .tags = &.{ .cookie_sync_enable, .cookie_apply, .cookie_dump_req } },
        .{ .cap = .observe, .tags = &.{ .observe_enable, .observe_subscribe, .observe_control } },
        // A drop hands the page host files and text, like the clipboard.
        .{ .cap = .drag_drop, .tags = &.{.input_drag} },
        // Federated sign-in needs the provider's popup, which this helper never opens.
        .{ .cap = .fedcm, .tags = &.{.fedcm_decision} },
        .{ .cap = .login_watch, .tags = &.{.login_watch} },
    };
    for (families) |f| {
        try std.testing.expect(untrustedWithholdsCap(f.cap));
        for (f.tags) |t| try std.testing.expect(untrustedWithheld(t));
    }
    for ([_]Tag{ .hello, .view_create_url, .navigate, .net_policy_set, .net_log_req, .view_emulation, .sem_snapshot_req, .input_pointer, .context_create, .print_pdf }) |t|
        try std.testing.expect(!untrustedWithheld(t));
    for ([_]Cap{ .untrusted_web, .net_policy, .print_pdf, .print_pdf_staging, .print_pdf_css_page }) |cap|
        try std.testing.expect(!untrustedWithholdsCap(cap));
    // Printing is served staged only: the helper, never the client, names the file it writes.
    try std.testing.expect(untrustedRefusesPrint(.{ .view = 1, .flags = 0, .paper = 0, .path = "/home/u/x.pdf" }));
    try std.testing.expect(!untrustedRefusesPrint(.{ .view = 1, .flags = 0, .paper = 0, .path = "/home/u/x.pdf", .stage = 1 }));
    try roundTrip(EvRequestRefused, .{ .request = @intFromEnum(Tag.devtools_show), .reason = "refused" });
    try std.testing.expectEqual(@as(u8, 0x94), @intFromEnum(Tag.ev_request_refused));
}

test "new refusal counters append to legacy policy accounting" {
    const gpa = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    var denied: [NREASONS]u32 = @splat(0);
    denied[12] = 7;
    try encodePayload(gpa, &payload, EvNetPolicy{ .view = 1, .serial = 3, .active = 1, .exhausted = 0, .requests = 5, .bytes = 6, .navigations = 1, .ms_left = 0, .denied = denied });
    const fresh = try decode(EvNetPolicy, payload.items);
    try std.testing.expectEqual(@as(u32, 7), fresh.denied[12]);
    const appended = (NREASONS - NREASONS_LEGACY) * 4;
    const legacy = try decode(EvNetPolicy, payload.items[0 .. payload.items.len - appended]);
    try std.testing.expectEqual(@as(u32, 5), legacy.requests);
    try std.testing.expectEqual(@as(u32, 0), legacy.denied[12]);
    // Only the shipped lengths decode; no intermediate count ever shipped.
    var cut: usize = 4;
    while (cut < appended) : (cut += 4) {
        const count = NREASONS - cut / 4;
        const cutp = payload.items[0 .. payload.items.len - cut];
        if (std.mem.indexOfScalar(usize, &NREASONS_SHIPPED, count) != null) {
            const older = try decode(EvNetPolicy, cutp);
            try std.testing.expectEqual(@as(u32, 7), older.denied[12]);
            try std.testing.expectEqual(@as(u32, 0), older.denied[count]);
        } else try std.testing.expectError(error.Truncated, decode(EvNetPolicy, cutp));
    }
    try std.testing.expectEqualStrings("redirect_refused", reasonName(.redirect_refused));
    try std.testing.expectError(error.Truncated, decode(EvNetPolicy, payload.items[0 .. payload.items.len - appended + 1]));
    for (std.enums.values(NetReason)) |r| try std.testing.expect(!std.mem.eql(u8, reasonName(r), "unknown"));
    try std.testing.expectEqualStrings("unknown", reasonName(@enumFromInt(NREASONS)));
    try std.testing.expectEqualStrings("url_too_long", reasonName(.url_too_long));
    try std.testing.expectEqualStrings("resolved_private_address", reasonName(.resolved_private_address));
    try std.testing.expectEqualStrings("untrusted_broker", reasonName(.untrusted_broker));
    try std.testing.expectEqualStrings("policy_refused", reasonName(.policy_refused));
    try std.testing.expectEqualStrings("net-policy-ack", Cap.net_policy_ack.name());
    try roundTrip(NetPolicyReq, .{ .view = 1 });
    try roundTrip(NetPolicyReq, .{ .view = 1, .serial = 123 });
}

test "view_screen is a fresh owner-only block and validates its rects" {
    try std.testing.expectEqual(@as(u8, 0xFC), @intFromEnum(Tag.view_screen));
    try std.testing.expectEqualStrings("view-screen", Cap.view_screen.name());
    try std.testing.expectEqualStrings("view-screen-early", Cap.view_screen_early.name());
    const r = ViewScreen{ .view = 3, .screen_x = -1920, .screen_w = 1920, .screen_h = 1080, .avail_x = -1920, .avail_w = 1920, .avail_h = 1080, .window_x = -1920, .window_w = 1280, .window_h = 900, .view_y = 46 };
    try roundTrip(ViewScreen, r);
    try std.testing.expect(r.valid());
    var bad = r;
    bad.view_y = 901;
    try std.testing.expect(!bad.valid());
    bad = r;
    bad.window_w = 0;
    try std.testing.expect(!bad.valid());
    try std.testing.expect(!observerAllows(.view_screen, true));
}

test "a sem_expand_result without the trailing total decodes as unknown" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try putU32(gpa, &out, 7);
    try putU32(gpa, &out, 4);
    try putU32(gpa, &out, 160);
    try putStr(gpa, &out, "older helper");
    const ev = try decode(SemExpandResult, out.items);
    try std.testing.expectEqual(EXPAND_TOTAL_UNKNOWN, ev.total);
    try std.testing.expectEqualStrings("older helper", ev.text);
}
