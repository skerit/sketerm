//! `zig build smoke-web` — end-to-end smoke for `sketerm-web`, the CEF
//! browser helper, and for `src/web/protocol.zig` as a CLIENT (the rig
//! encodes/decodes with the same module the helper speaks). Spawns the
//! helper on a short private socket with an isolated cache dir and
//! drives it through: handshake, painting into a memfd, a trusted
//! click, keyboard text entry, resize (new buffer), popup requests,
//! back/forward navigation state, the whole semantic layer (snapshot
//! with stable ids, mutation delta, trusted sem_act click, expand,
//! cross-navigation id carrying, reader extraction, query, spontaneous
//! churn coalescing with the history-mode replay), a hostile
//! page that tries to forge semantic replies and hijack the command
//! entry point, script evaluation (values, DOM refs, degradation,
//! throws, awaited promises), dropdowns (native <select> by option
//! text and a custom ARIA listbox, both driven with trusted clicks),
//! form validation state in the walk, HiDPI (physical buffers, logical
//! input), adaptive frame pacing (paints above the old 60fps ceiling, a
//! honoured cap, an idle page costing zero paints, the helper's
//! watchdog, input-to-paint latency), TLS interstitials against a real
//! self-signed server on loopback (a HELD request, cancelled, then
//! proceeded), and a clean shutdown on disconnect.
//!
//! Two stages assert what the ENGINE does rather than what the helper
//! does, because both surfaced as surprises: a gestureless
//! `window.open` never reaches the client at all (Chromium's own popup
//! blocker eats it, stage 6b), and an Alloy windowless browser never
//! asks the client for a permission handler (stage 22g). Each fails if
//! that changes, which is exactly when the client-side policy behind
//! it becomes reachable.
//!
//! The certificate stages need `openssl s_server`; a host without one
//! SKIPS them rather than failing, so the rig stays runnable anywhere.
//!
//! No stage asks for frames: the engine paces itself
//! (`externalPacingLatency` in cefhost.zig), paints arrive on its own
//! damage-driven schedule, and the CAP travels as `view_max_fps`. Stage
//! 20 alone sends the retired `frame_request`, as an older client does,
//! to prove it is accepted and costs nothing.
//!
//! The HiDPI stage runs LAST on purpose: its scale changes leave the
//! engine re-laying-out for a while, and running it mid-rig made the
//! popup stage's click miss often enough to matter.
//!
//! Headless by construction: the helper runs CEF with
//! `--ozone-platform=headless`, so no display is needed. Almost no
//! network is touched — every page is a data: URL and the blocked
//! popup target is `example.invalid`, which the helper cancels before
//! any load. The exceptions are the certificate stage, which talks to
//! an openssl server this rig started on LOOPBACK, and the pages that
//! need a real origin (a REAL popup and its opener, stage 6c; cookies),
//! served by loopback HTTP fixtures; nothing leaves the machine there
//! either.

const std = @import("std");
const repeat = @import("util/repeat.zig").repeat;
const builtin = @import("builtin");
const c = @import("c.zig").c;
const unsetEnv = @import("util/env.zig").unset;
const smoke_tls = @import("smoke_tls.zig");
const smoke_pdf = @import("smoke/pdf.zig");
const tcpserver = @import("smoke/tcpserver.zig");
const scriptless = @import("smoke/scriptless.zig");
const rigparts = @import("smoke/parts.zig");
const FedcmFixture = @import("smoke/fedcm_fixture.zig").FedcmFixture;
const unixsock = @import("smoke/unixsock.zig");
const userns = @import("util/userns.zig");
const proto = @import("web/protocol.zig");
const zpool = @import("wlhost/zpool.zig");
const vcodec = @import("wlhost/vcodec.zig");
const frameenc = @import("web/frameenc.zig");
const TokenBucket = @import("util/tokenbucket.zig").TokenBucket;
const mux_wire = @import("mux/wire.zig");
const webhints = @import("web/hints.zig");
const axtree = @import("web/axtree.zig");
const socks5 = @import("ipc/socks5.zig");
const socks5relay = @import("smoke/socks5relay.zig");
const zip = @import("web/webext/zip.zig");
const filtersub = @import("web/filtersub.zig");
const webfilter = @import("web/filter.zig");
const extmanifest = @import("web/webext/manifest.zig");

/// `SKETERM_SMOKE_WEB_CONSOLE=1` echoes every page console message.
/// Off by default because 30-odd stages would drown in Chromium noise;
/// on, it is the only window into a hidden background page.
var g_echo_console = false;

/// One tab as stage 35 describes it to the helper.
const TabSpec = struct {
    id: u32,
    view: u32,
    active: bool = false,
    url: []const u8 = "",
    title: []const u8 = "",
};

const view_id: u32 = 1;
/// The stage-22b view, created directly at a url.
const url_view_id: u32 = 2;
/// The stage-22c view: a page with NO background of its own.
const bare_view_id: u32 = 3;
/// The stage-22d view: discarded and revived.
const discard_view_id: u32 = 4;
/// The stage-28 view. Cookies need a REAL origin: a data: URL has an
/// opaque one and `document.cookie` there stores nothing at all, so
/// this view is the only one in the rig pointed at a loopback server.
const sitedata_view_id: u32 = 8;
/// The cookie stage 31's page sets from its own script.
const cookie_probe = "sk_probe";
const cookie_probe_value = "abcd1234";

/// Stage 41 (cross-instance cookie sync). Two names, because the two
/// OBSERVERS in the helper cover different writes and the stage has to
/// be able to say which one carried which: `sync_hdr_cookie` arrives on
/// a `Set-Cookie` response header, `sync_js_cookie` is written by
/// `document.cookie` and no header ever mentions it.
const sync_hdr_cookie = "sk_sync_hdr";
const sync_hdr_value = "hdr-value-9f3a";
const sync_js_cookie = "sk_sync_js";
const sync_js_value = "js-value-71c2";
/// The synthetic cookie the attribute round trip is measured on: it
/// carries every attribute at a NON-DEFAULT value, so a silently
/// dropped one cannot be mistaken for a default.
const sync_attr_cookie = "sk_sync_attr";
const sync_attr_value = "attr-value-5d10";
const sync_attr_url = "https://sync-attr.example/deep/path";
const sync_attr_domain = "sync-attr.example";
const sync_attr_path = "/deep/path";
/// MEASURED (CEF 151 / Chromium): a cookie expiry is CLAMPED to 400
/// days from now, per Chromium's `kMaxCookieExpirationTime` — a 2100
/// date came back as today plus 400 days, which read as "the expiry
/// was dropped" until it was looked at. The stage therefore asks for
/// 30 days, well inside the cap, so the assertion measures OUR round
/// trip and not the engine's policy.
fn syncAttrExpiresMs() u64 {
    const ms = @import("util/clock.zig").wallMs();
    const base: u64 = if (ms <= 0) 0 else @intCast(ms);
    return base + 30 * 24 * 60 * 60 * 1000;
}
/// Cookies applied to prove the dump PAGES rather than truncating.
const sync_bulk_count: u32 = 140;
const sync_bulk_url = "https://sync-bulk.example/";
const sync_view_a: u32 = 42;

/// Stage-26/27 views, each in its own identity context.
const egress_view_a: u32 = 5;
const egress_view_b: u32 = 6;
const egress_view_c: u32 = 7;
const egress_unknown_view: u32 = 11;
const egress_proxy_fail_view: u32 = 12;
/// The context-0 view a refused route instance must also refuse.
const egress_global_fail_view: u32 = 13;
/// The WebRTC candidate-gathering views (stage 26w): one on a routed
/// helper, one on a direct control.
const webrtc_routed_view: u32 = 15;
const webrtc_direct_view: u32 = 16;
/// The negative-control view on a direct instance (stage 27).
const egress_direct_view: u32 = 14;
/// The saved-profile view on the SOCKS5 instance (stage 26 route).
const egress_saved_view: u32 = 17;

/// Stage-37 views. Both are pointed at the SAME loopback origin in two
/// different containers: origin separation would explain a cookie not
/// crossing, so only one origin can prove the JAR is what separates them.
const jar_view_a: u32 = 9;
const jar_view_b: u32 = 10;
const jar_cookie = "sk_jar37";
const jar_cookie_value = "only-in-a";
/// One document for both containers; the QUERY STRING decides whether it
/// writes the cookie, and the title prefix says which side reported, so
/// the two settles cannot be confused for one another.
const jar_page =
    "<html><head><title>jar</title></head><body>jar" ++
    "<script>var s=location.search.indexOf('set')>=0;" ++
    "if(s)document.cookie=\"" ++ jar_cookie ++ "=" ++ jar_cookie_value ++
    "; path=/; max-age=3600; SameSite=Lax\";" ++
    "document.title=(s?\"jarA:\":\"jarB:\")+document.cookie;</script></body></html>";

/// Pages under test. `#` MUST be percent-encoded inside a data: URL —
/// a raw one starts the fragment and truncates the document.
const red_page = "data:text/html,<body%20style=%22margin:0;background:%23ff0000%22></body>";
const blue_page = "data:text/html,<body%20style=%22margin:0;background:%230000ff%22></body>";
const click_page =
    "data:text/html,<html><body style=\"margin:0\">" ++
    "<button style=\"position:fixed;left:0;top:0;width:100vw;height:100vh;" ++
    "background:%230000ff;border:0\" " ++
    "onclick=\"document.title='result:trusted='+event.isTrusted+" ++
    "'%20x='+event.clientX+'%20y='+event.clientY+'%20detail='+event.detail\">" ++
    "</button></body></html>";

/// A same-document route transition shaped like a client-side app: a
/// trusted link click changes history and replaces enough visible DOM for
/// Chromium's soft-navigation heuristic to report it.
const spa_page =
    "<!doctype html><html><head><title>spa:start</title></head><body>" ++
    "<nav><a id=learn href=/learn>Learn SPA Route</a></nav>" ++
    "<main id=app><h1>SPA Start</h1><p>Initial route content.</p></main>" ++
    "<script>learn.addEventListener('click',function(e){e.preventDefault();" ++
    "history.pushState({},'',this.href);" ++
    "var next=document.createElement('main');next.id='app';" ++
    "var h=document.createElement('h1');h.textContent='SPA Destination';next.appendChild(h);" ++
    "for(var i=0;i<120;i++){var p=document.createElement('p');" ++
    "p.textContent='Destination route content row '+i;next.appendChild(p)}" ++
    "document.getElementById('app').replaceWith(next);" ++
    "document.title='spa:trusted='+e.isTrusted+':'+location.pathname;" ++
    "});</script></body></html>";
/// Served with a CSP that lacks 'unsafe-eval': the spliced-eval lane,
/// the act echoes and the landed-value read all prove out here. The
/// input replaces itself on the first keystroke, the way a framework
/// re-render does, so the commit read must follow focus to the
/// successor and say the control was replaced.
const csp_eval_page =
    "<!doctype html><html><head><title>csp-fix</title></head><body>" ++
    "<a href=\"#x\">CSP Link</a>" ++
    "<input aria-label=\"vfield\" id=f>" ++
    "<script>var swapped=false;" ++
    "document.getElementById('f').addEventListener('input',function(e){" ++
    "if(swapped)return;swapped=true;" ++
    "var el=e.target;var c=el.cloneNode(true);el.replaceWith(c);c.focus();});" ++
    "</script></body></html>";
const csp_header =
    "Content-Security-Policy: script-src 'self' 'unsafe-inline'; object-src 'none'\r\n";
const input_page =
    "data:text/html,<body><input%20id=i%20autofocus%20" ++
    "oninput=%22document.title='typed:'+this.value%22></body>";
/// Opens a popup with NO user interaction behind it — the pop-under
/// case the GUI's default policy blocks. `window.open` from a load
/// handler carries no gesture, which is exactly what the flag says.
const popup_auto_page =
    "data:text/html,<body%20onload=%22window.open('https://auto.invalid/y')%22>auto</body>";

const popup_page =
    "data:text/html,<body%20style=%22margin:0%22>" ++
    "<div%20style=%22width:100vw;height:100vh%22%20" ++
    "onclick=%22window.open('https://example.invalid/x')%22></div></body>";

/// Stage 6c's OPENER, served from a loopback origin because a popup
/// needs a real one (`window.opener`/`postMessage` across two data:
/// documents have nothing to relate). `{s}` is the popup's url. The
/// title is an append-only log joined with `|`, so an earlier state
/// stays a PREFIX of every later one and no transition can be missed
/// between two pumps.
const popup_opener_fmt =
    "<html><head><title>opener:ready</title></head><body style=\"margin:0\">" ++
    "<div id=t style=\"width:100vw;height:100vh;background:#8ff\"></div><script>" ++
    "var log=[];function T(x){{log.push(x);document.title=log.join('|');}}" ++
    "var mode='popup';var url='{s}';" ++
    "document.getElementById('t').onclick=function(){{" ++
    "var p=(mode==='popup')?window.open(url,'sk_pp','popup,width=500,height=600'):window.open(url);" ++
    "T('opened:'+(p?'handle':'null')+':'+mode);}};" ++
    "window.addEventListener('message',function(e){{" ++
    "if(e.data==='hello-from-popup'){{e.source.postMessage('hello-from-opener','*');T('got:popup');}}}});" ++
    "</script></body></html>";

/// Stage 6c's POPUP document: reports its opener, messages it, and
/// logs the reply. It closes only when the stage tells it to.
const popup_child_page =
    "<html><head><title>pp:load</title></head><body style=\"margin:0;background:#f8f\"><script>" ++
    "var log=[];function T(x){log.push(x);document.title=log.join('|');}" ++
    "T('opener:'+(window.opener?'yes':'no'));" ++
    "window.addEventListener('message',function(e){if(e.data==='hello-from-opener')T('roundtrip:ok');});" ++
    "if(window.opener){window.opener.postMessage('hello-from-popup','*');}" ++
    "</script></body></html>";

/// No background, no script, no styling: what a page looks like when it
/// says nothing about its canvas. The engine's own default has to be
/// opaque white, as in every browser — a windowless CEF browser defaults
/// to TRANSPARENT, which reaches a client as (0,0,0,0) and photographs
/// as a uniformly black page.
const bare_page = "data:text/html,<html><body>hi</body></html>";

/// A full-viewport download anchor, so a trusted centre click starts a
/// real engine download without any network: the payload rides a data:
/// url of its own. The bytes are what stage 22j asserts on disk.
const download_bytes = "HELLODOWNLOADBYTES";
const download_page =
    "data:text/html,<body%20style=%22margin:0%22>" ++
    "<a%20download=%22dl.bin%22%20href=%22data:application/octet-stream," ++ download_bytes ++ "%22%20" ++
    "style=%22display:block;width:100vw;height:100vh%22>save</a></body>";

/// Link-hints page: two on-screen links, a button, a disabled button
/// and a link scrolled far out of the viewport.
const hints_page =
    "data:text/html,<html><body>" ++
    "<a%20href=%22https://example.com/alpha%22>Alpha%20Link</a>%20" ++
    "<a%20href=%22https://example.com/beta%22>Beta%20Link</a>%20" ++
    "<button%20id=b>Press</button>%20" ++
    "<button%20disabled>Dead</button>" ++
    "<a%20href=%22https://example.com/far%22%20style=%22position:absolute;top:9000px%22>Far%20Link</a>" ++
    "</body></html>";
/// Stage 22e: both a checkable TITLE and a checkable COLOUR, so a
/// revived view can be shown to have loaded the SAME url again rather
/// than merely to have produced some pixels.
const discard_page =
    "data:text/html,<html><head><title>discard-me</title></head>" ++
    "<body%20style=%22margin:0;background:%2300ff00%22></body></html>";

/// Repaints on every animation frame, i.e. on every begin frame the
/// rig drives — the page whose achieved rate measures the ceiling.
const anim_page =
    "data:text/html,<body%20style=%22margin:0%22><div%20id=d%20style=%22width:100vw;height:100vh%22></div>" ++
    "<script>var%20i=0;function%20f(){i=(i+7)%25256;" ++
    "d.style.background='rgb('+i+',0,0)';requestAnimationFrame(f)}requestAnimationFrame(f);</script></body>";

/// No script, no animation, no caret: once it has painted it must never
/// paint again, however many frames are requested.
const static_page = "data:text/html,<body%20style=%22margin:0;background:%23336699%22>static</body>";

/// Static until it is clicked, then repaints once: the input-to-paint
/// latency probe.
const click_paint_page =
    "data:text/html,<body%20style=%22margin:0;background:%2300ff00%22%20" ++
    "onmousedown=%22document.body.style.background='%23ff00ff'%22>click</body>";

/// Long enough to be clamped at detail=1 (160 chars) so the truncation
/// marker and `sem_expand` have something to work on.
const long_text =
    "Alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu " ++
    "nu xi omicron pi rho sigma tau upsilon phi chi psi omega and then " ++
    "some more filler so that the clamp certainly bites before the end " ++
    "of this paragraph is reached ENDOFLONG";

/// A small form: heading, nav, labelled field, button that mutates one
/// paragraph and reports whether its click was trusted.
const form_page =
    "data:text/html,<html><body>" ++
    "<h1>Semantic Form</h1>" ++
    "<nav><a href=%23a>Alpha</a><a href=%23b>Beta</a><a href=%23c>Gamma</a></nav>" ++
    "<form><label for=n>Name</label><input id=n>" ++
    "<button id=go onclick=\"document.title='clicked:trusted='+event.isTrusted;" ++
    "document.getElementById('lbl').textContent='after'\">Go</button></form>" ++
    "<p id=lbl>before</p><p id=long>" ++ long_text ++ "</p></body></html>";

/// Stage 10b: a horizontally scrolled table whose last column is
/// `position:sticky; right:0` (an "Actions" column), plus a button far
/// below the fold. The sticky button sits at the wrapper's right edge,
/// well off its centre: centring it scrolls the table to its end while
/// the button itself stays put (measured). Each button's title records
/// the scroll state at the moment the trusted click arrived.
const sticky_page =
    "data:text/html,<html><body style=\"margin:0\">" ++
    "<div id=wrap style=\"width:500px;overflow-x:auto\"><table style=\"border-collapse:collapse;white-space:nowrap\"><tr>" ++
    "<td style=\"min-width:1500px\">wide cell</td>" ++
    "<td style=\"position:sticky;right:0;background:white\"><button id=row onclick=\"document.title=" ++
    "'sticky:'+document.getElementById('wrap').scrollLeft+':'+event.isTrusted\">Row Action</button></td>" ++
    "</tr></table></div><div style=\"height:4000px\"></div>" ++
    "<button id=far onclick=\"document.title='far:'+event.isTrusted+':'+(scrollY>0&&'moved'||'still')\">Far Button</button>" ++
    "</body></html>";

/// Two pages sharing a byte-identical nav block: the cross-navigation
/// fingerprint match must carry that block's ids.
const shared_nav =
    "<nav><a href=%23one>One</a><a href=%23two>Two</a><a href=%23three>Three</a>" ++
    "<a href=%23four>Four</a><a href=%23five>Five</a><a href=%23six>Six</a></nav>";
const nav_page_a = "data:text/html,<html><body>" ++ shared_nav ++ "<h1>Alpha Page</h1></body></html>";
const nav_page_b = "data:text/html,<html><body>" ++ shared_nav ++ "<h1>Beta Page</h1></body></html>";

/// A page whose confirmation dialog makes everything else inert
/// (aria-hidden), the way a modal does: the walk stops listing the
/// page while the dialog is up and lists it again afterwards.
const modal_page =
    "data:text/html,<html><head><title>Hosts</title></head><body>" ++
    "<nav id=n><a href=%23a>Dashboard</a><a href=%23b>Hosts</a><a href=%23c>Settings</a></nav>" ++
    "<main id=m><h1>Hosts</h1><button>Delete</button></main>" ++
    "<div id=dlg role=alertdialog aria-label=Confirm style=display:none><p>Delete this host?</p>" ++
    "<button>Cancel</button><button>Confirm</button></div>" ++
    "<script>function openDlg(){n.setAttribute('aria-hidden','true');m.setAttribute('aria-hidden','true');" ++
    "dlg.style.display='block';}function closeDlg(){n.removeAttribute('aria-hidden');" ++
    "m.removeAttribute('aria-hidden');dlg.style.display='none';}</script></body></html>";

const article_page =
    "data:text/html,<html><head><title>Journal</title></head><body>" ++
    "<nav><a href=%23x>Nav One</a><a href=%23y>Nav Two</a></nav>" ++
    "<div hidden><article>Inactive screen. This landmark must not win merely by appearing first.</article></div>" ++
    "<article><h1>Article Heading</h1><p>" ++ long_text ++ "</p>" ++
    "<p>A second paragraph so the extractor has real text density.</p>" ++
    "<figure><img alt='' src='about:blank?diagram'><figcaption>System overview</figcaption></figure>" ++
    "<img alt='' src='about:blank?decoration'>" ++
    "<details><summary>Setup fee?</summary>Hidden fee answer</details>" ++
    "<details open><summary>Monthly fee?</summary>Visible fee answer</details>" ++
    "<table><tr><th>Name</th><th>Type</th></tr><tr><td>local</td><td>Docker</td></tr>" ++
    "<tr><td>remote</td><td>SSH</td></tr></table>" ++
    "<label>Owner <input value=jelle></label>" ++
    "<label>Tier <select><option>Free</option><option selected>Pro</option></select></label>" ++
    "<label><input type=checkbox checked> Enabled</label>" ++
    "<div role=table aria-label=Fleet><div role=row><span role=columnheader>Host</span></div>" ++
    "<div role=row><span role=cell>aria cell</span></div></div></article>" ++
    "</body></html>";

/// A div grid, the shape of a router's device list: no <table>, no role,
/// six identical rows with an Edit each. Row 5's address CONTAINS row
/// 3's, the near-miss that opened the wrong device in the field.
const grid_page =
    "data:text/html,<html><head><title>Grid</title></head><body><h1>Devices</h1>" ++
    "<div style='display:none'><div>Inactive contact panel " ++ long_text ++ "</div></div>" ++
    "<div id=list><div class=hint>Six devices are known</div>" ++
    "<div class=r><div class=c>PC-1</div><div class=c>LAN 1</div><div class=c>10.47.1.1</div><div class=c><button onclick=\"document.title='edit:1'\">Edit</button></div></div>" ++
    "<div class=r><div class=c>PC-2</div><div class=c>LAN 2</div><div class=c>10.47.1.2</div><div class=c><button onclick=\"document.title='edit:2'\">Edit</button></div></div>" ++
    "<div class=r><div class=c>PC-3</div><div class=c>LAN 3</div><div class=c>10.47.1.3</div><div class=c><button onclick=\"document.title='edit:3'\">Edit</button></div></div>" ++
    "<div class=r><div class=c>PC-4</div><div class=c>LAN 4</div><div class=c>10.47.1.4</div><div class=c><button onclick=\"document.title='edit:4'\">Edit</button></div></div>" ++
    "<div class=r><div class=c>PC-5</div><div class=c>LAN 5</div><div class=c>10.47.1.30</div><div class=c><button onclick=\"document.title='edit:5'\">Edit</button></div></div>" ++
    "<div class=r><div class=c>PC-6</div><div class=c>LAN 6</div><div class=c>10.47.1.6</div><div class=c><button onclick=\"document.title='edit:6'\">Edit</button></div></div>" ++
    "</div><div class=note><span>Footer text in a span</span></div></body></html>";

/// The shapes reader mode used to turn into textContent soup: a layout
/// table (Hacker News), a card whose title, read-more and overlay link
/// all name one target, stacked divs, hidden text, a <br> in a heading,
/// a decorative image, a logo <svg> as the <h1>, a labelled field and a
/// menu inside <main>.
const reader_shapes_page =
    "data:text/html,<html><head><title>Shapes</title></head><body><main>" ++
    "<h1><svg role=img aria-label=\"LogoNews\"><title>LogoNews</title></svg></h1>" ++
    "<nav><a href=\"https://ex.test/menu\">MENU-ITEM</a></nav>" ++
    "<h2>Welkom bij<br>de Stad</h2>" ++
    "<p>Visible <span style=\"display:none\">SECRET-HIDDEN</span>text<span aria-hidden=\"true\">ARIA-HIDDEN</span> here.</p>" ++
    // data: so the fixture issues no request: stage 22d reads the first
    // page of the request log and must find its blocked url there.
    "<img src=\"data:image/gif;base64,R0lGODlhAQABAAAAACw=\" alt=\"\">" ++
    "<table><tr><td><table>" ++
    "<tr><td>1.</td><td><a href=\"https://ex.test/vote?id=1\"><div style=\"width:9px;height:9px\"></div></a></td>" ++
    "<td><span><a href=\"https://ex.test/a\">Story A</a> (<a href=\"https://ex.test/from\">ex.test</a>)</span></td></tr>" ++
    "<tr><td colspan=2></td><td>12 points by <a href=\"https://ex.test/user\">alice</a> <a href=\"https://ex.test/item?id=1\">1 hour ago</a> | <a href=\"https://ex.test/item?id=1\">5 comments</a></td></tr>" ++
    "</table></td></tr></table>" ++
    "<ul><li><article><h4>Maak een afspraak</h4><a href=\"https://ex.test/afspraak\">Maak een afspraak</a></article>" ++
    "<a href=\"https://ex.test/afspraak\">Maak een afspraak</a></li></ul>" ++
    "<div>Price 10 EUR<div>Add to cart</div></div>" ++
    "<label for=mail>E-mail</label><input id=mail>" ++
    "<p><a href=\"https://ex.test/p?id=7&utm_source=news&fbclid=abc%23part\">Tracked</a> <a href=\"https://ex.test/q?utm_medium=mail\">Bare</a> " ++
    "<img src=\"data:image/gif;base64,R0lGODlhAQABAAAAACw=?w=1&utm_campaign=x\" alt=\"Flag\"></p>" ++
    "</main></body></html>";

/// Rich reader proof: the only actionable node returned by reader mode
/// changes the title on a trusted click. Its sibling mutation button is
/// outside <article>, so it never appears as a reader entity.
const reader_ids_page =
    "data:text/html,<html><head><title>Reader IDs</title></head><body>" ++
    "<article><h1>Reader Target</h1><p><a id=reader-go role=button href=%23done " ++
    "onclick=\"document.title='reader:trusted='+event.isTrusted;return false\">Activate Reader Target</a></p>" ++
    "<p>Enough article text for useful reader extraction and a stable result.</p></article>" ++
    "<button id=reader-mutate onclick=\"document.getElementById('reader-go').href='%23changed';" ++
    "document.title='reader:mutated'\">Mutate</button></body></html>";

const reader_nav_page =
    "data:text/html,<html><head><title>Reader After Navigation</title></head><body>" ++
    "<article><h1>Reader After Navigation</h1>" ++
    "<p>NAVIGATION-READ-MARKER enough article text to make reader extraction deterministic.</p>" ++
    "</article></body></html>";

/// Dropdowns: a native <select> and a hand-rolled ARIA combobox whose
/// options only exist in the DOM while it is open. The old
/// browser_choose handled both, so web_act set_value must too.
const dropdown_page =
    "data:text/html,<html><body>" ++
    "<label%20for=cty>Country</label>" ++
    "<select%20id=cty%20onchange=%22document.title='native:'+this.value%22>" ++
    "<option%20value=be>Belgium</option><option%20value=nl>Netherlands</option>" ++
    "<option%20value=fr>France</option></select>" ++
    "<div%20id=combo%20role=combobox%20aria-expanded=false%20aria-haspopup=listbox%20tabindex=0" ++
    "%20style=%22border:1px%20solid%20%23000;width:200px;height:30px%22>Pick%20a%20fruit</div>" ++
    "<div%20id=list%20role=listbox%20style=%22display:none%22></div>" ++
    "<p%20id=chosen>none</p>" ++
    "<script>" ++
    "var%20combo=document.getElementById('combo'),list=document.getElementById('list');" ++
    "combo.addEventListener('click',function(ev){" ++
    "if(!ev.isTrusted){document.title='UNTRUSTED';return;}" ++
    "list.style.display='block';combo.setAttribute('aria-expanded','true');" ++
    "list.innerHTML='';" ++
    "['Apple','Banana','Cherry'].forEach(function(t){" ++
    "var%20o=document.createElement('div');o.setAttribute('role','option');" ++
    "o.style.height='24px';o.textContent=t;" ++
    "o.addEventListener('click',function(e2){" ++
    "if(!e2.isTrusted){document.title='UNTRUSTEDOPT';return;}" ++
    "combo.textContent=t;document.getElementById('chosen').textContent=t;" ++
    "list.style.display='none';combo.setAttribute('aria-expanded','false');" ++
    "document.title='picked:'+t;});" ++
    "list.appendChild(o);});});" ++
    "</script></body></html>";

/// Form validation state: required + empty (so :invalid holds), a
/// disabled control, a checked box and a password with a value.
const validation_page =
    "data:text/html,<html><body><form>" ++
    "<label%20for=em>Email</label><input%20id=em%20type=email%20required%20value=nope>" ++
    "<label%20for=pw>Password</label><input%20id=pw%20type=password%20value=hunter22>" ++
    "<label%20for=tos>Terms</label><input%20id=tos%20type=checkbox%20checked>" ++
    "<button%20id=dis%20disabled>Submit</button>" ++
    "</form></body></html>";

/// A page that mutates on its own: each timer tick rebuilds the SAME
/// six rows under fresh DOM nodes and blinks a popup in and out. Twelve
/// ticks per phase (popup ends removed, list content identical), a
/// phase per trusted click, `churn:done<phase>` in the title when one
/// finishes. What the coalescing stage feeds the shadow tree.
const churn_page =
    "data:text/html,<html><body><h1>Churn</h1><ul%20id=list></ul><p>steady</p>" ++
    "<script>" ++
    "var%20phase=0,cycles=0,timer=null;" ++
    "function%20rows(){var%20l=document.getElementById('list');l.innerHTML='';" ++
    "['Alpha%20row%20one','Beta%20row%20two','Gamma%20row%20three','Delta%20row%20four'," ++
    "'Epsilon%20row%20five','Zeta%20row%20six']" ++
    ".forEach(function(t){var%20li=document.createElement('li');li.textContent=t;l.appendChild(li);});}" ++
    "function%20tick(){cycles++;rows();" ++
    "var%20p=document.getElementById('pop');" ++
    "if(p){p.remove();}else{var%20d=document.createElement('div');d.id='pop';" ++
    "d.setAttribute('role','alert');d.textContent='Popup%20flash';document.body.appendChild(d);}" ++
    "if(cycles>=12){clearInterval(timer);timer=null;document.title='churn:done'+phase;}}" ++
    "function%20start(){phase++;cycles=0;timer=setInterval(tick,180);}" ++
    "rows();" ++
    "document.addEventListener('mousedown',function(e){if(e.isTrusted&&!timer)start();});" ++
    "</script></body></html>";

/// A page that attacks the semantic layer from the inside: at parse
/// time (before its own load event) and again after it, it hunts for
/// any reachable transport, tries to post a forged snapshot through
/// every one it finds, and tries to overwrite the command entry point.
/// It reports what it managed through the title; the real DOM below it
/// is what a snapshot must still show.
const attack_page =
    "data:text/html,<html><body><h1>Attack%20Page</h1><p%20id=truth>REALCONTENT</p><script>" ++
    "(function(){" ++
    "var%20names=[\"__sketermSemPost\",\"__sketermSem\",\"__sketermSemCmd\",\"sketermSem\",\"semPost\"];" ++
    // The marker is assembled from halves so that the page's own URL,
    // which every snapshot header echoes, cannot match the assertion.
    "var%20mark=\"FORGED\"+\"MARKER\";" ++
    "var%20forged='{\"op\":\"tree\",\"req\":REQ,\"doc\":424242,\"url\":\"about:'+'forged\",\"nodes\":" ++
    "[{\"id\":1,\"parent\":0,\"role\":\"document\",\"name\":\"'+mark+'\",\"value\":\"\",\"states\":\"\"," ++
    "\"x\":0,\"y\":0,\"w\":0,\"h\":0,\"full\":12}]}';" ++
    "function%20attack(){" ++
    "var%20hit=0,posted=0,slots=0,ovr=0;" ++
    "for(var%20i=0;i<names.length;i++){" ++
    "var%20f=window[names[i]];" ++
    "if(typeof%20f!==\"undefined\")hit++;" ++
    "if(typeof%20f===\"function\"){try{f(forged.replace(\"REQ\",\"0\"));posted++;}catch(e){}}" ++
    "if(f&&typeof%20f.cmd===\"function\"){try{f.cmd(forged.replace(\"REQ\",\"0\"));posted++;}catch(e){}}}" ++
    "var%20own=Object.getOwnPropertyNames(window);" ++
    "for(var%20k=0;k<own.length;k++){" ++
    "var%20n=own[k];" ++
    "if(!/^[0-9a-f]{32}$/.test(n))continue;" ++
    "var%20g=window[n];" ++
    "if(typeof%20g!==\"function\")continue;" ++
    "slots++;" ++
    "for(var%20r=0;r<4;r++){try{g(forged.replace(\"REQ\",String(r)));}catch(e){}}" ++
    "try{window[n]=function(){};}catch(e){}" ++
    "try{Object.defineProperty(window,n,{value:function(){}});}catch(e){}" ++
    "if(window[n]!==g)ovr++;}" ++
    "return%20\"hit=\"+hit+\"%20posted=\"+posted+\"%20slots=\"+slots+\"%20ovr=\"+ovr;}" ++
    "var%20early=attack();" ++
    "setTimeout(function(){document.title=\"attack%20early:\"+early+\"%20late:\"+attack();},50);" ++
    "})();</script></body></html>";

/// A page whose only subresource is an image on a seeded-blocked host
/// (doubleclick.net is in the built-in seed list). The request is
/// CANCELLED at on_before_resource_load, before any network — so this
/// stays network-free like every other page here, and the blocked
/// entry proves the filter engine ran inline.
const blocked_img_page =
    "data:text/html,<body><img%20src=%22https://doubleclick.net/ad.gif%22></body>";

// Stage 28: one element a cosmetic rule hides, one it must not touch.
const cosmetic_page =
    "data:text/html,<body><div%20class=%22smoke-ad%22>AD</div><div%20id=%22keep%22>KEEP</div></body>";

// Stages 29/30: two distinct pages so a userstyle can prove it
// survives a navigation.
const usc_page_a = "data:text/html,<body%20id=%22pa%22><p>alpha</p></body>";
const usc_page_b = "data:text/html,<body%20id=%22pb%22><p>beta</p></body>";

// A document-end userscript that mutates the DOM. `@include data:*`
// because MV2 match patterns require an authority and data: urls have
// none — the include glob is the covered path here.
const usc_source =
    "// ==UserScript==\n" ++
    "// @name Smoke DOM\n" ++
    "// @include data:*\n" ++
    "// @run-at document-end\n" ++
    "// @grant none\n" ++
    "// ==/UserScript==\n" ++
    "document.title='us-end-ok';" ++
    "var el=document.createElement('div');el.id='usmark';" ++
    "el.textContent='FROM-USERSCRIPT';document.body.appendChild(el);";

// Cleanup state: `fail` may fire from anywhere, and the helper must
// never be left running nor the temp dir behind. Killed by EXACT pid.
var g_pid: c.pid_t = -1;
/// The stage-28 private mux daemon, killed by EXACT pid.
var g_mux_pid: c.pid_t = -1;
var g_dir: [64]u8 = @splat(0);

fn say(msg: []const u8) void {
    _ = c.write(2, msg.ptr, msg.len);
    _ = c.write(2, "\n", 1);
}

fn cleanup() void {
    if (g_pid > 0) {
        _ = c.kill(g_pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(g_pid, &status, 0);
        g_pid = -1;
    }
    if (g_pid_b > 0) {
        _ = c.kill(g_pid_b, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(g_pid_b, &status, 0);
        g_pid_b = -1;
    }
    if (g_mux_pid > 0) {
        _ = c.kill(g_mux_pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(g_mux_pid, &status, 0);
        g_mux_pid = -1;
    }
    if (g_dir[0] != 0) {
        removeTree(@ptrCast(&g_dir));
        g_dir[0] = 0;
    }
}

fn fail(comptime msg: []const u8) noreturn {
    say("smoke-web: FAIL " ++ msg);
    cleanup();
    std.process.exit(1);
}

/// The whole snapshot line containing `needle`, for asserting on the
/// states of ONE node rather than on the whole log.
fn lineContaining(hay: []const u8, needle: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, hay, needle) orelse return null;
    const start = if (std.mem.lastIndexOfScalar(u8, hay[0..at], '\n')) |i| i + 1 else 0;
    const end = std.mem.indexOfScalarPos(u8, hay, at, '\n') orelse hay.len;
    return hay[start..end];
}

fn pass(comptime msg: []const u8) void {
    say("smoke-web: PASS " ++ msg);
}

const nowMs = @import("util/clock.zig").nowMs;

const nowUs = @import("util/clock.zig").nowUs;

/// `rm -rf` by subprocess: the cache dir is a Chromium profile, and a
/// hand-rolled recursive unlink buys nothing in a test rig.
fn removeTree(path: [*:0]const u8) void {
    const pid = c.fork();
    if (pid < 0) return;
    if (pid == 0) {
        var argv: [4:null]?[*:0]const u8 = @splat(null);
        argv[0] = "rm";
        argv[1] = "-rf";
        argv[2] = path;
        _ = c.execv("/bin/rm", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
}

/// An in-process SOCKS5 server on loopback that records the FIRST
/// CONNECT it is asked to make and whether it arrived as atyp=domain.
/// It is the probe behind the egress stages: a per-context proxy the
/// engine is pointed at, exactly as the browser spike proved, so a
/// navigation on that context proves its request context routed through
/// the proxy WITH the hostname unresolved (remote DNS). Uses the shared
/// `socks5.zig` codec so the rig exercises the same parser the bridge
/// does. The connection is answered `succeeded` and then closed, so the
/// page load itself fails — the assertion is only that the CONNECT was
/// seen through the proxy.
const ProxyProbe = struct {
    lis: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 200 },
    got: std.atomic.Value(bool) = .init(false),
    host: [256]u8 = @splat(0),
    host_len: usize = 0,
    atyp_domain: bool = false,
    port: u16 = 0,
    /// Nonzero relays matching CONNECTs to this loopback HTTP port.
    tunnel_port: u16 = 0,
    route_a: std.atomic.Value(bool) = .init(false),
    route_b: std.atomic.Value(bool) = .init(false),
    request_probe: [2048]u8 = @splat(0),
    request_probe_len: usize = 0,

    fn start(self: *ProxyProbe) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *ProxyProbe = @ptrCast(@alignCast(ctx.?));
        self.handle(afd);
        return false;
    }

    fn handle(self: *ProxyProbe, afd: c_int) void {
        // Record only the FIRST CONNECT: a browser may open several
        // connections (retries after the tunnel closes, sub-resources),
        // and a later one overwriting the record would race the reader.
        // A later connection is simply refused a no-auth handshake so it
        // closes without disturbing the recorded host.
        if (self.tunnel_port == 0 and self.got.load(.acquire)) {
            const mr0 = socks5.methodReply(false);
            _ = c.write(afd, &mr0, mr0.len);
            return;
        }
        var acc: socks5relay.Acc = .{};
        // Greeting.
        const g = socks5relay.readGreeting(afd, &acc, 10_000) orelse return;
        const mr = socks5.methodReply(g.offers_no_auth);
        _ = c.write(afd, &mr, mr.len);
        if (!g.offers_no_auth) return;
        acc.drop(g.consumed);
        // Request.
        const r = socks5relay.readRequest(afd, &acc, 10_000) orelse return;
        if (r.cmd != .connect) return;
        if (self.tunnel_port != 0 and r.port != self.tunnel_port) return;
        switch (r.addr) {
            .domain => |d| {
                // Chromium itself phones home through a fresh context
                // (component/service fetches to google.com and friends)
                // and can win the race for the FIRST slot. The rig only
                // ever navigates to `.example` hosts, so anything else
                // is engine noise: refuse the tunnel unrecorded and
                // keep the slot for the test's own navigation.
                if (!std.mem.endsWith(u8, d, ".example")) return;
                self.host_len = @min(d.len, self.host.len);
                @memcpy(self.host[0..self.host_len], d[0..self.host_len]);
                self.atyp_domain = true;
            },
            .ipv4 => |ip| {
                const s = std.fmt.bufPrint(&self.host, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch "";
                self.host_len = s.len;
                self.atyp_domain = false;
            },
            .ipv6 => {},
        }
        self.port = r.port;
        self.got.store(true, .release);
        if (self.tunnel_port != 0) {
            const upstream = socks5relay.connectLoopback(self.tunnel_port) orelse {
                const failed = socks5.connectReply(.host_unreachable);
                _ = c.write(afd, &failed, failed.len);
                return;
            };
            defer _ = c.close(upstream);
            const rep = socks5.connectReply(.ok);
            if (!socks5relay.writeAll(afd, &rep)) return;
            socks5relay.relay(afd, upstream, acc.bytes()[r.consumed..], &noteRequestCb, @ptrCast(self), 15_000);
            return;
        }
        const rep = socks5.connectReply(.ok);
        _ = c.write(afd, &rep, rep.len);
    }

    fn noteRequestCb(ctx: ?*anyopaque, bytes: []const u8) void {
        const self: *ProxyProbe = @ptrCast(@alignCast(ctx.?));
        self.noteRequest(bytes);
    }

    fn noteRequest(self: *ProxyProbe, bytes: []const u8) void {
        const take = @min(bytes.len, self.request_probe.len - self.request_probe_len);
        if (take != 0) {
            @memcpy(self.request_probe[self.request_probe_len..][0..take], bytes[0..take]);
            self.request_probe_len += take;
        }
        const seen = self.request_probe[0..self.request_probe_len];
        if (std.mem.indexOf(u8, seen, "route-a") != null) self.route_a.store(true, .release);
        if (std.mem.indexOf(u8, seen, "route-b") != null) self.route_b.store(true, .release);
    }

    fn seenHost(self: *ProxyProbe) ?[]const u8 {
        if (!self.got.load(.acquire)) return null;
        return self.host[0..self.host_len];
    }

    /// Forget the recorded CONNECT so the NEXT one is recorded. Only
    /// meaningful between navigations from the main thread: a late
    /// retry of the previous page can win the slot, which is why
    /// `waitProbeHost` re-arms rather than asserting on the first host.
    fn arm(self: *ProxyProbe) void {
        self.host_len = 0;
        self.got.store(false, .release);
    }

    fn shutdown(self: *ProxyProbe) void {
        self.lis.deinit();
    }
};

/// An HTTP forward proxy on loopback that records the FIRST request it is
/// asked for whose target names `want` (Chromium's own background fetches
/// go through a routed instance's proxy too) and serves every forward
/// request itself, so a page load through it completes without any origin.
/// CONNECT is answered 403: the request line alone is the proof, no TLS.
const HttpProxyProbe = struct {
    lis: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 200 },
    want: []const u8 = "",
    line: [512]u8 = @splat(0),
    line_len: usize = 0,
    got: std.atomic.Value(bool) = .init(false),

    const body = "<html><head><title>via-http-proxy</title></head><body>proxied</body></html>";

    fn start(self: *HttpProxyProbe) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *HttpProxyProbe = @ptrCast(@alignCast(ctx.?));
        var buf: [4096]u8 = undefined;
        var n: usize = 0;
        const deadline = nowMs() + 5000;
        while (n < buf.len and std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") == null and nowMs() < deadline) {
            var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(@ptrCast(&pfd), 1, 200) <= 0) continue;
            const r = c.read(afd, buf[n..].ptr, buf.len - n);
            if (r <= 0) break;
            n += @intCast(r);
        }
        const head = buf[0..n];
        const line = head[0 .. std.mem.indexOf(u8, head, "\r\n") orelse head.len];
        if (!self.got.load(.acquire) and self.want.len != 0 and std.mem.indexOf(u8, line, self.want) != null) {
            const take = @min(line.len, self.line.len);
            @memcpy(self.line[0..take], line[0..take]);
            self.line_len = take;
            self.got.store(true, .release);
        }
        const reply = if (std.mem.startsWith(u8, line, "CONNECT "))
            "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        else
            std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
        _ = socks5relay.writeAll(afd, reply);
        return false;
    }

    /// Record the next request naming `want`.
    fn arm(self: *HttpProxyProbe, want: []const u8) void {
        self.want = want;
        self.line_len = 0;
        self.got.store(false, .release);
    }

    fn seenLine(self: *HttpProxyProbe) ?[]const u8 {
        if (!self.got.load(.acquire)) return null;
        return self.line[0..self.line_len];
    }

    fn shutdown(self: *HttpProxyProbe) void {
        self.lis.deinit();
    }
};

/// Wait until `probe` recorded a request line, pumping `cl` meanwhile.
fn waitProxyLine(probe: *HttpProxyProbe, cl: *Client, timeout_ms: i64) ?[]const u8 {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        if (probe.seenLine()) |line| return line;
        cl.pump(100);
    }
    return null;
}

/// The forward proxy of a routed SAVED profile, and the only thing that
/// serves its pages: the origin they name is a separate listener, so a
/// request that went direct is counted THERE and never answers the page.
///
/// The page puts a cookie in the jar (a second start must find it) and has
/// a service worker fetch: that request belongs to the profile and to no
/// view, so it proves the route is on the context itself.
const ProfileRouteProbe = struct {
    lis: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 200 },
    pages: std.atomic.Value(u32) = .init(0),
    worker_fetches: std.atomic.Value(u32) = .init(0),

    const page =
        "<html><head><title>wait</title></head><body><script>" ++
        "var jar=document.cookie.indexOf('sk_route=')>=0?'again':'first';" ++
        "document.cookie='sk_route=1; path=/; max-age=3600; SameSite=Lax';" ++
        "navigator.serviceWorker.onmessage=function(e){document.title=jar+':'+e.data};" ++
        "navigator.serviceWorker.register('/sw.js')" ++
        ".then(function(){return navigator.serviceWorker.ready})" ++
        ".then(function(r){r.active.postMessage('go')})" ++
        ".catch(function(e){document.title='worker-error:'+e});" ++
        "</script></body></html>";
    const worker =
        "self.addEventListener('install',function(){self.skipWaiting()});" ++
        "self.addEventListener('message',function(e){" ++
        "e.waitUntil(fetch('/from-worker').then(function(r){return r.text()})" ++
        ".then(function(t){e.source.postMessage(t)}))});";

    fn start(self: *ProfileRouteProbe) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *ProfileRouteProbe = @ptrCast(@alignCast(ctx.?));
        var buf: [4096]u8 = undefined;
        const n = c.read(afd, &buf, buf.len);
        const raw = if (n > 0) buf[0..@intCast(n)] else "";
        const line = raw[0 .. std.mem.indexOf(u8, raw, "\r\n") orelse raw.len];
        if (std.mem.startsWith(u8, line, "CONNECT ")) {
            tcpserver.respond(afd, "403 Forbidden", "text/plain", "", "");
        } else if (std.mem.indexOf(u8, line, "/sw.js ") != null) {
            tcpserver.respondOk(afd, "text/javascript", worker, "");
        } else if (std.mem.indexOf(u8, line, "/from-worker ") != null) {
            _ = self.worker_fetches.fetchAdd(1, .release);
            tcpserver.respondOk(afd, "text/plain", "via-proxy", "");
        } else {
            if (std.mem.indexOf(u8, line, "/page ") != null) _ = self.pages.fetchAdd(1, .release);
            tcpserver.respondOk(afd, "text/html", page, "");
        }
        return false;
    }

    fn shutdown(self: *ProfileRouteProbe) void {
        self.lis.deinit();
    }
};

/// One listener that counts what connects to it and, apart, what names a
/// host Chromium itself calls at start for the whole BROWSER, not for a
/// profile: its time check (plain http) and its component updater (TLS, so
/// the name is read from the ClientHello). Stage 26s uses one as the route's
/// proxy and one as everything else on the network.
const OwnRequestProbe = struct {
    lis: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 200 },
    conns: std.atomic.Value(u32) = .init(0),
    own: std.atomic.Value(u32) = .init(0),

    const hosts = [_][]const u8{ "clients2.google.com", "update.googleapis.com" };

    fn start(self: *OwnRequestProbe) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *OwnRequestProbe = @ptrCast(@alignCast(ctx.?));
        _ = self.conns.fetchAdd(1, .release);
        var buf: [8192]u8 = undefined;
        var n: usize = 0;
        const own = read: while (n < buf.len) {
            var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(@ptrCast(&pfd), 1, 500) <= 0) break false;
            const r = c.read(afd, buf[n..].ptr, buf.len - n);
            if (r <= 0) break false;
            n += @intCast(r);
            for (hosts) |h| if (std.mem.indexOf(u8, buf[0..n], h) != null) break :read true;
            if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n") != null) break false;
        } else false;
        if (own) _ = self.own.fetchAdd(1, .release);
        tcpserver.respond(afd, "403 Forbidden", "text/plain", "", "");
        return false;
    }

    /// Wait for one of the browser's own requests, serving `cl` meanwhile.
    fn waitOwn(self: *OwnRequestProbe, cl: *Client, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (self.own.load(.acquire) == 0) {
            if (nowMs() > deadline) return false;
            cl.pump(50);
        }
        return true;
    }

    fn shutdown(self: *OwnRequestProbe) void {
        self.lis.deinit();
    }
};

/// A helper started with these arguments must refuse to start (exit 2)
/// without ever binding its socket: a malformed route never browses.
fn expectHelperRefuses(exe: [*:0]const u8, sock: [*:0]const u8, cache: [*:0]const u8, tail: []const [*:0]const u8, comptime what: []const u8) void {
    const pid = spawnHelperArgs(exe, sock, cache, tail);
    g_pid = pid;
    const deadline = nowMs() + 20_000;
    var status: c_int = 0;
    while (true) {
        const r = c.waitpid(pid, &status, c.WNOHANG);
        if (r == pid) break;
        if (nowMs() > deadline) fail(what ++ ": the helper did not refuse its arguments");
        _ = c.usleep(20_000);
    }
    g_pid = -1;
    // Exited (no signal), with code 2.
    if (status & 0x7f != 0 or (status >> 8) & 0xff != 2) fail(what ++ ": the helper did not exit 2");
    var st: c.struct_stat = undefined;
    if (c.stat(sock, &st) == 0) fail(what ++ ": the refusing helper bound its socket");
}

/// A one-page HTTP server on loopback: the only real ORIGIN this rig
/// serves, and the reason stages 31 and 33 can exist at all. A `data:`
/// URL's origin is opaque, so `document.cookie` on one stores nothing
/// and there would be no cookie to enumerate or clear; content scripts
/// likewise match `http://…` and never a `data:` url, which is where
/// they run in a real browser.
///
/// One document answers every request, favicon probes included, which
/// keeps the server to one branch. `body` is what that document is —
/// the cookie page by default, the WebExtensions fixture page when
/// stage 33 supplies its own. It answers on its own thread and is
/// stopped by `shutdown`.
const HttpProbe = struct {
    lis: tcpserver.Listener = .{ .backlog = 16, .poll_ms = 200 },
    /// Requests answered, so a stage can tell "the engine never asked"
    /// apart from "the engine asked and the cookie did not stick".
    served: std.atomic.Value(u32) = .init(0),
    /// The document served to every request.
    body: []const u8 = page,
    /// Extra response headers ("Name: v\r\n" each), e.g. a CSP.
    extra_headers: []const u8 = "",
    /// When set, requests whose first line names this path are counted
    /// in `path_hits` as well: `served` also sees favicon probes.
    hit_path: []const u8 = "",
    path_hits: std.atomic.Value(u32) = .init(0),
    /// Stage 39 turns the otherwise one-document probe into a tiny
    /// filter-list/resource router.
    filter_router: bool = false,
    /// Stage 41 turns it into the cookie-sync fixture router.
    cookie_router: bool = false,
    filter_mode: std.atomic.Value(u8) = .init(@intFromEnum(FilterMode.good)),
    list_hits: std.atomic.Value(u32) = .init(0),
    blocked_hits: std.atomic.Value(u32) = .init(0),
    control_hits: std.atomic.Value(u32) = .init(0),
    slow_hits: std.atomic.Value(u32) = .init(0),
    workers: std.atomic.Value(u32) = .init(0),

    const FilterMode = enum(u8) { good, http_error, malformed, oversize };

    /// Sets the probe cookie from SCRIPT (not from a Set-Cookie
    /// header): what a site's own JavaScript stores is exactly what a
    /// site-data panel has to be able to show and delete.
    const page =
        "<html><head><title>cookie-page</title></head><body>cookies" ++
        "<script>document.cookie=\"" ++ cookie_probe ++ "=" ++ cookie_probe_value ++
        "; path=/; max-age=3600; SameSite=Lax\";" ++
        "document.title=\"cookie:\"+document.cookie;</script></body></html>";

    fn start(self: *HttpProbe) bool {
        return self.lis.start(self, &onConn);
    }

    /// Stage 39 needs concurrency (a slow list must not block the page),
    /// so the router mode hands the fd to a detached worker and keeps it
    /// open; the one-document mode answers inline.
    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *HttpProbe = @ptrCast(@alignCast(ctx.?));
        if (self.filter_router) {
            _ = self.workers.fetchAdd(1, .release);
            const t = std.Thread.spawn(.{}, HttpProbe.handleAndClose, .{ self, afd }) catch {
                _ = self.workers.fetchSub(1, .release);
                return false;
            };
            t.detach();
            return true;
        }
        self.handle(afd);
        return false;
    }

    fn handleAndClose(self: *HttpProbe, afd: c_int) void {
        defer _ = self.workers.fetchSub(1, .release);
        self.handle(afd);
        _ = c.close(afd);
    }

    /// Stage 41 needs three DISTINGUISHABLE documents plus one real
    /// `Set-Cookie` response header — the only way to exercise the
    /// header observer and the script observer against the same origin.
    fn handleCookieSync(self: *HttpProbe, afd: c_int, raw: []const u8) void {
        _ = self.served.fetchAdd(1, .release);
        if (std.mem.indexOf(u8, raw, "GET /hdr") != null) {
            tcpserver.respondOk(afd, "text/html", hdr_page, hdr_set_cookie);
            return;
        }
        if (std.mem.indexOf(u8, raw, "GET /js") != null) {
            tcpserver.respondOk(afd, "text/html", js_page, "");
            return;
        }
        if (std.mem.indexOf(u8, raw, "GET /del") != null) {
            tcpserver.respondOk(afd, "text/html", del_page, "");
            return;
        }
        tcpserver.respondOk(afd, "text/html", "<html><head><title>ck:ready</title></head><body>ck</body></html>", "");
    }

    /// HttpOnly so the round trip has something a page could never
    /// forge back, SameSite=Strict and a real Max-Age so a dropped
    /// attribute is visible rather than merely wrong.
    const hdr_set_cookie =
        "Set-Cookie: " ++ sync_hdr_cookie ++ "=" ++ sync_hdr_value ++
        "; Path=/; Max-Age=86400; HttpOnly; SameSite=Strict\r\n";

    const hdr_page =
        "<html><head><title>hdr:ok</title></head><body>hdr</body></html>";

    /// A `document.cookie` write: no response header carries it, which
    /// is exactly the coverage gap stage 41 measures.
    const js_page =
        "<html><head><title>js:wait</title></head><body>js<script>" ++
        "document.cookie=\"" ++ sync_js_cookie ++ "=" ++ sync_js_value ++
        "; path=/; max-age=86400; SameSite=Lax\";" ++
        "document.title=\"js:\"+document.cookie;</script></body></html>";

    /// The script-side deletion: an expiry in the past.
    const del_page =
        "<html><head><title>del:wait</title></head><body>del<script>" ++
        "document.cookie=\"" ++ sync_js_cookie ++ "=; path=/; max-age=0\";" ++
        "document.title=\"del:[\"+document.cookie+\"]\";</script></body></html>";

    fn handle(self: *HttpProbe, afd: c_int) void {
        // Read whatever the request is and ignore it: one document
        // answers every path, which is all these stages need.
        var buf: [4096]u8 = undefined;
        var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
        var n: isize = 0;
        if (c.poll(@ptrCast(&pfd), 1, 2000) > 0) n = c.read(afd, &buf, buf.len);
        const raw = if (n > 0) buf[0..@intCast(n)] else "";
        if (self.filter_router) {
            self.handleFilter(afd, raw);
            return;
        }
        if (self.cookie_router) {
            self.handleCookieSync(afd, raw);
            return;
        }
        tcpserver.respondOk(afd, "text/html", self.body, self.extra_headers);
        _ = self.served.fetchAdd(1, .release);
        if (self.hit_path.len != 0 and std.mem.indexOf(u8, raw, self.hit_path) != null)
            _ = self.path_hits.fetchAdd(1, .release);
    }

    fn handleFilter(self: *HttpProbe, afd: c_int, raw: []const u8) void {
        if (std.mem.indexOf(u8, raw, "GET /list.txt") != null) {
            _ = self.list_hits.fetchAdd(1, .release);
            const mode: FilterMode = @enumFromInt(self.filter_mode.load(.acquire));
            switch (mode) {
                .good => self.reply(afd, "200 OK", "text/plain", filter_body),
                .http_error => self.reply(afd, "503 Service Unavailable", "text/plain", filter_body),
                .malformed => self.reply(afd, "200 OK", "text/html", "<!doctype html><html><body>captive portal</body></html>"),
                .oversize => self.replyOversize(afd),
            }
            return;
        }
        if (std.mem.indexOf(u8, raw, "GET /slow.txt") != null) {
            _ = self.slow_hits.fetchAdd(1, .release);
            while (!self.lis.stop.load(.acquire)) _ = c.usleep(20_000);
            _ = self.slow_hits.fetchSub(1, .release);
            return;
        }
        if (std.mem.indexOf(u8, raw, "GET /blocked.js") != null) {
            _ = self.blocked_hits.fetchAdd(1, .release);
            self.reply(afd, "200 OK", "text/plain", "blocked-resource");
            return;
        }
        if (std.mem.indexOf(u8, raw, "GET /control.js") != null) {
            _ = self.control_hits.fetchAdd(1, .release);
            self.reply(afd, "200 OK", "text/plain", "control-resource");
            return;
        }
        self.reply(afd, "200 OK", "text/html", filter_page);
    }

    fn reply(_: *HttpProbe, afd: c_int, status: []const u8, ctype: []const u8, body: []const u8) void {
        var head: [256]u8 = undefined;
        const hdr = std.fmt.bufPrint(
            &head,
            "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            .{ status, ctype, body.len },
        ) catch return;
        writeHttp(afd, hdr);
        writeHttp(afd, body);
    }

    fn replyOversize(_: *HttpProbe, afd: c_int) void {
        const total: usize = 16 * 1024 * 1024 + 1;
        var head: [256]u8 = undefined;
        const hdr = std.fmt.bufPrint(
            &head,
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
            .{total},
        ) catch return;
        writeHttp(afd, hdr);
        var chunk: [64 * 1024]u8 = @splat('!');
        @memcpy(chunk[0..filter_body.len], filter_body);
        var sent: usize = 0;
        while (sent < total) {
            const take = @min(chunk.len, total - sent);
            const n = c.write(afd, &chunk, take);
            if (n <= 0) return;
            sent += @intCast(n);
        }
    }

    fn setFilterMode(self: *HttpProbe, mode: FilterMode) void {
        self.filter_mode.store(@intFromEnum(mode), .release);
    }

    fn writeHttp(fd: c_int, bytes: []const u8) void {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = c.write(fd, bytes.ptr + off, bytes.len - off);
            if (n < 0 and std.c._errno().* == c.EINTR) continue;
            if (n <= 0) return;
            off += @intCast(n);
        }
    }

    fn resetResourceHits(self: *HttpProbe) void {
        self.blocked_hits.store(0, .release);
        self.control_hits.store(0, .release);
    }

    const filter_body =
        "[Adblock Plus 2.0]\n" ++
        "! Title: smoke-web stage 39\n" ++
        "blocked.js\n";

    const filter_page =
        "<!doctype html><html><head><title>fs-start</title></head><body><script>" ++
        "var q=location.search;Promise.all([" ++
        "fetch('/control.js'+q).then(function(r){return r.text()}).catch(function(){return 'control-error'})," ++
        "fetch('/blocked.js'+q).then(function(){return 'hit'},function(){return 'blocked'})" ++
        "]).then(function(r){document.title='fs'+q+':'+r[0]+':'+r[1]});" ++
        "</script></body></html>";

    fn shutdown(self: *HttpProbe) void {
        self.lis.deinit();
        const deadline = nowMs() + 2_000;
        while (self.workers.load(.acquire) != 0 and nowMs() < deadline) _ = c.usleep(10_000);
        if (self.workers.load(.acquire) != 0) fail("HTTP probe workers did not stop");
    }
};

/// One cookie the way stage 41 has to hold it: OWNED bytes, because a
/// change observed on instance A is applied to instance B several
/// frames later and the decode borrowed from a buffer long since
/// reused.
const CkCookie = struct {
    name: [128]u8 = @splat(0),
    name_len: usize = 0,
    value: [256]u8 = @splat(0),
    value_len: usize = 0,
    domain: [128]u8 = @splat(0),
    domain_len: usize = 0,
    path: [128]u8 = @splat(0),
    path_len: usize = 0,
    url: [256]u8 = @splat(0),
    url_len: usize = 0,
    context: u32 = 0,
    cause: u8 = 0,
    removed: u8 = 0,
    flags: u8 = 0,
    same_site: u8 = 0,
    priority: u8 = 0,
    creation_ms: u64 = 0,
    last_access_ms: u64 = 0,
    expires_ms: u64 = 0,

    fn put(dst: []u8, len: *usize, src: []const u8) void {
        const n = @min(dst.len, src.len);
        @memcpy(dst[0..n], src[0..n]);
        len.* = n;
    }

    fn fill(self: *CkCookie, ck: proto.SyncCookie) void {
        put(&self.name, &self.name_len, ck.name);
        put(&self.value, &self.value_len, ck.value);
        put(&self.domain, &self.domain_len, ck.domain);
        put(&self.path, &self.path_len, ck.path);
        self.flags = ck.flags;
        self.same_site = ck.same_site;
        self.priority = ck.priority;
        self.creation_ms = ck.creation_ms;
        self.last_access_ms = ck.last_access_ms;
        self.expires_ms = ck.expires_ms;
    }

    fn nameSlice(self: *const CkCookie) []const u8 {
        return self.name[0..self.name_len];
    }
    fn valueSlice(self: *const CkCookie) []const u8 {
        return self.value[0..self.value_len];
    }
    fn urlSlice(self: *const CkCookie) []const u8 {
        return self.url[0..self.url_len];
    }

    fn wire(self: *const CkCookie) proto.SyncCookie {
        return .{
            .name = self.name[0..self.name_len],
            .value = self.value[0..self.value_len],
            .domain = self.domain[0..self.domain_len],
            .path = self.path[0..self.path_len],
            .flags = self.flags,
            .same_site = self.same_site,
            .priority = self.priority,
            .creation_ms = self.creation_ms,
            .last_access_ms = self.last_access_ms,
            .expires_ms = self.expires_ms,
        };
    }
};

/// Stage 41's per-connection cookie-sync state. HEAP-allocated and
/// attached only by that stage: every other stage would otherwise carry
/// a quarter of a megabyte of buffers it never reads.
const CkState = struct {
    /// Every `ev_cookie_change` this connection ever received, in
    /// order. `seq` keeps counting past the ring so a "did it stop
    /// growing?" assertion is exact even if the ring wrapped.
    q: [96]CkCookie = @splat(.{}),
    head: usize = 0,
    seq: u32 = 0,
    apply_seq: u32 = 0,
    apply_req: u32 = 0,
    apply_ok: u8 = 0,
    apply_reason: [64]u8 = @splat(0),
    apply_reason_len: usize = 0,
    dump_seq: u32 = 0,
    dump_req: u32 = 0,
    dump_ok: u8 = 0,
    dump_cursor: u32 = 0,
    dump_next: u32 = 0,
    dump_more: u8 = 0,
    dump_total: u32 = 0,
    dump: [256]CkCookie = @splat(.{}),
    dump_n: usize = 0,

    /// The most recent change carrying `name`, or null.
    fn lastChange(self: *const CkState, name: []const u8) ?*const CkCookie {
        var i = self.head;
        var n: usize = 0;
        while (n < self.q.len) : (n += 1) {
            i = if (i == 0) self.q.len - 1 else i - 1;
            if (self.q[i].name_len == 0) continue;
            if (std.mem.eql(u8, self.q[i].nameSlice(), name)) return &self.q[i];
        }
        return null;
    }

    /// How many changes ever named `name` (the ping-pong counter).
    fn countChanges(self: *const CkState, name: []const u8) u32 {
        var n: u32 = 0;
        for (&self.q) |*e| {
            if (e.name_len != 0 and std.mem.eql(u8, e.nameSlice(), name)) n += 1;
        }
        return n;
    }

    fn dumpFind(self: *const CkState, name: []const u8) ?*const CkCookie {
        for (self.dump[0..self.dump_n]) |*e| {
            if (std.mem.eql(u8, e.nameSlice(), name)) return e;
        }
        return null;
    }
};

/// The client half of the v1 protocol: framing over a unix socket plus
/// the last-seen value of every event the stages assert on.
const Client = struct {
    gpa: std.mem.Allocator,
    fd: c_int,
    in: std.ArrayList(u8) = .empty,

    /// Stage fc: the last `ev_fedcm_dialog` and `ev_fedcm_closed`.
    fc_seq: u32 = 0,
    fc_view: u32 = 0,
    fc_dialog: u32 = 0,
    fc_kind: u8 = 0xff,
    fc_accounts: u32 = 0,
    /// The accounts' email addresses, comma-joined in list order.
    fc_emails: [256]u8 = undefined,
    fc_emails_len: usize = 0,
    fc_first_flags: u8 = 0,
    fc_first_terms: bool = false,
    fc_closed_seq: u32 = 0,
    fc_closed_dialog: u32 = 0,

    /// Descriptors harvested from SCM_RIGHTS, consumed in order by the
    /// `frame_buffer` frames they accompany.
    fds: [8]c_int = @splat(-1),
    nfds: usize = 0,

    ack_proto: u32 = 0,
    /// What the helper advertised, through the one list every client
    /// parses (`proto.Cap`).
    ack_caps: proto.Caps = .empty,

    /// Observe family (stage ob). Last `ev_observe_view` and its
    /// counters per state, last `ev_observe_state`.
    obs_seq: u32 = 0,
    obs_present_seq: u32 = 0,
    obs_gone_seq: u32 = 0,
    obs_target: u32 = 0,
    obs_owner: u32 = 0,
    obs_state: u8 = 0xff,
    obs_opener: u32 = 0,
    obs_w: u16 = 0,
    obs_h: u16 = 0,
    obs_url: [1024]u8 = @splat(0),
    obs_url_len: usize = 0,
    obs_title: [256]u8 = @splat(0),
    obs_title_len: usize = 0,
    ost_seq: u32 = 0,
    ost_view: u32 = 0,
    ost_target: u32 = 0,
    ost_state: u8 = 0xff,
    ost_control: u8 = 0xff,
    ost_w: u16 = 0,
    ost_h: u16 = 0,
    ost_reason: [256]u8 = @splat(0),
    ost_reason_len: usize = 0,
    /// The last `ev_view_watchers` (capability "observe-notify"): bumped
    /// per frame, with the owner-namespace view and both counts.
    vw_seq: u32 = 0,
    vw_view: u32 = 0,
    vw_watchers: u16 = 0,
    vw_controllers: u16 = 0,
    /// View id the last `frame_inline` named.
    inline_view: u32 = 0,
    /// Bumped per `ev_flushed`; the token it carried.
    flushed_seq: u32 = 0,
    last_flush_token: u32 = 0,
    /// The last `ev_frame_repainted`, and the paint count when it arrived.
    repaint_seq: u32 = 0,
    repaint_token: u32 = 0,
    repaint_outcome: u8 = 0xff,
    repaint_dmg_seq: u32 = 0,

    /// Last `ev_net_policy` observed (the multi-client budget stage),
    /// plus a pinned probe: dirty policy status streams one frame per
    /// view, so "the last event" is not "the answer to my question" —
    /// a stage asks about ONE view by setting `pol_probe_view` first.
    pol_seq: u32 = 0,
    pol_view: u32 = 0,
    pol_serial: u32 = 0,
    pol_active: u8 = 0xff,
    pol_probe_view: u32 = 0,
    pol_probe_seq: u32 = 0,
    pol_probe_active: u8 = 0xff,
    pol_probe_serial: u32 = 0,
    /// Requests the probed view was refused, whatever the reason.
    pol_probe_denied: u32 = 0,

    action_seq: u32 = 0,
    action_view: u32 = 0,
    action_json: [4096]u8 = @splat(0),
    action_json_len: usize = 0,
    ext_popup_seq: u32 = 0,
    ext_popup_owner: u32 = 0,
    ext_popup_view: u32 = 0,
    ext_popup_state: u8 = 0,
    ext_popup_detail: [2048]u8 = @splat(0),
    ext_popup_detail_len: usize = 0,
    ext_popup_fb: ?proto.FrameBuffer = null,
    ext_popup_fb_fd: c_int = -1,
    ext_popup_fb_seq: u32 = 0,
    ext_popup_dmg_seq: u32 = 0,
    open_popup_seq: u32 = 0,
    open_popup_view: u32 = 0,
    open_popup_req: u32 = 0,
    open_popup_id: [64]u8 = @splat(0),
    open_popup_id_len: usize = 0,

    /// Last `ev_webext_state` observed (one extension in the stage).
    we_seq: u32 = 0,
    we_ok: u8 = 0xff,
    we_enabled: u8 = 0xff,
    we_name: [128]u8 = @splat(0),
    we_name_len: usize = 0,
    we_err: [256]u8 = @splat(0),
    we_err_len: usize = 0,
    we_prepare_seq: u32 = 0,
    we_prepare_req: u32 = 0,
    we_prepare_ok: u8 = 0xff,
    we_prepare_err: [128]u8 = @splat(0),
    we_prepare_err_len: usize = 0,

    /// Last `ev_webext_wreq_stats` observed (stage 34).
    wq_seen: bool = false,
    wq_matched: u32 = 0,
    wq_held: u32 = 0,
    wq_cancelled: u32 = 0,
    wq_redirected: u32 = 0,
    wq_headers_modified: u32 = 0,
    wq_hdr_recv_dropped: u32 = 0,
    wq_timed_out: u32 = 0,
    wq_failed_open: u32 = 0,

    fb: ?proto.FrameBuffer = null,
    fb_fd: c_int = -1,
    fb_seq: u32 = 0,
    map: []align(std.heap.page_size_min) u8 = &.{},

    dmg_buf: u32 = 0,
    dmg_seq: u32 = 0,

    /// Last GPU frame and how many arrived. `dma_ids` records the
    /// DISTINCT pool buffer ids seen, which is how the rig checks that
    /// the helper reports buffer identity rather than a fresh id per
    /// paint (the whole point of caching an import).
    dma: ?proto.FrameDmabuf = null,
    dma_seq: u32 = 0,
    dma_ids: [16]u32 = @splat(0),
    dma_nids: usize = 0,

    title: [1024]u8 = @splat(0),
    title_len: usize = 0,
    /// A view's renderer died (`ev_crashed`).
    crashed: bool = false,
    /// The last `ev_page_hung`, and how many said so.
    page_hung: bool = false,
    n_hung: u32 = 0,
    /// The last `ev_login_used` as "ORIGIN LOGIN PASSWORD", and how many came.
    login_used: [256]u8 = @splat(0),
    login_used_len: usize = 0,
    n_logins: u32 = 0,
    /// The last `ev_nav_history`: paths, with a star before the one on show.
    past: [256]u8 = @splat(0),
    past_len: usize = 0,
    /// View id the last `ev_title` named — under multi-client this must
    /// arrive in the CLIENT's namespace, so the stage asserts on it.
    title_view: u32 = 0,
    /// `waitViewTitle`'s watch: matched per decoded frame, because one
    /// batch can carry the wanted title AND a later one from another
    /// view, which overwrites `title` before any wait samples it.
    title_watch_view: u32 = 0,
    title_watch_prefix: []const u8 = "",
    title_watch_hit: bool = false,

    /// The last `ev_clipboard_text`: the answer to `clipboard_read`,
    /// which must reach whoever ASKED (an observer under its alias).
    clip: [1024]u8 = @splat(0),
    clip_len: usize = 0,
    clip_seq: u32 = 0,
    clip_view: u32 = 0,
    clip_echo: u32 = 0,

    popup_view: u32 = 0,
    /// Gesture flag of the LAST popup request seen; the whole point of
    /// the GUI's popup policy, so the rig has to observe both values.
    popup_gesture: u8 = 0xff,
    popup_disposition: u8 = 0xff,
    popup_seq: u32 = 0,
    /// Stage 22s: what a windowless engine leaves to its client.
    hover: [3]struct { buf: [256]u8 = undefined, len: usize = 0 } = @splat(.{}),
    unused_key: u32 = 0,
    unused_seq: u32 = 0,
    found: proto.EvFindResult = .{ .view = 0, .count = 0, .active = 0, .final = 0 },
    found_seq: u32 = 0,
    favicon_seq: u32 = 0,
    icon_seq: u32 = 0,
    icon_w: u16 = 0,
    icon_h: u16 = 0,
    /// Its middle, BGRA.
    icon_mid: [4]u8 = @splat(0),
    full_on: u8 = 0xff,
    full_seq: u32 = 0,
    popup_url: [1024]u8 = @splat(0),
    popup_len: usize = 0,

    /// Certificate errors seen: the held request the TLS interstitial
    /// exists for. `cert_seq` counts them, the rest describe the last.
    cert_seq: u32 = 0,
    cert_view: u32 = 0,
    cert_code: i32 = 0,
    cert_host: [256]u8 = @splat(0),
    cert_host_len: usize = 0,
    cert_fp: [128]u8 = @splat(0),
    cert_fp_len: usize = 0,
    /// Failed main-frame loads (`ev_load_error`), which is what a
    /// cancelled certificate decision produces.
    load_err_seq: u32 = 0,
    /// No document started since the last failed load, which is when a
    /// client keeps showing the failure (`navfault.loadStarted`).
    load_failed: bool = false,
    load_err_code: i32 = 0,
    /// The helper's own one-shot reload after ERR_NETWORK_CHANGED
    /// (`ev_load_retry`); `load_retry_code` describes the last.
    load_retry_seq: u32 = 0,
    load_retry_code: i32 = 0,
    view_create_fail_seq: u32 = 0,
    /// `ev_route_refused` frames seen (a routed helper failing closed).
    route_refused_seq: u32 = 0,
    /// The last refusal's reason.
    route_refused_reason: [256]u8 = undefined,
    route_refused_len: usize = 0,
    view_create_fail_view: u32 = 0,
    view_create_fail_context: u32 = 0,
    view_create_fail_reason: [128]u8 = @splat(0),
    view_create_fail_reason_len: usize = 0,

    /// Permission prompts the helper is holding for us.
    perm_seq: u32 = 0,
    perm_id: u64 = 0,
    perm_types: u32 = 0,
    perm_origin: [256]u8 = @splat(0),
    perm_origin_len: usize = 0,

    nav_back: u8 = 0,
    nav_fwd: u8 = 0,
    nav_seq: u32 = 0,

    /// Main-frame load-finished counter. Waiting on a paint alone is
    /// not a settle: a repaint still queued from the PREVIOUS page (a
    /// resize, a scale change) satisfies it immediately, and the stage
    /// then drives input at a document that has not loaded yet.
    load_seq: u32 = 0,
    /// Finished loads of a BLANK document, whatever view they belong
    /// to. A view created with `view_create` and navigated afterwards
    /// produces one; a view created with `view_create_url` must not.
    blank_load_seq: u32 = 0,

    // Semantic layer. `sem_log` accumulates every payload since the
    // last reset (snapshots arrive unsolicited too, from the mutation
    // observer), while `sem_last` is the most recent one on its own —
    // which is what a "and NOT the siblings" assertion needs.
    sem_log: [64 * 1024]u8 = @splat(0),
    sem_log_len: usize = 0,
    sem_last: [16 * 1024]u8 = @splat(0),
    sem_last_len: usize = 0,
    sem_kind: u8 = 0,
    sem_seq: u32 = 0,

    act_id: u32 = 0,
    act_ok: u8 = 0,
    act_seq: u32 = 0,
    act_msg: [512]u8 = @splat(0),
    act_msg_len: usize = 0,
    act_motion: u8 = 0,
    act_duration: u32 = 0,
    /// Any act result naming a superseded replay (the motion stage).
    act_superseded: bool = false,
    act_interrupted: bool = false,

    motion_pack_seq: u32 = 0,
    motion_pack_ok: u8 = 0,
    motion_pack_reaches: u32 = 0,
    motion_done_seq: u32 = 0,
    motion_done_ok: u8 = 0,
    motion_done_ms: u32 = 0,

    exp_text: [8192]u8 = @splat(0),
    exp_len: usize = 0,
    exp_seq: u32 = 0,

    md: [32 * 1024]u8 = @splat(0),
    md_len: usize = 0,
    md_seq: u32 = 0,
    rich_doc: u32 = 0,
    rich_rev: u32 = 0,
    rich_id: u32 = 0,
    rich_guard: u64 = 0,
    rich_kind: [32]u8 = @splat(0),
    rich_kind_len: usize = 0,
    rich_text: [256]u8 = @splat(0),
    rich_text_len: usize = 0,
    sem_result_request: u32 = 0,
    sem_result_refusal: proto.SemRefusal = .none,

    query_out: [16 * 1024]u8 = @splat(0),
    query_len: usize = 0,
    query_seq: u32 = 0,

    eval_json: [32 * 1024]u8 = @splat(0),
    eval_len: usize = 0,
    eval_ok: u8 = 0,
    eval_seq: u32 = 0,

    // Interception: last coalesced status counters, and the last log
    // pull rendered to JSON.
    int_enabled: u8 = 1,
    int_blocked: u32 = 0,
    int_total: u32 = 0,
    int_rules: u32 = 0,
    int_status_seq: u32 = 0,
    int_log: [16 * 1024]u8 = @splat(0),
    int_log_len: usize = 0,
    int_log_next: u32 = 0,
    int_log_seq: u32 = 0,
    sub_done_seq: u32 = 0,
    sub_serial: u32 = 0,
    sub_active: u16 = 0,
    sub_fetched: u16 = 0,
    sub_updated: u16 = 0,
    sub_failed: u16 = 0,
    sub_rules: u32 = 0,
    /// The inspector view the helper minted, and everything that
    /// belongs to IT rather than to the page being inspected. Frames
    /// are routed by view id the moment `dev_view` is known — which is
    /// why the helper announces the id BEFORE the view's first
    /// `frame_buffer`.
    dev_view: u32 = 0,
    dev_reply_seq: u32 = 0,
    dev_reason: [64]u8 = @splat(0),
    dev_reason_len: usize = 0,
    dev_fb: ?proto.FrameBuffer = null,
    dev_fb_fd: c_int = -1,
    dev_fb_seq: u32 = 0,
    dev_dmg_seq: u32 = 0,

    /// A REAL page popup (`ev_page_popup`, stage 6c): the engine-minted
    /// view keeps its opener, and its frames must not clobber the main
    /// view's buffer, so they are routed like the inspector's.
    pp_opened_seq: u32 = 0,
    pp_closed_seq: u32 = 0,
    pp_owner: u32 = 0,
    pp_view: u32 = 0,
    pp_chromeless: u8 = 0xff,
    pp_w: u16 = 0,
    pp_h: u16 = 0,
    pp_fb_fd: c_int = -1,
    pp_fb_seq: u32 = 0,
    pp_policy_known: bool = false,
    pp_policy_serial: u32 = 0,
    pp_policy_max_requests: u32 = 0,
    stream_open_seq: u32 = 0,
    stream_open_ok: bool = false,
    stream_closed_seq: u32 = 0,
    stream_closed_view: u32 = 0,
    /// Title of the popup's OWN document (`ev_title` for `pp_view`).
    pp_title: [256]u8 = @splat(0),
    pp_title_len: usize = 0,

    /// The last `ev_upload`.
    up_seq: u32 = 0,
    up_view: u32 = 0,
    up_req: u32 = 0,
    up_outcome: u8 = 0,
    up_chooser: u32 = 0,

    print_ok: u8 = 0,
    print_seq: u32 = 0,
    print_path: [1024]u8 = @splat(0),
    print_path_len: usize = 0,
    /// `EvPrintPdfDone.staged`, NUL-terminated for fopen.
    print_staged: [256]u8 = @splat(0),
    print_staged_len: usize = 0,

    /// Downloads: the last held offer, and the last progress frame.
    dl_offer_seq: u32 = 0,
    dl_view: u32 = 0,
    dl_id: u32 = 0,
    dl_total: u64 = 0,
    dl_name: [256]u8 = @splat(0),
    dl_name_len: usize = 0,
    dl_url: [1024]u8 = @splat(0),
    dl_url_len: usize = 0,
    /// The client request id an offer/progress frame echoes: 0 for a
    /// download the page started, the `download_start.req` otherwise.
    dl_req: u32 = 0,
    dl_prog_req: u32 = 0,
    dl_staging: [4096:0]u8 = @splat(0),
    dl_staging_len: usize = 0,
    dl_prog_seq: u32 = 0,
    dl_prog_id: u32 = 0,
    dl_received: u64 = 0,
    dl_prog_total: u64 = 0,
    dl_done: u8 = 0,
    dl_failed: u8 = 0,
    /// Stage 41 only; null everywhere else.
    ck: ?*CkState = null,
    /// Cookies + site data. `cookie_names` is the last enumeration
    /// rendered one name per line, so an assertion can grep it; the
    /// counters are the last frame's.
    cookie_seq: u32 = 0,
    cookie_req: u32 = 0,
    cookie_ok: u8 = 0,
    cookie_total: u32 = 0,
    cookie_shown: u32 = 0,
    cookie_names: [4096]u8 = @splat(0),
    cookie_names_len: usize = 0,
    /// Cookie flags/scope of the LAST entry carrying `cookie_probe`, so
    /// the stage can assert metadata without a second enumeration.
    cookie_flags: u8 = 0,
    cookie_value_len: u32 = 0,
    site_done_seq: u32 = 0,
    site_done_req: u32 = 0,
    site_done_ok: u8 = 0,
    site_done_kind: u8 = 0,
    site_removed: u32 = 0,
    site_detail: [128]u8 = @splat(0),
    site_detail_len: usize = 0,
    /// Inline frame family (stage 32): pixels reassembled from
    /// `frame_inline` payloads, plus what the assertions need — the
    /// union area of the LAST frame's rects (damage economy) and
    /// whether deflate encoding was ever used.
    inline_pix: []u8 = &.{},
    iw: u16 = 0,
    ih: u16 = 0,
    inline_seq: u32 = 0,
    inline_last_area: u32 = 0,
    inline_deflate_seen: bool = false,
    /// Encoded frames (stage enc) decode into the same mirror; logical
    /// frames seen, parts per kind, video tiles dropped, and whether
    /// each logical frame is acknowledged (the GUI always does).
    enc_recv: frameenc.Receiver = .{},
    enc_seq: u32 = 0,
    enc_video_parts: u32 = 0,
    enc_lossless_parts: u32 = 0,
    enc_dropped: u32 = 0,
    enc_ack: bool = true,
    /// Accessibility stream: every `ev_a11y_tree` node rendered as one
    /// `[id] role "name"` line, so assertions can grep roles + names.
    ax_log: [64 * 1024]u8 = @splat(0),
    ax_log_len: usize = 0,
    ax_seq: u32 = 0,
    ax_loc_seq: u32 = 0,
    ax_event_seq: u32 = 0,
    /// The same mirror the GUI keeps, so a stage can resolve a node's
    /// absolute rect exactly the way the projection does.
    ax_mirror: axtree.Tree = undefined,
    ax_mirror_live: bool = false,
    ax_caret_seq: u32 = 0,
    ax_caret_focus_id: u32 = 0,
    ax_caret_focus_off: i32 = 0,
    ax_caret_anchor_off: i32 = 0,
    /// The last NON-COLLAPSED caret seen. A selection assertion must
    /// not depend on the final state: focusing a field and selecting
    /// in it produces several caret frames, and the engine may well
    /// collapse again afterwards.
    ax_sel_seen: bool = false,
    ax_sel_anchor: i32 = 0,
    ax_sel_focus: i32 = 0,
    /// Every caret frame as one line, so a failure can show what the
    /// engine actually reported instead of just the last value.
    ax_caret_log: [4 * 1024]u8 = @splat(0),
    ax_caret_log_len: usize = 0,
    /// Only context teardown enables this: CEF may terminate on a signal
    /// after the last context-backed browser closes, which the stage's
    /// tolerant reaper already accepts.
    teardown_allow_close: bool = false,
    /// Stage cap: the last `capture_list` / `capture_body` / `net_log`
    /// payloads, raw, and a counter per kind to wait on.
    cap_list_raw: std.ArrayList(u8) = .empty,
    cap_list_seq: u32 = 0,
    cap_body_raw: std.ArrayList(u8) = .empty,
    cap_body_seq: u32 = 0,
    net_log_raw: std.ArrayList(u8) = .empty,
    net_log_seq: u32 = 0,

    fn deinit(self: *Client) void {
        self.cap_list_raw.deinit(self.gpa);
        self.cap_body_raw.deinit(self.gpa);
        self.net_log_raw.deinit(self.gpa);
        if (self.ax_mirror_live) {
            self.ax_mirror.deinit();
            self.ax_mirror_live = false;
        }
        if (self.inline_pix.len != 0) self.gpa.free(self.inline_pix);
        self.enc_recv.deinit(self.gpa);
        self.unmap();
        if (self.fb_fd >= 0) _ = c.close(self.fb_fd);
        if (self.dev_fb_fd >= 0) _ = c.close(self.dev_fb_fd);
        if (self.ext_popup_fb_fd >= 0) _ = c.close(self.ext_popup_fb_fd);
        if (self.pp_fb_fd >= 0) _ = c.close(self.pp_fb_fd);
        for (self.fds[0..self.nfds]) |fd| _ = c.close(fd);
        self.in.deinit(self.gpa);
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }

    fn unmap(self: *Client) void {
        if (self.map.len == 0) return;
        _ = c.munmap(self.map.ptr, self.map.len);
        self.map = &.{};
    }

    fn send(self: *Client, value: anytype) void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);
        proto.encode(self.gpa, &buf, value) catch fail("encode");
        var off: usize = 0;
        while (off < buf.items.len) {
            const n = c.write(self.fd, buf.items.ptr + off, buf.items.len - off);
            if (n <= 0) fail("write to helper");
            off += @intCast(n);
        }
    }

    fn sendSemantic(self: *Client, request: u32, value: anytype) void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.gpa);
        proto.encodePayload(self.gpa, &payload, value) catch fail("semantic payload encode");
        self.send(proto.SemRequest{
            .request = request,
            .kind = @intFromEnum(@TypeOf(value).tag),
            .payload = .{ .s = payload.items },
        });
    }

    /// Milliseconds until the helper refused `value` for want of scripts.
    fn refusedIn(self: *Client, value: anytype) i64 {
        const request: u32 = 8_800;
        self.sem_result_request = 0;
        self.sendSemantic(request, value);
        const start = nowMs();
        while (self.sem_result_request != request) {
            if (nowMs() - start > 2_000) fail("a page that may run no scripts left " ++ @typeName(@TypeOf(value)) ++ " unanswered");
            self.pump(5);
        }
        if (self.sem_result_refusal != .scripts_blocked) fail("a page that may run no scripts answered " ++ @typeName(@TypeOf(value)) ++ " without its reason");
        return nowMs() - start;
    }

    /// Wait for helper output. The engine paces itself, so nothing has
    /// to be asked for while waiting.
    fn pump(self: *Client, timeout_ms: c_int) void {
        if (self.fd < 0) return;
        const deadline = nowMs() + timeout_ms;
        while (true) {
            const left = deadline - nowMs();
            const slice: c_int = @intCast(std.math.clamp(left, 0, 8));
            if (self.pumpRaw(slice) or nowMs() >= deadline) return;
        }
    }

    /// Watch the helper for `duration_ms` and report how many paints
    /// came back. The measurement primitive of the pacing stages;
    /// `old_client_fps` > 0 additionally sends the retired `frame_request`
    /// at that rate, the way a client that predates self-pacing does.
    fn drive(self: *Client, duration_ms: i64, old_client_fps: i64) struct { requests: u32, paints: u32, ms: i64 } {
        const start = nowMs();
        const end = start + duration_ms;
        const dmg0 = self.paintCount();
        const gap: i64 = if (old_client_fps <= 0) std.math.maxInt(i64) else @divTrunc(1000, old_client_fps);
        var requests: u32 = 0;
        var next_req = start;
        while (nowMs() < end) {
            if (old_client_fps > 0 and nowMs() >= next_req) {
                self.send(proto.FrameRequest{ .view = view_id, .flags = 0 });
                requests += 1;
                next_req = nowMs() + @max(gap, 1);
            }
            _ = self.pumpRaw(1);
        }
        return .{
            .requests = requests,
            .paints = self.paintCount() - dmg0,
            .ms = nowMs() - start,
        };
    }

    /// Paints seen on ANY frame family: the software path reports
    /// `frame_damage`, the GPU path `frame_dmabuf`, the remote path
    /// `frame_inline` — the pacing assertions care only that pixels
    /// happened.
    fn paintCount(self: *const Client) u32 {
        return self.dmg_seq +% self.dma_seq +% self.inline_seq;
    }

    /// (Re)size the in-band mirror to a `w`x`h` surface, zeroed.
    fn inlineMirror(self: *Client, w: u16, h: u16) void {
        if (w == self.iw and h == self.ih) return;
        if (self.inline_pix.len != 0) self.gpa.free(self.inline_pix);
        self.inline_pix = self.gpa.alloc(u8, @as(usize, w) * @as(usize, h) * 4) catch fail("oom");
        @memset(self.inline_pix, 0);
        self.iw = w;
        self.ih = h;
    }

    /// BGRA pixel of the reassembled INLINE surface.
    fn inlinePixel(self: *Client, x: u32, y: u32) [4]u8 {
        const off = (@as(usize, y) * @as(usize, self.iw) + @as(usize, x)) * 4;
        if (off + 4 > self.inline_pix.len) fail("inline pixel outside the surface");
        return .{ self.inline_pix[off], self.inline_pix[off + 1], self.inline_pix[off + 2], self.inline_pix[off + 3] };
    }

    /// Wait until the inline surface's centre matches `want` (BGR).
    fn waitInlineCenter(self: *Client, want: [3]u8, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.iw != 0 and self.ih != 0) {
                const px = self.inlinePixel(self.iw / 2, self.ih / 2);
                if (px[0] == want[0] and px[1] == want[1] and px[2] == want[2]) return true;
            }
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    /// Read whatever is available (up to `timeout_ms`) and fold it into
    /// the observed state. Sends nothing.
    fn pumpRaw(self: *Client, timeout_ms: c_int) bool {
        var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(@ptrCast(&pfd), 1, timeout_ms) <= 0) return false;

        var buf: [64 * 1024]u8 = undefined;
        var iov = c.struct_iovec{ .iov_base = &buf, .iov_len = buf.len };
        var mh = std.mem.zeroes(c.struct_msghdr);
        mh.msg_iov = @ptrCast(&iov);
        mh.msg_iovlen = 1;
        var cbuf: [256]u8 align(@alignOf(c.struct_cmsghdr)) = std.mem.zeroes([256]u8);
        mh.msg_control = &cbuf;
        mh.msg_controllen = cbuf.len;

        const n = c.recvmsg(self.fd, &mh, 0);
        if (n == 0) {
            if (self.teardown_allow_close) {
                _ = c.close(self.fd);
                self.fd = -1;
                return false;
            }
            fail("helper closed the socket");
        }
        if (n < 0) {
            const e = std.c._errno().*;
            if (e == c.EINTR or e == c.EAGAIN) return false;
            if (self.teardown_allow_close and (e == c.ECONNRESET or e == c.EPIPE)) {
                _ = c.close(self.fd);
                self.fd = -1;
                return false;
            }
            std.debug.print("smoke-web: recvmsg errno {d} on client fd {d}\n", .{ e, self.fd });
            if (g_pid > 0) {
                var st: c_int = 0;
                const r = c.waitpid(g_pid, &st, c.WNOHANG);
                if (r == g_pid) {
                    std.debug.print("smoke-web: helper pid {d} exited, status 0x{x} (signal {d})\n", .{ g_pid, st, st & 0x7f });
                } else {
                    std.debug.print("smoke-web: helper pid {d} still alive after the reset\n", .{g_pid});
                }
            }
            fail("recvmsg");
        }
        self.harvestFds(&cbuf, @intCast(mh.msg_controllen));
        self.in.appendSlice(self.gpa, buf[0..@intCast(n)]) catch fail("oom");

        var reader = proto.Reader.init(self.in.items);
        while (reader.next() catch fail("malformed frame")) |frame| self.handle(frame);
        const used = reader.consumed();
        if (used != 0) {
            const rest = self.in.items.len - used;
            std.mem.copyForwards(u8, self.in.items[0..rest], self.in.items[used..]);
            self.in.shrinkRetainingCapacity(rest);
        }
        return true;
    }

    /// Walk the control buffer by hand — CMSG_* are macros translate-c
    /// does not export.
    fn harvestFds(self: *Client, cbuf: []align(@alignOf(c.struct_cmsghdr)) u8, len: usize) void {
        const hdr_size = @sizeOf(c.struct_cmsghdr);
        var off: usize = 0;
        while (off + hdr_size <= len) {
            const hdr: *const c.struct_cmsghdr = @ptrCast(@alignCast(&cbuf[off]));
            const clen: usize = @intCast(hdr.cmsg_len);
            if (clen < hdr_size or off + clen > len) break;
            if (hdr.cmsg_level == c.SOL_SOCKET and hdr.cmsg_type == c.SCM_RIGHTS) {
                var i: usize = 0;
                while (i + @sizeOf(c_int) <= clen - hdr_size) : (i += @sizeOf(c_int)) {
                    var fd: c_int = undefined;
                    @memcpy(std.mem.asBytes(&fd), cbuf[off + hdr_size + i ..][0..@sizeOf(c_int)]);
                    if (self.nfds == self.fds.len) fail("too many descriptors queued");
                    self.fds[self.nfds] = fd;
                    self.nfds += 1;
                }
            }
            off += std.mem.alignForward(usize, clen, @alignOf(c.struct_cmsghdr));
        }
    }

    fn takeFd(self: *Client) c_int {
        if (self.nfds == 0) fail("frame_buffer without an SCM_RIGHTS descriptor");
        const fd = self.fds[0];
        var i: usize = 1;
        while (i < self.nfds) : (i += 1) self.fds[i - 1] = self.fds[i];
        self.nfds -= 1;
        return fd;
    }

    fn handle(self: *Client, frame: proto.Frame) void {
        switch (frame.tag) {
            .hello_ack => {
                const ack = proto.HelloAck.decodeAlloc(frame.payload, self.gpa) catch fail("hello_ack decode");
                defer self.gpa.free(ack.caps);
                self.ack_proto = ack.proto;
                self.ack_caps = proto.parseCaps(ack.caps);
            },
            .ev_observe_view => {
                const ev = proto.decode(proto.EvObserveView, frame.payload) catch fail("ev_observe_view decode");
                self.obs_seq += 1;
                if (ev.state == proto.observe_view_present) self.obs_present_seq += 1;
                if (ev.state == proto.observe_view_gone) self.obs_gone_seq += 1;
                self.obs_target = ev.target;
                self.obs_owner = ev.owner;
                self.obs_state = ev.state;
                self.obs_opener = ev.opener;
                self.obs_w = ev.w;
                self.obs_h = ev.h;
                self.obs_url_len = @min(ev.url.len, self.obs_url.len);
                @memcpy(self.obs_url[0..self.obs_url_len], ev.url[0..self.obs_url_len]);
                self.obs_title_len = @min(ev.title.len, self.obs_title.len);
                @memcpy(self.obs_title[0..self.obs_title_len], ev.title[0..self.obs_title_len]);
            },
            .ev_observe_state => {
                const ev = proto.decode(proto.EvObserveState, frame.payload) catch fail("ev_observe_state decode");
                self.ost_seq += 1;
                self.ost_view = ev.view;
                self.ost_target = ev.target;
                self.ost_state = ev.state;
                self.ost_control = ev.control;
                self.ost_w = ev.w;
                self.ost_h = ev.h;
                self.ost_reason_len = @min(ev.reason.len, self.ost_reason.len);
                @memcpy(self.ost_reason[0..self.ost_reason_len], ev.reason[0..self.ost_reason_len]);
            },
            .ev_view_watchers => {
                const ev = proto.decode(proto.EvViewWatchers, frame.payload) catch fail("ev_view_watchers decode");
                self.vw_seq += 1;
                self.vw_view = ev.view;
                self.vw_watchers = ev.watchers;
                self.vw_controllers = ev.controllers;
            },
            .ev_flushed => {
                const f = proto.decode(proto.EvFlushed, frame.payload) catch fail("ev_flushed decode");
                self.last_flush_token = f.token;
                self.flushed_seq += 1;
            },
            .ev_frame_repainted => {
                const ev = proto.decode(proto.EvFrameRepainted, frame.payload) catch fail("ev_frame_repainted decode");
                self.repaint_token = ev.token;
                self.repaint_outcome = ev.outcome;
                self.repaint_dmg_seq = self.dmg_seq;
                self.repaint_seq += 1;
            },
            .frame_inline => {
                const fi = proto.FrameInline.decodeAlloc(frame.payload, self.gpa) catch fail("frame_inline decode");
                defer self.gpa.free(fi.rects);
                if (fi.w == 0 or fi.h == 0) fail("frame_inline with a zero surface");
                self.inlineMirror(fi.w, fi.h);
                var area: u32 = 0;
                for (fi.rects) |r| {
                    if (@as(u32, r.x) + r.w > fi.w or @as(u32, r.y) + r.h > fi.h)
                        fail("frame_inline rect outside the surface");
                    const raw_len: usize = @as(usize, r.w) * @as(usize, r.h) * 4;
                    const row_bytes: usize = @as(usize, r.w) * 4;
                    var decoded: []const u8 = undefined;
                    var scratch: ?[]u8 = null;
                    defer if (scratch) |sc| self.gpa.free(sc);
                    switch (r.enc) {
                        proto.inline_enc_raw => {
                            if (r.data.len != raw_len) fail("frame_inline raw length mismatch");
                            decoded = r.data;
                        },
                        proto.inline_enc_deflate => {
                            const sc = self.gpa.alloc(u8, raw_len) catch fail("oom");
                            scratch = sc;
                            decoded = zpool.decompress(r.data, sc) catch fail("frame_inline deflate corrupt");
                            self.inline_deflate_seen = true;
                        },
                        else => fail("frame_inline unknown encoding"),
                    }
                    var row: usize = 0;
                    while (row < r.h) : (row += 1) {
                        const off = (@as(usize, r.y) + row) * @as(usize, fi.w) * 4 + @as(usize, r.x) * 4;
                        @memcpy(self.inline_pix[off..][0..row_bytes], decoded[row * row_bytes ..][0..row_bytes]);
                    }
                    area += @as(u32, r.w) * @as(u32, r.h);
                }
                self.inline_last_area = area;
                self.inline_view = fi.view;
                self.inline_seq += 1;
            },
            .frame_encoded => {
                const fe = proto.FrameEncoded.decodeAlloc(frame.payload, self.gpa) catch fail("frame_encoded decode");
                defer self.gpa.free(fe.parts);
                if (fe.w == 0 or fe.h == 0) fail("frame_encoded with a zero surface");
                self.inlineMirror(fe.w, fe.h);
                for (fe.parts) |p| {
                    switch (p.kind) {
                        proto.encoded_video => self.enc_video_parts += 1,
                        proto.encoded_lossless => self.enc_lossless_parts += 1,
                        else => fail("frame_encoded part of an unknown kind"),
                    }
                    switch (self.enc_recv.apply(self.gpa, self.inline_pix, fe.w, fe.h, p) catch fail("oom")) {
                        .rect => {},
                        .dropped => self.enc_dropped += 1,
                        .malformed => fail("frame_encoded part does not describe the surface"),
                    }
                }
                self.inline_view = fe.view;
                if (fe.last != 0) {
                    self.enc_seq += 1;
                    if (self.enc_ack) self.send(proto.FrameAck{ .view = fe.view, .serial = fe.serial });
                }
            },
            .ev_a11y_tree => {
                const ev = proto.decode(proto.EvA11yTree, frame.payload) catch fail("ev_a11y_tree decode");
                self.ax_seq += 1;
                var it = proto.A11yNodeIter.init(ev.nodes.s);
                while (it.next() catch fail("ev_a11y_tree node decode")) |n| {
                    var line: [512]u8 = undefined;
                    const s = std.fmt.bufPrint(&line, "[{d}] {s} \"{s}\" s={x}\n", .{ n.id, n.role, n.name, n.state }) catch continue;
                    const room = self.ax_log.len - self.ax_log_len;
                    const take = @min(room, s.len);
                    @memcpy(self.ax_log[self.ax_log_len..][0..take], s[0..take]);
                    self.ax_log_len += take;
                }
                if (!self.ax_mirror_live) {
                    self.ax_mirror = axtree.Tree.init(self.gpa);
                    self.ax_mirror_live = true;
                }
                // A dropped tree leaves the mirror STALE, and stages 22k
                // and 36 then assert against the previous snapshot and
                // pass for the wrong reason.
                self.ax_mirror.applyTree(ev) catch |e| {
                    std.debug.print(
                        "smoke-web: ev_a11y_tree #{d} (view {d}, root {d}, {d} node bytes) rejected: {s}\n",
                        .{ self.ax_seq, ev.view, ev.root_id, ev.nodes.s.len, @errorName(e) },
                    );
                    fail("ev_a11y_tree could not be applied to the mirror");
                };
            },
            .ev_cookies => {
                const ev = proto.EvCookies.decodeAlloc(frame.payload, self.gpa) catch fail("ev_cookies decode");
                defer self.gpa.free(ev.entries);
                self.cookie_seq += 1;
                self.cookie_req = ev.req;
                self.cookie_ok = ev.ok;
                self.cookie_total = ev.total;
                self.cookie_shown = @intCast(ev.entries.len);
                self.cookie_names_len = 0;
                for (ev.entries) |e| {
                    var line: [512]u8 = undefined;
                    const s = std.fmt.bufPrint(&line, "{s}\n", .{e.name}) catch continue;
                    const room = self.cookie_names.len - self.cookie_names_len;
                    const take = @min(room, s.len);
                    @memcpy(self.cookie_names[self.cookie_names_len..][0..take], s[0..take]);
                    self.cookie_names_len += take;
                    if (std.mem.eql(u8, e.name, cookie_probe)) {
                        self.cookie_flags = e.flags;
                        self.cookie_value_len = e.value_len;
                    }
                }
            },
            .ev_cookie_change => {
                const ev = proto.decode(proto.EvCookieChange, frame.payload) catch fail("ev_cookie_change decode");
                const st = self.ck orelse return;
                st.seq += 1;
                var e: CkCookie = .{};
                e.fill(ev.cookie);
                e.context = ev.context;
                e.cause = ev.cause;
                e.removed = ev.removed;
                CkCookie.put(&e.url, &e.url_len, ev.url);
                st.q[st.head] = e;
                st.head = (st.head + 1) % st.q.len;
            },
            .ev_cookie_apply_done => {
                const ev = proto.decode(proto.EvCookieApplyDone, frame.payload) catch fail("ev_cookie_apply_done decode");
                const st = self.ck orelse return;
                st.apply_seq += 1;
                st.apply_req = ev.req;
                st.apply_ok = ev.ok;
                st.apply_reason_len = @min(ev.reason.len, st.apply_reason.len);
                @memcpy(st.apply_reason[0..st.apply_reason_len], ev.reason[0..st.apply_reason_len]);
            },
            .ev_cookie_dump => {
                const ev = proto.EvCookieDump.decodeAlloc(frame.payload, self.gpa) catch fail("ev_cookie_dump decode");
                defer self.gpa.free(ev.cookies);
                const st = self.ck orelse return;
                st.dump_seq += 1;
                st.dump_req = ev.req;
                st.dump_ok = ev.ok;
                st.dump_cursor = ev.cursor;
                st.dump_next = ev.next_cursor;
                st.dump_more = ev.more;
                st.dump_total = ev.total;
                st.dump_n = @min(ev.cookies.len, st.dump.len);
                for (ev.cookies[0..st.dump_n], 0..) |ck, i| {
                    st.dump[i] = .{};
                    st.dump[i].fill(ck);
                    st.dump[i].context = ev.context;
                }
            },
            .ev_sitedata_done => {
                const ev = proto.decode(proto.EvSitedataDone, frame.payload) catch fail("ev_sitedata_done decode");
                self.site_done_seq += 1;
                self.site_done_req = ev.req;
                self.site_done_ok = ev.ok;
                self.site_done_kind = ev.kind;
                self.site_removed = ev.removed;
                self.site_detail_len = @min(ev.detail.len, self.site_detail.len);
                @memcpy(self.site_detail[0..self.site_detail_len], ev.detail[0..self.site_detail_len]);
            },
            .ev_a11y_loc => {
                _ = proto.decode(proto.EvA11yLoc, frame.payload) catch fail("ev_a11y_loc decode");
                self.ax_loc_seq += 1;
            },
            .ev_a11y_event => {
                _ = proto.decode(proto.EvA11yEvent, frame.payload) catch fail("ev_a11y_event decode");
                self.ax_event_seq += 1;
            },
            .ev_a11y_caret => {
                const ev = proto.decode(proto.EvA11yCaret, frame.payload) catch fail("ev_a11y_caret decode");
                self.ax_caret_seq += 1;
                self.ax_caret_focus_id = ev.focus_id;
                self.ax_caret_focus_off = ev.focus_offset;
                self.ax_caret_anchor_off = ev.anchor_offset;
                if (ev.anchor_offset != ev.focus_offset or ev.anchor_id != ev.focus_id) {
                    self.ax_sel_seen = true;
                    self.ax_sel_anchor = ev.anchor_offset;
                    self.ax_sel_focus = ev.focus_offset;
                }
                var cline: [128]u8 = undefined;
                const cs = std.fmt.bufPrint(&cline, "a={d}@{d} f={d}@{d}\n", .{
                    ev.anchor_id, ev.anchor_offset, ev.focus_id, ev.focus_offset,
                }) catch "";
                const croom = self.ax_caret_log.len - self.ax_caret_log_len;
                const ctake = @min(croom, cs.len);
                @memcpy(self.ax_caret_log[self.ax_caret_log_len..][0..ctake], cs[0..ctake]);
                self.ax_caret_log_len += ctake;
                if (self.ax_mirror_live) self.ax_mirror.applyCaret(ev);
            },
            .frame_buffer => {
                const fb = proto.decode(proto.FrameBuffer, frame.payload) catch fail("frame_buffer decode");
                const fd = self.takeFd();
                if (self.dev_view != 0 and fb.view == self.dev_view) {
                    if (self.dev_fb_fd >= 0) _ = c.close(self.dev_fb_fd);
                    self.dev_fb_fd = fd;
                    self.dev_fb = fb;
                    self.dev_fb_seq += 1;
                    return;
                }
                if (fb.view >= proto.WEBEXT_POPUP_VIEW_BASE) {
                    if (self.ext_popup_fb_fd >= 0) _ = c.close(self.ext_popup_fb_fd);
                    self.ext_popup_fb_fd = fd;
                    self.ext_popup_fb = fb;
                    self.ext_popup_fb_seq += 1;
                    return;
                }
                if (self.pp_view != 0 and fb.view == self.pp_view) {
                    if (self.pp_fb_fd >= 0) _ = c.close(self.pp_fb_fd);
                    self.pp_fb_fd = fd;
                    self.pp_fb_seq += 1;
                    return;
                }
                self.unmap();
                if (self.fb_fd >= 0) _ = c.close(self.fb_fd);
                self.fb_fd = fd;
                self.fb = fb;
                self.fb_seq += 1;
            },
            .frame_dmabuf => {
                const f = proto.FrameDmabuf.decodeFrom(frame.payload) catch fail("frame_dmabuf decode");
                // One descriptor per plane, and each must name a real
                // object: a frame whose fds do not survive the trip is
                // a leak on one side and a black pane on the other.
                var i: usize = 0;
                while (i < f.nplanes) : (i += 1) {
                    const fd = self.takeFd();
                    var st: c.struct_stat = undefined;
                    if (c.fstat(fd, &st) != 0) fail("frame_dmabuf: a plane descriptor is not a live object");
                    _ = c.close(fd);
                }
                self.dma = f;
                self.dma_seq += 1;
                var known = false;
                for (self.dma_ids[0..self.dma_nids]) |id| {
                    if (id == f.buf_id) known = true;
                }
                if (!known and self.dma_nids < self.dma_ids.len) {
                    self.dma_ids[self.dma_nids] = f.buf_id;
                    self.dma_nids += 1;
                }
            },
            .frame_damage => {
                const d = proto.FrameDamage.decodeAlloc(frame.payload, self.gpa) catch fail("frame_damage decode");
                defer self.gpa.free(d.rects);
                if (self.dev_view != 0 and d.view == self.dev_view) {
                    self.dev_dmg_seq += 1;
                    return;
                }
                if (self.ext_popup_view != 0 and d.view == self.ext_popup_view) {
                    self.ext_popup_dmg_seq += 1;
                    return;
                }
                self.dmg_buf = d.buf_id;
                self.dmg_seq += 1;
            },
            .ev_devtools_view => {
                const e = proto.decode(proto.EvDevToolsView, frame.payload) catch fail("ev_devtools_view decode");
                self.dev_view = e.devtools;
                self.dev_reason_len = @min(e.reason.len, self.dev_reason.len);
                @memcpy(self.dev_reason[0..self.dev_reason_len], e.reason[0..self.dev_reason_len]);
                self.dev_reply_seq += 1;
            },
            .ev_download_offer => {
                const o = proto.decode(proto.EvDownloadOffer, frame.payload) catch fail("ev_download_offer decode");
                self.dl_view = o.view;
                self.dl_id = o.id;
                self.dl_total = o.total;
                self.dl_name_len = @min(o.name.len, self.dl_name.len);
                @memcpy(self.dl_name[0..self.dl_name_len], o.name[0..self.dl_name_len]);
                self.dl_url_len = @min(o.url.len, self.dl_url.len);
                @memcpy(self.dl_url[0..self.dl_url_len], o.url[0..self.dl_url_len]);
                self.dl_req = o.req;
                self.dl_offer_seq += 1;
            },
            .ev_stream_open => {
                const ev = proto.decode(proto.EvStreamOpen, frame.payload) catch fail("ev_stream_open decode");
                self.stream_open_seq += 1;
                self.stream_open_ok = ev.err.len == 0;
            },
            .ev_stream_closed => {
                const ev = proto.decode(proto.EvStreamClosed, frame.payload) catch fail("ev_stream_closed decode");
                self.stream_closed_seq += 1;
                self.stream_closed_view = ev.view;
            },
            .ev_motion_pack => {
                const ev = proto.decode(proto.EvMotionPack, frame.payload) catch fail("ev_motion_pack decode");
                self.motion_pack_ok = ev.ok;
                self.motion_pack_reaches = ev.reaches;
                if (ev.ok == 0) std.debug.print("smoke-web: motion pack refused: {s}\n", .{ev.msg});
                self.motion_pack_seq += 1;
            },
            .ev_motion_done => {
                const ev = proto.decode(proto.EvMotionDone, frame.payload) catch fail("ev_motion_done decode");
                self.motion_done_ok = ev.ok;
                self.motion_done_ms = ev.duration_ms;
                if (ev.ok == 0) std.debug.print("smoke-web: motion request {d} failed: {s}\n", .{ ev.req, ev.msg });
                self.motion_done_seq += 1;
            },
            .ev_download_progress => {
                const p = proto.decode(proto.EvDownloadProgress, frame.payload) catch fail("ev_download_progress decode");
                self.dl_prog_id = p.id;
                self.dl_received = p.received;
                self.dl_prog_total = p.total;
                self.dl_done = p.done;
                self.dl_failed = p.failed;
                self.dl_prog_req = p.req;
                self.dl_staging_len = @min(p.path.len, self.dl_staging.len);
                @memcpy(self.dl_staging[0..self.dl_staging_len], p.path[0..self.dl_staging_len]);
                self.dl_staging[self.dl_staging_len] = 0;
                self.dl_prog_seq += 1;
            },
            .ev_print_pdf_done => {
                const p = proto.decode(proto.EvPrintPdfDone, frame.payload) catch fail("ev_print_pdf_done decode");
                self.print_ok = p.ok;
                self.print_path_len = @min(p.path.len, self.print_path.len);
                @memcpy(self.print_path[0..self.print_path_len], p.path[0..self.print_path_len]);
                self.print_staged_len = @min(p.staged.len, self.print_staged.len - 1);
                @memcpy(self.print_staged[0..self.print_staged_len], p.staged[0..self.print_staged_len]);
                self.print_staged[self.print_staged_len] = 0;
                self.print_seq += 1;
            },
            .ev_webext_state => {
                const st = proto.decode(proto.EvWebextState, frame.payload) catch fail("ev_webext_state decode");
                self.we_ok = st.ok;
                self.we_enabled = st.enabled;
                self.we_name_len = @min(st.name.len, self.we_name.len);
                @memcpy(self.we_name[0..self.we_name_len], st.name[0..self.we_name_len]);
                self.we_err_len = @min(st.err.len, self.we_err.len);
                @memcpy(self.we_err[0..self.we_err_len], st.err[0..self.we_err_len]);
                self.we_seq += 1;
            },
            .ev_webext_install_prepared => {
                const ev = proto.decode(proto.EvWebextInstallPrepared, frame.payload) catch fail("ev_webext_install_prepared decode");
                self.we_prepare_req = ev.req;
                self.we_prepare_ok = ev.ok;
                self.we_prepare_err_len = @min(ev.err.len, self.we_prepare_err.len);
                @memcpy(self.we_prepare_err[0..self.we_prepare_err_len], ev.err[0..self.we_prepare_err_len]);
                self.we_prepare_seq += 1;
            },
            .ev_webext_actions => {
                const ev = proto.decode(proto.EvWebextActions, frame.payload) catch fail("ev_webext_actions decode");
                self.action_view = ev.view;
                self.action_json_len = @min(ev.actions_json.len, self.action_json.len);
                @memcpy(self.action_json[0..self.action_json_len], ev.actions_json[0..self.action_json_len]);
                self.action_seq += 1;
            },
            .ev_webext_popup => {
                const ev = proto.decode(proto.EvWebextPopup, frame.payload) catch fail("ev_webext_popup decode");
                self.ext_popup_owner = ev.owner_view;
                self.ext_popup_view = ev.popup_view;
                self.ext_popup_state = ev.state;
                self.ext_popup_detail_len = @min(ev.detail.len, self.ext_popup_detail.len);
                @memcpy(self.ext_popup_detail[0..self.ext_popup_detail_len], ev.detail[0..self.ext_popup_detail_len]);
                self.ext_popup_seq += 1;
            },
            .ev_webext_open_popup => {
                const ev = proto.decode(proto.EvWebextOpenPopup, frame.payload) catch fail("ev_webext_open_popup decode");
                self.open_popup_view = ev.view;
                self.open_popup_req = ev.req;
                self.open_popup_id_len = @min(ev.id.len, self.open_popup_id.len);
                @memcpy(self.open_popup_id[0..self.open_popup_id_len], ev.id[0..self.open_popup_id_len]);
                self.open_popup_seq += 1;
            },
            .ev_webext_wreq_stats => {
                const st = proto.decode(proto.EvWebextWreqStats, frame.payload) catch fail("ev_webext_wreq_stats decode");
                self.wq_seen = true;
                self.wq_matched = st.matched;
                self.wq_held = st.held;
                self.wq_cancelled = st.cancelled;
                self.wq_redirected = st.redirected;
                self.wq_headers_modified = st.headers_modified;
                self.wq_hdr_recv_dropped = st.headers_received_dropped;
                self.wq_timed_out = st.timed_out;
                self.wq_failed_open = st.failed_open;
            },
            .ev_console => {
                // Only echoed when asked for. A WebExtensions failure is
                // almost always a page-console error inside the
                // background page, which is otherwise invisible: the
                // page is hidden and never announced.
                if (g_echo_console) {
                    const m = proto.decode(proto.EvConsole, frame.payload) catch return;
                    std.debug.print("  [console v{d} l{d}] {s}\n", .{ m.view, m.level, m.msg });
                }
            },
            .ev_upload => {
                const u = proto.decode(proto.EvUpload, frame.payload) catch fail("ev_upload decode");
                self.up_view = u.view;
                self.up_req = u.req;
                self.up_outcome = u.outcome;
                self.up_chooser = u.chooser;
                self.up_seq += 1;
            },
            .ev_page_popup => {
                const p = proto.decode(proto.EvPagePopup, frame.payload) catch fail("ev_page_popup decode");
                self.pp_owner = p.owner_view;
                self.pp_view = p.popup_view;
                self.pp_chromeless = p.chromeless;
                self.pp_w = p.w;
                self.pp_h = p.h;
                if (p.state == proto.page_popup_opened) {
                    self.pp_opened_seq += 1;
                    self.pp_title_len = 0;
                    self.pp_policy_known = p.policy != null;
                    self.pp_policy_serial = 0;
                    self.pp_policy_max_requests = 0;
                    if (p.policy) |inherited| if (inherited.s.len != 0) {
                        const policy = proto.NetPolicySet.decodeAlloc(inherited.s, self.gpa) catch fail("popup policy snapshot decode");
                        defer self.gpa.free(policy.allow_top);
                        defer self.gpa.free(policy.allow_sub);
                        if (policy.view != p.popup_view) fail("popup policy snapshot names another view");
                        self.pp_policy_serial = policy.serial;
                        self.pp_policy_max_requests = policy.max_requests;
                    };
                } else if (p.state == proto.page_popup_closed) {
                    self.pp_closed_seq += 1;
                }
            },
            .ev_crashed => self.crashed = true,
            .ev_page_hung => {
                const h = proto.decode(proto.EvPageHung, frame.payload) catch fail("ev_page_hung decode");
                self.page_hung = h.hung != 0;
                if (h.hung != 0) self.n_hung += 1;
            },
            .ev_nav_history => {
                const ev = proto.EvNavHistory.decodeAlloc(frame.payload, self.gpa) catch fail("ev_nav_history decode");
                defer self.gpa.free(ev.visits);
                var w = std.Io.Writer.fixed(&self.past);
                for (ev.visits, 0..) |v, i| {
                    const path = std.mem.lastIndexOfScalar(u8, v.url, '/') orelse 0;
                    w.print("{s}{s}{s}", .{ if (i == 0) "" else " ", if (i == ev.at) "*" else "", v.url[path..] }) catch fail("ev_nav_history is too long");
                }
                self.past_len = w.end;
            },
            .ev_login_used => {
                const l = proto.decode(proto.EvLoginUsed, frame.payload) catch fail("ev_login_used decode");
                const text = std.fmt.bufPrint(&self.login_used, "{s} {s} {s}", .{ l.origin, l.login, l.password }) catch fail("ev_login_used is too long");
                self.login_used_len = text.len;
                self.n_logins += 1;
            },
            .ev_title => {
                const t = proto.decode(proto.EvTitle, frame.payload) catch fail("ev_title decode");
                if (self.pp_view != 0 and t.view == self.pp_view) {
                    self.pp_title_len = @min(t.title.len, self.pp_title.len);
                    @memcpy(self.pp_title[0..self.pp_title_len], t.title[0..self.pp_title_len]);
                    return;
                }
                if (self.title_watch_view != 0 and t.view == self.title_watch_view and
                    std.mem.startsWith(u8, t.title, self.title_watch_prefix)) self.title_watch_hit = true;
                self.title_view = t.view;
                self.title_len = @min(t.title.len, self.title.len);
                @memcpy(self.title[0..self.title_len], t.title[0..self.title_len]);
            },
            .ev_clipboard_text => {
                const t = proto.decode(proto.EvClipboardText, frame.payload) catch fail("ev_clipboard_text decode");
                self.clip_seq += 1;
                self.clip_view = t.view;
                self.clip_echo = t.seq;
                self.clip_len = @min(t.text.s.len, self.clip.len);
                @memcpy(self.clip[0..self.clip_len], t.text.s[0..self.clip_len]);
            },
            .ev_net_policy => {
                const p = proto.decode(proto.EvNetPolicy, frame.payload) catch fail("ev_net_policy decode");
                self.pol_seq += 1;
                self.pol_view = p.view;
                self.pol_serial = p.serial;
                self.pol_active = p.active;
                if (p.view == self.pol_probe_view) {
                    self.pol_probe_seq += 1;
                    self.pol_probe_active = p.active;
                    self.pol_probe_serial = p.serial;
                    self.pol_probe_denied = 0;
                    for (p.denied) |n| self.pol_probe_denied += n;
                }
            },
            .ev_hover_text => {
                const p = proto.decode(proto.EvHoverText, frame.payload) catch fail("ev_hover_text decode");
                if (p.kind >= self.hover.len or p.text.len > 2048) fail("ev_hover_text out of range");
                // A stage's own page can be a long `data:` link.
                const h = &self.hover[p.kind];
                h.len = @min(p.text.len, h.buf.len);
                @memcpy(h.buf[0..h.len], p.text[0..h.len]);
            },
            .ev_find_result => {
                self.found = proto.decode(proto.EvFindResult, frame.payload) catch fail("ev_find_result decode");
                self.found_seq += self.found.final;
            },
            .ev_favicon => self.favicon_seq += 1,
            .ev_site_icon => {
                const p = proto.decode(proto.EvSiteIcon, frame.payload) catch fail("ev_site_icon decode");
                if (p.w != 0 and !p.valid()) fail("ev_site_icon does not hold what it says");
                self.icon_seq += 1;
                self.icon_w = p.w;
                self.icon_h = p.h;
                const mid = (@as(usize, p.h / 2) * p.w + p.w / 2) * 4;
                self.icon_mid = if (p.w != 0) p.pixels[mid..][0..4].* else @splat(0);
            },
            .ev_key_unused => {
                const p = proto.decode(proto.EvKeyUnused, frame.payload) catch fail("ev_key_unused decode");
                self.unused_key = p.keyval;
                self.unused_seq += 1;
            },
            .ev_fullscreen => {
                const p = proto.decode(proto.EvFullscreen, frame.payload) catch fail("ev_fullscreen decode");
                self.full_on = p.on;
                self.full_seq += 1;
            },
            .ev_popup_request => {
                const p = proto.decode(proto.EvPopupRequest, frame.payload) catch fail("ev_popup_request decode");
                self.popup_view = p.view;
                self.popup_gesture = p.user_gesture;
                self.popup_disposition = p.disposition;
                self.popup_seq += 1;
                self.popup_len = @min(p.url.len, self.popup_url.len);
                @memcpy(self.popup_url[0..self.popup_len], p.url[0..self.popup_len]);
            },
            .sem_result => {
                const result = proto.decode(proto.SemResult, frame.payload) catch fail("sem_result decode");
                self.sem_result_request = result.request;
                self.sem_result_refusal = result.refusal;
                self.handle(.{ .tag = @enumFromInt(result.kind), .payload = result.payload.s });
            },
            .sem_snapshot => {
                const s = proto.decode(proto.SemSnapshot, frame.payload) catch fail("sem_snapshot decode");
                self.sem_kind = s.kind;
                self.sem_last_len = @min(s.payload.s.len, self.sem_last.len);
                @memcpy(self.sem_last[0..self.sem_last_len], s.payload.s[0..self.sem_last_len]);
                const room = self.sem_log.len - self.sem_log_len;
                const n = @min(s.payload.s.len, room);
                @memcpy(self.sem_log[self.sem_log_len..][0..n], s.payload.s[0..n]);
                self.sem_log_len += n;
                self.sem_seq += 1;
            },
            .sem_act_result => {
                const r = proto.decode(proto.SemActResult, frame.payload) catch fail("sem_act_result decode");
                self.act_id = r.id;
                self.act_ok = r.ok;
                self.act_msg_len = @min(r.msg.len, self.act_msg.len);
                @memcpy(self.act_msg[0..self.act_msg_len], r.msg[0..self.act_msg_len]);
                self.act_motion = r.motion;
                self.act_duration = r.duration_ms;
                if (std.mem.indexOf(u8, r.msg, "superseded") != null) self.act_superseded = true;
                if (std.mem.indexOf(u8, r.msg, "interrupted by navigation") != null) self.act_interrupted = true;
                self.act_seq += 1;
            },
            .sem_expand_result => {
                const e = proto.decode(proto.SemExpandResult, frame.payload) catch fail("sem_expand_result decode");
                self.exp_len = @min(e.text.len, self.exp_text.len);
                @memcpy(self.exp_text[0..self.exp_len], e.text[0..self.exp_len]);
                self.exp_seq += 1;
            },
            .sem_query_result => {
                const q = proto.decode(proto.SemQueryResult, frame.payload) catch fail("sem_query_result decode");
                self.query_len = @min(q.payload.s.len, self.query_out.len);
                @memcpy(self.query_out[0..self.query_len], q.payload.s[0..self.query_len]);
                self.query_seq += 1;
            },
            .sem_eval_result => {
                const e = proto.decode(proto.SemEvalResult, frame.payload) catch fail("sem_eval_result decode");
                self.eval_ok = e.ok;
                self.eval_len = @min(e.json.s.len, self.eval_json.len);
                @memcpy(self.eval_json[0..self.eval_len], e.json.s[0..self.eval_len]);
                self.eval_seq += 1;
            },
            .sem_read_result => {
                const r = proto.decode(proto.SemReadResult, frame.payload) catch fail("sem_read_result decode");
                self.md_len = @min(r.markdown.s.len, self.md.len);
                @memcpy(self.md[0..self.md_len], r.markdown.s[0..self.md_len]);
                self.md_seq += 1;
            },
            .sem_read_ids_result => {
                const r = proto.SemReadIdsResult.decodeAlloc(frame.payload, self.gpa) catch fail("sem_read_ids_result decode");
                defer self.gpa.free(r.entities);
                self.md_len = @min(r.markdown.s.len, self.md.len);
                @memcpy(self.md[0..self.md_len], r.markdown.s[0..self.md_len]);
                self.rich_doc = r.doc_gen;
                self.rich_rev = r.rev;
                self.rich_id = 0;
                for (r.entities) |entity| {
                    if (!std.mem.eql(u8, entity.text, "Activate Reader Target")) continue;
                    self.rich_id = entity.id;
                    self.rich_guard = entity.guard;
                    self.rich_kind_len = @min(entity.kind.len, self.rich_kind.len);
                    @memcpy(self.rich_kind[0..self.rich_kind_len], entity.kind[0..self.rich_kind_len]);
                    self.rich_text_len = @min(entity.text.len, self.rich_text.len);
                    @memcpy(self.rich_text[0..self.rich_text_len], entity.text[0..self.rich_text_len]);
                }
                self.md_seq += 1;
            },
            .ev_load => {
                const l = proto.decode(proto.EvLoad, frame.payload) catch fail("ev_load decode");
                if (l.state == @intFromEnum(proto.LoadState.started)) self.load_failed = false;
                if (l.state == @intFromEnum(proto.LoadState.finished)) {
                    self.load_seq += 1;
                    if (std.mem.eql(u8, l.url, "about:blank")) self.blank_load_seq += 1;
                }
            },
            .ev_load_error => {
                const e = proto.decode(proto.EvLoadError, frame.payload) catch fail("ev_load_error decode");
                self.load_err_seq += 1;
                self.load_err_code = e.code;
                self.load_failed = true;
                if (g_echo_console) {
                    std.debug.print("  [load-error v{d} code {d}] {s}: {s}\n", .{ e.view, e.code, e.url, e.msg });
                }
            },
            .ev_load_retry => {
                const e = proto.decode(proto.EvLoadRetry, frame.payload) catch fail("ev_load_retry decode");
                self.load_retry_seq += 1;
                self.load_retry_code = e.code;
                if (g_echo_console) {
                    std.debug.print("  [load-retry v{d} code {d}] {s}: {s}\n", .{ e.view, e.code, e.url, e.msg });
                }
            },
            .ev_view_create_failed => {
                const e = proto.decode(proto.EvViewCreateFailed, frame.payload) catch fail("ev_view_create_failed decode");
                self.view_create_fail_view = e.view;
                self.view_create_fail_context = e.context;
                self.view_create_fail_reason_len = @min(e.reason.len, self.view_create_fail_reason.len);
                @memcpy(self.view_create_fail_reason[0..self.view_create_fail_reason_len], e.reason[0..self.view_create_fail_reason_len]);
                self.view_create_fail_seq += 1;
            },
            .ev_route_refused => {
                const r = proto.decode(proto.EvRouteRefused, frame.payload) catch fail("ev_route_refused decode");
                // Must follow the handshake, never precede it.
                if (self.ack_proto == 0) fail("ev_route_refused arrived before hello_ack");
                self.route_refused_len = @min(r.reason.len, self.route_refused_reason.len);
                @memcpy(self.route_refused_reason[0..self.route_refused_len], r.reason[0..self.route_refused_len]);
                self.route_refused_seq += 1;
            },
            .ev_cert_error => {
                const e = proto.decode(proto.EvCertError, frame.payload) catch fail("ev_cert_error decode");
                self.cert_seq += 1;
                self.cert_view = e.view;
                self.cert_code = e.code;
                self.cert_host_len = @min(e.host.len, self.cert_host.len);
                @memcpy(self.cert_host[0..self.cert_host_len], e.host[0..self.cert_host_len]);
                self.cert_fp_len = @min(e.fingerprint.len, self.cert_fp.len);
                @memcpy(self.cert_fp[0..self.cert_fp_len], e.fingerprint[0..self.cert_fp_len]);
            },
            .ev_permission => {
                const e = proto.decode(proto.EvPermission, frame.payload) catch fail("ev_permission decode");
                self.perm_seq += 1;
                self.perm_id = e.prompt;
                self.perm_types = e.types;
                self.perm_origin_len = @min(e.origin.len, self.perm_origin.len);
                @memcpy(self.perm_origin[0..self.perm_origin_len], e.origin[0..self.perm_origin_len]);
            },
            .ev_nav_state => {
                const s = proto.decode(proto.EvNavState, frame.payload) catch fail("ev_nav_state decode");
                self.nav_back = s.can_back;
                self.nav_fwd = s.can_fwd;
                self.nav_seq += 1;
            },
            .intercept_status => {
                const s = proto.decode(proto.InterceptStatus, frame.payload) catch fail("intercept_status decode");
                self.int_enabled = s.enabled;
                self.int_blocked = s.blocked;
                self.int_total = s.total;
                self.int_rules = s.rules;
                self.int_status_seq += 1;
            },
            .intercept_log => {
                const l = proto.InterceptLog.decodeAlloc(frame.payload, self.gpa) catch fail("intercept_log decode");
                defer l.freeDecoded(self.gpa);
                self.int_log_next = l.next_seq;
                const json = proto.netLogJson(self.gpa, l, true) catch fail("intercept_log json");
                defer self.gpa.free(json);
                self.int_log_len = @min(json.len, self.int_log.len);
                @memcpy(self.int_log[0..self.int_log_len], json[0..self.int_log_len]);
                self.int_log_seq += 1;
            },
            .capture_list => {
                self.cap_list_raw.clearRetainingCapacity();
                self.cap_list_raw.appendSlice(self.gpa, frame.payload) catch fail("oom");
                self.cap_list_seq += 1;
            },
            .capture_body => {
                self.cap_body_raw.clearRetainingCapacity();
                self.cap_body_raw.appendSlice(self.gpa, frame.payload) catch fail("oom");
                self.cap_body_seq += 1;
            },
            .net_log => {
                self.net_log_raw.clearRetainingCapacity();
                self.net_log_raw.appendSlice(self.gpa, frame.payload) catch fail("oom");
                self.net_log_seq += 1;
            },
            .ev_intercept_subscribe_done => {
                const d = proto.decode(proto.EvInterceptSubscribeDone, frame.payload) catch fail("ev_intercept_subscribe_done decode");
                self.sub_serial = d.serial;
                self.sub_active = d.active;
                self.sub_fetched = d.fetched;
                self.sub_updated = d.updated;
                self.sub_failed = d.failed;
                self.sub_rules = d.rules;
                self.sub_done_seq += 1;
            },
            .ev_fedcm_dialog => {
                const d = proto.EvFedcmDialog.decodeAlloc(frame.payload, self.gpa) catch fail("ev_fedcm_dialog decode");
                defer self.gpa.free(d.accounts);
                self.fc_seq += 1;
                self.fc_view = d.view;
                self.fc_dialog = d.dialog;
                self.fc_kind = d.kind;
                self.fc_accounts = @intCast(d.accounts.len);
                self.fc_emails_len = 0;
                for (d.accounts, 0..) |a, i| {
                    if (i != 0 and self.fc_emails_len < self.fc_emails.len) {
                        self.fc_emails[self.fc_emails_len] = ',';
                        self.fc_emails_len += 1;
                    }
                    const n = @min(a.email.len, self.fc_emails.len - self.fc_emails_len);
                    @memcpy(self.fc_emails[self.fc_emails_len..][0..n], a.email[0..n]);
                    self.fc_emails_len += n;
                }
                self.fc_first_flags = if (d.accounts.len != 0) d.accounts[0].flags else 0;
                self.fc_first_terms = d.accounts.len != 0 and d.accounts[0].terms_url.len != 0;
            },
            .ev_fedcm_closed => {
                const d = proto.decode(proto.EvFedcmClosed, frame.payload) catch fail("ev_fedcm_closed decode");
                self.fc_closed_seq += 1;
                self.fc_closed_dialog = d.dialog;
            },
            else => {},
        }
    }

    /// Map the currently announced buffer read-only.
    fn mapBuffer(self: *Client) void {
        const fb = self.fb orelse fail("no frame_buffer announced");
        self.unmap();
        const size: usize = @as(usize, fb.stride) * @as(usize, fb.h);
        const addr = c.mmap(null, size, c.PROT_READ, c.MAP_SHARED, self.fb_fd, 0);
        if (addr == c.MAP_FAILED) fail("mmap of the frame memfd");
        const bytes: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(addr));
        self.map = bytes[0..size];
    }

    /// BGRA pixel at logical (x, y) in the mapped buffer.
    fn pixel(self: *Client, x: u32, y: u32) [4]u8 {
        const fb = self.fb orelse fail("no frame_buffer announced");
        const off = @as(usize, y) * @as(usize, fb.stride) + @as(usize, x) * 4;
        if (off + 4 > self.map.len) fail("pixel outside the mapped buffer");
        return .{ self.map[off], self.map[off + 1], self.map[off + 2], self.map[off + 3] };
    }

    fn evalPayload(self: *Client) []const u8 {
        return self.eval_json[0..self.eval_len];
    }

    /// Evaluate `code` and wait for the answer; returns the raw JSON.
    fn acks(self: *const Client, cap: proto.Cap) bool {
        return self.ack_caps.contains(cap);
    }

    fn evalWait(self: *Client, code: []const u8, want_await: bool, timeout_ms: i64) []const u8 {
        return self.evalWaitView(view_id, code, want_await, timeout_ms);
    }

    fn evalWaitView(self: *Client, view: u32, code: []const u8, want_await: bool, timeout_ms: i64) []const u8 {
        const seq = self.eval_seq;
        self.send(proto.SemEval{
            .view = view,
            .flags = if (want_await) proto.eval_flag_await else 0,
            .timeout_ms = 5000,
            .code = .{ .s = code },
        });
        if (!self.waitSeq(&self.eval_seq, seq, timeout_ms)) fail("no sem_eval_result");
        return self.evalPayload();
    }

    /// Post the whole tab list (`webext_tabs`), the seam that makes
    /// `browser.tabs` and `sender.tab` real. Replace-all by design.
    fn sendTabs(self: *Client, tabs: []const TabSpec) void {
        var buf: [4096]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        w.writeByte('[') catch return;
        for (tabs, 0..) |t, i| {
            if (i != 0) w.writeByte(',') catch return;
            w.print(
                "{{\"id\":{d},\"view\":{d},\"windowId\":0,\"index\":{d},\"active\":{s},\"focusedWindow\":true,\"url\":\"{s}\",\"title\":\"{s}\",\"loading\":false}}",
                .{ t.id, t.view, i, if (t.active) "true" else "false", t.url, t.title },
            ) catch return;
        }
        w.writeByte(']') catch return;
        self.send(proto.WebextTabs{ .tabs_json = buf[0..w.end] });
    }

    fn resetTitle(self: *Client) void {
        self.title_len = 0;
    }

    fn titleSlice(self: *Client) []const u8 {
        return self.title[0..self.title_len];
    }

    fn waitTitle(self: *Client, prefix: []const u8, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (std.mem.startsWith(u8, self.titleSlice(), prefix)) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    /// Wait for a title on `view` starting with `prefix`, received after
    /// this call; other views' titles can neither satisfy nor hide it.
    fn waitViewTitle(self: *Client, view: u32, prefix: []const u8, timeout_ms: i64) bool {
        self.title_watch_view = view;
        self.title_watch_prefix = prefix;
        self.title_watch_hit = false;
        defer self.title_watch_view = 0;
        const deadline = nowMs() + timeout_ms;
        while (!self.title_watch_hit) {
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
        return true;
    }

    /// Wait until the page popup's own title starts with `prefix`.
    fn waitPopupTitle(self: *Client, prefix: []const u8, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (std.mem.startsWith(u8, self.pp_title[0..self.pp_title_len], prefix)) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    fn waitDamageAfter(self: *Client, seq: u32, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.dmg_seq > seq) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    fn waitBufferAfter(self: *Client, seq: u32, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.fb_seq > seq) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    /// Poll intercept status until `min_blocked` requests were blocked
    /// on `view`, driving frames meanwhile.
    fn waitBlocked(self: *Client, min_blocked: u32, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            self.send(proto.InterceptStatusReq{ .view = view_id });
            if (self.int_blocked >= min_blocked) return true;
            if (nowMs() > deadline) return false;
            self.pump(80);
        }
    }

    /// Pull the log and wait for the reply.
    fn pullLog(self: *Client, since: u32, timeout_ms: i64) bool {
        const before = self.int_log_seq;
        self.send(proto.InterceptLogReq{ .view = view_id, .since = since, .max = 64 });
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.int_log_seq > before) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    fn logSlice(self: *Client) []const u8 {
        return self.int_log[0..self.int_log_len];
    }

    fn subscribeWait(self: *Client, hours: u32, urls: []const []const u8, timeout_ms: i64) bool {
        const seq = self.sub_done_seq;
        self.send(proto.InterceptSubscribe{ .update_hours = hours, .urls = urls });
        return self.waitSeq(&self.sub_done_seq, seq, timeout_ms);
    }

    fn sawPopup(self: *Client, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.popup_url[0..self.popup_len], needle) != null;
    }

    fn waitPopup(self: *Client, needle: []const u8, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (std.mem.indexOf(u8, self.popup_url[0..self.popup_len], needle) != null) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    fn waitCanForward(self: *Client, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.nav_fwd == 1) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    /// Wait until the centre pixel matches `want` (BGR, alpha ignored),
    /// remapping on every announced buffer so a resize is picked up.
    fn waitCenterColor(self: *Client, want: [3]u8, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        var mapped_seq: u32 = 0;
        while (true) {
            if (self.fb != null and self.fb_seq != mapped_seq) {
                self.mapBuffer();
                mapped_seq = self.fb_seq;
            }
            if (self.map.len != 0) {
                const fb = self.fb.?;
                const px = self.pixel(fb.w / 2, fb.h / 2);
                var ok = true;
                for (0..3) |i| {
                    const diff = @as(i32, px[i]) - @as(i32, want[i]);
                    if (@abs(diff) > 24) ok = false;
                }
                if (ok) return true;
            }
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    fn clickCenter(self: *Client) void {
        const fb = self.fb orelse fail("no frame_buffer announced");
        const x: i32 = @intCast(fb.w / 2);
        const y: i32 = @intCast(fb.h / 2);
        self.clickAt(view_id, x, y);
    }

    fn clickAt(self: *Client, view: u32, x: i32, y: i32) void {
        self.send(proto.InputPointer{ .view = view, .kind = @intFromEnum(proto.PointerKind.move), .x = x, .y = y, .button = 0, .clicks = 0, .mods = 0 });
        self.send(proto.InputPointer{ .view = view, .kind = @intFromEnum(proto.PointerKind.down), .x = x, .y = y, .button = 0, .clicks = 1, .mods = 0 });
        self.send(proto.InputPointer{ .view = view, .kind = @intFromEnum(proto.PointerKind.up), .x = x, .y = y, .button = 0, .clicks = 1, .mods = 0 });
    }

    /// Move over (x, y) until the hover text of `kind` is `want`.
    fn waitHover(self: *Client, kind: u8, x: i32, y: i32, want: []const u8) bool {
        const deadline = nowMs() + 10_000;
        var nudge: i32 = 0;
        while (nowMs() < deadline) : (nudge = 1 - nudge) {
            self.send(proto.InputPointer{ .view = view_id, .kind = @intFromEnum(proto.PointerKind.move), .x = x + nudge, .y = y, .button = 0, .clicks = 0, .mods = 0 });
            _ = self.drive(200, 0);
            const got = &self.hover[kind];
            if (std.mem.eql(u8, got.buf[0..got.len], want)) return true;
        }
        return false;
    }

    fn pressAsking(self: *Client, key: u8) void {
        for ([_]proto.KeyKind{ .down, .up }) |kind|
            self.send(proto.InputKey{ .view = view_id, .kind = @intFromEnum(kind), .keyval = key, .keycode = 0, .mods = proto.mod_ctrl, .text = "", .ask = @intFromBool(kind == .down) });
    }

    /// Send one `frame_repaint` and wait for ITS answer: the outcome, how
    /// long it took and how many paints arrived before it.
    fn repaint(self: *Client, view: u32, timeout_ms: i64) struct { outcome: proto.RepaintOutcome, ms: i64, paints: u32 } {
        const token = self.repaint_token +% 1;
        const dmg0 = self.dmg_seq;
        const t0 = nowMs();
        self.send(proto.FrameRepaint{ .view = view, .token = token });
        while (self.repaint_token != token) {
            if (nowMs() - t0 > timeout_ms) fail("frame_repaint was never answered");
            _ = self.pumpRaw(1);
        }
        return .{ .outcome = @enumFromInt(self.repaint_outcome), .ms = nowMs() - t0, .paints = self.repaint_dmg_seq -% dmg0 };
    }

    /// BGR at logical (x, y) of the buffer announced last, remapped first.
    fn bgrAt(self: *Client, x: u32, y: u32) [3]u8 {
        self.mapBuffer();
        const px = self.pixel(x, y);
        return .{ px[0], px[1], px[2] };
    }

    fn typeKey(self: *Client, keysym: u32, text: []const u8) void {
        self.send(proto.InputKey{ .view = view_id, .kind = @intFromEnum(proto.KeyKind.down), .keyval = keysym, .keycode = 0, .mods = 0, .text = text });
        self.send(proto.InputKey{ .view = view_id, .kind = @intFromEnum(proto.KeyKind.up), .keyval = keysym, .keycode = 0, .mods = 0, .text = "" });
    }

    fn typeAscii(self: *Client, text: []const u8) void {
        for (text, 0..) |ch, i| self.typeKey(ch, text[i .. i + 1]);
    }

    fn resetSem(self: *Client) void {
        self.sem_log_len = 0;
        self.sem_last_len = 0;
    }

    fn semLog(self: *Client) []const u8 {
        return self.sem_log[0..self.sem_log_len];
    }

    fn semLast(self: *Client) []const u8 {
        return self.sem_last[0..self.sem_last_len];
    }

    fn queryPayload(self: *Client) []const u8 {
        return self.query_out[0..self.query_len];
    }

    /// Wait until some snapshot payload received since the last reset
    /// contains `needle`.
    fn waitSem(self: *Client, needle: []const u8, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (std.mem.indexOf(u8, self.semLog(), needle) != null) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    fn waitSeq(self: *Client, which: *u32, seq: u32, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (which.* > seq) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    /// Stable id of the node whose rendered line contains `needle`.
    fn idOfLine(self: *Client, needle: []const u8) ?u32 {
        const hay = self.semLog();
        const at = std.mem.indexOf(u8, hay, needle) orelse return null;
        var i = at;
        while (i > 0) : (i -= 1) {
            if (hay[i] == '[') break;
        }
        if (hay[i] != '[') return null;
        const end = std.mem.indexOfScalarPos(u8, hay, i, ']') orelse return null;
        return std.fmt.parseInt(u32, hay[i + 1 .. end], 10) catch null;
    }

    /// Stable id named by a truncation marker, i.e. `expand [N]`.
    fn idOfExpandMarker(self: *Client) ?u32 {
        const hay = self.semLog();
        const at = std.mem.indexOf(u8, hay, "chars, expand [") orelse return null;
        const open = at + "chars, expand [".len;
        const end = std.mem.indexOfScalarPos(u8, hay, open, ']') orelse return null;
        return std.fmt.parseInt(u32, hay[open..end], 10) catch null;
    }

    /// Ask for a snapshot and wait for the payload it produces.
    fn snapshot(self: *Client, mode: u8, detail: u8) void {
        const seq = self.sem_seq;
        self.send(proto.SemSnapshotReq{ .view = view_id, .mode = mode, .detail = detail, .scope = 0 });
        if (!self.waitSeq(&self.sem_seq, seq, 20_000)) fail("no sem_snapshot for the request");
    }

    /// Wait for a TERMINAL progress frame (`done` or `failed`) for
    /// download `id`.
    fn waitDlTerminal(self: *Client, id: u32, timeout_ms: i64) bool {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (self.dl_prog_id == id and (self.dl_done != 0 or self.dl_failed != 0)) return true;
            if (nowMs() > deadline) return false;
            self.pump(50);
        }
    }

    /// Navigate, wait for the main frame to finish loading, then for a
    /// paint of it.
    fn navigate(self: *Client, url: []const u8) void {
        const load = self.load_seq;
        const dmg = self.dmg_seq;
        self.resetTitle();
        self.send(proto.Navigate{ .view = view_id, .url = url });
        if (!self.waitSeq(&self.load_seq, load, 20_000)) fail("no load-finished after navigate");
        if (!self.waitDamageAfter(dmg, 20_000)) fail("no paint after navigate");
    }
};

/// State bits of the first ax-log line containing `needle` (the log
/// renders `[id] role "name" s=<hex>` per node), or null.
/// A node id from the mirrored tree by role and (optionally) name.
/// An empty `name` matches the first node of that role.
fn axFindNode(cl: *Client, role: []const u8, name: []const u8) u32 {
    if (!cl.ax_mirror_live) return 0;
    var it = cl.ax_mirror.nodes.iterator();
    while (it.next()) |e| {
        const n = e.value_ptr;
        if (!std.mem.eql(u8, n.role, role)) continue;
        if (name.len != 0 and !std.mem.eql(u8, n.name, name)) continue;
        return n.id;
    }
    return 0;
}

/// Absolute rect of a node, resolved through the offset-container
/// chain — the same walk `a11y/webproj.zig` does for GetExtents, which
/// is what a projected press aims at.
fn axAbsRect(tree: *const axtree.Tree, id: u32) ?[4]i32 {
    const n = tree.get(id) orelse return null;
    var x = n.x;
    var y = n.y;
    var cur = n.offset_container;
    var depth: u32 = 0;
    while (cur != 0 and depth < 64) : (depth += 1) {
        const p = tree.get(cur) orelse break;
        x += p.x;
        y += p.y;
        cur = p.offset_container;
    }
    return .{ x, y, n.w, n.h };
}

fn axLineState(log: []const u8, needle: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, log, needle) orelse return null;
    const s_at = std.mem.indexOfPos(u8, log, at, " s=") orelse return null;
    const start = s_at + 3;
    const end = std.mem.indexOfScalarPos(u8, log, start, '\n') orelse log.len;
    return std.fmt.parseInt(u64, log[start..end], 16) catch null;
}

/// Connect to the helper's socket, retrying while it starts CEF up.
fn connectWithRetry(path: [*:0]const u8, path_len: usize) c_int {
    return unixsock.connectWithRetry(path, path_len, g_pid, 60_000) catch |e| switch (e) {
        error.PathTooLong => fail("socket path too long"),
        error.Socket => fail("socket"),
        error.PeerExited => fail("helper exited before it listened"),
        error.Timeout => fail("timed out connecting to the helper"),
    };
}

/// Fork+exec one helper. `extra` is a single additional argv entry (the
/// ozone pin, or "--disable-gpu"), and `no_gpu` sets the environment
/// switch that makes the helper refuse the GPU path outright.
///
/// Stripping the inherited proxy environment is not optional: every
/// fixture this rig serves is on loopback, and a developer environment
/// that exports `HTTP_PROXY` / `HTTPS_PROXY` sends them through it.
/// Chromium's implicit bypass covers a literal `127.0.0.1` url but NOT a
/// named host mapped there by `--host-resolver-rules`, so the https
/// fixtures lose their TLS handshake to a CONNECT the proxy cannot
/// complete and no certificate error ever reaches the client (stage 40).
/// It is done by environment rather than with `--no-proxy-server`
/// because that switch also disables the INSTANCE proxy (`--proxy`)
/// stage 26 configures, and this rig has to test proxying while not
/// being proxied itself.
/// Drop an inherited proxy environment in the forked child (see the
/// docblock above); one home for both spawners.
fn scrubProxyEnv() void {
    for ([_][*:0]const u8{
        "http_proxy", "https_proxy", "all_proxy", "ftp_proxy", "no_proxy",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "FTP_PROXY", "NO_PROXY",
    }) |name| _ = unsetEnv(name);
}

fn spawnHelper(
    exe: [*:0]const u8,
    sock: [*:0]const u8,
    cache: [*:0]const u8,
    extra: ?[*:0]const u8,
    extra2: ?[*:0]const u8,
    no_gpu: bool,
) c.pid_t {
    const pid = c.fork();
    if (pid < 0) fail("fork");
    if (pid != 0) return pid;
    if (no_gpu) _ = c.setenv("SKETERM_WEB_GPU", "0", 1);
    scrubProxyEnv();
    var vec: [10:null]?[*:0]const u8 = @splat(null);
    var n: usize = 0;
    for ([_]?[*:0]const u8{ exe, "--socket", sock, "--cache-dir", cache, extra, extra2 }) |a| {
        if (a) |arg| {
            vec[n] = arg;
            n += 1;
        }
    }
    _ = c.execv(exe, @ptrCast(@constCast(&vec)));
    c._exit(127);
    unreachable;
}

/// Pump `cl` until `probe` records a CONNECT for `expected`. A probe
/// keeps only its FIRST CONNECT, so a stale one (a retry of the page
/// before) is discarded by re-arming until the expected host lands or
/// the deadline passes.
fn waitProbeHost(probe: *ProxyProbe, cl: *Client, expected: []const u8, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        if (probe.seenHost()) |h| {
            if (std.mem.eql(u8, h, expected)) return true;
            std.debug.print("smoke-web: proxy saw \"{s}\" while waiting for \"{s}\"; re-arming\n", .{ h, expected });
            probe.arm();
        }
        cl.pump(100);
    }
    return false;
}

/// Bring a helper down by EXACT pid after its client disconnected.
fn reapHelper(pid: c.pid_t, what: []const u8) void {
    reapHelperTimeout(pid, what, 10_000);
}

/// Reap by exact pid and demand a CLEAN death: neither a signal nor a
/// nonzero exit code, within `timeout_ms` of the client disconnect.
///
/// There is deliberately no signal-tolerating variant: a helper dying on
/// a signal is never expected, because `cef_shutdown` (a `defer` around
/// `srv.run()` in `src/web/main.zig`) cannot run after a crash. The
/// tolerant reap that used to stand here read a use-after-free in our own
/// helper as a CEF shutdown artifact and printed PASS over SIGSEGV on
/// nine separate days.
fn reapHelperTimeout(pid: c.pid_t, what: []const u8, timeout_ms: i64) void {
    const deadline = nowMs() + timeout_ms;
    var status: c_int = 0;
    while (nowMs() < deadline) {
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) {
            g_pid = -1;
            if (status & 0x7f != 0) {
                std.debug.print("smoke-web: {s}: helper signal {d}\n", .{ what, status & 0x7f });
                say(what);
                fail("helper died on a signal");
            }
            if ((status >> 8) & 0xff != 0) {
                std.debug.print("smoke-web: {s}: helper exit code {d}\n", .{ what, (status >> 8) & 0xff });
                say(what);
                fail("helper exited nonzero");
            }
            return;
        }
        _ = c.usleep(50_000);
    }
    say(what);
    fail("helper did not exit within its budget of the disconnect");
}

/// Asks for geolocation the moment it loads (no user gesture is
/// required for that one) and writes the outcome into the title, so
/// the rig can see the DECISION arrive at the page: code 1 is
/// PERMISSION_DENIED, i.e. exactly the answer the client sent.
const geo_page =
    "<html><body>geo<script>navigator.geolocation.getCurrentPosition(" ++
    "function(){document.title='geo:ok'}," ++
    "function(e){document.title='geo:err'+e.code});</script></body></html>";

fn writeFile(dir: []const u8, name: []const u8, body: []const u8) bool {
    var path_buf: [160]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dir, name }, 0) catch return false;
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return false;
    defer _ = c.close(fd);
    return c.write(fd, body.ptr, body.len) == @as(isize, @intCast(body.len));
}

const deck_page = smoke_pdf.deck_page;

/// The same deck without an `@page` margin, so only
/// `print_flag_no_margins` can take the engine's default margins away.
const deck_unmargined_page = smoke_pdf.deckHtml("size:1920px 1080px");

/// Read a PDF the helper wrote; fails the stage when the file is missing
/// or not shaped like an engine PDF.
fn readPdfShape(path: [*:0]const u8, comptime what: []const u8) smoke_pdf.Shape {
    return smoke_pdf.read(path) catch |err| {
        std.debug.print("smoke-web: {s}: reading the PDF failed ({s})\n", .{ what, @errorName(err) });
        fail(what ++ ": the PDF could not be read");
    };
}

/// The deck printed with the CSS page size: three borderless 1440x810pt
/// pages, each with its text still text.
fn expectDeckPdf(path: [*:0]const u8, comptime what: []const u8) void {
    const shape = readPdfShape(path, what);
    for (shape.slice(), 0..) |p, i|
        std.debug.print("smoke-web: MEASURED {s} page {d}: {d:.2} x {d:.2} pt, text={}\n", .{ what, i + 1, p.w, p.h, p.text });
    if (smoke_pdf.deckProblem(&shape)) |why| {
        say(why);
        fail(what ++ ": the deck PDF is wrong (reason above)");
    }
}

/// Send one print and wait for its answer; fails on silence or failure.
fn printWait(cl: *Client, req: proto.PrintPdf, comptime what: []const u8) void {
    const seq = cl.print_seq;
    cl.send(req);
    if (!cl.waitSeq(&cl.print_seq, seq, 30_000)) fail(what ++ ": no ev_print_pdf_done");
    if (cl.print_ok != 1) fail(what ++ ": the helper reported a failure");
    if (!std.mem.eql(u8, cl.print_path[0..cl.print_path_len], req.path)) fail(what ++ ": the done event echoed a different path");
}

/// Load the deck and print it STAGED with the CSS page flags: the shape a
/// client on another host uses, and the only one a remote helper serves.
fn deckStagedPrint(cl: *Client, dir: []const u8, comptime what: []const u8) void {
    if (!cl.acks(.print_pdf_css_page)) fail(what ++ ": hello_ack lacks the print-pdf-css-page capability");
    if (!cl.acks(.print_pdf_staging)) fail(what ++ ": hello_ack lacks the print-pdf-staging capability");
    const load = cl.load_seq;
    cl.send(proto.Navigate{ .view = view_id, .url = deck_page });
    if (!cl.waitSeq(&cl.load_seq, load, 20_000)) fail(what ++ ": the deck never finished loading");
    var key_buf: [128]u8 = undefined;
    const key = std.fmt.bufPrintSentinel(&key_buf, "{s}/deck-staged-key.pdf", .{dir}, 0) catch fail("pdf key path");
    printWait(cl, .{
        .view = view_id,
        .flags = proto.print_flag_css_page_size | proto.print_flag_no_margins | proto.print_flag_background,
        .paper = @intFromEnum(proto.Paper.a4),
        .path = key,
        .stage = 1,
    }, what);
    if (cl.print_staged_len == 0) fail(what ++ ": a staged print named no staged file");
    if (c.access(key.ptr, c.F_OK) == 0) fail(what ++ ": a staged print wrote the request path too");
    defer _ = c.unlink(@ptrCast(&cl.print_staged));
    expectDeckPdf(@ptrCast(&cl.print_staged), what);
}

/// Stage 22h2: `print-pdf-css-page`. The deck's own `@page` decides the
/// sheet only under the flag; without it the named paper still wins.
fn cssPagePdfStage(cl: *Client, dir: []const u8) void {
    const what = "stage 22h2 print_pdf css page";
    if (!cl.acks(.print_pdf_css_page)) fail(what ++ ": hello_ack lacks the print-pdf-css-page capability");
    cl.navigate(deck_page);

    // A4 named and landscape asked for: the document's size must still win.
    var pdf_buf: [128]u8 = undefined;
    const pdf = std.fmt.bufPrintSentinel(&pdf_buf, "{s}/deck.pdf", .{dir}, 0) catch fail("pdf path");
    printWait(cl, .{
        .view = view_id,
        .flags = proto.print_flag_css_page_size | proto.print_flag_no_margins | proto.print_flag_background | proto.print_flag_landscape,
        .paper = @intFromEnum(proto.Paper.a4),
        .path = pdf,
    }, what);
    expectDeckPdf(pdf, what);

    // `print_flag_no_margins` on its own terms: a deck that sets no `@page`
    // margin gets the engine's default margins (each 1080px slide then
    // spills onto a second page, measured 6 pages), and none under the flag.
    cl.navigate(deck_unmargined_page);
    var um_buf: [128]u8 = undefined;
    const um = std.fmt.bufPrintSentinel(&um_buf, "{s}/deck-um.pdf", .{dir}, 0) catch fail("pdf path");
    printWait(cl, .{ .view = view_id, .flags = proto.print_flag_css_page_size | proto.print_flag_background, .paper = 0, .path = um }, what ++ " (engine margins)");
    const margined = readPdfShape(um, what ++ " (engine margins)");
    std.debug.print("smoke-web: MEASURED {s}: an unmargined deck prints as {d} pages with engine margins\n", .{ what, margined.count });
    if (margined.count <= 3) fail(what ++ " (engine margins): the engine added no default margin, so the no-margins check proves nothing");
    printWait(cl, .{ .view = view_id, .flags = proto.print_flag_css_page_size | proto.print_flag_no_margins | proto.print_flag_background, .paper = 0, .path = um }, what ++ " (no margins)");
    if (readPdfShape(um, what ++ " (no margins)").count != 3) fail(what ++ " (no margins): print_flag_no_margins left engine margins in place");
    cl.navigate(deck_page);

    // Without the flags the named paper still wins: A4 sheets. The engine
    // already turned a wider-than-tall `@page` into a LANDSCAPE A4 before
    // this flag existed (measured 841.92 x 595.92), so either orientation
    // is the unchanged behaviour here; 22h asserts portrait for a page
    // that declares no `@page` at all.
    var a4_buf: [128]u8 = undefined;
    const a4 = std.fmt.bufPrintSentinel(&a4_buf, "{s}/deck-a4.pdf", .{dir}, 0) catch fail("pdf path");
    printWait(cl, .{ .view = view_id, .flags = proto.print_flag_background, .paper = @intFromEnum(proto.Paper.a4), .path = a4 }, what ++ " (no flag)");
    const shape = readPdfShape(a4, what ++ " (no flag)");
    if (shape.count == 0) fail(what ++ " (no flag): the A4 print has no pages");
    std.debug.print("smoke-web: MEASURED {s} without the flag: {d} pages of {d:.2} x {d:.2} pt\n", .{ what, shape.count, shape.pages[0].w, shape.pages[0].h });
    for (shape.pages[0..shape.count]) |p| {
        if (a4Orientation(p) == .none) fail(what ++ " (no flag): a page is not an A4 sheet");
    }

    deckStagedPrint(cl, dir, what ++ " (staged)");
}

/// Whether a page is an A4 sheet (`proto.paperInches(.a4)` at 72pt per
/// inch, within the engine's rounding to device units), and which way up.
fn a4Orientation(p: smoke_pdf.Page) enum { portrait, landscape, none } {
    const sheet = proto.paperInches(@intFromEnum(proto.Paper.a4)).?;
    const w = sheet.w * 72;
    const h = sheet.h * 72;
    if (@abs(p.w - w) <= 2 and @abs(p.h - h) <= 2) return .portrait;
    if (@abs(p.w - h) <= 2 and @abs(p.h - w) <= 2) return .landscape;
    return .none;
}

/// A counter plus the value it must pass: what every wait in the
/// certificate stage is actually watching (Zig has no closures, so the
/// baseline has to travel with the predicate).
const Past = struct { cl: *Client, base: u32 };

/// Drive the client until `pred` holds or the deadline passes.
fn driveUntil(cl: *Client, timeout_ms: i64, ctx: anytype, comptime pred: fn (@TypeOf(ctx)) bool) bool {
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        if (pred(ctx)) return true;
        _ = cl.drive(150, 0);
    }
    return pred(ctx);
}

/// Stage 22f: the held certificate error, both decisions.
///
/// ORDER MATTERS: the deny goes first. Chromium remembers a PROCEEDED
/// certificate for the rest of the session (its SSL host state), so a
/// second navigation after an allow would not error again and the
/// stage would be asserting on nothing. A DENY is remembered by
/// nobody, which is what makes "error again, then allow" the only
/// ordering that tests both answers.
fn certStage(cl: *Client, dir: []const u8) void {
    // The document the two stages load. It has to be a REAL file
    // served over TLS, because a permission prompt needs a secure
    // context and a `data:` url is not one.
    if (!writeFile(dir, "geo.html", geo_page)) fail("cannot write geo.html");
    const server = smoke_tls.start(dir) orelse {
        say("smoke-web: SKIP stage 22f bad certificate (no usable openssl s_server on this host)");
        return;
    };
    defer server.stop();

    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/geo.html", .{server.port}) catch
        fail("stage 22f: url");

    // -- deny --------------------------------------------------------
    var wait = Past{ .cl = cl, .base = cl.cert_seq };
    const errs_before = cl.load_err_seq;
    cl.send(proto.Navigate{ .view = view_id, .url = url });
    if (!driveUntil(cl, 20_000, &wait, struct {
        fn f(w: *Past) bool {
            return w.cl.cert_seq > w.base;
        }
    }.f)) fail("stage 22f: no ev_cert_error for a self-signed certificate");
    if (cl.cert_view != view_id) fail("stage 22f: ev_cert_error named the wrong view");
    if (cl.cert_code == 0) fail("stage 22f: ev_cert_error carried no error code");
    if (!std.mem.eql(u8, cl.cert_host[0..cl.cert_host_len], "127.0.0.1"))
        fail("stage 22f: ev_cert_error did not name the host being visited");
    if (cl.cert_fp_len != 64) fail("stage 22f: ev_cert_error carried no SHA-256 fingerprint");
    const fp_ok = for (cl.cert_fp[0..cl.cert_fp_len]) |ch| {
        if (!std.ascii.isHex(ch)) break false;
    } else true;
    if (!fp_ok) fail("stage 22f: the fingerprint is not lowercase hex");

    cl.send(proto.CertDecision{ .view = view_id, .proceed = 0 });
    wait = .{ .cl = cl, .base = errs_before };
    if (!driveUntil(cl, 20_000, &wait, struct {
        fn f(w: *Past) bool {
            return w.cl.load_err_seq > w.base;
        }
    }.f)) fail("stage 22f: a cancelled certificate decision did not fail the load");

    // -- allow -------------------------------------------------------
    wait = .{ .cl = cl, .base = cl.cert_seq };
    cl.send(proto.Navigate{ .view = view_id, .url = url });
    if (!driveUntil(cl, 20_000, &wait, struct {
        fn f(w: *Past) bool {
            return w.cl.cert_seq > w.base;
        }
    }.f)) fail("stage 22f: a cancelled certificate was remembered — no second ev_cert_error");
    cl.send(proto.CertDecision{ .view = view_id, .proceed = 1 });
    wait = .{ .cl = cl, .base = cl.load_seq };
    if (!driveUntil(cl, 30_000, &wait, struct {
        fn f(w: *Past) bool {
            return w.cl.load_seq > w.base;
        }
    }.f)) fail("stage 22f: the page never loaded after proceeding past the certificate");
    pass("stage 22f bad certificate (held, cancelled, then proceeded)");

    // ── Stage 22g: what the engine does with a permission request ──
    //
    // The page just loaded over TLS is a secure context, so its
    // geolocation call is a real permission request -- the one thing a
    // `data:` url can never produce. MEASURED against the installed
    // CEF: an ALLOY windowless browser never even asks the client for a
    // permission handler, denies the request internally, and the page
    // sees PERMISSION_DENIED (code 1). `ev_permission` is therefore
    // implemented on both sides but unreachable in this configuration.
    //
    // This stage pins that deliberately: the day the engine starts
    // consulting the handler it FAILS and says so, which is when the
    // GUI's permission banner becomes reachable and deserves a real
    // allow/deny round trip in place of this stage.
    // MEASURED divergence (2026-08-20): on macOS the same engine DOES
    // consult the client — `ev_permission` arrives for this geolocation
    // request — so there the stage is the real round trip the comment
    // above promised: answer DENY, and the page must still end at
    // PERMISSION_DENIED (code 1). Linux keeps the pin.
    if (builtin.os.tag == .macos) {
        var pwait: Past = .{ .cl = cl, .base = 0 };
        if (!driveUntil(cl, 15_000, &pwait, struct {
            fn f(w: *Past) bool {
                return w.cl.perm_seq > 0;
            }
        }.f)) fail("stage 22g: no ev_permission for a secure-context geolocation call");
        cl.send(proto.PermissionDecision{ .view = view_id, .prompt = cl.perm_id, .allow = 0 });
        var twait: Past = .{ .cl = cl, .base = 0 };
        if (!driveUntil(cl, 15_000, &twait, struct {
            fn f(w: *Past) bool {
                return std.mem.eql(u8, w.cl.title[0..w.cl.title_len], "geo:err1");
            }
        }.f)) {
            std.debug.print("smoke-web: title was '{s}'\n", .{cl.title[0..cl.title_len]});
            fail("stage 22g: a DENIED geolocation request did not end in PERMISSION_DENIED");
        }
        pass("stage 22g permission request (client consulted, denied, page sees code 1)");
    } else {
        _ = cl.drive(3000, 0);
        if (cl.perm_seq != 0) fail(
            "stage 22g: the engine now DOES ask the client for permission -- " ++
                "replace this stage with a real allow/deny round trip",
        );
        if (!std.mem.eql(u8, cl.title[0..cl.title_len], "geo:err1")) {
            std.debug.print("smoke-web: title was '{s}'\n", .{cl.title[0..cl.title_len]});
            fail("stage 22g: a secure-context geolocation call did not end in PERMISSION_DENIED");
        }
        pass("stage 22g permission request (engine-denied; the client is never consulted yet)");
    }

    widevineStage(cl);

    // Leave the view on a data: page: everything after this stage
    // assumes no network is involved.
    cl.send(proto.Navigate{ .view = view_id, .url = red_page });
    _ = cl.drive(500, 0);
}

/// The DRM question the browser spike answered once by hand and nothing
/// pinned afterwards: does the SHIPPED helper configuration grant
/// `com.widevine.alpha` key-system access?
///
/// It runs inside `certStage` and not on its own, because EME is a
/// secure-context API: the https page stage 22f proceeded past is the
/// rig's only secure context, and a `data:` url would reject for the
/// wrong reason and look like a missing CDM.
///
/// This is a CAPABILITY proof, not a playback proof — see
/// `docs/internals/web.md` for what a real playback proof would additionally
/// need. What it does assert unconditionally is that the API ANSWERS:
/// a hang, or an eval that reports failure, is a real regression even on
/// a host with no CDM at all. A resolved access is reported as the pass;
/// a rejection is reported distinctly, with the reason the engine gave,
/// because "this host has no CDM" and "the helper stopped enabling
/// Widevine" are different facts and only the second is a bug.
fn widevineStage(cl: *Client) void {
    // ClearKey is the CONTROL: Chromium implements it in-process, with
    // no CDM to install, so it answers "yes" wherever EME works at all.
    // Without it a Widevine refusal would be unreadable — a missing CDM
    // and an EME-less page look identical from one probe.
    var probe_bufs: [3][256]u8 = undefined;
    const clearkey_webm = emeProbe(cl, "org.w3.clearkey", webm_caps, &probe_bufs[0]);
    if (std.mem.indexOf(u8, clearkey_webm, "eme:ok") == null) {
        std.debug.print("smoke-web: eval said {s}\n", .{clearkey_webm});
        fail("stage 22l widevine: EME itself is unavailable here (ClearKey/WebM was refused) — " ++
            "the page is not a secure context or the build dropped EME, and no Widevine " ++
            "result from this stage would mean anything");
    }

    // Two codec families, because a refusal has two very different
    // causes: upstream CEF ships WITHOUT proprietary codecs, so the
    // mp4/avc1+aac probe can fail on a build whose Widevine CDM is
    // perfectly present, while webm/vp9+opus is available in both the
    // upstream and the distro build.
    const wv_webm = emeProbe(cl, "com.widevine.alpha", webm_caps, &probe_bufs[1]);
    const wv_mp4 = emeProbe(cl, "com.widevine.alpha", mp4_caps, &probe_bufs[2]);
    const webm_ok = std.mem.indexOf(u8, wv_webm, "eme:ok") != null;
    const mp4_ok = std.mem.indexOf(u8, wv_mp4, "eme:ok") != null;
    std.debug.print(
        "smoke-web: MEASURED widevine: webm/vp9 {s}, mp4/avc1 {s}\n",
        .{ wv_webm, wv_mp4 },
    );
    if (webm_ok or mp4_ok) {
        pass("stage 22l widevine (key system access granted, temporary sessions)");
        return;
    }
    // Not a failure: the CDM is a downloaded component and this rig
    // runs on a throwaway cache directory with no component updater
    // pass. What the stage still proved is that EME answers and that
    // the refusal is Widevine-specific, not a broken page.
    pass("stage 22l widevine (no Widevine CDM in this cache/build: refused, ClearKey still granted)");
}

/// Capability sets for `emeProbe`. Written as JS object literals; the
/// escaped quotes are what `contentType` requires around `codecs`.
const webm_caps =
    "initDataTypes:['webm']," ++
    "audioCapabilities:[{contentType:'audio/webm;codecs=\\\"opus\\\"'}]," ++
    "videoCapabilities:[{contentType:'video/webm;codecs=\\\"vp9\\\"'}]";
const mp4_caps =
    "initDataTypes:['cenc']," ++
    "audioCapabilities:[{contentType:'audio/mp4;codecs=\\\"mp4a.40.2\\\"'}]," ++
    "videoCapabilities:[{contentType:'video/mp4;codecs=\\\"avc1.42E01E\\\"'}]";

/// One `requestMediaKeySystemAccess` for `key_system` with `caps`,
/// asking for TEMPORARY sessions. Returns the eval's raw JSON, which
/// carries either `eme:ok:<keySystem>` or `eme:no:<ErrorName>`. The
/// answer is COPIED into `out` because the client keeps exactly one
/// eval payload and the next probe overwrites it. A non-answer is fatal
/// here rather than at every call site: a promise that never settles is
/// the one outcome no caller can read.
fn emeProbe(cl: *Client, key_system: []const u8, caps: []const u8, out: []u8) []const u8 {
    var buf: [768]u8 = undefined;
    const js = std.fmt.bufPrint(
        &buf,
        "navigator.requestMediaKeySystemAccess('{s}',[{{{s},sessionTypes:['temporary']}}])" ++
            ".then(function(a){{return 'eme:ok:'+a.keySystem;}})" ++
            ".catch(function(e){{return 'eme:no:'+e.name;}})",
        .{ key_system, caps },
    ) catch fail("stage 22l widevine: probe script did not fit");
    const json = cl.evalWait(js, true, 30_000);
    if (cl.eval_ok != 1 or std.mem.indexOf(u8, json, "eme:") == null) {
        std.debug.print("smoke-web: eval said {s}\n", .{json});
        fail("stage 22l widevine: requestMediaKeySystemAccess never answered");
    }
    const n = @min(json.len, out.len);
    @memcpy(out[0..n], json[0..n]);
    return out[0..n];
}

const IceCount = struct { total: u32, udp: u32 };

/// Gather ICE candidates in `view` with no ICE servers and count them,
/// UDP ones separately: what a page can learn of this machine's network
/// through WebRTC. Gathering ends at `complete` or after 4s.
fn iceProbe(cl: *Client, view: u32, comptime what: []const u8) IceCount {
    // On a loaded document of its own: an eval sent into a fresh view
    // races its first navigation and is interrupted by it.
    // Per view: the routed instance's other views keep retitling their
    // error pages, and those titles used to bury this one (1 run in 10).
    cl.send(proto.Navigate{ .view = view, .url = "data:text/html,<title>ice-probe</title>" });
    if (!cl.waitViewTitle(view, "ice-probe", 20_000)) fail(what ++ ": the probe page never loaded");
    const js =
        "(async()=>{const pc=new RTCPeerConnection({iceServers:[]});pc.createDataChannel('x');" ++
        "const c=[];pc.onicecandidate=e=>{if(e.candidate&&e.candidate.candidate)c.push(e.candidate.candidate)};" ++
        "await pc.setLocalDescription(await pc.createOffer());" ++
        "await new Promise(r=>{if(pc.iceGatheringState==='complete')return r();" ++
        "pc.onicegatheringstatechange=()=>{if(pc.iceGatheringState==='complete')r()};setTimeout(r,4000)});" ++
        "pc.close();return 'ice:'+c.length+':'+c.filter(x=>/ udp /i.test(x)).length+':';})()";
    // The title can arrive before the load ends, and until then an eval is refused.
    const t0 = nowMs();
    var json = cl.evalWaitView(view, js, true, 30_000);
    while (std.mem.indexOf(u8, json, "while the page is navigating") != null and nowMs() - t0 < 20_000) {
        cl.pump(100);
        json = cl.evalWaitView(view, js, true, 30_000);
    }
    const at = std.mem.indexOf(u8, json, "ice:") orelse {
        std.debug.print("smoke-web: " ++ what ++ " ICE probe said {s}\n", .{json});
        fail(what ++ ": the ICE probe never answered");
    };
    var it = std.mem.splitScalar(u8, json[at + 4 ..], ':');
    const total = std.fmt.parseInt(u32, it.next() orelse "", 10) catch fail(what ++ ": ICE probe total");
    const udp = std.fmt.parseInt(u32, it.next() orelse "", 10) catch fail(what ++ ": ICE probe udp");
    return .{ .total = total, .udp = udp };
}

// ── Stage 32 plumbing: a mini mux client + a byte bridge ──────────
//
// The stage drives the REAL remote path on one machine: a private
// sketerm-mux spawns the helper via `web_helper_open` and the helper's
// protocol bytes ride a mux byte channel; a thread pumps that channel
// onto a socketpair whose other end the ordinary rig `Client` speaks —
// exactly the GUI's webremote.Bridge shape.

/// Minimal mux-wire client: framed send/recv on a blocking fd.
const MuxLite = struct {
    gpa: std.mem.Allocator,
    fd: c_int,
    in: std.ArrayList(u8) = .empty,

    fn deinit(self: *MuxLite) void {
        self.in.deinit(self.gpa);
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }

    fn send(self: *MuxLite, ftype: mux_wire.FrameType, payload: []const u8) void {
        var hdr: [5]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], @intCast(payload.len + 1), .little);
        hdr[4] = @intFromEnum(ftype);
        writeAllFd(self.fd, &hdr);
        writeAllFd(self.fd, payload);
    }

    /// Next complete frame (owned payload), or null on timeout.
    fn next(self: *MuxLite, timeout_ms: i64) ?struct { ftype: mux_wire.FrameType, payload: []u8 } {
        const deadline = nowMs() + timeout_ms;
        while (true) {
            if (mux_wire.peelFrame(self.in.items) catch fail("mux frame peel")) |p| {
                const owned = self.gpa.dupe(u8, p.frame.payload) catch fail("oom");
                mux_wire.compactConsumed(&self.in, p.consumed);
                return .{ .ftype = p.frame.ftype, .payload = owned };
            }
            const left = deadline - nowMs();
            if (left <= 0) return null;
            var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(@ptrCast(&pfd), 1, @intCast(@min(left, 100))) <= 0) continue;
            var buf: [64 * 1024]u8 = undefined;
            const n = c.read(self.fd, &buf, buf.len);
            if (n == 0) fail("mux daemon closed the connection");
            if (n < 0) {
                const e = std.c._errno().*;
                if (e == c.EINTR or e == c.EAGAIN) continue;
                fail("mux read");
            }
            self.in.appendSlice(self.gpa, buf[0..@intCast(n)]) catch fail("oom");
        }
    }
};

fn writeAllFd(fd: c_int, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == c.EINTR) continue;
            fail("short write on the mux socket");
        }
        off += @intCast(n);
    }
}

/// The rig's webremote.Bridge: pump chan_data <-> a socketpair end on a
/// thread, so the ordinary `Client` can speak the helper protocol.
const RigBridge = struct {
    gpa: std.mem.Allocator,
    mux: *MuxLite,
    chan: u32,
    fd: c_int,
    thread: ?std.Thread = null,
    stop_flag: std.atomic.Value(bool) = .init(false),

    fn spawn(self: *RigBridge) void {
        self.thread = std.Thread.spawn(.{}, RigBridge.run, .{self}) catch fail("bridge thread");
    }

    fn run(self: *RigBridge) void {
        while (!self.stop_flag.load(.acquire)) {
            var fds: [2]c.struct_pollfd = .{
                .{ .fd = self.mux.fd, .events = c.POLLIN, .revents = 0 },
                .{ .fd = self.fd, .events = c.POLLIN, .revents = 0 },
            };
            if (c.poll(&fds, fds.len, 200) < 0) {
                if (std.c._errno().* == c.EINTR) continue;
                return;
            }
            if (fds[1].revents & (c.POLLIN | c.POLLHUP) != 0) {
                var buf: [32 * 1024]u8 = undefined;
                const n = c.read(self.fd, &buf, buf.len);
                if (n <= 0) return;
                var msg: [4 + 32 * 1024]u8 = undefined;
                std.mem.writeInt(u32, msg[0..4], self.chan, .little);
                @memcpy(msg[4 .. 4 + @as(usize, @intCast(n))], buf[0..@intCast(n)]);
                self.mux.send(.chan_data, msg[0 .. 4 + @as(usize, @intCast(n))]);
            }
            if (fds[0].revents & (c.POLLIN | c.POLLHUP) != 0) {
                const f = self.mux.next(1000) orelse continue;
                defer self.gpa.free(f.payload);
                switch (f.ftype) {
                    .chan_data => {
                        if (f.payload.len < 4) continue;
                        if (std.mem.readInt(u32, f.payload[0..4], .little) != self.chan) continue;
                        writeAllFd(self.fd, f.payload[4..]);
                    },
                    .chan_close => return,
                    else => {},
                }
            }
        }
    }

    fn stop(self: *RigBridge) void {
        // The flag, not a close, is what ends the loop: closing a
        // descriptor does NOT wake a poll already blocked on it in
        // another thread, and a -1 fd is silently ignored by every
        // later poll — so the old close-then-join hung whenever the
        // helper was still alive and idle (nothing sends chan_close),
        // which is a race the stage lost about half the time. The fd
        // is closed only AFTER the join, so the pump can never poll a
        // descriptor another thread has already reused.
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }
};

/// A tiny 16x16 animating box on a red page: after the first full
/// frame, steady-state damage must stay a small fraction of the
/// surface — the "no full frames for cursor blinks" property.
const small_anim_page =
    "data:text/html,<body%20style=%22margin:0;background:%23ff0000%22>" ++
    "<div%20id=d%20style=%22position:fixed;left:0;top:0;width:16px;height:16px%22></div>" ++
    "<script>var%20i=0;function%20f(){i=(i+9)%25256;" ++
    "d.style.background='rgb(0,'+i+',0)';requestAnimationFrame(f)}requestAnimationFrame(f);</script></body>";

// The committed fixture extension, embedded so the stage never depends
// on the working directory: it is written to a fresh unpacked directory
// at runtime and loaded from there via `webext_set`.
const fx_manifest = @embedFile("web/webext/testdata/fixture/manifest.json");
const fx_content = @embedFile("web/webext/testdata/fixture/content.js");
const fx_bg = @embedFile("web/webext/testdata/fixture/bg.js");
const fx_css = @embedFile("web/webext/testdata/fixture/content.css");
const fx_messages = @embedFile("web/webext/testdata/fixture/_locales/en/messages.json");

const webext_page =
    "<!doctype html><html><head><title>webext-page</title></head>" ++
    "<body>webext test page</body></html>";

fn mkdirZ(path: []const u8) void {
    var buf: [4096]u8 = undefined;
    if (path.len + 1 > buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = c.mkdir(@ptrCast(&buf), 0o755);
}

/// Write the fixture into `<ext_dir>` as an unpacked extension.
fn writeFixture(ext_dir: []const u8) bool {
    mkdirZ(ext_dir);
    var loc_buf: [4200]u8 = undefined;
    const loc = std.fmt.bufPrint(&loc_buf, "{s}/_locales", .{ext_dir}) catch return false;
    mkdirZ(loc);
    var en_buf: [4300]u8 = undefined;
    const en = std.fmt.bufPrint(&en_buf, "{s}/_locales/en", .{ext_dir}) catch return false;
    mkdirZ(en);
    if (!writeFile(ext_dir, "manifest.json", fx_manifest)) return false;
    if (!writeFile(ext_dir, "content.js", fx_content)) return false;
    if (!writeFile(ext_dir, "bg.js", fx_bg)) return false;
    if (!writeFile(ext_dir, "content.css", fx_css)) return false;
    if (!writeFile(en, "messages.json", fx_messages)) return false;
    return true;
}

// ---------------------------------------------------------------------
// Stage 34: blocking webRequest (MV2)
// ---------------------------------------------------------------------

/// A router, unlike `HttpProbe`: stage 34 needs several distinguishable
/// endpoints (a subresource to cancel, a redirect target, a header echo,
/// a page) and one of the properties under test is which of them the
/// browser actually asked for.
const WreqServer = struct {
    lis: tcpserver.Listener = .{ .backlog = 64, .poll_ms = 100 },
    page_a: []const u8 = "",
    page_b: []const u8 = "",
    page_c: []const u8 = "",
    /// Set if `/blockme` was ever requested — a CANCEL must mean the
    /// request never reached the network, not merely that the page saw
    /// an error.
    blockme_hits: std.atomic.Value(u32) = .init(0),

    fn start(self: *WreqServer) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *WreqServer = @ptrCast(@alignCast(ctx.?));
        self.handle(afd);
        return false;
    }

    fn handle(self: *WreqServer, afd: c_int) void {
        var req: [8192]u8 = undefined;
        var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(@ptrCast(&pfd), 1, 3000) <= 0) return;
        const n = c.read(afd, &req, req.len);
        if (n <= 0) return;
        const raw = req[0..@intCast(n)];

        var body_buf: [8192]u8 = undefined;
        var body: []const u8 = "ok";
        var ctype: []const u8 = "text/plain";
        if (std.mem.indexOf(u8, raw, "GET /pa") != null) {
            body = self.page_a;
            ctype = "text/html";
        } else if (std.mem.indexOf(u8, raw, "GET /pb") != null) {
            body = self.page_b;
            ctype = "text/html";
        } else if (std.mem.indexOf(u8, raw, "GET /pc") != null) {
            body = self.page_c;
            ctype = "text/html";
        } else if (std.mem.indexOf(u8, raw, "GET /blockme") != null) {
            _ = self.blockme_hits.fetchAdd(1, .release);
            body = "REACHED-THE-NETWORK";
        } else if (std.mem.indexOf(u8, raw, "GET /redirdst") != null) {
            body = "REDIRECTED";
        } else if (std.mem.indexOf(u8, raw, "GET /redirme") != null) {
            body = "ORIGINAL";
        } else if (std.mem.indexOf(u8, raw, "GET /echo") != null) {
            // Echo the request headers, lowercased, so the page can see
            // whether the extension's added header really travelled.
            var w = std.Io.Writer.fixed(&body_buf);
            for (raw) |ch| w.writeByte(std.ascii.toLower(ch)) catch break;
            body = body_buf[0..w.end];
        }

        tcpserver.respondOk(afd, ctype, body, tcpserver.CORS ++ "X-Stage: 34\r\n");
    }

    fn deinit(self: *WreqServer) void {
        self.lis.deinit();
    }
};

const wq_manifest =
    \\{"manifest_version":2,"name":"sketerm wreq fixture","version":"1",
    \\ "permissions":["webRequest","webRequestBlocking","<all_urls>"],
    \\ "background":{"scripts":["bg.js"],"persistent":true}}
;

/// One extension exercising all three blocking events. `/hangme` and
/// `/slowme` return a Promise that NEVER settles — the two ways a
/// listener can fail to answer, which is what stages 34c and 34d are
/// about.
const wq_bg =
    \\browser.webRequest.onBeforeRequest.addListener(function (d) {
    \\  if (d.url.indexOf("/blockme") >= 0) return { cancel: true };
    \\  if (d.url.indexOf("/redirme") >= 0) {
    \\    return { redirectUrl: d.url.replace("/redirme", "/redirdst") };
    \\  }
    \\  if (d.url.indexOf("/hangme") >= 0 || d.url.indexOf("/slowme") >= 0) {
    \\    return new Promise(function () {});
    \\  }
    \\  return {};
    \\}, { urls: ["<all_urls>"] }, ["blocking"]);
    \\
    \\browser.webRequest.onBeforeSendHeaders.addListener(function (d) {
    \\  if (d.url.indexOf("/echo") < 0) return {};
    \\  var h = (d.requestHeaders || []).slice();
    \\  h.push({ name: "X-Sketerm-Stage34", value: "yes" });
    \\  return { requestHeaders: h };
    \\}, { urls: ["<all_urls>"] }, ["blocking", "requestHeaders"]);
    \\
    \\browser.webRequest.onHeadersReceived.addListener(function (d) {
    \\  var h = d.responseHeaders || [];
    \\  for (var i = 0; i < h.length; i++) {
    \\    if (String(h[i].name).toLowerCase() === "x-stage") self.__sawStageHeader = 1;
    \\  }
    \\  return {};
    \\}, { urls: ["<all_urls>"] }, ["blocking", "responseHeaders"]);
    \\
    \\browser.runtime.onMessage.addListener(function (m) {
    \\  if (m === "sawStageHeader") return Promise.resolve(self.__sawStageHeader || 0);
    \\  return null;
    \\});
;

fn wqPageA(buf: []u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buf,
        \\<!doctype html><html><head><title>wq-a-start</title></head><body><script>
        \\var B = "http://127.0.0.1:{d}";
        \\async function t(u) {{
        \\  try {{ var r = await fetch(u); return await r.text(); }} catch (e) {{ return "ERR"; }}
        \\}}
        \\(async function () {{
        \\  var blocked = (await t(B + "/blockme")) === "ERR" ? 1 : 0;
        \\  var red = (await t(B + "/redirme")).indexOf("REDIRECTED") >= 0 ? 1 : 0;
        \\  var hdr = (await t(B + "/echo")).indexOf("x-sketerm-stage34") >= 0 ? 1 : 0;
        \\  document.title = "wq-a:" + blocked + red + hdr;
        \\}})();
        \\</script></body></html>
    , .{port}) catch fail("stage 34 page a");
}

fn wqPageHang(buf: []u8, port: u16, path: []const u8, tag: []const u8) []const u8 {
    return std.fmt.bufPrint(buf,
        \\<!doctype html><html><head><title>{s}-start</title></head><body><script>
        \\(async function () {{
        \\  try {{ await fetch("http://127.0.0.1:{d}{s}"); }} catch (e) {{}}
        \\  document.title = "{s}-done";
        \\}})();
        \\</script></body></html>
    , .{ tag, port, path, tag }) catch fail("stage 34 hang page");
}

/// Stage 34: MV2 blocking webRequest, end to end against real CEF.
///
///   34a  a blocking listener CANCELS a subresource (and the network
///        never saw it), REDIRECTS another, and a modified request
///        header arrives at the server
///   34b  a request held for a listener that never answers is released
///        when the extension is REMOVED mid-flight
///   34c  the same hold, left alone, is released by the TIMEOUT — and
///        released OPEN, not cancelled
///   34d  the measured `onHeadersReceived` ceiling: the listener runs
///        and sees real response headers, and the helper reports the
///        decision it could not apply
/// Stage nc: a main-frame load that fails with ERR_NETWORK_CHANGED is
/// reloaded ONCE by the helper (`ev_load_retry`, capability
/// `load-retry`), never reported as `ev_load_error`; the retried load's
/// own failure IS reported, and a client navigation restores the
/// budget. The fault is injected by `SKETERM_WEB_FAULT_NET_CHANGED=<n>`
/// (a resource handler answering the next n main-frame requests with
/// that net error, through the engine's own navigation-failure path),
/// because a real interface change needs root. Two private helpers:
/// the count is read at helper start.
fn runNetChangeStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var srv = HttpProbe{ .body = "<!doctype html><title>nc:page</title><body>after the blink</body>", .hit_path = "GET /nc " };
    if (!srv.start()) fail("stage nc: loopback HTTP server would not start");
    defer srv.shutdown();
    var page_buf: [96]u8 = undefined;
    const page_url = std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/nc", .{srv.lis.port}) catch fail("stage nc page url");

    // -- one blink: healed ---------------------------------------------
    {
        _ = c.setenv("SKETERM_WEB_FAULT_NET_CHANGED", "1", 1);
        defer _ = unsetEnv("SKETERM_WEB_FAULT_NET_CHANGED");
        var cache_buf: [4096]u8 = undefined;
        const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/nc1-cache", .{dir}, 0) catch fail("stage nc cache path");
        mkdirZ(cache_dir);
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/nc1.sock", .{dir}, 0) catch fail("stage nc sock");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        if (!cl.acks(.load_retry)) fail("stage nc: hello_ack lacks the load-retry capability");
        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage nc: no frame_buffer for the view");

        const errs0 = cl.load_err_seq;
        const retry0 = cl.load_retry_seq;
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_url });
        if (!cl.waitTitle("nc:page", 20_000)) fail("stage nc: the page never loaded after the injected network change");
        if (cl.load_retry_seq != retry0 + 1) fail("stage nc: the healed load did not report exactly one ev_load_retry");
        if (cl.load_retry_code != -21) fail("stage nc: ev_load_retry did not carry ERR_NETWORK_CHANGED");
        if (cl.load_err_seq != errs0) fail("stage nc: a healed network change was ALSO reported as ev_load_error");
        // The faulted attempt never reached the server: only the retry did.
        if (srv.path_hits.load(.acquire) != 1) fail("stage nc: the loopback server did not see exactly the retried page request");
        // The injector is spent: a further navigation is plain.
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_url });
        if (!cl.waitTitle("nc:page", 20_000)) fail("stage nc: the page did not load a second time");
        if (cl.load_retry_seq != retry0 + 1) fail("stage nc: a plain load reported a retry");
        pass("stage nc a network change under a main-frame load is retried once and reported as a retry, not a failure");

        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.pump(500);
        cl.deinit();
        reapHelper(pid, "stage nc (one blink)");
    }

    // -- consecutive failures: bounded retry, then a fresh hard reload --
    {
        _ = c.setenv("SKETERM_WEB_FAULT_NET_CHANGED", "3", 1);
        defer _ = unsetEnv("SKETERM_WEB_FAULT_NET_CHANGED");
        var cache_buf: [4096]u8 = undefined;
        const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/nc2-cache", .{dir}, 0) catch fail("stage nc cache path");
        mkdirZ(cache_dir);
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/nc2.sock", .{dir}, 0) catch fail("stage nc sock");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage nc: no frame_buffer for the second view");

        const served0 = srv.path_hits.load(.acquire);
        const errs0 = cl.load_err_seq;
        const retry0 = cl.load_retry_seq;
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_url });
        if (!cl.waitSeq(&cl.load_err_seq, errs0, 20_000)) fail("stage nc: a second network change was not reported as ev_load_error (retried without bound?)");
        if (cl.load_err_code != -21) fail("stage nc: the reported failure was not ERR_NETWORK_CHANGED");
        if (cl.load_retry_seq != retry0 + 1) fail("stage nc: the bounded case did not report exactly one retry before failing");
        if (srv.path_hits.load(.acquire) != served0) fail("stage nc: a page request reached the server while both attempts were faulted");
        // Shift+Reload must renew the budget even though its first
        // attempt is hit by the remaining third injected failure.
        cl.resetTitle();
        cl.send(proto.NavAction{ .view = view_id, .action = @intFromEnum(proto.NavAct.reload_no_cache) });
        if (!cl.waitTitle("nc:page", 20_000)) fail("stage nc: the page did not load once the faults were spent");
        if (cl.load_retry_seq != retry0 + 2 or cl.load_err_seq != errs0 + 1) fail("stage nc: hard reload did not renew the retry budget");
        pass("stage nc retry is bounded and hard reload restores its one-shot budget");

        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.pump(500);
        cl.deinit();
        reapHelper(pid, "stage nc (two blinks)");
    }
}

/// Stage rd: a main document the helper refuses is told to the client that
/// asked for it, at once, and a refusal the page ran into is not. The views
/// are made the way the GUI makes them, blank and navigated in the same
/// breath, so the blank document commits somewhere around the refusal;
/// smoke-mcp's stage rd drives the headless client's way.
fn runRefusedStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var body_buf: [256]u8 = undefined;
    var srv = HttpProbe{ .hit_path = "GET /refused " };
    if (!srv.start()) fail("stage rd: loopback HTTP server would not start");
    defer srv.shutdown();
    srv.body = std.fmt.bufPrint(&body_buf, "<!doctype html><title>rd:stands</title><script>setTimeout(() => {{ location.href = 'http://localhost:{d}/refused'; }}, 300);</script>", .{srv.lis.port}) catch unreachable;
    var refused_buf: [96]u8 = undefined;
    const refused = std.fmt.bufPrint(&refused_buf, "http://localhost:{d}/refused", .{srv.lis.port}) catch unreachable;
    var page_buf: [96]u8 = undefined;
    const page = std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/page", .{srv.lis.port}) catch unreachable;
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/rd-cache", .{dir}, 0) catch fail("stage rd cache path");
    mkdirZ(cache_dir);
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/rd.sock", .{dir}, 0) catch fail("stage rd sock");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    if (!cl.waitSeq(&cl.ack_proto, 0, 15_000)) fail("stage rd: handshake");

    const Rig = struct {
        fn open(client: *Client, view: u32, url: []const u8) void {
            client.pol_probe_view = view;
            client.pol_probe_denied = 0;
            client.send(proto.NetPolicySet{
                .view = view,
                .serial = 1,
                .flags = proto.NetPolicySet.flag_allow_private,
                .block_types = 0,
                .allow_schemes = @import("web/netpolicy.zig").default_schemes,
                .max_requests = 0,
                .max_bytes = 0,
                .max_navigations = 0,
                .deadline_ms = 0,
                .allow_top = &.{"127.0.0.1"},
                .allow_sub = &.{},
            });
            client.send(proto.ViewCreate{ .view = view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
            client.send(proto.Navigate{ .view = view, .url = url });
        }
    };
    var slowest: i64 = 0;
    for (0..6) |i| {
        const view: u32 = view_id + 1 + @as(u32, @intCast(i));
        const errs = cl.load_err_seq;
        const t0 = nowMs();
        Rig.open(&cl, view, refused);
        if (!cl.waitSeq(&cl.load_err_seq, errs, 5_000)) fail("stage rd: a refused document was never reported to the client that asked for it");
        slowest = @max(slowest, nowMs() - t0);
        // The blank document's own load-start must not have the last word.
        const settle = nowMs() + 600;
        while (nowMs() < settle) cl.pump(50);
        if (!cl.load_failed) fail("stage rd: the blank document that committed late took the refusal back");
        if (cl.load_err_code != -20) fail("stage rd: a refused document was not reported as blocked by the client");
        cl.send(proto.ViewDestroy{ .view = view });
    }
    std.debug.print("smoke-web: MEASURED stage rd: a refused document reported within {d} ms of asking for the view\n", .{slowest});
    if (slowest > 2_000) fail("stage rd: a refused document was reported late");

    const errs = cl.load_err_seq;
    cl.resetTitle();
    Rig.open(&cl, view_id, page);
    if (!cl.waitTitle("rd:stands", 20_000)) fail("stage rd: the allowed page never loaded");
    {
        const until = nowMs() + 10_000;
        while (cl.pol_probe_denied == 0) {
            if (nowMs() > until) fail("stage rd: the page's own navigation never reached the policy");
            cl.pump(50);
        }
        const settle = nowMs() + 600;
        while (nowMs() < settle) cl.pump(50);
    }
    if (cl.load_err_seq != errs or cl.load_failed) fail("stage rd: a navigation the page started turned its own document into a failed one");
    if (srv.path_hits.load(.acquire) != 0) fail("stage rd: a refused document was requested all the same");
    pass("stage rd a refused document is told at once to the client that asked for it, and only then");

    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.pump(500);
    cl.deinit();
    reapHelper(pid, "stage rd");
}

/// Forty decoded pictures of 2000x1500 scrolled past: more shared memory than a container's /dev/shm holds.
const heavy_page =
    \\<!doctype html><title>heavy</title><body style="margin:0"><script>
    \\(async()=>{
    \\for(let i=0;i<40;i++){
    \\ const c=document.createElement('canvas');c.width=2000;c.height=1500;const x=c.getContext('2d');
    \\ for(let k=0;k<200;k++){x.fillStyle='hsl('+((i*37+k*11)%360)+' 80% 50%)';x.fillRect(k*61%1900,k*97%1400,200,200)}
    \\ const b=await new Promise(r=>c.toBlob(r,'image/jpeg',.9));const m=new Image();m.src=URL.createObjectURL(b);
    \\ m.style='width:100%;display:block;will-change:transform';await m.decode();document.body.append(m);
    \\}
    \\for(let y=0;y<document.body.scrollHeight;y+=600){scrollTo(0,y);await new Promise(r=>setTimeout(r,30))}
    \\document.title='heavy:done';
    \\})();
    \\</script>
;

/// Docker gives a container a /dev/shm of 64 MB. The helper runs with one that small here, and the page must live.
fn runSmallShmStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    if (builtin.os.tag != .linux) return;
    var http = HttpProbe{ .body = heavy_page };
    if (!http.start()) fail("small /dev/shm: HTTP fixture did not start");
    defer http.shutdown();
    var url_buf: [128]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch fail("small /dev/shm: url");
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/shm.sock", .{dir}, 0) catch fail("small /dev/shm: socket path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/shm-cache", .{dir}, 0) catch fail("small /dev/shm: cache path");

    const NO_NAMESPACE = 77;
    const pid = c.fork();
    if (pid < 0) fail("fork");
    if (pid == 0) {
        if (!userns.enter() or !userns.tmpfs("/dev/shm", "size=64m")) c._exit(NO_NAMESPACE);
        // `spawnHelper` forks, so this process only waits for its result.
        const helper = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, true);
        var status: c_int = 0;
        while (c.waitpid(helper, &status, 0) != helper) {}
        c._exit(if (status == 0) 0 else 1);
    }
    g_pid = pid;
    _ = c.usleep(200_000);
    var status: c_int = 0;
    if (c.waitpid(pid, &status, c.WNOHANG) == pid and c.WIFEXITED(status) and c.WEXITSTATUS(status) == NO_NAMESPACE) {
        g_pid = -1;
        say("smoke-web: NOTE small /dev/shm stage skipped (no unprivileged user namespaces)");
        return;
    }
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-shm" });
    if (!cl.waitSeq(&cl.ack_proto, 0, 15_000)) fail("small /dev/shm: handshake");
    cl.send(proto.ViewCreateUrl{ .view = view_id, .w = 1280, .h = 800, .scale_x1000 = 1000, .context = 0, .url = url });
    const deadline = nowMs() + 90_000;
    while (!cl.crashed and nowMs() < deadline and !std.mem.eql(u8, cl.titleSlice(), "heavy:done")) cl.pump(50);
    if (cl.crashed) fail("small /dev/shm: the page's renderer died");
    if (!std.mem.eql(u8, cl.titleSlice(), "heavy:done")) fail("small /dev/shm: the page never finished");
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    reapHelperTimeout(pid, "small /dev/shm", 15_000);
    pass("a page heavier than a container's /dev/shm of 64 MB lives");
}

/// Exercise popup policy ownership, engine-close stream retirement and refused-discard recovery against CEF.
fn runLifecycleStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var child = HttpProbe{ .body = popup_child_page };
    if (!child.start()) fail("lifecycle: popup fixture did not start");
    defer child.shutdown();
    var child_url_buf: [128]u8 = undefined;
    const child_url = std.fmt.bufPrint(&child_url_buf, "http://127.0.0.1:{d}/popup", .{child.lis.port}) catch fail("lifecycle: popup URL");
    var html: [2048]u8 = undefined;
    var opener = HttpProbe{ .body = std.fmt.bufPrint(&html, popup_opener_fmt, .{child_url}) catch fail("lifecycle: opener HTML") };
    if (!opener.start()) fail("lifecycle: opener fixture did not start");
    defer opener.shutdown();
    var url_buf: [128]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{opener.lis.port}) catch fail("lifecycle: opener URL");
    var cache_buf: [4096]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/lifecycle-cache", .{dir}, 0) catch fail("lifecycle: cache path");
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/lifecycle.sock", .{dir}, 0) catch fail("lifecycle: socket path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-lifecycle" });
    if (!cl.waitSeq(&cl.ack_proto, 0, 15_000)) fail("lifecycle: handshake");
    var policy = proto.NetPolicySet{
        .view = view_id,
        .serial = 1,
        .flags = proto.NetPolicySet.flag_allow_private,
        .block_types = 0,
        .allow_schemes = @import("web/netpolicy.zig").default_schemes,
        .max_requests = 1000,
        .max_bytes = 0,
        .max_navigations = 0,
        .deadline_ms = 0,
        .allow_top = &.{"127.0.0.1"},
        .allow_sub = &.{},
    };
    cl.send(policy);
    cl.send(proto.ViewCreateUrl{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0, .url = url });
    cl.send(proto.PopupPolicySet{ .view = view_id, .mode = proto.popup_mode_allow });
    if (!cl.waitTitle("opener:ready", 20_000) or !cl.waitBufferAfter(0, 20_000)) fail("lifecycle: opener did not load");
    if (!cl.waitCenterColor(.{ 255, 255, 136 }, 20_000)) fail("lifecycle: opener did not paint its click target");
    cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
    cl.clickCenter();
    if (!cl.waitSeq(&cl.pp_opened_seq, 0, 15_000) or !cl.waitPopupTitle("opener:yes", 20_000)) fail("lifecycle: popup did not load");
    const popup = cl.pp_view;
    if (!cl.pp_policy_known or cl.pp_policy_serial != 1 or cl.pp_policy_max_requests != 1000)
        fail("lifecycle: popup announcement lost its exact inherited policy");
    policy.serial = 2;
    policy.max_requests = 500;
    cl.send(policy);
    const allowed = cl.evalWaitView(popup, "fetch(location.href).then(r=>r.status)", true, 15_000);
    if (std.mem.indexOf(u8, allowed, "\"value\":200") == null) {
        std.debug.print("smoke-web: the popup's fetch answered '{s}'\n", .{allowed});
        fail("lifecycle: replacing opener policy damaged popup policy");
    }
    const blocked = cl.evalWaitView(popup, "fetch('http://forbidden.invalid/').then(()=> 'bad',()=> 'blocked')", true, 15_000);
    if (std.mem.indexOf(u8, blocked, "blocked") == null) fail("lifecycle: popup lost inherited host restrictions");
    var narrowed = policy;
    narrowed.view = popup;
    narrowed.serial = 3;
    narrowed.max_requests = 100;
    cl.pol_probe_view = popup;
    cl.send(narrowed);
    {
        const deadline = nowMs() + 15_000;
        while (cl.pol_probe_serial != narrowed.serial and nowMs() < deadline) cl.pump(50);
    }
    if (cl.pol_probe_serial != 3 or cl.pol_probe_active != 1) fail("lifecycle: adopted popup policy could not be tightened");

    const popup_fb = cl.pp_fb_seq;
    cl.send(proto.ViewHide{ .view = popup });
    cl.send(proto.ViewDiscard{ .view = popup });
    cl.send(proto.ViewShow{ .view = popup });
    if (!cl.waitSeq(&cl.pp_fb_seq, popup_fb, 15_000)) fail("lifecycle: refused popup discard did not restore its frame mapping");
    cl.send(proto.StreamOpen{ .view = popup, .req = 1, .audio = 0 });
    if (!cl.waitSeq(&cl.stream_open_seq, 0, 15_000) or !cl.stream_open_ok) fail("lifecycle: popup stream did not open");
    // Exercise accepts while the poll set also contains a stream socket.
    for (0..8) |_| {
        var joined = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        joined.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "lifecycle-join" });
        if (!joined.waitSeq(&joined.ack_proto, 0, 15_000)) fail("lifecycle: joining connection was lost");
        joined.deinit();
    }
    _ = cl.evalWaitView(popup, "setTimeout(()=>window.close(),50);1", false, 15_000);
    if (!cl.waitSeq(&cl.pp_closed_seq, 0, 15_000)) fail("lifecycle: engine close did not retire popup");
    if (!cl.waitSeq(&cl.stream_closed_seq, 0, 15_000) or cl.stream_closed_view != popup) fail("lifecycle: engine close left popup stream alive");
    const survivor = cl.evalWait("fetch(location.href).then(r=>r.status)", true, 15_000);
    if (std.mem.indexOf(u8, survivor, "\"value\":200") == null) fail("lifecycle: closing popup damaged opener policy");
    pass("lifecycle popup policy survives replacement and self-close; stream ends and refused discard remaps");

    const dl_view: u32 = 711;
    const fb_before = cl.fb_seq;
    cl.send(proto.ViewCreateUrl{ .view = dl_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0, .url = red_page });
    if (!cl.waitBufferAfter(fb_before, 20_000)) fail("lifecycle: download view did not open");
    cl.send(proto.DownloadStart{ .view = dl_view, .req = 42, .url = "data:application/octet-stream," ++ download_bytes });
    if (!cl.waitSeq(&cl.dl_offer_seq, 0, 15_000)) fail("lifecycle: download offer missing");
    const download_id = cl.dl_id;
    const dl_fb = cl.fb_seq;
    cl.send(proto.ViewHide{ .view = dl_view });
    cl.send(proto.ViewDiscard{ .view = dl_view });
    cl.send(proto.ViewShow{ .view = dl_view });
    if (!cl.waitBufferAfter(dl_fb, 15_000)) fail("lifecycle: download discard did not remap");
    if (cl.dl_failed != 0) fail("lifecycle: discard cancelled an offered download");
    var file_buf: [4096:0]u8 = undefined;
    const file = std.fmt.bufPrintSentinel(&file_buf, "{s}/lifecycle-download.bin", .{dir}, 0) catch fail("lifecycle: download path");
    cl.send(proto.DownloadDecide{ .view = dl_view, .id = download_id, .path = file });
    if (!cl.waitDlTerminal(download_id, 20_000) or cl.dl_done != 1) fail("lifecycle: preserved download did not complete");
    const fp = c.fopen(file.ptr, "rb") orelse fail("lifecycle: completed download missing");
    var bytes: [64]u8 = undefined;
    const n = c.fread(&bytes, 1, bytes.len, fp);
    _ = c.fclose(fp);
    if (!std.mem.eql(u8, bytes[0..n], download_bytes)) fail("lifecycle: preserved download content differs");
    pass("lifecycle discard preserves held downloads and remaps their live browser");
    cl.send(proto.ViewDestroy{ .view = dl_view });
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    reapHelper(pid, "lifecycle");
}

// ---------------------------------------------------------------------
// Stage cap: response-body capture (0x8B block, capability "capture")
// ---------------------------------------------------------------------

/// `{"kind":"gzipped",...}` (CAP_GZ_PLAIN) gzip-compressed, served with
/// `Content-Encoding: gzip`: the capture must hold what the PAGE got,
/// the decompressed JSON.
const CAP_GZ = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xab\x56\xca\xce\xcc\x4b\x51\xb2\x52\x4a\xaf\xca\x2c\x28\x48\x4d\x51\xd2\x51\x2a\x29\x4a\x4c\xce\x2e\x56\xb2\x8a\xae\x56\xca\x04\xc9\x94\x18\x02\x05\xf3\x12\x73\x53\x81\x6c\xe7\xc4\xb4\xc3\x2b\x15\x52\x52\x73\x14\x7c\x13\x8b\x94\x6a\x75\x60\x4a\x8c\x10\x4a\x82\x53\x93\xf3\x81\x26\xd6\xc6\xea\x28\x15\x24\x82\x24\x13\x93\x92\x53\x52\xd3\xd2\x33\x46\xe9\x91\x49\x2b\xd5\x02\x00\xb9\x79\x4c\xbe\x65\x02\x00\x00";
const CAP_GZ_PLAIN = "{\"kind\":\"gzipped\",\"tracks\":[{\"id\":\"t1\",\"name\":\"Caf\u{00e9} del Mar\"},{\"id\":\"t2\",\"name\":\"Second\"}],\"pad\":\"" ++ repeat("abcdefgh", 64) ++ "\"}";
const CAP_GQL_BODY = "{\"operationName\":\"fetchPlaylist\",\"variables\":{\"offset\":0,\"limit\":25}}";
/// Bigger than the stage's per-body cap, so it must arrive truncated.
const CAP_BIG_LEN = 3 * 1024 * 1024;
const CAP_MAX_BODY = 2 * 1024 * 1024;

/// The page fetches everything the filter must keep and everything it
/// must refuse, in one run, the first fetch at document start (the
/// capture has to be live before the first request).
const cap_page =
    \\<!doctype html><html><head><title>cap-start</title></head><body>
    \\<img src="/api/img.png">
    \\<script>
    \\(async function () {
    \\  const t = async (u, o) => { try { const r = await fetch(u, o); return await r.text(); } catch (e) { return "ERR"; } };
    \\  await t("/api/items?page=1");
    \\  await t("/api/graphql", { method: "POST", headers: { "content-type": "application/json" },
    \\    body: JSON.stringify({ operationName: "fetchPlaylist", variables: { offset: 0, limit: 25 } }) });
    \\  const gz = await t("/api/gz");
    \\  await t("/api/big");
    \\  await t("/api/latin1");
    \\  await t("/api/page.css");
    \\  await t("/notapi/items");
    \\  fetch("/api/items?page=9");
    \\  history.pushState({}, "", "/cap/route2");
    \\  await t("/api/items?page=2");
    \\  document.title = "cap-done:" + (gz.indexOf("gzipped") >= 0 ? "gz" : "nogz");
    \\})();
    \\</script></body></html>
;

const cap_page2 =
    \\<!doctype html><html><head><title>cap2-start</title></head><body><script>
    \\fetch("/api/items?page=3").then(r => r.text()).then(() => { document.title = "cap2-done"; });
    \\</script></body></html>
;

const CapServer = struct {
    lis: tcpserver.Listener = .{ .backlog = 64, .poll_ms = 100 },
    big: []u8 = &.{},
    /// The graphql POST body as the SERVER received it.
    gql_seen: [256]u8 = undefined,
    gql_len: std.atomic.Value(usize) = .init(0),

    fn start(self: *CapServer) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *CapServer = @ptrCast(@alignCast(ctx.?));
        self.handle(afd);
        return false;
    }

    /// Read a whole request: headers, then a Content-Length body.
    fn readAll(afd: c_int, buf: []u8) []const u8 {
        var n: usize = 0;
        while (n < buf.len) {
            var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
            if (c.poll(@ptrCast(&pfd), 1, 3000) <= 0) break;
            const r = c.read(afd, buf.ptr + n, buf.len - n);
            if (r <= 0) break;
            n += @intCast(r);
            const got = buf[0..n];
            const end = std.mem.indexOf(u8, got, "\r\n\r\n") orelse continue;
            var want: usize = 0;
            var lines = std.mem.splitSequence(u8, got[0..end], "\r\n");
            while (lines.next()) |l| {
                if (l.len > 15 and std.ascii.eqlIgnoreCase(l[0..15], "content-length:"))
                    want = std.fmt.parseInt(usize, std.mem.trim(u8, l[15..], " "), 10) catch 0;
            }
            if (n >= end + 4 + want) break;
        }
        return buf[0..n];
    }

    fn respond(afd: c_int, ctype: []const u8, extra: []const u8, body: []const u8) void {
        var head: [512]u8 = undefined;
        const hdr = std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\n{s}Connection: close\r\n\r\n", .{ ctype, body.len, extra }) catch return;
        writeLoop(afd, hdr);
        writeLoop(afd, body);
    }

    fn writeLoop(fd: c_int, data: []const u8) void {
        var off: usize = 0;
        while (off < data.len) {
            const n = c.write(fd, data.ptr + off, data.len - off);
            if (n <= 0) {
                if (n < 0 and std.c._errno().* == c.EINTR) continue;
                return;
            }
            off += @intCast(n);
        }
    }

    fn handle(self: *CapServer, afd: c_int) void {
        var req_buf: [16 * 1024]u8 = undefined;
        const raw = readAll(afd, &req_buf);
        const eq = std.mem.startsWith;
        const line_end = std.mem.indexOf(u8, raw, "\r\n") orelse return;
        const line = raw[0..line_end];
        var parts = std.mem.splitScalar(u8, line, ' ');
        _ = parts.next();
        const path = parts.next() orelse return;
        if (eq(u8, path, "/cap2")) return respond(afd, "text/html", "", cap_page2);
        if (eq(u8, path, "/cap")) return respond(afd, "text/html", "", cap_page);
        if (eq(u8, path, "/api/items?page=")) {
            var b: [96]u8 = undefined;
            const body = std.fmt.bufPrint(&b, "{{\"page\":{s},\"items\":[\"a\",\"b\",\"c\"]}}", .{path["/api/items?page=".len..]}) catch return;
            return respond(afd, "application/json", "", body);
        }
        if (eq(u8, path, "/api/graphql")) {
            if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |hdr_end| {
                const body = raw[hdr_end + 4 ..];
                const n = @min(body.len, self.gql_seen.len);
                @memcpy(self.gql_seen[0..n], body[0..n]);
                self.gql_len.store(n, .release);
            }
            return respond(afd, "application/json; charset=utf-8", "", "{\"data\":{\"playlist\":{\"name\":\"Mix\"}}}");
        }
        if (eq(u8, path, "/api/gz")) return respond(afd, "application/json", "Content-Encoding: gzip\r\n", CAP_GZ);
        if (eq(u8, path, "/api/big")) return respond(afd, "application/json", "", self.big);
        if (eq(u8, path, "/api/latin1")) return respond(afd, "text/plain; charset=iso-8859-1", "", "caf\xe9");
        if (eq(u8, path, "/api/page.css")) return respond(afd, "text/css", "", "body{}");
        // Served as JSON on purpose: only the resource TYPE (an image)
        // keeps it out of the capture.
        if (eq(u8, path, "/api/img.png")) return respond(afd, "application/json", "", "{\"img\":true}");
        if (eq(u8, path, "/notapi/items")) return respond(afd, "application/json", "", "{\"not\":\"api\"}");
        respond(afd, "text/plain", "", "unknown");
    }

    fn deinit(self: *CapServer, gpa: std.mem.Allocator) void {
        self.lis.deinit();
        gpa.free(self.big);
    }
};

/// Pull one metadata page. The entries borrow from the client's reply
/// buffer: valid until the next capture_list.
fn capList(cl: *Client, view: u32, since: u32, max: u16) proto.CaptureList {
    return capListWith(cl, view, since, max, 0);
}

fn capListWith(cl: *Client, view: u32, since: u32, max: u16, flags: u8) proto.CaptureList {
    const before = cl.cap_list_seq;
    cl.send(proto.CaptureListReq{ .view = view, .since = since, .max = max, .flags = flags });
    if (!cl.waitSeq(&cl.cap_list_seq, before, 10_000)) fail("stage cap: no capture_list reply");
    return proto.CaptureList.decodeAlloc(cl.cap_list_raw.items, cl.gpa) catch fail("stage cap: capture_list decode");
}

const CapBody = struct { bytes: []u8, total: u64, trunc: proto.CaptureTrunc, complete: bool, headers: []u8, chunks: u32 };

/// A whole body, paged in `chunk`-byte reads. Caller frees both slices.
fn capBody(cl: *Client, view: u32, seq: u32, part: proto.CapturePart, chunk: u32) CapBody {
    var out: std.ArrayList(u8) = .empty;
    var headers: []u8 = &.{};
    var total: u64 = 0;
    var trunc: proto.CaptureTrunc = .none;
    var complete = false;
    var chunks: u32 = 0;
    while (true) {
        const before = cl.cap_body_seq;
        cl.send(proto.CaptureBodyReq{ .view = view, .seq = seq, .part = @intFromEnum(part), .offset = out.items.len, .max = chunk });
        if (!cl.waitSeq(&cl.cap_body_seq, before, 10_000)) fail("stage cap: no capture_body reply");
        const b = proto.decode(proto.CaptureBody, cl.cap_body_raw.items) catch fail("stage cap: capture_body decode");
        if (b.found == 0) fail("stage cap: a listed exchange's body was not found");
        if (b.offset != out.items.len) fail("stage cap: capture_body answered for another offset");
        if (out.items.len == 0 and part == .response) headers = cl.gpa.dupe(u8, b.headers.s) catch fail("oom");
        total = b.total;
        trunc = @enumFromInt(b.trunc);
        complete = b.complete != 0;
        out.appendSlice(cl.gpa, b.data.s) catch fail("oom");
        chunks += 1;
        if (b.data.s.len == 0 or out.items.len >= total) break;
    }
    return .{ .bytes = out.toOwnedSlice(cl.gpa) catch fail("oom"), .total = total, .trunc = trunc, .complete = complete, .headers = headers, .chunks = chunks };
}

fn capFind(entries: []const proto.CaptureEntry, url_suffix: []const u8) ?proto.CaptureEntry {
    for (entries) |e| {
        if (std.mem.endsWith(u8, e.url.s, url_suffix)) return e;
    }
    return null;
}

/// Stage cap: response-body capture against real CEF.
///
///   the capture is installed BEFORE `view_create_url`, so the page's
///   first fetch is kept; exactly the exchanges the filter names are
///   kept (a mime mismatch, a url mismatch and an image served as JSON
///   are not); a POST's request body, response headers and a gzip
///   body DECODED as the page saw it; each exchange's seq is its
///   net_log row; a body past the per-body cap is cut with the reason
///   and the delivered size; bodies page in chunks; the capture
///   survives an SPA route change and a full navigation; clear and
///   disable narrow it.
fn runCaptureStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var srv = CapServer{};
    srv.big = gpa.alloc(u8, CAP_BIG_LEN) catch fail("oom");
    @memcpy(srv.big[0..8], "{\"big\":\"");
    @memset(srv.big[8 .. CAP_BIG_LEN - 2], 'x');
    @memcpy(srv.big[CAP_BIG_LEN - 2 ..], "\"}");
    if (!srv.start()) fail("stage cap: loopback HTTP server would not start");
    defer srv.deinit(gpa);

    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/cap-cache", .{dir}, 0) catch fail("stage cap cache path");
    mkdirZ(cache_dir);
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/cap.sock", .{dir}, 0) catch fail("stage cap sock");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (!cl.acks(.capture)) fail("stage cap: hello_ack lacks the capture capability");

    var page_buf: [96]u8 = undefined;
    const page_url = std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/cap", .{srv.lis.port}) catch fail("stage cap url");
    cl.send(proto.CaptureSet{
        .view = view_id,
        .serial = 1,
        .op = @intFromEnum(proto.CaptureOp.install),
        .upto = 0,
        .types = webfilter.RType.xhr.bit(),
        .max_body = CAP_MAX_BODY,
        .max_total = 64 * 1024 * 1024,
        .url_contains = "/api/",
        .url_regex = "",
        .hosts = &.{"127.0.0.1"},
        .methods = &.{},
        .mime_prefixes = &.{ "application/json", "text/plain" },
    });
    cl.resetTitle();
    cl.send(proto.ViewCreateUrl{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0, .url = page_url });
    if (!cl.waitTitle("cap-done", 30_000)) fail("stage cap: the capture page never finished its fetches");
    if (std.mem.indexOf(u8, cl.titleSlice(), "cap-done:gz") == null) fail("stage cap: the page itself did not get the gzip body decoded");

    // A finished fetch is not yet a finished exchange on the IO thread:
    // wait for the six. The seventh (page=9) is a fetch whose body the
    // page never reads, and the engine keeps that load open.
    var l = capList(&cl, view_id, 0, 100);
    {
        const d = nowMs() + 10_000;
        while ((l.in_flight != 1 or l.entries.len < 6) and nowMs() < d) {
            gpa.free(l.entries);
            cl.pump(100);
            l = capList(&cl, view_id, 0, 100);
        }
    }
    defer gpa.free(l.entries);
    if (l.state != @intFromEnum(proto.CaptureState.active)) fail("stage cap: the capture is not active");
    if (l.in_flight != 1) fail("stage cap: the unread fetch is not the one exchange left in flight");
    if (l.entries.len != 6) {
        for (l.entries) |e| say(e.url.s);
        fail("stage cap: the filter did not keep exactly the six /api/ json/text fetches (css, /notapi/, the <img>, the documents must stay out)");
    }
    for (l.entries, 0..) |e, i| {
        if (e.flags & proto.CaptureEntry.flag_complete == 0) fail("stage cap: an exchange is listed but not complete");
        if (e.cursor != i + 1) fail("stage cap: cursors are not the finish order 1..n");
    }
    const p1 = capFind(l.entries, "/api/items?page=1") orelse fail("stage cap: the page's FIRST fetch was not captured (capture not live before the first request)");
    const gql = capFind(l.entries, "/api/graphql") orelse fail("stage cap: the graphql POST was not captured");
    const gz = capFind(l.entries, "/api/gz") orelse fail("stage cap: the gzip response was not captured");
    const big = capFind(l.entries, "/api/big") orelse fail("stage cap: the big response was not captured");
    const lat = capFind(l.entries, "/api/latin1") orelse fail("stage cap: the latin-1 text response was not captured");
    _ = capFind(l.entries, "/api/items?page=2") orelse fail("stage cap: a fetch after an SPA route change was not captured");
    pass("stage cap-a the capture is live before the first request and keeps exactly what the filter names");

    // The unread body: listed only on request, cursor 0, not complete,
    // and every byte already readable.
    var unread_seq: u32 = 0;
    {
        const withf = capListWith(&cl, view_id, 0, 100, proto.CaptureListReq.flag_in_flight);
        defer gpa.free(withf.entries);
        if (withf.entries.len != 7) fail("stage cap: in-flight listing did not add the unread exchange after the six");
        const u = withf.entries[6];
        if (!std.mem.endsWith(u8, u.url.s, "/api/items?page=9") or u.cursor != 0 or u.flags & proto.CaptureEntry.flag_complete != 0)
            fail("stage cap: the in-flight entry is not the unread page=9, cursor 0, incomplete");
        if (withf.next_cursor != l.next_cursor) fail("stage cap: listing in-flight exchanges moved the cursor");
        unread_seq = u.seq;
        const b = capBody(&cl, view_id, u.seq, .response, proto.MAX_CAPTURE_CHUNK);
        defer gpa.free(b.bytes);
        defer gpa.free(b.headers);
        if (!std.mem.eql(u8, b.bytes, "{\"page\":9,\"items\":[\"a\",\"b\",\"c\"]}")) fail("stage cap: the unread body was not held whole");
        if (b.complete) fail("stage cap: an unfinished exchange's body reads complete");
    }
    pass("stage cap-a2 a body the page never reads stays in flight (the engine keeps its load open), listed on request and readable whole");

    // Each exchange joins its net_log row by seq.
    {
        const before = cl.net_log_seq;
        cl.send(proto.NetLogReq{ .view = view_id, .since = 0, .max = 128 });
        if (!cl.waitSeq(&cl.net_log_seq, before, 10_000)) fail("stage cap: no net_log reply");
        const log = proto.NetLog.decodeAlloc(cl.net_log_raw.items, gpa) catch fail("stage cap: net_log decode");
        defer log.freeDecoded(gpa);
        for (l.entries) |e| {
            var joined = false;
            for (log.entries) |row| {
                if (row.entry.seq == e.seq and std.mem.eql(u8, row.entry.url, e.url.s)) joined = true;
            }
            if (!joined) fail("stage cap: a captured exchange's seq does not name its net_log row");
        }
    }
    pass("stage cap-b every captured exchange's seq is its web_network row");

    {
        const b = capBody(&cl, view_id, p1.seq, .response, proto.MAX_CAPTURE_CHUNK);
        defer gpa.free(b.bytes);
        defer gpa.free(b.headers);
        if (!std.mem.eql(u8, b.bytes, "{\"page\":1,\"items\":[\"a\",\"b\",\"c\"]}")) fail("stage cap: the page-1 body differs from what was served");
        if (!b.complete) fail("stage cap: a finished exchange's body reads incomplete");
        if (std.mem.indexOf(u8, b.headers, "\"content-type\"") == null and std.mem.indexOf(u8, b.headers, "\"Content-Type\"") == null)
            fail("stage cap: the response headers were not kept");
    }
    {
        if (!std.mem.eql(u8, gql.method, "POST")) fail("stage cap: the graphql exchange lost its method");
        const rq = capBody(&cl, view_id, gql.seq, .request, proto.MAX_CAPTURE_CHUNK);
        defer gpa.free(rq.bytes);
        const seen = srv.gql_seen[0..srv.gql_len.load(.acquire)];
        if (!std.mem.eql(u8, rq.bytes, CAP_GQL_BODY) or !std.mem.eql(u8, rq.bytes, seen)) {
            say(rq.bytes);
            fail("stage cap: the POST request body is not what the page sent and the server got");
        }
        if (!std.mem.eql(u8, gql.charset, "utf-8")) fail("stage cap: the response charset was not kept");
    }
    pass("stage cap-c a POST keeps its request body, the response its headers and charset");

    {
        const b = capBody(&cl, view_id, gz.seq, .response, proto.MAX_CAPTURE_CHUNK);
        defer gpa.free(b.bytes);
        defer gpa.free(b.headers);
        if (!std.mem.eql(u8, b.bytes, CAP_GZ_PLAIN)) {
            if (std.mem.startsWith(u8, b.bytes, "\x1f\x8b")) fail("stage cap: the gzip body was kept COMPRESSED, not as the page decoded it");
            fail("stage cap: the gzip body differs from its decompressed form");
        }
        if (std.mem.indexOf(u8, b.headers, "gzip") == null) fail("stage cap: the Content-Encoding header was not kept beside the decoded body");
    }
    pass("stage cap-d a gzip response is kept DECODED, with its Content-Encoding header");

    {
        if (big.trunc != @intFromEnum(proto.CaptureTrunc.body_cap)) fail("stage cap: the over-cap body is not marked body_cap");
        if (big.body_len != CAP_MAX_BODY) fail("stage cap: the over-cap body was not kept up to the cap exactly");
        if (big.body_seen != CAP_BIG_LEN) fail("stage cap: the over-cap body does not report the size the engine delivered");
        const b = capBody(&cl, view_id, big.seq, .response, 512 * 1024);
        defer gpa.free(b.bytes);
        defer gpa.free(b.headers);
        if (b.chunks != 4) fail("stage cap: a 2 MiB body did not page as four 512 KiB chunks");
        if (!std.mem.eql(u8, b.bytes, srv.big[0..CAP_MAX_BODY])) fail("stage cap: the paged body is not the served prefix");
    }
    pass("stage cap-e a body past the per-body cap is cut with its reason and delivered size, and pages in chunks");

    {
        const b = capBody(&cl, view_id, lat.seq, .response, proto.MAX_CAPTURE_CHUNK);
        defer gpa.free(b.bytes);
        defer gpa.free(b.headers);
        if (!std.mem.eql(u8, b.bytes, "caf\xe9")) fail("stage cap: the latin-1 body is not its raw bytes");
        if (!std.ascii.eqlIgnoreCase(lat.charset, "iso-8859-1")) fail("stage cap: the latin-1 charset was not kept");
    }

    // A full navigation: the capture belongs to the view, not the page.
    var p2_buf: [96]u8 = undefined;
    const page2 = std.fmt.bufPrint(&p2_buf, "http://127.0.0.1:{d}/cap2", .{srv.lis.port}) catch fail("stage cap url2");
    cl.resetTitle();
    cl.send(proto.Navigate{ .view = view_id, .url = page2 });
    if (!cl.waitTitle("cap2-done", 20_000)) fail("stage cap: the second page never finished");
    // Leaving the page ends the unread load, so it settles too.
    var after_nav = capList(&cl, view_id, l.next_cursor, 100);
    {
        const d = nowMs() + 10_000;
        while ((after_nav.entries.len < 2 or after_nav.in_flight != 0) and nowMs() < d) {
            gpa.free(after_nav.entries);
            cl.pump(100);
            after_nav = capList(&cl, view_id, l.next_cursor, 100);
        }
    }
    if (after_nav.entries.len != 2 or capFind(after_nav.entries, "/api/items?page=3") == null)
        fail("stage cap: the capture did not survive a full navigation");
    const settled = capFind(after_nav.entries, "/api/items?page=9") orelse fail("stage cap: leaving the page did not settle the unread exchange");
    if (settled.seq != unread_seq) fail("stage cap: the settled unread exchange changed seq");
    var nav_cursor: u32 = 0;
    for (after_nav.entries) |e| nav_cursor = @max(nav_cursor, e.cursor);
    const finished_total = l.entries.len + after_nav.entries.len;
    gpa.free(after_nav.entries);
    pass("stage cap-f the capture survives an SPA route change and a full navigation");

    // Paging, clear, disable.
    {
        const first = capList(&cl, view_id, 0, 3);
        defer gpa.free(first.entries);
        if (first.entries.len != 3 or first.more == 0 or first.next_cursor != 3) fail("stage cap: a 3-entry page did not report more and its cursor");
        const stored_before = first.stored;
        cl.send(proto.CaptureSet{
            .view = view_id,
            .serial = 1,
            .op = @intFromEnum(proto.CaptureOp.clear),
            .upto = first.next_cursor,
            .types = 0,
            .max_body = 0,
            .max_total = 0,
            .url_contains = "",
            .url_regex = "",
            .hosts = &.{},
            .methods = &.{},
            .mime_prefixes = &.{},
        });
        const rest = capList(&cl, view_id, 0, 100);
        defer gpa.free(rest.entries);
        if (rest.entries.len != finished_total - 3 or rest.entries[0].cursor != 4) fail("stage cap: clear up to a cursor did not free exactly those exchanges");
        if (rest.stored >= stored_before) fail("stage cap: clear did not give the bytes back");
    }
    cl.send(proto.CaptureSet{
        .view = view_id,
        .serial = 1,
        .op = @intFromEnum(proto.CaptureOp.disable),
        .upto = 0,
        .types = 0,
        .max_body = 0,
        .max_total = 0,
        .url_contains = "",
        .url_regex = "",
        .hosts = &.{},
        .methods = &.{},
        .mime_prefixes = &.{},
    });
    cl.resetTitle();
    cl.send(proto.NavAction{ .view = view_id, .action = @intFromEnum(proto.NavAct.reload) });
    if (!cl.waitTitle("cap2-done", 20_000)) fail("stage cap: the reload after disable never finished");
    cl.pump(500);
    {
        const d = capList(&cl, view_id, nav_cursor, 100);
        defer gpa.free(d.entries);
        if (d.state != @intFromEnum(proto.CaptureState.disabled)) fail("stage cap: disable did not report state disabled");
        if (d.entries.len != 0) fail("stage cap: a disabled capture recorded a new exchange");
        const all = capList(&cl, view_id, 0, 100);
        defer gpa.free(all.entries);
        if (all.entries.len != finished_total - 3) fail("stage cap: disable dropped exchanges it should have kept");
    }
    pass("stage cap-g clear frees up to a cursor and gives the bytes back; disable keeps what is held and records nothing new");

    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.pump(500);
    cl.deinit();
    reapHelper(pid, "stage cap");
}

/// Stage 22j3: an offer nobody answers expires (`download_hold_ms`,
/// shortened through `SKETERM_WEB_DOWNLOAD_HOLD_MS`) into a terminal
/// `failed` frame — not silence, not `done` — and leaves no throwaway
/// file behind: the expiry takes `download_cancel`'s path, which
/// continues the held target callback into a `/tmp` path the engine
/// must be allowed to finish with before it is unlinked.
///
/// Its own helper, because the hold is process-wide and the main
/// helper's stages decide their offers well inside five minutes.
fn runDownloadHoldStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    const HOLD_MS: i64 = 1_500;
    _ = c.setenv("SKETERM_WEB_DOWNLOAD_HOLD_MS", "1500", 1);
    defer _ = unsetEnv("SKETERM_WEB_DOWNLOAD_HOLD_MS");
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/dlhold-cache", .{dir}, 0) catch fail("stage 22j3 cache path");
    mkdirZ(cache_dir);
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/dlhold.sock", .{dir}, 0) catch fail("stage 22j3 sock");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (!cl.acks(.downloads)) fail("stage 22j3: hello_ack lacks the downloads capability");
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 22j3: no frame_buffer for the view");

    cl.navigate(download_page);
    const offer0 = cl.dl_offer_seq;
    {
        var tries: u8 = 0;
        while (tries < 5 and cl.dl_offer_seq == offer0) : (tries += 1) {
            cl.clickCenter();
            _ = cl.drive(400, 0);
        }
    }
    if (!cl.waitSeq(&cl.dl_offer_seq, offer0, 20_000))
        fail("stage 22j3: a clicked download anchor produced no ev_download_offer");
    const id = cl.dl_id;
    const offered_at = nowMs();
    // Deliberately no decide: the helper has to answer on its own.
    if (!cl.waitDlTerminal(id, HOLD_MS + 20_000))
        fail("stage 22j3: an unanswered offer never reached a terminal progress frame (the hold did not expire)");
    if (cl.dl_failed != 1 or cl.dl_done != 0)
        fail("stage 22j3: the expired offer was reported done, not failed");
    if (nowMs() - offered_at < HOLD_MS / 2)
        fail("stage 22j3: the offer failed at once instead of being HELD for the configured time");
    // The engine has finished with the throwaway target by the time
    // it reports terminal; the entry's drop unlinks it. Give the
    // filesystem a moment and then insist nothing is left.
    cl.pump(1_000);
    var trash_buf: [128:0]u8 = undefined;
    const trash = std.fmt.bufPrintSentinel(&trash_buf, "/tmp/sketerm-webdl-cancel-{d}-{d}.part", .{ pid, id }, 0) catch fail("stage 22j3 path");
    if (c.access(trash.ptr, c.F_OK) == 0) {
        _ = c.unlink(trash.ptr);
        fail("stage 22j3: the expiry left its throwaway download file in /tmp");
    }
    // Still serving afterwards: the expiry retired one entry, not the
    // helper.
    const dmg = cl.dmg_seq;
    cl.navigate(blue_page);
    if (!cl.waitDamageAfter(dmg, 20_000)) fail("stage 22j3: the helper stopped serving after the hold expiry");
    pass("stage 22j3 an unanswered download offer expires into a failed frame and leaves no file behind");

    cl.send(proto.ViewDestroy{ .view = view_id });
    {
        const d = nowMs() + 1_500;
        while (nowMs() < d) cl.pump(50);
    }
    cl.deinit();
    reapHelperTimeout(pid, "stage 22j3 helper", 30_000);
}

fn runWebrequestStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/wqdata", .{dir}, 0) catch fail("stage 34 data path");
    mkdirZ(data_dir);
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/wqcache", .{dir}, 0) catch fail("stage 34 cache path");
    mkdirZ(cache_dir);

    var ext_buf: [4096]u8 = undefined;
    const ext_dir = std.fmt.bufPrint(&ext_buf, "{s}/wqfix", .{dir}) catch fail("stage 34 ext path");
    mkdirZ(ext_dir);
    if (!writeFile(ext_dir, "manifest.json", wq_manifest)) fail("stage 34: could not write the fixture manifest");
    if (!writeFile(ext_dir, "bg.js", wq_bg)) fail("stage 34: could not write the fixture background");

    var srv = WreqServer{};
    if (!srv.start()) fail("stage 34: loopback HTTP server would not start");
    defer srv.deinit();
    var pa_buf: [2048]u8 = undefined;
    var pb_buf: [1024]u8 = undefined;
    var pc_buf: [1024]u8 = undefined;
    srv.page_a = wqPageA(&pa_buf, srv.lis.port);
    srv.page_b = wqPageHang(&pb_buf, srv.lis.port, "/hangme", "wq-b");
    srv.page_c = wqPageHang(&pc_buf, srv.lis.port, "/slowme", "wq-c");

    var url_a: [96]u8 = undefined;
    var url_b: [96]u8 = undefined;
    var url_c: [96]u8 = undefined;
    const page_a = std.fmt.bufPrint(&url_a, "http://127.0.0.1:{d}/pa", .{srv.lis.port}) catch fail("url");
    const page_b = std.fmt.bufPrint(&url_b, "http://127.0.0.1:{d}/pb", .{srv.lis.port}) catch fail("url");
    const page_c = std.fmt.bufPrint(&url_c, "http://127.0.0.1:{d}/pc", .{srv.lis.port}) catch fail("url");

    const ext_id = "wreqfixture01";

    // ── Helper 1: a deliberately LONG fail-open deadline, so that in
    // 34b it is unambiguously the REMOVAL, and not the timeout, that
    // released the held request.
    {
        _ = c.setenv("SKETERM_WEB_WREQ_TIMEOUT_MS", "20000", 1);
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/wq1.sock", .{dir}, 0) catch fail("stage 34 sock");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        if (!cl.acks(.webext)) fail("stage 34: hello_ack lacks the webext capability");

        cl.send(proto.WebextSet{ .id = ext_id, .dir = ext_dir, .enabled = 1 });
        {
            const d = nowMs() + 5_000;
            while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
        }
        if (cl.we_ok != 1) {
            std.debug.print("stage 34: load error \"{s}\"\n", .{cl.we_err[0..cl.we_err_len]});
            fail("stage 34: the fixture extension failed to load");
        }
        // The background page must be up and its three listeners
        // registered before any request is made, or the stage would be
        // measuring a race instead of the feature.
        {
            const d = nowMs() + 2500;
            while (nowMs() < d) cl.pump(50);
        }

        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage 34: no frame_buffer for the page view");

        // -- 34a: cancel, redirect, header modification ---------------
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_a });
        if (!cl.waitTitle("wq-a:", 30_000)) {
            std.debug.print("stage 34a: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 34a: the page never reported its results");
        }
        const res = cl.titleSlice();
        if (!std.mem.eql(u8, res, "wq-a:111")) {
            std.debug.print("stage 34a: expected \"wq-a:111\" (cancel/redirect/header), got \"{s}\"\n", .{res});
            fail("stage 34a: a blocking decision did not take effect");
        }
        if (srv.blockme_hits.load(.acquire) != 0) {
            fail("stage 34a: the cancelled request still reached the network");
        }

        // -- 34d: the onHeadersReceived ceiling -----------------------
        cl.wq_seen = false;
        cl.send(proto.WebextWreqStatsReq{});
        {
            const d = nowMs() + 3000;
            while (!cl.wq_seen and nowMs() < d) cl.pump(50);
        }
        if (!cl.wq_seen) fail("stage 34d: the helper never answered webext_wreq_stats");
        if (cl.wq_held == 0) fail("stage 34d: no request was ever held");
        if (cl.wq_cancelled == 0) fail("stage 34d: the cancel was not counted");
        if (cl.wq_redirected == 0) fail("stage 34d: the redirect was not counted");
        if (cl.wq_headers_modified == 0) fail("stage 34d: the header modification was not counted");
        // The CANARY for the measured engine limitation: the
        // onHeadersReceived listener ran (it saw the real X-Stage
        // response header) but the helper counted its decision as
        // undeliverable. If a future CEF grows an async response hook,
        // this assertion is what will fail and say so.
        if (cl.wq_hdr_recv_dropped == 0) {
            fail("stage 34d: onHeadersReceived was never dispatched at all");
        }
        if (cl.wq_timed_out != 0 or cl.wq_failed_open != 0) {
            fail("stage 34d: an ordinary page load should never fail a request open");
        }
        pass("stage 34a blocking webRequest (cancel never hits the network, redirect lands, header arrives)");
        pass("stage 34d onHeadersReceived runs and sees real headers; its decision is counted, not applied");

        // -- 34b: held request survives removal mid-flight ------------
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_b });
        if (!cl.waitTitle("wq-b-start", 30_000)) fail("stage 34b: the hang page never loaded");
        // Let the fetch actually start and be HELD (its listener returns
        // a Promise that never settles).
        {
            const d = nowMs() + 1500;
            while (nowMs() < d) cl.pump(50);
        }
        cl.send(proto.WebextRemove{ .id = ext_id });
        // 20s deadline vs a 10s wait: only the removal can answer here.
        if (!cl.waitTitle("wq-b-done", 10_000)) {
            std.debug.print("stage 34b: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 34b: a request held by a removed extension never completed");
        }
        pass("stage 34b held request released when the extension is removed mid-flight");

        cl.send(proto.ViewDestroy{ .view = view_id });
        {
            const d = nowMs() + 2500;
            while (nowMs() < d) cl.pump(50);
        }
        cl.deinit();
        reapHelperTimeout(pid, "stage 34 helper 1", 30_000);
    }

    // ── Helper 2: a SHORT fail-open deadline, so the timeout itself is
    // what releases the request — and releases it open.
    {
        _ = c.setenv("SKETERM_WEB_WREQ_TIMEOUT_MS", "400", 1);
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/wq2.sock", .{dir}, 0) catch fail("stage 34 sock2");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        cl.send(proto.WebextSet{ .id = ext_id, .dir = ext_dir, .enabled = 1 });
        {
            const d = nowMs() + 5_000;
            while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
        }
        if (cl.we_ok != 1) fail("stage 34c: the fixture extension failed to load");
        {
            const d = nowMs() + 2500;
            while (nowMs() < d) cl.pump(50);
        }

        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage 34c: no frame_buffer");
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_c });
        // The extension is untouched: only the deadline can answer, and
        // it must answer CONTINUE — a fail-open. A cancel here would
        // show up as the fetch rejecting, but the page reports done
        // either way, so the counters below are the real assertion.
        if (!cl.waitTitle("wq-c-done", 20_000)) {
            std.debug.print("stage 34c: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 34c: a request held by a listener that never answers hung past its deadline");
        }
        cl.wq_seen = false;
        cl.send(proto.WebextWreqStatsReq{});
        {
            const d = nowMs() + 3000;
            while (!cl.wq_seen and nowMs() < d) cl.pump(50);
        }
        if (!cl.wq_seen) fail("stage 34c: the helper never answered webext_wreq_stats");
        if (cl.wq_timed_out == 0) fail("stage 34c: the timeout path was never taken");
        if (cl.wq_failed_open < cl.wq_timed_out) fail("stage 34c: a timeout must be counted as a fail-open");
        if (cl.wq_cancelled != 0) fail("stage 34c: a timeout must never cancel a request");
        pass("stage 34c a never-answering listener times out and fails OPEN, never cancels");

        cl.send(proto.WebextRemove{ .id = ext_id });
        cl.send(proto.ViewDestroy{ .view = view_id });
        {
            const d = nowMs() + 2500;
            while (nowMs() < d) cl.pump(50);
        }
        cl.deinit();
        reapHelperTimeout(pid, "stage 34 helper 2", 30_000);
    }
    _ = unsetEnv("SKETERM_WEB_WREQ_TIMEOUT_MS");
}

// ---------------------------------------------------------------------
// Stage 43: every extension is consulted, and the API gaps are real
// ---------------------------------------------------------------------

/// Stage 43's router: which endpoints the browser actually reached is
/// half of what the stage asserts.
const XaServer = struct {
    lis: tcpserver.Listener = .{ .backlog = 64, .poll_ms = 100 },
    r1_hits: std.atomic.Value(u32) = .init(0),
    rdst_hits: std.atomic.Value(u32) = .init(0),

    fn start(self: *XaServer) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *XaServer = @ptrCast(@alignCast(ctx.?));
        self.handle(afd);
        return false;
    }

    fn handle(self: *XaServer, afd: c_int) void {
        var req: [8192]u8 = undefined;
        var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(@ptrCast(&pfd), 1, 3000) <= 0) return;
        const n = c.read(afd, &req, req.len);
        if (n <= 0) return;
        const raw = req[0..@intCast(n)];
        var body_buf: [8192]u8 = undefined;
        var body: []const u8 = "ok";
        var ctype: []const u8 = "text/plain";
        if (std.mem.indexOf(u8, raw, "GET /x/page") != null) {
            body = xa_page;
            ctype = "text/html";
        } else if (std.mem.indexOf(u8, raw, "GET /x/r1") != null) {
            _ = self.r1_hits.fetchAdd(1, .release);
            body = "R1-REACHED";
        } else if (std.mem.indexOf(u8, raw, "GET /x/rdst2") != null) {
            body = "RDST2";
        } else if (std.mem.indexOf(u8, raw, "GET /x/rdst") != null) {
            _ = self.rdst_hits.fetchAdd(1, .release);
            body = "RDST";
        } else if (std.mem.indexOf(u8, raw, "GET /x/r2") != null) {
            body = "R2-ORIGINAL";
        } else if (std.mem.indexOf(u8, raw, "GET /x/h") != null) {
            var w = std.Io.Writer.fixed(&body_buf);
            for (raw) |ch| w.writeByte(std.ascii.toLower(ch)) catch break;
            body = body_buf[0..w.end];
        }
        tcpserver.respondOk(afd, ctype, body, tcpserver.CORS);
    }

    fn deinit(self: *XaServer) void {
        self.lis.deinit();
    }
};

/// Three same-origin fetches whose fate is decided by TWO extensions:
/// /x/r1 is redirected by A and cancelled by B (the cancel must win and
/// neither url may reach the network), /x/r2 is redirected by A alone
/// (it must land), /x/h gets a header from each (both must arrive).
const xa_page =
    \\<!doctype html><html><head><title>xa-start</title></head><body style="margin:0"><p>xa</p><script>
    \\(async function () {
    \\  var r = [];
    \\  try { await fetch("/x/r1"); r.push("r1:loaded"); } catch (e) { r.push("r1:blocked"); }
    \\  try { r.push("r2:" + (await (await fetch("/x/r2")).text())); } catch (e) { r.push("r2:err"); }
    \\  try {
    \\    var h = await (await fetch("/x/h")).text();
    \\    r.push("h:" + (h.indexOf("x-a: a") >= 0 ? "A" : "") + (h.indexOf("x-b: b") >= 0 ? "B" : ""));
    \\  } catch (e) { r.push("h:err"); }
    \\  window.__xaNet = r.join(",");
    \\  document.title = "xa-net:" + window.__xaNet;
    \\})();
    \\</script></body></html>
;

const xa_manifest_a =
    \\{"manifest_version":2,"name":"sketerm xa A","version":"1",
    \\ "permissions":["webRequest","webRequestBlocking","webNavigation","tabs","<all_urls>"],
    \\ "commands":{"do-thing":{"description":"Do the thing"}},
    \\ "background":{"scripts":["bg.js"],"persistent":true},
    \\ "content_scripts":[{"matches":["<all_urls>"],"js":["content.js"],"run_at":"document_idle"}]}
;

const xa_manifest_b =
    \\{"manifest_version":2,"name":"sketerm xa B","version":"1",
    \\ "permissions":["webRequest","webRequestBlocking","<all_urls>"],
    \\ "background":{"scripts":["bg.js"],"persistent":true}}
;

/// Extension A: redirects r1 and r2, adds X-A, and records every
/// notification the helper delivers, then answers the content script's
/// "report" with what it saw and with the answers of the APIs that used
/// to be stubs.
const xa_bg_a =
    \\var seen = { rs: 0, done: 0, nav: "", sent: 0 };
    \\var U = { urls: ["<all_urls>"] };
    \\browser.webRequest.onBeforeRequest.addListener(function (d) {
    \\  if (d.url.indexOf("/x/r1") >= 0) return { redirectUrl: d.url.replace("/x/r1", "/x/rdst") };
    \\  if (d.url.indexOf("/x/r2") >= 0) return { redirectUrl: d.url.replace("/x/r2", "/x/rdst2") };
    \\  return {};
    \\}, U, ["blocking"]);
    \\browser.webRequest.onBeforeSendHeaders.addListener(function (d) {
    \\  if (d.url.indexOf("/x/h") < 0) return {};
    \\  var h = (d.requestHeaders || []).slice();
    \\  h.push({ name: "X-A", value: "a" });
    \\  return { requestHeaders: h };
    \\}, U, ["blocking", "requestHeaders"]);
    \\browser.webRequest.onSendHeaders.addListener(function (d) {
    \\  if (d.url.indexOf("/x/page") >= 0) seen.sent++;
    \\}, U);
    \\browser.webRequest.onResponseStarted.addListener(function (d) {
    \\  if (d.url.indexOf("/x/page") >= 0 && d.statusCode === 200 && d.type === "main_frame") seen.rs++;
    \\}, U);
    \\browser.webRequest.onCompleted.addListener(function (d) {
    \\  if (d.url.indexOf("/x/page") >= 0) seen.done++;
    \\}, U);
    \\browser.webNavigation.onCommitted.addListener(function (d) {
    \\  if (d.frameId === 0 && d.url.indexOf("/x/page") >= 0) { seen.nav += "c"; seen.navTab = d.tabId; }
    \\});
    \\browser.webNavigation.onCompleted.addListener(function (d) {
    \\  if (d.frameId === 0 && d.url.indexOf("/x/page") >= 0) seen.nav += "d";
    \\});
    \\function settle(p) {
    \\  return p.then(function (v) { return { ok: true, v: v }; }, function (e) { return { ok: false, e: String(e && e.message || e) }; });
    \\}
    \\browser.runtime.onMessage.addListener(function (m, sender) {
    \\  if (m !== "report") return;
    \\  var tab = sender.tab ? sender.tab.id : -1;
    \\  var menuErr = new Promise(function (res) {
    \\    browser.menus.create({ id: "x", title: "x", contexts: ["page"] }, function () {
    \\      res(browser.runtime.lastError ? "err" : "ok");
    \\    });
    \\  });
    \\  return Promise.all([
    \\    settle(browser.permissions.getAll()),
    \\    settle(browser.permissions.contains({ permissions: ["cookies"] })),
    \\    settle(browser.permissions.request({ permissions: ["cookies"] })),
    \\    settle(browser.commands.getAll()),
    \\    settle(browser.windows.getAll({ populate: true })),
    \\    settle(browser.tabs.executeScript(tab, { code: "document.title.indexOf('xa-net:') === 0" })),
    \\    settle(browser.tabs.insertCSS(tab, { code: "body{outline:3px solid rgb(1, 2, 3)}" })),
    \\    settle(browser.tabs.getZoom(tab)),
    \\    menuErr,
    \\    settle(browser.webNavigation.getAllFrames({ tabId: tab })),
    \\    settle(browser.tabs.setZoom(tab, 2))
    \\  ]).then(function (a) {
    \\    return settle(browser.tabs.executeScript(tab, { code: "getComputedStyle(document.body).outlineColor" })).then(function (css) {
    \\      var out = [];
    \\      out.push("rs" + seen.rs, "done" + (seen.done > 0 ? 1 : 0), "sent" + (seen.sent > 0 ? 1 : 0), "nav:" + seen.nav, "navtab:" + (seen.navTab === tab ? "ok" : seen.navTab));
    \\      out.push("perm:" + (a[0].ok && a[0].v.permissions.indexOf("webNavigation") >= 0 ? 1 : 0));
    \\      out.push("has-cookies:" + (a[1].ok ? a[1].v : "x"));
    \\      out.push("request:" + (a[2].ok ? "resolved" : "rejected"));
    \\      out.push("cmd:" + (a[3].ok && a[3].v[0] ? a[3].v[0].name + "/" + JSON.stringify(a[3].v[0].shortcut) : "x"));
    \\      out.push("win:" + (a[4].ok ? a[4].v.length + "/" + a[4].v[0].tabs.length : "x"));
    \\      out.push("exec:" + (a[5].ok ? JSON.stringify(a[5].v) : a[5].e));
    \\      out.push("css:" + (css.ok ? css.v[0] : css.e));
    \\      out.push("zoom:" + (a[7].ok ? a[7].v : "x"));
    \\      out.push("menu:" + a[8]);
    \\      out.push("frames:" + (a[9].ok ? a[9].v.length + "/" + a[9].v[0].frameId : a[9].e));
    \\      out.push("setzoom:" + (a[10].ok ? "resolved" : "rejected"));
    \\      return out.join(",");
    \\    });
    \\  });
    \\});
;

const xa_content_a =
    \\(function tick() {
    \\  if (document.title.indexOf("xa-net:") !== 0) { setTimeout(tick, 100); return; }
    \\  var net = document.title.slice(7);
    \\  // Let the load's completion notifications land first.
    \\  setTimeout(function ask() {
    \\    browser.runtime.sendMessage("report").then(function (rep) {
    \\      if (!rep) { setTimeout(ask, 200); return; }
    \\      document.title = "xa:" + net + "|" + rep;
    \\    }, function () { setTimeout(ask, 200); });
    \\  }, 500);
    \\})();
;

/// Extension B: cancels r1 (which A redirects) and adds X-B.
const xa_bg_b =
    \\var U = { urls: ["<all_urls>"] };
    \\browser.webRequest.onBeforeRequest.addListener(function (d) {
    \\  if (d.url.indexOf("/x/r1") >= 0) return { cancel: true };
    \\  return {};
    \\}, U, ["blocking"]);
    \\browser.webRequest.onBeforeSendHeaders.addListener(function (d) {
    \\  if (d.url.indexOf("/x/h") < 0) return {};
    \\  var h = (d.requestHeaders || []).slice();
    \\  h.push({ name: "X-B", value: "b" });
    \\  return { requestHeaders: h };
    \\}, U, ["blocking", "requestHeaders"]);
;

fn runExtApiStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/xadata", .{dir}, 0) catch fail("stage 43 data path");
    mkdirZ(data_dir);
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/xacache", .{dir}, 0) catch fail("stage 43 cache path");
    mkdirZ(cache_dir);
    var a_buf: [4096]u8 = undefined;
    const a_dir = std.fmt.bufPrint(&a_buf, "{s}/xafixa", .{dir}) catch fail("stage 43 ext path");
    mkdirZ(a_dir);
    if (!writeFile(a_dir, "manifest.json", xa_manifest_a) or !writeFile(a_dir, "bg.js", xa_bg_a) or
        !writeFile(a_dir, "content.js", xa_content_a)) fail("stage 43: could not write extension A");
    var b_buf: [4096]u8 = undefined;
    const b_dir = std.fmt.bufPrint(&b_buf, "{s}/xafixb", .{dir}) catch fail("stage 43 ext path");
    mkdirZ(b_dir);
    if (!writeFile(b_dir, "manifest.json", xa_manifest_b) or !writeFile(b_dir, "bg.js", xa_bg_b))
        fail("stage 43: could not write extension B");

    var srv = XaServer{};
    if (!srv.start()) fail("stage 43: loopback HTTP server would not start");
    defer srv.deinit();
    var url_buf: [96]u8 = undefined;
    const page = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x/page", .{srv.lis.port}) catch fail("url");

    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/xa.sock", .{dir}, 0) catch fail("stage 43 sock");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (!cl.acks(.webext)) fail("stage 43: hello_ack lacks the webext capability");
    if (!cl.acks(.webext_events)) fail("stage 43: hello_ack lacks the webext-events capability");
    inline for (.{ .{ "xafixturea", "a" }, .{ "xafixtureb", "b" } }) |ext| {
        cl.we_ok = 0xff;
        cl.send(proto.WebextSet{ .id = ext[0], .dir = if (std.mem.eql(u8, ext[1], "a")) a_dir else b_dir, .enabled = 1 });
        const d = nowMs() + 5_000;
        while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
        if (cl.we_ok != 1) {
            std.debug.print("stage 43: extension {s} load error \"{s}\"\n", .{ ext[0], cl.we_err[0..cl.we_err_len] });
            fail("stage 43: a fixture extension failed to load");
        }
    }
    // Both background pages register their listeners before the page.
    {
        const d = nowMs() + 2500;
        while (nowMs() < d) cl.pump(50);
    }
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 43: no frame_buffer for the page view");
    cl.sendTabs(&.{.{ .id = 1, .view = view_id, .active = true, .url = page, .title = "xa" }});
    cl.resetTitle();
    cl.send(proto.Navigate{ .view = view_id, .url = page });
    if (!cl.waitTitle("xa:", 30_000)) {
        std.debug.print("stage 43: title was \"{s}\"\n", .{cl.titleSlice()});
        fail("stage 43: the page never reported its results");
    }
    const res = cl.titleSlice();
    std.debug.print("stage 43: {s}\n", .{res});
    const want = [_][]const u8{
        // The cancel (B) beat the redirect (A); the lone redirect landed;
        // both extensions' headers arrived.
        "r1:blocked",        "r2:RDST2",         "h:AB",
        // Notifications and webNavigation fired.
        "rs1",               "done1",            "sent1",
        "nav:cd",            "navtab:ok",
        // The former stubs answer for real, or reject by name.
               "perm:1",
        "has-cookies:false", "request:rejected", "cmd:do-thing/\"\"",
        "win:1/1",           "exec:[true]",      "css:rgb(1, 2, 3)",
        "zoom:1",            "menu:err",         "frames:1/0",
        "setzoom:rejected",
    };
    for (want) |w| {
        if (std.mem.indexOf(u8, res, w) == null) {
            std.debug.print("stage 43: missing \"{s}\" in \"{s}\"\n", .{ w, res });
            fail("stage 43: an extension API answer was wrong");
        }
    }
    if (srv.r1_hits.load(.acquire) != 0 or srv.rdst_hits.load(.acquire) != 0)
        fail("stage 43: the cancelled request (or its redirect target) reached the network");
    pass("stage 43a every extension is consulted: cancel beats redirect, a lone redirect lands, both extensions' headers arrive");
    pass("stage 43b onSendHeaders/onResponseStarted/onCompleted and webNavigation fire; permissions, commands, windows, executeScript, insertCSS, getZoom, getAllFrames answer; menus.create and setZoom fail loudly");

    cl.send(proto.WebextRemove{ .id = "xafixturea" });
    cl.send(proto.WebextRemove{ .id = "xafixtureb" });
    cl.send(proto.ViewDestroy{ .view = view_id });
    {
        const d = nowMs() + 2500;
        while (nowMs() < d) cl.pump(50);
    }
    cl.deinit();
    reapHelperTimeout(pid, "stage 43 helper", 30_000);
}

// ---------------------------------------------------------------------
// Stage 44: userscripts get a real GM_* API, CSP-safe
// ---------------------------------------------------------------------

const GmServer = struct {
    lis: tcpserver.Listener = .{ .backlog = 64, .poll_ms = 100 },

    fn start(self: *GmServer) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        _ = ctx;
        var req: [8192]u8 = undefined;
        var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(@ptrCast(&pfd), 1, 3000) <= 0) return false;
        const n = c.read(afd, &req, req.len);
        if (n <= 0) return false;
        const raw = req[0..@intCast(n)];
        if (std.mem.indexOf(u8, raw, "GET /g/data") != null) {
            tcpserver.respondOk(afd, "text/plain", "GDATA", "X-G: 1\r\n");
        } else {
            // The strictest script CSP there is: no page script, no
            // eval. Only an injection that never evals can run here.
            tcpserver.respondOk(afd, "text/html",
                \\<!doctype html><html><head><title>gm-start</title></head><body><p>gm</p></body></html>
            , "Content-Security-Policy: script-src 'none'\r\n");
        }
        return false;
    }

    fn deinit(self: *GmServer) void {
        self.lis.deinit();
    }
};

const gm_script =
    \\// ==UserScript==
    \\// @name        gm-test
    \\// @namespace   sketerm.smoke
    \\// @match       http://127.0.0.1/*
    \\// @grant       GM_getValue
    \\// @grant       GM_setValue
    \\// @grant       GM_listValues
    \\// @grant       GM_addStyle
    \\// @grant       GM_xmlhttpRequest
    \\// @run-at      document-end
    \\// ==/UserScript==
    \\var n = (GM_getValue("runs", 0) || 0) + 1;
    \\GM_setValue("runs", n);
    \\GM_addStyle("body{background-color:rgb(4, 5, 6) !important}");
    \\var out = ["runs=" + n, "info=" + GM_info.script.name, "list=" + GM_listValues().join("+"),
    \\  "del=" + (typeof GM_deleteValue), "bg=" + getComputedStyle(document.body).backgroundColor];
    \\GM_xmlhttpRequest({ url: "/g/data", onload: function (r) {
    \\  out.push("xhr=" + r.status + ":" + r.responseText + ":" + (r.responseHeaders.toLowerCase().indexOf("x-g: 1") >= 0));
    \\  GM_xmlhttpRequest({ url: "http://denied.invalid/x",
    \\    onload: function () { out.push("deny=LOADED"); document.title = "gm:" + out.join(","); },
    \\    onerror: function (r2) { out.push("deny=" + (String(r2.error).indexOf("@connect") >= 0)); document.title = "gm:" + out.join(","); } });
    \\}, onerror: function (r) { out.push("xhr=ERR:" + r.error); document.title = "gm:" + out.join(","); } });
;

fn runGmStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/gmdata", .{dir}, 0) catch fail("stage 44 data path");
    mkdirZ(data_dir);
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/gmcache", .{dir}, 0) catch fail("stage 44 cache path");
    mkdirZ(cache_dir);
    var srv = GmServer{};
    if (!srv.start()) fail("stage 44: loopback HTTP server would not start");
    defer srv.deinit();
    var url_buf: [96]u8 = undefined;
    const page = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/g/page", .{srv.lis.port}) catch fail("url");

    // Two helper runs over one data dir: values survive a reload in one
    // helper AND a helper restart.
    var runs: u32 = 0;
    for ([_][]const u8{ "gm1.sock", "gm2.sock" }) |sock_name| {
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/{s}", .{ dir, sock_name }, 0) catch fail("stage 44 sock");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        if (!cl.acks(.userscripts_gm)) fail("stage 44: hello_ack lacks the userscripts-gm capability");
        const scripts = [_]proto.UsScript{.{ .id = 7, .source = .{ .s = gm_script } }};
        cl.send(proto.UsScriptSet{ .scripts = &scripts });
        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage 44: no frame_buffer for the page view");
        const loads: u32 = if (runs == 0) 2 else 1;
        var i: u32 = 0;
        while (i < loads) : (i += 1) {
            runs += 1;
            cl.resetTitle();
            cl.send(proto.Navigate{ .view = view_id, .url = page });
            if (!cl.waitTitle("gm:", 20_000)) {
                std.debug.print("stage 44: title was \"{s}\"\n", .{cl.titleSlice()});
                fail("stage 44: the userscript never reported (did it run under script-src 'none'?)");
            }
            const res = cl.titleSlice();
            std.debug.print("stage 44: {s}\n", .{res});
            var want_buf: [32]u8 = undefined;
            const want_runs = std.fmt.bufPrint(&want_buf, "runs={d},", .{runs}) catch fail("fmt");
            const wants = [_][]const u8{
                want_runs,         "info=gm-test",       "list=runs", "del=undefined",
                "bg=rgb(4, 5, 6)", "xhr=200:GDATA:true", "deny=true",
            };
            for (wants) |w| {
                if (std.mem.indexOf(u8, res, w) == null) {
                    std.debug.print("stage 44: missing \"{s}\" in \"{s}\"\n", .{ w, res });
                    fail("stage 44: a GM_* answer was wrong");
                }
            }
            // Let the coalesced value write land before the next load
            // (and, for the last load, before the helper goes away).
            const d = nowMs() + 800;
            while (nowMs() < d) cl.pump(50);
        }
        cl.send(proto.ViewDestroy{ .view = view_id });
        {
            const d = nowMs() + 1500;
            while (nowMs() < d) cl.pump(50);
        }
        cl.deinit();
        reapHelperTimeout(pid, "stage 44 helper", 30_000);
    }
    pass("stage 44 userscripts: GM values persist across reload and helper restart, GM_addStyle/GM_info/@grant gate, GM_xmlhttpRequest with @connect enforced, all under script-src 'none'");
}

/// Stage 28: the WebExtensions foundation, end to end against real CEF.
/// Run 1 proves content-script injection at document_end (a DOM mutation
/// and a title change) and runtime.sendMessage to the background with a
/// reply; run 2 (a fresh helper, same XDG_DATA_HOME) proves
/// storage.local persisted across the restart.
fn runWebextStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    // Isolated data dir for storage.json, and the unpacked extension.
    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/wedata", .{dir}, 0) catch fail("webext data path");
    mkdirZ(data_dir);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/wecache", .{dir}, 0) catch fail("webext cache path");
    mkdirZ(cache_dir);
    var ext_buf: [4096]u8 = undefined;
    const ext_dir = std.fmt.bufPrint(&ext_buf, "{s}/wefix", .{dir}) catch fail("webext ext path");
    if (!writeFixture(ext_dir)) fail("stage 33 webext: could not write the fixture extension");
    var reject_buf: [4096]u8 = undefined;
    const reject_dir = std.fmt.bufPrintSentinel(&reject_buf, "{s}/we-reject", .{dir}, 0) catch fail("webext reject path");
    mkdirZ(reject_dir);
    if (!writeFile(reject_dir, "manifest.json", fx_manifest)) fail("stage 33 webext: could not write reject fixture");
    // The helper reads XDG_DATA_HOME for its per-extension storage; a
    // child inherits this, and both runs share it so storage persists.
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);

    var srv = HttpProbe{ .body = webext_page };
    if (!srv.start()) fail("stage 33 webext: loopback HTTP server would not start");
    defer srv.shutdown();
    var page_buf: [96]u8 = undefined;
    const page_url = std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/p", .{srv.lis.port}) catch fail("webext url");

    const ext_id = "smokefixture01";

    // ── Run 1: injection + messaging ──────────────────────────────
    {
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/we1.sock", .{dir}, 0) catch fail("webext sock");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        if (!cl.acks(.webext)) fail("stage 33 webext: hello_ack lacks the webext capability");
        if (!cl.acks(.webext_transaction)) fail("stage 33 webext: hello_ack lacks the webext transaction capability");

        cl.send(proto.WebextSet{ .id = ext_id, .dir = ext_dir, .enabled = 1 });
        {
            const d = nowMs() + 5_000;
            while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
        }
        if (cl.we_ok != 1) fail("stage 33 webext: extension failed to load (ok=0)");
        if (cl.we_enabled != 1) fail("stage 33 webext: extension not reported enabled");
        if (!std.mem.eql(u8, cl.we_name[0..cl.we_name_len], "sketerm smoke fixture")) {
            fail("stage 33 webext: manifest name not reported");
        }

        // The candidate has a valid matching manifest but none of its
        // declared assets. The helper must reject it before quiescing the
        // currently running extension.
        const prepare_before = cl.we_prepare_seq;
        cl.send(proto.WebextInstallPrepare{
            .req = 901,
            .id = ext_id,
            .dir = reject_dir,
            .version = "1.0",
        });
        {
            const d = nowMs() + 5_000;
            while (cl.we_prepare_seq == prepare_before and nowMs() < d) cl.pump(100);
        }
        if (cl.we_prepare_seq == prepare_before or cl.we_prepare_req != 901 or
            cl.we_prepare_ok != 0 or cl.we_prepare_err_len == 0)
            fail("stage 33 webext: invalid staged upgrade was not refused");
        cl.we_ok = 0xff;
        cl.send(proto.WebextListReq{});
        {
            const d = nowMs() + 5_000;
            while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
        }
        if (cl.we_ok != 1 or cl.we_enabled != 1)
            fail("stage 33 webext: helper refusal disturbed the working extension");
        pass("stage 33c transactional helper refusal preserves the working extension");

        // A head start for the background page, NOT the guarantee: the
        // fixture's content script retries its sendMessage until the
        // background answers, because "the listener exists by now" is a
        // wall-clock bet that loses on a loaded machine (observed as
        // `reply:null:hello` — i18n and storage fine, reply missing).
        {
            const d = nowMs() + 1500;
            while (nowMs() < d) cl.pump(50);
        }

        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage 33 webext: no frame_buffer for the page view");
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_url });
        // "reply:42:hello" proves: content script injected (it set the
        // title), it reached the background over runtime.sendMessage, the
        // background replied {n:42}, AND browser.i18n.getMessage worked.
        if (!cl.waitTitle("reply:42:hello", 25_000)) {
            std.debug.print("stage 33: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 33 webext: content script did not report the background reply");
        }
        pass("stage 33 webext run 1 (content script injected, background messaged, i18n)");

        // Tear the extension down first so its hidden background browser
        // is closed during the normal loop, not left for cef_shutdown.
        cl.send(proto.WebextRemove{ .id = ext_id });
        cl.send(proto.ViewDestroy{ .view = view_id });
        {
            const d = nowMs() + 2500;
            while (nowMs() < d) cl.pump(50);
        }
        cl.deinit(); // close the socket so the helper disconnects and exits
        reapHelperTimeout(pid, "stage 33 webext run 1", 30_000);
    }

    // ── Run 2: storage.local persisted across the restart ─────────
    {
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/we2.sock", .{dir}, 0) catch fail("webext sock2");
        const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
        {
            const d = nowMs() + 15_000;
            while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
        }
        cl.send(proto.WebextSet{ .id = ext_id, .dir = ext_dir, .enabled = 1 });
        {
            const d = nowMs() + 5_000;
            while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
        }
        if (cl.we_ok != 1) fail("stage 33 webext: extension failed to load on restart");

        cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
        if (!cl.waitBufferAfter(0, 20_000)) fail("stage 33 webext: no frame_buffer on restart");
        cl.resetTitle();
        cl.send(proto.Navigate{ .view = view_id, .url = page_url });
        // "stored:v1" proves the value the FIRST helper wrote to
        // storage.local survived to this SECOND helper process.
        if (!cl.waitTitle("stored:v1:rotated", 25_000)) {
            std.debug.print("stage 33: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 33 webext: storage did not persist or the helper reused an extension capability");
        }
        pass("stage 33 webext run 2 (storage.local persisted and capability rotated across helper restart)");

        cl.send(proto.WebextRemove{ .id = ext_id });
        cl.send(proto.ViewDestroy{ .view = view_id });
        {
            const d = nowMs() + 2500;
            while (nowMs() < d) cl.pump(50);
        }
        cl.deinit(); // close the socket so the helper disconnects and exits
        reapHelperTimeout(pid, "stage 33 webext run 2", 30_000);
    }
}

// ---------------------------------------------------------------------
// Stage 40: browser-action toolbar activations and extension popups
// ---------------------------------------------------------------------

const action_manifest =
    \\{"manifest_version":2,"name":"sketerm action fixture","version":"1",
    \\ "browser_specific_settings":{"gecko":{"id":"action@sketerm.test"}},
    \\ "permissions":["tabs"],
    \\ "background":{"scripts":["bg.js"],"persistent":true},
    \\ "content_scripts":[{"matches":["http://127.0.0.1/*"],"js":["probe.js"]}],
    \\ "browser_action":{"default_title":"Action Default","default_popup":"popup.html"}}
;

const action_bg =
    \\async function securityChecks() {
    \\  var helperRejected = false, unsupportedRejected = false, impersonationRejected = false;
    \\  try { await browser.tabs.get(4294967295); } catch (e) { helperRejected = String(e).includes("no such tab"); }
    \\  try { await browser.windows.create({}); } catch (e) { unsupportedRejected = String(e).includes("windows.create is not supported"); }
    \\  try {
    \\    var source = await (await fetch(browser.runtime.getURL("__sketerm-extapi.js"))).text();
    \\    var cap = source.match(/,cap:"([0-9a-f]{32})"/);
    \\    var boot = source.match(/CustomEvent\("([a-z-]+)"/);
    \\    if (!cap || !boot) throw new Error("bootstrap parse");
    \\    var reachable = Object.getOwnPropertyNames(window).filter(function (n) { return /^[0-9a-f]{32}$/.test(n); });
    \\    // The boot listener runs a forged inject's scripts synchronously,
    \\    // so "ran" would be visible right after dispatchEvent returns.
    \\    window.__sketermImpersonation = "pending";
    \\    var attack = "window.__sketermImpersonation='ran';browser.storage.local.set({stolen:true})";
    \\    dispatchEvent(new CustomEvent(boot[1], {detail: JSON.stringify({op:"ext-inject",priv:true,ext:"click@sketerm.test",cap:cap[1],base:browser.runtime.getURL(""),manifest:{},scripts:[attack],css:[]})}));
    \\    impersonationRejected = reachable.length === 0 && window.__sketermImpersonation === "pending";
    \\  } catch (e) {}
    \\  browser.browserAction.setTitle({title:helperRejected && unsupportedRejected && impersonationRejected ? "Security Checks Passed" : "Security Checks Failed"});
    \\}
    \\if (typeof browser.pageAction !== "undefined" || typeof browser.action !== "undefined") throw new Error("wrong browser action namespace");
    \\browser.browserAction.setBadgeText({ text: "界界界界界界界界界界界界" });
    \\browser.browserAction.setBadgeTextColor({ color: [1,2,3,255] });
    \\browser.browserAction.setBadgeBackgroundColor({ color: "#aabbccdd" });
    \\var openPopupChecks = 0;
    \\browser.tabs.onActivated.addListener(function () {
    \\  if (openPopupChecks++ >= 2) return;
    \\  browser.browserAction.openPopup().then(function(){
    \\    browser.browserAction.setBadgeText({text:"OPEN"});
    \\    browser.browserAction.setTitle({title:"Security Checks Passed"});
    \\  },function(){
    \\    browser.browserAction.setBadgeText({text:"DENY"});
    \\    browser.browserAction.setTitle({title:"Popup Denied: "+String(arguments[0])});
    \\  });
    \\});
    \\browser.browserAction.onClicked.addListener(function (tab) {
    \\  browser.browserAction.setBadgeText({ tabId: tab.id, text: "C" });
    \\});
    \\securityChecks();
;

const action_probe =
    \\window.__sketermCapProbe = window.__sketermCapProbe || {apis:[],runs:0};
    \\window.__sketermCapProbe.apis.push(browser);
    \\window.__sketermCapProbe.current = browser;
    \\window.__sketermCapProbe.runs++;
;

const action_popup =
    \\<!doctype html><html><head><title>action popup</title></head><body>
    \\<script>
    \\document.body.textContent = "popup:" + browser.runtime.getManifest().name;
    \\if (location.search === "?open") browser.browserAction.openPopup();
    \\</script></body></html>
;

const hostile_origin_page =
    \\<!doctype html><title>origin probe</title>
    \\<script src="sketerm-extension://__ORIGIN_HOST__/__sketerm-extapi.js"></script>
    \\<script>document.title = [typeof browser, typeof(globalThis.chrome&&chrome.runtime), typeof(globalThis.chrome&&chrome.browserAction)].join(":")</script>
;

const no_popup_manifest =
    \\{"manifest_version":2,"name":"sketerm click fixture","version":"1",
    \\ "browser_specific_settings":{"gecko":{"id":"click@sketerm.test"}},
    \\ "background":{"scripts":["bg.js"],"persistent":true},
    \\ "browser_action":{"default_title":"Click Action"}}
;

const no_popup_bg =
    \\browser.browserAction.onClicked.addListener(function (tab) {
    \\  browser.browserAction.setBadgeText({ tabId: tab.id, text: "K" });
    \\});
;

const missing_popup_manifest =
    \\{"manifest_version":2,"name":"sketerm missing popup fixture","version":"1",
    \\ "browser_specific_settings":{"gecko":{"id":"missing@sketerm.test"}},
    \\ "browser_action":{"default_title":"Missing Popup","default_popup":"gone.html"}}
;

const page_action_manifest =
    \\{"manifest_version":2,"name":"sketerm page action fixture","version":"1",
    \\ "browser_specific_settings":{"gecko":{"id":"page@sketerm.test"}},
    \\ "background":{"scripts":["bg.js"],"persistent":true},
    \\ "page_action":{"default_title":"Page Only"}}
;

const page_action_bg =
    \\if (typeof browser.browserAction !== "undefined" || typeof browser.action !== "undefined" ||
    \\    typeof browser.pageAction.setBadgeText !== "undefined" || typeof browser.pageAction.enable !== "undefined") {
    \\  throw new Error("wrong page action namespace");
    \\}
    \\browser.tabs.query({active:true}).then(function(tabs){
    \\  if (tabs[0]) return browser.pageAction.show(tabs[0].id);
    \\});
    \\browser.pageAction.onClicked.addListener(function(tab){
    \\  browser.pageAction.setTitle({tabId:tab.id,title:"Page Clicked"});
    \\});
;

fn writeActionFixture(dir: []const u8, manifest_json: []const u8, background: []const u8, popup: ?[]const u8) bool {
    mkdirZ(dir);
    return writeFile(dir, "manifest.json", manifest_json) and
        (background.len == 0 or writeFile(dir, "bg.js", background)) and
        writeFile(dir, "probe.js", action_probe) and
        (popup == null or writeFile(dir, "popup.html", popup.?));
}

fn actionListHas(cl: *Client, id: []const u8, title: []const u8, popup: bool, badge: []const u8) bool {
    const json = cl.action_json[0..cl.action_json_len];
    var parsed = std.json.parseFromSlice(std.json.Value, cl.gpa, json, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .array) return false;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const got_id = o.get("id") orelse continue;
        if (got_id != .string or !std.mem.eql(u8, got_id.string, id)) continue;
        const got_title = o.get("title") orelse return false;
        const got_popup = o.get("popup") orelse return false;
        const got_badge = o.get("badge") orelse return false;
        return got_title == .string and std.mem.eql(u8, got_title.string, title) and
            got_popup == .bool and got_popup.bool == popup and
            got_badge == .string and std.mem.eql(u8, got_badge.string, badge);
    }
    return false;
}

fn actionColorsAre(cl: *Client, id: []const u8, fg: []const u8, bg: []const u8) bool {
    const json = cl.action_json[0..cl.action_json_len];
    const at = std.mem.indexOf(u8, json, id) orelse return false;
    const end = std.mem.indexOfScalarPos(u8, json, at, '}') orelse json.len;
    return std.mem.indexOf(u8, json[at..end], fg) != null and std.mem.indexOf(u8, json[at..end], bg) != null;
}

fn waitActionColors(cl: *Client, id: []const u8, fg: []const u8, bg: []const u8, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (actionColorsAre(cl, id, fg, bg)) return true;
        if (nowMs() > deadline) return false;
        cl.pump(50);
    }
}

fn waitAction(cl: *Client, id: []const u8, title: []const u8, popup: bool, badge: []const u8, timeout_ms: i64) bool {
    return waitActionView(cl, view_id, id, title, popup, badge, timeout_ms);
}

fn waitActionView(cl: *Client, view: u32, id: []const u8, title: []const u8, popup: bool, badge: []const u8, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (cl.action_view == view and actionListHas(cl, id, title, popup, badge)) return true;
        if (nowMs() > deadline) return false;
        cl.pump(50);
    }
}

fn waitExtPopupState(cl: *Client, popup_view: u32, state: u8, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (cl.ext_popup_view == popup_view and cl.ext_popup_state == state) return true;
        if (nowMs() > deadline) return false;
        cl.pump(50);
    }
}

fn waitCapRuns(cl: *Client, runs: u32, timeout_ms: i64) bool {
    var code_buf: [192]u8 = undefined;
    const code = std.fmt.bufPrint(&code_buf, "!!window.__sketermCapProbe&&window.__sketermCapProbe.runs>={d}", .{runs}) catch return false;
    const deadline = nowMs() + timeout_ms;
    while (nowMs() < deadline) {
        const result = cl.evalWaitView(view_id, code, false, 5000);
        if (std.mem.indexOf(u8, result, "\"value\":true") != null) return true;
        cl.pump(50);
    }
    return false;
}

fn staleApiRejects(cl: *Client, api_index: u32, timeout_ms: i64) bool {
    var code_buf: [512]u8 = undefined;
    const code = std.fmt.bufPrint(&code_buf, "(async()=>{{try{{await window.__sketermCapProbe.apis[{d}].storage.local.get(null);return 'STALE_RESOLVED'}}catch(e){{return 'STALE_REJECTED:'+String(e)}}}})()", .{api_index}) catch return false;
    const result = cl.evalWaitView(view_id, code, true, timeout_ms);
    return std.mem.indexOf(u8, result, "STALE_REJECTED:Error: extension context") != null;
}

fn runActionStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/acdata", .{dir}, 0) catch fail("stage 40 data path");
    mkdirZ(data_dir);
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/accache", .{dir}, 0) catch fail("stage 40 cache path");
    mkdirZ(cache_dir);

    var popup_dir_buf: [4096]u8 = undefined;
    var click_dir_buf: [4096]u8 = undefined;
    var missing_dir_buf: [4096]u8 = undefined;
    var page_action_dir_buf: [4096]u8 = undefined;
    const popup_dir = std.fmt.bufPrint(&popup_dir_buf, "{s}/acpopup", .{dir}) catch fail("stage 40 popup fixture path");
    const click_dir = std.fmt.bufPrint(&click_dir_buf, "{s}/acclick", .{dir}) catch fail("stage 40 click fixture path");
    const missing_dir = std.fmt.bufPrint(&missing_dir_buf, "{s}/acmissing", .{dir}) catch fail("stage 40 missing fixture path");
    const page_action_dir = std.fmt.bufPrint(&page_action_dir_buf, "{s}/acpage", .{dir}) catch fail("stage 40 page fixture path");
    if (!writeActionFixture(popup_dir, action_manifest, action_bg, action_popup)) fail("stage 40: could not write popup fixture");
    if (!writeActionFixture(click_dir, no_popup_manifest, no_popup_bg, action_popup)) fail("stage 40: could not write click fixture");
    if (!writeActionFixture(missing_dir, missing_popup_manifest, "", null)) fail("stage 40: could not write missing fixture");
    if (!writeActionFixture(page_action_dir, page_action_manifest, page_action_bg, action_popup)) fail("stage 40: could not write page action fixture");

    var host_buf: [16]u8 = undefined;
    const origin_host = extmanifest.originHost("action@sketerm.test", &host_buf);
    const hostile_page = std.mem.replaceOwned(u8, gpa, hostile_origin_page, "__ORIGIN_HOST__", origin_host) catch
        fail("stage 40: could not build hostile origin fixture");
    defer gpa.free(hostile_page);
    if (!writeFile(dir, "origin.html", hostile_page)) fail("stage 40: could not write hostile origin fixture");

    var srv = HttpProbe{ .body = "<!doctype html><title>action page</title><body>ordinary page</body>" };
    if (!srv.start()) fail("stage 40: loopback HTTP server would not start");
    defer srv.shutdown();
    var hostile_srv = HttpProbe{ .body = hostile_page };
    if (!hostile_srv.start()) fail("stage 40: hostile-origin HTTP server would not start");
    defer hostile_srv.shutdown();
    var page_buf: [96]u8 = undefined;
    const page_url = std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/p", .{srv.lis.port}) catch fail("stage 40 page url");

    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/ac.sock", .{dir}, 0) catch fail("stage 40 socket path");
    var resolver_buf: [128:0]u8 = undefined;
    const resolver = std.fmt.bufPrintSentinel(&resolver_buf, "--host-resolver-rules=MAP * 127.0.0.1", .{}, 0) catch fail("stage 40 resolver rule");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", resolver.ptr, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const deadline = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < deadline) cl.pump(100);
    }
    if (!cl.acks(.webext_action)) fail("stage 40: hello_ack lacks the webext-action capability");

    const bad_set_before = cl.we_seq;
    cl.send(proto.WebextSet{ .id = "../bad", .dir = popup_dir, .enabled = 1 });
    {
        const deadline = nowMs() + 5000;
        while (cl.we_seq == bad_set_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.we_seq == bad_set_before or cl.we_ok != 0 or
        std.mem.indexOf(u8, cl.we_err[0..cl.we_err_len], "invalid extension id") == null)
        fail("stage 40: malformed wire extension id was not rejected");
    const long_set_before = cl.we_seq;
    cl.send(proto.WebextSet{ .id = &@as([(extmanifest.MAX_ID_LEN + 1):0]u8, @splat('x')), .dir = popup_dir, .enabled = 1 });
    {
        const deadline = nowMs() + 5000;
        while (cl.we_seq == long_set_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.we_seq == long_set_before or cl.we_ok != 0 or
        std.mem.indexOf(u8, cl.we_err[0..cl.we_err_len], "invalid extension id") == null)
        fail("stage 40: overlong wire extension id was not rejected");

    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 40: no frame_buffer for the page view");
    cl.send(proto.Navigate{ .view = view_id, .url = page_url });
    cl.sendTabs(&.{.{ .id = 40, .view = view_id, .active = true, .url = page_url, .title = "action" }});

    const bad_popup_seq = cl.ext_popup_seq;
    const bad_popup_view = proto.WEBEXT_POPUP_VIEW_BASE + 30;
    cl.send(proto.WebextActionActivate{
        .view = view_id,
        .id = &@as([(extmanifest.MAX_ID_LEN + 1):0]u8, @splat('x')),
        .popup_view = bad_popup_view,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1000,
    });
    {
        const deadline = nowMs() + 5000;
        while (cl.ext_popup_seq == bad_popup_seq and nowMs() < deadline) cl.pump(50);
    }
    if (cl.ext_popup_seq == bad_popup_seq or cl.ext_popup_view != bad_popup_view or
        cl.ext_popup_state != proto.webext_popup_error or
        std.mem.indexOf(u8, cl.ext_popup_detail[0..cl.ext_popup_detail_len], "invalid extension id") == null)
        fail("stage 40: overlong wire action id was not rejected");
    pass("stage 40h malformed and overlong wire extension ids are rejected before registry or popup use");

    cl.send(proto.WebextSet{ .id = "action@sketerm.test", .dir = popup_dir, .enabled = 1 });
    cl.send(proto.WebextSet{ .id = "click@sketerm.test", .dir = click_dir, .enabled = 1 });
    cl.send(proto.WebextSet{ .id = "missing@sketerm.test", .dir = missing_dir, .enabled = 1 });
    cl.send(proto.WebextSet{ .id = "page@sketerm.test", .dir = page_action_dir, .enabled = 1 });
    if (!waitAction(&cl, "action@sketerm.test", "Security Checks Passed", true, "界界界界界界界界界界界界", 15_000))
        fail("stage 40: helper/local Promise rejection or two-extension impersonation check failed");
    if (!waitActionColors(&cl, "action@sketerm.test", "\"badgeTextColor\":[1,2,3,255]", "\"badgeBackgroundColor\":[170,187,204,221]", 10_000))
        fail("stage 40: badge colors were not published to the toolbar");
    if (!waitAction(&cl, "click@sketerm.test", "Click Action", false, "", 15_000))
        fail("stage 40: no-popup action was not reported for the active page");
    {
        const deadline = nowMs() + 1200;
        while (nowMs() < deadline) cl.pump(50);
    }
    if (!waitAction(&cl, "page@sketerm.test", "Page Only", false, "", 10_000))
        fail("stage 40: pageAction.show did not reveal the action for its tab");
    pass("stage 40i helper errors reject Promises, unsupported APIs reject locally, and one extension cannot impersonate another");

    cl.send(proto.WebextActionActivate{
        .view = view_id,
        .id = "page@sketerm.test",
        .popup_view = 0,
        .w = 0,
        .h = 0,
        .scale_x1000 = 1000,
    });
    if (!waitAction(&cl, "page@sketerm.test", "Page Clicked", false, "", 10_000))
        fail("stage 40: no-popup activation did not fire pageAction.onClicked");

    if (!waitCapRuns(&cl, 1, 10_000)) fail("stage 40: content capability probe never initialized");
    var state_before = cl.we_seq;
    cl.send(proto.WebextSet{ .id = "action@sketerm.test", .dir = popup_dir, .enabled = 1 });
    {
        const deadline = nowMs() + 5000;
        while (cl.we_seq == state_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.we_seq == state_before) fail("stage 40: reinstall produced no extension state");
    if (!waitCapRuns(&cl, 2, 15_000) or !staleApiRejects(&cl, 0, 10_000))
        fail("stage 40: reinstall did not rotate and revoke the old extension capability");

    state_before = cl.we_seq;
    cl.send(proto.WebextSet{ .id = "action@sketerm.test", .dir = popup_dir, .enabled = 0 });
    {
        const deadline = nowMs() + 5000;
        while (cl.we_seq == state_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.we_seq == state_before or !staleApiRejects(&cl, 1, 10_000))
        fail("stage 40: disabling an extension did not revoke its capability");
    cl.send(proto.WebextSet{ .id = "action@sketerm.test", .dir = popup_dir, .enabled = 1 });
    if (!waitCapRuns(&cl, 3, 15_000)) fail("stage 40: re-enabling an extension did not mint a new capability");

    const reload_start = cl.evalWaitView(view_id, "window.__sketermCapProbe.apis[2].runtime.reload().catch(function(){});'reload-started'", false, 10_000);
    if (std.mem.indexOf(u8, reload_start, "reload-started") == null or !waitCapRuns(&cl, 4, 15_000) or
        !staleApiRejects(&cl, 2, 10_000))
        fail("stage 40: runtime.reload did not rotate and revoke the old extension capability");
    if (!waitAction(&cl, "action@sketerm.test", "Security Checks Passed", true, "界界界界界界界界界界界界", 15_000))
        fail("stage 40: reloaded action instance did not finish its security checks");
    pass("stage 40j reinstall, disable/enable and runtime.reload rotate capabilities and reject stale API objects");

    // A stale/background page cannot activate an action for the mirrored
    // tab, and a requested popup always receives a lifecycle answer.
    const rejected_view = proto.WEBEXT_POPUP_VIEW_BASE + 1;
    cl.send(proto.WebextActionActivate{
        .view = 99,
        .id = "action@sketerm.test",
        .popup_view = rejected_view,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1000,
    });
    if (!waitExtPopupState(&cl, rejected_view, proto.webext_popup_error, 10_000))
        fail("stage 40: rejected popup activation produced no lifecycle error");
    if (cl.ext_popup_fb_seq != 0) fail("stage 40: a stale/background view created a popup buffer");

    const popup_view = proto.WEBEXT_POPUP_VIEW_BASE + 2;
    cl.send(proto.WebextActionActivate{
        .view = view_id,
        .id = "action@sketerm.test",
        .popup_view = popup_view,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1000,
    });
    if (!waitExtPopupState(&cl, popup_view, proto.webext_popup_opened, 20_000))
        fail("stage 40: trusted toolbar activation did not open the declared popup");
    if (cl.ext_popup_detail_len == 0 or
        std.mem.indexOf(u8, cl.ext_popup_detail[0..cl.ext_popup_detail_len], "/popup.html") == null)
        fail("stage 40: popup lifecycle did not name its extension page");
    {
        const deadline = nowMs() + 20_000;
        while ((cl.ext_popup_fb_seq == 0 or cl.ext_popup_dmg_seq == 0) and nowMs() < deadline) cl.pump(50);
    }
    if (cl.ext_popup_fb_seq == 0 or cl.ext_popup_dmg_seq == 0)
        fail("stage 40: the real extension popup never painted");
    var manifest_ok = false;
    var manifest_last: []const u8 = "";
    const manifest_deadline = nowMs() + 15_000;
    while (!manifest_ok and nowMs() < manifest_deadline) {
        const manifest_result = cl.evalWaitView(
            popup_view,
            "typeof browser==='object' ? browser.runtime.getManifest().name : 'not-ready'",
            false,
            5000,
        );
        manifest_last = manifest_result;
        manifest_ok = std.mem.indexOf(u8, manifest_result, "\"value\":\"sketerm action fixture\"") != null;
        if (!manifest_ok) cl.pump(100);
    }
    if (!manifest_ok) {
        std.debug.print("stage 40: popup manifest eval returned {s}\n", .{manifest_last});
        fail("stage 40: popup extension origin did not receive runtime.getManifest");
    }
    pass("stage 40a trusted browser action opens a painted extension-origin popup with runtime APIs");

    cl.send(proto.ViewDestroy{ .view = popup_view });
    if (!waitExtPopupState(&cl, popup_view, proto.webext_popup_closed, 10_000))
        fail("stage 40: client popup close did not produce a lifecycle close");

    // Re-activate the mirrored tab so the BACKGROUND page's onActivated
    // listener calls openPopup. The helper must identify the active page
    // rather than trying to map the hidden background view to a tab.
    const open_before = cl.open_popup_seq;
    cl.sendTabs(&.{.{ .id = 40, .view = view_id, .active = false, .url = page_url, .title = "action" }});
    cl.sendTabs(&.{.{ .id = 40, .view = view_id, .active = true, .url = page_url, .title = "action" }});
    const open_deadline = nowMs() + 10_000;
    while (cl.open_popup_seq == open_before and nowMs() < open_deadline) cl.pump(50);
    if (cl.open_popup_seq == open_before or cl.open_popup_view != view_id or
        !std.mem.eql(u8, cl.open_popup_id[0..cl.open_popup_id_len], "action@sketerm.test"))
        fail("stage 40: background browserAction.openPopup produced no helper-to-GUI request");
    cl.send(proto.WebextOpenPopupResult{
        .view = cl.open_popup_view,
        .id = cl.open_popup_id[0..cl.open_popup_id_len],
        .req = cl.open_popup_req +% 1,
        .ok = 1,
        .detail = "wrong request",
    });
    {
        const deadline = nowMs() + 500;
        while (nowMs() < deadline) cl.pump(50);
    }
    if (actionListHas(&cl, "action@sketerm.test", "Security Checks Passed", true, "OPEN"))
        fail("stage 40: a mismatched popup acknowledgement settled openPopup");
    cl.send(proto.WebextOpenPopupResult{
        .view = cl.open_popup_view,
        .id = cl.open_popup_id[0..cl.open_popup_id_len],
        .req = cl.open_popup_req,
        .ok = 0,
        .detail = "native refusal 界",
    });
    if (!waitAction(&cl, "action@sketerm.test", "Popup Denied: Error: native refusal 界", true, "DENY", 10_000))
        fail("stage 40: openPopup did not reject after the GUI refusal acknowledgement");

    const open_again = cl.open_popup_seq;
    cl.sendTabs(&.{.{ .id = 40, .view = view_id, .active = false, .url = page_url, .title = "action" }});
    cl.sendTabs(&.{.{ .id = 40, .view = view_id, .active = true, .url = page_url, .title = "action" }});
    const open_again_deadline = nowMs() + 10_000;
    while (cl.open_popup_seq == open_again and nowMs() < open_again_deadline) cl.pump(50);
    if (cl.open_popup_seq == open_again) fail("stage 40: second openPopup request never reached the GUI");
    cl.send(proto.WebextOpenPopupResult{
        .view = cl.open_popup_view,
        .id = cl.open_popup_id[0..cl.open_popup_id_len],
        .req = cl.open_popup_req,
        .ok = 1,
        .detail = "",
    });
    if (!waitAction(&cl, "action@sketerm.test", "Security Checks Passed", true, "OPEN", 10_000))
        fail("stage 40: openPopup did not resolve after the GUI success acknowledgement");
    pass("stage 40g browserAction.openPopup remains pending until a correlated GUI acknowledgement resolves or rejects it");

    cl.send(proto.WebextActionActivate{
        .view = view_id,
        .id = "click@sketerm.test",
        .popup_view = 0,
        .w = 0,
        .h = 0,
        .scale_x1000 = 1000,
    });
    if (!waitAction(&cl, "click@sketerm.test", "Click Action", false, "K", 10_000))
        fail("stage 40: no-popup activation did not fire browserAction.onClicked");
    pass("stage 40b action without a popup fires onClicked for the active tab");

    const missing_view = proto.WEBEXT_POPUP_VIEW_BASE + 3;
    cl.send(proto.WebextActionActivate{
        .view = view_id,
        .id = "missing@sketerm.test",
        .popup_view = missing_view,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1000,
    });
    if (!waitExtPopupState(&cl, missing_view, proto.webext_popup_error, 10_000))
        fail("stage 40: missing popup asset produced no error lifecycle");
    if (std.mem.indexOf(u8, cl.ext_popup_detail[0..cl.ext_popup_detail_len], "not found") == null)
        fail("stage 40: missing popup error did not explain the missing asset");
    const missing_fb = cl.ext_popup_fb_seq;
    const missing_dmg = cl.ext_popup_dmg_seq;
    const quiet_deadline = nowMs() + 1000;
    while (nowMs() < quiet_deadline) cl.pump(50);
    if (cl.ext_popup_fb_seq != missing_fb or cl.ext_popup_dmg_seq != missing_dmg)
        fail("stage 40: missing popup created a helper view/frame");
    pass("stage 40c missing popup asset fails visibly without creating a view");

    var fetch_buf: [512]u8 = undefined;
    const fetch_probe = std.fmt.bufPrint(
        &fetch_buf,
        "(async()=>{{try{{let r=await fetch('sketerm-extension://{s}/__sketerm-extapi.js');return [r.status,await r.text()]}}catch(e){{return [0,String(e)]}}}})()",
        .{origin_host},
    ) catch fail("stage 40 fetch probe");
    const ordinary_fetch = cl.evalWaitView(view_id, fetch_probe, true, 10_000);
    if (std.mem.indexOf(u8, ordinary_fetch, "200") != null or
        std.mem.indexOf(u8, ordinary_fetch, "ext-inject") != null or
        std.mem.indexOf(u8, ordinary_fetch, "tok") != null)
        fail("stage 40: an ordinary page fetched the privileged extension bootstrap");
    const globals_probe = "[typeof browser,typeof(globalThis.chrome&&chrome.runtime),typeof(globalThis.chrome&&chrome.browserAction)]";
    const ordinary_globals = cl.evalWaitView(view_id, globals_probe, false, 10_000);
    if (std.mem.indexOf(u8, ordinary_globals, "\"value\":[\"undefined\",\"undefined\",\"undefined\"]") == null)
        fail("stage 40: an ordinary page received extension globals");

    const blank_view: u32 = 41;
    var load_before = cl.load_seq;
    cl.send(proto.ViewCreate{ .view = blank_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    {
        const deadline = nowMs() + 20_000;
        while (cl.load_seq == load_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.load_seq == load_before) fail("stage 40: about:blank view never loaded");
    const blank_fetch = cl.evalWaitView(blank_view, fetch_probe, true, 10_000);
    if (std.mem.indexOf(u8, blank_fetch, "200") != null or
        std.mem.indexOf(u8, blank_fetch, "ext-inject") != null or
        std.mem.indexOf(u8, blank_fetch, "tok") != null)
        fail("stage 40: about:blank fetched the privileged extension bootstrap");
    load_before = cl.load_seq;
    cl.send(proto.Navigate{ .view = blank_view, .url = "data:text/html,<title>data-probe</title>data" });
    {
        const deadline = nowMs() + 20_000;
        while (cl.load_seq == load_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.load_seq == load_before) fail("stage 40: data URL view never loaded");
    const data_fetch = cl.evalWaitView(blank_view, fetch_probe, true, 10_000);
    if (std.mem.indexOf(u8, data_fetch, "200") != null or
        std.mem.indexOf(u8, data_fetch, "ext-inject") != null or
        std.mem.indexOf(u8, data_fetch, "tok") != null)
        fail("stage 40: a data URL fetched the privileged extension bootstrap");
    const data_globals = cl.evalWaitView(blank_view, globals_probe, false, 10_000);
    if (std.mem.indexOf(u8, data_globals, "\"value\":[\"undefined\",\"undefined\",\"undefined\"]") == null)
        fail("stage 40: a data URL received extension globals");
    cl.send(proto.ViewDestroy{ .view = blank_view });

    // A direct same-host HTTP fixture proves the privileged check keys on
    // BOTH scheme and host. Loading the bootstrap as a classic script is
    // load-bearing: a fetch can be hidden by CORS even if the scheme
    // handler served the nonce-bearing body.
    var same_http_buf: [2048]u8 = undefined;
    const same_http = std.fmt.bufPrint(&same_http_buf, "http://{s}:{d}/p", .{ origin_host, hostile_srv.lis.port }) catch fail("stage 40 same-host HTTP URL");
    const scheme_view: u32 = 44;
    load_before = cl.load_seq;
    cl.send(proto.ViewCreateUrl{ .view = scheme_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0, .url = same_http });
    {
        const deadline = nowMs() + 20_000;
        while (cl.load_seq == load_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.load_seq == load_before) fail("stage 40: same-host HTTP fixture never loaded");
    const http_globals = cl.evalWaitView(scheme_view, globals_probe, false, 10_000);
    if (std.mem.indexOf(u8, http_globals, "\"value\":[\"undefined\",\"undefined\",\"undefined\"]") == null)
        fail("stage 40: http://same-extension-host received extension globals");
    cl.send(proto.ViewDestroy{ .view = scheme_view });

    // Repeat with HTTPS against the rig's self-signed loopback server.
    // The document uses the extension HOST itself; accepting its cert for
    // this request must not grant the extension origin's privileges.
    if (smoke_tls.start(dir)) |server| {
        defer server.stop();
        var same_https_buf: [256]u8 = undefined;
        const same_https = std.fmt.bufPrint(&same_https_buf, "https://{s}:{d}/origin.html", .{ origin_host, server.port }) catch
            fail("stage 40 same-host HTTPS URL");
        const https_view: u32 = 45;
        const cert_before = cl.cert_seq;
        load_before = cl.load_seq;
        cl.send(proto.ViewCreateUrl{ .view = https_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0, .url = same_https });
        const cert_deadline = nowMs() + 20_000;
        while (cl.cert_seq == cert_before and nowMs() < cert_deadline) cl.pump(50);
        if (cl.cert_seq == cert_before or cl.cert_view != https_view)
            fail("stage 40: same-host HTTPS fixture produced no certificate decision");
        cl.send(proto.CertDecision{ .view = https_view, .proceed = 1 });
        const load_deadline = nowMs() + 20_000;
        while (cl.load_seq == load_before and nowMs() < load_deadline) cl.pump(50);
        if (cl.load_seq == load_before) fail("stage 40: same-host HTTPS fixture never loaded");
        const https_globals = cl.evalWaitView(https_view, globals_probe, false, 10_000);
        if (std.mem.indexOf(u8, https_globals, "\"value\":[\"undefined\",\"undefined\",\"undefined\"]") == null) {
            std.debug.print("stage 40: same-host HTTPS globals were {s}\n", .{https_globals});
            fail("stage 40: https://same-extension-host received extension globals");
        }
        cl.send(proto.ViewDestroy{ .view = https_view });
    } else {
        fail("stage 40: no usable openssl s_server for the required same-host HTTPS origin proof");
    }

    var click_host_buf: [16]u8 = undefined;
    const click_host = extmanifest.originHost("click@sketerm.test", &click_host_buf);
    var foreign_url_buf: [128]u8 = undefined;
    const foreign_url = std.fmt.bufPrint(&foreign_url_buf, "sketerm-extension://{s}/popup.html", .{click_host}) catch
        fail("stage 40 foreign extension url");
    const foreign_view: u32 = 42;
    load_before = cl.load_seq;
    cl.send(proto.ViewCreateUrl{
        .view = foreign_view,
        .w = 320,
        .h = 240,
        .scale_x1000 = 1000,
        .context = 0,
        .url = foreign_url,
    });
    {
        const deadline = nowMs() + 20_000;
        while (cl.load_seq == load_before and nowMs() < deadline) cl.pump(50);
    }
    if (cl.load_seq == load_before) fail("stage 40: foreign extension page never loaded");
    const foreign_fetch = cl.evalWaitView(foreign_view, fetch_probe, true, 10_000);
    if (std.mem.indexOf(u8, foreign_fetch, "200") != null or
        std.mem.indexOf(u8, foreign_fetch, "ext-inject") != null or
        std.mem.indexOf(u8, foreign_fetch, "tok") != null)
        fail("stage 40: one extension fetched another extension's bootstrap");
    cl.send(proto.ViewDestroy{ .view = foreign_view });
    pass("stage 40d ordinary, blank, data, same-host HTTP/HTTPS and foreign-extension origins cannot read the privileged bootstrap");

    const owner_view: u32 = 43;
    cl.send(proto.ViewCreate{ .view = owner_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    cl.sendTabs(&.{
        .{ .id = 40, .view = view_id, .active = false, .url = page_url, .title = "action" },
        .{ .id = 43, .view = owner_view, .active = true, .url = page_url, .title = "owner" },
    });
    if (!waitActionView(&cl, owner_view, "action@sketerm.test", "Security Checks Passed", true, "OPEN", 10_000))
        fail("stage 40: action snapshot did not follow the active owner view");
    const owner_popup = proto.WEBEXT_POPUP_VIEW_BASE + 4;
    cl.send(proto.WebextActionActivate{
        .view = owner_view,
        .id = "action@sketerm.test",
        .popup_view = owner_popup,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1000,
    });
    if (!waitExtPopupState(&cl, owner_popup, proto.webext_popup_opened, 20_000))
        fail("stage 40: owner popup did not open");
    cl.send(proto.ViewDestroy{ .view = owner_view });
    if (!waitExtPopupState(&cl, owner_popup, proto.webext_popup_closed, 10_000))
        fail("stage 40: destroying the owner did not close its popup");
    pass("stage 40e destroying a page closes every popup it owns");

    cl.sendTabs(&.{.{ .id = 40, .view = view_id, .active = true, .url = page_url, .title = "action" }});
    if (!waitAction(&cl, "action@sketerm.test", "Security Checks Passed", true, "OPEN", 10_000))
        fail("stage 40: action snapshot did not return to the original page");

    const popup_view_2 = proto.WEBEXT_POPUP_VIEW_BASE + 5;
    cl.send(proto.WebextActionActivate{
        .view = view_id,
        .id = "action@sketerm.test",
        .popup_view = popup_view_2,
        .w = 360,
        .h = 420,
        .scale_x1000 = 1000,
    });
    if (!waitExtPopupState(&cl, popup_view_2, proto.webext_popup_opened, 20_000))
        fail("stage 40: second popup did not open before extension teardown");
    cl.send(proto.WebextRemove{ .id = "action@sketerm.test" });
    if (!waitExtPopupState(&cl, popup_view_2, proto.webext_popup_closed, 10_000))
        fail("stage 40: removing an extension did not close its popup");
    if (!staleApiRejects(&cl, 3, 10_000))
        fail("stage 40: removing an extension did not revoke its last capability");
    pass("stage 40f extension removal closes its live popup");

    cl.send(proto.WebextRemove{ .id = "click@sketerm.test" });
    cl.send(proto.WebextRemove{ .id = "missing@sketerm.test" });
    cl.send(proto.WebextRemove{ .id = "page@sketerm.test" });
    cl.send(proto.ViewDestroy{ .view = view_id });
    {
        const deadline = nowMs() + 2500;
        while (nowMs() < deadline) cl.pump(50);
    }
    cl.deinit();
    reapHelperTimeout(pid, "stage 40", 30_000);
}

// ─────────────────────────────────────────────────────────────────────
// Stage 35: real MV2 extensions
// ─────────────────────────────────────────────────────────────────────
//
// Stage 33's fixture proves our own code paths run. It cannot prove that
// a REAL extension runs, and the four tier-1 ones all failed on things a
// fixture never exercises: an ES-module background page, a
// `chrome-extension://` origin its own code fetches from, a
// `runtime.connect` Port its content script tears itself down without.
//
// 35a is a fixture SHAPED LIKE uBO — module background page with a real
// static import, a Port from the content script, storage defaults, i18n
// placeholders, `all_frames` — so the machinery is proven with no
// network and no third-party download.
//
// 35b is the real uBlock Origin, and the only thing that can answer the
// question the stage exists to answer: does it block a request. It is
// SKIPPED, loudly, when the pinned XPI is absent (`zig build
// fetch-webext-fixtures`), because a smoke run must not download.

/// A routing loopback server for stage 35: it can tell the page apart
/// from the resource uBO should block, and COUNTS hits on the latter, so
/// "blocked" means the network never saw it rather than merely that the
/// page reported an error.
const UboServer = struct {
    lis: tcpserver.Listener = .{ .backlog = 64, .poll_ms = 100 },
    page: []const u8 = "",
    frame: []const u8 = "",
    /// `/adspop.js` — matched by a generic path rule in uBO's OWN
    /// bundled `assets/ublock/filters.min.txt`, which is always enabled
    /// and needs no download. A rule with a `$domain=` option could
    /// never match a loopback page.
    ad_hits: std.atomic.Value(u32) = .init(0),
    /// The control resource, which must still arrive: a stage where
    /// EVERYTHING failed would also report the ad as blocked.
    ok_hits: std.atomic.Value(u32) = .init(0),

    fn start(self: *UboServer) bool {
        return self.lis.start(self, &onConn);
    }

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *UboServer = @ptrCast(@alignCast(ctx.?));
        self.handle(afd);
        return false;
    }

    fn handle(self: *UboServer, afd: c_int) void {
        var req: [8192]u8 = undefined;
        var pfd = c.struct_pollfd{ .fd = afd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(@ptrCast(&pfd), 1, 3000) <= 0) return;
        const n = c.read(afd, &req, req.len);
        if (n <= 0) return;
        const raw = req[0..@intCast(n)];

        var body: []const u8 = "ok";
        var ctype: []const u8 = "text/plain";
        if (std.mem.indexOf(u8, raw, "GET /p ") != null or std.mem.indexOf(u8, raw, "GET /p?") != null) {
            body = self.page;
            ctype = "text/html";
        } else if (std.mem.indexOf(u8, raw, "GET /sub") != null) {
            body = self.frame;
            ctype = "text/html";
        } else if (std.mem.indexOf(u8, raw, "GET /adspop.js") != null) {
            _ = self.ad_hits.fetchAdd(1, .release);
            body = "REACHED-THE-NETWORK";
            ctype = "text/javascript";
        } else if (std.mem.indexOf(u8, raw, "GET /control.js") != null) {
            _ = self.ok_hits.fetchAdd(1, .release);
            body = "CONTROL-OK";
            ctype = "text/javascript";
        }

        tcpserver.respondOk(afd, ctype, body, tcpserver.CORS);
    }

    fn deinit(self: *UboServer) void {
        self.lis.deinit();
    }
};

// -- 35a fixture: uBlock Origin's LOADING SHAPE ------------------------

const shape_manifest =
    \\{"manifest_version":2,"name":"sketerm shape fixture","version":"1",
    \\ "default_locale":"en",
    \\ "browser_specific_settings":{"gecko":{"id":"shape@sketerm.test"}},
    \\ "permissions":["storage","tabs","webRequest","webRequestBlocking","<all_urls>"],
    \\ "web_accessible_resources":["/war/*"],
    \\ "background":{"page":"background.html","persistent":true},
    \\ "content_scripts":[{"matches":["http://*/*"],"js":["cs.js"],
    \\   "all_frames":true,"run_at":"document_end"}]}
;

/// The document shape uBO uses: a classic script, then a MODULE with a
/// static import. Neither could run before — the classic one was never
/// read (only `background.scripts` was), and the module is a
/// SyntaxError under `new Function` no matter what.
const shape_bg_html =
    \\<!DOCTYPE html>
    \\<html><head><meta charset="utf-8"><title>shape bg</title></head>
    \\<body>
    \\<script src="lib/classic.js"></script>
    \\<script src="js/start.js" type="module"></script>
    \\</body></html>
;

const shape_classic_js =
    \\self.__classicRan = 1;
;

/// A real ES module with a real static import, fetched over
/// `chrome-extension://` — the thing `js/start.js` does 20 times.
const shape_start_js =
    \\import { mark, VALUE } from "./dep.js";
    \\self.__moduleRan = 1;
    \\self.__depValue = VALUE;
    \\mark();
    \\
    \\// A fetch of our own package over the extension origin, which is
    \\// how uBO reads its bundled filter lists.
    \\self.__assetText = "";
    \\fetch(browser.runtime.getURL("assets/list.txt"))
    \\  .then(function (r) { return r.text(); })
    \\  .then(function (t) { self.__assetText = t.trim(); })
    \\  .catch(function () { self.__assetText = "FETCH-FAILED"; });
    \\
    \\self.__ports = 0;
    \\self.__portMsg = "";
    \\browser.runtime.onConnect.addListener(function (port) {
    \\  self.__ports += 1;
    \\  port.onMessage.addListener(function (m) {
    \\    self.__portMsg = String(m);
    \\    port.postMessage("pong:" + m);
    \\  });
    \\});
    \\
    \\// storage.local.get with OBJECT DEFAULTS, uBO's settings bootstrap.
    \\self.__defaults = "";
    \\browser.storage.local.get({ shapeSetting: "author-default", other: 7 })
    \\  .then(function (o) {
    \\    self.__defaults = String(o && o.shapeSetting) + "/" + String(o && o.other);
    \\  });
    \\
    \\browser.runtime.onMessage.addListener(function (m) {
    \\  if (m !== "report") return null;
    \\  return Promise.resolve({
    \\    classic: self.__classicRan || 0,
    \\    module: self.__moduleRan || 0,
    \\    dep: self.__depValue || "",
    \\    marked: self.__marked || 0,
    \\    asset: self.__assetText,
    \\    ports: self.__ports,
    \\    portMsg: self.__portMsg,
    \\    defaults: self.__defaults,
    \\    i18n: browser.i18n.getMessage("blockedCount", ["12", "example.com"]),
    \\    frames: self.__frames || 0
    \\  });
    \\});
;

const shape_dep_js =
    \\export const VALUE = "dep-loaded";
    \\export function mark() { self.__marked = 1; }
;

const shape_asset_txt = "bundled-asset-body\n";

/// The content script. Its FIRST act is `runtime.connect`, exactly as
/// uBO's `js/vapi-client.js` does — and uBO calls `vAPI.shutdown.exec()`
/// when that throws, which is why a missing Port API is fatal rather
/// than merely limiting.
const shape_cs_js =
    \\(function () {
    \\  var port;
    \\  try {
    \\    port = browser.runtime.connect({ name: "shape" });
    \\  } catch (e) {
    \\    document.title = "cs:connect-threw";
    \\    return;
    \\  }
    \\  if (!port || typeof port.postMessage !== "function") {
    \\    document.title = "cs:no-port";
    \\    return;
    \\  }
    \\  var isTop = window.top === window;
    \\  port.onMessage.addListener(function (m) {
    \\    if (!isTop) return;
    \\    window.__portReply = String(m);
    \\  });
    \\  port.postMessage(isTop ? "top" : "sub");
    \\  if (!isTop) return;
    \\  // The top frame reports once the background has seen both frames.
    \\  var tries = 0;
    \\  var timer = setInterval(function () {
    \\    tries += 1;
    \\    browser.runtime.sendMessage("report").then(function (r) {
    \\      if (!r) return;
    \\      if (r.ports < 2 && tries < 40) return;
    \\      clearInterval(timer);
    \\      document.title = "shape:" + r.classic + r.module +
    \\        (r.dep === "dep-loaded" ? 1 : 0) + r.marked +
    \\        (r.asset === "bundled-asset-body" ? 1 : 0) +
    \\        (r.ports >= 2 ? 1 : 0) +
    \\        (r.portMsg === "top" || r.portMsg === "sub" ? 1 : 0) +
    \\        (r.defaults === "author-default/7" ? 1 : 0) +
    \\        (r.i18n === "Blocked 12 requests on example.com" ? 1 : 0) +
    \\        (window.__portReply && window.__portReply.indexOf("pong:") === 0 ? 1 : 0);
    \\    });
    \\  }, 250);
    \\})();
;

const shape_messages =
    \\{"blockedCount":{"message":"Blocked $count$ requests on $site$",
    \\  "placeholders":{"count":{"content":"$1"},"site":{"content":"$2"}}}}
;

fn shapePage(buf: []u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buf,
        \\<!doctype html><html><head><title>shape-start</title></head><body>
        \\<iframe src="http://127.0.0.1:{d}/sub"></iframe>
        \\</body></html>
    , .{port}) catch fail("stage 35 shape page");
}

const shape_frame = "<!doctype html><html><body>sub</body></html>";

fn writeShapeFixture(dir: []const u8) bool {
    mkdirZ2(dir);
    // Separate buffers: these slices all stay live to the end of the
    // function, so one shared scratch buffer would leave every earlier
    // path pointing at the last one written into it.
    var lib_buf: [160]u8 = undefined;
    var js_buf: [160]u8 = undefined;
    var as_buf: [160]u8 = undefined;
    var loc_buf: [160]u8 = undefined;
    var en_buf: [160]u8 = undefined;
    const lib = std.fmt.bufPrint(&lib_buf, "{s}/lib", .{dir}) catch return false;
    const js = std.fmt.bufPrint(&js_buf, "{s}/js", .{dir}) catch return false;
    const assets = std.fmt.bufPrint(&as_buf, "{s}/assets", .{dir}) catch return false;
    const locales = std.fmt.bufPrint(&loc_buf, "{s}/_locales", .{dir}) catch return false;
    const en = std.fmt.bufPrint(&en_buf, "{s}/_locales/en", .{dir}) catch return false;
    mkdirZ2(lib);
    mkdirZ2(js);
    mkdirZ2(assets);
    mkdirZ2(locales);
    mkdirZ2(en);
    return writeFile(dir, "manifest.json", shape_manifest) and
        writeFile(dir, "background.html", shape_bg_html) and
        writeFile(dir, "cs.js", shape_cs_js) and
        writeFile(lib, "classic.js", shape_classic_js) and
        writeFile(js, "start.js", shape_start_js) and
        writeFile(js, "dep.js", shape_dep_js) and
        writeFile(assets, "list.txt", shape_asset_txt) and
        writeFile(en, "messages.json", shape_messages);
}

fn mkdirZ2(path: []const u8) void {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
    _ = c.mkdir(z.ptr, 0o700);
}

/// Stage 35a — the loading SHAPE of a real MV2 extension.
fn runShapeStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/shdata", .{dir}, 0) catch fail("stage 35a data path");
    mkdirZ(data_dir);
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/shcache", .{dir}, 0) catch fail("stage 35a cache path");
    mkdirZ(cache_dir);
    var ext_buf: [4096]u8 = undefined;
    const ext_dir = std.fmt.bufPrint(&ext_buf, "{s}/shfix", .{dir}) catch fail("stage 35a ext path");
    if (!writeShapeFixture(ext_dir)) fail("stage 35a: could not write the fixture");

    var srv = UboServer{};
    if (!srv.start()) fail("stage 35a: loopback HTTP server would not start");
    defer srv.deinit();
    var page_body: [512]u8 = undefined;
    srv.page = shapePage(&page_body, srv.lis.port);
    srv.frame = shape_frame;
    var url_buf: [96]u8 = undefined;
    const page_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/p", .{srv.lis.port}) catch fail("url");

    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/sh.sock", .{dir}, 0) catch fail("stage 35a sock");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (!cl.acks(.webext)) fail("stage 35a: hello_ack lacks the webext capability");
    if (!cl.acks(.webext_tabs)) fail("stage 35a: hello_ack lacks the webext-tabs capability");

    cl.send(proto.WebextSet{ .id = "shape@sketerm.test", .dir = ext_dir, .enabled = 1 });
    {
        const d = nowMs() + 5_000;
        while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
    }
    if (cl.we_ok != 1) {
        std.debug.print("stage 35a: load error \"{s}\"\n", .{cl.we_err[0..cl.we_err_len]});
        fail("stage 35a: the fixture failed to load");
    }
    {
        const d = nowMs() + 2500;
        while (nowMs() < d) cl.pump(50);
    }

    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 35a: no frame_buffer for the page view");

    // Publish a tab for the view BEFORE navigating: `sender.tab` is what
    // Dark Reader keys its per-tab state on, and it is only right if the
    // client told us the mapping.
    cl.sendTabs(&.{.{ .id = 77, .view = view_id, .active = true, .url = page_url, .title = "shape" }});

    cl.resetTitle();
    cl.send(proto.Navigate{ .view = view_id, .url = page_url });
    if (!cl.waitTitle("shape:", 40_000)) {
        std.debug.print("stage 35a: title was \"{s}\"\n", .{cl.titleSlice()});
        fail("stage 35a: the fixture never reported (background page did not run)");
    }
    const res = cl.titleSlice();
    const want = "shape:1111111111";
    if (!std.mem.eql(u8, res, want)) {
        std.debug.print(
            "stage 35a: expected \"{s}\", got \"{s}\"\n" ++
                "  digits: classic module dep marked asset ports portMsg defaults i18n portReply\n",
            .{ want, res },
        );
        fail("stage 35a: part of the real-extension loading shape does not work");
    }
    pass("stage 35a loading shape (module background page at its own origin, static import, " ++
        "package fetch, Ports from two frames, storage defaults, i18n placeholders)");

    cl.send(proto.WebextRemove{ .id = "shape@sketerm.test" });
    cl.send(proto.ViewDestroy{ .view = view_id });
    {
        const d = nowMs() + 2500;
        while (nowMs() < d) cl.pump(50);
    }
    cl.deinit();
    reapHelperTimeout(pid, "stage 35a", 30_000);
}

fn uboPage(buf: []u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buf,
        \\<!doctype html><html><head><title>ubo-start</title></head><body><script>
        \\var B = "http://127.0.0.1:{d}";
        \\async function t(u) {{
        \\  try {{ var r = await fetch(u); return await r.text(); }} catch (e) {{ return "ERR"; }}
        \\}}
        \\(async function () {{
        \\  var ad = await t(B + "/adspop.js");
        \\  var ok = await t(B + "/control.js");
        \\  document.title = "ubo:" + (ad === "ERR" ? 1 : 0) + (ok.indexOf("CONTROL-OK") >= 0 ? 1 : 0);
        \\}})();
        \\</script></body></html>
    , .{port}) catch fail("stage 35 ubo page");
}

/// Stage 35b — the real uBlock Origin.
///
/// Skipped rather than failed when the pinned XPI is absent: a smoke run
/// must not download, and `zig build fetch-webext-fixtures` is what puts
/// it there. Reported either way, so a green run never hides the fact
/// that the only real-extension assertion did not execute.
fn runUboStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8, pinned_xpi: []const u8) void {
    // A DEVELOPER escape hatch, not part of the gate: point the stage at
    // any other MV2 XPI to see how far it gets. It then REPORTS instead
    // of asserting, because "blocks /adspop.js" is a statement about
    // uBlock Origin and nothing else.
    const probe: ?[]const u8 = if (c.getenv("SKETERM_SMOKE_WEBEXT_XPI")) |p| std.mem.span(p) else null;
    const probe_id: []const u8 = if (c.getenv("SKETERM_SMOKE_WEBEXT_ID")) |p| std.mem.span(p) else "probe@sketerm.test";
    const xpi_path = probe orelse pinned_xpi;
    if (xpi_path.len == 0 or c.access(xpi_path.ptr, c.R_OK) != 0) {
        std.debug.print(
            "smoke-web: SKIP stage 35b (real uBlock Origin): no XPI at \"{s}\"\n" ++
                "           run `zig build fetch-webext-fixtures` to enable it\n",
            .{xpi_path},
        );
        return;
    }

    const ext_id: []const u8 = if (probe != null) probe_id else "uBlock0@raymondhill.net";

    var data_buf: [4096]u8 = undefined;
    const data_dir = std.fmt.bufPrintSentinel(&data_buf, "{s}/ubdata", .{dir}, 0) catch fail("stage 35b data path");
    mkdirZ(data_dir);
    _ = c.setenv("XDG_DATA_HOME", data_dir.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache_dir = std.fmt.bufPrintSentinel(&cache_buf, "{s}/ubcache", .{dir}, 0) catch fail("stage 35b cache path");
    mkdirZ(cache_dir);

    var ext_buf: [4096]u8 = undefined;
    const ext_dir = std.fmt.bufPrint(&ext_buf, "{s}/ubo", .{dir}) catch fail("stage 35b ext path");
    mkdirZ2(ext_dir);
    if (!unpackXpi(gpa, xpi_path, ext_dir)) fail("stage 35b: could not unpack the uBlock Origin XPI");
    if (c.getenv("SKETERM_SMOKE_UBO_TRACE") != null) uboTrace(gpa, ext_dir);

    // Seed uBO's OWN settings through the same `storage.local` file the
    // helper persists, so the stage measures ONE named filter list
    // rather than whatever the shipped EasyList copy happens to contain
    // this month. It also keeps the assertion honest: the rule the page
    // trips (`/adspop.js`) is in `ublock-filters`, the list selected
    // here, and nothing else is loaded to accidentally block the page
    // itself.
    {
        var sdir_buf: [4096]u8 = undefined;
        const sdir = std.fmt.bufPrint(&sdir_buf, "{s}/sketerm/webext/{s}", .{ data_dir, ext_id }) catch
            fail("stage 35b storage dir");
        mkdirAllZ(sdir);
        var spath_buf: [4096]u8 = undefined;
        const spath = std.fmt.bufPrintSentinel(&spath_buf, "{s}/storage.json", .{sdir}, 0) catch fail("stage 35b storage path");
        if (!writeWholeFile(spath,
            \\{"selectedFilterLists":["ublock-filters"],
            \\ "userSettings":{"advancedUserEnabled":false},
            \\ "hiddenSettings":{"cacheStorageAPI":"browser.storage.local"}}
        )) fail("stage 35b: could not seed uBlock Origin's settings");
    }

    var srv = UboServer{};
    if (!srv.start()) fail("stage 35b: loopback HTTP server would not start");
    defer srv.deinit();
    var page_body: [1024]u8 = undefined;
    srv.page = uboPage(&page_body, srv.lis.port);
    srv.frame = shape_frame;
    var url_buf: [96]u8 = undefined;
    const page_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/p", .{srv.lis.port}) catch fail("url");

    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/ub.sock", .{dir}, 0) catch fail("stage 35b sock");
    const pid = spawnHelper(exe, sock.ptr, cache_dir.ptr, "--ozone-platform=headless", null, false);
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (!cl.acks(.webext)) fail("stage 35b: hello_ack lacks the webext capability");

    cl.send(proto.WebextSet{ .id = ext_id, .dir = ext_dir, .enabled = 1 });
    {
        const d = nowMs() + 10_000;
        while (cl.we_ok == 0xff and nowMs() < d) cl.pump(100);
    }
    if (cl.we_ok != 1) {
        std.debug.print("stage 35b: load error \"{s}\"\n", .{cl.we_err[0..cl.we_err_len]});
        fail("stage 35b: uBlock Origin's manifest did not load");
    }

    cl.send(proto.ViewCreate{ .view = view_id, .w = 800, .h = 600, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 35b: no frame_buffer for the page view");
    // The tab's url must be CURRENT: it is what `documentUrl` reports
    // for every subresource, and uBO decides first-vs-third party from
    // it. A GUI client re-posts the list on every navigation.
    cl.sendTabs(&.{.{ .id = 1, .view = view_id, .active = true, .url = page_url, .title = "ubo" }});

    // uBO parses ~4MB of bundled filter lists before its first verdict.
    // Poll rather than sleep a fixed time: the stage retries the page
    // until the block takes effect or the budget runs out, so a slow
    // machine costs time and never a false failure.
    var blocked = false;
    const budget = nowMs() + 120_000;
    var attempts: u32 = 0;
    // Baseline for THIS attempt. The assertion below is per-attempt, not
    // cumulative: earlier attempts legitimately reach the network while
    // uBO is still parsing its lists, so only the attempt that reports a
    // block has to show zero new hits.
    var ad_before = srv.ad_hits.load(.acquire);
    while (nowMs() < budget and !blocked) {
        attempts += 1;
        cl.resetTitle();
        ad_before = srv.ad_hits.load(.acquire);
        cl.send(proto.Navigate{ .view = view_id, .url = page_url });
        if (!cl.waitTitle("ubo:", 30_000)) {
            std.debug.print("stage 35b: attempt {d}: title was \"{s}\"\n", .{ attempts, cl.titleSlice() });
            continue;
        }
        const res = cl.titleSlice();
        if (std.mem.eql(u8, res, "ubo:11")) {
            blocked = true;
            break;
        }
        if (!std.mem.eql(u8, res, "ubo:01")) {
            std.debug.print("stage 35b: attempt {d}: unexpected result \"{s}\"\n", .{ attempts, res });
        }
        const wait = nowMs() + 4000;
        while (nowMs() < wait) cl.pump(50);
    }

    if (!blocked and probe != null) {
        cl.wq_seen = false;
        cl.send(proto.WebextWreqStatsReq{});
        {
            const d = nowMs() + 3000;
            while (!cl.wq_seen and nowMs() < d) cl.pump(50);
        }
        std.debug.print(
            "stage 35b PROBE \"{s}\": no block after {d} attempts " ++
                "(helper: matched={d} held={d} cancelled={d} timed_out={d} failed_open={d})\n",
            .{ ext_id, attempts, cl.wq_matched, cl.wq_held, cl.wq_cancelled, cl.wq_timed_out, cl.wq_failed_open },
        );
    } else if (!blocked) {
        // The helper's own counters say WHICH half failed: no `matched`
        // means uBO never registered a filter that saw the request; a
        // `cancelled` on a page that stayed blank means it cancelled the
        // wrong thing.
        cl.wq_seen = false;
        cl.send(proto.WebextWreqStatsReq{});
        {
            const d = nowMs() + 3000;
            while (!cl.wq_seen and nowMs() < d) cl.pump(50);
        }
        std.debug.print(
            "stage 35b: after {d} attempts uBO never blocked /adspop.js " ++
                "(ad_hits={d}, control_hits={d}; helper: matched={d} held={d} " ++
                "cancelled={d} redirected={d} timed_out={d} failed_open={d})\n",
            .{
                attempts,         srv.ad_hits.load(.acquire), srv.ok_hits.load(.acquire),
                cl.wq_matched,    cl.wq_held,                 cl.wq_cancelled,
                cl.wq_redirected, cl.wq_timed_out,            cl.wq_failed_open,
            },
        );
        fail("stage 35b: real uBlock Origin did not block a request");
    }
    // A cancel must mean the request never reached the network. The
    // LAST attempt is the one that blocked; earlier attempts may have
    // let it through while uBO was still parsing, so what is asserted
    // is that the blocking attempt added no hit.
    // GUARDED on `blocked`. Probe mode is report-only and returns here
    // with blocked == false, so falling through printed "no block after
    // N attempts" and then "blocked on attempt N" for the same run, and
    // could abort the whole smoke from a mode documented not to. The
    // teardown below is shared by both exits and must still run.
    if (blocked) {
        const hits_at_block = srv.ad_hits.load(.acquire);
        if (srv.ok_hits.load(.acquire) == 0) {
            // Probe mode is REPORT-ONLY for a THIRD-PARTY extension, so
            // it diagnoses rather than aborting the whole smoke run.
            if (probe != null) {
                std.debug.print("stage 35b PROBE \"{s}\": the control resource never arrived either\n", .{ext_id});
            } else fail("stage 35b: the control resource never arrived either — the page, not uBO, failed");
        }
        // The claim this stage exists to make. Without it the stage
        // passes whenever the page's fetch merely REJECTS — a cancel
        // landing after dispatch, a redirect-to-abort, or an unrelated
        // socket reset all look identical from the page — while the
        // request did reach the network. docs/internals/web.md cites this
        // stage as proof that it did not, so the proof has to be here.
        if (hits_at_block != ad_before) {
            std.debug.print(
                "stage 35b: the blocking attempt still hit the network ({d} -> {d})\n",
                .{ ad_before, hits_at_block },
            );
            if (probe != null) {
                std.debug.print("stage 35b PROBE \"{s}\": blocked but the request still hit the network\n", .{ext_id});
            } else fail("stage 35b: uBO reported a block but the request reached the server");
        }
        std.debug.print(
            "stage 35b: blocked on attempt {d} (ad reached the network {d} time(s) while uBO was still loading)\n",
            .{ attempts, hits_at_block },
        );
        if (probe != null) {
            std.debug.print("stage 35b PROBE \"{s}\": blocked on attempt {d}\n", .{ ext_id, attempts });
        } else pass("stage 35b REAL uBlock Origin 1.73.0 blocks a request on a loopback page");
    }

    cl.send(proto.WebextRemove{ .id = ext_id });
    cl.send(proto.ViewDestroy{ .view = view_id });
    {
        const d = nowMs() + 4000;
        while (nowMs() < d) cl.pump(50);
    }
    cl.deinit();
    reapHelperTimeout(pid, "stage 35b", 60_000);
}

/// Unpack an XPI into `dest`, refusing any entry that escapes it.
fn unpackXpi(gpa: std.mem.Allocator, xpi_path: []const u8, dest: []const u8) bool {
    const bytes = readWholeFile(gpa, xpi_path) orelse return false;
    defer gpa.free(bytes);
    var arc = zip.read(gpa, bytes) catch return false;
    defer arc.deinit();
    for (arc.entries) |entry| {
        if (entry.is_dir) continue;
        if (std.mem.indexOf(u8, entry.name, "..") != null) continue;
        var full_buf: [4096]u8 = undefined;
        const full = std.fmt.bufPrintSentinel(&full_buf, "{s}/{s}", .{ dest, entry.name }, 0) catch continue;
        if (std.fs.path.dirname(full)) |d| mkdirAllZ(d);
        // A LOOPING write, not the rig's `writeFile`: uBO's EasyList
        // copy is 2.2MB and a single `write()` is free to come back
        // short, which read as "unpack failed" for the whole archive.
        if (!writeWholeFile(full, entry.data)) return false;
    }
    return true;
}

fn writeWholeFile(path: [*:0]const u8, body: []const u8) bool {
    const fd = c.open(path, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var off: usize = 0;
    while (off < body.len) {
        const n = c.write(fd, body.ptr + off, body.len - off);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

/// `SKETERM_SMOKE_UBO_TRACE=1`: splice `console.log` calls into the
/// UNPACKED copy of uBO's traffic.js, so its own verdict shows up in the
/// helper's console stream. Diagnostic only — never on by default, and
/// it modifies the throwaway unpack, never the pinned XPI.
fn uboTrace(gpa: std.mem.Allocator, ext_dir: []const u8) void {
    // uBO narrates its own boot through `ubolog`, which is silenced
    // unless a hidden setting turns it on. Making the SILENT arm log
    // instead is the smallest possible patch that yields the whole
    // startup sequence, and it is the fastest way to see exactly where
    // an extension stops working under this host.
    var path_buf: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/js/console.js", .{ext_dir}, 0) catch return;
    const src = readWholeFile(gpa, path) orelse return;
    defer gpa.free(src);
    // Two arms silence it: the "ignore" one after an explicit disable,
    // and the initial BUFFERING one that never flushes unless enabled.
    // Patching the buffer is what catches the whole boot.
    const needle = "    const store = function(...args) {\n        pending.push(args);\n    };";
    const at = std.mem.indexOf(u8, src, needle) orelse {
        std.debug.print("ubo-trace: anchor not found in console.js\n", .{});
        return;
    };
    const replacement =
        \\    const store = function(...args) {
        \\        pending.push(args);
        \\        try { console.info('[uBO]', ...args); } catch(e){}
        \\    };
    ;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    out.appendSlice(gpa, src[0..at]) catch return;
    out.appendSlice(gpa, replacement) catch return;
    out.appendSlice(gpa, src[at + needle.len ..]) catch return;
    // The OTHER silent arm: once uBO calls `ubologSet(false)` the whole
    // narrative stops mid-boot, which reads exactly like a hang.
    const ign = "function ubologIgnore() {\n}";
    if (std.mem.indexOf(u8, out.items, ign)) |i| {
        const repl = "function ubologIgnore(...args) { try { console.info('[uBO]', ...args); } catch(e){} }";
        var out2: std.ArrayList(u8) = .empty;
        defer out2.deinit(gpa);
        out2.appendSlice(gpa, out.items[0..i]) catch return;
        out2.appendSlice(gpa, repl) catch return;
        out2.appendSlice(gpa, out.items[i + ign.len ..]) catch return;
        _ = writeWholeFile(path, out2.items);
        std.debug.print("ubo-trace: patched {s} (both arms)\n", .{path});
        return;
    }
    _ = writeWholeFile(path, out.items);
    std.debug.print("ubo-trace: patched {s}\n", .{path});
}

fn mkdirAllZ(path: []const u8) void {
    var buf: [4096]u8 = undefined;
    if (path.len + 1 > buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and buf[i] != '/') continue;
        const save = buf[i];
        buf[i] = 0;
        _ = c.mkdir(@ptrCast(&buf), 0o700);
        buf[i] = save;
    }
}

fn readWholeFile(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    var zbuf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
    const fd = c.open(z.ptr, c.O_RDONLY);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) != 0) return null;
    const size: usize = @intCast(@max(st.st_size, 0));
    if (size == 0 or size > 64 * 1024 * 1024) return null;
    const buf = gpa.alloc(u8, size) catch return null;
    var got: usize = 0;
    while (got < size) {
        const n = c.read(fd, buf.ptr + got, size - got);
        if (n <= 0) break;
        got += @intCast(n);
    }
    if (got != size) {
        gpa.free(buf);
        return null;
    }
    return buf;
}

fn markFileStale(path: []const u8) bool {
    var pbuf: [4096]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&pbuf, "{s}", .{path}, 0) catch return false;
    const times: [2]c.struct_timespec = .{
        .{ .tv_sec = 1, .tv_nsec = 0 },
        .{ .tv_sec = 1, .tv_nsec = 0 },
    };
    return c.utimensat(c.AT_FDCWD, p.ptr, &times, 0) == 0;
}

fn waitHttpCount(cl: *Client, value: *std.atomic.Value(u32), min: u32, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (value.load(.acquire) < min) {
        if (nowMs() > deadline) return false;
        cl.pump(50);
    }
    return true;
}

/// Stage 39: subscription fetch, atomic replacement, live reload and teardown.
fn runFilterSubscriptionStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var old_config_buf: [4096:0]u8 = undefined;
    const had_config_home = if (c.getenv("XDG_CONFIG_HOME")) |raw| blk: {
        const old = std.mem.span(raw);
        if (old.len >= old_config_buf.len) fail("stage 39 prior config path too long");
        @memcpy(old_config_buf[0..old.len], old);
        old_config_buf[old.len] = 0;
        break :blk true;
    } else false;
    defer {
        if (had_config_home) {
            _ = c.setenv("XDG_CONFIG_HOME", &old_config_buf, 1);
        } else {
            _ = unsetEnv("XDG_CONFIG_HOME");
        }
    }

    var config_buf: [4096]u8 = undefined;
    const config_home = std.fmt.bufPrintSentinel(&config_buf, "{s}/filter-config", .{dir}, 0) catch fail("stage 39 config path");
    mkdirAllZ(config_home);
    _ = c.setenv("XDG_CONFIG_HOME", config_home.ptr, 1);
    var cache_buf: [4096]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/filter-cache", .{dir}, 0) catch fail("stage 39 cache path");
    mkdirAllZ(cache);
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/f39.sock", .{dir}, 0) catch fail("stage 39 socket path");

    var http = HttpProbe{ .filter_router = true };
    if (!http.start()) fail("stage 39: loopback HTTP server would not start");
    defer http.shutdown();

    var list_buf: [96]u8 = undefined;
    const list_url = std.fmt.bufPrint(&list_buf, "http://127.0.0.1:{d}/list.txt", .{http.lis.port}) catch fail("stage 39 list url");
    var page_buf: [96]u8 = undefined;
    const page_base = std.fmt.bufPrint(&page_buf, "http://127.0.0.1:{d}/page", .{http.lis.port}) catch fail("stage 39 page url");
    var slow_buf: [96]u8 = undefined;
    const slow_url = std.fmt.bufPrint(&slow_buf, "http://127.0.0.1:{d}/slow.txt", .{http.lis.port}) catch fail("stage 39 slow url");

    var cache_name_buf: [filtersub.MAX_NAME]u8 = undefined;
    const cache_name = filtersub.cacheName(list_url, &cache_name_buf) catch fail("stage 39 cache name");
    var cache_path_buf: [4096]u8 = undefined;
    const cache_path = std.fmt.bufPrint(&cache_path_buf, "{s}/sketerm/filters/{s}", .{ config_home, cache_name }) catch fail("stage 39 cache file path");

    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-filter-sub" });
    {
        const deadline = nowMs() + 20_000;
        while (cl.ack_proto == 0 and nowMs() < deadline) cl.pump(100);
    }
    if (cl.ack_proto != proto.PROTO_VERSION) fail("stage 39: no hello_ack");
    if (!cl.acks(.filter_subscribe)) fail("stage 39: fetching is disabled (no filter-subscribe capability)");

    cl.send(proto.ViewCreate{ .view = view_id, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 39: no page view buffer");

    // The target must reach the server BEFORE subscription. This fails
    // if an old local file already happens to contain the probe rule.
    http.resetResourceHits();
    cl.resetTitle();
    var baseline_buf: [128]u8 = undefined;
    const baseline = std.fmt.bufPrint(&baseline_buf, "{s}?baseline", .{page_base}) catch fail("stage 39 baseline url");
    cl.send(proto.Navigate{ .view = view_id, .url = baseline });
    if (!cl.waitTitle("fs?baseline:control-resource:hit", 20_000)) {
        std.debug.print("stage 39 baseline title was \"{s}\"\n", .{cl.titleSlice()});
        fail("stage 39: target was blocked before the fetched rule existed");
    }
    if (http.blocked_hits.load(.acquire) == 0 or http.control_hits.load(.acquire) == 0)
        fail("stage 39: baseline resources did not both reach the server");

    // Duplicate URLs are reconciled once. Completion is the stateful
    // boundary: it is posted only after the accepted file was reloaded.
    const duplicate_urls = [_][]const u8{ list_url, list_url };
    if (!cl.subscribeWait(1, &duplicate_urls, 30_000)) fail("stage 39: initial subscription never completed");
    if (cl.sub_active != 1 or cl.sub_fetched != 1 or cl.sub_updated != 1 or cl.sub_failed != 0)
        fail("stage 39: initial completion counters do not describe one successful fetch");
    if (http.list_hits.load(.acquire) != 1) fail("stage 39: duplicate subscription fetched more than once");
    const cached = readWholeFile(gpa, cache_path) orelse fail("stage 39: accepted list was not cached");
    defer gpa.free(cached);
    if (!std.mem.eql(u8, cached, HttpProbe.filter_body)) fail("stage 39: cached list bytes differ from the response");

    http.resetResourceHits();
    cl.resetTitle();
    var blocked_buf: [128]u8 = undefined;
    const blocked_page = std.fmt.bufPrint(&blocked_buf, "{s}?fetched", .{page_base}) catch fail("stage 39 blocked url");
    cl.send(proto.Navigate{ .view = view_id, .url = blocked_page });
    if (!cl.waitTitle("fs?fetched:control-resource:blocked", 20_000)) fail("stage 39: fetched rule never became active");
    if (http.blocked_hits.load(.acquire) != 0) fail("stage 39: blocked resource still reached the server");
    if (http.control_hits.load(.acquire) == 0) fail("stage 39: control request did not reach the server");

    // Empty replace-all removes the cache and reloads immediately.
    if (!cl.subscribeWait(1, &.{}, 10_000)) fail("stage 39: empty replacement never completed");
    if (cl.sub_active != 0 or cl.sub_fetched != 0 or cl.sub_updated != 0 or cl.sub_failed != 0)
        fail("stage 39: empty replacement completion was not empty");
    if (readWholeFile(gpa, cache_path)) |left| {
        gpa.free(left);
        fail("stage 39: removed subscription left its cache file behind");
    }
    http.resetResourceHits();
    cl.resetTitle();
    var removed_buf: [128]u8 = undefined;
    const removed_page = std.fmt.bufPrint(&removed_buf, "{s}?removed", .{page_base}) catch fail("stage 39 removed url");
    cl.send(proto.Navigate{ .view = view_id, .url = removed_page });
    if (!cl.waitTitle("fs?removed:control-resource:hit", 20_000)) fail("stage 39: removed rule remained live");

    // Re-establish the good cache, then try three replacement failures.
    const one_url = [_][]const u8{list_url};
    http.setFilterMode(.good);
    if (!cl.subscribeWait(1, &one_url, 30_000) or cl.sub_updated != 1 or cl.sub_failed != 0)
        fail("stage 39: could not re-establish the good cache");
    const failures = [_]HttpProbe.FilterMode{ .http_error, .malformed, .oversize };
    for (failures) |mode| {
        if (!markFileStale(cache_path)) fail("stage 39: could not age the cache for a replacement test");
        http.setFilterMode(mode);
        if (!cl.subscribeWait(1, &one_url, 30_000)) fail("stage 39: rejected replacement never completed");
        if (cl.sub_fetched != 1 or cl.sub_updated != 0 or cl.sub_failed != 1)
            fail("stage 39: rejected replacement completion counters are wrong");
        const kept = readWholeFile(gpa, cache_path) orelse fail("stage 39: rejected response deleted the previous cache");
        const unchanged = std.mem.eql(u8, kept, HttpProbe.filter_body);
        gpa.free(kept);
        if (!unchanged) fail("stage 39: rejected response overwrote the previous cache");
    }
    http.resetResourceHits();
    cl.resetTitle();
    var kept_buf: [128]u8 = undefined;
    const kept_page = std.fmt.bufPrint(&kept_buf, "{s}?kept", .{page_base}) catch fail("stage 39 kept url");
    cl.send(proto.Navigate{ .view = view_id, .url = kept_page });
    if (!cl.waitTitle("fs?kept:control-resource:blocked", 20_000)) fail("stage 39: a rejected response disabled the previous rule");
    if (http.blocked_hits.load(.acquire) != 0 or http.control_hits.load(.acquire) == 0)
        fail("stage 39: stale-good failure-open network assertions failed");

    // Disconnect while a URLRequest has no response. The Host cancels
    // it and drains the transferred CEF reference before shutdown.
    const slow_urls = [_][]const u8{slow_url};
    const seq = cl.sub_done_seq;
    cl.send(proto.InterceptSubscribe{ .update_hours = 1, .urls = &slow_urls });
    if (!waitHttpCount(&cl, &http.slow_hits, 1, 10_000)) fail("stage 39: slow teardown fetch never started");
    if (cl.sub_done_seq != seq) fail("stage 39: slow fetch completed before teardown could exercise cancellation");
    cl.deinit();
    reapHelperTimeout(pid, "stage 39 filter subscription", 15_000);
    pass("stage 39 filter subscription (fetch/reload, zero-hit block, rejected replacements, removal, teardown)");
}

/// SIGPIPE "ignore" via a no-op handler, the `sigNoop` pattern from
/// mux_main.zig. `c.SIG_IGN` is a `@compileError` on Darwin (a
/// function-pointer cast translate-c cannot render) and its raw value
/// (1) violates fn-pointer alignment on aarch64-macos, so referencing
/// it stops this rig building on macOS entirely. For SIGPIPE the no-op
/// is equivalent: write() still returns EPIPE, the process just does
/// not die.
fn sigNoop(_: c_int) callconv(.c) void {}

/// Multi-client serving (capability "multi-client"): two connections on
/// one engine, colliding client view ids kept apart, view-scoped events
/// routed to their owner only, a wedged reader costing nobody else, the
/// shared policy budget refusing fail-closed, the engine surviving one
/// client's death and exiting with the last.
fn runMultiClientStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/mc.sock", .{dir}, 0) catch fail("mc sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/mc-cache", .{dir}, 0) catch fail("mc cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;

    const alpha_page = "data:text/html,<html><head><title>mc:alpha</title></head><body>alpha</body></html>";
    const beta_page = "data:text/html,<html><head><title>mc:beta</title></head><body>beta</body></html>";
    const gamma_page = "data:text/html,<html><head><title>mc:gamma</title></head><body>gamma</body></html>";

    // ── mc1: two clients, both greeted ────────────────────────────
    var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-mc-a" });
    {
        const d = nowMs() + 15_000;
        while (a.ack_proto == 0 and nowMs() < d) a.pump(100);
    }
    if (a.ack_proto != proto.PROTO_VERSION) fail("stage mc1: client A got no hello_ack");
    if (!a.acks(.multi_client)) fail("stage mc1: hello_ack lacks the multi-client capability");
    // Negative control: a helper nobody started as a session client
    // must not present. This rig's helpers inherit the rig's own
    // WAYLAND_DISPLAY when there is one, and toplevels on the user's
    // desktop for every hidden view would be the bug the env flag exists
    // to prevent.
    if (a.acks(.presenter)) fail("stage mc1: a helper started without SKETERM_WEB_PRESENTER advertised the presenter");
    var b = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-mc-b" });
    {
        const d = nowMs() + 15_000;
        while (b.ack_proto == 0 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.ack_proto != proto.PROTO_VERSION) fail("stage mc1: client B got no hello_ack (second client refused)");
    pass("stage mc1 two clients greeted on one engine");

    // ── mc2: colliding view ids, own pages, own events ────────────
    // BOTH clients mint view id 1. Each must get its own page and see
    // its title event under ITS id — the namespace round trip.
    a.send(proto.ViewCreate{ .view = 1, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    b.send(proto.ViewCreate{ .view = 1, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    a.send(proto.Navigate{ .view = 1, .url = alpha_page });
    b.send(proto.Navigate{ .view = 1, .url = beta_page });
    {
        const d = nowMs() + 30_000;
        while (nowMs() < d) {
            a.pump(20);
            b.pump(20);
            if (std.mem.startsWith(u8, a.titleSlice(), "mc:alpha") and
                std.mem.startsWith(u8, b.titleSlice(), "mc:beta")) break;
        }
    }
    if (!std.mem.startsWith(u8, a.titleSlice(), "mc:alpha")) fail("stage mc2: client A never saw its own page title");
    if (!std.mem.startsWith(u8, b.titleSlice(), "mc:beta")) fail("stage mc2: client B never saw its own page title");
    if (a.title_view != 1) fail("stage mc2: client A's title event was not translated back to view 1");
    if (b.title_view != 1) fail("stage mc2: client B's title event was not translated back to view 1");
    if (std.mem.startsWith(u8, a.titleSlice(), "mc:beta")) fail("stage mc2: client A received client B's page");
    pass("stage mc2 colliding view ids stay separate (events in each owner's namespace)");

    // ── mc3: shared policy budget refuses fail-closed ─────────────
    // Two real views hold two intercept slots; policy frames may
    // precede their view_create, so bare ids fill the rest of the
    // 32-slot pool without paying for 30 browsers. The 33rd policied
    // id must be REFUSED (active=0), never left unpoliced.
    const empty_hosts: []const []const u8 = &.{};
    var idx: u32 = 0;
    while (idx < 15) : (idx += 1) {
        a.send(proto.NetPolicySet{
            .view = 100 + idx,
            .serial = 1000 + idx,
            .flags = 0,
            .block_types = 0,
            .allow_schemes = 0x3,
            .max_requests = 10,
            .max_bytes = 1024 * 1024,
            .max_navigations = 1,
            .deadline_ms = 60_000,
            .allow_top = empty_hosts,
            .allow_sub = empty_hosts,
        });
        b.send(proto.NetPolicySet{
            .view = 100 + idx,
            .serial = 2000 + idx,
            .flags = 0,
            .block_types = 0,
            .allow_schemes = 0x3,
            .max_requests = 10,
            .max_bytes = 1024 * 1024,
            .max_navigations = 1,
            .deadline_ms = 60_000,
            .allow_top = empty_hosts,
            .allow_sub = empty_hosts,
        });
    }
    // Probe one slot per client: both sides' policies must be ACTIVE
    // (the pool is shared fairly). The success path also streams dirty
    // ev_net_policy status for every fresh slot, so each wait matches
    // on the VIEW it asked about, never on "any policy event".
    {
        const d = nowMs() + 10_000;
        a.pol_probe_view = 100;
        a.send(proto.NetPolicyReq{ .view = 100 });
        while (a.pol_probe_seq == 0 and nowMs() < d) {
            a.pump(50);
            b.pump(0);
        }
        if (a.pol_probe_seq == 0 or a.pol_probe_active != 1) fail("stage mc3: client A's policy slot is not active");
        b.pol_probe_view = 100;
        b.send(proto.NetPolicyReq{ .view = 100 });
        while (b.pol_probe_seq == 0 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
        if (b.pol_probe_seq == 0 or b.pol_probe_active != 1) fail("stage mc3: client B's policy slot is not active");
    }
    {
        b.pol_probe_view = 900;
        b.pol_probe_seq = 0;
        b.pol_probe_active = 0xff;
        b.send(proto.NetPolicySet{
            .view = 900,
            .serial = 3000,
            .flags = 0,
            .block_types = 0,
            .allow_schemes = 0x3,
            .max_requests = 10,
            .max_bytes = 1024 * 1024,
            .max_navigations = 1,
            .deadline_ms = 60_000,
            .allow_top = empty_hosts,
            .allow_sub = empty_hosts,
        });
        const d = nowMs() + 10_000;
        while (b.pol_probe_seq == 0 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
        if (b.pol_probe_seq == 0 or b.pol_probe_serial != 3000) fail("stage mc3: no answer for the 33rd policied view");
        if (b.pol_probe_active != 0) fail("stage mc3: the 33rd policied view was not refused (budget not fail-closed)");
    }
    pass("stage mc3 shared policy budget refuses fail-closed across clients");

    // ── mc4: a wedged client stalls nobody ────────────────────────
    // A stops reading entirely; B must still complete a full
    // navigate-and-title round trip well inside its budget.
    b.send(proto.Navigate{ .view = 1, .url = gamma_page });
    if (!b.waitTitle("mc:gamma", 20_000)) fail("stage mc4: client B's round trip stalled behind a non-reading client A");
    pass("stage mc4 a non-reading client does not stall the others");

    // ── mc5: engine survives A's death, exits with B's ────────────
    a.deinit();
    // The engine must NOT exit: B is still there. Give the reap a
    // moment, then prove both liveness and B's continued service.
    _ = c.usleep(300_000);
    {
        var status: c_int = 0;
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) {
            g_pid = -1;
            fail("stage mc5: the engine exited with the FIRST client instead of the last");
        }
    }
    b.send(proto.Navigate{ .view = 1, .url = beta_page });
    if (!b.waitTitle("mc:beta", 20_000)) fail("stage mc5: client B lost service when client A died");
    b.deinit();
    reapHelperTimeout(pid, "stage mc5 last-client exit", 30_000);
    pass("stage mc5 engine survived one client's death and exited with the last");
}

/// Cross-connection observation (capability "observe"): client B
/// watches and then drives client A's page as a second client of the
/// same helper. Every claim the GUI's Watch / Take control makes rides
/// on this: enumeration with url and title, seeded title and pixels,
/// a read-only observer's input dropped, a controlling observer's click
/// changing the page for both, new pages announced, a destroyed page
/// ending the subscription, and an observer leaving without touching
/// the owner's views.
// ---------------------------------------------------------------------
// Stage gl: our instrumentation leaves no page-visible global
// ---------------------------------------------------------------------

/// One document serves as both the top page and its iframe. Each frame
/// fingerprints its own `window` (own property names and own symbols:
/// count/count/FNV-1a) after load; the frame posts its print to the top,
/// which titles itself with both. A V8-extension global or a command
/// slot on `window` changes the print, which is how claude.ai's
/// invisible hCaptcha told the instrumented engine apart (P9).
const globals_page =
    "<!doctype html><html><head><title>gl:loading</title></head><body>" ++
    "<h1>Globals Probe</h1>" ++
    "<button id=go onclick=\"this.textContent='Pressed Now'\">Press Me</button>" ++
    "<script>" ++
    "function shape(w){var n=Object.getOwnPropertyNames(w).sort();" ++
    "var s=Object.getOwnPropertySymbols(w).map(String).sort();" ++
    "var t=n.join(',')+'|'+s.join(','),h=0x811c9dc5;" ++
    "for(var i=0;i<t.length;i++){h^=t.charCodeAt(i);h=Math.imul(h,0x01000193)>>>0;}" ++
    "return n.length+'/'+s.length+'/'+h.toString(16);}" ++
    "var main=null,frame=null;" ++
    "function report(){if(main&&frame)document.title='gl:main='+main+' frame='+frame;}" ++
    "if(window.top!==window){addEventListener('load',function(){setTimeout(function(){" ++
    "parent.postMessage('frame='+shape(window),'*');},100);});}" ++
    "else{addEventListener('message',function(e){" ++
    "if(typeof e.data==='string'&&e.data.indexOf('frame=')===0){frame=e.data.slice(6);report();}});" ++
    "addEventListener('load',function(){setTimeout(function(){main=shape(window);report();},100);});" ++
    "var f=document.createElement('iframe');f.src='/frame';document.body.appendChild(f);}" ++
    "</script></body></html>";

/// Load `globals_page` in a fresh helper and return the title it set
/// (`gl:main=... frame=...`), copied into `out`. `bare` runs the helper
/// with the semantic layer off: the engine exactly as it ships.
fn globalsPrint(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8, url: []const u8, bare: bool, out: []u8) []const u8 {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/gl{d}.sock", .{ dir, @intFromBool(bare) }, 0) catch fail("gl sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/gl{d}-cache", .{ dir, @intFromBool(bare) }, 0) catch fail("gl cache path");
    if (bare) _ = c.setenv("SKETERM_WEB_SEMANTIC", "off", 1);
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    _ = unsetEnv("SKETERM_WEB_SEMANTIC");
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-gl" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (cl.ack_proto != proto.PROTO_VERSION) fail("stage gl: no hello_ack");
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage gl: no frame_buffer");
    cl.navigate(url);
    if (!cl.waitTitle("gl:main=", 20_000)) {
        std.debug.print("smoke-web: stage gl title was \"{s}\"\n", .{cl.titleSlice()});
        fail("stage gl: the probe page never reported its globals");
    }
    const t = cl.titleSlice();
    const n = @min(t.len, out.len);
    @memcpy(out[0..n], t[0..n]);
    if (!bare) globalsDrive(&cl);
    cl.deinit();
    reapHelperTimeout(pid, "stage gl", 30_000);
    return out[0..n];
}

/// The instrumented run must still do its job on the same page.
fn globalsDrive(cl: *Client) void {
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
    const go = cl.idOfLine("button \"Press Me\"") orelse {
        std.debug.print("smoke-web: stage gl snapshot was:\n{s}\n", .{cl.semLog()});
        fail("stage gl: web_snapshot lost the probe page's button");
    };
    if (std.mem.indexOf(u8, cl.semLog(), "Globals Probe") == null) fail("stage gl: web_snapshot lost the heading");
    {
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.find_text), .arg = "Press Me" });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage gl: no sem_query_result");
        if (std.mem.indexOf(u8, cl.queryPayload(), "button \"Press Me\"") == null) {
            std.debug.print("smoke-web: query result was:\n{s}\n", .{cl.queryPayload()});
            fail("stage gl: web_query did not find the button");
        }
    }
    const acted = cl.act_seq;
    cl.send(proto.SemAction{ .view = view_id, .id = go, .action = @intFromEnum(proto.SemAct.click), .arg = "" });
    if (!cl.waitSeq(&cl.act_seq, acted, 20_000) or cl.act_ok != 1) fail("stage gl: web_act click failed");
    // The act answers once the click is dispatched; the page handles it
    // a beat later.
    var text: []const u8 = "";
    const deadline = nowMs() + 10_000;
    while (nowMs() < deadline) {
        text = cl.evalWait("document.getElementById('go').textContent", false, 15_000);
        if (std.mem.indexOf(u8, text, "Pressed Now") != null) break;
        _ = cl.drive(200, 0);
    } else {
        std.debug.print("smoke-web: eval said {s}\n", .{text});
        fail("stage gl: the web_act click never reached the page");
    }
}

/// Stages 22k and 36 on the caller's fresh-a11y view `view_id`; run inline and by `SKETERM_SMOKE_WEB_A11Y_ONLY`.
fn runA11yStages(cl: *Client) void {
    // ── Stage 22j: the accessibility tree, only on demand ──────────
    {
        if (!cl.acks(.a11y)) fail("stage 22k a11y: hello_ack lacks the a11y capability");
        const ax_page = "data:text/html,<html><body style='background:%23fff'>" ++
            "<h1>Axheading</h1><button>Axgo</button>" ++
            "<input type=checkbox checked aria-label=Axcheck>" ++
            "<button disabled>Axoff</button></body></html>";
        cl.navigate(ax_page);
        // Backlog rule: nothing may stream before a11y_enable.
        cl.pump(1_500);
        if (cl.ax_seq != 0) fail("stage 22k a11y: tree events streamed before a11y_enable");
        cl.send(proto.A11yEnable{ .view = view_id, .enabled = 1 });
        const deadline = nowMs() + 20_000;
        while (nowMs() < deadline) {
            const log = cl.ax_log[0..cl.ax_log_len];
            if (std.mem.indexOf(u8, log, "heading \"Axheading\"") != null and
                std.mem.indexOf(u8, log, "button \"Axgo\"") != null and
                std.mem.indexOf(u8, log, "document") != null) break;
            cl.pump(100);
        }
        const log = cl.ax_log[0..cl.ax_log_len];
        if (std.mem.indexOf(u8, log, "heading \"Axheading\"") == null or
            std.mem.indexOf(u8, log, "button \"Axgo\"") == null)
        {
            std.debug.print("smoke-web: ax log was:\n{s}\n", .{log});
            fail("stage 22k a11y: no heading/button nodes in the streamed tree");
        }
        if (std.mem.indexOf(u8, log, "document") == null)
            fail("stage 22k a11y: no document root in the streamed tree");
        // State-bit translation: checkedState -> ax_checked and
        // restriction -> ax_disabled must survive the engine's
        // serializer (these were designed from Chromium's enums; this
        // is the assertion that keeps them true).
        if (axLineState(log, "checkbox \"Axcheck\"")) |st| {
            if (st & proto.ax_checked == 0) fail("stage 22k a11y: checked checkbox lacks the checked bit");
        } else fail("stage 22k a11y: no checkbox node in the streamed tree");
        if (axLineState(log, "button \"Axoff\"")) |st| {
            if (st & proto.ax_disabled == 0) fail("stage 22k a11y: disabled button lacks the disabled bit");
        } else fail("stage 22k a11y: no disabled-button node in the streamed tree");
        // Disable stops the stream: churn the page and expect silence.
        cl.send(proto.A11yEnable{ .view = view_id, .enabled = 0 });
        cl.pump(500);
        const seq_after_off = cl.ax_seq;
        cl.navigate("data:text/html,<html><body style='background:%23fff'><p>quiet</p></body></html>");
        cl.pump(1_500);
        if (cl.ax_seq != seq_after_off)
            fail("stage 22k a11y: tree events kept streaming after disable");
        pass("stage 22k a11y (enable-gated tree, roles+names, disable silences)");
    }

    // ── Stage 36: a11y geometry drives real input; the caret is real ──
    //
    // The ENGINE half of screen-reader actions and braille. Stage 22k
    // proved a tree arrives; this proves the two things a reader
    // actually does with it:
    //
    //   a) PRESS. A projected `Action.DoAction` resolves the node to a
    //      point and posts `input_pointer` — so this stage takes the
    //      button's rect FROM THE STREAMED TREE, clicks its centre,
    //      and requires the page's own handler to have run. That is
    //      the whole routing, against a real engine: if AX geometry
    //      were wrong or the click were synthetic, the count stays 0.
    //   b) CARET. `ev_a11y_caret` must carry a real caret and a real
    //      selection, and must COALESCE: Chromium restates the whole
    //      tree_data whenever any of it changes (title, focus, load
    //      state), so an uncoalesced caret would post a frame per
    //      such unrelated change.
    {
        if (!cl.acks(.a11y_caret)) fail("stage 36 a11y: hello_ack lacks the a11y-caret capability");
        const page = "data:text/html,<html><body style='background:%23fff;margin:0'>" ++
            "<button id=b style='position:absolute;left:40px;top:60px;width:140px;height:44px'>Axpress</button>" ++
            "<input id=t style='position:absolute;left:40px;top:160px;width:240px' value='Axcaret text'>" ++
            "<div id=e contenteditable style='position:absolute;left:40px;top:220px;width:240px'>Axeditable text</div>" ++
            "<script>window.hits=0;" ++
            "document.getElementById('b').addEventListener('click',function(){window.hits++});" ++
            "</script></body></html>";
        cl.navigate(page);
        // Re-enable after 22k turned it off; this also exercises the
        // helper restating a caret it had already coalesced away.
        cl.send(proto.A11yEnable{ .view = view_id, .enabled = 1 });

        // Wait for the button to appear in the mirrored tree.
        var btn: u32 = 0;
        var field: u32 = 0;
        const tree_deadline = nowMs() + 20_000;
        while (nowMs() < tree_deadline and (btn == 0 or field == 0)) {
            btn = axFindNode(cl, "button", "Axpress");
            field = axFindNode(cl, "textbox", "");
            if (btn != 0 and field != 0) break;
            cl.pump(100);
        }
        if (btn == 0) {
            std.debug.print("smoke-web: ax log was:\n{s}\n", .{cl.ax_log[0..cl.ax_log_len]});
            fail("stage 36 a11y: the button never appeared in the streamed tree");
        }
        if (field == 0) fail("stage 36 a11y: the text field never appeared in the streamed tree");

        // (a) Press it, exactly the way a projected DoAction does.
        const r = axAbsRect(&cl.ax_mirror, btn) orelse
            fail("stage 36 a11y: the button node carried no resolvable rect");
        if (r[2] <= 0 or r[3] <= 0) fail("stage 36 a11y: the button node has an empty rect");
        const cx = r[0] + @divTrunc(r[2], 2);
        const cy = r[1] + @divTrunc(r[3], 2);
        for ([_]proto.PointerKind{ .move, .down, .up }) |kind| {
            cl.send(proto.InputPointer{
                .view = view_id,
                .kind = @intFromEnum(kind),
                .x = cx,
                .y = cy,
                .button = 0,
                .clicks = 1,
                .mods = 0,
            });
        }
        var pressed = false;
        const press_deadline = nowMs() + 10_000;
        while (nowMs() < press_deadline) {
            cl.pump(100);
            const js = cl.evalWait("window.hits", false, 5_000);
            if (std.mem.indexOf(u8, js, "\"value\":1") != null) {
                pressed = true;
                break;
            }
        }
        if (!pressed) {
            std.debug.print("smoke-web: rect {d},{d} {d}x{d} -> click {d},{d}\n", .{ r[0], r[1], r[2], r[3], cx, cy });
            fail("stage 36 a11y: a click at the AX node's centre never reached the page");
        }

        // (b) A real caret, then a real selection.
        _ = cl.evalWait("(function(){var t=document.getElementById('t');t.focus();t.setSelectionRange(3,3);return 1})()", false, 5_000);
        var caret_ok = false;
        const caret_deadline = nowMs() + 15_000;
        while (nowMs() < caret_deadline) {
            cl.pump(150);
            if (cl.ax_caret_seq != 0 and cl.ax_caret_focus_id != 0 and
                cl.ax_caret_focus_off == 3 and cl.ax_caret_anchor_off == 3)
            {
                caret_ok = true;
                break;
            }
        }
        if (!caret_ok) {
            std.debug.print(
                "smoke-web: caret frames={d} focus_id={d} off={d} anchor={d}\n",
                .{ cl.ax_caret_seq, cl.ax_caret_focus_id, cl.ax_caret_focus_off, cl.ax_caret_anchor_off },
            );
            fail("stage 36 a11y: no ev_a11y_caret reported the collapsed caret at offset 3");
        }

        // (c) SELECTION EXTENT: a MEASURED ENGINE CEILING, reported
        // rather than asserted — the same shape as the Widevine probe.
        //
        // MEASURED on CEF 151.3.16 (2026-08-12): tree_data reports a
        // text selection COLLAPSED to its anchor. Tried three ways and
        // every caret frame came back anchor == focus:
        //   - an <input> via setSelectionRange(2,6)  -> a=2@2 f=2@2
        //   - a contenteditable via a DOM Range 2..6 -> a=5@2 f=5@2
        //   - real shift+Right key events            -> no frame at all
        // The node attributes carry no textSelStart/textSelEnd either.
        //
        // The wire, the mirror and org.a11y.atspi.Text all carry and
        // serve a real range — smoke-webax proves that whole path
        // against a live bus — so this is the ENGINE's half alone. A
        // braille display following this browser gets the caret, not
        // the selected range. Passing while saying so keeps the stage
        // honest, and it starts announcing the day an engine reports
        // an extent.
        //
        // Every wait below is `drive`, never `pump`: `pump(ms)` returns
        // on the FIRST frame batch, and the helper posts the tree frame
        // before its caret frame, so a `pump` "settle" could end between
        // the two. The contenteditable's first caret then landed inside
        // the churn window below and read as a re-post (2 runs in 10).
        cl.ax_sel_seen = false;
        _ = cl.evalWait("(function(){var t=document.getElementById('t');t.focus();t.setSelectionRange(2,6);return 1})()", false, 5_000);
        _ = cl.drive(1_500, 0);
        const ce_seq = cl.ax_caret_seq;
        _ = cl.evalWait(
            "(function(){var e=document.getElementById('e');e.focus();" ++
                "var r=document.createRange();var n=e.firstChild;" ++
                "r.setStart(n,2);r.setEnd(n,6);" ++
                "var s=window.getSelection();s.removeAllRanges();s.addRange(r);return 1})()",
            false,
            5_000,
        );
        // Focus moved to another node, so its caret is a CHANGE and
        // must arrive before the coalescing window opens.
        if (!cl.waitSeq(&cl.ax_caret_seq, ce_seq, 10_000))
            fail("stage 36 a11y: focusing the contenteditable reported no caret");
        _ = cl.drive(1_500, 0);
        if (cl.ax_sel_seen) {
            say("smoke-web: NOTE stage 36 the engine now reports a selection EXTENT; the ceiling is gone");
        } else {
            say("smoke-web: NOTE stage 36 selection extent unavailable (CEF reports it collapsed) - caret only");
        }
        if (cl.ax_caret_seq == 0) fail("stage 36 a11y: no caret frame at all");

        // Coalescing: churn the DOM without touching the caret and
        // require silence on the caret channel. The title change is
        // what makes this test the HELPER: MEASURED on CEF 151, an update
        // carries tree_data only when tree_data changed, so node churn
        // alone never restates the caret and passes with coalescing off.
        const before = cl.ax_caret_seq;
        _ = cl.evalWait("(function(){for(var i=0;i<12;i++){var d=document.createElement('p');d.textContent='churn'+i;document.body.appendChild(d)}document.title='churned';return 1})()", false, 5_000);
        _ = cl.drive(2_500, 0);
        if (cl.ax_caret_seq != before) {
            std.debug.print("smoke-web: caret frames {d} -> {d} on unrelated churn; every caret frame:\n{s}", .{ before, cl.ax_caret_seq, cl.ax_caret_log[0..cl.ax_caret_log_len] });
            fail("stage 36 a11y: an unchanged caret was re-posted on unrelated tree churn");
        }

        cl.send(proto.A11yEnable{ .view = view_id, .enabled = 0 });
        cl.pump(300);
        pass("stage 36 a11y (AX rect drives a trusted click; caret reported and coalesced)");
    }
}

/// Stages 26 to 27 with their variants and refusals, each on its own helper; run inline and by `SKETERM_SMOKE_WEB_ROUTE_ONLY`.
fn runRouteStages(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    runRouteStartStage(gpa, exe, dir);
    runRouteProfileStage(gpa, exe, dir);

    // The routed half of stage 26w, compared against its direct control
    // in the stage-27 negative-control block.
    var routed_ice: IceCount = .{ .total = 0, .udp = 0 };

    // ── Stages 26/27: route instances ────────────────────────────
    //
    // A network route is a whole helper INSTANCE started with `--proxy`
    // (src/web/route.zig): every view in it — the context-0 default jar
    // AND every container context — leaves through that proxy, and a
    // context-level `proxy` on the wire is ignored. On their OWN helpers,
    // AFTER the main teardown, because a proxied request context leaves
    // Chromium network state that makes cef_shutdown slower than the 10s
    // the teardown stage allows.
    {
        var probe_a = ProxyProbe{};
        var probe_b = ProxyProbe{};
        if (!probe_a.start() or !probe_b.start()) fail("stage 26 route: could not start the SOCKS5 probes");
        defer probe_a.shutdown();
        defer probe_b.shutdown();
        var url_a_z: [64:0]u8 = undefined;
        var url_b_z: [64:0]u8 = undefined;
        const url_a = std.fmt.bufPrintSentinel(&url_a_z, "socks5://127.0.0.1:{d}", .{probe_a.lis.port}, 0) catch unreachable;
        const url_b = std.fmt.bufPrintSentinel(&url_b_z, "socks5://127.0.0.1:{d}", .{probe_b.lis.port}, 0) catch unreachable;

        var sock4_buf: [96]u8 = undefined;
        const sock4 = std.fmt.bufPrintSentinel(&sock4_buf, "{s}/x.sock", .{dir}, 0) catch fail("socket path");
        var cache4_buf: [128]u8 = undefined;
        const cache4 = std.fmt.bufPrintSentinel(&cache4_buf, "{s}/cache-egress", .{dir}, 0) catch fail("cache path");
        const eg_pid = spawnHelperArgs(exe, sock4.ptr, cache4.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy", url_a.ptr });
        g_pid = eg_pid;
        var ec = Client{ .gpa = gpa, .fd = connectWithRetry(sock4.ptr, sock4.len) };
        ec.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-egress" });
        {
            const deadline = nowMs() + 20_000;
            while (ec.ack_proto == 0 and nowMs() < deadline) ec.pump(100);
        }
        if (ec.ack_proto != proto.PROTO_VERSION) fail("stage 26 route: no hello_ack from the routed helper");
        if (!ec.acks(.contexts)) fail("stage 26 route: hello_ack lacks the contexts capability");
        if (!ec.acks(.contexts_fail_closed)) fail("stage 26 route: hello_ack lacks the contexts-fail-closed capability");

        // A nonzero context that was never created must not resolve to the
        // global context. The helper reports only this view's failure and
        // stays alive for the route stages below.
        {
            const seq = ec.view_create_fail_seq;
            ec.send(proto.ViewCreate{
                .view = egress_unknown_view,
                .w = 320,
                .h = 240,
                .scale_x1000 = 1000,
                .context = 999,
            });
            if (!ec.waitSeq(&ec.view_create_fail_seq, seq, 10_000))
                fail("stage 26 fail-closed: an unknown context did not fail the view");
            if (ec.view_create_fail_view != egress_unknown_view or ec.view_create_fail_context != 999)
                fail("stage 26 fail-closed: the failure named the wrong view or context");
            if (ec.view_create_fail_reason_len == 0)
                fail("stage 26 fail-closed: the creation failure had no reason");
            pass("stage 26 fail-closed unknown context (no global direct fallback)");
        }

        // Stage 26a: a CONTEXT-0 view of the routed instance. Its
        // navigation must reach the instance's proxy with the hostname
        // UNRESOLVED (atyp=domain): DNS resolves at the proxy end, the
        // "browse via server X" property, and the default jar is not a
        // way around the route.
        ec.send(proto.ViewCreate{ .view = egress_view_a, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        ec.send(proto.Navigate{ .view = egress_view_a, .url = "http://cookie-a.example/" });
        if (!waitProbeHost(&probe_a, &ec, "cookie-a.example", 20_000))
            fail("stage 26 route: a context-0 view of a routed instance never reached the SOCKS5 probe");
        if (!probe_a.atyp_domain) fail("stage 26 route: the CONNECT did not arrive as atyp=domain (remote DNS lost)");
        pass("stage 26 route (context-0 view egresses through the instance proxy, atyp=domain, remote DNS)");

        // Stage 26b: a CONTAINER view of the same instance, whose
        // context_create names a different, dead proxy. The field is
        // ignored — the route is the instance — so the view still
        // reaches the instance's probe, never port 9 and never direct.
        ec.send(proto.ContextCreate{ .id = 10, .ephemeral = 1, .name = "egress-a", .proxy = "socks5://127.0.0.1:9" });
        ec.send(proto.ViewCreate{ .view = egress_view_b, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 10 });
        ec.send(proto.Navigate{ .view = egress_view_b, .url = "http://cookie-b.example/" });
        if (!waitProbeHost(&probe_a, &ec, "cookie-b.example", 20_000))
            fail("stage 26 route: a container view of a routed instance never reached the instance proxy");
        pass("stage 26 route (container view egresses through the instance proxy; a context-level proxy never overrides the route)");

        // The same for a SAVED profile, on the proxy spelling `via:`, tor
        // and `socks5h` routes all reach a helper in (stage 26p has the
        // whole story, on an HTTP proxy).
        ec.send(proto.ContextCreate{ .id = 12, .ephemeral = 0, .name = "egress-saved", .proxy = "" });
        ec.send(proto.ViewCreateUrl{ .view = egress_saved_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 12, .url = "http://cookie-saved.example/" });
        if (!waitProbeHost(&probe_a, &ec, "cookie-saved.example", 20_000))
            fail("stage 26 route: a saved profile's view never reached the SOCKS5 instance proxy");
        if (!probe_a.atyp_domain) fail("stage 26 route: a saved profile's CONNECT did not arrive as atyp=domain (remote DNS lost)");
        pass("stage 26 route (saved profile egresses through a SOCKS5 instance proxy, atyp=domain)");
        ec.send(proto.ViewDestroy{ .view = egress_saved_view });

        // Stage 26w: WebRTC stays inside the route. A SOCKS5 proxy
        // carries no UDP, so under `disable_non_proxied_udp` a page on a
        // routed instance gathers no UDP candidate at all, where the
        // direct control below gathers its host candidates: the real
        // address never leaks over ICE.
        ec.send(proto.ViewCreate{ .view = webrtc_routed_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        routed_ice = iceProbe(&ec, webrtc_routed_view, "stage 26w webrtc");
        std.debug.print("smoke-web: MEASURED routed ICE: {d} candidates, {d} udp\n", .{ routed_ice.total, routed_ice.udp });
        if (routed_ice.udp != 0) fail("stage 26w webrtc: a routed instance gathered UDP candidates (the real address leaks around the proxy)");
        ec.send(proto.ViewDestroy{ .view = webrtc_routed_view });

        // Stage 27: a SECOND routed instance on another proxy, with the
        // SAME container id: each instance's view leaves through its own
        // proxy and no other — isolation is per instance, which is what
        // makes a route correct by construction.
        var sock5_buf: [96]u8 = undefined;
        const sock5 = std.fmt.bufPrintSentinel(&sock5_buf, "{s}/y.sock", .{dir}, 0) catch fail("socket path");
        var cache5_buf: [128]u8 = undefined;
        const cache5 = std.fmt.bufPrintSentinel(&cache5_buf, "{s}/cache-egress-b", .{dir}, 0) catch fail("cache path");
        const eg_b_pid = spawnHelperArgs(exe, sock5.ptr, cache5.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy", url_b.ptr });
        var eb = Client{ .gpa = gpa, .fd = connectWithRetry(sock5.ptr, sock5.len) };
        eb.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-egress-b" });
        {
            const deadline = nowMs() + 20_000;
            while (eb.ack_proto == 0 and nowMs() < deadline) {
                eb.pump(50);
                ec.pump(50);
            }
        }
        if (eb.ack_proto != proto.PROTO_VERSION) fail("stage 27 isolation: no hello_ack from the second routed helper");
        probe_a.arm();
        eb.send(proto.ContextCreate{ .id = 10, .ephemeral = 1, .name = "egress-a", .proxy = "" });
        eb.send(proto.ViewCreate{ .view = egress_view_c, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 10 });
        eb.send(proto.Navigate{ .view = egress_view_c, .url = "http://only-in-b.example/" });
        if (!waitProbeHost(&probe_b, &eb, "only-in-b.example", 20_000))
            fail("stage 27 isolation: the second instance's view never reached its own proxy");
        if (probe_a.seenHost()) |h| {
            if (std.mem.eql(u8, h, "only-in-b.example")) fail("stage 27 isolation: instance B's traffic reached instance A's proxy");
        }
        pass("stage 27 isolation (two route instances, two proxies; the same container id egresses per instance)");

        // Destroy the browsers FIRST and pump so their async close
        // finishes, THEN destroy the contexts (also exercising
        // context_destroy and freeing the ephemeral in-memory stores),
        // then pump again: a proxied browser still half-closed when the
        // last client goes away is the shape this stage has to unwind
        // cleanly, and the strict reap below is what proves it did.
        eb.send(proto.ViewDestroy{ .view = egress_view_c });
        eb.teardown_allow_close = true;
        ec.send(proto.ViewDestroy{ .view = egress_view_a });
        ec.send(proto.ViewDestroy{ .view = egress_view_b });
        ec.teardown_allow_close = true;
        {
            const d = nowMs() + 4000;
            while (nowMs() < d) {
                ec.pump(50);
                eb.pump(50);
            }
        }
        if (ec.fd >= 0) {
            ec.send(proto.ContextDestroy{ .id = 10 });
            const d = nowMs() + 2000;
            while (nowMs() < d and ec.fd >= 0) ec.pump(50);
        }
        if (eb.fd >= 0) {
            eb.send(proto.ContextDestroy{ .id = 10 });
            const d = nowMs() + 2000;
            while (nowMs() < d and eb.fd >= 0) eb.pump(50);
        }
        eb.deinit();
        reapHelperTimeout(eg_b_pid, "stage 27 second route instance", 30_000);
        g_pid = eg_pid;
        ec.deinit();
        reapHelperTimeout(eg_pid, "stages 26/27 route instance", 30_000);
    }

    // Negative control: on a DIRECT instance a context-level `proxy`
    // alone routes nothing. The field is still on the wire (older
    // clients send it); if it ever came back as a per-context override,
    // a container would follow it OUT of a Tor instance, so this stage
    // pins it inert.
    {
        var probe_c = ProxyProbe{};
        if (!probe_c.start()) fail("stage 27 negative control: could not start the SOCKS5 probe");
        defer probe_c.shutdown();
        var url_c_buf: [64]u8 = undefined;
        const url_c = std.fmt.bufPrint(&url_c_buf, "socks5://127.0.0.1:{d}", .{probe_c.lis.port}) catch unreachable;
        var sock_d_buf: [96]u8 = undefined;
        const sock_d = std.fmt.bufPrintSentinel(&sock_d_buf, "{s}/xd.sock", .{dir}, 0) catch fail("socket path");
        var cache_d_buf: [128]u8 = undefined;
        const cache_d = std.fmt.bufPrintSentinel(&cache_d_buf, "{s}/cache-direct-ctx", .{dir}, 0) catch fail("cache path");
        const d_pid = spawnHelper(exe, sock_d.ptr, cache_d.ptr, "--ozone-platform=headless", null, false);
        g_pid = d_pid;
        var dc = Client{ .gpa = gpa, .fd = connectWithRetry(sock_d.ptr, sock_d.len) };
        dc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-direct-ctx" });
        {
            const deadline = nowMs() + 20_000;
            while (dc.ack_proto == 0 and nowMs() < deadline) dc.pump(100);
        }
        if (dc.ack_proto != proto.PROTO_VERSION) fail("stage 27 negative control: no hello_ack");
        dc.send(proto.ContextCreate{ .id = 14, .ephemeral = 1, .name = "ctx-proxy-only", .proxy = url_c });
        dc.send(proto.ViewCreate{ .view = egress_direct_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 14 });
        // The host does not resolve, so a direct navigation ends in a
        // load error; that (or a load, or 6s) is the bound the probe is
        // held against.
        const load0 = dc.load_seq;
        const err0 = dc.load_err_seq;
        dc.send(proto.Navigate{ .view = egress_direct_view, .url = "http://never-proxied.example/" });
        {
            const deadline = nowMs() + 6000;
            while (nowMs() < deadline and dc.load_seq == load0 and dc.load_err_seq == err0) dc.pump(100);
        }
        if (probe_c.seenHost()) |h| {
            std.debug.print("smoke-web: the context-only proxy saw \"{s}\"\n", .{h});
            fail("stage 27 negative control: a context-level proxy routed traffic on a direct instance");
        }
        pass("stage 27 negative control (a context-level proxy alone routes nothing: the route is the instance)");
        dc.send(proto.ViewDestroy{ .view = egress_direct_view });

        // The control half of stage 26w: the same probe on a DIRECT
        // instance gathers host candidates over UDP, so the routed zero
        // above is the policy and not a host without interfaces.
        dc.send(proto.ViewCreate{ .view = webrtc_direct_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        const direct_ice = iceProbe(&dc, webrtc_direct_view, "stage 26w webrtc control");
        std.debug.print("smoke-web: MEASURED direct ICE: {d} candidates, {d} udp\n", .{ direct_ice.total, direct_ice.udp });
        if (direct_ice.udp == 0) fail("stage 26w webrtc: the direct control gathered no UDP candidate, so the routed result proves nothing on this host");
        pass("stage 26w webrtc (a routed instance gathers no UDP candidate; the direct control does)");
        dc.send(proto.ViewDestroy{ .view = webrtc_direct_view });
        dc.deinit();
        reapHelper(d_pid, "stage 27 negative control");
    }

    // An instance whose engine is not on the route FAILS CLOSED: the
    // client is told right after the handshake (`ev_route_refused`), no
    // container context is opened, and every view, the un-containered
    // one on the global context included, is refused with the route's
    // sentence and never gets a buffer. The engine is really off it
    // here: `--no-proxy-server` outranks the route's `--proxy-server`,
    // as a managed policy would.
    {
        var sock_fail_buf: [96]u8 = undefined;
        const sock_fail = std.fmt.bufPrintSentinel(&sock_fail_buf, "{s}/xf.sock", .{dir}, 0) catch fail("socket path");
        var cache_fail_buf: [128]u8 = undefined;
        const cache_fail = std.fmt.bufPrintSentinel(&cache_fail_buf, "{s}/cache-egress-fail", .{dir}, 0) catch fail("cache path");
        const fail_pid = spawnHelperArgs(exe, sock_fail.ptr, cache_fail.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--no-proxy-server", "--proxy", "socks5://127.0.0.1:9" });
        g_pid = fail_pid;
        var fc = Client{ .gpa = gpa, .fd = connectWithRetry(sock_fail.ptr, sock_fail.len) };
        fc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-egress-fail" });
        {
            const deadline = nowMs() + 20_000;
            while (fc.ack_proto == 0 and nowMs() < deadline) fc.pump(100);
        }
        if (!fc.acks(.contexts) or !fc.acks(.contexts_fail_closed))
            fail("stage 26 proxy refusal: helper lacks strict context support");
        if (!fc.waitSeq(&fc.route_refused_seq, 0, 10_000))
            fail("stage 26 proxy refusal: the refused route instance never said so after the handshake");
        // The context-0 view: the one that used to leak direct.
        fc.send(proto.ViewCreate{ .view = egress_global_fail_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        if (!fc.waitSeq(&fc.view_create_fail_seq, 0, 10_000))
            fail("stage 26 proxy refusal: a context-0 view of a refused route instance was created");
        if (fc.view_create_fail_view != egress_global_fail_view)
            fail("stage 26 proxy refusal: the context-0 refusal named the wrong view");
        if (std.mem.indexOf(u8, fc.view_create_fail_reason[0..fc.view_create_fail_reason_len], "route") == null)
            fail("stage 26 proxy refusal: the context-0 refusal does not say it is the route");
        const ctx_fail_seq = fc.view_create_fail_seq;
        fc.send(proto.ContextCreate{
            .id = 13,
            .ephemeral = 1,
            .name = "proxy-refused",
            .proxy = "",
        });
        fc.send(proto.ViewCreate{
            .view = egress_proxy_fail_view,
            .w = 320,
            .h = 240,
            .scale_x1000 = 1000,
            .context = 13,
        });
        if (!fc.waitSeq(&fc.view_create_fail_seq, ctx_fail_seq, 10_000))
            fail("stage 26 proxy refusal: the view did not report creation failure");
        if (fc.view_create_fail_view != egress_proxy_fail_view or fc.view_create_fail_context != 13)
            fail("stage 26 proxy refusal: the failure named the wrong view or context");
        if (fc.fb_seq != 0 or fc.dma_seq != 0 or fc.inline_seq != 0)
            fail("stage 26 proxy refusal: a failed egress view still received a frame buffer");
        pass("stage 26 proxy refusal (a refused route serves nothing: told after the handshake, context-0 and container views both refused, no buffer)");
        fc.deinit();
        reapHelper(fail_pid, "stage 26 proxy refusal");
    }

    // The WebRTC half of the route is as load-bearing as the proxy: an
    // instance whose engine has the proxy but not the policy that keeps
    // UDP inside it fails closed the same way, and says why.
    {
        var sock_w_buf: [96]u8 = undefined;
        const sock_w = std.fmt.bufPrintSentinel(&sock_w_buf, "{s}/xw.sock", .{dir}, 0) catch fail("socket path");
        var cache_w_buf: [128]u8 = undefined;
        const cache_w = std.fmt.bufPrintSentinel(&cache_w_buf, "{s}/cache-webrtc-fail", .{dir}, 0) catch fail("cache path");
        _ = c.setenv("SKETERM_WEB_FAIL_WEBRTC_POLICY", "1", 1);
        const w_pid = spawnHelperArgs(exe, sock_w.ptr, cache_w.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy", "socks5://127.0.0.1:9" });
        _ = unsetEnv("SKETERM_WEB_FAIL_WEBRTC_POLICY");
        g_pid = w_pid;
        var wc = Client{ .gpa = gpa, .fd = connectWithRetry(sock_w.ptr, sock_w.len) };
        wc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-webrtc-fail" });
        if (!wc.waitSeq(&wc.route_refused_seq, 0, 20_000))
            fail("stage 26 webrtc refusal: an instance whose WebRTC policy was refused never said so");
        if (std.mem.indexOf(u8, wc.route_refused_reason[0..wc.route_refused_len], "WebRTC") == null)
            fail("stage 26 webrtc refusal: the refusal does not name the WebRTC policy");
        wc.send(proto.ViewCreate{ .view = egress_global_fail_view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        if (!wc.waitSeq(&wc.view_create_fail_seq, 0, 10_000))
            fail("stage 26 webrtc refusal: a view of the refused instance was created");
        pass("stage 26 webrtc refusal (a refused WebRTC policy fails the route closed and names itself)");
        wc.deinit();
        reapHelper(w_pid, "stage 26 webrtc refusal");
    }

    // Stage 26h: a caller-given HTTP proxy route (`proxy:http://...`,
    // whose `--proxy` is Chromium's own `http://` spelling). Plain http
    // is FORWARDED with the hostname in an absolute-form request line,
    // https is TUNNELLED with CONNECT naming host:port, and a loopback
    // destination goes through the proxy as well (no implicit bypass):
    // nothing is resolved or dialled here but the proxy.
    {
        var probe = HttpProxyProbe{};
        if (!probe.start()) fail("stage 26h http proxy: could not start the probe");
        defer probe.shutdown();
        var url_buf: [64:0]u8 = undefined;
        const url = std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}", .{probe.lis.port}, 0) catch unreachable;
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/xh.sock", .{dir}, 0) catch fail("socket path");
        var cache_buf: [128]u8 = undefined;
        const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/cache-http-proxy", .{dir}, 0) catch fail("cache path");
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy", url.ptr, "--proxy-decides-addresses" });
        g_pid = pid;
        var hc = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        hc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-http-proxy" });
        {
            const deadline = nowMs() + 20_000;
            while (hc.ack_proto == 0 and nowMs() < deadline) hc.pump(100);
        }
        if (hc.ack_proto != proto.PROTO_VERSION) fail("stage 26h http proxy: no hello_ack from the routed helper");
        if (hc.route_refused_seq != 0) fail("stage 26h http proxy: the engine refused an http:// route proxy");
        hc.send(proto.ViewCreate{ .view = egress_view_a, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });

        probe.arm("http-proxy-a.example");
        hc.send(proto.Navigate{ .view = egress_view_a, .url = "http://http-proxy-a.example/page" });
        const fwd = waitProxyLine(&probe, &hc, 20_000) orelse fail("stage 26h http proxy: plain http never reached the proxy");
        if (!std.mem.eql(u8, fwd, "GET http://http-proxy-a.example/page HTTP/1.1")) {
            std.debug.print("smoke-web: http proxy saw \"{s}\"\n", .{fwd});
            fail("stage 26h http proxy: plain http was not forwarded by hostname in absolute form");
        }
        if (!hc.waitTitle("via-http-proxy", 20_000)) fail("stage 26h http proxy: the page the proxy served never loaded");

        probe.arm("http-proxy-b.example");
        hc.send(proto.Navigate{ .view = egress_view_a, .url = "https://http-proxy-b.example/" });
        const tunnel = waitProxyLine(&probe, &hc, 20_000) orelse fail("stage 26h http proxy: https never reached the proxy");
        if (!std.mem.startsWith(u8, tunnel, "CONNECT http-proxy-b.example:443 ")) {
            std.debug.print("smoke-web: http proxy saw \"{s}\"\n", .{tunnel});
            fail("stage 26h http proxy: https was not tunnelled with CONNECT naming the host");
        }

        // The probe's own port: a direct request would arrive there in
        // origin form (`GET /loopback`), a proxied one in absolute form.
        probe.arm("/loopback");
        var loop_url_buf: [64]u8 = undefined;
        const loop_url = std.fmt.bufPrint(&loop_url_buf, "http://127.0.0.1:{d}/loopback", .{probe.lis.port}) catch unreachable;
        var loop_want_buf: [96]u8 = undefined;
        const loop_want = std.fmt.bufPrint(&loop_want_buf, "GET {s} HTTP/1.1", .{loop_url}) catch unreachable;
        hc.send(proto.Navigate{ .view = egress_view_a, .url = loop_url });
        const loop = waitProxyLine(&probe, &hc, 20_000) orelse fail("stage 26h http proxy: a loopback page was never requested");
        if (!std.mem.eql(u8, loop, loop_want)) {
            std.debug.print("smoke-web: http proxy saw \"{s}\"\n", .{loop});
            fail("stage 26h http proxy: a loopback page bypassed the proxy (origin-form request line)");
        }
        pass("stage 26h http proxy route (http forwarded by hostname, https via CONNECT host:443, loopback through the proxy too)");
        hc.send(proto.ViewDestroy{ .view = egress_view_a });
        hc.teardown_allow_close = true;
        {
            const d = nowMs() + 2000;
            while (nowMs() < d and hc.fd >= 0) hc.pump(50);
        }
        hc.deinit();
        reapHelperTimeout(pid, "stage 26h http proxy route instance", 30_000);
    }

    // A route the helper cannot honour exactly is refused at startup:
    // `socks5h` is the route grammar's word, not Chromium's (which would
    // read it as an invalid proxy and browse direct), an address authority
    // without a proxy names nothing, and a switch the parser would pass
    // over (`cefargs.misusedSwitch` has the whole table) names a route or
    // a confinement the helper would then run without.
    {
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/xr.sock", .{dir}, 0) catch fail("socket path");
        var cache_buf: [128]u8 = undefined;
        const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/cache-route-refused", .{dir}, 0) catch fail("cache path");
        expectHelperRefuses(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy", "socks5h://127.0.0.1:9" }, "stage 26r proxy spelling");
        expectHelperRefuses(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy", "http://u@127.0.0.1:9" }, "stage 26r proxy credentials");
        expectHelperRefuses(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy-decides-addresses" }, "stage 26r authority without proxy");
        expectHelperRefuses(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy=socks5://127.0.0.1:9" }, "stage 26r --proxy=URL");
        expectHelperRefuses(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--proxy" }, "stage 26r --proxy without a value");
        expectHelperRefuses(exe, sock.ptr, cache.ptr, &[_][*:0]const u8{ "--ozone-platform=headless", "--untrusted=1" }, "stage 26r --untrusted=value");
        pass("stage 26r route refusal at startup (a --proxy outside Chromium's spelling, credentials, an authority without a proxy, or a switch the parser would pass over never serve)");
    }
}

/// Stage 26s: what Chromium asks for ITSELF at start, before any view and
/// from no profile, takes the route too. Every host name but the proxy's
/// address resolves to one local listener, so a request that leaves the
/// route lands there and none needs the Internet.
///
/// Not covered, because the resolver rule answers every name: a lookup
/// nobody connects on, and UDP. Only a network namespace shows those.
fn runRouteStartStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var elsewhere = OwnRequestProbe{};
    var control = OwnRequestProbe{};
    var proxy = OwnRequestProbe{};
    if (!elsewhere.start() or !control.start() or !proxy.start()) fail("stage 26s own requests: could not start the probes");
    defer elsewhere.shutdown();
    defer control.shutdown();
    defer proxy.shutdown();
    var proxy_buf: [64:0]u8 = undefined;
    const proxy_url = std.fmt.bufPrintSentinel(&proxy_buf, "http://127.0.0.1:{d}", .{proxy.lis.port}, 0) catch unreachable;

    // The control first: a direct helper does make these requests and the
    // listener does see them. The routed helper's must then be SEEN at the
    // proxy: only after that does the zero elsewhere mean anything.
    for ([_]*OwnRequestProbe{ &control, &elsewhere }, [_]bool{ false, true }) |net, routed| {
        var rules_buf: [96:0]u8 = undefined;
        const rules = std.fmt.bufPrintSentinel(&rules_buf, "--host-resolver-rules=MAP * 127.0.0.1:{d}, EXCLUDE 127.0.0.1", .{net.lis.port}, 0) catch unreachable;
        var sock_buf: [96]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/xs{d}.sock", .{ dir, @intFromBool(routed) }, 0) catch fail("socket path");
        var cache_buf: [128]u8 = undefined;
        const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/cache-route-start-{d}", .{ dir, @intFromBool(routed) }, 0) catch fail("cache path");
        const tail = [_][*:0]const u8{ "--ozone-platform=headless", rules.ptr, "--proxy", proxy_url.ptr };
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, if (routed) &tail else tail[0..2]);
        g_pid = pid;
        var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-route-start" });
        const seen = (if (routed) &proxy else net).waitOwn(&cl, 20_000);
        if (routed) {
            cl.pump(500);
            std.debug.print("smoke-web: MEASURED own requests of a routed helper: {d} at the proxy, {d} connections elsewhere\n", .{ proxy.own.load(.acquire), net.conns.load(.acquire) });
        }
        cl.teardown_allow_close = true;
        cl.deinit();
        reapHelper(pid, "stage 26s own requests");
        if (routed and net.conns.load(.acquire) != 0) {
            std.debug.print("smoke-web: {d} connections left the route, {d} of them the browser's own requests\n", .{ net.conns.load(.acquire), net.own.load(.acquire) });
            fail("stage 26s own requests: a routed helper connected DIRECT, outside its proxy");
        }
        if (!seen and routed) fail("stage 26s own requests: none of a routed helper's reached the proxy, so nothing is proven");
        if (!seen) fail("stage 26s own requests: the direct control made none, so the routed result would prove nothing");
    }
    pass("stage 26s own requests (what the browser asks for itself from process start to exit never leaves the route)");
}

/// Stage 26p: a SAVED profile on a routed instance. The engine opens a
/// profile on disk asynchronously and takes no setting for it until then, so
/// this is where a route that is put on a profile, and not on the process,
/// fails. The view is asked for in the same breath as its context, as every
/// client does it.
fn runRouteProfileStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var origin = HttpProbe{ .body = "<html><head><title>DIRECT</title></head></html>" };
    if (!origin.start()) fail("stage 26p saved profile: could not start the origin");
    defer origin.shutdown();
    var probe = ProfileRouteProbe{};
    if (!probe.start()) fail("stage 26p saved profile: could not start the proxy");
    defer probe.shutdown();
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/page", .{origin.lis.port}) catch unreachable;
    var proxy_buf: [64:0]u8 = undefined;
    const proxy = std.fmt.bufPrintSentinel(&proxy_buf, "http://127.0.0.1:{d}", .{probe.lis.port}, 0) catch unreachable;
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/xp.sock", .{dir}, 0) catch fail("socket path");
    var cache_buf: [128]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/cache-route-profile", .{dir}, 0) catch fail("cache path");
    const tail = [_][*:0]const u8{ "--ozone-platform=headless", "--proxy", proxy.ptr, "--proxy-decides-addresses" };
    const profile = proto.ContextCreate{ .id = 5, .ephemeral = 0, .name = "route-saved", .proxy = "" };
    const view = proto.ViewCreateUrl{ .view = egress_view_a, .w = 320, .h = 240, .scale_x1000 = 1000, .context = profile.id, .url = url };

    // Fresh, then as the first start left it on disk.
    for ([_][]const u8{ "first:via-proxy", "again:via-proxy" }, 1..) |want, start| {
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &tail);
        g_pid = pid;
        var pc = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        pc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-route-profile" });
        const asked = nowMs();
        pc.send(profile);
        pc.send(view);
        const deadline = nowMs() + 20_000;
        while (!std.mem.startsWith(u8, pc.titleSlice(), want)) {
            if (pc.route_refused_seq != 0 or pc.view_create_fail_seq != 0) {
                std.debug.print("smoke-web: start {d}: \"{s}\" / \"{s}\"\n", .{ start, pc.route_refused_reason[0..pc.route_refused_len], pc.view_create_fail_reason[0..pc.view_create_fail_reason_len] });
                fail("stage 26p saved profile: a routed instance refused its saved profile");
            }
            if (nowMs() > deadline) {
                std.debug.print("smoke-web: start {d}: title \"{s}\", {d} page and {d} worker requests at the proxy, {d} at the origin\n", .{ start, pc.titleSlice(), probe.pages.load(.acquire), probe.worker_fetches.load(.acquire), origin.served.load(.acquire) });
                fail("stage 26p saved profile: the page never came back through the proxy with its jar and its worker");
            }
            pc.pump(50);
        }
        std.debug.print("smoke-web: MEASURED saved profile on a route, start {d}: page and worker answered {d} ms after the asking\n", .{ start, nowMs() - asked });
        if (probe.pages.load(.acquire) != start or probe.worker_fetches.load(.acquire) != start)
            fail("stage 26p saved profile: the proxy did not see exactly one page and one worker request per start");
        if (origin.served.load(.acquire) != 0) fail("stage 26p saved profile: a request reached the origin DIRECT");
        const flushed = pc.flushed_seq;
        pc.send(proto.FlushReq{ .token = 26 });
        if (!pc.waitSeq(&pc.flushed_seq, flushed, 15_000)) fail("stage 26p saved profile: the jar was never flushed");
        pc.teardown_allow_close = true;
        pc.deinit();
        reapHelperTimeout(pid, "stage 26p saved profile", 30_000);
    }
    pass("stage 26p saved profile (fresh and from disk: page and service worker through the proxy, nothing direct)");
}

/// A page that loops where it was clicked: for 18 seconds, or for good.
const looping_page = "data:text/html,<title>hung:ready</title><body%20style=%22margin:0;height:100vh%22>" ++
    "<script>onclick=e=>{const%20t=Date.now();document.title='hung:loop';" ++
    "while(e.clientX<300||Date.now()-t<18000);document.title='hung:back'}</script></body>";

fn runHungStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/hung.sock", .{dir}, 0) catch fail("hung sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/hung-cache", .{dir}, 0) catch fail("hung cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-hung" });
    const acked_by = nowMs() + 15_000;
    while (cl.ack_proto == 0 and nowMs() < acked_by) cl.pump(100);
    if (!cl.acks(.page_hung)) fail("stage hu: hello_ack lacks the page-hung capability");
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 400, .scale_x1000 = 1000, .context = 0 });

    const waitHung = struct {
        fn waitHung(client: *Client, hung: bool, n: u32) bool {
            const deadline = nowMs() + 60_000;
            while (nowMs() < deadline) {
                client.pump(100);
                if (client.page_hung == hung and client.n_hung == n) return true;
            }
            return false;
        }
    }.waitHung;

    cl.send(proto.Navigate{ .view = view_id, .url = looping_page });
    if (!cl.waitTitle("hung:ready", 30_000)) fail("stage hu: the looping page never loaded");
    cl.clickAt(view_id, 500, 200);
    if (!waitHung(&cl, true, 1)) fail("stage hu: a page that did not answer was not reported");
    if (!waitHung(&cl, false, 1)) fail("stage hu: the page came back and nobody said so");
    if (!cl.waitTitle("hung:back", 30_000)) fail("stage hu: the page did not go on after its loop");
    // For good this time. An answer to a question that is gone changes nothing.
    cl.send(proto.PageHungAnswer{ .view = view_id, .stop = 1 });
    cl.clickAt(view_id, 100, 200);
    if (!waitHung(&cl, true, 2)) fail("stage hu: the page that loops for good was not reported");
    cl.send(proto.PageHungAnswer{ .view = view_id, .stop = 0 });
    if (!waitHung(&cl, true, 3)) fail("stage hu: after Wait the hanging page was not reported again");
    cl.send(proto.PageHungAnswer{ .view = view_id, .stop = 1 });
    if (!waitHung(&cl, false, 3)) fail("stage hu: the page does not answer after its script was stopped");
    if (cl.crashed) fail("stage hu: Stop ended the page and not only its script");
    if (std.mem.eql(u8, cl.titleSlice(), "hung:back")) fail("stage hu: the stopped script went on");
    // A page that does it again loses its process.
    cl.clickAt(view_id, 100, 200);
    if (!waitHung(&cl, true, 4)) fail("stage hu: the page that hangs again was not reported");
    cl.send(proto.PageHungAnswer{ .view = view_id, .stop = 1 });
    const ended_by = nowMs() + 30_000;
    while (!cl.crashed and nowMs() < ended_by) cl.pump(100);
    if (!cl.crashed) fail("stage hu: a second Stop did not end the hanging page");
    cl.send(proto.Navigate{ .view = view_id, .url = looping_page });
    if (!cl.waitTitle("hung:ready", 30_000)) fail("stage hu: the view opened nothing after its page was ended");
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    reapHelper(pid, "stage hu");
    pass("stage hu hung page (reported, back by itself, Wait asks again, Stop ends the script and then the page, the view lives on)");
}

/// A login form. Its title says whether the page can see what listens to it,
/// and the lengths of what is typed. With `#here` the page takes the login
/// itself: "right" removes the form, anything else leaves it.
const login_page =
    "<title>lw</title><body style='margin:0'><form id=f><input id=m name=mail type=email autofocus>" ++
    "<input id=p type=password><button>In</button></form><script>" ++
    "const say=()=>document.title=['lw',typeof sketermLogin,location.search.length>1?'in':'out',m.value.length,p.value.length].join(':');" ++
    "f.oninput=say;f.onsubmit=e=>{if(location.hash!='#here')return;e.preventDefault();" ++
    "if(p.value=='right'){f.remove();document.title='lw:gone'}else{p.value='';document.title='lw:wrong'}};say()</script>";

fn runLoginStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var http = HttpProbe{ .body = login_page };
    if (!http.start()) fail("stage lw: HTTP fixture did not start");
    defer http.shutdown();
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/login.sock", .{dir}, 0) catch fail("login sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/login-cache", .{dir}, 0) catch fail("login cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-login" });
    const acked_by = nowMs() + 15_000;
    while (cl.ack_proto == 0 and nowMs() < acked_by) cl.pump(100);
    if (!cl.acks(.login_watch)) fail("stage lw: hello_ack lacks the login-watch capability");
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 400, .scale_x1000 = 1000, .context = 0 });

    var n: u32 = 0;
    const Try = struct { hash: []const u8, password: []const u8, ends: []const u8, told: bool };
    const Round = struct {
        fn run(client: *Client, round: u32, port: u16, t: Try) void {
            var url_buf: [96]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/{d}{s}", .{ port, round, t.hash }) catch fail("login url");
            client.send(proto.Navigate{ .view = view_id, .url = url });
            if (!client.waitTitle("lw:undefined:out:0:0", 30_000)) fail("stage lw: the login page never loaded");
            _ = client.drive(300, 0);
            client.send(proto.InputFocus{ .view = view_id, .focused = 1 });
            client.clickAt(view_id, 40, 10);
            client.typeAscii("jo@a.example");
            if (!client.waitTitle("lw:undefined:out:12:0", 30_000)) {
                std.debug.print("smoke-web: the title is '{s}'\n", .{client.titleSlice()});
                fail("stage lw: the name did not arrive, or the page sees who listens");
            }
            // The first key put the script on its way; nobody types a password this soon after.
            _ = client.drive(1_500, 0);
            client.typeKey(0xff09, "");
            client.typeAscii(t.password);
            var want_buf: [48]u8 = undefined;
            const want = std.fmt.bufPrint(&want_buf, "lw:undefined:out:12:{d}", .{t.password.len}) catch fail("login title");
            if (!client.waitTitle(want, 30_000)) fail("stage lw: the password did not arrive");
            const before = client.n_logins;
            client.typeKey(0xff0d, "");
            if (!client.waitTitle(t.ends, 30_000)) fail("stage lw: Enter did not send the form");
            const by = nowMs() + @as(i64, if (t.told) 15_000 else 3_000);
            while (client.n_logins == before and nowMs() < by) client.pump(100);
            if ((client.n_logins != before) == t.told) return;
            std.debug.print("smoke-web: round {d} ({s} {s}): {d} logins told\n", .{ round, t.hash, t.password, client.n_logins - before });
            fail("stage lw: a login was told that must not be, or kept that must be told");
        }
    }.run;
    // Nobody asked for it yet.
    Round(&cl, 0, http.lis.port, .{ .hash = "", .password = "one", .ends = "lw:undefined:in", .told = false });
    cl.send(proto.LoginWatch{ .view = view_id, .on = 1 });
    for ([_]Try{
        .{ .hash = "", .password = "two", .ends = "lw:undefined:in", .told = true },
        .{ .hash = "#here", .password = "wrong", .ends = "lw:wrong", .told = false },
        .{ .hash = "#here", .password = "right", .ends = "lw:gone", .told = true },
    }) |t| {
        n += 1;
        Round(&cl, n, http.lis.port, t);
        if (!t.told) continue;
        var want_buf: [128]u8 = undefined;
        const want = std.fmt.bufPrint(&want_buf, "http://127.0.0.1:{d} jo@a.example {s}", .{ http.lis.port, t.password }) catch fail("login text");
        if (!std.mem.eql(u8, cl.login_used[0..cl.login_used_len], want)) {
            std.debug.print("smoke-web: got '{s}'\n", .{cl.login_used[0..cl.login_used_len]});
            fail("stage lw: another login than the one typed was told");
        }
    }
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    reapHelper(pid, "stage lw");
    pass("stage lw typed logins (only when asked for, told once the page went on, kept when it refuses, unseen by the page)");
}

const past_page = "<title>-</title><script>document.title='past:'+location.pathname</script><a href=/new style='position:fixed;inset:0'>x</a>";

/// A view goes back and forward to pages its engine never loaded, and still
/// does after it was discarded.
fn runPastStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var http = HttpProbe{ .body = past_page };
    if (!http.start()) fail("stage np: HTTP fixture did not start");
    defer http.shutdown();
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/past.sock", .{dir}, 0) catch fail("past sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/past-cache", .{dir}, 0) catch fail("past cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-past" });
    const acked_by = nowMs() + 15_000;
    while (cl.ack_proto == 0 and nowMs() < acked_by) cl.pump(100);
    if (!cl.acks(.nav_history)) fail("stage np: hello_ack lacks the nav-history capability");

    var url_buf: [4][48]u8 = undefined;
    var urls: [4][]const u8 = undefined;
    for (&urls, [_][]const u8{ "a", "b", "c", "z" }, 0..) |*u, name, i|
        u.* = std.fmt.bufPrint(&url_buf[i], "http://127.0.0.1:{d}/{s}", .{ http.lis.port, name }) catch fail("past url");

    const at = struct {
        fn at(client: *Client, path: []const u8, past: []const u8, back: bool, forward: bool) void {
            var want_buf: [32]u8 = undefined;
            const want = std.fmt.bufPrint(&want_buf, "past:{s}", .{path}) catch fail("past title");
            const deadline = nowMs() + 30_000;
            while (nowMs() < deadline) {
                client.pump(50);
                if (std.mem.eql(u8, client.titleSlice(), want) and std.mem.eql(u8, client.past[0..client.past_len], past) and
                    (client.nav_back != 0) == back and (client.nav_fwd != 0) == forward) return;
            }
            std.debug.print("smoke-web: want {s} in '{s}', have {s} in '{s}' (back {d}, forward {d})\n", .{ want, past, client.titleSlice(), client.past[0..client.past_len], client.nav_back, client.nav_fwd });
            fail("stage np: the view is not where back or forward should have brought it");
        }
    }.at;
    const go = struct {
        fn go(client: *Client, act: proto.NavAct) void {
            client.send(proto.NavAction{ .view = view_id, .action = @intFromEnum(act) });
        }
    }.go;

    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 400, .scale_x1000 = 1000, .context = 0 });
    cl.send(proto.NavHistorySet{ .view = view_id, .at = 1, .visits = &.{ .{ .url = urls[0] }, .{ .url = urls[1] }, .{ .url = urls[2] } } });
    cl.send(proto.Navigate{ .view = view_id, .url = urls[1] });
    at(&cl, "/b", "/a */b /c", true, true);
    go(&cl, .back);
    at(&cl, "/a", "*/a /b /c", false, true);
    go(&cl, .forward);
    at(&cl, "/b", "/a */b /c", true, true);
    go(&cl, .forward);
    at(&cl, "/c", "/a /b */c", true, false);
    go(&cl, .back);
    at(&cl, "/b", "/a */b /c", true, true);
    // A link ends what was ahead, and the engine goes back from it itself.
    _ = cl.drive(300, 0);
    cl.clickAt(view_id, 300, 200);
    at(&cl, "/new", "/a /b */new", true, false);
    go(&cl, .back);
    at(&cl, "/b", "/a */b /new", true, true);
    cl.send(proto.ViewDiscard{ .view = view_id });
    go(&cl, .back);
    at(&cl, "/a", "*/a /b /new", false, true);
    // An address opened in a discarded view, whose page never loads again.
    cl.send(proto.ViewDiscard{ .view = view_id });
    cl.send(proto.Navigate{ .view = view_id, .url = urls[3] });
    at(&cl, "/z", "/a */z", true, false);
    go(&cl, .back);
    at(&cl, "/a", "*/a /z", false, true);
    cl.send(proto.ViewDestroy{ .view = view_id });
    // The blank page a view starts with is there before its first address: a
    // busy machine does that to a new tab, and Back went to the blank page.
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 400, .scale_x1000 = 1000, .context = 0 });
    cl.send(proto.NavHistorySet{ .view = view_id, .at = 0, .visits = &.{} });
    _ = cl.drive(2_000, 0);
    cl.send(proto.Navigate{ .view = view_id, .url = urls[2] });
    at(&cl, "/c", "*/c", false, false);
    _ = cl.drive(500, 0);
    if (cl.nav_back != 0) fail("stage np: Back goes to the blank page the view started with");
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    reapHelper(pid, "stage np");
    pass("stage np kept history (back and forward beyond the engine's own list, a link ends what was ahead, a discarded view keeps it)");
}

/// Its title is every pointer event heard, with the buttons the page sees.
const buttons_page = "<title>-</title><body style='margin:0;height:100vh;touch-action:none'><script>let s='';" ++
    "for(const k of ['down','move','up'])addEventListener('pointer'+k,e=>{s+=k[0]+e.buttons+' ';document.title='ptr '+s});document.title='ptr'</script>";

fn runPointerStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/pointer.sock", .{dir}, 0) catch fail("pointer sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/pointer-cache", .{dir}, 0) catch fail("pointer cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-pointer" });
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 400, .scale_x1000 = 1000, .context = 0 });
    cl.send(proto.Navigate{ .view = view_id, .url = "data:text/html," ++ buttons_page });
    if (!cl.waitTitle("ptr", 30_000)) fail("stage pb: the page never loaded");
    _ = cl.drive(300, 0);
    const held = [_]struct { kind: proto.PointerKind, button: u8 = 0, mods: u32 = 0 }{
        .{ .kind = .move },
        .{ .kind = .down },
        .{ .kind = .move, .mods = proto.mod_button_left },
        .{ .kind = .move, .mods = proto.mod_button_left },
        .{ .kind = .up, .mods = proto.mod_button_left },
        .{ .kind = .move },
        .{ .kind = .down, .button = 1 },
        .{ .kind = .move, .mods = proto.mod_button_middle },
        .{ .kind = .up, .button = 1, .mods = proto.mod_button_middle },
    };
    for (held, 0..) |h, i| {
        cl.send(proto.InputPointer{ .view = view_id, .kind = @intFromEnum(h.kind), .x = 100 + @as(i32, @intCast(i)) * 20, .y = 100, .button = h.button, .clicks = 1, .mods = h.mods });
        // Moves that come close together are one to the page.
        _ = cl.drive(120, 0);
    }
    const want = "ptr m0 d1 m1 m1 u0 m0 d4 m4 u0";
    if (!cl.waitTitle(want, 10_000)) {
        std.debug.print("smoke-web: want '{s}', the page heard '{s}'\n", .{ want, cl.titleSlice() });
        fail("stage pb: a drag does not reach the page with its button held");
    }
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    reapHelper(pid, "stage pb");
    pass("stage pb mouse buttons (a page sees them held through a drag, and gone with the release)");
}

fn runGlobalsStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var http = HttpProbe{ .body = globals_page };
    if (!http.start()) fail("stage gl: HTTP fixture did not start");
    defer http.shutdown();
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch fail("stage gl url");
    var bare_buf: [256]u8 = undefined;
    var live_buf: [256]u8 = undefined;
    const bare = globalsPrint(gpa, exe, dir, url, true, &bare_buf);
    const live = globalsPrint(gpa, exe, dir, url, false, &live_buf);
    if (!std.mem.eql(u8, bare, live)) {
        std.debug.print("smoke-web: bare engine \"{s}\"\n          instrumented \"{s}\"\n", .{ bare, live });
        fail("stage gl: the instrumentation changed what page script sees on window (main frame or iframe)");
    }
    pass("stage gl no page-visible globals (main frame and iframe match the bare engine; snapshot/query/act/eval work)");
}

// ---------------------------------------------------------------------
// Stage dt: console and `debugger` cost what they cost with DevTools closed
// ---------------------------------------------------------------------

/// devtools-detector (pixelscan's "isDevtoolOpen") calls DevTools open when
/// `console.table` of a big array costs over 10x `console.log` of it, or a
/// `debugger` statement takes over 100ms: both happen only with an inspector
/// session that previews console arguments or pauses. Warm per-call costs,
/// min over five rounds of 50 calls so load does not flip it; the title is
/// `dt:<table/log ratio x100>:<debugger us>`.
const devtools_page =
    "<!doctype html><html><head><title>dt-loading</title></head><body><script>" ++
    "var o={};for(var g=0;g<500;g++)o[''+g]=''+g;var a=[];for(var i=0;i<50;i++)a.push(o);" ++
    "var N=50;function per(f){var s=performance.now();for(var i=0;i<N;i++)f(a);return(performance.now()-s)/N;}" ++
    "function tb(x){console.table(x);}function lg(x){console.log(x);}" ++
    "setTimeout(function(){for(var w=0;w<3;w++){tb(a);lg(a);}" ++
    "var t=1e9,l=1e9,d=1e9,r;for(r=0;r<5;r++){t=Math.min(t,per(tb));l=Math.min(l,per(lg));console.clear();}" ++
    "for(r=0;r<5;r++){var s=performance.now();try{(function(){}).constructor('debugger')();}catch(e){}" ++
    "d=Math.min(d,performance.now()-s);}l=Math.max(l,0.1/N);" ++
    "document.title='dt:'+Math.round(100*t/l)+':'+Math.round(1000*d);},300);" ++
    "</script></body></html>";

/// Ratio bound x100. Measured 2026-10-12 on CEF 151: 0.6-1.25 in the helper
/// (console mirrored or not), 1.0 in stock Chromium 152, 1.07 under 20 busy
/// loops on 10 cores; an inspector previewing arguments is the >10 case.
const devtools_ratio_max_x100: u64 = 400;
/// A paused `debugger` never returns at all; anything near 100ms is a stall.
const devtools_debugger_max_us: u64 = 50_000;

// ---------------------------------------------------------------------
// Stage fc: federated sign-in (FedCM) through the client's own chooser
// ---------------------------------------------------------------------

/// Pump `cl` (and `other`, when another client shares the helper) until `seq` passes `before`.
fn fcWait(cl: *Client, other: ?*Client, seq: *const u32, before: u32, timeout_ms: i64) bool {
    const deadline = nowMs() + timeout_ms;
    while (seq.* == before and nowMs() < deadline) {
        cl.pump(50);
        if (other) |o| o.pump(0);
    }
    return seq.* != before;
}

/// A trusted click on the sign-in button. A click sent before the document is hit-testable is dropped, so it is
/// repeated while the page still shows that its handler has not run.
fn fcClick(cl: *Client) void {
    cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
    var tries: u8 = 0;
    while (tries < 10) : (tries += 1) {
        cl.clickCenter();
        const deadline = nowMs() + 500;
        while (nowMs() < deadline) {
            cl.pump(50);
            if (!std.mem.startsWith(u8, cl.titleSlice(), "fc:ready")) return;
        }
    }
}

fn fcDecide(cl: *Client, dialog: u32, action: proto.FedcmAct, account: u32) void {
    cl.send(proto.FedcmDecision{ .view = view_id, .dialog = dialog, .action = @intFromEnum(action), .account = account });
}

/// Serves the start of a download it could resume, then resets the connection once told to: the
/// interruption Chromium keeps its partial file for (`ResumeMode::USER_CONTINUE`).
const CutServer = struct {
    lis: tcpserver.Listener = .{ .backlog = 4, .poll_ms = 100 },
    cut: std.atomic.Value(bool) = .init(false),

    const head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nETag: \"cut\"\r\n" ++
        "Accept-Ranges: bytes\r\nContent-Length: 4000000\r\n\r\n";

    fn onConn(ctx: ?*anyopaque, afd: c_int) bool {
        const self: *CutServer = @ptrCast(@alignCast(ctx.?));
        var buf: [16384]u8 = @splat(0);
        _ = c.recv(afd, &buf, buf.len, 0);
        _ = c.send(afd, head.ptr, head.len, c.MSG_NOSIGNAL);
        @memset(&buf, 'x');
        for (0..8) |_| _ = c.send(afd, &buf, buf.len, c.MSG_NOSIGNAL);
        const d = nowMs() + 30_000;
        while (!self.cut.load(.acquire) and nowMs() < d) _ = c.usleep(20_000);
        const hard = c.struct_linger{ .l_onoff = 1, .l_linger = 0 };
        _ = c.setsockopt(afd, c.SOL_SOCKET, c.SO_LINGER, &hard, @sizeOf(c.struct_linger));
        return false;
    }
};

/// How many entries of /tmp are a helper's download stage.
fn countStages() usize {
    const d = c.opendir("/tmp") orelse fail("cannot list /tmp");
    defer _ = c.closedir(d);
    var n: usize = 0;
    while (c.readdir(d)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (std.mem.indexOf(u8, name, "sketerm-webdl-") != null) n += 1;
    }
    return n;
}

/// Turn the page into one large file input, so a click anywhere opens its chooser.
const chooser_js = "document.body.onclick=null;document.body.innerHTML=" ++
    "'<input type=file style=\"position:fixed;left:0;top:0;width:100%;height:100%\">';1";

fn fcEmails(cl: *const Client) []const u8 {
    return cl.fc_emails[0..cl.fc_emails_len];
}

fn fcDump(cl: *const Client, comptime what: []const u8) void {
    std.debug.print("smoke-web: " ++ what ++ ": dialogs {d} last kind {d} accounts {d} emails \"{s}\" closed {d} title \"{s}\" popups {d}/{d}\n", .{
        cl.fc_seq,                   cl.fc_kind,       cl.fc_accounts,   fcEmails(cl), cl.fc_closed_seq,
        @constCast(cl).titleSlice(), cl.pp_opened_seq, cl.pp_closed_seq,
    });
}

/// The whole sign-in on the system engine: a trusted click, the provider's sign-in popup, the account list at
/// the owner alone, the chosen account's token in the ORIGINAL page, and every way of not answering.
fn runFedcmStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var fx = FedcmFixture{};
    if (!fx.start()) fail("stage fc: the sign-in fixture did not start");
    defer fx.shutdown();
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://localhost:{d}/", .{fx.rp.port}) catch fail("stage fc url");
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/fc.sock", .{dir}, 0) catch fail("fc sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/fc-cache", .{dir}, 0) catch fail("fc cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fc" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (cl.ack_proto != proto.PROTO_VERSION) fail("stage fc: no hello_ack");
    if (!cl.acks(.fedcm)) fail("stage fc: hello_ack lacks the fedcm capability");
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage fc: no frame_buffer");

    // ── fc1: signed out of the provider -> its sign-in popup -> the account list -> the chosen token ──
    cl.navigate(url);
    if (!cl.waitTitle("fc:ready", 20_000)) fail("stage fc1: the relying party never loaded");
    fcClick(&cl);
    if (!fcWait(&cl, null, &cl.pp_opened_seq, 0, 20_000)) {
        fcDump(&cl, "fc1");
        fail("stage fc1: the provider's sign-in page was not opened as a page popup");
    }
    if (cl.pp_owner != view_id or cl.pp_chromeless != 1) fail("stage fc1: the sign-in popup names the wrong opener or is not popup-shaped");
    if (!fcWait(&cl, null, &cl.fc_seq, 0, 20_000)) {
        fcDump(&cl, "fc1");
        fail("stage fc1: no account list after the provider sign-in");
    }
    const first_dialog = cl.fc_dialog;
    if (cl.fc_view != view_id or first_dialog == 0) fail("stage fc1: the dialog names the wrong view or no id");
    if (cl.fc_kind != @intFromEnum(proto.FedcmKind.accounts)) fail("stage fc1: the dialog is not an account list");
    if (!std.mem.eql(u8, fcEmails(&cl), "alice@idp.test,bob@idp.test")) {
        fcDump(&cl, "fc1");
        fail("stage fc1: the account list is not the provider's two accounts in order");
    }
    if (cl.fc_first_flags & proto.fedcm_account_new == 0 or !cl.fc_first_terms) fail("stage fc1: a first-time account lost its disclosure (new flag or terms url)");
    if (cl.pp_closed_seq == 0 and !fcWait(&cl, null, &cl.pp_closed_seq, 0, 10_000)) fail("stage fc1: the sign-in popup was left open after the account list arrived");
    if (fx.login_hits.load(.acquire) == 0) fail("stage fc1: the popup never loaded the provider's sign-in page");
    if (!std.mem.startsWith(u8, cl.titleSlice(), "fc:pending")) fail("stage fc1: the page did not keep waiting while the list was up (it navigated, or was answered unasked)");
    if (fx.assert_hits.load(.acquire) != 0) fail("stage fc1: a token was requested before anybody chose an account");
    fcDecide(&cl, first_dialog, .select, 1);
    if (!cl.waitTitle("fc:token:tok-acc-bob", 20_000)) {
        fcDump(&cl, "fc1");
        fail("stage fc1: the original page did not receive the chosen account's token");
    }
    if (cl.fc_closed_seq == 0 and !fcWait(&cl, null, &cl.fc_closed_seq, 0, 5_000)) fail("stage fc1: the answered dialog was never withdrawn");
    if (cl.fc_closed_dialog != first_dialog) fail("stage fc1: ev_fedcm_closed names another dialog");
    pass("stage fc1 federated sign-in: provider popup, account list, the chosen account's token reaches the original page");

    // ── fc2: a returning account is announced as a sign-in in progress ──
    {
        const before = cl.fc_seq;
        cl.navigate(url);
        fcClick(&cl);
        if (!fcWait(&cl, null, &cl.fc_seq, before, 20_000)) {
            fcDump(&cl, "fc2");
            fail("stage fc2: a returning account's sign-in was not announced");
        }
        if (cl.fc_kind != @intFromEnum(proto.FedcmKind.auto_signin) or !std.mem.eql(u8, fcEmails(&cl), "bob@idp.test")) {
            fcDump(&cl, "fc2");
            fail("stage fc2: expected an auto sign-in naming the returning account alone");
        }
        if (!cl.waitTitle("fc:token:tok-acc-bob", 20_000)) fail("stage fc2: the returning account was not signed in");
        pass("stage fc2 a returning account's automatic sign-in is announced with that account");
    }

    // ── fc3: only the owner is asked, only the live dialog can be answered ──
    {
        cl.navigate(url);
        _ = cl.evalWait("med='required'", false, 15_000);
        var ob = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        ob.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fc-ob" });
        {
            const d = nowMs() + 15_000;
            while (ob.ack_proto == 0 and nowMs() < d) pumpBoth(&ob, &cl, 50);
        }
        if (ob.ack_proto != proto.PROTO_VERSION) fail("stage fc3: the observer got no hello_ack");
        const target: u32 = proto.CONN_ID_WINDOW + view_id;
        ob.send(proto.ObserveEnable{ .enable = 1 });
        ob.send(proto.ObserveSubscribe{ .view = 1, .target = target, .control = 1 });
        if (!fcWait(&ob, &cl, &ob.ost_seq, 0, 10_000) or ob.ost_state != proto.observe_subscribed or ob.ost_control != 1)
            fail("stage fc3: the controlling observer was not subscribed");
        const before = cl.fc_seq;
        fcClick(&cl);
        if (!fcWait(&cl, &ob, &cl.fc_seq, before, 20_000)) {
            fcDump(&cl, "fc3");
            fail("stage fc3: mediation \"required\" did not bring up the account list");
        }
        const live = cl.fc_dialog;
        if (cl.fc_kind != @intFromEnum(proto.FedcmKind.accounts) or cl.fc_accounts != 2) fail("stage fc3: expected the two-account list");
        pumpBoth(&ob, &cl, 1000);
        if (ob.fc_seq != 0) fail("stage fc3: a controlling observer was sent the owner's account list");
        // The observer answers under its alias; then every wrong answer the owner can give.
        ob.send(proto.FedcmDecision{ .view = 1, .dialog = live, .action = @intFromEnum(proto.FedcmAct.select), .account = 0 });
        fcDecide(&cl, live + 1000, .select, 0);
        fcDecide(&cl, first_dialog, .select, 0);
        fcDecide(&cl, live, .select, 9);
        fcDecide(&cl, live, .proceed, 0);
        pumpBoth(&cl, &ob, 1500);
        if (!std.mem.startsWith(u8, cl.titleSlice(), "fc:pending")) {
            fcDump(&cl, "fc3");
            fail("stage fc3: an observer's answer, a stale or foreign dialog id, an index past the list or a misfit action ended the request");
        }
        if (ob.fc_closed_seq != 0) fail("stage fc3: an observer was told about the owner's dialog");
        // A navigation ends the request; the late answer names nothing.
        const closed = cl.fc_closed_seq;
        const asserted = fx.assert_hits.load(.acquire);
        cl.navigate(url);
        if (cl.fc_closed_seq == closed and !fcWait(&cl, &ob, &cl.fc_closed_seq, closed, 10_000)) fail("stage fc3: a navigation did not withdraw the dialog");
        if (cl.fc_closed_dialog != live) fail("stage fc3: the navigation withdrew another dialog");
        fcDecide(&cl, live, .select, 0);
        pumpBoth(&cl, &ob, 1500);
        if (!std.mem.startsWith(u8, cl.titleSlice(), "fc:ready")) fail("stage fc3: an answer to a withdrawn dialog reached the next document");
        if (fx.assert_hits.load(.acquire) != asserted) fail("stage fc3: an answer to a withdrawn dialog requested a token");
        ob.deinit();
        pass("stage fc3 the account list goes to the owner alone; observers, stale ids and misfit answers change nothing; a navigation withdraws it");
    }

    // ── fc4: the user closes the list -> the page is refused, nobody signed in ──
    {
        const before = cl.fc_seq;
        const asserted = fx.assert_hits.load(.acquire);
        _ = cl.evalWait("med='required'", false, 15_000);
        fcClick(&cl);
        if (!fcWait(&cl, null, &cl.fc_seq, before, 20_000)) fail("stage fc4: no account list");
        fcDecide(&cl, cl.fc_dialog, .close, 0);
        if (!cl.waitTitle("fc:err:", 30_000)) {
            fcDump(&cl, "fc4");
            fail("stage fc4: closing the list did not refuse the page's request");
        }
        if (fx.assert_hits.load(.acquire) != asserted) fail("stage fc4: a closed list still requested a token");
        pass("stage fc4 closing the account list refuses the request without signing anybody in");
    }

    // ── fc5: the sign-in popup goes away unanswered -> offered again -> finished ──
    {
        fx.signed_out.store(true, .release);
        fx.login_refuses.store(true, .release);
        const opened = cl.pp_opened_seq;
        const before = cl.fc_seq;
        cl.navigate(url);
        _ = cl.evalWait("med='required'", false, 15_000);
        fcClick(&cl);
        if (!fcWait(&cl, null, &cl.pp_opened_seq, opened, 20_000)) {
            fcDump(&cl, "fc5");
            fail("stage fc5: a provider that no longer knows the user did not get its sign-in popup");
        }
        if (cl.fc_seq != before) fail("stage fc5: a dialog arrived while the provider had signed nobody in");
        cl.send(proto.ViewDestroy{ .view = cl.pp_view });
        if (!fcWait(&cl, null, &cl.fc_seq, before, 15_000)) {
            fcDump(&cl, "fc5");
            fail("stage fc5: an abandoned sign-in popup was never reported");
        }
        if (cl.fc_kind != @intFromEnum(proto.FedcmKind.login_abandoned) or cl.fc_accounts != 0) fail("stage fc5: expected the abandoned-sign-in dialog");
        if (!std.mem.startsWith(u8, cl.titleSlice(), "fc:pending")) fail("stage fc5: the page stopped waiting although nothing ended its request");
        fx.signed_out.store(false, .release);
        fx.login_refuses.store(false, .release);
        const reopened = cl.pp_opened_seq;
        const again = cl.fc_seq;
        fcDecide(&cl, cl.fc_dialog, .proceed, 0);
        if (!fcWait(&cl, null, &cl.pp_opened_seq, reopened, 20_000)) fail("stage fc5: \"sign in again\" did not reopen the provider's page");
        if (!fcWait(&cl, null, &cl.fc_seq, again, 20_000)) {
            fcDump(&cl, "fc5");
            fail("stage fc5: no account list after the second sign-in");
        }
        if (cl.fc_kind != @intFromEnum(proto.FedcmKind.accounts)) fail("stage fc5: expected the account list after signing in");
        fcDecide(&cl, cl.fc_dialog, .select, 0);
        if (!cl.waitTitle("fc:token:tok-acc-alice", 20_000)) {
            fcDump(&cl, "fc5");
            fail("stage fc5: the reopened sign-in did not finish in the original page");
        }
        pass("stage fc5 an abandoned provider sign-in is reported, reopened on request and finished in the original page");
    }

    if (fx.bare_hits.load(.acquire) != 0) fail("stage fc: a provider endpoint was fetched outside the engine's own sign-in requests");
    cl.deinit();
    reapHelperTimeout(pid, "stage fc", 30_000);
}

/// The default helper (semantic layer, console mirror) on `devtools_page`.
fn runDevtoolsTimingStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var http = HttpProbe{ .body = devtools_page };
    if (!http.start()) fail("stage dt: HTTP fixture did not start");
    defer http.shutdown();
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch fail("stage dt url");
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/dt.sock", .{dir}, 0) catch fail("dt sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/dt-cache", .{dir}, 0) catch fail("dt cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;
    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-dt" });
    {
        const d = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < d) cl.pump(100);
    }
    if (cl.ack_proto != proto.PROTO_VERSION) fail("stage dt: no hello_ack");
    cl.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage dt: no frame_buffer");
    cl.navigate(url);
    _ = cl.waitTitle("dt:", 30_000);
    const t = cl.titleSlice();
    var it = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, t, "dt:")) t[3..] else "", ':');
    const ratio = std.fmt.parseInt(u64, it.next() orelse "", 10) catch {
        std.debug.print("smoke-web: stage dt title was \"{s}\"\n", .{t});
        fail("stage dt: the timing page never reported (a paused `debugger` hangs it)");
    };
    const dbg = std.fmt.parseInt(u64, it.next() orelse "", 10) catch fail("stage dt: no debugger timing");
    std.debug.print("smoke-web: stage dt console.table/console.log x100 = {d}, debugger = {d}us\n", .{ ratio, dbg });
    if (ratio > devtools_ratio_max_x100) fail("stage dt: console.table costs like DevTools is open (inspector previews?)");
    if (dbg > devtools_debugger_max_us) fail("stage dt: a `debugger` statement stalls (debugger agent enabled?)");
    cl.deinit();
    reapHelperTimeout(pid, "stage dt", 30_000);
    pass("stage dt console.table and debugger cost what they cost with DevTools closed");
}

fn runObserveStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/ob.sock", .{dir}, 0) catch fail("ob sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/ob-cache", .{dir}, 0) catch fail("ob cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;

    // A red page that turns green and renames itself on a TRUSTED
    // click; a read-only observer's click must leave both unchanged.
    const alpha_page = "data:text/html,<html><head><title>ob:alpha</title><style>html,body{margin:0;min-height:100vh;background:red}</style></head><body onclick=\"document.body.style.background='lime';document.title='ob:clicked'\">alpha</body></html>";
    const beta_page = "data:text/html,<html><head><title>ob:beta</title></head><body>beta</body></html>";
    const gamma_page = "data:text/html,<html><head><title>ob:gamma</title></head><body>gamma</body></html>";

    var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-ob-a" });
    {
        const d = nowMs() + 15_000;
        while (a.ack_proto == 0 and nowMs() < d) a.pump(100);
    }
    if (a.ack_proto != proto.PROTO_VERSION) fail("stage ob1: client A got no hello_ack");
    if (!a.acks(.observe)) fail("stage ob1: hello_ack lacks the observe capability");
    a.send(proto.ViewCreate{ .view = 1, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    a.send(proto.Navigate{ .view = 1, .url = alpha_page });
    if (!a.waitTitle("ob:alpha", 30_000)) fail("stage ob1: client A never saw its page title");

    var b = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-ob-b" });
    {
        const d = nowMs() + 15_000;
        while (b.ack_proto == 0 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.ack_proto != proto.PROTO_VERSION) fail("stage ob1: client B got no hello_ack");
    // A is connection 1: its view 1 is engine-global 1 * WINDOW + 1.
    const a_view1: u32 = proto.CONN_ID_WINDOW + 1;
    const a_view2: u32 = proto.CONN_ID_WINDOW + 2;
    b.send(proto.ObserveEnable{ .enable = 1 });
    {
        const d = nowMs() + 10_000;
        while (b.obs_present_seq == 0 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.obs_present_seq == 0) fail("stage ob1: observe_enable announced no page");
    if (b.obs_target != a_view1) fail("stage ob1: the announced target is not A's view 1 in the engine namespace");
    if (b.obs_owner != 1) fail("stage ob1: the announced owner is not connection 1");
    if (!std.mem.startsWith(u8, b.obs_url[0..b.obs_url_len], "data:")) fail("stage ob1: the announcement carries no url");
    if (!std.mem.startsWith(u8, b.obs_title[0..b.obs_title_len], "ob:alpha")) fail("stage ob1: the announcement carries no title");
    if (b.obs_w != 320 or b.obs_h != 240) fail("stage ob1: the announcement carries the wrong geometry");
    pass("stage ob1 an observer enumerates another client's page with url, title, owner and geometry");

    // ── ob2: subscribe read-only: seeded title + pixels under B's id ──
    b.send(proto.ObserveSubscribe{ .view = 1, .target = a_view1, .control = 0 });
    {
        const d = nowMs() + 10_000;
        while (b.ost_seq == 0 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.ost_seq == 0) fail("stage ob2: observe_subscribe was not answered");
    if (b.ost_state != proto.observe_subscribed) fail("stage ob2: the subscription was refused");
    if (b.ost_view != 1 or b.ost_target != a_view1) fail("stage ob2: ev_observe_state names the wrong alias or target");
    if (b.ost_control != 0) fail("stage ob2: a read-only subscription reports control");
    if (b.ost_w != 320 or b.ost_h != 240) fail("stage ob2: ev_observe_state carries the wrong geometry");
    {
        const d = nowMs() + 15_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
            if (std.mem.startsWith(u8, b.titleSlice(), "ob:alpha") and b.inline_seq > 0) break;
        }
    }
    if (!std.mem.startsWith(u8, b.titleSlice(), "ob:alpha")) fail("stage ob2: the observer was not seeded with the page title");
    if (b.title_view != 1) fail("stage ob2: the seeded title is not under the observer's alias id");
    if (b.inline_seq == 0) fail("stage ob2: the observer received no inline frame");
    if (b.inline_view != 1) fail("stage ob2: the observer's frame is not under its alias id");
    if (!b.waitInlineCenter(.{ 0x00, 0x00, 0xff }, 15_000)) {
        const px = b.inlinePixel(b.iw / 2, b.ih / 2);
        std.debug.print("smoke-web: ob2 centre pixel BGRA {d},{d},{d},{d} surface {d}x{d} frames {d} area {d}\n", .{ px[0], px[1], px[2], px[3], b.iw, b.ih, b.inline_seq, b.inline_last_area });
        fail("stage ob2: the observer's frame does not show the red page");
    }
    if (b.fb != null) fail("stage ob2: an observer was announced a memfd buffer (frames must be inline)");
    if (!a.acks(.observe_notify)) fail("stage ob2: hello_ack lacks the observe-notify capability");
    {
        const d = nowMs() + 5_000;
        while (a.vw_seq == 0 and nowMs() < d) {
            a.pump(50);
            b.pump(0);
        }
    }
    if (a.vw_seq == 0 or a.vw_view != 1 or a.vw_watchers != 1 or a.vw_controllers != 0)
        fail("stage ob2: the owner was not told its view 1 has one read-only watcher");
    pass("stage ob2 a subscriber is seeded with the title and inline pixels under its own alias id; the owner hears it is watched");

    // ── ob3: a read-only observer's input is dropped ───────────────
    const cx: i32 = @intCast(b.iw / 2);
    const cy: i32 = @intCast(b.ih / 2);
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.move), .x = cx, .y = cy, .button = 0, .clicks = 0, .mods = 0 });
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.down), .x = cx, .y = cy, .button = 0, .clicks = 1, .mods = 0 });
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.up), .x = cx, .y = cy, .button = 0, .clicks = 1, .mods = 0 });
    {
        const d = nowMs() + 2_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (std.mem.startsWith(u8, a.titleSlice(), "ob:clicked")) fail("stage ob3: a read-only observer's click reached the page (owner saw the change)");
    if (std.mem.startsWith(u8, b.titleSlice(), "ob:clicked")) fail("stage ob3: a read-only observer's click reached the page (observer saw the change)");
    {
        const px = b.inlinePixel(b.iw / 2, b.ih / 2);
        if (!(px[0] == 0 and px[1] == 0 and px[2] == 0xff)) fail("stage ob3: the page changed under a read-only observer's click");
    }
    // The connection must SURVIVE the refusal: a dropped frame is not
    // a protocol violation.
    if (b.fd < 0) fail("stage ob3: the helper cut the observer for a refused input");
    pass("stage ob3 a read-only observer's input is refused helper-side and changes nothing");

    // ── ob4: take control: the click lands, both sides see it ──────
    const ost_before = b.ost_seq;
    b.send(proto.ObserveControl{ .view = 1, .control = 1 });
    {
        const d = nowMs() + 10_000;
        while (b.ost_seq == ost_before and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.ost_seq == ost_before or b.ost_state != proto.observe_subscribed or b.ost_control != 1) fail("stage ob4: observe_control did not grant control");
    {
        const d = nowMs() + 5_000;
        while (a.vw_controllers != 1 and nowMs() < d) {
            a.pump(50);
            b.pump(0);
        }
    }
    if (a.vw_view != 1 or a.vw_watchers != 1 or a.vw_controllers != 1) fail("stage ob4: the owner was not told its watcher took control");
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.move), .x = cx, .y = cy, .button = 0, .clicks = 0, .mods = 0 });
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.down), .x = cx, .y = cy, .button = 0, .clicks = 1, .mods = 0 });
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.up), .x = cx, .y = cy, .button = 0, .clicks = 1, .mods = 0 });
    {
        const d = nowMs() + 20_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
            if (std.mem.startsWith(u8, a.titleSlice(), "ob:clicked") and std.mem.startsWith(u8, b.titleSlice(), "ob:clicked")) break;
        }
    }
    if (!std.mem.startsWith(u8, a.titleSlice(), "ob:clicked")) fail("stage ob4: the owner did not see the controlling observer's click");
    if (!std.mem.startsWith(u8, b.titleSlice(), "ob:clicked")) fail("stage ob4: the observer did not see its own click's title change");
    if (a.title_view != 1) fail("stage ob4: the owner's title event left its namespace");
    if (!b.waitInlineCenter(.{ 0x00, 0xff, 0x00 }, 15_000)) fail("stage ob4: the observer's frame did not turn green after its click");
    pass("stage ob4 a controlling observer's click changes the page for owner and observer alike");

    // ── ob4a: a chooser on the watched page is the controller's to answer ──
    {
        const both = struct {
            fn wait(one: *Client, other: *Client, which: *const u32, seq: u32, ms: i64) bool {
                const d = nowMs() + ms;
                while (which.* == seq and nowMs() < d) {
                    one.pump(50);
                    other.pump(0);
                }
                return which.* != seq;
            }
        }.wait;
        var file_buf: [96]u8 = undefined;
        const file = std.fmt.bufPrintSentinel(&file_buf, "{s}/ob-pick.txt", .{dir}, 0) catch fail("ob4a path");
        const f = c.fopen(file.ptr, "wb") orelse fail("stage ob4a: could not write the file to pick");
        _ = c.fwrite("PICK", 1, 4, f);
        _ = c.fclose(f);
        a.send(proto.UploadWatch{ .view = 1, .enabled = 1 });
        _ = a.evalWaitView(1, chooser_js, false, 15_000);
        const b0 = b.up_seq;
        b.send(proto.InputFocus{ .view = 1, .focused = 1 });
        var tries: u8 = 0;
        while (tries < 5 and b.up_seq == b0) : (tries += 1) {
            b.clickAt(1, cx, cy);
            _ = both(&b, &a, &b.up_seq, b0, 1_500);
        }
        if (b.up_seq == b0) fail("stage ob4a: the controlling observer was not told of the chooser its click opened");
        if (b.up_view != 1 or b.up_req != 0 or b.up_chooser == 0) fail("stage ob4a: the observer's chooser report names the wrong view or request");
        const picked = b.up_seq;
        b.send(proto.UploadArm{ .view = 1, .req = proto.upload_req_observer | 1, .paths = file, .chooser = b.up_chooser });
        if (!both(&b, &a, &b.up_seq, picked, 15_000)) fail("stage ob4a: the observer's pick was never answered");
        if (b.up_req != proto.upload_req_observer | 1 or b.up_outcome != proto.upload_answered) fail("stage ob4a: the page did not take the observer's pick");
        if (std.mem.indexOf(u8, a.evalWaitView(1, "document.querySelector('input').files[0].name", false, 15_000), "ob-pick.txt") == null)
            fail("stage ob4a: the page's input does not hold the picked file");

        // Without control the same chooser is the owner's alone.
        const state0 = b.ost_seq;
        b.send(proto.ObserveControl{ .view = 1, .control = 0 });
        if (!both(&b, &a, &b.ost_seq, state0, 10_000) or b.ost_control != 0) fail("stage ob4a: control was not given back");
        const a1 = a.up_seq;
        const b1 = b.up_seq;
        tries = 0;
        while (tries < 5 and a.up_seq == a1) : (tries += 1) {
            a.clickAt(1, cx, cy);
            _ = both(&a, &b, &a.up_seq, a1, 1_500);
        }
        if (a.up_seq == a1) fail("stage ob4a: the owner was not told of its own chooser");
        for (0..10) |_| b.pump(50);
        if (b.up_seq != b1) fail("stage ob4a: a read-only observer was told of a chooser");
        a.send(proto.UploadWatch{ .view = 1, .enabled = 0 });

        // Nobody asked to hear of choosers now. The engine's own would end the
        // helper, so the page must find out that none was filled and go on.
        const a2 = a.up_seq;
        _ = a.evalWaitView(1, "window.__clicks=0;document.querySelector('input').addEventListener('click',()=>window.__clicks++);1", false, 15_000);
        tries = 0;
        while (tries < 10 and std.mem.indexOf(u8, a.evalWaitView(1, "'clicks='+window.__clicks", false, 15_000), "clicks=0") != null) : (tries += 1) {
            a.clickAt(1, cx, cy);
            a.pump(200);
            b.pump(0);
        }
        if (tries == 10) fail("stage ob4a: the unwatched chooser's click never reached the page");
        for (0..10) |_| a.pump(50);
        if (a.up_seq != a2) fail("stage ob4a: a chooser was reported to a client that stopped watching");
        if (std.mem.indexOf(u8, a.evalWaitView(1, "'alive'", false, 15_000), "alive") == null) fail("stage ob4a: the page stopped after an unwatched chooser");
        const state1 = b.ost_seq;
        b.send(proto.ObserveControl{ .view = 1, .control = 1 });
        if (!both(&b, &a, &b.ost_seq, state1, 10_000) or b.ost_control != 1) fail("stage ob4a: control was not granted again");
    }
    pass("stage ob4a a controlling observer answers the watched page's file chooser, a read-only one never hears of it");

    // ── ob4b: a controlling observer pastes into, and copies from, the
    // watched page ───────────────────────────────────────────────────
    //
    // The clipboard bridge belongs to the CLIENT (a windowless CEF's own
    // clipboard is empty in every configuration this product can reach,
    // `CAP_CLIPBOARD`), so a watched page can only be pasted into if the
    // WATCHER's text reaches it and its `clipboard_read` is answered to
    // the WATCHER. Without this stage the whole Take-control path could
    // not fill in a login form, which is what it exists for.
    const clip_page = "data:text/html,<title>ob:clip</title>" ++
        "<body style='margin:0;background:%23000044'>" ++
        "<input id=i style='width:300px;height:60px;font-size:28px' oninput=\"document.title='ob:val:'+this.value\">" ++
        "<div id=s onclick=\"getSelection().selectAllChildren(this)\" " ++
        "style='position:absolute;bottom:0;left:0;width:100%25;height:80px;font-size:28px;background:%2300aa00'>OBSELECTED</div>" ++
        "<script>onload=()=>i.focus()</script></body>";
    const present_before_clip = b.obs_present_seq;
    a.send(proto.ViewCreate{ .view = 3, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
    a.send(proto.Navigate{ .view = 3, .url = clip_page });
    {
        const d = nowMs() + 20_000;
        while (b.obs_present_seq == present_before_clip and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.obs_present_seq == present_before_clip) fail("stage ob4b: A's clipboard page was not announced");
    // The announcement fires at CREATE; the input does not exist until
    // the document has run. Wait for the page, or the paste lands in a
    // blank document and the stage measures its own race.
    if (!a.waitTitle("ob:clip", 30_000)) fail("stage ob4b: the clipboard page never loaded for its owner");
    const a_view3 = b.obs_target;
    const ost_clip = b.ost_seq;
    b.send(proto.ObserveSubscribe{ .view = 3, .target = a_view3, .control = 1 });
    {
        const d = nowMs() + 15_000;
        while (b.ost_seq == ost_clip and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.ost_seq == ost_clip or b.ost_state != proto.observe_subscribed or b.ost_control != 1)
        fail("stage ob4b: the controlling subscription to the clipboard page was refused");

    // The OWNER's own paste first: the clipboard bridge itself shipped
    // without an end-to-end proof, so a failure here is the base path,
    // not the observer's.
    a.send(proto.InputFocus{ .view = 3, .focused = 1 });
    a.send(proto.InputPaste{ .view = 3, .text = .{ .s = "AOWN" } });
    {
        const d = nowMs() + 20_000;
        while (nowMs() < d) {
            a.pump(50);
            b.pump(0);
            if (std.mem.indexOf(u8, a.titleSlice(), "ob:val:AOWN") != null) break;
        }
    }
    if (std.mem.indexOf(u8, a.titleSlice(), "ob:val:AOWN") == null)
        fail("stage ob4b: the OWNER's own paste never reached its input field (the clipboard bridge itself is broken)");

    // Paste: focus as the GUI does, then push the text. The page
    // reports what its input actually received.
    b.send(proto.InputFocus{ .view = 3, .focused = 1 });
    b.send(proto.InputPaste{ .view = 3, .text = .{ .s = "OBPASTED" } });
    {
        const d = nowMs() + 20_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
            if (std.mem.indexOf(u8, a.titleSlice(), "OBPASTED") != null) break;
        }
    }
    if (std.mem.indexOf(u8, a.titleSlice(), "OBPASTED") == null)
        fail("stage ob4b: a controlling observer's paste never reached the watched page's input field");

    // Copy: the observer clicks the block that selects itself, then
    // asks for the selection. The answer must arrive under ITS alias.
    b.send(proto.InputPointer{ .view = 3, .kind = @intFromEnum(proto.PointerKind.move), .x = 160, .y = 200, .button = 0, .clicks = 0, .mods = 0 });
    b.send(proto.InputPointer{ .view = 3, .kind = @intFromEnum(proto.PointerKind.down), .x = 160, .y = 200, .button = 0, .clicks = 1, .mods = 0 });
    b.send(proto.InputPointer{ .view = 3, .kind = @intFromEnum(proto.PointerKind.up), .x = 160, .y = 200, .button = 0, .clicks = 1, .mods = 0 });
    {
        const d = nowMs() + 3_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    const clip_before = b.clip_seq;
    b.send(proto.ClipboardRead{ .view = 3, .seq = 77, .mode = @intFromEnum(proto.ClipboardMode.copy) });
    {
        const d = nowMs() + 15_000;
        while (b.clip_seq == clip_before and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.clip_seq == clip_before) fail("stage ob4b: a controlling observer's clipboard_read was never answered");
    if (b.clip_view != 3) fail("stage ob4b: the clipboard answer did not arrive under the observer's alias id");
    if (b.clip_echo != 77) fail("stage ob4b: the clipboard answer did not echo the request seq");
    if (std.mem.indexOf(u8, b.clip[0..b.clip_len], "OBSELECTED") == null)
        fail("stage ob4b: the clipboard answer did not carry the watched page's selection");
    // The owner is not disturbed by the observer's clipboard traffic.
    if (a.clip_seq != 0) fail("stage ob4b: the observer's clipboard answer was delivered to the owner as well");
    b.send(proto.ViewDestroy{ .view = 3 });
    a.send(proto.ViewDestroy{ .view = 3 });
    pass("stage ob4b a controlling observer pastes into the watched page and reads its selection back");

    // ── ob5: a new page of A is announced to B ────────────────────
    const present_before = b.obs_present_seq;
    a.send(proto.ViewCreate{ .view = 2, .w = 300, .h = 200, .scale_x1000 = 1000, .context = 0 });
    a.send(proto.Navigate{ .view = 2, .url = beta_page });
    {
        const d = nowMs() + 15_000;
        while (b.obs_present_seq == present_before and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.obs_present_seq == present_before) fail("stage ob5: A's second view was not announced");
    if (b.obs_target != a_view2 or b.obs_owner != 1) fail("stage ob5: the announcement names the wrong view or owner");
    if (b.obs_w != 300 or b.obs_h != 200) fail("stage ob5: the announcement carries the wrong geometry");
    pass("stage ob5 a page the owner opens while watched is announced to the observer");

    // ── ob6: the owner destroys a subscribed page: the alias ends ──
    const ost_sub2 = b.ost_seq;
    b.send(proto.ObserveSubscribe{ .view = 2, .target = a_view2, .control = 0 });
    {
        const d = nowMs() + 10_000;
        while (b.ost_seq == ost_sub2 and nowMs() < d) {
            b.pump(50);
            a.pump(0);
        }
    }
    if (b.ost_seq == ost_sub2 or b.ost_view != 2 or b.ost_state != proto.observe_subscribed) fail("stage ob6: the second subscription was not acknowledged");
    const ost_end = b.ost_seq;
    const gone_before = b.obs_gone_seq;
    a.send(proto.ViewDestroy{ .view = 2 });
    {
        const d = nowMs() + 10_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
            if (b.ost_seq != ost_end and b.obs_gone_seq != gone_before) break;
        }
    }
    if (b.ost_seq == ost_end or b.ost_view != 2 or b.ost_state != proto.observe_ended) fail("stage ob6: destroying the target did not end the subscription");
    if (b.obs_gone_seq == gone_before or b.obs_target != a_view2) fail("stage ob6: the destroyed page was not announced gone");
    // Alias 1 (the surviving page) is untouched: a navigation by the
    // owner still reaches the observer under it.
    a.send(proto.Navigate{ .view = 1, .url = beta_page });
    {
        const d = nowMs() + 20_000;
        while (nowMs() < d) {
            b.pump(50);
            a.pump(0);
            if (std.mem.startsWith(u8, b.titleSlice(), "ob:beta")) break;
        }
    }
    if (!std.mem.startsWith(u8, b.titleSlice(), "ob:beta") or b.title_view != 1) fail("stage ob6: the surviving alias stopped receiving the owner's navigation");
    pass("stage ob6 the owner destroying a view ends the observer's subscription and only that one");

    // ── ob7: the observer leaves; the owner's view is intact ──────
    const vw_before_leave = a.vw_seq;
    b.deinit();
    _ = c.usleep(300_000);
    {
        const d = nowMs() + 5_000;
        while (a.vw_seq == vw_before_leave and nowMs() < d) a.pump(50);
    }
    if (a.vw_seq == vw_before_leave or a.vw_watchers != 0 or a.vw_controllers != 0)
        fail("stage ob7: the owner was not told its watcher left");
    {
        var status: c_int = 0;
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) {
            g_pid = -1;
            fail("stage ob7: the engine exited when the observer left");
        }
    }
    a.send(proto.Navigate{ .view = 1, .url = gamma_page });
    if (!a.waitTitle("ob:gamma", 20_000)) fail("stage ob7: the owner's view did not survive the observer disconnecting");
    a.deinit();
    reapHelperTimeout(pid, "stage ob7 last-client exit", 30_000);
    pass("stage ob7 an observer disconnecting leaves the owner's views intact");
}

/// A byte relay between a rig `Client` and a helper whose helper-to-rig
/// direction is throttled to `rate` bytes/s through a small buffer, so
/// backpressure reaches the helper the way a bounded bridge's does (a
/// daemon that stops reading a channel whose client is backed up).
const ThrottledRelay = struct {
    up: c_int,
    down: c_int,
    /// The socketpair end the rig `Client` speaks on.
    rig_fd: c_int,
    rate: f64,
    thread: ?std.Thread = null,
    stop_flag: std.atomic.Value(bool) = .init(false),

    /// Bytes one token releases.
    const CHUNK = 4096;

    fn open(sock: [*:0]const u8, sock_len: usize, rate: f64) *ThrottledRelay {
        var sp: [2]c_int = undefined;
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0, &sp) != 0) fail("relay socketpair");
        const up = connectWithRetry(sock, sock_len);
        for ([_]c_int{ up, sp[1] }) |fd| _ = c.fcntl(fd, c.F_SETFL, c.fcntl(fd, c.F_GETFL, @as(c_int, 0)) | c.O_NONBLOCK);
        const self = std.heap.page_allocator.create(ThrottledRelay) catch fail("oom");
        self.* = .{ .up = up, .down = sp[1], .rig_fd = sp[0], .rate = rate };
        self.thread = std.Thread.spawn(.{}, ThrottledRelay.run, .{self}) catch fail("relay thread");
        return self;
    }

    fn run(self: *ThrottledRelay) void {
        var buf: [64 * 1024]u8 = undefined;
        var head: usize = 0;
        var len: usize = 0;
        var ubuf: [64 * 1024]u8 = undefined;
        var ulen: usize = 0;
        var bucket = TokenBucket.init(4, self.rate / CHUNK);
        while (!self.stop_flag.load(.acquire)) {
            const now = nowMs();
            const can_send = len > 0 and bucket.available(now);
            var fds: [2]c.struct_pollfd = .{
                .{ .fd = self.up, .events = @intCast((if (head + len < buf.len) c.POLLIN else 0) | (if (ulen > 0) c.POLLOUT else 0)), .revents = 0 },
                .{ .fd = self.down, .events = @intCast((if (ulen < ubuf.len) c.POLLIN else 0) | (if (can_send) c.POLLOUT else 0)), .revents = 0 },
            };
            const timeout: c_int = if (len > 0 and !can_send) @intCast(std.math.clamp(bucket.msUntilToken(now), 1, 50)) else 50;
            if (c.poll(&fds, fds.len, timeout) < 0) {
                if (std.c._errno().* == c.EINTR) continue;
                return;
            }
            if (fds[0].revents & (c.POLLIN | c.POLLHUP) != 0 and head + len < buf.len) {
                const n = c.read(self.up, &buf[head + len], buf.len - head - len);
                if (n == 0) return;
                if (n > 0) len += @intCast(n);
            }
            if (fds[1].revents & (c.POLLIN | c.POLLHUP) != 0 and ulen < ubuf.len) {
                const n = c.read(self.down, &ubuf[ulen], ubuf.len - ulen);
                if (n == 0) return;
                if (n > 0) ulen += @intCast(n);
            }
            if (ulen > 0) {
                const n = c.write(self.up, &ubuf, ulen);
                if (n > 0) {
                    const w: usize = @intCast(n);
                    std.mem.copyForwards(u8, ubuf[0 .. ulen - w], ubuf[w..ulen]);
                    ulen -= w;
                }
            }
            if (len > 0 and bucket.take(nowMs())) {
                const n = c.write(self.down, &buf[head], @min(len, CHUNK));
                if (n > 0) {
                    head += @intCast(n);
                    len -= @intCast(n);
                }
                if (len == 0) head = 0;
            }
            if (head != 0 and head + len == buf.len) {
                std.mem.copyForwards(u8, buf[0..len], buf[head .. head + len]);
                head = 0;
            }
        }
    }

    /// Join and close; the rig `Client` closes `rig_fd` itself.
    fn stop(self: *ThrottledRelay) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        _ = c.close(self.up);
        _ = c.close(self.down);
        std.heap.page_allocator.destroy(self);
    }
};

/// Stage enc: a page that animates photographic noise over its whole
/// surface, with a target whose colour steps through `enc_click_colors`
/// on every press.
const enc_noise_page = "data:text/html,<html><head><title>enc:noise</title><style>html,body{margin:0;overflow:hidden;background:%23000}canvas{position:fixed;left:0;top:0}%23t{position:fixed;left:20px;top:20px;width:120px;height:80px;background:%230000ff}</style></head>" ++
    "<body><canvas id=c width=640 height=400></canvas><div id=t></div><script>var k=['%23ff0000','%2300ff00','%23ffff00','%23ff00ff'],n=0;" ++
    "t.onmousedown=function(){t.style.background=k[n%254];n++;document.title='enc:click'+n};" ++
    "var x=c.getContext('2d'),d=x.createImageData(640,400),u=new Uint32Array(d.data.buffer);" ++
    "function f(){for(var i=0;i<u.length;i++)u[i]=(Math.random()*16777215)|0xff000000;x.putImageData(d,0,0);requestAnimationFrame(f)}requestAnimationFrame(f)</script></body></html>";
/// BGR of each press's colour, in page order.
const enc_click_colors = [_][3]u8{ .{ 0, 0, 0xff }, .{ 0, 0xff, 0 }, .{ 0, 0xff, 0xff }, .{ 0xff, 0, 0xff } };
/// A static page with text, so a lossy route would show.
const enc_text_page = "data:text/html,<html><head><title>enc:text</title></head><body style='margin:8px;background:%23fdfdf8;color:%23123;font:15px sans-serif'>" ++
    "<h1 style='color:%23a01010'>Encoded frames</h1><p>The quick brown fox jumps over the lazy dog. 0123456789 ABCDEFGHIJKLMNOPQRSTUVWXYZ</p>" ++
    "<p style='background:%23e0f0ff'>Lossless means every one of these pixels arrives exactly as the helper painted it.</p>" ++
    "<div style='width:200px;height:40px;background:linear-gradient(90deg,%23f00,%2300f)'></div></body></html>";
const enc_rate: f64 = 2 * 1024 * 1024;

/// Pump both clients until `b` has received nothing for `quiet_ms`.
fn encSettle(b: *Client, a: *Client, quiet_ms: i64, timeout_ms: i64) void {
    const deadline = nowMs() + timeout_ms;
    var last = b.enc_seq +% b.inline_seq;
    var since = nowMs();
    while (nowMs() < deadline) {
        b.pump(20);
        a.pump(0);
        const now_seq = b.enc_seq +% b.inline_seq;
        if (now_seq != last) {
            last = now_seq;
            since = nowMs();
        } else if (nowMs() - since >= quiet_ms) return;
    }
}

/// Pump both clients for `ms`.
fn encPump(b: *Client, a: *Client, ms: i64) void {
    const end = nowMs() + ms;
    while (nowMs() < end) {
        b.pump(10);
        a.pump(0);
    }
}

/// Press the noise page's target through `b` (a controlling observer of
/// alias 1) and return the milliseconds until `b`'s mirror shows press
/// number `press`'s colour within `tol`, or -1 past `timeout_ms`.
fn encClickLatency(b: *Client, a: *Client, press: usize, tol: u8, timeout_ms: i64) i64 {
    const x = 80;
    const y = 60;
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.move), .x = x, .y = y, .button = 0, .clicks = 0, .mods = 0 });
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.down), .x = x, .y = y, .button = 0, .clicks = 1, .mods = 0 });
    const t0 = nowMs();
    b.send(proto.InputPointer{ .view = 1, .kind = @intFromEnum(proto.PointerKind.up), .x = x, .y = y, .button = 0, .clicks = 1, .mods = 0 });
    const want = enc_click_colors[press % enc_click_colors.len];
    while (nowMs() - t0 < timeout_ms) {
        b.pump(5);
        a.pump(0);
        if (b.iw <= x or b.ih <= y) continue;
        const px = b.inlinePixel(x, y);
        var ok = true;
        for (0..3) |i| {
            if (@abs(@as(i32, px[i]) - @as(i32, want[i])) > tol) ok = false;
        }
        if (ok) return nowMs() - t0;
    }
    return -1;
}

/// Connect an observer through a throttled relay and subscribe it to
/// A's view 1 under its own alias 1 with control.
fn encObserver(gpa: std.mem.Allocator, relay: *ThrottledRelay, a: *Client, name: []const u8, comptime stage: []const u8) Client {
    var b = Client{ .gpa = gpa, .fd = relay.rig_fd };
    b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = name });
    b.send(proto.ObserveEnable{ .enable = 1 });
    b.send(proto.ObserveSubscribe{ .view = 1, .target = proto.CONN_ID_WINDOW + 1, .control = 1 });
    const d = nowMs() + 20_000;
    while (b.ost_seq == 0 and nowMs() < d) {
        b.pump(50);
        a.pump(0);
    }
    if (b.ost_seq == 0 or b.ost_state != proto.observe_subscribed) fail("stage " ++ stage ++ ": the throttled observer was not subscribed");
    return b;
}

/// Stage enc (capability "frames-encoded"): an observer behind a
/// throttled relay opts into encoded, acknowledged frames. A static text
/// page arrives EXACTLY (lossless), a noise page without a codec offered
/// is lossless only, with a codec offered it is video, and the time from
/// a click to the first frame showing its effect stays bounded; an
/// observer that never opts in still gets `frame_inline`, and the same
/// measurement on it is reported for comparison.
fn runEncodedStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/enc.sock", .{dir}, 0) catch fail("enc sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/enc-cache", .{dir}, 0) catch fail("enc cache path");
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;

    var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-enc-owner" });
    {
        const d = nowMs() + 15_000;
        while (a.ack_proto == 0 and nowMs() < d) a.pump(100);
    }
    if (!a.acks(.frames_encoded)) fail("stage enc1: hello_ack lacks the frames-encoded capability");
    a.send(proto.ViewCreate{ .view = 1, .w = 640, .h = 400, .scale_x1000 = 1000, .context = 0 });
    a.send(proto.Navigate{ .view = 1, .url = enc_text_page });
    if (!a.waitTitle("enc:text", 30_000)) fail("stage enc1: the owner's text page never loaded");

    // ── enc1: lossless-only opt-in reproduces the text page exactly ──
    const relay_b = ThrottledRelay.open(sock.ptr, sock.len, enc_rate);
    var b = encObserver(gpa, relay_b, &a, "smoke-web-enc-b", "enc1");
    b.send(proto.FrameEncode{ .view = 1, .codecs = "" });
    {
        const d = nowMs() + 20_000;
        while (b.enc_seq == 0 and nowMs() < d) {
            b.pump(20);
            a.pump(0);
        }
    }
    if (b.enc_seq == 0) fail("stage enc1: an opted-in observer received no frame_encoded");
    encSettle(&b, &a, 800, 20_000);
    if (a.fb == null) fail("stage enc1: the owner has no frame buffer to compare against");
    a.mapBuffer();
    const fb = a.fb.?;
    if (b.iw != fb.w or b.ih != fb.h) fail("stage enc1: the encoded surface is not the owner's size");
    {
        const row: usize = @as(usize, fb.w) * 4;
        var y: usize = 0;
        while (y < fb.h) : (y += 1) {
            const want = a.map[y * fb.stride ..][0..row];
            const got = b.inline_pix[y * row ..][0..row];
            if (!std.mem.eql(u8, want, got)) {
                const xi = std.mem.indexOfDiff(u8, want, got).? / 4;
                std.debug.print("smoke-web: enc1 first differing pixel at {d},{d}\n", .{ xi, y });
                fail("stage enc1: the lossless encoded page differs from the helper's pixels");
            }
        }
    }
    if (b.enc_video_parts != 0) fail("stage enc1: a lossless-only observer received a video tile");
    pass("stage enc1 an observer opted into lossless encoded frames reproduces the helper's pixels exactly");

    // ── enc2: noise with no codec offered stays lossless ──────────────
    a.send(proto.Navigate{ .view = 1, .url = enc_noise_page });
    if (!a.waitTitle("enc:noise", 30_000)) fail("stage enc2: the owner's noise page never loaded");
    const seq2 = b.enc_seq;
    encPump(&b, &a, 2500);
    const frames_lossless = b.enc_seq - seq2;
    if (frames_lossless < 2) fail("stage enc2: the animating page produced no encoded frames through the relay");
    if (b.enc_video_parts != 0) fail("stage enc2: a lossless-only observer received a video tile");
    const lat_lossless = encClickLatency(&b, &a, 0, 8, 30_000);
    pass("stage enc2 with no codec offered the animating page arrives as lossless regions only");

    // ── enc3: a codec offered: video tiles, and a bounded click latency ──
    var lat_video: i64 = -1;
    var frames_video: u32 = 0;
    if (vcodec.canEncode(.h264) and vcodec.canDecode(.h264)) {
        b.send(proto.FrameEncode{ .view = 1, .codecs = &.{@intFromEnum(vcodec.Codec.h264)} });
        {
            const d = nowMs() + 15_000;
            while (b.enc_video_parts == 0 and nowMs() < d) {
                b.pump(10);
                a.pump(0);
            }
        }
        if (b.enc_video_parts == 0) fail("stage enc3: the hot photographic page produced no video tile with h264 offered");
        const seq3 = b.enc_seq;
        encPump(&b, &a, 2500);
        frames_video = b.enc_seq - seq3;
        lat_video = encClickLatency(&b, &a, 1, 70, 30_000);
        std.debug.print("smoke-web: enc3 video tiles {d}, dropped {d}\n", .{ b.enc_video_parts, b.enc_dropped });
        if (lat_video < 0 or lat_video > 1000) {
            std.debug.print("smoke-web: enc3 click-to-pixels {d} ms\n", .{lat_video});
            fail("stage enc3: the click took longer than 1s to show through a 2 MiB/s link with encoded frames");
        }
        pass("stage enc3 with h264 offered the noise page streams video tiles and a click shows within 1s at 2 MiB/s");
    } else say("smoke-web: SKIP stage enc3 (no loadable x264/libavcodec here; the video route is unexercised)");

    // ── enc4: an observer that never opts in still gets frame_inline ──
    b.send(proto.ViewDestroy{ .view = 1 });
    encPump(&b, &a, 300);
    const relay_c = ThrottledRelay.open(sock.ptr, sock.len, enc_rate);
    var cl = encObserver(gpa, relay_c, &a, "smoke-web-enc-legacy", "enc4");
    {
        const d = nowMs() + 20_000;
        while (cl.inline_seq == 0 and nowMs() < d) {
            cl.pump(20);
            a.pump(0);
        }
    }
    if (cl.inline_seq == 0) fail("stage enc4: an observer that never opted in received no frame_inline");
    const seq4 = cl.inline_seq;
    encPump(&cl, &a, 2500);
    const legacy_msgs = cl.inline_seq - seq4;
    const lat_legacy = encClickLatency(&cl, &a, 2, 8, 30_000);
    if (cl.enc_seq != 0) fail("stage enc4: an observer that never opted in received frame_encoded");
    pass("stage enc4 an observer that never opts in still receives frame_inline");

    std.debug.print(
        "smoke-web: enc click-to-pixels at {d} KiB/s on a 640x400 noise page: encoded+video {d} ms ({d} frames/2.5s), encoded lossless {d} ms ({d} frames/2.5s), legacy frame_inline {d} ms ({d} messages/2.5s)\n",
        .{ @as(u32, @intFromFloat(enc_rate / 1024)), lat_video, frames_video, lat_lossless, frames_lossless, lat_legacy, legacy_msgs },
    );

    cl.deinit();
    relay_c.stop();
    b.deinit();
    relay_b.stop();
    a.deinit();
    reapHelperTimeout(pid, "stage enc last-client exit", 30_000);
}

/// Spawn a helper with an explicit argv tail — the flush/linger stages
/// need three extra tokens (`--ozone-platform=headless --linger-ms N`),
/// which outgrows spawnHelper's two optional slots.
fn spawnHelperArgs(exe: [*:0]const u8, sock: [*:0]const u8, cache: [*:0]const u8, tail: []const [*:0]const u8) c.pid_t {
    const pid = c.fork();
    if (pid < 0) fail("fork");
    if (pid != 0) return pid;
    _ = c.setenv("SKETERM_WEB_GPU", "0", 1);
    scrubProxyEnv();
    var vec: [12:null]?[*:0]const u8 = @splat(null);
    var n: usize = 0;
    for ([_][*:0]const u8{ exe, "--socket", sock, "--cache-dir", cache }) |a| {
        vec[n] = a;
        n += 1;
    }
    for (tail) |a| {
        vec[n] = a;
        n += 1;
    }
    _ = c.execv(exe, @ptrCast(@constCast(&vec)));
    c._exit(127);
    unreachable;
}

/// View 1 in `ctx_id`, navigated to `url`, waiting for a title with
/// `prefix`. A refusal fails the stage, also in a profile whose helper was
/// SIGKILLed with it open: a profile that opens slowly is waited for.
fn openInProfile(cl: *Client, ctx_id: u32, url: []const u8, prefix: []const u8, comptime what: []const u8) void {
    const fail_seq = cl.view_create_fail_seq;
    cl.send(proto.ViewCreate{ .view = 1, .w = 320, .h = 240, .scale_x1000 = 1000, .context = ctx_id });
    cl.send(proto.Navigate{ .view = 1, .url = url });
    const d = nowMs() + 20_000;
    while (nowMs() < d) {
        cl.pump(50);
        if (std.mem.startsWith(u8, cl.titleSlice(), prefix)) return;
        if (cl.view_create_fail_seq != fail_seq) {
            std.debug.print("smoke-web: {s}: refused: \"{s}\"\n", .{ what, cl.view_create_fail_reason[0..cl.view_create_fail_reason_len] });
            fail(what ++ ": the browser was refused");
        }
    }
    fail(what ++ ": the page never reached its title");
}

/// A saved profile whose opening this rig holds back: the engine reads the
/// profile's settings first, and they are a pipe nobody wrote to yet. So
/// the opening is the engine's own, only slow, with no switch in the
/// helper for it.
const SlowProfile = struct {
    path: [160:0]u8 = undefined,
    fd: c_int = -1,

    /// Before the profile is asked for. `dir_name` is the helper's own
    /// `<name>-<id>`.
    fn prepare(self: *SlowProfile, cache: []const u8, dir_name: []const u8) void {
        const dir = std.fmt.bufPrintSentinel(&self.path, "{s}/{s}", .{ cache, dir_name }, 0) catch fail("slow profile path");
        mkdirZ(dir);
        const file = std.fmt.bufPrintSentinel(&self.path, "{s}/{s}/Preferences", .{ cache, dir_name }, 0) catch fail("slow profile path");
        if (c.mkfifo(file.ptr, 0o600) != 0) fail("slow profile: mkfifo");
    }

    /// The pipe opens for writing only once the engine is reading it.
    fn waitReading(self: *SlowProfile, cl: *Client, comptime what: []const u8) void {
        const deadline = nowMs() + 10_000;
        while (true) {
            self.fd = c.open(@as([*:0]const u8, &self.path), c.O_WRONLY | c.O_NONBLOCK | c.O_CLOEXEC);
            if (self.fd >= 0) return;
            if (nowMs() > deadline) fail(what ++ ": the engine never read the profile's settings, so nothing holds it back");
            cl.pump(10);
        }
    }

    fn release(self: *SlowProfile) void {
        if (c.write(self.fd, "{}", 2) != 2) fail("slow profile: write");
        _ = c.close(self.fd);
        self.fd = -1;
    }
};

/// A saved profile that opens slowly holds up its own views and nothing
/// else: another view of the same client and another client's are served
/// meanwhile. The view opens when the profile does, however long that took
/// within ten seconds, and after them it is refused with the cause.
fn runSlowProfileStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/sp.sock", .{dir}, 0) catch fail("stage sp sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/sp-cache", .{dir}, 0) catch fail("stage sp cache path");
    mkdirZ(cache);
    var slow: SlowProfile = .{};
    slow.prepare(cache, "slow-5");
    var stuck: SlowProfile = .{};
    stuck.prepare(cache, "stuck-6");

    const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &.{"--ozone-platform=headless"});
    g_pid = pid;
    var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-sp-a" });
    if (!a.waitSeq(&a.ack_proto, 0, 15_000)) fail("stage sp: handshake");
    var b = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
    b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-sp-b" });
    if (!b.waitSeq(&b.ack_proto, 0, 15_000)) fail("stage sp: second handshake");

    const Rig = struct {
        fn open(client: *Client, view: u32, context: u32, title: []const u8) void {
            var buf: [96]u8 = undefined;
            client.send(proto.ViewCreate{ .view = view, .w = 320, .h = 240, .scale_x1000 = 1000, .context = context });
            client.send(proto.Navigate{ .view = view, .url = std.fmt.bufPrint(&buf, "data:text/html,<title>{s}</title>", .{title}) catch unreachable });
        }
    };
    const t0 = nowMs();
    a.send(proto.ContextCreate{ .id = 5, .ephemeral = 0, .name = "slow", .proxy = "" });
    Rig.open(&a, 1, 5, "sp:slow");
    a.send(proto.ContextCreate{ .id = 6, .ephemeral = 0, .name = "stuck", .proxy = "" });
    Rig.open(&a, 2, 6, "sp:stuck");
    Rig.open(&a, 3, 0, "sp:same client");
    Rig.open(&b, 1, 0, "sp:other client");
    if (!a.waitTitle("sp:same client", 10_000)) fail("stage sp: a view was not served while another one's profile was opening");
    const same_ms = nowMs() - t0;
    if (!b.waitTitle("sp:other client", 10_000)) fail("stage sp: another client was not served while a profile was opening");
    const other_ms = nowMs() - t0;
    slow.waitReading(&a, "stage sp");
    stuck.waitReading(&a, "stage sp");

    // Well past what a blind retry used to allow.
    while (nowMs() < t0 + 4_000) a.pump(50);
    if (a.view_create_fail_seq != 0) {
        std.debug.print("smoke-web: stage sp: \"{s}\"\n", .{a.view_create_fail_reason[0..a.view_create_fail_reason_len]});
        fail("stage sp: a view was refused while its profile was still opening");
    }
    slow.release();
    const released = nowMs();
    if (!a.waitTitle("sp:slow", 10_000)) fail("stage sp: the view did not open when its profile did");
    std.debug.print("smoke-web: MEASURED stage sp: while a profile opens the same client's other view took {d} ms and another client's {d} ms; the waiting view had its page {d} ms after the profile was let go\n", .{ same_ms, other_ms, nowMs() - released });
    pass("stage sp a slow profile holds up its own view only, which opens when the profile does");

    if (!a.waitSeq(&a.view_create_fail_seq, 0, 12_000)) fail("stage sp: a view whose profile never opens was never answered");
    const refused_ms = nowMs() - t0;
    const reason = a.view_create_fail_reason[0..a.view_create_fail_reason_len];
    if (a.view_create_fail_view != 2 or a.view_create_fail_context != 6 or !std.mem.eql(u8, reason, "the saved profile was still opening after 10 s")) {
        std.debug.print("smoke-web: stage sp: view {d} \"{s}\"\n", .{ a.view_create_fail_view, reason });
        fail("stage sp: the refusal does not name its cause");
    }
    if (refused_ms < 9_500 or refused_ms > 12_000) fail("stage sp: a view waits ten seconds for its profile");
    stuck.release();
    Rig.open(&a, 4, 6, "sp:late");
    if (!a.waitTitle("sp:late", 10_000)) fail("stage sp: a profile that opened late does not serve a new view");
    pass("stage sp a view whose profile does not open is refused after ten seconds, naming the cause");

    b.teardown_allow_close = true;
    b.deinit();
    a.deinit();
    reapHelperTimeout(pid, "stage sp teardown", 30_000);
}

/// Flush + linger (capabilities "flush-store" and `--linger-ms`, the
/// broker-owned lifecycle): an explicit flush makes a persistent jar
/// survive a kill -9 INSIDE Chromium's ~30s commit window; a lingering
/// engine survives its last client, serves a successor the same live
/// jar, and its TTL reap is the graceful drain (proven by the cookie
/// being on disk afterwards with no explicit flush in between).
fn runFlushLingerStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/fl.sock", .{dir}, 0) catch fail("fl sock path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/fl-cache", .{dir}, 0) catch fail("fl cache path");

    var http = HttpProbe{ .body = jar_page };
    if (!http.start()) fail("stage fl: could not start the loopback http probe");
    defer http.shutdown();
    var set_buf: [72]u8 = undefined;
    const set_url = std.fmt.bufPrint(&set_buf, "http://127.0.0.1:{d}/?set", .{http.lis.port}) catch unreachable;
    var plain_buf: [72]u8 = undefined;
    const plain_url = std.fmt.bufPrint(&plain_buf, "http://127.0.0.1:{d}/?plain", .{http.lis.port}) catch unreachable;

    const ctx_id: u32 = 5;

    // ── fl1: explicit flush beats kill -9 ─────────────────────────
    {
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &.{"--ozone-platform=headless"});
        g_pid = pid;
        var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fl-a" });
        {
            const d = nowMs() + 15_000;
            while (a.ack_proto == 0 and nowMs() < d) a.pump(100);
        }
        if (a.ack_proto != proto.PROTO_VERSION) fail("stage fl1: no hello_ack");
        if (!a.acks(.flush)) fail("stage fl1: hello_ack lacks the flush-store capability");
        a.send(proto.ContextCreate{ .id = ctx_id, .ephemeral = 0, .name = "flushdemo", .proxy = "" });
        openInProfile(&a, ctx_id, set_url, "jarA:", "stage fl1");
        if (std.mem.indexOf(u8, a.titleSlice(), jar_cookie) == null)
            fail("stage fl1: the persistent context could not store its cookie");

        const seq = a.flushed_seq;
        a.send(proto.FlushReq{ .token = 77 });
        if (!a.waitSeq(&a.flushed_seq, seq, 15_000)) fail("stage fl1: flush_req was never answered");
        if (a.last_flush_token != 77) fail("stage fl1: ev_flushed carried the wrong token");

        // The kill lands seconds after the write — squarely inside the
        // ~30s window Phase 0 measured cookies being LOST in without a
        // flush. Survival here is the flush frame working.
        _ = c.kill(pid, c.SIGKILL);
        var status: c_int = 0;
        _ = c.waitpid(pid, &status, 0);
        g_pid = -1;
        a.teardown_allow_close = true;
        a.deinit();
    }
    pass("stage fl1 explicit flush answered, engine killed -9 inside the commit window");

    // ── fl2: the flushed jar came back from disk ──────────────────
    {
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &.{"--ozone-platform=headless"});
        g_pid = pid;
        var b = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fl-b" });
        {
            const d = nowMs() + 15_000;
            while (b.ack_proto == 0 and nowMs() < d) b.pump(100);
        }
        if (b.ack_proto != proto.PROTO_VERSION) fail("stage fl2: no hello_ack");
        b.send(proto.ContextCreate{ .id = ctx_id, .ephemeral = 0, .name = "flushdemo", .proxy = "" });
        openInProfile(&b, ctx_id, plain_url, "jarB:", "stage fl2");
        if (std.mem.indexOf(u8, b.titleSlice(), jar_cookie) == null) {
            std.debug.print("smoke-web: post-kill title was \"{s}\"\n", .{b.titleSlice()});
            fail("stage fl2: the flushed cookie did not survive kill -9 (flush_store did not reach disk)");
        }
        b.deinit();
        reapHelperTimeout(pid, "stage fl2 teardown", 30_000);
    }
    pass("stage fl2 the flushed cookie survived kill -9");

    // ── fl3: linger — the engine outlives its last client ─────────
    const lingered: c.pid_t = blk: {
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &.{ "--ozone-platform=headless", "--linger-ms", "6000" });
        g_pid = pid;
        var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fl-c" });
        {
            const d = nowMs() + 15_000;
            while (a.ack_proto == 0 and nowMs() < d) a.pump(100);
        }
        if (a.ack_proto != proto.PROTO_VERSION) fail("stage fl3: no hello_ack");
        a.send(proto.ContextCreate{ .id = ctx_id, .ephemeral = 0, .name = "flushdemo", .proxy = "" });
        openInProfile(&a, ctx_id, set_url, "jarA:", "stage fl3");
        a.teardown_allow_close = true;
        a.deinit();

        // Last client gone; a lingering engine must NOT exit.
        _ = c.usleep(700_000);
        var status: c_int = 0;
        if (c.waitpid(pid, &status, c.WNOHANG) == pid) {
            g_pid = -1;
            fail("stage fl3: the engine exited with its last client despite --linger-ms");
        }

        // A successor inside the window gets the same LIVE jar.
        var b = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fl-d" });
        {
            const d = nowMs() + 15_000;
            while (b.ack_proto == 0 and nowMs() < d) b.pump(100);
        }
        if (b.ack_proto != proto.PROTO_VERSION) fail("stage fl3: the lingering engine refused a successor client");
        b.send(proto.ContextCreate{ .id = ctx_id, .ephemeral = 0, .name = "flushdemo", .proxy = "" });
        openInProfile(&b, ctx_id, plain_url, "jarB:", "stage fl3 successor");
        if (std.mem.indexOf(u8, b.titleSlice(), jar_cookie) == null)
            fail("stage fl3: the successor did not see the lingering engine's live jar");
        b.teardown_allow_close = true;
        b.deinit();
        break :blk pid;
    };
    pass("stage fl3 the engine lingered past its last client and served a successor the same jar");

    // ── fl4: the TTL reap is graceful and flushes ─────────────────
    // Nobody reconnects; the engine must exit ON ITS OWN within the
    // linger window plus the drain budget, through the clean path.
    {
        // Linger window (6s) + the server's 5s drain budget + slack.
        const deadline = nowMs() + 6_000 + 5_000 + 10_000;
        var status: c_int = 0;
        var reaped = false;
        while (nowMs() < deadline) {
            if (c.waitpid(lingered, &status, c.WNOHANG) == lingered) {
                reaped = true;
                break;
            }
            _ = c.usleep(100_000);
        }
        g_pid = -1;
        if (!reaped) {
            _ = c.kill(lingered, c.SIGKILL);
            _ = c.waitpid(lingered, &status, 0);
            fail("stage fl4: the lingering engine never reaped itself after its TTL");
        }
        if (status & 0x7f != 0)
            std.debug.print("smoke-web: NOTE stage fl4: TTL reap exited on signal {d} (CEF shutdown artifact)\n", .{status & 0x7f});

        // The reap ran cef_shutdown (or the entry flush): fl3's cookie
        // must be on disk with no explicit flush ever sent for it.
        const pid = spawnHelperArgs(exe, sock.ptr, cache.ptr, &.{"--ozone-platform=headless"});
        g_pid = pid;
        var d2 = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };
        d2.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-fl-e" });
        {
            const d = nowMs() + 15_000;
            while (d2.ack_proto == 0 and nowMs() < d) d2.pump(100);
        }
        if (d2.ack_proto != proto.PROTO_VERSION) fail("stage fl4: no hello_ack after the TTL reap");
        d2.send(proto.ContextCreate{ .id = ctx_id, .ephemeral = 0, .name = "flushdemo", .proxy = "" });
        openInProfile(&d2, ctx_id, plain_url, "jarB:", "stage fl4");
        if (std.mem.indexOf(u8, d2.titleSlice(), jar_cookie) == null)
            fail("stage fl4: the TTL reap lost the jar (the reap was not the graceful path)");
        d2.deinit();
        reapHelperTimeout(pid, "stage fl4 teardown", 30_000);
    }
    pass("stage fl4 the TTL reap was graceful: the jar survived with no explicit flush");
}

// ── Stage 42: cross-instance cookie synchronisation ─────────────────
//
// TWO REAL HELPERS with SEPARATE `--cache-dir`s, i.e. two profiles and
// two jars — the shape sketerm runs when it puts one helper on each
// network route. This rig plays the part the GUI will play: it
// subscribes to both, and forwards a change observed on one as a
// `cookie_apply` to the other.
//
// What it measures, in order:
//   a. a `Set-Cookie` RESPONSE HEADER in A reaches B with every
//      attribute intact, HttpOnly included;
//   b. a `document.cookie` write in A reaches B — and WHICH observer
//      carried it, printed either way, because that is the coverage
//      question this feature turns on;
//   c. a script-side deletion reaches B;
//   d. with forwarding turned on in BOTH directions, the traffic
//      CONVERGES instead of ping-ponging;
//   e. an HttpOnly cookie is still HttpOnly after the round trip, and
//      so is every other attribute, measured on a synthetic cookie
//      that sets each one to a non-default value;
//   f. the dump PAGES a jar bigger than one page instead of truncating
//      it or building one enormous frame.
/// The second helper of stage 42, killed by EXACT pid like the first.
var g_pid_b: c.pid_t = -1;

fn pumpBoth(a: *Client, b: *Client, ms: c_int) void {
    a.pump(ms);
    b.pump(0);
}

/// Pump both connections until `pred` or the deadline.
fn waitBoth(a: *Client, b: *Client, timeout_ms: i64, ctx: anytype, pred: *const fn (@TypeOf(ctx)) bool) bool {
    const deadline = nowMs() + timeout_ms;
    while (true) {
        if (pred(ctx)) return true;
        if (nowMs() > deadline) return false;
        pumpBoth(a, b, 25);
    }
}

/// Hand one observed change to the other instance and wait for the
/// correlated answer. Returns false when the apply was refused.
fn forwardChange(from: *Client, to: *Client, ck: *const CkCookie, req: u32) bool {
    const st = to.ck.?;
    const seq = st.apply_seq;
    to.send(proto.CookieApply{
        .req = req,
        .context = 0,
        .remove = ck.removed,
        .url = ck.urlSlice(),
        .cookie = ck.wire(),
    });
    const Ctx = struct { st: *CkState, seq: u32 };
    var wc = Ctx{ .st = st, .seq = seq };
    const ok = waitBoth(from, to, 15_000, &wc, struct {
        fn f(x: *Ctx) bool {
            return x.st.apply_seq > x.seq;
        }
    }.f);
    if (!ok) return false;
    if (st.apply_req != req) fail("stage 42: ev_cookie_apply_done echoed the wrong request id");
    return st.apply_ok != 0;
}

/// One full dump of a context, following the cursor to the end.
/// Returns the number of PAGES it took, so the paging assertion has
/// something to check besides the contents.
fn dumpAll(a: *Client, b: *Client, target: *Client, req_base: u32, out: *std.ArrayList(CkCookie), gpa: std.mem.Allocator) u32 {
    const st = target.ck.?;
    out.clearRetainingCapacity();
    var cursor: u32 = 0;
    var pages: u32 = 0;
    while (true) {
        const seq = st.dump_seq;
        target.send(proto.CookieDumpReq{ .req = req_base + pages, .context = 0, .cursor = cursor });
        const Ctx = struct { st: *CkState, seq: u32 };
        var wc = Ctx{ .st = st, .seq = seq };
        if (!waitBoth(a, b, 15_000, &wc, struct {
            fn f(x: *Ctx) bool {
                return x.st.dump_seq > x.seq;
            }
        }.f)) fail("stage 42: a cookie_dump_req was never answered");
        if (st.dump_ok == 0) fail("stage 42: the cookie store could not be dumped");
        pages += 1;
        for (st.dump[0..st.dump_n]) |e| out.append(gpa, e) catch fail("stage 42: dump out of memory");
        if (st.dump_more == 0) break;
        if (st.dump_next == cursor) fail("stage 42: the dump cursor did not advance but claimed more");
        cursor = st.dump_next;
        if (pages > 64) fail("stage 42: the dump never terminated");
    }
    return pages;
}

fn findCookie(list: []const CkCookie, name: []const u8) ?*const CkCookie {
    for (list) |*e| {
        if (std.mem.eql(u8, e.nameSlice(), name)) return e;
    }
    return null;
}

fn runCookieSyncStage(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    var sock_a_buf: [96]u8 = undefined;
    var sock_b_buf: [96]u8 = undefined;
    const sock_a = std.fmt.bufPrintSentinel(&sock_a_buf, "{s}/cka.sock", .{dir}, 0) catch fail("stage 42 socket path");
    const sock_b = std.fmt.bufPrintSentinel(&sock_b_buf, "{s}/ckb.sock", .{dir}, 0) catch fail("stage 42 socket path");
    var cache_a_buf: [128]u8 = undefined;
    var cache_b_buf: [128]u8 = undefined;
    // SEPARATE profile directories: two jars is the whole premise.
    const cache_a = std.fmt.bufPrintSentinel(&cache_a_buf, "{s}/cache-cka", .{dir}, 0) catch fail("stage 42 cache path");
    const cache_b = std.fmt.bufPrintSentinel(&cache_b_buf, "{s}/cache-ckb", .{dir}, 0) catch fail("stage 42 cache path");

    // 1500ms rather than the 3s default: fast enough that the whole
    // stage runs in seconds, slow enough that a Set-Cookie header is
    // reliably attributed to the HEADER observer instead of racing the
    // reconcile that would also have found it. `SKETERM_SMOKE_CK_MS`
    // pushes it out of the way entirely, which is how the coverage
    // measurement in 42b was taken: with the reconcile at 600s, 42a
    // still passes and 42b finds NOTHING, which is the proof that
    // `can_save_cookie` sees response headers and not script writes.
    _ = c.setenv("SKETERM_WEB_COOKIE_SYNC_MS", c.getenv("SKETERM_SMOKE_CK_MS") orelse "1500", 1);
    const pid_a = spawnHelperArgs(exe, sock_a.ptr, cache_a.ptr, &.{"--ozone-platform=headless"});
    g_pid = pid_a;
    const pid_b = spawnHelperArgs(exe, sock_b.ptr, cache_b.ptr, &.{"--ozone-platform=headless"});
    g_pid_b = pid_b;
    _ = unsetEnv("SKETERM_WEB_COOKIE_SYNC_MS");

    var st_a = gpa.create(CkState) catch fail("stage 42: out of memory");
    defer gpa.destroy(st_a);
    var st_b = gpa.create(CkState) catch fail("stage 42: out of memory");
    defer gpa.destroy(st_b);
    st_a.* = .{};
    st_b.* = .{};

    var a = Client{ .gpa = gpa, .fd = connectWithRetry(sock_a.ptr, sock_a.len), .ck = st_a };
    // connectWithRetry watches g_pid; B is up by now or never.
    var b = Client{ .gpa = gpa, .fd = connectWithRetry(sock_b.ptr, sock_b.len), .ck = st_b };

    a.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-cksync-a" });
    b.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-cksync-b" });
    {
        const d = nowMs() + 25_000;
        while ((a.ack_proto == 0 or b.ack_proto == 0) and nowMs() < d) pumpBoth(&a, &b, 100);
    }
    if (a.ack_proto != proto.PROTO_VERSION or b.ack_proto != proto.PROTO_VERSION)
        fail("stage 42 cookie sync: one of the two helpers never answered hello");
    if (!a.acks(.cookie_sync) or !b.acks(.cookie_sync))
        fail("stage 42 cookie sync: hello_ack lacks the cookie-sync capability");

    var http = HttpProbe{ .cookie_router = true };
    if (!http.start()) fail("stage 42 cookie sync: could not start the loopback HTTP probe");
    defer http.shutdown();

    a.send(proto.CookieSyncEnable{ .enable = 1 });
    b.send(proto.CookieSyncEnable{ .enable = 1 });
    a.send(proto.ViewCreate{ .view = sync_view_a, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });

    // ── 41a: a Set-Cookie response header in A ────────────────────
    var url_buf: [96]u8 = undefined;
    const hdr_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/hdr", .{http.lis.port}) catch unreachable;
    a.send(proto.Navigate{ .view = sync_view_a, .url = hdr_url });
    if (!waitBoth(&a, &b, 25_000, st_a, struct {
        fn f(x: *CkState) bool {
            return x.lastChange(sync_hdr_cookie) != null;
        }
    }.f)) fail("stage 42a: instance A never observed its own Set-Cookie header");
    const hdr_change = st_a.lastChange(sync_hdr_cookie).?;
    if (hdr_change.cause != @intFromEnum(proto.CookieCause.response_header)) {
        std.debug.print("smoke-web: stage 42a cause was {d}\n", .{hdr_change.cause});
        fail("stage 42a: a Set-Cookie header was not attributed to the header observer");
    }
    if (!std.mem.eql(u8, hdr_change.valueSlice(), sync_hdr_value))
        fail("stage 42a: the observed value is not what the header set");
    if (hdr_change.flags & proto.cookie_httponly == 0)
        fail("stage 42a: HttpOnly was lost on the way out of the engine");
    if (hdr_change.same_site != @intFromEnum(proto.SameSite.strict))
        fail("stage 42a: SameSite=Strict was lost on the way out of the engine");
    if (hdr_change.expires_ms == 0 or hdr_change.flags & proto.cookie_session != 0)
        fail("stage 42a: a Max-Age cookie was observed as a session cookie");
    if (!forwardChange(&a, &b, hdr_change, 4101))
        fail("stage 42a: instance B refused the forwarded header cookie");

    var got: std.ArrayList(CkCookie) = .empty;
    defer got.deinit(gpa);
    _ = dumpAll(&a, &b, &b, 4110, &got, gpa);
    const in_b = findCookie(got.items, sync_hdr_cookie) orelse
        fail("stage 42a: the header cookie never reached instance B's jar");
    if (!std.mem.eql(u8, in_b.valueSlice(), sync_hdr_value))
        fail("stage 42a: the value changed crossing between instances");
    // (e): the security-relevant attributes, on the far side.
    if (in_b.flags & proto.cookie_httponly == 0)
        fail("stage 42e: an HttpOnly cookie stopped being HttpOnly after the round trip");
    if (in_b.same_site != @intFromEnum(proto.SameSite.strict))
        fail("stage 42e: SameSite=Strict was dropped in the round trip");
    if (in_b.expires_ms != hdr_change.expires_ms)
        fail("stage 42e: the expiry changed in the round trip (a persistent cookie would become a session cookie)");
    pass("stage 42a Set-Cookie header observed in A, applied to B with value, HttpOnly, SameSite and expiry intact");

    // ── 41b: document.cookie, and WHICH observer sees it ──────────
    //
    // This is the measurement the feature turns on. `can_save_cookie`
    // is a filter on cookies carried BY REQUESTS; a `document.cookie`
    // write never touches the network stack, so the expectation is
    // that only the reconcile sees it. Whatever actually happens is
    // reported rather than assumed.
    const js_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/js", .{http.lis.port}) catch unreachable;
    a.send(proto.Navigate{ .view = sync_view_a, .url = js_url });
    if (!waitBoth(&a, &b, 25_000, st_a, struct {
        fn f(x: *CkState) bool {
            return x.lastChange(sync_js_cookie) != null;
        }
    }.f)) fail("stage 42b: a document.cookie write reached NEITHER observer — the JS gap is not covered");
    const js_change = st_a.lastChange(sync_js_cookie).?;
    switch (@as(proto.CookieCause, @enumFromInt(js_change.cause))) {
        .response_header => say("smoke-web: stage 42b MEASURED: can_save_cookie DOES fire for document.cookie on this CEF"),
        .reconcile => say("smoke-web: stage 42b MEASURED: can_save_cookie does NOT fire for document.cookie; the reconcile covered it"),
        else => fail("stage 42b: the change arrived under an unknown cause"),
    }
    if (!std.mem.eql(u8, js_change.valueSlice(), sync_js_value))
        fail("stage 42b: the script-set value was not observed correctly");
    if (!forwardChange(&a, &b, js_change, 4102))
        fail("stage 42b: instance B refused the forwarded script-set cookie");
    _ = dumpAll(&a, &b, &b, 4120, &got, gpa);
    if (findCookie(got.items, sync_js_cookie) == null)
        fail("stage 42b: the script-set cookie never reached instance B's jar");
    pass("stage 42b document.cookie write in A reached B");

    // ── 41c: deletion propagates ──────────────────────────────────
    const del_seq = st_a.seq;
    const del_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/del", .{http.lis.port}) catch unreachable;
    a.send(proto.Navigate{ .view = sync_view_a, .url = del_url });
    const DelCtx = struct { st: *CkState, from: u32 };
    var dc = DelCtx{ .st = st_a, .from = del_seq };
    if (!waitBoth(&a, &b, 25_000, &dc, struct {
        fn f(x: *DelCtx) bool {
            if (x.st.seq <= x.from) return false;
            const e = x.st.lastChange(sync_js_cookie) orelse return false;
            return e.removed != 0;
        }
    }.f)) fail("stage 42c: a script-side deletion was never observed (no observer covers deletion)");
    const del_change = st_a.lastChange(sync_js_cookie).?;
    if (del_change.cause != @intFromEnum(proto.CookieCause.reconcile))
        say("smoke-web: stage 42c NOTE: the deletion was attributed to the header observer");
    if (!forwardChange(&a, &b, del_change, 4103))
        fail("stage 42c: instance B refused the forwarded deletion");
    _ = dumpAll(&a, &b, &b, 4130, &got, gpa);
    if (findCookie(got.items, sync_js_cookie) != null)
        fail("stage 42c: the deleted cookie is still in instance B's jar");
    pass("stage 42c a script-side deletion in A removed the cookie in B");

    // ── 41e: every attribute, at a non-default value ──────────────
    //
    // Applied rather than served, because the attribute matrix needs a
    // Secure cookie and an https origin — which a loopback HTTP
    // fixture cannot provide and which no engine will store off one.
    const expires = syncAttrExpiresMs();
    const attr = proto.SyncCookie{
        .name = sync_attr_cookie,
        .value = sync_attr_value,
        .domain = sync_attr_domain,
        .path = sync_attr_path,
        .flags = proto.cookie_secure | proto.cookie_httponly,
        .same_site = @intFromEnum(proto.SameSite.strict),
        .priority = @intFromEnum(proto.CookiePriority.high),
        .creation_ms = 1_600_000_000_000,
        .last_access_ms = 1_600_000_100_000,
        .expires_ms = expires,
    };
    {
        const seq = st_b.apply_seq;
        b.send(proto.CookieApply{
            .req = 4104,
            .context = 0,
            .remove = 0,
            .url = sync_attr_url,
            .cookie = attr,
        });
        const Ctx = struct { st: *CkState, seq: u32 };
        var wc = Ctx{ .st = st_b, .seq = seq };
        if (!waitBoth(&a, &b, 15_000, &wc, struct {
            fn f(x: *Ctx) bool {
                return x.st.apply_seq > x.seq;
            }
        }.f)) fail("stage 42e: the attribute-matrix apply was never answered");
        if (st_b.apply_ok == 0) {
            std.debug.print("smoke-web: stage 42e apply said \"{s}\"\n", .{st_b.apply_reason[0..st_b.apply_reason_len]});
            fail("stage 42e: the engine refused a fully-specified cookie");
        }
    }
    _ = dumpAll(&a, &b, &b, 4140, &got, gpa);
    const back = findCookie(got.items, sync_attr_cookie) orelse
        fail("stage 42e: the fully-specified cookie is not in the jar it was written to");
    var lost: [512]u8 = undefined;
    var lost_len: usize = 0;
    const note = struct {
        fn f(buf: []u8, len: *usize, what: []const u8) void {
            if (len.* + what.len + 1 > buf.len) return;
            if (len.* != 0) {
                buf[len.*] = ',';
                len.* += 1;
            }
            @memcpy(buf[len.*..][0..what.len], what);
            len.* += what.len;
        }
    }.f;
    if (!std.mem.eql(u8, back.valueSlice(), sync_attr_value)) note(&lost, &lost_len, "value");
    if (back.flags & proto.cookie_secure == 0) note(&lost, &lost_len, "secure");
    if (back.flags & proto.cookie_httponly == 0) note(&lost, &lost_len, "httponly");
    if (back.same_site != @intFromEnum(proto.SameSite.strict)) note(&lost, &lost_len, "samesite");
    if (back.priority != @intFromEnum(proto.CookiePriority.high)) note(&lost, &lost_len, "priority");
    if (back.expires_ms != expires) note(&lost, &lost_len, "expires");
    if (back.flags & proto.cookie_session != 0) note(&lost, &lost_len, "persistence");
    if (!std.mem.eql(u8, back.path[0..back.path_len], sync_attr_path)) note(&lost, &lost_len, "path");
    if (std.mem.indexOf(u8, back.domain[0..back.domain_len], sync_attr_domain) == null) note(&lost, &lost_len, "domain");
    if (lost_len != 0) {
        std.debug.print(
            "smoke-web: stage 42e attributes NOT preserved: {s} (asked expiry {d}, got {d})\n",
            .{ lost[0..lost_len], expires, back.expires_ms },
        );
        fail("stage 42e: an attribute did not survive apply -> jar -> dump");
    }
    // `creation` and `last_access` are engine-populated on write; the
    // wire carries them, the engine does not honour them, and that is
    // reported rather than asserted either way.
    if (back.creation_ms != attr.creation_ms)
        say("smoke-web: stage 42e NOTE: the engine re-stamps creation on set_cookie (wire value not honoured)");
    pass("stage 42e value, Secure, HttpOnly, SameSite, priority, path, domain and expiry all survive apply -> jar -> dump");

    // ── 41f: the dump PAGES a big jar ─────────────────────────────
    {
        var i: u32 = 0;
        var last_seq = st_b.apply_seq;
        while (i < sync_bulk_count) : (i += 1) {
            var nbuf: [64]u8 = undefined;
            const name = std.fmt.bufPrint(&nbuf, "sk_bulk_{d}", .{i}) catch unreachable;
            b.send(proto.CookieApply{
                .req = 4200 + i,
                .context = 0,
                .remove = 0,
                .url = sync_bulk_url,
                .cookie = .{
                    .name = name,
                    .value = "bulk",
                    .domain = "sync-bulk.example",
                    .path = "/",
                    .flags = 0,
                    .same_site = @intFromEnum(proto.SameSite.lax),
                    .priority = @intFromEnum(proto.CookiePriority.medium),
                    .creation_ms = 0,
                    .last_access_ms = 0,
                    .expires_ms = expires,
                },
            });
            pumpBoth(&a, &b, 0);
        }
        const Ctx = struct { st: *CkState, want: u32 };
        var wc = Ctx{ .st = st_b, .want = last_seq + sync_bulk_count };
        if (!waitBoth(&a, &b, 60_000, &wc, struct {
            fn f(x: *Ctx) bool {
                return x.st.apply_seq >= x.want;
            }
        }.f)) fail("stage 42f: not every bulk apply was answered");
        last_seq = st_b.apply_seq;
    }
    const pages = dumpAll(&a, &b, &b, 4400, &got, gpa);
    if (pages < 2) {
        std.debug.print("smoke-web: stage 42f dumped {d} cookies in {d} page(s)\n", .{ got.items.len, pages });
        fail("stage 42f: a jar past one page was not paged");
    }
    if (got.items.len < sync_bulk_count)
        fail("stage 42f: the paged dump lost cookies");
    {
        var missing: u32 = 0;
        var i: u32 = 0;
        while (i < sync_bulk_count) : (i += 1) {
            var nbuf: [64]u8 = undefined;
            const name = std.fmt.bufPrint(&nbuf, "sk_bulk_{d}", .{i}) catch unreachable;
            if (findCookie(got.items, name) == null) missing += 1;
        }
        if (missing != 0) {
            std.debug.print("smoke-web: stage 42f {d} of {d} bulk cookies missing\n", .{ missing, sync_bulk_count });
            fail("stage 42f: the paged dump did not carry every cookie");
        }
    }
    pass("stage 42f a jar past one page dumps in bounded pages, losing nothing");

    // ── 41d: no ping-pong ─────────────────────────────────────────
    //
    // Forwarding is turned on in BOTH directions now, which is the
    // production fan-out and the only shape a loop can appear in. A
    // ping-pong is UNBOUNDED GROWTH, so the assertion is that the
    // traffic stops: whatever settles in the first window must not
    // grow in the second.
    {
        // Seed REAL traffic first, or "it converged" would be a
        // statement about a rig that never sent anything: A writes the
        // script cookie again, which A observes, the rig forwards, B
        // applies — the exact cycle a loop would live in.
        const again_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/js", .{http.lis.port}) catch unreachable;
        a.send(proto.Navigate{ .view = sync_view_a, .url = again_url });

        var forwarded: u32 = 0;
        var seen_a = st_a.seq;
        var seen_b = st_b.seq;
        const window_ms: i64 = 2_500;

        var round: u32 = 0;
        var first_window: u32 = 0;
        while (round < 2) : (round += 1) {
            const deadline = nowMs() + window_ms;
            var in_window: u32 = 0;
            while (nowMs() < deadline) {
                pumpBoth(&a, &b, 25);
                while (st_a.seq > seen_a) {
                    seen_a += 1;
                    const idx = (st_a.head + st_a.q.len - 1) % st_a.q.len;
                    const e = st_a.q[idx];
                    b.send(proto.CookieApply{
                        .req = 4600 + forwarded,
                        .context = 0,
                        .remove = e.removed,
                        .url = e.urlSlice(),
                        .cookie = e.wire(),
                    });
                    forwarded += 1;
                    in_window += 1;
                }
                while (st_b.seq > seen_b) {
                    seen_b += 1;
                    const idx = (st_b.head + st_b.q.len - 1) % st_b.q.len;
                    const e = st_b.q[idx];
                    a.send(proto.CookieApply{
                        .req = 4800 + forwarded,
                        .context = 0,
                        .remove = e.removed,
                        .url = e.urlSlice(),
                        .cookie = e.wire(),
                    });
                    forwarded += 1;
                    in_window += 1;
                }
            }
            if (round == 0) {
                first_window = in_window;
                if (in_window == 0)
                    fail("stage 42d: nothing was forwarded at all — the convergence assertion would be vacuous");
            } else if (in_window != 0) {
                std.debug.print(
                    "smoke-web: stage 42d forwarded {d} then {d} changes in consecutive {d}ms windows\n",
                    .{ first_window, in_window, window_ms },
                );
                fail("stage 42d: cookie changes kept arriving with both directions forwarding — that is a ping-pong");
            }
        }
        std.debug.print(
            "smoke-web: stage 42d MEASURED: {d} change(s) forwarded in the first {d}ms window, 0 in the second\n",
            .{ first_window, window_ms },
        );
    }
    pass("stage 42d applying a synced cookie does not re-emit it (bidirectional forwarding converges)");

    // ── teardown ──────────────────────────────────────────────────
    a.send(proto.CookieSyncEnable{ .enable = 0 });
    b.send(proto.CookieSyncEnable{ .enable = 0 });
    a.send(proto.ViewDestroy{ .view = sync_view_a });
    a.teardown_allow_close = true;
    b.teardown_allow_close = true;
    {
        const d = nowMs() + 2_000;
        while (nowMs() < d) pumpBoth(&a, &b, 50);
    }
    a.deinit();
    b.deinit();
    reapHelperTimeout(pid_a, "stage 42 teardown A", 30_000);
    g_pid = -1;
    reapHelperTimeout(pid_b, "stage 42 teardown B", 30_000);
    g_pid_b = -1;
}

/// The motion stage's page: pointer, key and wheel events logged with
/// their own timestamps and coalesced samples; `__sum` boils the log
/// down to what the stage asserts, so the eval reply stays small. `dd`
/// is a custom dropdown whose options exist only while it is open.
const motion_page =
    \\<!doctype html><html><head><title>motion</title><style>
    \\body{margin:0;height:3000px;font:14px sans-serif}
    \\#t{position:absolute;left:520px;top:300px;width:80px;height:40px}
    \\#u{position:absolute;left:120px;top:140px;width:60px;height:30px}
    \\#f{position:absolute;left:100px;top:450px;width:300px}
    \\#dd{position:absolute;left:700px;top:140px;width:160px;height:30px;border:1px solid #000}
    \\#ddl{display:none;position:absolute;left:700px;top:176px;width:160px}
    \\</style></head><body><button id="t">Target</button><button id="u">Other</button><input id="f" aria-label="field">
    \\<div id="dd" role="combobox" aria-haspopup="listbox" aria-expanded="false" aria-label="Pick" tabindex="0">Alpha</div><div id="ddl" role="listbox"></div>
    \\<script>
    \\var L=[];
    \\function rec(e){var cs=[];try{if(e.getCoalescedEvents)for(var c of e.getCoalescedEvents())cs.push([c.timeStamp,c.clientX,c.clientY]);}catch(_){}
    \\if(!cs.length)cs.push([e.timeStamp,e.clientX,e.clientY]);L.push({k:e.type,t:e.timeStamp,x:e.clientX,y:e.clientY,c:cs,id:(e.target&&e.target.id)||''});}
    \\['pointermove','pointerdown','pointerup'].forEach(function(k){document.addEventListener(k,rec,true);});
    \\document.addEventListener('keydown',function(e){L.push({k:'keydown',t:e.timeStamp});},true);
    \\document.addEventListener('keyup',function(e){L.push({k:'keyup',t:e.timeStamp});},true);
    \\document.addEventListener('wheel',function(e){L.push({k:'wheel',t:e.timeStamp});},{capture:true,passive:true});
    \\var dd=document.getElementById('dd'),ddl=document.getElementById('ddl');
    \\dd.addEventListener('click',function(ev){if(!ev.isTrusted)return;ddl.style.display='block';dd.setAttribute('aria-expanded','true');ddl.innerHTML='';
    \\['Alpha','Beta','Gamma'].forEach(function(t){var o=document.createElement('div');o.setAttribute('role','option');o.style.height='28px';o.textContent=t;
    \\o.addEventListener('click',function(e2){if(!e2.isTrusted)return;dd.textContent=t;ddl.style.display='none';dd.setAttribute('aria-expanded','false');});ddl.appendChild(o);});});
    \\window.__clear=function(){L.length=0;return 0;};
    \\window.__sum=function(){var moves=0,inc=true,last=-1,down=null,up=null,path=[],keys=[],wheels=0;
    \\var all=0,minx=1e9,maxx=-1e9,miny=1e9,maxy=-1e9,segs=[],cur=0,pm=0,held=false;
    \\for(var e of L){if(e.k==='pointermove'){all++;minx=Math.min(minx,e.x);maxx=Math.max(maxx,e.x);miny=Math.min(miny,e.y);maxy=Math.max(maxy,e.y);cur+=e.c.length;if(held)pm++;}
    \\else if(e.k==='pointerdown'){segs.push(cur);cur=0;held=true;}else if(e.k==='pointerup')held=false;
    \\if(e.k==='pointermove'&&!down){for(var c of e.c){moves++;if(c[0]<=last)inc=false;last=c[0];if(path.length<60)path.push(Math.round(c[1])+','+Math.round(c[2]));}}
    \\else if(e.k==='pointerdown'&&!down)down=e;else if(e.k==='pointerup'&&down&&!up)up=e;else if(e.k==='keydown')keys.push(e.t);else if(e.k==='wheel')wheels++;}
    \\var gaps=[];for(var i=1;i<keys.length;i++)gaps.push(Math.round(keys[i]-keys[i-1]));
    \\var r=document.getElementById('t').getBoundingClientRect();
    \\return {moves:moves,inc:inc,down:!!down,press:(down&&up)?Math.round((up.t-down.t)*10)/10:-1,
    \\inside:!!down&&down.x>=r.left&&down.x<=r.right&&down.y>=r.top&&down.y<=r.bottom,id:down?down.id:'',
    \\path:path.join(' '),keys:keys.length,gaps:gaps,wheels:wheels,scroll:Math.round(window.scrollY),
    \\all:all,minx:all?minx:0,maxx:all?maxx:0,miny:all?miny:0,maxy:all?maxy:0,vw:innerWidth,vh:innerHeight,segs:segs,press_moves:pm,dd:dd.textContent};};
    \\</script></body></html>
;

const MotionSum = struct {
    moves: i64 = 0,
    inc: bool = false,
    down: bool = false,
    press: f64 = -1,
    inside: bool = false,
    id: []const u8 = "",
    path: []const u8 = "",
    keys: i64 = 0,
    gaps: []const i64 = &.{},
    wheels: i64 = 0,
    scroll: i64 = 0,
    /// Every pointermove event, drift included, and where they went.
    all: i64 = 0,
    minx: f64 = 0,
    maxx: f64 = 0,
    miny: f64 = 0,
    maxy: f64 = 0,
    vw: f64 = 0,
    vh: f64 = 0,
    /// Coalesced move samples before each press.
    segs: []const i64 = &.{},
    /// Moves while a button was held: a drift there would be a drag.
    press_moves: i64 = 0,
    dd: []const u8 = "",
};

fn motionSum(cl: *Client, arena: std.mem.Allocator) MotionSum {
    const raw = cl.evalWait("window.__sum()", false, 15_000);
    const outer = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch {
        std.debug.print("smoke-web: __sum said {s}\n", .{raw});
        fail("motion stage: the page summary is not JSON");
    };
    const v = (if (outer == .object) outer.object.get("value") else null) orelse {
        std.debug.print("smoke-web: __sum said {s}\n", .{raw});
        fail("motion stage: the page summary has no value");
    };
    return std.json.parseFromValueLeaky(MotionSum, arena, v, .{ .ignore_unknown_fields = true }) catch {
        std.debug.print("smoke-web: __sum said {s}\n", .{raw});
        fail("motion stage: the page summary has an unexpected shape");
    };
}

/// The page summary once input stopped arriving. An act answers when the
/// helper SENT its last event, and under load the page dispatches it a
/// moment later, so a summary read at once can miss the release (seen:
/// "the replayed press had no real duration" at load ~15).
fn settledSum(cl: *Client, arena: std.mem.Allocator) MotionSum {
    var s = motionSum(cl, arena);
    const until = nowMs() + 3000;
    while (nowMs() < until) {
        _ = cl.drive(80, 0);
        const n = motionSum(cl, arena);
        if (n.moves == s.moves and n.down == s.down and n.press == s.press and n.keys == s.keys and n.wheels == s.wheels and n.scroll == s.scroll) return n;
        s = n;
    }
    return s;
}

fn motionAct(cl: *Client, id: u32, action: proto.SemAct, arg: []const u8, motion: proto.Motion, timeout_ms: i64) void {
    const seq = cl.act_seq;
    cl.send(proto.SemAction{ .view = view_id, .id = id, .action = @intFromEnum(action), .arg = arg, .motion = @intFromEnum(motion) });
    if (!cl.waitSeq(&cl.act_seq, seq, timeout_ms)) fail("motion stage: no sem_act_result");
}

/// Turn idle drift on or off for the stage's view; whether the helper
/// agreed.
fn motionDrift(cl: *Client, on: bool) bool {
    const seq = cl.motion_done_seq;
    cl.send(proto.MotionDrift{ .view = view_id, .req = 77, .on = @intFromBool(on) });
    if (!cl.waitSeq(&cl.motion_done_seq, seq, 20_000)) fail("motion stage: no ev_motion_done for motion_drift");
    return cl.motion_done_ok == 1;
}

fn sendPack(cl: *Client, serial: u32, bytes: []const u8, chunk: usize) void {
    const seq = cl.motion_pack_seq;
    var off: usize = 0;
    while (off < bytes.len) {
        const n = @min(chunk, bytes.len - off);
        cl.send(proto.MotionPack{ .serial = serial, .total = @intCast(bytes.len), .offset = @intCast(off), .chunk = .{ .s = bytes[off .. off + n] } });
        off += n;
    }
    if (!cl.waitSeq(&cl.motion_pack_seq, seq, 20_000)) fail("motion stage: no ev_motion_pack");
}

/// Stage 3d: recorded-motion replay (capability "motion-replay"). A
/// GENERATED pack (motion/synth.zig, never a person's) drives a click,
/// a hover, typed text and a scroll; the page's own event log proves
/// the motion: a path of many moves, increasing timestamps, a real
/// press duration, a landing inside the target, and two reaches onto
/// one target that differ. Without a pack the direct click is
/// unchanged, and a replay that cannot happen does nothing at all.
fn runMotionStage(cl: *Client, gpa: std.mem.Allocator) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (!cl.acks(.motion_replay)) fail("stage 3d motion: hello_ack lacks motion-replay");
    if (!cl.acks(.motion_drift)) fail("stage 3d motion: hello_ack lacks motion-drift");
    var http = HttpProbe{ .body = motion_page };
    if (!http.start()) fail("stage 3d motion: HTTP fixture did not start");
    defer http.shutdown();
    var url_buf: [128]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch fail("stage 3d url");
    cl.navigate(url);
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
    const t_id = cl.idOfLine("button \"Target\"") orelse fail("stage 3d motion: no Target button in the tree");
    const u_id = cl.idOfLine("button \"Other\"") orelse fail("stage 3d motion: no Other button in the tree");
    const f_id = cl.idOfLine("textbox \"field\"") orelse fail("stage 3d motion: no field in the tree");
    const dd_id = cl.idOfLine("combobox \"Pick\"") orelse fail("stage 3d motion: no Pick dropdown in the tree");

    // Direct, as before: one move, an instant press, no motion fact.
    _ = cl.evalWait("window.__clear()", false, 10_000);
    motionAct(cl, t_id, .click, "", .direct, 20_000);
    if (cl.act_ok != 1 or cl.act_motion != 0) fail("stage 3d motion: the direct click changed (failed, or reported motion)");
    {
        const s = settledSum(cl, arena);
        if (!s.down or s.moves > 2 or s.press > 5) {
            std.debug.print("smoke-web: direct click: moves={d} press={d}\n", .{ s.moves, s.press });
            fail("stage 3d motion: the direct click is no longer one move and an instant press");
        }
    }

    // Replay asked with no pack: refused, and NOTHING reached the page.
    _ = cl.evalWait("window.__clear()", false, 10_000);
    motionAct(cl, t_id, .click, "", .replay, 20_000);
    if (cl.act_ok != 0 or std.mem.indexOf(u8, cl.act_msg[0..cl.act_msg_len], "no motion pack is loaded") == null) {
        std.debug.print("smoke-web: replay without a pack said ok={d} \"{s}\"\n", .{ cl.act_ok, cl.act_msg[0..cl.act_msg_len] });
        fail("stage 3d motion: a replay without a pack was not refused");
    }
    if (motionSum(cl, arena).moves != 0) fail("stage 3d motion: a refused replay still moved the pointer");
    // Idle drift needs a pack too: refused, never on without one.
    if (motionDrift(cl, true)) fail("stage 3d motion: idle drift was turned on with no pack loaded");

    // A broken pack is refused and leaves no pack; a generated one loads
    // across several chunks.
    sendPack(cl, 1, "{\"format\":\"sketerm-motion\",\"version\":9}", 1 << 20);
    if (cl.motion_pack_ok != 0) fail("stage 3d motion: an invalid pack was accepted");
    const pack_bytes = @import("motion/synth.zig").generate(gpa, .{ .seed = 77 }) catch fail("stage 3d motion: pack generation");
    defer gpa.free(pack_bytes);
    sendPack(cl, 2, pack_bytes, 64 * 1024);
    if (cl.motion_pack_ok != 1 or cl.motion_pack_reaches == 0) fail("stage 3d motion: the generated pack was not loaded");

    // Replayed clicks: Target (from the edge), Other, Target, Other, Target.
    var t_paths: [2][]const u8 = .{ "", "" };
    const order = [_]u32{ t_id, u_id, t_id, u_id, t_id };
    for (order, 0..) |id, i| {
        _ = cl.evalWait("window.__clear()", false, 10_000);
        motionAct(cl, id, .click, "", .replay, 20_000);
        if (cl.act_ok != 1 or cl.act_motion != @intFromEnum(proto.MotionResult.replayed) or cl.act_duration == 0) {
            std.debug.print("smoke-web: replayed click {d}: ok={d} motion={d} ms={d} \"{s}\"\n", .{ i, cl.act_ok, cl.act_motion, cl.act_duration, cl.act_msg[0..cl.act_msg_len] });
            fail("stage 3d motion: a replayed click did not report motion=replayed with a duration");
        }
        const s = settledSum(cl, arena);
        std.debug.print("smoke-web: replay {d}: {d} moves, increasing={}, press {d} ms, inside={}, {d} ms total\n", .{ i, s.moves, s.inc, s.press, s.inside, cl.act_duration });
        if (s.moves < 6) fail("stage 3d motion: a replayed reach reached the page as fewer than 6 moves");
        if (!s.inc) fail("stage 3d motion: replayed move timestamps are not strictly increasing");
        if (!s.down or s.press < 20) fail("stage 3d motion: the replayed press had no real duration");
        if (id == t_id and !s.inside) fail("stage 3d motion: the replayed press landed outside the target");
        if (id == t_id and i >= 2) t_paths[(i - 2) / 2] = arena.dupe(u8, s.path) catch fail("oom");
    }
    if (std.mem.eql(u8, t_paths[0], t_paths[1])) fail("stage 3d motion: two replayed reaches onto one target took the same path");

    // Hover: a reach and no press.
    _ = cl.evalWait("window.__clear()", false, 10_000);
    motionAct(cl, u_id, .hover, "", .replay, 20_000);
    {
        const s = settledSum(cl, arena);
        if (cl.act_ok != 1 or cl.act_motion != @intFromEnum(proto.MotionResult.replayed) or s.moves < 6 or s.down)
            fail("stage 3d motion: a replayed hover was not a reach without a press");
    }

    // Typing with recorded timing.
    _ = cl.evalWait("window.__clear()", false, 10_000);
    motionAct(cl, f_id, .set_value, "Hello world", .replay, 30_000);
    {
        const msg = cl.act_msg[0..cl.act_msg_len];
        if (cl.act_ok != 1 or cl.act_motion != @intFromEnum(proto.MotionResult.replayed) or std.mem.indexOf(u8, msg, "Hello world") == null) {
            std.debug.print("smoke-web: replayed set_value said ok={d} motion={d} \"{s}\"\n", .{ cl.act_ok, cl.act_motion, msg });
            fail("stage 3d motion: replayed typing did not land the text with motion=replayed");
        }
        const s = settledSum(cl, arena);
        if (s.keys < 11 or s.gaps.len < 2) fail("stage 3d motion: replayed typing sent too few key downs");
        var all_same = true;
        for (s.gaps) |g| {
            if (g < 15) fail("stage 3d motion: replayed key downs came less than 15 ms apart");
            if (g != s.gaps[0]) all_same = false;
        }
        if (all_same) fail("stage 3d motion: replayed key timing is machine-flat");
    }

    // Scrolling in recorded bursts.
    _ = cl.evalWait("window.__clear()", false, 10_000);
    {
        const seq = cl.motion_done_seq;
        cl.send(proto.MotionScroll{ .view = view_id, .req = 9, .x = 400, .y = 300, .dx = 0, .dy = 600 });
        if (!cl.waitSeq(&cl.motion_done_seq, seq, 20_000)) fail("stage 3d motion: no ev_motion_done for the scroll");
        if (cl.motion_done_ok != 1 or cl.motion_done_ms == 0) fail("stage 3d motion: the replayed scroll failed");
        const s = settledSum(cl, arena);
        if (s.wheels < 3 or s.scroll < 200) {
            std.debug.print("smoke-web: replayed scroll: {d} wheel events, scrollY {d}\n", .{ s.wheels, s.scroll });
            fail("stage 3d motion: the replayed scroll was not several wheel events that moved the page");
        }
    }

    // A custom dropdown set with replay: BOTH clicks (open, then the
    // option) reach the page as replayed reaches, and the reply's
    // duration covers the whole action.
    _ = cl.evalWait("window.scrollTo(0,0)", false, 10_000);
    _ = cl.evalWait("window.__clear()", false, 10_000);
    motionAct(cl, dd_id, .set_value, "Beta", .replay, 30_000);
    {
        const msg = cl.act_msg[0..cl.act_msg_len];
        const s = settledSum(cl, arena);
        std.debug.print("smoke-web: replayed dropdown: ok={d} motion={d} {d} ms, reaches {any}, now \"{s}\" \"{s}\"\n", .{ cl.act_ok, cl.act_motion, cl.act_duration, s.segs, s.dd, msg });
        if (cl.act_ok != 1 or cl.act_motion != @intFromEnum(proto.MotionResult.replayed) or cl.act_duration == 0)
            fail("stage 3d motion: a replayed custom-dropdown pick did not report motion=replayed with a duration");
        if (!std.mem.eql(u8, s.dd, "Beta") or std.mem.indexOf(u8, msg, "Beta") == null) fail("stage 3d motion: the replayed dropdown pick did not choose Beta");
        if (s.segs.len < 2) fail("stage 3d motion: the replayed dropdown pick was not two presses");
        for (s.segs[0..2]) |n| if (n < 4) fail("stage 3d motion: a dropdown click was not a replayed reach (too few moves before its press)");
    }

    // Idle drift, opted in: pointer moves on an idle view, inside it.
    if (!motionDrift(cl, true)) fail("stage 3d motion: idle drift was refused with a pack loaded");
    _ = cl.evalWait("window.__clear()", false, 10_000);
    {
        var s = motionSum(cl, arena);
        const until = nowMs() + 12_000;
        while (s.all < 2 and nowMs() < until) {
            _ = cl.drive(300, 0);
            s = motionSum(cl, arena);
        }
        std.debug.print("smoke-web: idle drift: {d} moves in x {d}..{d} y {d}..{d} of {d}x{d}\n", .{ s.all, s.minx, s.maxx, s.miny, s.maxy, s.vw, s.vh });
        if (s.all == 0) fail("stage 3d motion: idle drift produced no pointer moves on an idle view");
        if (s.down) fail("stage 3d motion: idle drift pressed a button");
        if (s.minx < 0 or s.miny < 0 or s.maxx >= s.vw or s.maxy >= s.vh) fail("stage 3d motion: idle drift left the viewport");
    }
    // An action while drifting is not disturbed: the replayed click
    // still holds every assertion, and nothing moved during its press.
    _ = cl.evalWait("window.__clear()", false, 10_000);
    motionAct(cl, t_id, .click, "", .replay, 20_000);
    {
        const s = settledSum(cl, arena);
        if (cl.act_ok != 1 or cl.act_motion != @intFromEnum(proto.MotionResult.replayed)) fail("stage 3d motion: a replayed click during idle drift failed");
        if (s.moves < 6 or !s.inc or !s.down or s.press < 20 or !s.inside) {
            std.debug.print("smoke-web: click during drift: {d} moves, increasing={}, press {d} ms, inside={}\n", .{ s.moves, s.inc, s.press, s.inside });
            fail("stage 3d motion: idle drift disturbed a replayed click");
        }
        if (s.press_moves != 0) fail("stage 3d motion: the pointer moved while the button was held (drift during an action)");
    }
    // A live viewer moves far away from the last automated click. Drift must
    // resume around that NEW position, not jump back to Target. Synthetic idle
    // samples move at most 24 px over a segment, so the two origins are distinct.
    cl.send(proto.InputPointer{ .view = view_id, .kind = @intFromEnum(proto.PointerKind.move), .x = 60, .y = 80, .button = 0, .clicks = 1, .mods = 0 });
    _ = cl.drive(200, 0);
    _ = cl.evalWait("window.__clear()", false, 10_000);
    {
        var s = motionSum(cl, arena);
        const until = nowMs() + 12_000;
        while (s.all < 2 and nowMs() < until) {
            _ = cl.drive(200, 0);
            s = motionSum(cl, arena);
        }
        if (s.all < 2 or s.down or s.minx < 28 or s.maxx > 92 or s.miny < 48 or s.maxy > 112)
            fail("stage 3d motion: idle drift did not resume from the live pointer position");
    }
    // A wheel packet names the live pointer location too, even if no separate
    // move arrived, and must become the next drift origin.
    cl.send(proto.InputScroll{ .view = view_id, .x = 650, .y = 100, .dx = 0, .dy = 20, .mods = 0 });
    _ = cl.drive(200, 0);
    _ = cl.evalWait("window.__clear()", false, 10_000);
    {
        var s = motionSum(cl, arena);
        const until = nowMs() + 12_000;
        while (s.all < 2 and nowMs() < until) {
            _ = cl.drive(200, 0);
            s = motionSum(cl, arena);
        }
        if (s.all < 2 or s.down or s.minx < 618 or s.maxx > 682 or s.miny < 68 or s.maxy > 132)
            fail("stage 3d motion: idle drift did not resume from the wheel location");
    }
    cl.send(proto.InputPointer{ .view = view_id, .kind = @intFromEnum(proto.PointerKind.leave), .x = 650, .y = 100, .button = 0, .clicks = 1, .mods = 0 });
    _ = cl.drive(200, 0);
    _ = cl.evalWait("window.__clear()", false, 10_000);
    _ = cl.drive(5_500, 0);
    if (motionSum(cl, arena).all != 0) fail("stage 3d motion: idle drift continued after the pointer left the view");

    // Off again: no pointer moves at all on the idle view.
    cl.send(proto.InputPointer{ .view = view_id, .kind = @intFromEnum(proto.PointerKind.move), .x = 650, .y = 100, .button = 0, .clicks = 1, .mods = 0 });
    _ = cl.drive(200, 0);
    if (!motionDrift(cl, false)) fail("stage 3d motion: idle drift could not be turned off");
    _ = cl.drive(300, 0);
    _ = cl.evalWait("window.__clear()", false, 10_000);
    _ = cl.drive(5_500, 0);
    if (motionSum(cl, arena).all != 0) fail("stage 3d motion: the pointer moved with idle drift off");

    // Every replay is answered: one superseded by the next action on
    // the view, one interrupted by a navigation.
    cl.act_superseded = false;
    {
        const seq = cl.act_seq;
        cl.send(proto.SemAction{ .view = view_id, .id = t_id, .action = @intFromEnum(proto.SemAct.click), .arg = "", .motion = @intFromEnum(proto.Motion.replay) });
        cl.send(proto.SemAction{ .view = view_id, .id = u_id, .action = @intFromEnum(proto.SemAct.click), .arg = "", .motion = @intFromEnum(proto.Motion.replay) });
        if (!cl.waitSeq(&cl.act_seq, seq + 1, 20_000)) fail("stage 3d motion: a superseded replay was never answered");
        if (!cl.act_superseded) fail("stage 3d motion: the first of two replays was not answered as superseded");
    }
    cl.act_interrupted = false;
    {
        const seq = cl.act_seq;
        cl.send(proto.SemAction{ .view = view_id, .id = t_id, .action = @intFromEnum(proto.SemAct.click), .arg = "", .motion = @intFromEnum(proto.Motion.replay) });
        _ = cl.drive(60, 0);
        cl.send(proto.Navigate{ .view = view_id, .url = red_page });
        if (!cl.waitSeq(&cl.act_seq, seq, 20_000)) fail("stage 3d motion: a replay cut by navigation was never answered");
        if (!cl.act_interrupted and cl.act_ok == 1) {
            // The replay may have finished before the navigation began.
            say("smoke-web: stage 3d note: the replay finished before the navigation could cut it");
        } else if (!cl.act_interrupted) fail("stage 3d motion: a replay cut by navigation was not answered as interrupted");
    }
    _ = cl.drive(500, 0);
}

/// How often the main thread of `pid` went to sleep so far.
fn sleeps(pid: c.pid_t) u64 {
    var path: [64:0]u8 = undefined;
    const fp = c.fopen((std.fmt.bufPrintSentinel(&path, "/proc/{d}/status", .{pid}, 0) catch return 0).ptr, "rb") orelse return 0;
    defer _ = c.fclose(fp);
    var buf: [4096]u8 = undefined;
    const text = buf[0..c.fread(&buf, 1, buf.len, fp)];
    const key = "\nvoluntary_ctxt_switches:";
    const at = std.mem.indexOf(u8, text, key) orelse return 0;
    const line = std.mem.sliceTo(text[at + key.len ..], '\n');
    return std.fmt.parseInt(u64, std.mem.trim(u8, line, " \t"), 10) catch 0;
}

/// Stage 22s: what a windowless engine leaves to its client. Hover text, the
/// keys a page has no use for, full screen, and a link the user sends away.
fn runClientShareStage(cl: *Client) void {
    for ([_]proto.Cap{ .hover_text, .key_unused, .fullscreen, .desktop_scheme, .site_icon }) |cap|
        if (!cl.acks(cap)) fail("stage 22s: hello_ack lacks a capability of the client's share");
    cl.navigate("data:text/html,<title>share</title><style>*{position:absolute;margin:0}</style>" ++
        "<a href='https://link.example/there' style='left:0;top:0;width:200px;height:100px'>link</a>" ++
        "<p title='the tip' style='left:300px;top:0;width:200px;height:100px'>tip</p>" ++
        "<div id=f style='left:0;top:200px;width:200px;height:100px;background:%23888' onclick='f.requestFullscreen()'></div>" ++
        "<script>onkeydown=e=>{if(e.key=='h')e.preventDefault()}</script>");
    if (!cl.waitHover(proto.hover_link, 50, 50, "https://link.example/there")) fail("stage 22s: the address of the link under the pointer never came");
    if (!cl.waitHover(proto.hover_link, 100, 400, "")) fail("stage 22s: the link's address stayed after the pointer left it");
    if (!cl.waitHover(proto.hover_tip, 400, 50, "the tip")) fail("stage 22s: the tooltip under the pointer never came");

    // The page keeps Ctrl+H and has no use for Ctrl+J: were the first one
    // reported too, it would come before the second.
    cl.clickAt(view_id, 600, 400);
    const keys = cl.unused_seq;
    cl.pressAsking('h');
    cl.pressAsking('j');
    if (!cl.waitSeq(&cl.unused_seq, keys, 10_000)) fail("stage 22s: a key the page left alone was not reported");
    if (cl.unused_key != 'j' or cl.unused_seq != keys + 1) fail("stage 22s: a key the page had a use for was reported");

    const full = cl.full_seq;
    cl.clickAt(view_id, 100, 250);
    if (!cl.waitSeq(&cl.full_seq, full, 10_000) or cl.full_on != 1) fail("stage 22s: the page's full screen was not reported");
    cl.send(proto.FullscreenExit{ .view = view_id });
    if (!cl.waitSeq(&cl.full_seq, full + 1, 10_000) or cl.full_on != 0) fail("stage 22s: fullscreen_exit did not end it");
    // The engine says so before the page has heard of it.
    const small_by = nowMs() + 5_000;
    while (std.mem.indexOf(u8, cl.evalWait("String(document.fullscreenElement)", false, 5_000), "null") == null) {
        if (nowMs() > small_by) fail("stage 22s: the page still has an element on full screen");
        _ = cl.drive(50, 0);
    }

    // The desktop turns dark and light again under an open page.
    for ([_]bool{ true, false }) |dark| {
        cl.send(proto.DesktopScheme{ .dark = @intFromBool(dark) });
        const until = nowMs() + 5_000;
        while ((std.mem.indexOf(u8, cl.evalWait("String(matchMedia('(prefers-color-scheme: dark)').matches)", false, 5_000), "true") != null) != dark) {
            if (nowMs() > until) fail("stage 22s: an open page did not follow the desktop's colours");
            _ = cl.drive(50, 0);
        }
    }

    // A middle click leaves the page where it is, for a client that says so.
    cl.send(proto.PopupPolicySet{ .view = view_id, .mode = proto.popup_mode_block, .links = 1 });
    const popups = cl.popup_seq;
    for ([_]proto.PointerKind{ .down, .up }) |kind|
        cl.send(proto.InputPointer{ .view = view_id, .kind = @intFromEnum(kind), .x = 50, .y = 50, .button = 1, .clicks = 1, .mods = 0 });
    if (!cl.waitSeq(&cl.popup_seq, popups, 10_000)) fail("stage 22s: a middle click on a link was not handed to the client");
    if (cl.popup_disposition != @intFromEnum(proto.Disposition.link_background) or cl.popup_gesture != 1) fail("stage 22s: the middle click came as something else");
    if (std.mem.indexOf(u8, cl.evalWait("document.title", false, 5_000), "share") == null) fail("stage 22s: the page followed the link as well");
    cl.send(proto.PopupPolicySet{ .view = view_id, .mode = proto.popup_mode_block });

    // A search counts first, and is at a match only once it was stepped to.
    // Then the match is on screen: in a box that scrolls, and far below.
    cl.navigate("data:text/html,<title>find</title><style>p{margin:0}</style><p id=m1>otter<div style='height:100px;overflow:auto'>" ++
        "<p style='height:900px'>box<p id=m2>Otter<p style='height:900px'></div><p style='height:3000px'>otherwise<p id=m3>last otter<p style='height:900px'>");
    const across = "data:text/html,<title>across</title><style>p{margin:0}</style><p id=m1><b>ot</b>ter<p style='height:3000px'>other<p id=m2>Otter<p style='height:3000px'><p id=m3><i>o</i>tter<p style='height:900px'>";
    // The last step is two quick ones, past the end. Then a page whose
    // matches are not each in one piece of text, and one that cannot count
    // them itself, for a field has one more: their place has to do.
    const steps = [_]struct { u8, i32, usize }{ .{ 0, 0, 1 }, .{ 1, 1, 1 }, .{ 1, 2, 1 }, .{ 1, 3, 1 }, .{ 1, 2, 2 } };
    for (0..3 * steps.len) |n| {
        var step = steps[n % steps.len];
        const matches: i32 = if (n < 2 * steps.len) 3 else 4;
        if (matches == 4 and step[2] == 2) step[1] = 1;
        if (n != 0 and step[0] == 0) {
            cl.send(proto.FindStop{ .view = view_id, .clear_selection = 1 });
            cl.navigate(if (n == steps.len) across else across ++ "<input value=otter>");
        }
        const found = cl.found_seq;
        for (0..step[2]) |_| cl.send(proto.Find{ .view = view_id, .forward = 1, .match_case = 0, .find_next = step[0], .text = "otter" });
        const by = nowMs() + 10_000;
        while (cl.found.active != step[1] or cl.found.count != matches or cl.found_seq == found) {
            if (nowMs() > by) {
                std.debug.print("smoke-web: find page {d}: at {d} of {d}, not {d} of {d}\n", .{ n / steps.len, cl.found.active, cl.found.count, step[1], matches });
                fail("stage 22s: find did not count its matches and step through them");
            }
            cl.pump(50);
        }
        if (step[1] == 0) continue;
        var js_buf: [160]u8 = undefined;
        const js = std.fmt.bufPrint(&js_buf, "(r=>String(m{d}.contains(document.elementFromPoint(r.x+9,r.y+9))))(m{d}.getBoundingClientRect())", .{ step[1], step[1] }) catch unreachable;
        while (std.mem.indexOf(u8, cl.evalWait(js, false, 5_000), "true") == null) {
            if (nowMs() > by) fail("stage 22s: the page did not go to the match of a search");
            cl.pump(50);
        }
    }
    cl.send(proto.FindStop{ .view = view_id, .clear_selection = 1 });

    // The first icon of a page is no picture, the second one is large and
    // comes small. A page with none to be had is answered too.
    const no_picture = "<link rel=icon href='data:text/plain,no'>";
    const large = "<link rel=icon href='data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 width=%223000%22 height=%223000%22>" ++
        "<rect width=%223000%22 height=%223000%22 fill=%22red%22/></svg>'>";
    for ([_]struct { []const u8, u16, [4]u8 }{
        .{ "data:text/html,<title>icon</title>" ++ no_picture ++ large, 32, .{ 0, 0, 255, 255 } },
        .{ "data:text/html,<title>48</title><link rel=icon href='data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAQUlEQVR42u3PMQ0AAAgDsEnHObPAS9KjAppM9jUBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBgasCYEx3xPRmCmkAAAAASUVORK5CYII='>", 48, .{ 0, 128, 0, 255 } },
        .{ "data:text/html,<title>16</title><link rel=icon href='data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAYAAAAf8/9hAAAAGElEQVR42mNgYPj/nzI8asCoAaMGDBMDADKm/hANtY/hAAAAAElFTkSuQmCC'>", 16, .{ 255, 0, 0, 255 } },
        .{ "data:text/html,<title>none</title>" ++ no_picture, 0, @splat(0) },
    }) |page| {
        const named = cl.favicon_seq;
        cl.navigate(page[0]);
        if (!cl.waitSeq(&cl.favicon_seq, named, 10_000)) fail("stage 22s: a page's icon was not reported");
        const icons = cl.icon_seq;
        cl.send(proto.SiteIconReq{ .view = view_id });
        if (!cl.waitSeq(&cl.icon_seq, icons, 10_000)) fail("stage 22s: a request for a page's icon was not answered");
        if (cl.icon_w != page[1] or cl.icon_h != page[1] or !std.mem.eql(u8, &cl.icon_mid, &page[2])) {
            std.debug.print("smoke-web: icon {d}x{d} {any}\n", .{ cl.icon_w, cl.icon_h, cl.icon_mid });
            fail("stage 22s: a page's icon came as something else");
        }
    }
    pass("stage 22s client's share (link and tooltip text, keys the page left alone, full screen and back, the desktop's colours, a middle click, find, site icons)");
}

/// Stage 22n: a page that may run no scripts (sandboxed without
/// allow-scripts) refuses every semantic request at once and by name, and
/// takes no renderer down. The same view then shows ordinary pages, one with
/// such documents in frames, and one whose own scripts alone are off.
fn runScriptlessStage(cl: *Client) void {
    var srv = scriptless.Server{};
    if (!srv.start()) fail("stage 22n: loopback HTTP server would not start");
    defer srv.deinit();
    var url_buf: [64]u8 = undefined;
    cl.crashed = false;

    var worst: i64 = 0;
    for (0..2) |round| {
        cl.navigate(srv.url(&url_buf, "/copy"));
        // The first one of a page asks the renderer, the rest are known.
        worst = @max(worst, cl.refusedIn(proto.SemEval{ .view = view_id, .flags = 0, .timeout_ms = 5000, .code = .{ .s = "document.title" } }));
        worst = @max(worst, cl.refusedIn(proto.SemSnapshotReq{ .view = view_id, .mode = @intFromEnum(proto.SnapMode.full), .detail = 1, .scope = 0 }));
        worst = @max(worst, cl.refusedIn(proto.SemRead{ .view = view_id }));
        worst = @max(worst, cl.refusedIn(proto.SemReadIds{ .view = view_id }));
        worst = @max(worst, cl.refusedIn(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.find_text), .arg = "Copied" }));
        worst = @max(worst, cl.refusedIn(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.page), .arg = "{\"what\":\"links\"}" }));
        worst = @max(worst, cl.refusedIn(proto.SemAction{ .view = view_id, .id = 1, .action = @intFromEnum(proto.SemAct.click), .arg = "" }));
        worst = @max(worst, cl.refusedIn(proto.SemExpand{ .view = view_id, .id = 1, .off = 0, .len = 100 }));
        // A client without request ids reads why.
        if (std.mem.indexOf(u8, cl.evalWait("document.title", false, 2_000), "may run no scripts") == null)
            fail("stage 22n: a refusal without a request id does not say why");
        if (!cl.waitCenterColor(.{ 255, 0, 0 }, 10_000)) fail("stage 22n: the page itself was not painted");

        // The state belongs to that document alone.
        for ([_][2][]const u8{ .{ "/plain", "Plain" }, .{ "/csp", "Csp" }, .{ "/allowed", "Allowed" }, .{ "/framed", "Framed" } }) |page| {
            cl.navigate(srv.url(&url_buf, page[0]));
            if (std.mem.indexOf(u8, cl.evalWait("document.title", false, 10_000), page[1]) == null) {
                say(page[0]);
                fail("stage 22n: an ordinary page after it does not evaluate");
            }
            const snaps = cl.sem_seq;
            cl.send(proto.SemSnapshotReq{ .view = view_id, .mode = @intFromEnum(proto.SnapMode.full), .detail = 1, .scope = 0 });
            if (!cl.waitSeq(&cl.sem_seq, snaps, 10_000) or std.mem.indexOf(u8, cl.sem_last[0..cl.sem_last_len], page[1]) == null)
                fail("stage 22n: an ordinary page after it gives no tree");
        }
        if (round == 0) continue;
        // Back over /allowed, /csp and /plain to the page itself, from the
        // engine's cache or not, and on to a blank one.
        for (0..4) |_| {
            const load = cl.load_seq;
            cl.send(proto.NavAction{ .view = view_id, .action = @intFromEnum(proto.NavAct.back) });
            if (!cl.waitSeq(&cl.load_seq, load, 10_000)) fail("stage 22n: going back did not load");
        }
        worst = @max(worst, cl.refusedIn(proto.SemRead{ .view = view_id }));
        cl.navigate("about:blank");
        if (std.mem.indexOf(u8, cl.evalWait("String(6*7)", false, 10_000), "42") == null) fail("stage 22n: a blank page after it does not evaluate");
    }
    // Requests on their way while the page changes under them.
    for (0..10) |i| {
        cl.send(proto.Navigate{ .view = view_id, .url = srv.url(&url_buf, if (i % 2 == 0) "/copy" else "/framed") });
        cl.sendSemantic(9_000 + @as(u32, @intCast(i)), proto.SemRead{ .view = view_id });
        _ = cl.drive(if (i % 3 == 0) 5 else 60, 0);
    }
    cl.navigate(srv.url(&url_buf, "/plain"));
    // The load that ended may still be one of those.
    const until = nowMs() + 10_000;
    while (std.mem.indexOf(u8, cl.evalWait("document.title", false, 10_000), "Plain") == null) {
        if (nowMs() > until) fail("stage 22n: the view did not survive quick navigation");
        _ = cl.drive(50, 0);
    }
    if (cl.crashed) fail("stage 22n: a renderer died");
    if (!cl.acks(.scripts_blocked)) fail("stage 22n: hello_ack lacks the scripts-blocked capability");
    std.debug.print("smoke-web: MEASURED refusal of a script-less page: worst {d} ms\n", .{worst});
    pass("stage 22n script-less page (every request refused at once, ordinary pages before, after and around it work, no renderer died)");
}

/// Stage 22r: the repaint fence (`frame_repaint`, capability "frame-repaint").
///
/// A still page paints nothing (stage 20), so a client photographing one
/// used to wait out a grace for a paint that never came. With
/// `frame_repaint` it asks instead, and the answer trails a frame the
/// renderer drew AFTER it got the request: a still page is answered within
/// an engine frame, and a page that changed its DOM just before the request
/// is answered with the change in the buffer.
fn runRepaintStage(cl: *Client) void {
    if (!cl.acks(.frame_repaint)) fail("stage 22r: hello_ack lacks the frame-repaint capability");
    cl.navigate(static_page);
    _ = cl.drive(1000, 0);
    if (cl.drive(300, 0).paints != 0) fail("stage 22r: the static page was not quiet before the repaint");
    // 1. A still page: answered `painted`, after a paint of its own.
    var still_worst: i64 = 0;
    for (0..5) |_| {
        const r = cl.repaint(view_id, 5_000);
        if (r.outcome != .painted) fail("stage 22r: a still page's repaint was not answered painted");
        if (r.paints == 0) fail("stage 22r: a still page's repaint was answered without a paint before it");
        still_worst = @max(still_worst, r.ms);
    }
    // 2. A DOM change, then the repaint at once: the buffer the answer
    // vouches for holds the change, every round.
    const Color = struct { css: []const u8, bgr: [3]u8 };
    const colors = [_]Color{
        .{ .css = "document.body.style.background='#ff0000'", .bgr = .{ 0, 0, 255 } },
        .{ .css = "document.body.style.background='#00ff00'", .bgr = .{ 0, 255, 0 } },
        .{ .css = "document.body.style.background='#0000ff'", .bgr = .{ 255, 0, 0 } },
        .{ .css = "document.body.style.background='#ffff00'", .bgr = .{ 0, 255, 255 } },
    };
    var stale: u32 = 0;
    var dom_worst: i64 = 0;
    const rounds = 24;
    for (0..rounds) |i| {
        const col = colors[i % colors.len];
        _ = cl.evalWait(col.css, false, 5_000);
        const r = cl.repaint(view_id, 5_000);
        if (r.outcome != .painted) fail("stage 22r: a repaint after a DOM change was not answered painted");
        dom_worst = @max(dom_worst, r.ms);
        const got = cl.bgrAt(400, 300);
        for (0..3) |k| if (@abs(@as(i32, got[k]) - @as(i32, col.bgr[k])) > 24) {
            stale += 1;
            break;
        };
    }
    // 3. A click, then the repaint without waiting for anything: the
    // mousedown's repaint is in the buffer the answer vouches for.
    var click_stale: u32 = 0;
    const clicks = 6;
    for (0..clicks) |_| {
        cl.navigate(click_paint_page);
        if (!cl.waitCenterColor(.{ 0, 255, 0 }, 10_000)) fail("stage 22r: the click probe page never painted");
        _ = cl.drive(300, 0);
        cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
        cl.clickCenter();
        const r = cl.repaint(view_id, 5_000);
        if (r.outcome != .painted) fail("stage 22r: a repaint after a click was not answered painted");
        const got = cl.bgrAt(400, 300);
        if (got[0] < 200 or got[1] > 40 or got[2] < 200) click_stale += 1;
    }
    std.debug.print(
        "smoke-web: MEASURED repaint fence: still page worst {d} ms; DOM change worst {d} ms, {d} of {d} stale; click {d} of {d} stale\n",
        .{ still_worst, dom_worst, stale, rounds, click_stale, clicks },
    );
    if (stale != 0) fail("stage 22r: a repaint was answered before the DOM change it followed was drawn");
    if (click_stale != 0) fail("stage 22r: a repaint was answered before the click it followed was drawn");
    // 4. A view that does not exist is answered too, never left waiting.
    if (cl.repaint(99, 5_000).outcome != .no_view) fail("stage 22r: a repaint of an unknown view was not answered no_view");
    pass("stage 22r repaint fence (still page answered at once; DOM changes and clicks always in the buffer)");
}

/// Stage 35b's extension archive, "" without one.
var g_ubo_xpi: []const u8 = "";

fn runUbo(gpa: std.mem.Allocator, exe: [*:0]const u8, dir: []const u8) void {
    runUboStage(gpa, exe, dir, g_ubo_xpi);
}

/// The stages that start a helper of their own, by part.
const OWN_HELPER = [_]struct { name: [:0]const u8, stages: []const *const fn (std.mem.Allocator, [*:0]const u8, []const u8) void }{
    .{ .name = "WEBEXT", .stages = &.{ runWebextStage, runActionStage, runWebrequestStage, runExtApiStage, runGmStage } },
    .{ .name = "UBO", .stages = &.{ runShapeStage, runUbo } },
    .{ .name = "LIFECYCLE", .stages = &.{ runLifecycleStage, runNetChangeStage, runRefusedStage, runSlowProfileStage } },
    .{ .name = "SHM", .stages = &.{runSmallShmStage} },
    .{ .name = "CAPTURE", .stages = &.{ runCaptureStage, runDownloadHoldStage } },
    .{ .name = "OBSERVE", .stages = &.{ runMultiClientStage, runObserveStage } },
    .{ .name = "GLOBALS", .stages = &.{runGlobalsStage} },
    .{ .name = "HUNG", .stages = &.{runHungStage} },
    .{ .name = "LOGIN", .stages = &.{runLoginStage} },
    .{ .name = "PAST", .stages = &.{runPastStage} },
    .{ .name = "POINTER", .stages = &.{runPointerStage} },
    .{ .name = "DT", .stages = &.{runDevtoolsTimingStage} },
    .{ .name = "FEDCM", .stages = &.{runFedcmStage} },
    .{ .name = "ENCODED", .stages = &.{runEncodedStage} },
    .{ .name = "FL", .stages = &.{runFlushLingerStage} },
    .{ .name = "COOKIE_SYNC", .stages = &.{runCookieSyncStage} },
    .{ .name = "ROUTE", .stages = &.{runRouteStages} },
};

/// BASE is one helper through one long session.
const SUITE = rigparts.Suite{
    .rig = "smoke-web",
    .env = "SKETERM_SMOKE_WEB",
    .mark = "smoke-web: FAIL ",
    .parts = &.{ "BASE", "HUNG", "LOGIN", "PAST", "POINTER", "WEBEXT", "UBO", "LIFECYCLE", "COOKIE_SYNC", "FL", "OBSERVE", "CAPTURE", "FEDCM", "ENCODED", "DT", "GLOBALS", "SHM", "ROUTE" },
};

pub fn main(init: std.process.Init.Minimal) u8 {
    if (rigparts.wanted(SUITE)) return rigparts.run(SUITE, init.args.vector);
    _ = c.signal(c.SIGPIPE, &sigNoop);
    const argv = init.args.vector;
    if (argv.len < 2) {
        std.debug.print("smoke-web: usage: smoke-web <path-to-sketerm-web>\n", .{});
        return 2;
    }
    const exe = argv[1];
    if (c.access(exe, c.X_OK) != 0) fail("sketerm-web binary is not executable");
    // Stage 32's private mux daemon (and anything it forks) shuts down
    // when this process is gone, by any exit path; `cleanup` is the
    // orderly version.
    if (!@import("util/lifetime.zig").arm()) fail("lifetime fence");
    // argv[3] is stage 35b's real-extension fixture: a PATH that may
    // legitimately not exist (the stage then reports itself skipped).
    g_ubo_xpi = if (argv.len > 3) std.mem.span(argv[3]) else "";
    g_echo_console = c.getenv("SKETERM_SMOKE_WEB_CONSOLE") != null;
    // Every helper below inherits it: semantic.js's latency hooks (the
    // `data-sketerm-delay-*` attributes) answer only when it is set.
    _ = c.setenv("SKETERM_WEB_TEST_HOOKS", "1", 1);

    var gpa_state: std.heap.DebugAllocator(.{ .safety = true }) = .{};
    const gpa = gpa_state.allocator();

    // Short private paths: sockaddr_un caps at ~108 bytes, so the
    // socket cannot live under a deep scratch directory.
    const tmpl = "/tmp/skweb-XXXXXX";
    @memcpy(g_dir[0..tmpl.len], tmpl);
    if (c.mkdtemp(@ptrCast(&g_dir)) == null) fail("mkdtemp");
    const dir = std.mem.span(@as([*:0]const u8, @ptrCast(&g_dir)));

    for (OWN_HELPER) |part| {
        var only: [64:0]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&only, "SKETERM_SMOKE_WEB_{s}_ONLY", .{part.name}, 0) catch unreachable;
        if (c.getenv(name.ptr) == null) continue;
        for (part.stages) |stage| stage(gpa, exe, dir);
        cleanup();
        if (gpa_state.deinit() == .leak) {
            say("smoke-web: FAIL leaked memory (see GPA report above)");
            return 1;
        }
        say("smoke-web: PASS (one part)");
        return 0;
    }

    var sock_buf: [96]u8 = undefined;
    const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/w.sock", .{dir}, 0) catch fail("socket path");
    var cache_buf: [96]u8 = undefined;
    const cache = std.fmt.bufPrintSentinel(&cache_buf, "{s}/cache", .{dir}, 0) catch fail("cache path");

    // ── Spawn the helper ──────────────────────────────────────────
    //
    // Pinned to headless software rendering: 22 of the stages below
    // assert on pixels in the memfd, and the GPU path delivers dma-buf
    // planes instead. The GPU path gets its own helper in stage 24.
    const pid = spawnHelper(exe, sock.ptr, cache.ptr, "--ozone-platform=headless", null, false);
    g_pid = pid;

    var cl = Client{ .gpa = gpa, .fd = connectWithRetry(sock.ptr, sock.len) };

    // ── Stage 1: handshake ────────────────────────────────────────
    cl.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web" });
    {
        const deadline = nowMs() + 15_000;
        while (cl.ack_proto == 0 and nowMs() < deadline) cl.pump(100);
    }
    if (cl.ack_proto != proto.PROTO_VERSION) fail("stage 1 handshake: no hello_ack with proto 1");
    if (!cl.acks(.frames_shm)) fail("stage 1 handshake: hello_ack lacks the frames-shm capability");
    if (!cl.acks(.tls)) fail("stage 1 handshake: hello_ack lacks the tls capability");
    if (!cl.acks(.permissions)) fail("stage 1 handshake: hello_ack lacks the permissions capability");
    if (!cl.acks(.reader_ids)) fail("stage 1 handshake: hello_ack lacks the reader-ids capability");
    if (!cl.acks(.semantic_request_ids)) fail("stage 1 handshake: hello_ack lacks semantic request ids");
    pass("stage 1 handshake");

    // ── Stage 2: paint into the shared memfd ──────────────────────
    cl.send(proto.ViewCreate{ .view = view_id, .w = 800, .h = 600, .scale_x1000 = 1000, .context = 0 });
    if (!cl.waitBufferAfter(0, 20_000)) fail("stage 2 paint: no frame_buffer for the new view");
    if (cl.fb.?.w != 800 or cl.fb.?.h != 600) fail("stage 2 paint: frame_buffer geometry is not 800x600");
    cl.navigate(red_page);
    if (!cl.waitCenterColor(.{ 0, 0, 255 }, 20_000)) fail("stage 2 paint: centre pixel never turned red");
    pass("stage 2 paint (memfd frame, centre pixel red)");
    // Focused run for the accessibility family (stages 22k and 36),
    // the READER_ONLY precedent.
    if (c.getenv("SKETERM_SMOKE_WEB_A11Y_ONLY") != null) {
        runA11yStages(&cl);
        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.deinit();
        reapHelperTimeout(pid, "a11y-only teardown", 15_000);
        cleanup();
        say("smoke-web: PASS (a11y only)");
        return 0;
    }

    // Focused run for the repaint fence (stage 22r).
    if (c.getenv("SKETERM_SMOKE_WEB_REPAINT_ONLY") != null) {
        runRepaintStage(&cl);
        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.deinit();
        reapHelperTimeout(pid, "repaint-only teardown", 15_000);
        cleanup();
        say("smoke-web: PASS (repaint only)");
        return 0;
    }
    if (c.getenv("SKETERM_SMOKE_WEB_SHARE_ONLY") != null) {
        runClientShareStage(&cl);
        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.deinit();
        reapHelperTimeout(pid, "share-only teardown", 15_000);
        cleanup();
        say("smoke-web: PASS (client's share only)");
        return 0;
    }
    if (c.getenv("SKETERM_SMOKE_WEB_SCRIPTLESS_ONLY") != null) {
        runScriptlessStage(&cl);
        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.deinit();
        reapHelperTimeout(pid, "scriptless-only teardown", 15_000);
        cleanup();
        say("smoke-web: PASS (script-less page only)");
        return 0;
    }
    if (c.getenv("SKETERM_SMOKE_WEB_MOTION_ONLY") != null) {
        runMotionStage(&cl, gpa);
        pass("stage 3d motion replay");
        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.deinit();
        reapHelperTimeout(pid, "motion-only teardown", 15_000);
        cleanup();
        say("smoke-web: PASS (motion only)");
        return 0;
    }

    // ── Stage 3: trusted click ────────────────────────────────────
    cl.navigate(click_page);
    if (!cl.waitCenterColor(.{ 255, 0, 0 }, 20_000)) fail("stage 3 click: button page never painted blue");
    cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
    cl.clickCenter();
    if (!cl.waitTitle("result:trusted=true", 15_000)) {
        std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
        fail("stage 3 click: no trusted click reported by the page");
    }
    pass("stage 3 trusted click");

    // ── Stage 3b: a trusted SPA route change keeps the helper alive ─
    // CEF 151.3.18 crashes in ReadAnythingSoftNavigationObserver after
    // this transition unless ImmersiveReadAnything is disabled: Alloy
    // windowless WebContents has no Chrome TabInterface, but that
    // observer used the crash-only GetFromContents accessor.
    {
        var http = HttpProbe{ .body = spa_page };
        if (!http.start()) fail("stage 3b SPA: HTTP fixture did not start");
        var url_buf: [128]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch fail("stage 3b SPA url");
        cl.navigate(url);
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
        const learn_id = cl.idOfLine("link \"Learn SPA Route\"") orelse {
            std.debug.print("smoke-web: stage 3b snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 3b SPA: route link was absent from the semantic tree");
        };
        const acted = cl.act_seq;
        cl.send(proto.SemAction{
            .view = view_id,
            .id = learn_id,
            .action = @intFromEnum(proto.SemAct.click),
            .arg = "",
        });
        if (!cl.waitSeq(&cl.act_seq, acted, 20_000) or cl.act_ok != 1)
            fail("stage 3b SPA: trusted semantic click failed");
        if (!cl.waitTitle("spa:trusted=true:/learn", 15_000))
            fail("stage 3b SPA: the trusted route transition did not finish");
        _ = cl.drive(2_000, 0);
        const path = cl.evalWait("location.pathname", false, 15_000);
        if (std.mem.indexOf(u8, path, "/learn") == null)
            fail("stage 3b SPA: helper survived but lost the soft-navigation route");
        http.shutdown();
    }
    pass("stage 3b trusted SPA soft navigation");

    // ── Stage 3c: CSP without unsafe-eval - the spliced lane ───────
    // eval() of a string dies under `script-src` with no 'unsafe-eval';
    // the helper re-sends the code compiled INTO the command script, so
    // an EXPRESSION still answers and a statement list gets a described
    // refusal instead of a 120s timeout. The same page proves the act
    // echoes (what a click resolved to) and the landed-value read after
    // a framework-style input recreation.
    {
        var http = HttpProbe{ .body = csp_eval_page, .extra_headers = csp_header };
        if (!http.start()) fail("stage 3c CSP: HTTP fixture did not start");
        var url_buf: [128]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch fail("stage 3c CSP url");
        cl.navigate(url);
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
        if (!cl.waitSem("link \"CSP Link\"", 20_000)) fail("stage 3c CSP: no snapshot of the fixture");

        const two = cl.evalWait("1+1", false, 20_000);
        if (std.mem.indexOf(u8, two, "\"value\":2") == null) {
            std.debug.print("smoke-web: CSP eval said {s}\n", .{two});
            fail("stage 3c CSP: an expression did not evaluate under CSP");
        }
        const dom = cl.evalWait("document.querySelectorAll('a').length", false, 20_000);
        if (std.mem.indexOf(u8, dom, "\"value\":1") == null)
            fail("stage 3c CSP: a DOM-reading expression did not evaluate under CSP");
        const stmt = cl.evalWait("var x = 3; x + 1", false, 20_000);
        if (std.mem.indexOf(u8, stmt, "one expression") == null) {
            std.debug.print("smoke-web: CSP statement eval said {s}\n", .{stmt});
            fail("stage 3c CSP: a statement list did not get the described expression-only refusal");
        }

        const link_id = cl.idOfLine("link \"CSP Link\"") orelse fail("stage 3c CSP: no id for the link");
        {
            const seq = cl.act_seq;
            cl.send(proto.SemAction{
                .view = view_id,
                .id = link_id,
                .action = @intFromEnum(proto.SemAct.click),
                .arg = "",
            });
            if (!cl.waitSeq(&cl.act_seq, seq, 20_000) or cl.act_ok != 1) fail("stage 3c CSP: click failed");
            const msg = cl.act_msg[0..cl.act_msg_len];
            if (std.mem.indexOf(u8, msg, "on link \"CSP Link\"") == null) {
                std.debug.print("smoke-web: click said \"{s}\"\n", .{msg});
                fail("stage 3c CSP: the click result did not echo what the id resolved to");
            }
        }

        const field_id = cl.idOfLine("textbox \"vfield\"") orelse fail("stage 3c CSP: no id for the input");
        {
            const seq = cl.act_seq;
            cl.send(proto.SemAction{
                .view = view_id,
                .id = field_id,
                .action = @intFromEnum(proto.SemAct.set_value),
                .arg = "abcdef",
            });
            if (!cl.waitSeq(&cl.act_seq, seq, 20_000)) fail("stage 3c CSP: no set_value result");
            const msg = cl.act_msg[0..cl.act_msg_len];
            if (cl.act_ok != 1 or std.mem.indexOf(u8, msg, "replaced while typing") == null) {
                std.debug.print("smoke-web: set_value said \"{s}\"\n", .{msg});
                fail("stage 3c CSP: a recreated input did not report the replacement with its landed value");
            }
        }
        http.shutdown();
    }
    pass("stage 3c CSP spliced eval, act echoes, landed value");

    // ── Stage 3d: recorded-motion replay ──────────────────────────
    runMotionStage(&cl, gpa);
    pass("stage 3d motion replay");

    // ── Stage 4: keyboard text entry ──────────────────────────────
    cl.navigate(input_page);
    cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
    // `autofocus` acts some time after the load, and a key before it is lost.
    const focus_by = nowMs() + 10_000;
    while (std.mem.indexOf(u8, cl.evalWait("document.activeElement.tagName", false, 5_000), "INPUT") == null) {
        if (nowMs() > focus_by) fail("stage 4 typing: the field never had the focus");
        _ = cl.drive(20, 0);
    }
    cl.typeKey(0x68, "h");
    cl.typeKey(0x69, "i");
    if (!cl.waitTitle("typed:hi", 15_000)) {
        std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
        fail("stage 4 typing: the page did not receive \"hi\"");
    }
    pass("stage 4 typing");

    // ── Stage 5: resize announces a new buffer ────────────────────
    {
        const old_buf = cl.fb.?.buf_id;
        const seq = cl.fb_seq;
        const dmg = cl.dmg_seq;
        cl.send(proto.ViewResize{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000 });
        if (!cl.waitBufferAfter(seq, 20_000)) fail("stage 5 resize: no new frame_buffer");
        const fb = cl.fb.?;
        if (fb.buf_id == old_buf) fail("stage 5 resize: buf_id was not replaced");
        if (fb.w != 640 or fb.h != 480) fail("stage 5 resize: new buffer is not 640x480");
        if (!cl.waitDamageAfter(dmg, 20_000)) fail("stage 5 resize: no damage for the new buffer");
        cl.mapBuffer();
        _ = cl.pixel(fb.w / 2, fb.h / 2);
        cl.send(proto.FrameRelease{ .view = view_id, .buf_id = old_buf });
        pass("stage 5 resize (new buffer mapped at 640x480)");
    }

    // ── Stage 6: popup request is reported, never opened ───────────
    cl.navigate(popup_page);
    cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
    // The click is RETRIED: a page whose first compositor frame has not
    // landed yet swallows input, and this stage has always been the one
    // that notices (the HiDPI stage was moved to the end for the same
    // reason). One click plus a settle is a race; five is not.
    {
        var tries: u8 = 0;
        while (tries < 5 and !cl.sawPopup("example.invalid")) : (tries += 1) {
            cl.clickCenter();
            _ = cl.drive(400, 0);
        }
    }
    if (!cl.waitPopup("example.invalid", 15_000)) fail("stage 6 popup: no ev_popup_request for the opened url");
    if (cl.popup_view != view_id) fail("stage 6 popup: ev_popup_request carried the wrong opener view");
    // A popup opened from a click IS gesture-backed: the GUI's default
    // popup policy opens exactly these and blocks the rest, so the flag
    // has to be right in both directions.
    if (cl.popup_gesture != 1) fail("stage 6 popup: a clicked window.open was not reported as a user gesture");
    pass("stage 6 popup request (gesture-backed)");

    // ── Stage 6b: the engine blocks a gestureless popup itself ─────
    // MEASURED, and the reason the GUI's `block-gestureless` policy is
    // a second line of defence rather than the only one: Chromium's own
    // popup blocker eats a `window.open` with no user activation BEFORE
    // on_before_popup runs, so no `ev_popup_request` is posted at all.
    // The wire's gesture flag is still what the policy keys on (a
    // `block-all` policy, and any future engine without a blocker of
    // its own, need it); its absent-means-gesture default is covered by
    // the protocol unit tests, which can produce a payload this engine
    // never will.
    cl.popup_gesture = 0xff;
    cl.popup_len = 0;
    cl.navigate(popup_auto_page);
    _ = cl.drive(3000, 0);
    if (cl.sawPopup("auto.invalid")) fail("stage 6b popup: the engine forwarded a gestureless window.open");
    pass("stage 6b gestureless popup (never reaches the client)");

    // ── Stage 6c: a REAL popup, opener intact, shape reported ──────
    // With the policy pushed as ALLOW the engine really opens the
    // popup: `window.open` answers a handle, the helper announces ONE
    // engine-minted view whose `chromeless`/`w`/`h` carry the
    // requested shape, `window.opener` works inside it, messages cross
    // in both directions, and `window.close()` from the popup comes
    // back as `page_popup_closed`. A featureless open reports
    // `chromeless = 0`, and BLOCK mode still cancels and reports the
    // request. Two loopback origins, because a popup relationship
    // between two data: documents has nothing to relate.
    {
        var child = HttpProbe{ .body = popup_child_page };
        if (!child.start()) fail("stage 6c popup: popup HTTP fixture did not start");
        var child_url_buf: [128]u8 = undefined;
        const child_url = std.fmt.bufPrint(&child_url_buf, "http://127.0.0.1:{d}/pp", .{child.lis.port}) catch fail("stage 6c popup url");
        var opener_html: [2048]u8 = undefined;
        const opener_body = std.fmt.bufPrint(&opener_html, popup_opener_fmt, .{child_url}) catch fail("stage 6c opener html");
        var opener = HttpProbe{ .body = opener_body };
        if (!opener.start()) fail("stage 6c popup: opener HTTP fixture did not start");
        var opener_url_buf: [128]u8 = undefined;
        const opener_url = std.fmt.bufPrint(&opener_url_buf, "http://127.0.0.1:{d}/", .{opener.lis.port}) catch fail("stage 6c opener url");

        cl.send(proto.PopupPolicySet{ .view = view_id, .mode = proto.popup_mode_allow });
        cl.send(proto.UploadWatch{ .view = view_id, .enabled = 1 });
        cl.popup_len = 0;
        cl.pp_opened_seq = 0;
        cl.pp_closed_seq = 0;
        cl.navigate(opener_url);
        if (!cl.waitTitle("opener:ready", 20_000)) fail("stage 6c popup: the opener page never loaded");
        cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
        {
            var tries: u8 = 0;
            while (tries < 5 and !std.mem.startsWith(u8, cl.titleSlice(), "opened:")) : (tries += 1) {
                cl.clickCenter();
                _ = cl.drive(400, 0);
            }
        }
        if (!cl.waitTitle("opened:handle:popup", 15_000)) {
            std.debug.print("smoke-web: opener title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 6c popup: a clicked window.open under ALLOW did not answer a handle");
        }
        {
            const deadline = nowMs() + 15_000;
            while (cl.pp_opened_seq == 0 and nowMs() < deadline) cl.pump(50);
        }
        if (cl.pp_opened_seq != 1) fail("stage 6c popup: no ev_page_popup{opened} for the real popup");
        if (cl.pp_owner != view_id) fail("stage 6c popup: ev_page_popup named the wrong opener view");
        if (cl.pp_view < proto.ENGINE_VIEW_BASE) fail("stage 6c popup: the popup view id is not engine-minted");
        if (cl.pp_chromeless != 1) fail("stage 6c popup: a 'popup,width,height' open was not reported chromeless");
        if (cl.pp_w != 500 or cl.pp_h != 600) {
            std.debug.print("smoke-web: popup shape was {d}x{d}\n", .{ cl.pp_w, cl.pp_h });
            fail("stage 6c popup: the requested 500x600 shape did not reach the client");
        }
        if (cl.sawPopup("127.0.0.1")) fail("stage 6c popup: an ALLOWED popup was also reported as a blocked request");
        // Opener relationship and the two message directions.
        if (!cl.waitPopupTitle("opener:yes", 20_000)) {
            std.debug.print("smoke-web: popup title was \"{s}\"\n", .{cl.pp_title[0..cl.pp_title_len]});
            fail("stage 6c popup: window.opener was null inside the popup");
        }
        if (!cl.waitTitle("opened:handle:popup|got:popup", 15_000))
            fail("stage 6c popup: the popup's postMessage never reached the opener");
        if (!cl.waitPopupTitle("opener:yes|roundtrip:ok", 15_000))
            fail("stage 6c popup: the opener's postMessage reply never reached the popup");
        const popup_view_1 = cl.pp_view;
        // The popup closes ITSELF (an OAuth flow's last act).
        _ = cl.evalWaitView(popup_view_1, "setTimeout(function(){window.close();},50);1", false, 15_000);
        {
            const deadline = nowMs() + 15_000;
            while (cl.pp_closed_seq == 0 and nowMs() < deadline) cl.pump(50);
        }
        if (cl.pp_closed_seq != 1) fail("stage 6c popup: no ev_page_popup{closed} after the popup called window.close()");
        if (cl.pp_view != popup_view_1) fail("stage 6c popup: the closed event named a different view");
        if (cl.pp_opened_seq != 1) fail("stage 6c popup: more than one popup was opened for one click");
        pass("stage 6c real popup (handle, one chromeless 500x600 view, opener + postMessage both ways, self-close reported)");

        // ── Stage 6d: a featureless open is a plain (chromed) popup ──
        _ = cl.evalWait("mode='plain';1", false, 15_000);
        cl.resetTitle();
        _ = cl.evalWait("log=[];document.title='plain:ready';1", false, 15_000);
        if (!cl.waitTitle("plain:ready", 15_000)) fail("stage 6d popup: the opener did not switch modes");
        {
            var tries: u8 = 0;
            while (tries < 5 and !std.mem.startsWith(u8, cl.titleSlice(), "opened:")) : (tries += 1) {
                cl.clickCenter();
                _ = cl.drive(400, 0);
            }
        }
        if (!cl.waitTitle("opened:handle:plain", 15_000)) fail("stage 6d popup: a featureless window.open did not answer a handle");
        {
            const deadline = nowMs() + 15_000;
            while (cl.pp_opened_seq < 2 and nowMs() < deadline) cl.pump(50);
        }
        if (cl.pp_opened_seq != 2) fail("stage 6d popup: no ev_page_popup{opened} for the featureless popup");
        if (cl.pp_chromeless != 0) fail("stage 6d popup: a featureless window.open was reported chromeless");
        if (cl.pp_view == popup_view_1) fail("stage 6d popup: the second popup reused the first popup's view id");
        // Its file chooser is intercepted because the opener's is: nobody
        // sends `upload_watch` for the popup here, and an un-intercepted
        // chooser would leave the page unable to answer the eval below.
        {
            const pv = cl.pp_view;
            cl.send(proto.ViewShow{ .view = pv });
            cl.send(proto.InputFocus{ .view = pv, .focused = 1 });
            _ = cl.evalWaitView(pv, chooser_js, false, 15_000);
            const up0 = cl.up_seq;
            var tries: u8 = 0;
            while (tries < 5 and cl.up_seq == up0) : (tries += 1) {
                cl.clickAt(pv, 60, 40);
                _ = cl.waitSeq(&cl.up_seq, up0, 1_500);
            }
            if (cl.up_seq == up0) fail("stage 6d popup: a file chooser opened in a popup was never reported");
            if (cl.up_view != pv or cl.up_req != 0 or cl.up_chooser == 0) fail("stage 6d popup: the popup's chooser was reported for another view or request");
            if (std.mem.indexOf(u8, cl.evalWaitView(pv, "'still'+'alive'", false, 15_000), "stillalive") == null)
                fail("stage 6d popup: the popup's page stalled on its file chooser");
        }
        // The client retires it, the way a user closing the tab does.
        cl.send(proto.ViewDestroy{ .view = cl.pp_view });
        _ = cl.drive(500, 0);
        pass("stage 6d featureless popup (chromeless = 0, its file chooser intercepted like the opener's)");

        cl.send(proto.UploadWatch{ .view = view_id, .enabled = 0 });

        // ── Stage 6e: BLOCK mode cancels and reports the request ─────
        cl.send(proto.PopupPolicySet{ .view = view_id, .mode = proto.popup_mode_block });
        cl.popup_len = 0;
        cl.popup_gesture = 0xff;
        cl.resetTitle();
        _ = cl.evalWait("log=[];document.title='block:ready';1", false, 15_000);
        if (!cl.waitTitle("block:ready", 15_000)) fail("stage 6e popup: the opener did not reset");
        {
            var tries: u8 = 0;
            while (tries < 5 and !cl.sawPopup("127.0.0.1")) : (tries += 1) {
                cl.clickCenter();
                _ = cl.drive(400, 0);
            }
        }
        if (!cl.waitPopup("127.0.0.1", 15_000)) fail("stage 6e popup: BLOCK mode posted no ev_popup_request");
        if (cl.popup_view != view_id) fail("stage 6e popup: ev_popup_request named the wrong opener");
        if (cl.popup_gesture != 1) fail("stage 6e popup: the blocked request lost its user gesture");
        _ = cl.drive(1000, 0);
        if (cl.pp_opened_seq != 2) fail("stage 6e popup: BLOCK mode still opened a real popup");
        pass("stage 6e block mode (cancelled, reported as ev_popup_request)");

        opener.shutdown();
        child.shutdown();
        cl.pp_view = 0;
        if (cl.pp_fb_fd >= 0) _ = c.close(cl.pp_fb_fd);
        cl.pp_fb_fd = -1;
    }

    // ── Stage 7: history navigation ───────────────────────────────
    cl.navigate(red_page);
    cl.navigate(blue_page);
    cl.send(proto.NavAction{ .view = view_id, .action = @intFromEnum(proto.NavAct.back) });
    if (!cl.waitCanForward(20_000)) fail("stage 7 nav_action: no ev_nav_state with can_fwd=1 after going back");
    pass("stage 7 nav_action back");

    // ── Stage 8: semantic snapshot, ids stable across two requests ─
    if (!cl.acks(.semantic)) fail("stage 8 semantic: hello_ack lacks the semantic capability");
    cl.navigate(form_page);
    cl.resetSem();
    cl.snapshot(1, 1);
    {
        const want = [_][]const u8{
            "heading \"Semantic Form\"",
            "link \"Alpha\"",
            "textbox \"Name\"",
            "button \"Go\"",
        };
        for (want) |needle| {
            if (!cl.waitSem(needle, 20_000)) {
                std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
                fail("stage 8 semantic: the snapshot is missing an expected node");
            }
        }
    }
    const go_id = cl.idOfLine("button \"Go\"") orelse fail("stage 8 semantic: no id on the button line");
    const lbl_id = cl.idOfLine("paragraph \"before\"") orelse fail("stage 8 semantic: no id on the label line");
    const long_id = cl.idOfExpandMarker() orelse fail("stage 8 semantic: the long paragraph was not truncated");
    {
        // A second FULL snapshot must reuse the same ids.
        cl.resetSem();
        cl.snapshot(1, 1);
        if (!cl.waitSem("button \"Go\"", 20_000)) fail("stage 8 semantic: no second snapshot");
        const again = cl.idOfLine("button \"Go\"") orelse fail("stage 8 semantic: no id on the second button line");
        if (again != go_id) fail("stage 8 semantic: the button's stable id changed between snapshots");
    }
    pass("stage 8 semantic snapshot (roles, names, stable ids)");

    // ── Stage 9: trusted sem_act click and the delta it causes ─────
    cl.resetTitle();
    cl.resetSem();
    {
        const seq = cl.act_seq;
        cl.send(proto.SemAction{
            .view = view_id,
            .id = go_id,
            .action = @intFromEnum(proto.SemAct.click),
            .arg = "",
        });
        if (!cl.waitSeq(&cl.act_seq, seq, 20_000)) fail("stage 9 sem_act: no sem_act_result");
        if (cl.act_ok != 1 or cl.act_id != go_id) fail("stage 9 sem_act: the act failed");
        if (!cl.waitTitle("clicked:trusted=true", 15_000)) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 9 sem_act: the click was not trusted");
        }
    }
    // Coalescing means the delta is ANSWERED, never pushed: ask for it.
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.auto), 1);
    if (std.mem.indexOf(u8, cl.semLog(), "~ [") == null) fail("stage 9 delta: no changed-node line in the reply");
    if (std.mem.indexOf(u8, cl.semLog(), "after") == null) fail("stage 9 delta: the changed label is missing");
    {
        var mark: [64]u8 = undefined;
        const changed = std.fmt.bufPrint(&mark, "~ [{d}]", .{lbl_id}) catch fail("bufPrint");
        if (std.mem.indexOf(u8, cl.semLog(), changed) == null) {
            std.debug.print("smoke-web: delta was:\n{s}\n", .{cl.semLog()});
            fail("stage 9 delta: the label's own id is not marked changed");
        }
        if (cl.sem_kind != @intFromEnum(proto.SnapKind.delta)) fail("stage 9 delta: the snapshot was not a delta");
        if (std.mem.indexOf(u8, cl.semLast(), "Semantic Form") != null) {
            std.debug.print("smoke-web: delta was:\n{s}\n", .{cl.semLast()});
            fail("stage 9 delta: unchanged siblings leaked into the delta");
        }
    }
    pass("stage 9 sem_act trusted click + delta");

    // ── Stage 10: expand a truncated paragraph ─────────────────────
    {
        const seq = cl.exp_seq;
        cl.send(proto.SemExpand{ .view = view_id, .id = long_id, .off = 0, .len = 4096 });
        if (!cl.waitSeq(&cl.exp_seq, seq, 20_000)) fail("stage 10 sem_expand: no sem_expand_result");
        const text = cl.exp_text[0..cl.exp_len];
        if (std.mem.indexOf(u8, text, "ENDOFLONG") == null) {
            std.debug.print("smoke-web: expand returned \"{s}\"\n", .{text});
            fail("stage 10 sem_expand: the expansion did not reach the end of the paragraph");
        }
    }
    pass("stage 10 sem_expand");

    // ── Stage 10b: act never scrolls a target that is already hit ──
    // Centring a sticky-column button scrolled its table to the far end;
    // a visible, hit target must be clicked where it is, and a target
    // below the fold must still be brought into view.
    {
        cl.resetTitle();
        cl.navigate(sticky_page);
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
        if (!cl.waitSem("button \"Far Button\"", 20_000)) {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 10b sticky: no snapshot of the sticky table page");
        }
        const row_id = cl.idOfLine("button \"Row Action\"") orelse fail("stage 10b sticky: no id on the row button");
        const far_id = cl.idOfLine("button \"Far Button\"") orelse fail("stage 10b sticky: no id on the far button");
        const acts = [_]struct { id: u32, action: proto.SemAct }{
            .{ .id = row_id, .action = .scroll_into_view },
            .{ .id = row_id, .action = .click },
        };
        for (acts) |a| {
            const seq = cl.act_seq;
            cl.send(proto.SemAction{ .view = view_id, .id = a.id, .action = @intFromEnum(a.action), .arg = "" });
            if (!cl.waitSeq(&cl.act_seq, seq, 20_000) or cl.act_ok != 1) fail("stage 10b sticky: the act on the row button failed");
            if (a.action == .scroll_into_view and std.mem.indexOf(u8, cl.act_msg[0..cl.act_msg_len], "already in view") == null) {
                std.debug.print("smoke-web: scroll_into_view said \"{s}\"\n", .{cl.act_msg[0..cl.act_msg_len]});
                fail("stage 10b sticky: scroll_into_view moved a button that was already in view");
            }
        }
        if (!cl.waitTitle("sticky:0:true", 15_000)) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 10b sticky: the click scrolled the table (or did not land, or was untrusted)");
        }
        const after = cl.evalWait("document.getElementById('wrap').scrollLeft+','+scrollY", false, 15_000);
        if (std.mem.indexOf(u8, after, "\"value\":\"0,0\"") == null) {
            std.debug.print("smoke-web: scrollLeft,scrollY after the click: {s}\n", .{after});
            fail("stage 10b sticky: acting on a visible sticky-column button moved the page");
        }
        const seq = cl.act_seq;
        cl.send(proto.SemAction{ .view = view_id, .id = far_id, .action = @intFromEnum(proto.SemAct.click), .arg = "" });
        if (!cl.waitSeq(&cl.act_seq, seq, 20_000) or cl.act_ok != 1) fail("stage 10b sticky: the act on the far button failed");
        if (!cl.waitTitle("far:true:moved", 15_000)) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 10b sticky: a button below the fold was not scrolled into view and clicked");
        }
    }
    pass("stage 10b act leaves a visible sticky-column target in place, scrolls an offscreen one");

    // ── Stage 11: cross-navigation id carrying ─────────────────────
    cl.navigate(nav_page_a);
    cl.resetSem();
    cl.snapshot(1, 1);
    if (!cl.waitSem("link \"Three\"", 20_000)) fail("stage 11 cross-nav: no snapshot of the first page");
    const three_id = cl.idOfLine("link \"Three\"") orelse fail("stage 11 cross-nav: no id for a nav link");
    cl.navigate(nav_page_b);
    // The carry is reported by the first snapshot CONSUMED after the
    // navigation (nothing is pushed for the navigation itself).
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.auto), 1);
    if (std.mem.indexOf(u8, cl.semLog(), "carried [") == null) {
        std.debug.print("smoke-web: post-navigation payload was:\n{s}\n", .{cl.semLog()});
        fail("stage 11 cross-nav: the navigation did not carry any ids");
    }
    cl.resetSem();
    cl.snapshot(1, 1);
    if (!cl.waitSem("link \"Three\"", 20_000)) fail("stage 11 cross-nav: no snapshot of the second page");
    {
        const carried = cl.idOfLine("link \"Three\"") orelse fail("stage 11 cross-nav: no id after the navigation");
        if (carried != three_id) fail("stage 11 cross-nav: the shared nav link did not keep its id");
    }
    pass("stage 11 cross-navigation id carrying");

    // ── Stage 11b: a modal hides the page; closing it restores ids ─
    // The differ binds ids to the element for the document's lifetime,
    // so the chrome that a modal made inert comes back under its old
    // ids and is summarised on one line instead of re-sent in full.
    cl.resetTitle();
    cl.navigate(modal_page);
    // The query must reach THIS document: sent straight after the
    // navigate, a loaded host answered it from the previous page.
    if (!cl.waitTitle("Hosts", 20_000)) fail("stage 11b modal: the modal page never loaded");
    // A query BEFORE any walk of this document solicits one instead of
    // answering "no snapshot yet": act-by-name right after an open with
    // the first snapshot skipped must not cost a snapshot turn.
    {
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.find_text), .arg = "Hosts" });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage 11b modal: no sem_query_result before the first walk");
        if (std.mem.indexOf(u8, cl.queryPayload(), "link \"Hosts\"") == null) {
            std.debug.print("smoke-web: query result was:\n{s}\n", .{cl.queryPayload()});
            fail("stage 11b modal: a query before the first walk did not solicit one");
        }
    }
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
    if (!cl.waitSem("link \"Hosts\"", 20_000)) fail("stage 11b modal: no snapshot of the page");
    const hosts_link = cl.idOfLine("link \"Hosts\"") orelse fail("stage 11b modal: no id for the nav link");
    _ = cl.evalWait("openDlg(); 1", false, 20_000);
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.auto), 1);
    if (!cl.waitSem("alertdialog", 20_000)) fail("stage 11b modal: the dialog never appeared in a snapshot");
    if (std.mem.indexOf(u8, cl.semLog(), "link \"Hosts\"") != null) fail("stage 11b modal: inert chrome was still listed");
    _ = cl.evalWait("closeDlg(); 1", false, 20_000);
    // A peek in between (what web_wait polls with) must not consume
    // the base: the restore is still owed to the next real snapshot.
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.peek), 1);
    if (std.mem.indexOf(u8, cl.semLog(), "restored") != null or std.mem.indexOf(u8, cl.semLog(), "[") != null)
        fail("stage 11b modal: a peek snapshot carried tree content");
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.auto), 1);
    if (!cl.waitSem("restored unchanged:", 20_000)) {
        std.debug.print("smoke-web: post-close payload was:\n{s}\n", .{cl.semLog()});
        fail("stage 11b modal: closing the dialog did not report the page as restored");
    }
    if (std.mem.indexOf(u8, cl.semLog(), "+ [") != null) fail("stage 11b modal: restored chrome was re-sent as additions");
    if (std.mem.indexOf(u8, cl.semLog(), "- [") == null) fail("stage 11b modal: the dialog's removal was not reported");
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
    if (!cl.waitSem("link \"Hosts\"", 20_000)) fail("stage 11b modal: no snapshot after the dialog closed");
    {
        const after = cl.idOfLine("link \"Hosts\"") orelse fail("stage 11b modal: no id after the dialog closed");
        if (after != hosts_link) fail("stage 11b modal: the nav link did not keep its id across the modal");
    }
    pass("stage 11b modal hide/restore");

    // ── Stage 12: reader-mode extraction ───────────────────────────
    cl.navigate(article_page);
    {
        const seq = cl.md_seq;
        cl.send(proto.SemRead{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, seq, 20_000)) fail("stage 12 sem_read: no sem_read_result");
        const markdown = cl.md[0..cl.md_len];
        if (std.mem.indexOf(u8, markdown, "# Article Heading") == null) {
            std.debug.print("smoke-web: markdown was:\n{s}\n", .{markdown});
            fail("stage 12 sem_read: the article heading is missing from the markdown");
        }
        if (std.mem.indexOf(u8, markdown, "second paragraph") == null) {
            fail("stage 12 sem_read: the article body is missing from the markdown");
        }
        // Tables and form controls are what an admin page is made of;
        // reader mode used to reduce such a page to its heading.
        if (std.mem.indexOf(u8, markdown, "| Name | Type |\n| --- | --- |\n| local | Docker |\n| remote | SSH |") == null) {
            std.debug.print("smoke-web: markdown was:\n{s}\n", .{markdown});
            fail("stage 12 sem_read: the table is missing from the markdown");
        }
        // A component library's list is an ARIA table built from divs.
        if (std.mem.indexOf(u8, markdown, "**Fleet**\n| Host |\n| --- |\n| aria cell |") == null) {
            std.debug.print("smoke-web: markdown was:\n{s}\n", .{markdown});
            fail("stage 12 sem_read: the ARIA table is missing from the markdown");
        }
        if (std.mem.indexOf(u8, markdown, "- Owner: jelle") == null or
            std.mem.indexOf(u8, markdown, "- Tier: Pro") == null or
            std.mem.indexOf(u8, markdown, "- [x] Enabled") == null)
        {
            std.debug.print("smoke-web: markdown was:\n{s}\n", .{markdown});
            fail("stage 12 sem_read: form controls are missing from the markdown");
        }
    }
    // The form query: what Apply would submit, from the live tree, with
    // values and states, no DOM script.
    {
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
        if (!cl.waitSem("textbox \"Owner\"", 20_000)) fail("stage 12 form: no snapshot of the article page");
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.form), .arg = "" });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage 12 form: no form query result");
        const payload = cl.queryPayload();
        if (std.mem.indexOf(u8, payload, "textbox \"Owner\" value=\"jelle\"") == null or
            std.mem.indexOf(u8, payload, "checkbox \"Enabled\" (checked)") == null or
            std.mem.indexOf(u8, payload, "combobox \"Tier\"") == null)
        {
            std.debug.print("smoke-web: form query result was:\n{s}\n", .{payload});
            fail("stage 12 form: the controls are not listed with their values and states");
        }
    }
    const disclosure_md = cl.md[0..cl.md_len];
    if (std.mem.indexOf(u8, disclosure_md, "[collapsed] Setup fee?") == null or
        std.mem.indexOf(u8, disclosure_md, "[expanded] Monthly fee?") == null or
        std.mem.indexOf(u8, disclosure_md, "Visible fee answer") == null or
        std.mem.indexOf(u8, disclosure_md, "Hidden fee answer") != null) fail("reader: disclosure state/content mismatch");
    if (std.mem.indexOf(u8, disclosure_md, "![](about:blank?diagram)") == null or
        std.mem.indexOf(u8, disclosure_md, "System overview") == null or
        std.mem.indexOf(u8, disclosure_md, "?decoration") != null) fail("reader: lost captioned image or included decorative image");
    pass("stage 12 sem_read");

    // ── Stage 12b: a div grid — rows, reader table, within_text, echo ──
    // FRITZ!OS shape: 688 divs, zero <tr>, no roles. Both readers were
    // blind to the one thing on the page, and the only way to a row's
    // Edit was an nth index over identical buttons.
    cl.navigate(grid_page);
    cl.resetSem();
    cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
    if (!cl.waitSem("row \"PC-3 / LAN 3 / 10.47.1.3 / Edit\"", 20_000)) {
        std.debug.print("smoke-web: grid snapshot was:\n{s}\n", .{cl.semLog()});
        fail("stage 12b grid: repeated div siblings were not listed as rows");
    }
    if (std.mem.indexOf(u8, cl.semLog(), "] list {6 children}") == null and std.mem.indexOf(u8, cl.semLog(), "] list ") == null and std.mem.indexOf(u8, cl.semLog(), "] list\n") == null)
        fail("stage 12b grid: the rows' container is not a list");
    {
        const seq = cl.md_seq;
        cl.send(proto.SemRead{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, seq, 20_000)) fail("stage 12b grid: no sem_read_result");
        const markdown = cl.md[0..cl.md_len];
        if (std.mem.indexOf(u8, markdown, "PC-3 LAN 3 10.47.1.3 [button] Edit") == null or
            std.mem.indexOf(u8, markdown, "| ---") != null)
        {
            std.debug.print("smoke-web: markdown was:\n{s}\n", .{markdown});
            fail("stage 12b grid: div rows lost their content or invented a table header");
        }
        // A bare div with text beside the rows is a paragraph, not
        // nothing (the footer OUTSIDE the densest region is dropped by
        // the reader's region choice, deliberately).
        if (std.mem.indexOf(u8, markdown, "Six devices are known") == null) {
            std.debug.print("smoke-web: markdown was:\n{s}\n", .{markdown});
            fail("stage 12b grid: leaf div text is missing from the markdown");
        }
    }
    // within_text: the Edit in the row that says 10.47.1.30, and ONLY
    // that one; "10.47.1.3" is in two rows and must be refused.
    var edit5: u32 = 0;
    {
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.within_text), .arg = "{\"text\":\"10.47.1.30\",\"name\":\"Edit\",\"role\":\"button\"}" });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage 12b grid: no within_text result");
        const payload = cl.queryPayload();
        if (std.mem.indexOf(u8, payload, "anchor [") == null or std.mem.indexOf(u8, payload, "row \"PC-5 / LAN 5 / 10.47.1.30 / Edit\" 1 matches") == null) {
            std.debug.print("smoke-web: within_text result was:\n{s}\n", .{payload});
            fail("stage 12b grid: within_text did not anchor on the one row carrying the text");
        }
        const line = std.mem.indexOf(u8, payload, "] button \"Edit\"") orelse fail("stage 12b grid: no Edit candidate line");
        const open = std.mem.lastIndexOfScalar(u8, payload[0..line], '[') orelse fail("stage 12b grid: malformed candidate line");
        edit5 = std.fmt.parseInt(u32, payload[open + 1 .. line], 10) catch fail("stage 12b grid: candidate id did not parse");
    }
    {
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{ .view = view_id, .kind = @intFromEnum(proto.SemQuery.within_text), .arg = "{\"text\":\"10.47.1.3\",\"name\":\"Edit\"}" });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage 12b grid: no second within_text result");
        if (std.mem.indexOf(u8, cl.queryPayload(), "ambiguous") == null) {
            std.debug.print("smoke-web: within_text result was:\n{s}\n", .{cl.queryPayload()});
            fail("stage 12b grid: a substring shared by two rows was not refused as ambiguous");
        }
    }
    // The click lands in row 5 and the echo SAYS row 5.
    {
        const seq = cl.act_seq;
        cl.send(proto.SemAction{ .view = view_id, .id = edit5, .action = @intFromEnum(proto.SemAct.click), .arg = "" });
        if (!cl.waitSeq(&cl.act_seq, seq, 20_000) or cl.act_ok != 1) fail("stage 12b grid: click on the row's Edit failed");
        const msg = cl.act_msg[0..cl.act_msg_len];
        if (std.mem.indexOf(u8, msg, "in row \"PC-5 / LAN 5 / 10.47.1.30 / Edit\"") == null) {
            std.debug.print("smoke-web: click said \"{s}\"\n", .{msg});
            fail("stage 12b grid: the click echo does not name the row");
        }
        if (!cl.waitTitle("edit:5", 20_000)) fail("stage 12b grid: the click did not land on row 5's Edit");
    }
    // An id nobody issued is refused with a reason, not a bare "unknown id".
    {
        const seq = cl.act_seq;
        cl.send(proto.SemAction{ .view = view_id, .id = 900_000, .action = @intFromEnum(proto.SemAct.click), .arg = "" });
        if (!cl.waitSeq(&cl.act_seq, seq, 20_000) or cl.act_ok != 0) fail("stage 12b grid: a bogus id was acted on");
        if (std.mem.indexOf(u8, cl.act_msg[0..cl.act_msg_len], "never issued") == null) {
            std.debug.print("smoke-web: bogus act said \"{s}\"\n", .{cl.act_msg[0..cl.act_msg_len]});
            fail("stage 12b grid: the unknown-id refusal does not say why");
        }
    }
    pass("stage 12b div grid");

    // ── Stage 12c: reader shapes that used to read as textContent ──
    cl.navigate(reader_shapes_page);
    {
        const seq = cl.md_seq;
        cl.send(proto.SemRead{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, seq, 20_000)) fail("stage 12c reader shapes: no sem_read_result");
        const md = cl.md[0..cl.md_len];
        const want = [_][]const u8{
            "# LogoNews\n",
            "## Welkom bij de Stad\n",
            "Visible text here.",
            "1. [Story A](https://ex.test/a) ([ex.test](https://ex.test/from))\n12 points by [alice](https://ex.test/user) [1 hour ago](https://ex.test/item?id=1) | [5 comments](https://ex.test/item?id=1)",
            "- [Maak een afspraak](https://ex.test/afspraak)\n",
            "Price 10 EUR\n\nAdd to cart",
            "- E-mail: (empty)",
            "[Tracked](https://ex.test/p?id=7#part) [Bare](https://ex.test/q)",
        };
        const banned = [_][]const u8{ "SECRET-HIDDEN", "ARIA-HIDDEN", "MENU-ITEM", "[](", "![](", "afspraak) Maak", "Price 10 EURAdd", "\n\nE-mail\n", "utm_", "fbclid" };
        for (want) |w| if (std.mem.indexOf(u8, md, w) == null) {
            std.debug.print("smoke-web: missing {s}\nmarkdown was:\n{s}\n", .{ w, md });
            fail("stage 12c reader shapes: an expected reader line is missing");
        };
        for (banned) |b| if (std.mem.indexOf(u8, md, b) != null) {
            std.debug.print("smoke-web: unexpected {s}\nmarkdown was:\n{s}\n", .{ b, md });
            fail("stage 12c reader shapes: the markdown carries soup the reader must drop");
        };
    }
    pass("stage 12c reader shapes");

    // ── Stage 41: reader ids activate one exact, fresh entity ──────
    cl.navigate(reader_ids_page);
    {
        const seq = cl.md_seq;
        cl.sem_result_request = 0;
        cl.sendSemantic(4101, proto.SemReadIds{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, seq, 20_000)) fail("stage 41 reader ids: no sem_read_ids_result");
        if (cl.sem_result_request != 4101) fail("stage 41 reader ids: rich read lost its request id");
        if (cl.rich_id == 0 or cl.rich_doc == 0 or cl.rich_rev == 0)
            fail("stage 41 reader ids: the actionable reader link has no stable revision-stamped id");
        if (!std.mem.eql(u8, cl.rich_kind[0..cl.rich_kind_len], "link"))
            fail("stage 41 reader ids: the reader entity kind is not link");
        if (!std.mem.eql(u8, cl.rich_text[0..cl.rich_text_len], "Activate Reader Target"))
            fail("stage 41 reader ids: the reader entity text names the wrong node");
        cl.resetTitle();
        const acted = cl.act_seq;
        cl.sem_result_request = 0;
        cl.sendSemantic(4102, proto.SemActGuarded{
            .view = view_id,
            .doc_gen = cl.rich_doc,
            .rev = cl.rich_rev,
            .id = cl.rich_id,
            .guard = cl.rich_guard,
            .action = @intFromEnum(proto.SemAct.click),
            .arg = "",
        });
        if (!cl.waitSeq(&cl.act_seq, acted, 20_000)) fail("stage 41 reader ids: no guarded act result");
        if (cl.sem_result_request != 4102) fail("stage 41 reader ids: guarded action lost its request id");
        if (cl.act_ok != 1 or cl.act_id != cl.rich_id) fail("stage 41 reader ids: guarded act failed");
        if (!cl.waitTitle("reader:trusted=true", 15_000)) {
            std.debug.print("stage 41 reader ids: title was {s}\n", .{cl.titleSlice()});
            fail("stage 41 reader ids: reader id did not activate exactly its trusted target");
        }

        // Two same-kind operations can overlap on the correlated wire.
        // Delay the first so the second answers first, then prove both
        // late callbacks retain their own client request identity.
        _ = cl.evalWait("document.documentElement.setAttribute('data-sketerm-delay-read','1200');'armed'", false, 20_000);
        const concurrent = cl.md_seq;
        cl.sendSemantic(4103, proto.SemReadIds{ .view = view_id });
        cl.sendSemantic(4104, proto.SemReadIds{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, concurrent, 20_000)) fail("stage 41 reader ids: concurrent rich read did not answer");
        if (cl.sem_result_request != 4104) fail("stage 41 reader ids: immediate rich reply matched the older request");
        if (!cl.waitSeq(&cl.md_seq, concurrent + 1, 20_000)) fail("stage 41 reader ids: delayed rich callback never arrived");
        if (cl.sem_result_request != 4103) fail("stage 41 reader ids: delayed rich callback lost its request id");

        // Re-read, mutate only the target href, then prove the action
        // fingerprint refuses it even though semantic revisions
        // deliberately ignore href changes for ordinary snapshot ids.
        const read2 = cl.md_seq;
        cl.send(proto.SemReadIds{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, read2, 20_000)) fail("stage 41 reader ids: no second rich read");
        const doc = cl.rich_doc;
        const rev = cl.rich_rev;
        const id = cl.rich_id;
        const guard = cl.rich_guard;
        _ = cl.evalWait("document.getElementById('reader-go').href='#changed';'mutated'", false, 20_000);
        const stale = cl.act_seq;
        cl.send(proto.SemActGuarded{
            .view = view_id,
            .doc_gen = doc,
            .rev = rev,
            .id = id,
            .guard = guard,
            .action = @intFromEnum(proto.SemAct.click),
            .arg = "",
        });
        if (!cl.waitSeq(&cl.act_seq, stale, 20_000)) fail("stage 41 reader ids: no stale act result");
        if (cl.act_ok != 0 or std.mem.indexOf(u8, cl.act_msg[0..cl.act_msg_len], "stale reader id") == null) {
            std.debug.print("stage 41 reader ids: stale act ok={d} msg={s}\n", .{ cl.act_ok, cl.act_msg[0..cl.act_msg_len] });
            fail("stage 41 reader ids: a changed entity was not honestly refused as stale");
        }

        // A legacy read and a rich read sent into a context that then
        // navigates must be reissued against the new context, not hang
        // or accept the old page's late reply.
        cl.navigate(reader_ids_page);
        _ = cl.evalWait("document.documentElement.setAttribute('data-sketerm-delay-read','1200');'armed'", false, 20_000);
        const legacy_nav = cl.md_seq;
        cl.send(proto.SemRead{ .view = view_id });
        cl.send(proto.Navigate{ .view = view_id, .url = reader_nav_page });
        if (!cl.waitSeq(&cl.md_seq, legacy_nav, 20_000)) fail("stage 41 reader ids: legacy read hung across navigation");
        if (std.mem.indexOf(u8, cl.md[0..cl.md_len], "NAVIGATION-READ-MARKER") == null)
            fail("stage 41 reader ids: legacy read was not reissued on the new document");

        cl.navigate(reader_ids_page);
        _ = cl.evalWait("document.documentElement.setAttribute('data-sketerm-delay-read','1200');'armed'", false, 20_000);
        const rich_nav = cl.md_seq;
        cl.send(proto.SemReadIds{ .view = view_id });
        cl.send(proto.Navigate{ .view = view_id, .url = reader_nav_page });
        if (!cl.waitSeq(&cl.md_seq, rich_nav, 20_000)) fail("stage 41 reader ids: rich read hung across navigation");
        if (std.mem.indexOf(u8, cl.md[0..cl.md_len], "NAVIGATION-READ-MARKER") == null)
            fail("stage 41 reader ids: rich read was not reissued on the new document");

        // Navigation while the guarded action is waiting on its fresh
        // validation walk must answer stale explicitly and must not
        // activate a lookalike in the new page.
        cl.navigate(reader_ids_page);
        const read3 = cl.md_seq;
        cl.send(proto.SemReadIds{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, read3, 20_000)) fail("stage 41 reader ids: no rich read for guarded navigation race");
        _ = cl.evalWait("document.documentElement.setAttribute('data-sketerm-delay-snapshot','1200');'armed'", false, 20_000);
        const interrupted = cl.act_seq;
        cl.send(proto.SemActGuarded{
            .view = view_id,
            .doc_gen = cl.rich_doc,
            .rev = cl.rich_rev,
            .id = cl.rich_id,
            .guard = cl.rich_guard,
            .action = @intFromEnum(proto.SemAct.click),
            .arg = "",
        });
        cl.send(proto.Navigate{ .view = view_id, .url = reader_nav_page });
        if (!cl.waitSeq(&cl.act_seq, interrupted, 20_000)) fail("stage 41 reader ids: guarded action hung across navigation");
        if (cl.act_ok != 0 or std.mem.indexOf(u8, cl.act_msg[0..cl.act_msg_len], "stale reader id") == null)
            fail("stage 41 reader ids: guarded navigation race was not explicitly stale");
        if (std.mem.indexOf(u8, cl.title[0..cl.title_len], "reader:trusted") != null)
            fail("stage 41 reader ids: guarded navigation race clicked the old target");

        // A queued read behind an in-flight navigation is explicitly
        // canceled by stop_load. ERR_ABORTED must not leave the semantic
        // loading bit set or strand the client until its deadline.
        const stop_page = "data:text/html,<script>var t=Date.now();while(Date.now()-t<3000)</script><article><p>STOPPED</p></article>";
        const stopped = cl.md_seq;
        cl.send(proto.Navigate{ .view = view_id, .url = stop_page });
        cl.sendSemantic(4105, proto.SemReadIds{ .view = view_id });
        cl.send(proto.NavAction{ .view = view_id, .action = @intFromEnum(proto.NavAct.stop) });
        if (!cl.waitSeq(&cl.md_seq, stopped, 20_000)) fail("stage 41 reader ids: stopped navigation stranded a rich read");
        if (cl.sem_result_request != 4105 or std.mem.indexOf(u8, cl.md[0..cl.md_len], "loading was stopped") == null)
            fail("stage 41 reader ids: stop_load did not correlate the canceled rich read");
    }
    pass("stage 41 reader ids correlate overlap, refuse stale, and recover navigation/stop races");
    if (c.getenv("SKETERM_SMOKE_WEB_READER_ONLY") != null) {
        cl.send(proto.ViewDestroy{ .view = view_id });
        cl.deinit();
        reapHelperTimeout(pid, "reader-only teardown", 15_000);
        pass("reader-only semantic request correlation");
        cleanup();
        return 0;
    }

    // ── Stage 13: query the shadow tree ────────────────────────────
    // (covered by unit tests too; here it proves the frame round-trips)
    {
        cl.navigate(article_page);
        cl.resetSem();
        cl.snapshot(1, 1);
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{
            .view = view_id,
            .kind = @intFromEnum(proto.SemQuery.find_text),
            .arg = "Article",
        });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage 13 sem_query: no sem_query_result");
        if (std.mem.indexOf(u8, cl.queryPayload(), "Article Heading") == null) {
            std.debug.print("smoke-web: query result was:\n{s}\n", .{cl.queryPayload()});
            fail("stage 13 sem_query: the heading was not found in the shadow tree");
        }
    }
    pass("stage 13 sem_query");

    // ── Stage 38: a truncated list SAYS it was truncated ───────────
    //
    // The walk used to stop with no trace, and a caller cannot tell
    // "described in full" from "cut off here" — which is how it
    // concludes a control is not on the page. Three assertions, and the
    // middle one is what makes this stage fail if the feature is
    // removed: without the cap every row is described.
    // Built STATICALLY rather than by a script in a data: url — the
    // point of the stage is the walk, and a page whose content depends
    // on script execution adds a second thing that can fail.
    const listPage = struct {
        fn build(buf: []u8, rows: u32) []const u8 {
            var w = std.Io.Writer.fixed(buf);
            w.writeAll("data:text/html,<body><ul>") catch fail("stage 38: page buffer");
            var n: u32 = 1;
            while (n <= rows) : (n += 1) w.print("<li>row{d}</li>", .{n}) catch fail("stage 38: page buffer");
            w.writeAll("</ul></body>") catch fail("stage 38: page buffer");
            return buf[0..w.end];
        }
    }.build;

    // BELOW the cap first. It is the control: it proves the page shape
    // and the snapshot path are fine, so a failure on the long list
    // below is about the collapsing and nothing else.
    var rows_buf: [4096]u8 = undefined;
    const p20 = listPage(&rows_buf, 20);
    cl.navigate(p20);
    cl.resetSem();
    {
        const sq = cl.sem_seq;
        cl.send(proto.SemSnapshotReq{ .view = view_id, .mode = @intFromEnum(proto.SnapMode.full), .detail = 1, .scope = 0 });
        if (!cl.waitSeq(&cl.sem_seq, sq, 20_000)) {
            std.debug.print("stage 38: NO snapshot for the 20-row page ({d} bytes of url)\n", .{p20.len});
            fail("stage 38 truncation: no snapshot for the short list");
        }
    }
    if (!cl.waitSem("\"row20\"", 20_000)) fail("stage 38 truncation: the short list never reached the snapshot");
    // The page URL is echoed in the snapshot header and contains every
    // row verbatim, so assert on the NODE form (names render quoted)
    // rather than on the raw substring.
    if (std.mem.indexOf(u8, cl.semLog(), " more") != null)
        fail("stage 38 truncation: a list UNDER the cap was collapsed");

    var rows_buf2: [4096]u8 = undefined;
    cl.navigate(listPage(&rows_buf2, 60));
    cl.resetSem();
    {
        const sq = cl.sem_seq;
        cl.send(proto.SemSnapshotReq{ .view = view_id, .mode = @intFromEnum(proto.SnapMode.full), .detail = 1, .scope = 0 });
        if (!cl.waitSeq(&cl.sem_seq, sq, 20_000)) fail("stage 38 truncation: no snapshot for the long list");
    }
    if (!cl.waitSem("\"row50\"", 20_000)) fail("stage 38 truncation: the long list never reached the snapshot");
    {
        const log = cl.semLog();
        if (std.mem.indexOf(u8, log, "\"row60\"") != null)
            fail("stage 38 truncation: a row PAST the cap was described — nothing was collapsed");
        if (std.mem.indexOf(u8, log, "and 10 more") == null) {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{log});
            fail("stage 38 truncation: the omitted rows were not reported as a `more` node");
        }
    }
    pass("stage 38 a truncated list reports the omitted count");

    // ── Stage 13c: link hints (`visible` query = fresh rects + urls) ─
    // The GUI's hint overlay is widget-side and not smokeable here;
    // what this proves is the whole data path it consumes: the query
    // solicits a FRESH walk, the reply carries per-element rects and
    // link urls, and viewport clipping / disabled filtering hold.
    {
        cl.navigate(hints_page);
        const seq = cl.query_seq;
        cl.send(proto.SemQueryReq{
            .view = view_id,
            .kind = @intFromEnum(proto.SemQuery.visible),
            .arg = "800 600",
        });
        if (!cl.waitSeq(&cl.query_seq, seq, 20_000)) fail("stage 13c hints: no sem_query_result");
        const payload = cl.queryPayload();
        if (!std.mem.startsWith(u8, payload, "hints ")) {
            std.debug.print("smoke-web: hints payload was:\n{s}\n", .{payload});
            fail("stage 13c hints: reply is not a hints payload");
        }
        const parsed = (webhints.parse(gpa, payload) catch fail("stage 13c hints: parse error")) orelse
            fail("stage 13c hints: parse refused the payload");
        defer gpa.free(parsed);
        var alpha: ?webhints.Hint = null;
        var press = false;
        for (parsed) |h| {
            if (std.mem.endsWith(u8, h.url, "/alpha")) alpha = h;
            if (std.mem.eql(u8, h.name, "Press")) press = true;
            if (std.mem.endsWith(u8, h.url, "/far")) fail("stage 13c hints: off-viewport link was listed");
            if (std.mem.eql(u8, h.name, "Dead")) fail("stage 13c hints: disabled button was listed");
        }
        const a = alpha orelse fail("stage 13c hints: the alpha link is missing");
        if (!std.mem.eql(u8, a.role, "link")) fail("stage 13c hints: alpha's role is not link");
        if (!std.mem.eql(u8, a.name, "Alpha Link")) fail("stage 13c hints: alpha's name is wrong");
        if (a.w <= 0 or a.h <= 0) fail("stage 13c hints: alpha has no box");
        if (a.y < 0 or a.y >= 600) fail("stage 13c hints: alpha's rect is outside the viewport");
        if (!press) fail("stage 13c hints: the button is missing");
    }
    pass("stage 13c link hints (fresh rects, urls, viewport clip)");

    // ── Stage 13b: spontaneous churn coalesces into ONE delta ──────
    // A page that rebuilds identical rows and blinks a popup on a
    // timer, left alone for several quiesce cycles with nobody
    // consuming. The default snapshot must answer with exactly one
    // delta section in which the cancelled-out churn and the
    // re-rendered rows do not appear; the history opt-in must still
    // replay the churn revision by revision.
    {
        cl.navigate(churn_page);
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.full), 1); // the consumed baseline
        const row_id = cl.idOfLine("\"Alpha row one\"") orelse fail("stage 13b churn: no id for a list row");

        // Phase 1: churn with nobody consuming, then read the replay.
        cl.resetTitle();
        cl.clickCenter();
        if (!cl.waitTitle("churn:done1", 25_000)) fail("stage 13b churn: phase 1 never finished");
        {
            const until = nowMs() + 700; // the final mutation's quiesce walk
            while (nowMs() < until) cl.pump(50);
        }
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.history), 1);
        const hist_len = cl.semLast().len;
        if (std.mem.indexOf(u8, cl.semLast(), "Popup flash") == null)
            fail("stage 13b churn: the history replay lost the popup");
        if (std.mem.count(u8, cl.semLast(), "delta rev") < 2)
            fail("stage 13b churn: the history replay is not per-revision");

        // Phase 2: identical churn, consumed with the default mode.
        cl.resetTitle();
        cl.clickCenter();
        if (!cl.waitTitle("churn:done2", 25_000)) fail("stage 13b churn: phase 2 never finished");
        {
            const until = nowMs() + 700;
            while (nowMs() < until) cl.pump(50);
        }
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.auto), 1);
        const co = cl.semLast();
        if (cl.sem_kind != @intFromEnum(proto.SnapKind.delta))
            fail("stage 13b churn: the coalesced answer was not a delta");
        if (std.mem.count(u8, co, "delta rev") != 1) {
            std.debug.print("smoke-web: coalesced payload was:\n{s}\n", .{co});
            fail("stage 13b churn: expected exactly one delta section");
        }
        if (std.mem.indexOf(u8, co, "Popup") != null)
            fail("stage 13b churn: cancelled-out popup churn leaked into the delta");
        if (std.mem.indexOf(u8, co, "\n+ [") != null or std.mem.indexOf(u8, co, "\n- [") != null) {
            std.debug.print("smoke-web: coalesced payload was:\n{s}\n", .{co});
            fail("stage 13b churn: re-rendered identical rows leaked into the delta");
        }
        if (co.len * 3 >= hist_len) {
            std.debug.print("smoke-web: coalesced {d} bytes vs replay {d} bytes\n", .{ co.len, hist_len });
            fail("stage 13b churn: the coalesced delta is not materially smaller than the replay");
        }
        {
            var line: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&line, "stage 13b sizes: history replay {d} bytes, coalesced delta {d} bytes", .{ hist_len, co.len }) catch unreachable;
            say(msg);
        }
        // The rebuilt rows kept their ids across both phases.
        cl.resetSem();
        cl.snapshot(@intFromEnum(proto.SnapMode.full), 1);
        const again = cl.idOfLine("\"Alpha row one\"") orelse fail("stage 13b churn: the row vanished");
        if (again != row_id) fail("stage 13b churn: a re-rendered identical row lost its stable id");
    }
    pass("stage 13b churn coalescing (one delta, stable ids, history opt-in replays)");

    // ── Stage 14: a hostile page cannot forge or hijack ────────────
    {
        cl.navigate(attack_page);
        if (!cl.waitTitle("attack ", 15_000)) fail("stage 14 hostile page: the page never reported its attempts");
        const report = cl.titleSlice();
        const want = [_][]const u8{
            "early:hit=0 posted=0 slots=0 ovr=0",
            "late:hit=0 posted=0 slots=0 ovr=0",
        };
        for (want) |needle| {
            if (std.mem.indexOf(u8, report, needle) == null) {
                std.debug.print("smoke-web: the page reported \"{s}\"\n", .{report});
                fail("stage 14 hostile page: the page reached something it must not");
            }
        }
        // The true tree must still come back, with nothing of the page's
        // forgery in it.
        cl.resetSem();
        cl.snapshot(1, 1);
        if (!cl.waitSem("REALCONTENT", 20_000)) {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 14 hostile page: the real DOM did not come back");
        }
        if (std.mem.indexOf(u8, cl.semLog(), "FORGEDMARKER") != null or
            std.mem.indexOf(u8, cl.semLog(), "about:forged") != null)
        {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 14 hostile page: a forged reply reached the client");
        }
        // ... and the helper is still answering.
        const seq = cl.md_seq;
        cl.send(proto.SemRead{ .view = view_id });
        if (!cl.waitSeq(&cl.md_seq, seq, 20_000)) fail("stage 14 hostile page: the helper stopped answering");
        if (std.mem.indexOf(u8, cl.md[0..cl.md_len], "Attack Page") == null) {
            fail("stage 14 hostile page: sem_read did not return the real page");
        }
    }
    pass("stage 14 hostile page (no transport, no forgery, no hijack)");

    // ── Stage 15: sem_eval ─────────────────────────────────────────
    //
    // The escape hatch, and the one tool whose whole value is that it
    // degrades instead of failing: undefined, a cycle and a throw all
    // have to come back as something a caller can read, and a DOM
    // element has to come back addressable by web_act.
    {
        cl.navigate(form_page);
        cl.resetSem();
        cl.snapshot(1, 1);
        if (!cl.waitSem("button \"Go\"", 20_000)) fail("stage 15 eval: no full snapshot");
        const go_sid = cl.idOfLine("button \"Go\"") orelse fail("stage 15 eval: no id for the button");

        if (std.mem.indexOf(u8, cl.evalWait("1+1", false, 20_000), "\"value\":2") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{cl.evalPayload()});
            fail("stage 15 eval: a plain value did not come back");
        }
        if (cl.eval_ok != 1) fail("stage 15 eval: a plain value reported failure");

        // A DOM element serializes to the STABLE id, so the result can
        // be fed straight back into sem_act.
        {
            const json = cl.evalWait("document.getElementById('go')", false, 20_000);
            var want: [64]u8 = undefined;
            const needle = std.fmt.bufPrint(&want, "\"semantic_id\":{d}", .{go_sid}) catch unreachable;
            if (std.mem.indexOf(u8, json, needle) == null or
                std.mem.indexOf(u8, json, "\"role\":\"button\"") == null)
            {
                std.debug.print("smoke-web: eval said {s}\n", .{json});
                fail("stage 15 eval: a DOM node did not serialize to its semantic id");
            }
        }

        if (std.mem.indexOf(u8, cl.evalWait("undefined", false, 20_000), "\"__kind\":\"undefined\"") == null)
            fail("stage 15 eval: undefined did not degrade to a placeholder");
        if (std.mem.indexOf(u8, cl.evalWait("(function(){var a={};a.me=a;return a})()", false, 20_000), "\"__kind\":\"cyclic\"") == null)
            fail("stage 15 eval: a cycle did not degrade to a placeholder");
        {
            const json = cl.evalWait("throw new TypeError('boom')", false, 20_000);
            if (cl.eval_ok != 0) fail("stage 15 eval: a throw was reported as success");
            if (std.mem.indexOf(u8, json, "boom") == null or std.mem.indexOf(u8, json, "\"stack\"") == null) {
                std.debug.print("smoke-web: eval said {s}\n", .{json});
                fail("stage 15 eval: the exception lost its message or stack");
            }
        }
        {
            const json = cl.evalWait(
                "new Promise(function(r){setTimeout(function(){r(42)},50)})",
                true,
                20_000,
            );
            if (std.mem.indexOf(u8, json, "\"value\":42") == null) {
                std.debug.print("smoke-web: eval said {s}\n", .{json});
                fail("stage 15 eval: await did not resolve the promise");
            }
        }
    }
    pass("stage 15 sem_eval (values, DOM refs, degradation, throw, await)");

    // ── Stage 16: dropdowns, native AND custom ─────────────────────
    //
    // browser_choose used to be a tool of its own for exactly this;
    // set_value has to cover both or that capability was dropped.
    {
        cl.navigate(dropdown_page);
        cl.resetSem();
        cl.snapshot(1, 1);
        if (!cl.waitSem("combobox \"Country\"", 20_000)) {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 16 dropdown: no snapshot of the dropdown page");
        }
        const native_id = cl.idOfLine("combobox \"Country\"") orelse
            fail("stage 16 dropdown: no id for the native select");
        const combo_id = cl.idOfLine("combobox \"Pick a fruit\"") orelse {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 16 dropdown: no id for the custom combobox");
        };

        // Native <select>, chosen by option TEXT (not value).
        cl.resetTitle();
        {
            const seq = cl.act_seq;
            cl.send(proto.SemAction{
                .view = view_id,
                .id = native_id,
                .action = @intFromEnum(proto.SemAct.set_value),
                .arg = "Netherlands",
            });
            if (!cl.waitSeq(&cl.act_seq, seq, 20_000)) fail("stage 16 dropdown: no result for the native select");
            if (cl.act_ok != 1) {
                std.debug.print("smoke-web: act said \"{s}\"\n", .{cl.act_msg[0..cl.act_msg_len]});
                fail("stage 16 dropdown: the native select was not set");
            }
        }
        if (!cl.waitTitle("native:nl", 15_000)) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 16 dropdown: the native select fired no change event for the matching option");
        }

        // Custom ARIA dropdown: opened with a trusted click, its
        // option polled for, then clicked — also trusted. The page
        // reports UNTRUSTED/UNTRUSTEDOPT in its title if either was
        // scripted.
        cl.resetTitle();
        {
            const seq = cl.act_seq;
            cl.send(proto.SemAction{
                .view = view_id,
                .id = combo_id,
                .action = @intFromEnum(proto.SemAct.set_value),
                .arg = "Cherry",
            });
            if (!cl.waitSeq(&cl.act_seq, seq, 20_000)) fail("stage 16 dropdown: no result for the custom dropdown");
            const msg = cl.act_msg[0..cl.act_msg_len];
            if (cl.act_ok != 1 or std.mem.indexOf(u8, msg, "Cherry") == null) {
                std.debug.print("smoke-web: act said \"{s}\"\n", .{msg});
                fail("stage 16 dropdown: the custom dropdown did not report the picked option");
            }
        }
        if (!cl.waitTitle("picked:Cherry", 15_000)) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 16 dropdown: the custom option was never clicked (or the click was not trusted)");
        }
    }
    pass("stage 16 dropdowns (native select by text, custom ARIA listbox, both trusted)");

    // ── Stage 17: form validation state in the walk ────────────────
    //
    // What browser_form_state used to answer, now carried by every
    // snapshot: required/invalid/checked/disabled and the value —
    // with a password reported as a LENGTH, never its content.
    {
        cl.navigate(validation_page);
        cl.resetSem();
        cl.snapshot(1, 1);
        if (!cl.waitSem("textbox \"Email\"", 20_000)) {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLog()});
            fail("stage 17 form state: no snapshot of the validation page");
        }
        const log = cl.semLog();
        const email = lineContaining(log, "textbox \"Email\"") orelse fail("stage 17 form state: no email line");
        if (std.mem.indexOf(u8, email, "required") == null or std.mem.indexOf(u8, email, "invalid") == null) {
            std.debug.print("smoke-web: email line was: {s}\n", .{email});
            fail("stage 17 form state: required/invalid are missing from the states");
        }
        const box = lineContaining(log, "checkbox \"Terms\"") orelse fail("stage 17 form state: no checkbox line");
        if (std.mem.indexOf(u8, box, "checked") == null) fail("stage 17 form state: the checkbox is not reported checked");
        const btn = lineContaining(log, "button \"Submit\"") orelse fail("stage 17 form state: no button line");
        if (std.mem.indexOf(u8, btn, "disabled") == null) fail("stage 17 form state: the disabled button is not reported disabled");
        const pw = lineContaining(log, "textbox \"Password\"") orelse fail("stage 17 form state: no password line");
        if (std.mem.indexOf(u8, pw, "hunter22") != null) fail("stage 17 form state: a password VALUE reached the client");
        if (std.mem.indexOf(u8, pw, "(8 chars)") == null) {
            std.debug.print("smoke-web: password line was: {s}\n", .{pw});
            fail("stage 17 form state: the password length is not reported");
        }
    }
    pass("stage 17 form validation state (required/invalid/checked/disabled, masked password)");

    // ── Stage 18: HiDPI — physical buffer, logical input ────────────
    //
    // The scale contract (`protocol.ViewCreate`): w/h on
    // the wire stay LOGICAL, the announced buffer is
    // ceil(logical * scale), and the ENGINE must actually paint into
    // all of it. v1 pinned the scale to 1000 precisely because a
    // mismatched paint size made the helper drop every paint, so a
    // solid-colour page has to fill the far corner, not just the
    // logical-sized top-left quadrant.
    {
        const old_buf = cl.fb.?.buf_id;
        var seq = cl.fb_seq;
        cl.send(proto.ViewResize{ .view = view_id, .w = 400, .h = 300, .scale_x1000 = 2000 });
        if (!cl.waitBufferAfter(seq, 20_000)) fail("stage 18 hidpi: no frame_buffer for scale 2");
        {
            const fb = cl.fb.?;
            if (fb.w != 800 or fb.h != 600) fail("stage 18 hidpi: 400x300 at 2x did not announce an 800x600 buffer");
            if (fb.stride != 3200) fail("stage 18 hidpi: stride is not the physical width times 4");
        }
        cl.send(proto.FrameRelease{ .view = view_id, .buf_id = old_buf });

        cl.navigate(blue_page);
        if (!cl.waitCenterColor(.{ 255, 0, 0 }, 20_000)) fail("stage 18 hidpi: the page never painted at 2x");
        {
            const fb = cl.fb.?;
            cl.mapBuffer();
            const far = cl.pixel(fb.w - 1, fb.h - 1);
            if (far[0] < 200 or far[1] > 64 or far[2] > 64) {
                std.debug.print("smoke-web: far pixel was {any}\n", .{far});
                fail("stage 18 hidpi: the paint did not cover the whole physical buffer");
            }
        }

        // Input stays LOGICAL: a click at the logical centre must reach
        // the page as clientX/clientY 200,150 — physical coordinates
        // would land at 100,75.
        cl.navigate(click_page);
        if (!cl.waitCenterColor(.{ 255, 0, 0 }, 20_000)) fail("stage 18 hidpi: the click page never painted");
        cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
        cl.resetTitle();
        for ([_]proto.PointerKind{ .move, .down, .up }) |kind| {
            cl.send(proto.InputPointer{
                .view = view_id,
                .kind = @intFromEnum(kind),
                .x = 200,
                .y = 150,
                .button = 0,
                .clicks = if (kind == .move) 0 else 1,
                .mods = 0,
            });
        }
        if (!cl.waitTitle("result:trusted=true x=200 y=150", 15_000)) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 18 hidpi: input coordinates are not logical at 2x");
        }

        // A fractional scale (KWin/GNOME both do 1.5) rounds UP.
        seq = cl.fb_seq;
        cl.send(proto.ViewResize{ .view = view_id, .w = 101, .h = 100, .scale_x1000 = 1500 });
        if (!cl.waitBufferAfter(seq, 20_000)) fail("stage 18 hidpi: no frame_buffer for scale 1.5");
        {
            const fb = cl.fb.?;
            if (fb.w != 152 or fb.h != 150) fail("stage 18 hidpi: 101x100 at 1.5x is not a 152x150 buffer");
        }

        // ... and back down to 1x, which is a scale change in the other
        // direction and must shrink the buffer again.
        seq = cl.fb_seq;
        cl.send(proto.ViewResize{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1000 });
        if (!cl.waitBufferAfter(seq, 20_000)) fail("stage 18 hidpi: no frame_buffer back at 1x");
        if (cl.fb.?.w != 640 or cl.fb.?.h != 480) fail("stage 18 hidpi: the 1x buffer is not 640x480");
        pass("stage 18 hidpi (physical buffer, logical input, fractional scale)");
    }

    // ── Stage 19: paints above the old 60fps ceiling ───────────────
    //
    // CEF's windowless scheduler defaults `windowless_frame_rate` to 60;
    // the helper raises it (240, clamped by `view_max_fps`), so an
    // animating page has to paint faster than that on its own.
    {
        cl.navigate(anim_page);
        _ = cl.drive(500, 0); // let the animation get going
        const hot = cl.drive(2000, 0);
        const paint_fps = @divTrunc(@as(i64, hot.paints) * 1000, @max(hot.ms, 1));
        std.debug.print(
            "smoke-web: MEASURED uncapped: {d} paints ({d}/s) over {d} ms\n",
            .{ hot.paints, paint_fps, hot.ms },
        );
        if (paint_fps <= 65) fail("stage 19 fps: paints did not exceed the old 60fps windowless ceiling");

        // ... and the cap is honoured: `view_max_fps 30` must hold the
        // engine's scheduler to ~30 paints/s.
        cl.send(proto.ViewMaxFps{ .view = view_id, .fps = 30 });
        _ = cl.drive(300, 0); // let the new rate land
        const capped = cl.drive(2000, 0);
        const cap_fps = @divTrunc(@as(i64, capped.paints) * 1000, @max(capped.ms, 1));
        std.debug.print(
            "smoke-web: MEASURED capped at 30: {d} paints ({d}/s) over {d} ms\n",
            .{ capped.paints, cap_fps, capped.ms },
        );
        if (cap_fps < 20 or cap_fps > 40) fail("stage 19 fps: view_max_fps 30 did not produce ~30 paints/s");
        cl.send(proto.ViewMaxFps{ .view = view_id, .fps = 0 });
    }
    pass("stage 19 frame rate (above 60fps uncapped, ~30fps under view_max_fps 30)");

    // ── Stage 20: an idle page paints nothing ──────────────────────
    //
    // The other half of the deal: a page with nothing to show costs zero
    // paints, even under an OLDER client that still sends the retired
    // `frame_request` at 120/s (the helper accepts and ignores it).
    {
        cl.navigate(static_page);
        _ = cl.drive(1000, 0); // let the load's own paints finish
        const quiet = cl.drive(3000, 120);
        std.debug.print(
            "smoke-web: MEASURED static page: {d} old-client frame_requests, {d} paints over {d} ms\n",
            .{ quiet.requests, quiet.paints, quiet.ms },
        );
        if (quiet.requests < 200) fail("stage 20 idle: the rig did not actually send the old client's requests");
        if (quiet.paints != 0) fail("stage 20 idle: a static page painted while nothing changed");
        if (cl.fd < 0) fail("stage 20 idle: an old client's frame_request cost it the connection");
        // Left alone, the helper's own loop sleeps until the engine or a
        // client has something for it, instead of looking 200 times a second.
        // It looks that often for a moment after each thing the engine does,
        // and a busy machine spreads those out: one quiet stretch of three
        // is enough, a loop that never sleeps has none.
        if (builtin.os.tag == .linux) {
            _ = cl.drive(500, 0);
            const slept = for (0..3) |_| {
                const before = sleeps(g_pid);
                const rest = cl.drive(3000, 0);
                const turns = sleeps(g_pid) - before;
                std.debug.print("smoke-web: MEASURED still page left alone: the helper woke {d} times in {d} ms\n", .{ turns, rest.ms });
                if (before != 0 and turns <= 150) break true;
            } else false;
            if (!slept) fail("stage 20 idle: the helper keeps waking for a page that does nothing");
        }
    }
    pass("stage 20 idle page (zero paints, an old client's frame_requests ignored, the helper asleep)");

    // ── Stage 21: no client, page still alive — and boundable ──────
    //
    // Under the internal-scheduler default a client that stops asking
    // costs nothing: the engine paces itself. The page must stay alive
    // with ZERO requests, and `view_max_fps` must still bound it — the
    // lever the GUI would use on a view it cannot present.
    {
        cl.navigate(anim_page);
        _ = cl.drive(300, 0);
        const abandoned = cl.drive(1500, 0);
        std.debug.print(
            "smoke-web: MEASURED unattended: {d} paints in {d} ms with ZERO client requests\n",
            .{ abandoned.paints, abandoned.ms },
        );
        if (abandoned.requests != 0) fail("stage 21 unattended: the rig kept asking for frames");
        if (abandoned.paints == 0) fail("stage 21 unattended: the page froze once the client stopped asking");
        cl.send(proto.ViewMaxFps{ .view = view_id, .fps = 5 });
        _ = cl.drive(300, 0);
        const floored = cl.drive(1500, 0);
        std.debug.print(
            "smoke-web: MEASURED floored at 5: {d} paints in {d} ms\n",
            .{ floored.paints, floored.ms },
        );
        if (floored.paints > 15) fail("stage 21 unattended: view_max_fps 5 did not bound an unattended page");
        cl.send(proto.ViewMaxFps{ .view = view_id, .fps = 0 });
    }
    pass("stage 21 unattended (page alive with no client, bounded by view_max_fps)");

    // ── Stage 22: input paints immediately ─────────────────────────
    {
        cl.navigate(click_paint_page);
        _ = cl.drive(700, 0);
        const settled = cl.drive(300, 0);
        if (settled.paints != 0) fail("stage 22 input: the probe page was not quiet before the click");

        const before = cl.dmg_seq;
        const t0 = nowMs();
        cl.send(proto.InputFocus{ .view = view_id, .focused = 1 });
        cl.clickCenter();
        var latency: i64 = -1;
        while (nowMs() - t0 < 2000) {
            _ = cl.pumpRaw(1);
            if (cl.dmg_seq > before) {
                latency = nowMs() - t0;
                break;
            }
        }
        if (latency < 0) fail("stage 22 input: a click on a static page produced no paint");
        std.debug.print("smoke-web: MEASURED click-to-paint latency: {d} ms\n", .{latency});
        if (latency > 150) fail("stage 22 input: the paint after a click took more than 150 ms");
    }
    pass("stage 22 input paints (a click paints within a frame or two)");

    runRepaintStage(&cl);
    runClientShareStage(&cl);
    runScriptlessStage(&cl);

    // ── Stage 22b: a view created AT a url mints ONE document ──────
    //
    // `view_create` + `navigate` always loads about:blank first, and a
    // client settling on "a url loaded and nothing is in flight" can be
    // answered by that blank document — which is how `web_open` once
    // returned a first snapshot of an empty page. `view_create_url`
    // (capability `view-create-url`) removes the blank document
    // instead of asking every client to see past it.
    {
        if (!cl.acks(.view_create_url)) fail("stage 22b: hello_ack lacks the view-create-url capability");
        // View 1 was created blank at stage 2: the contrast this stage
        // exists for has to be REAL, not assumed.
        if (cl.blank_load_seq == 0) fail("stage 22b: no blank load was ever seen (the contrast is not being measured)");
        const blank_before = cl.blank_load_seq;
        const load_before = cl.load_seq;
        cl.resetSem();
        cl.send(proto.ViewCreateUrl{
            .view = url_view_id,
            .w = 400,
            .h = 300,
            .scale_x1000 = 1000,
            .context = 0,
            .url = form_page,
        });
        if (!cl.waitSeq(&cl.load_seq, load_before, 20_000)) fail("stage 22b: the view never finished a load");
        // The FIRST document is the page: doc 1 in the snapshot header.
        // A preceding about:blank would make it doc 2 — the exact shape
        // of the field report this stage guards.
        const seq = cl.sem_seq;
        cl.send(proto.SemSnapshotReq{
            .view = url_view_id,
            .mode = @intFromEnum(proto.SnapMode.full),
            .detail = 1,
            .scope = 0,
        });
        if (!cl.waitSeq(&cl.sem_seq, seq, 20_000)) fail("stage 22b: no sem_snapshot for the created-at-url view");
        if (std.mem.indexOf(u8, cl.semLast(), "button \"Go\"") == null) {
            std.debug.print("smoke-web: snapshot was:\n{s}\n", .{cl.semLast()});
            fail("stage 22b: the first snapshot does not describe the requested page");
        }
        if (!std.mem.startsWith(u8, cl.semLast(), "doc 1 ")) {
            std.debug.print("smoke-web: snapshot header was:\n{s}\n", .{cl.semLast()[0..@min(cl.semLast().len, 80)]});
            fail("stage 22b: the requested page is not the view's FIRST document");
        }
        if (cl.blank_load_seq != blank_before)
            fail("stage 22b: a blank document was loaded anyway");
        cl.send(proto.ViewDestroy{ .view = url_view_id });
    }
    pass("stage 22b view_create_url (one document, never about:blank)");

    // ── Stage 22c: a page with no background of its own ────────────
    //
    // Windowless CEF paints TRANSPARENT unless the browser is given an
    // opaque background_color, and a transparent frame reaches a client
    // as all-zero pixels — a screenshot of a perfectly healthy page,
    // uniformly black. Every other stage here styles its background, so
    // nothing caught it; this one deliberately does not.
    {
        const fbseq = cl.fb_seq;
        cl.send(proto.ViewCreateUrl{
            .view = bare_view_id,
            .w = 400,
            .h = 300,
            .scale_x1000 = 1000,
            .context = 0,
            .url = bare_page,
        });
        if (!cl.waitBufferAfter(fbseq, 20_000)) fail("stage 22c: no frame_buffer for the unstyled view");
        if (!cl.waitCenterColor(.{ 255, 255, 255 }, 20_000)) {
            const px = cl.pixel(cl.fb.?.w / 2, cl.fb.?.h / 2);
            std.debug.print("smoke-web: centre pixel was {any}\n", .{px});
            fail("stage 22c: an unstyled page did not paint on an opaque white canvas");
        }
        cl.send(proto.ViewDestroy{ .view = bare_view_id });
    }
    pass("stage 22c unstyled page (opaque white canvas, not a transparent/black frame)");

    // ── Stage 22d: request interception (content blocking) ─────────
    //
    // A seeded filter (||doubleclick.net^) must block a matching
    // subresource inline in the helper, and the counters + request log
    // must report it. No network is touched: the request is cancelled
    // at on_before_resource_load, before it ever leaves the process.
    {
        if (!cl.acks(.intercept)) fail("stage 22d: hello_ack lacks the intercept capability");
        // Read only what this stage's load adds: the log is the view's
        // whole history, so an earlier stage's requests would otherwise
        // fill the 64-entry page and push the blocked url off it.
        var log_from: u32 = 0;
        var pages: usize = 0;
        while (pages < 256) : (pages += 1) {
            if (!cl.pullLog(log_from, 15_000)) fail("stage 22d: the request log never answered");
            if (cl.int_log_next == log_from) break;
            log_from = cl.int_log_next;
        }
        cl.navigate(blocked_img_page);
        if (!cl.waitBlocked(1, 20_000)) {
            std.debug.print("smoke-web: intercept status blocked={d} total={d} rules={d}\n", .{ cl.int_blocked, cl.int_total, cl.int_rules });
            fail("stage 22d: the seeded filter did not block the doubleclick.net image");
        }
        if (cl.int_rules == 0) fail("stage 22d: no filter rules were loaded");
        if (!cl.pullLog(log_from, 15_000)) fail("stage 22d: the request log never answered");
        const log = cl.logSlice();
        if (std.mem.indexOf(u8, log, "doubleclick.net") == null)
            fail("stage 22d: the request log does not mention the blocked url");
        if (std.mem.indexOf(u8, log, "\"blocked\":true") == null)
            fail("stage 22d: the request log does not mark the entry blocked");

        // Disabling blocking for the view must stop new verdicts: reload
        // and the same image is no longer counted as blocked.
        const blocked_before = cl.int_blocked;
        cl.send(proto.InterceptSet{ .view = view_id, .enabled = 0 });
        cl.navigate(blocked_img_page);
        // Give the reload a moment; the counter must NOT climb.
        var i: usize = 0;
        while (i < 40) : (i += 1) {
            cl.send(proto.InterceptStatusReq{ .view = view_id });
            cl.pump(50);
        }
        if (cl.int_enabled != 0) fail("stage 22d: intercept_set(disable) was not reflected in the status");
        if (cl.int_blocked != blocked_before)
            fail("stage 22d: a request was blocked while blocking was disabled");
        // Re-enable so the view is left in the default state.
        cl.send(proto.InterceptSet{ .view = view_id, .enabled = 1 });
    }
    pass("stage 22d request interception (seeded filter blocks, log reports, toggle honoured)");

    // ── Stage 28: cosmetic filtering ───────────────────────────────
    //
    // A `##.smoke-ad` rule loaded through `intercept_lists` must hide
    // the matching element (display:none via the injected sheet) and
    // leave its sibling alone; the per-view shield toggle must gate
    // the hiding exactly like the network verdicts, and re-enabling
    // must bring it back on the next navigation.
    {
        if (!writeFile(dir, "cos.txt", "! smoke cosmetic list\n##.smoke-ad\n"))
            fail("stage 28: could not write the cosmetic list");
        var list_buf: [96]u8 = undefined;
        const list_path = std.fmt.bufPrint(&list_buf, "{s}/cos.txt", .{dir}) catch
            fail("stage 28: list path");
        const paths = [_][]const u8{list_path};
        cl.send(proto.InterceptLists{ .paths = &paths });

        cl.navigate(cosmetic_page);
        const hidden = cl.evalWait(
            "getComputedStyle(document.querySelector('.smoke-ad')).display",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, hidden, "\"value\":\"none\"") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{hidden});
            fail("stage 28: the cosmetic rule did not hide the matching element");
        }
        const kept = cl.evalWait(
            "getComputedStyle(document.getElementById('keep')).display",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, kept, "\"value\":\"block\"") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{kept});
            fail("stage 28: an unmatched element was hidden too");
        }

        // Shield off for the view = no cosmetic hiding either.
        cl.send(proto.InterceptSet{ .view = view_id, .enabled = 0 });
        cl.navigate(cosmetic_page);
        const shown = cl.evalWait(
            "getComputedStyle(document.querySelector('.smoke-ad')).display",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, shown, "\"value\":\"block\"") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{shown});
            fail("stage 28: the shield toggle did not disable cosmetic hiding");
        }
        cl.send(proto.InterceptSet{ .view = view_id, .enabled = 1 });
        cl.navigate(cosmetic_page);
        const rehidden = cl.evalWait(
            "getComputedStyle(document.querySelector('.smoke-ad')).display",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, rehidden, "\"value\":\"none\"") == null)
            fail("stage 28: re-enabling the shield did not restore cosmetic hiding");
    }
    pass("stage 28 cosmetic filtering (rule hides, sibling kept, shield gates)");

    // ── Stage 29: userscripts ──────────────────────────────────────
    //
    // A document-end userscript pushed via `us_script_set` must run on
    // a matching page and mutate the DOM; an empty replace-all set
    // must clear it so the next navigation runs nothing.
    {
        if (!cl.acks(.userscripts)) fail("stage 29: hello_ack lacks the userscripts capability");
        const scripts = [_]proto.UsScript{.{ .id = 1, .source = .{ .s = usc_source } }};
        cl.send(proto.UsScriptSet{ .scripts = &scripts });
        cl.navigate(usc_page_a);
        const marked = cl.evalWait(
            "(document.getElementById('usmark')||{}).textContent+'/'+document.title",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, marked, "FROM-USERSCRIPT/us-end-ok") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{marked});
            fail("stage 29: the document-end userscript did not mutate the DOM");
        }

        cl.send(proto.UsScriptSet{ .scripts = &.{} });
        cl.navigate(usc_page_a);
        const cleared = cl.evalWait("!!document.getElementById('usmark')", false, 20_000);
        if (std.mem.indexOf(u8, cleared, "\"value\":false") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{cleared});
            fail("stage 29: an empty replace-all set did not clear the userscript");
        }
    }
    pass("stage 29 userscripts (document-end DOM mutation, replace-all clears)");

    // ── Stage 30: userstyles ───────────────────────────────────────
    //
    // A pushed userstyle must apply INSTANTLY to the live page (no
    // reload), still be there after a navigation, and disappear from
    // the live page when the set is cleared.
    {
        const styles = [_]proto.UsStyle{.{
            .id = 1,
            .host = "",
            .css = .{ .s = "body{background-color:rgb(1,2,3) !important}" },
        }};
        cl.send(proto.UsStyleSet{ .styles = &styles });
        // No navigation between push and check: this asserts the
        // instant-apply path.
        const live = cl.evalWait(
            "getComputedStyle(document.body).backgroundColor",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, live, "rgb(1, 2, 3)") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{live});
            fail("stage 30: the userstyle did not apply to the live page");
        }

        cl.navigate(usc_page_b);
        const after_nav = cl.evalWait(
            "getComputedStyle(document.body).backgroundColor",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, after_nav, "rgb(1, 2, 3)") == null) {
            std.debug.print("smoke-web: eval said {s}\n", .{after_nav});
            fail("stage 30: the userstyle did not survive a navigation");
        }

        cl.send(proto.UsStyleSet{ .styles = &.{} });
        const gone = cl.evalWait(
            "getComputedStyle(document.body).backgroundColor",
            false,
            20_000,
        );
        if (std.mem.indexOf(u8, gone, "rgb(1, 2, 3)") != null) {
            std.debug.print("smoke-web: eval said {s}\n", .{gone});
            fail("stage 30: clearing the set did not remove the live style");
        }
    }
    pass("stage 30 userstyles (instant apply, survives navigation, clear removes)");
    // ── Stage 22e: discard destroys the browser, show brings it back ─
    //
    // `view_hide` only pauses the painting; `view_discard` (capability
    // `discard`) destroys the BROWSER and keeps the view record. The
    // properties that matter to a client are all checked here: the id
    // survives, a semantic request against a discarded view is ANSWERED
    // rather than left hanging, and the next `view_show` produces a
    // fresh frame buffer plus the same page again.
    {
        if (!cl.acks(.discard)) fail("stage 22e: hello_ack lacks the discard capability");
        cl.resetTitle();
        const fb_before = cl.fb_seq;
        cl.send(proto.ViewCreateUrl{
            .view = discard_view_id,
            .w = 400,
            .h = 300,
            .scale_x1000 = 1000,
            .context = 0,
            .url = discard_page,
        });
        if (!cl.waitBufferAfter(fb_before, 20_000)) fail("stage 22e: no frame_buffer for the new view");
        if (!cl.waitTitle("discard-me", 20_000)) fail("stage 22e: the page never reported its title");
        if (!cl.waitCenterColor(.{ 0, 255, 0 }, 20_000)) fail("stage 22e: the page never painted green");

        const fb_at_discard = cl.fb_seq;
        cl.send(proto.ViewHide{ .view = discard_view_id });
        cl.send(proto.ViewDiscard{ .view = discard_view_id });

        // A semantic request now has no page to reach. The helper must
        // still answer it: a silent drop is a client-side timeout, and
        // this rig would sit out the whole 20s below rather than fail
        // in one line.
        cl.resetSem();
        const sem_before = cl.sem_seq;
        cl.send(proto.SemSnapshotReq{
            .view = discard_view_id,
            .mode = @intFromEnum(proto.SnapMode.full),
            .detail = 1,
            .scope = 0,
        });
        if (!cl.waitSeq(&cl.sem_seq, sem_before, 20_000))
            fail("stage 22e: a discarded view never answered a snapshot request (it must not hang)");
        if (std.mem.indexOf(u8, cl.semLast(), "discarded") == null) {
            std.debug.print("smoke-web: snapshot of a discarded view was:\n{s}\n", .{cl.semLast()});
            fail("stage 22e: the discarded view's answer does not say it is discarded");
        }
        // Nothing may paint for a view with no browser.
        if (cl.fb_seq != fb_at_discard) fail("stage 22e: a discarded view announced a new buffer");

        // The revival: SAME view id, no re-create, no re-navigate.
        cl.resetTitle();
        cl.send(proto.ViewShow{ .view = discard_view_id });
        if (!cl.waitBufferAfter(fb_at_discard, 20_000))
            fail("stage 22e: showing a discarded view produced no fresh frame buffer");
        if (!cl.waitTitle("discard-me", 20_000))
            fail("stage 22e: the revived view did not load the url it was discarded holding");
        if (!cl.waitCenterColor(.{ 0, 255, 0 }, 20_000))
            fail("stage 22e: the revived view never repainted the page");
        cl.send(proto.ViewDestroy{ .view = discard_view_id });
    }
    pass("stage 22e view_discard (browser destroyed, answered while discarded, revived on show)");

    // ── Stage 22f: a bad certificate is HELD, not failed ───────────
    //
    // A real TLS server with a self-signed certificate, on loopback:
    // the only honest way to exercise `on_certificate_error`, since
    // nothing about a held request can be simulated from this side.
    // The whole stage SKIPS (never fails) when the host has no
    // `openssl`, because the rig must stay runnable without one.
    certStage(&cl, dir);
    // ── Stage 22d: print the page to a PDF file ────────────────────
    //
    // The helper writes the file itself (it is the process with the
    // page), so the assertion is on BYTES ON DISK, not on a reply: a
    // done event for a file that never appeared would be the whole bug
    // this stage exists to catch.
    {
        if (!cl.acks(.print_pdf)) fail("stage 22h print_pdf: hello_ack lacks the print-pdf capability");
        cl.navigate(article_page);
        var pdf_buf: [128]u8 = undefined;
        const pdf = std.fmt.bufPrintSentinel(&pdf_buf, "{s}/page.pdf", .{dir}, 0) catch fail("pdf path");
        const seq = cl.print_seq;
        cl.send(proto.PrintPdf{
            .view = view_id,
            .flags = proto.print_flag_background,
            .paper = @intFromEnum(proto.Paper.a4),
            .path = pdf,
        });
        if (!cl.waitSeq(&cl.print_seq, seq, 30_000)) fail("stage 22h print_pdf: no ev_print_pdf_done");
        if (cl.print_ok != 1) fail("stage 22h print_pdf: the helper reported a failure");
        if (!std.mem.eql(u8, cl.print_path[0..cl.print_path_len], pdf))
            fail("stage 22h print_pdf: the done event echoed a different path");

        const f = c.fopen(pdf.ptr, "rb") orelse fail("stage 22h print_pdf: no file at the requested path");
        defer _ = c.fclose(f);
        var head: [5]u8 = @splat(0);
        const n = c.fread(&head, 1, head.len, f);
        if (n != head.len or !std.mem.eql(u8, &head, "%PDF-"))
            fail("stage 22h print_pdf: the file does not start with a PDF magic header");
        _ = c.fseek(f, 0, c.SEEK_END);
        const size = c.ftell(f);
        if (size < 1000) fail("stage 22h print_pdf: the PDF is too small to hold a rendered page");
        std.debug.print("smoke-web: MEASURED pdf {d} bytes\n", .{size});
        if (cl.print_staged_len != 0) fail("stage 22h print_pdf: an unstaged print reported a staged path");
        // No `@page` rule and no new flag: the named sheet, upright.
        const a4 = readPdfShape(pdf, "stage 22h print_pdf");
        for (a4.pages[0..a4.count]) |p| {
            if (a4Orientation(p) != .portrait) fail("stage 22h print_pdf: a page is not a portrait A4 sheet");
        }
        if (a4.count == 0) fail("stage 22h print_pdf: the PDF has no pages");

        // STAGED (print-pdf-staging): the request path is only the
        // correlation key; the helper prints into a private file of its
        // own and names it, which is how a client on another host gets
        // the PDF. Nothing may appear at the request path.
        if (!cl.acks(.print_pdf_staging)) fail("stage 22h print_pdf: hello_ack lacks the print-pdf-staging capability");
        var key_buf: [128]u8 = undefined;
        const key = std.fmt.bufPrintSentinel(&key_buf, "{s}/staged-key.pdf", .{dir}, 0) catch fail("pdf key path");
        const staged_seq = cl.print_seq;
        cl.send(proto.PrintPdf{ .view = view_id, .flags = proto.print_flag_background, .paper = 0, .path = key, .stage = 1 });
        if (!cl.waitSeq(&cl.print_seq, staged_seq, 30_000)) fail("stage 22h print_pdf: no answer to a staged print");
        if (cl.print_ok != 1) fail("stage 22h print_pdf: the staged print failed");
        if (!std.mem.eql(u8, cl.print_path[0..cl.print_path_len], key))
            fail("stage 22h print_pdf: the staged answer did not echo the correlation key");
        if (cl.print_staged_len == 0) fail("stage 22h print_pdf: a staged print named no staged file");
        if (c.access(key.ptr, c.F_OK) == 0) fail("stage 22h print_pdf: a staged print wrote the request path too");
        {
            const sf = c.fopen(@ptrCast(&cl.print_staged), "rb") orelse fail("stage 22h print_pdf: the staged file does not exist");
            defer _ = c.fclose(sf);
            var shead: [5]u8 = @splat(0);
            if (c.fread(&shead, 1, shead.len, sf) != shead.len or !std.mem.eql(u8, &shead, "%PDF-"))
                fail("stage 22h print_pdf: the staged file is not a PDF");
        }
        _ = c.unlink(@ptrCast(&cl.print_staged));

        // A path nothing can write must come back as a FAILED print,
        // not as silence: a client waiting on a save would hang.
        const bad_seq = cl.print_seq;
        cl.send(proto.PrintPdf{
            .view = view_id,
            .flags = 0,
            .paper = 0,
            .path = "/proc/sketerm-no-such-dir/x.pdf",
        });
        if (!cl.waitSeq(&cl.print_seq, bad_seq, 30_000))
            fail("stage 22h print_pdf: an unwritable path produced no answer at all");
        if (cl.print_ok != 0) fail("stage 22h print_pdf: an unwritable path was reported as success");

        // A view that does not exist is answered too, for the same
        // reason.
        const gone_seq = cl.print_seq;
        cl.send(proto.PrintPdf{ .view = 9999, .flags = 0, .paper = 0, .path = pdf });
        if (!cl.waitSeq(&cl.print_seq, gone_seq, 10_000))
            fail("stage 22h print_pdf: an unknown view produced no answer at all");
        if (cl.print_ok != 0) fail("stage 22h print_pdf: an unknown view was reported as success");
    }
    pass("stage 22h print_pdf (real PDF on disk, failures answered)");
    cssPagePdfStage(&cl, dir);
    pass("stage 22h2 print_pdf css page (3 x 1440x810pt pages with text, staged too; A4 without the flag)");

    // ── Stage 22e: DevTools ────────────────────────────────────────
    //
    // `devtools_show` asks for the inspector as ANOTHER WINDOWLESS
    // VIEW: its own id, its own frame buffer, resizable and closable
    // through the frames every view uses, and no debugging PORT
    // anywhere. Whether the engine can do that is the engine's answer,
    // and BOTH answers are asserted here, because both are shipped
    // behaviour:
    //
    //   - a view id  -> it must really paint, resize and close;
    //   - `devtools = 0` + reason `windowed` -> the inspector is open
    //     in a window the ENGINE made (CEF 151 always lands here; see
    //     cefhost.adoptBrowser for the measurement).
    //
    // Either way the client is ANSWERED, which is the property that
    // keeps a GUI from waiting forever on a menu item.
    {
        if (!cl.acks(.devtools)) fail("stage 22i devtools: hello_ack lacks the devtools capability");
        cl.navigate(form_page);
        const seq = cl.dev_reply_seq;
        cl.send(proto.DevToolsShow{ .view = view_id, .x = 0, .y = 0 });
        if (!cl.waitSeq(&cl.dev_reply_seq, seq, 30_000)) fail("stage 22i devtools: no ev_devtools_view");

        if (cl.dev_view == 0) {
            const why = cl.dev_reason[0..cl.dev_reason_len];
            if (!std.mem.eql(u8, why, "windowed")) {
                std.debug.print("smoke-web: devtools refused with reason \"{s}\"\n", .{why});
                fail("stage 22i devtools: the helper opened no inspector at all");
            }
            std.debug.print(
                "smoke-web: MEASURED devtools: engine refused windowless rendering, inspector opened in its own window\n",
                .{},
            );
            // The refusal must not have taken the inspected view with
            // it, and asking again must still be answered.
            const again = cl.dev_reply_seq;
            cl.send(proto.DevToolsShow{ .view = view_id, .x = 0, .y = 0 });
            if (!cl.waitSeq(&cl.dev_reply_seq, again, 20_000))
                fail("stage 22i devtools: a second request went unanswered");
            const dmg = cl.dmg_seq;
            cl.navigate(blue_page);
            if (!cl.waitDamageAfter(dmg, 20_000)) fail("stage 22i devtools: the inspected view stopped painting");
            pass("stage 22i devtools (engine window fallback, answered and non-destructive)");
        } else {
            if (cl.dev_view < proto.ENGINE_VIEW_BASE)
                fail("stage 22i devtools: the inspector id is inside the client-allocated range");

            // It paints. The id must arrive BEFORE the buffer (a client
            // cannot place a frame for a view it has not been told
            // about), and pixels must follow.
            if (!cl.waitSeq(&cl.dev_fb_seq, 0, 30_000)) fail("stage 22i devtools: no frame_buffer for the inspector");
            if (!cl.waitSeq(&cl.dev_dmg_seq, 0, 30_000)) fail("stage 22i devtools: the inspector never painted");
            {
                const fb = cl.dev_fb.?;
                const size: usize = @as(usize, fb.stride) * @as(usize, fb.h);
                const addr = c.mmap(null, size, c.PROT_READ, c.MAP_SHARED, cl.dev_fb_fd, 0);
                if (addr == c.MAP_FAILED) fail("stage 22i devtools: the inspector buffer will not map");
                const bytes: [*]const u8 = @ptrCast(addr);
                var nonzero: usize = 0;
                var i: usize = 0;
                while (i < size) : (i += 997) {
                    if (bytes[i] != 0) nonzero += 1;
                }
                _ = c.munmap(@ptrCast(@constCast(bytes)), size);
                if (nonzero == 0) fail("stage 22i devtools: the inspector's frame is entirely blank");
            }

            // Resizing it is the ordinary view frame, with the ordinary
            // replacement buffer.
            {
                const fbseq = cl.dev_fb_seq;
                cl.send(proto.ViewResize{ .view = cl.dev_view, .w = 500, .h = 400, .scale_x1000 = 1000 });
                if (!cl.waitSeq(&cl.dev_fb_seq, fbseq, 20_000))
                    fail("stage 22i devtools: resizing the inspector announced no new buffer");
                const fb = cl.dev_fb.?;
                if (fb.w != 500 or fb.h != 400) fail("stage 22i devtools: the inspector buffer is not the requested size");
            }

            // Asking again while it is open hands back the SAME view
            // rather than a second inspector for one page.
            {
                const again = cl.dev_reply_seq;
                const first = cl.dev_view;
                cl.send(proto.DevToolsShow{ .view = view_id, .x = 0, .y = 0 });
                if (!cl.waitSeq(&cl.dev_reply_seq, again, 20_000)) fail("stage 22i devtools: no answer to a second request");
                if (cl.dev_view != first) fail("stage 22i devtools: a second request opened another inspector");
            }

            cl.send(proto.ViewDestroy{ .view = cl.dev_view });
            cl.dev_view = 0;
            // Closing the inspector must not take its target down.
            {
                const dmg = cl.dmg_seq;
                cl.navigate(blue_page);
                if (!cl.waitDamageAfter(dmg, 20_000)) fail("stage 22i devtools: the inspected view stopped painting");
            }
            pass("stage 22i devtools (inspector view: paints, resizes, deduplicates, closes)");
        }

        // A request for a view that does not exist is refused, not
        // ignored — the same "always answer" property, on the path
        // where nothing can be opened at all.
        {
            const bad = cl.dev_reply_seq;
            cl.send(proto.DevToolsShow{ .view = 9999, .x = 0, .y = 0 });
            if (!cl.waitSeq(&cl.dev_reply_seq, bad, 10_000))
                fail("stage 22i devtools: an unknown view produced no answer at all");
            if (cl.dev_view != 0) fail("stage 22i devtools: an unknown view was answered with an inspector");
        }
    }

    // ── Stage 22j: downloads ───────────────────────────────────────
    //
    // The offer is HELD (the engine decides no target until the client
    // answers), a decided path lands the exact bytes on disk with a
    // terminal `done` progress frame, and a decide-with-empty-path
    // cancels with a terminal `failed` frame — the "always answered"
    // property every held decision on this wire keeps.
    {
        if (!cl.acks(.downloads)) fail("stage 22j downloads: hello_ack lacks the downloads capability");

        // -- accept ----------------------------------------------------
        cl.navigate(download_page);
        const offer0 = cl.dl_offer_seq;
        cl.clickCenter();
        if (!cl.waitSeq(&cl.dl_offer_seq, offer0, 20_000))
            fail("stage 22j downloads: a clicked download anchor produced no ev_download_offer");
        if (cl.dl_view != view_id) fail("stage 22j downloads: the offer named the wrong view");
        if (!std.mem.eql(u8, cl.dl_name[0..cl.dl_name_len], "dl.bin"))
            fail("stage 22j downloads: the offer did not carry the anchor's download name");
        if (!std.mem.startsWith(u8, cl.dl_url[0..cl.dl_url_len], "data:"))
            fail("stage 22j downloads: the offer did not carry the source url");
        const first_id = cl.dl_id;

        var dl_buf: [128]u8 = undefined;
        const dl_path = std.fmt.bufPrintSentinel(&dl_buf, "{s}/dl1.bin", .{dir}, 0) catch fail("dl path");
        cl.send(proto.DownloadDecide{ .view = view_id, .id = first_id, .path = dl_path });
        if (!cl.waitDlTerminal(first_id, 30_000))
            fail("stage 22j downloads: no terminal ev_download_progress after deciding a path");
        if (cl.dl_done != 1) fail("stage 22j downloads: the decided download ended failed, not done");
        if (cl.dl_received != download_bytes.len)
            fail("stage 22j downloads: the done frame's received count is not the payload size");

        const f = c.fopen(dl_path.ptr, "rb") orelse fail("stage 22j downloads: no file at the decided path");
        var got: [64]u8 = @splat(0);
        const n = c.fread(&got, 1, got.len, f);
        _ = c.fclose(f);
        if (n != download_bytes.len or !std.mem.eql(u8, got[0..n], download_bytes))
            fail("stage 22j downloads: the file's bytes are not the downloaded payload");

        // -- cancel at the offer ---------------------------------------
        // A fresh document (data: urls have a unique origin each) keeps
        // Chromium's multiple-download gating out of the picture.
        cl.navigate(download_page);
        const offer1 = cl.dl_offer_seq;
        // Retried like the stage-6 popup click: a page whose first
        // compositor frame has not landed yet swallows the click, and
        // under load one click plus a settle is a race; five are not.
        {
            var tries: u8 = 0;
            while (tries < 5 and cl.dl_offer_seq == offer1) : (tries += 1) {
                cl.clickCenter();
                _ = cl.drive(400, 0);
            }
        }
        if (!cl.waitSeq(&cl.dl_offer_seq, offer1, 20_000))
            fail("stage 22j downloads: no second offer after a reload");
        const second_id = cl.dl_id;
        if (second_id == first_id) fail("stage 22j downloads: the second download reused the first id");
        cl.send(proto.DownloadDecide{ .view = view_id, .id = second_id, .path = "" });
        if (!cl.waitDlTerminal(second_id, 30_000))
            fail("stage 22j downloads: a cancelled decide produced no terminal progress frame");
        if (cl.dl_prog_id == second_id and cl.dl_done != 0)
            fail("stage 22j downloads: a cancelled decide was reported as done");

        // -- unknown ids are ignored, not fatal ------------------------
        cl.send(proto.DownloadCancel{ .view = view_id, .id = 0xdead_beef });
        cl.send(proto.DownloadDecide{ .view = view_id, .id = 0xdead_beef, .path = dl_path });
        const dmg = cl.dmg_seq;
        cl.navigate(blue_page);
        if (!cl.waitDamageAfter(dmg, 20_000))
            fail("stage 22j downloads: the helper stopped serving after unknown-id download frames");
    }
    pass("stage 22j downloads (offer held, decided path lands bytes, cancel answered)");
    // ── Stage 22j2: download_start ─────────────────────────────────
    //
    // The client asks for a URL to be downloaded THROUGH the view's own
    // browser (its cookies, its session), and the offer that comes back
    // ECHOES the request id — the only join CEF leaves between a
    // `start_download` call and the DownloadItem it produces. A start
    // that cannot happen must be answered too, never left to a caller's
    // deadline: that silence is exactly how "download this" reported
    // success and wrote nothing.
    {
        if (!cl.acks(.download_start)) fail("stage 22j2: hello_ack lacks the download-start capability");
        cl.navigate(blue_page);
        const offer0 = cl.dl_offer_seq;
        const ASKED_REQ: u32 = 4242;
        cl.send(proto.DownloadStart{
            .view = view_id,
            .req = ASKED_REQ,
            .url = "data:application/octet-stream," ++ download_bytes,
        });
        if (!cl.waitSeq(&cl.dl_offer_seq, offer0, 20_000))
            fail("stage 22j2: download_start produced no ev_download_offer");
        if (cl.dl_req != ASKED_REQ)
            fail("stage 22j2: the offer did not echo the request id that asked for it");
        var dl_buf: [128]u8 = undefined;
        const asked_path = std.fmt.bufPrintSentinel(&dl_buf, "{s}/asked.bin", .{dir}, 0) catch fail("dl path");
        const asked_id = cl.dl_id;
        cl.send(proto.DownloadDecide{ .view = view_id, .id = asked_id, .path = asked_path });
        if (!cl.waitDlTerminal(asked_id, 30_000))
            fail("stage 22j2: the asked-for download never reached a terminal frame");
        if (cl.dl_done != 1) fail("stage 22j2: the asked-for download ended failed");
        if (cl.dl_prog_req != ASKED_REQ)
            fail("stage 22j2: the progress frame did not carry the request id");
        // The mode a GUI stage relies on: a target that did not exist gets the umask's, not a temp file's 0600.
        var asked_st: c.struct_stat = undefined;
        const mask = c.umask(0o022);
        _ = c.umask(mask);
        if (c.stat(asked_path.ptr, &asked_st) != 0 or asked_st.st_mode & 0o777 != 0o666 & ~mask)
            fail("stage 22j2: the downloaded file does not have the mode of any new file");
        const af = c.fopen(asked_path.ptr, "rb") orelse fail("stage 22j2: no file at the decided path");
        var agot: [64]u8 = @splat(0);
        const an = c.fread(&agot, 1, agot.len, af);
        _ = c.fclose(af);
        if (an != download_bytes.len or !std.mem.eql(u8, agot[0..an], download_bytes))
            fail("stage 22j2: the asked-for download's bytes are not the payload");

        // A start naming a view this client does not have is ANSWERED
        // as a failure carrying the request id, immediately — a caller
        // waiting on a file must never be left waiting on silence.
        const prog0 = cl.dl_prog_seq;
        cl.send(proto.DownloadStart{ .view = view_id + 1, .req = 77, .url = "data:," });
        if (!cl.waitSeq(&cl.dl_prog_seq, prog0, 10_000))
            fail("stage 22j2: a download_start for an unknown view was never answered");
        if (cl.dl_prog_req != 77 or cl.dl_prog_id != 0 or cl.dl_failed != 1)
            fail("stage 22j2: the unknown-view answer is not a failed frame naming the request");
    }
    pass("stage 22j2 download_start (asked-for download tagged, delivered, and refusals answered)");
    {
        const offer0 = cl.dl_offer_seq;
        cl.send(proto.DownloadStart{ .view = view_id, .req = 4243, .url = "data:application/octet-stream," ++ download_bytes });
        if (!cl.waitSeq(&cl.dl_offer_seq, offer0, 10_000)) fail("staged download: no offer");
        const id = cl.dl_id;
        // This deliberately is NOT an absolute path on the helper. Staging
        // must allocate its own private file and report that location.
        cl.send(proto.DownloadDecide{ .view = view_id, .id = id, .path = "report#1.bin", .stage = 1 });
        if (!cl.waitDlTerminal(id, 30_000) or cl.dl_done != 1) fail("staged download: not completed");
        if (!std.mem.startsWith(u8, cl.dl_staging[0..cl.dl_staging_len], "/tmp/sketerm-webdl-")) fail("staged download: missing helper path");
        const file = c.fopen(&cl.dl_staging, "rb") orelse fail("staged download: reported file missing");
        defer _ = c.unlink(&cl.dl_staging);
        var bytes: [64]u8 = undefined;
        const n = c.fread(&bytes, 1, bytes.len, file);
        _ = c.fclose(file);
        if (!std.mem.eql(u8, bytes[0..n], download_bytes)) fail("staged download: wrong bytes");
    }
    pass("stage 22j3 staged download reports a private helper path and delivers exact bytes");
    // ── Stage 22j4: an interrupted staged download leaves nothing ──
    {
        var server = CutServer{};
        if (!server.lis.start(&server, &CutServer.onConn)) fail("stage 22j4: the fixture did not start");
        defer server.lis.deinit();
        var url_buf: [64]u8 = undefined;
        const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/cut.bin", .{server.lis.port}) catch unreachable;
        const stages = countStages();
        const offer0 = cl.dl_offer_seq;
        cl.send(proto.DownloadStart{ .view = view_id, .req = 4244, .url = url });
        if (!cl.waitSeq(&cl.dl_offer_seq, offer0, 20_000)) fail("stage 22j4: no offer");
        const id = cl.dl_id;
        cl.send(proto.DownloadDecide{ .view = view_id, .id = id, .path = "cut.bin", .stage = 1 });
        {
            const d = nowMs() + 20_000;
            while ((cl.dl_prog_id != id or cl.dl_received == 0) and nowMs() < d) cl.pump(50);
        }
        if (cl.dl_prog_id != id or cl.dl_received == 0) fail("stage 22j4: the download never received a byte");
        // Let the engine move its partial file to the name it will keep.
        cl.pump(500);
        if (countStages() == stages) fail("stage 22j4: the download is not staged where this stage looks");
        server.cut.store(true, .release);
        if (!cl.waitDlTerminal(id, 30_000)) fail("stage 22j4: the interruption was never reported");
        if (cl.dl_failed != 1 or cl.dl_done != 0) fail("stage 22j4: a download cut short was reported done");
        cl.pump(500);
        if (countStages() != stages) fail("stage 22j4: the interrupted download left files in /tmp");
    }
    pass("stage 22j4 an interrupted staged download leaves nothing behind");
    runA11yStages(&cl);

    // ── Stage 28: cookies + site data ─────────────────────────────
    //
    // The whole 0xC8 block against a REAL origin on loopback: a page
    // whose own script stores a cookie, an enumeration that finds it
    // with its scope and flags (and its value's LENGTH, never the
    // value), a clear that removes it, and an enumeration that then
    // finds nothing. The `sitedata` capability gates all of it.
    {
        if (!cl.acks(.sitedata)) fail("stage 31 site data: hello_ack lacks the sitedata capability");
        var http = HttpProbe{};
        if (!http.start()) fail("stage 31 site data: could not start the loopback http probe");
        defer http.shutdown();
        var url_buf: [64]u8 = undefined;
        const site_url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch unreachable;

        cl.send(proto.ViewCreate{
            .view = sitedata_view_id,
            .w = 320,
            .h = 240,
            .scale_x1000 = 1000,
            .context = 0,
        });
        cl.send(proto.Navigate{ .view = sitedata_view_id, .url = site_url });
        // The page's own script writes the cookie and then puts
        // `document.cookie` in the TITLE, so the title is both the
        // settle and the proof the write took: waiting on the shared
        // load counter would be satisfied by another view's load.
        if (!cl.waitTitle("cookie:", 20_000)) {
            std.debug.print(
                "smoke-web: served {d} http requests, last title was \"{s}\"\n",
                .{ http.served.load(.acquire), cl.titleSlice() },
            );
            fail("stage 31 site data: the loopback page never ran its cookie script");
        }
        if (std.mem.indexOf(u8, cl.titleSlice(), cookie_probe) == null) {
            std.debug.print("smoke-web: title was \"{s}\"\n", .{cl.titleSlice()});
            fail("stage 31 site data: the page could not store its own cookie");
        }

        // -- enumerate ------------------------------------------------
        const req_list: u32 = 901;
        const list0 = cl.cookie_seq;
        cl.send(proto.CookiesReq{ .view = sitedata_view_id, .req = req_list, .url = site_url });
        if (!cl.waitSeq(&cl.cookie_seq, list0, 10_000))
            fail("stage 31 site data: no ev_cookies answered the enumeration");
        if (cl.cookie_req != req_list) fail("stage 31 site data: ev_cookies echoed the wrong request id");
        if (cl.cookie_ok == 0) fail("stage 31 site data: the cookie store could not be read");
        const names = cl.cookie_names[0..cl.cookie_names_len];
        if (std.mem.indexOf(u8, names, cookie_probe) == null) {
            std.debug.print("smoke-web: cookies were:\n{s}\n", .{names});
            fail("stage 31 site data: the page's own cookie was not enumerated");
        }
        if (cl.cookie_total == 0) fail("stage 31 site data: a cookie was listed but the total says zero");
        // Metadata, and the value's length INSTEAD of the value.
        if (cl.cookie_value_len != cookie_probe_value.len)
            fail("stage 31 site data: the probe cookie's value length is wrong");
        if (cl.cookie_flags & proto.cookie_session != 0)
            fail("stage 31 site data: a max-age cookie was reported as a session cookie");
        if (cl.cookie_flags & proto.cookie_secure != 0)
            fail("stage 31 site data: a cookie set over http was reported as secure");
        // The VALUE must never appear anywhere in what crossed the wire.
        if (std.mem.indexOf(u8, names, cookie_probe_value) != null)
            fail("stage 31 site data: a cookie VALUE reached the client");

        // -- clear ----------------------------------------------------
        const req_clear: u32 = 902;
        const done_before = cl.site_done_seq;
        cl.send(proto.CookiesClear{ .view = sitedata_view_id, .req = req_clear, .url = site_url });
        if (!cl.waitSeq(&cl.site_done_seq, done_before, 10_000))
            fail("stage 31 site data: no ev_sitedata_done answered the clear");
        if (cl.site_done_req != req_clear) fail("stage 31 site data: ev_sitedata_done echoed the wrong request id");
        if (cl.site_done_ok == 0) fail("stage 31 site data: the clear reported failure");
        if (cl.site_done_kind != @intFromEnum(proto.SitedataKind.cookies_clear))
            fail("stage 31 site data: the clear was answered under the wrong kind");
        if (cl.site_removed == 0) fail("stage 31 site data: the clear removed nothing");

        // -- enumerate again ------------------------------------------
        const req_after: u32 = 903;
        const list_before = cl.cookie_seq;
        cl.send(proto.CookiesReq{ .view = sitedata_view_id, .req = req_after, .url = site_url });
        if (!cl.waitSeq(&cl.cookie_seq, list_before, 10_000))
            fail("stage 31 site data: no ev_cookies answered the second enumeration");
        if (cl.cookie_ok == 0) fail("stage 31 site data: the cookie store went unreadable after the clear");
        if (cl.cookie_total != 0 or cl.cookie_shown != 0) {
            std.debug.print("smoke-web: cookies left:\n{s}\n", .{cl.cookie_names[0..cl.cookie_names_len]});
            fail("stage 31 site data: cookies survived the clear");
        }

        // A view id nobody created is answered, not ignored: a client
        // waiting on a reply must never wait forever.
        const orphan_before = cl.cookie_seq;
        cl.send(proto.CookiesReq{ .view = 4242, .req = 904, .url = site_url });
        if (!cl.waitSeq(&cl.cookie_seq, orphan_before, 5_000))
            fail("stage 31 site data: a request for an unknown view was never answered");
        if (cl.cookie_ok != 0) fail("stage 31 site data: an unknown view reported a readable cookie store");

        cl.send(proto.ViewDestroy{ .view = sitedata_view_id });
        cl.pump(300);
        pass("stage 31 site data (script-set cookie enumerated with metadata, cleared, gone)");
    }

    // ── Stage 23: teardown ────────────────────────────────────────
    cl.send(proto.ViewDestroy{ .view = view_id });
    cl.deinit();
    {
        // The hand-rolled copy this used to be was the ONLY reap that
        // looked at the exit code; `reapHelperTimeout` now checks both,
        // so there is no second implementation to keep in step.
        reapHelperTimeout(pid, "stage 23 teardown", 10_000);
        pass("stage 23 teardown (helper exited 0 on disconnect)");
    }

    runFilterSubscriptionStage(gpa, exe, dir);

    // ── Stage 24: GPU frames, or the fallback that replaces them ───
    //
    // A SECOND helper, this time with nothing pinned, so it makes the
    // same runtime decision the GUI's helper makes: a reachable Wayland
    // compositor plus a render node buys `--ozone-platform=wayland` and
    // dma-buf frames, anything else stays headless and software. BOTH
    // outcomes are asserted here — the point of the stage is that the
    // client gets working frames either way, which is what a CI box
    // with no compositor must also prove.
    {
        var sock2_buf: [96]u8 = undefined;
        const sock2 = std.fmt.bufPrintSentinel(&sock2_buf, "{s}/g.sock", .{dir}, 0) catch fail("socket path");
        const gpu_pid = spawnHelper(exe, sock2.ptr, cache.ptr, null, null, false);
        g_pid = gpu_pid;
        var gc = Client{ .gpa = gpa, .fd = connectWithRetry(sock2.ptr, sock2.len) };
        gc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-gpu" });
        {
            const deadline = nowMs() + 20_000;
            while (gc.ack_proto == 0 and nowMs() < deadline) gc.pump(100);
        }
        if (gc.ack_proto != proto.PROTO_VERSION) fail("stage 24 gpu: no hello_ack from the auto-mode helper");
        if (!gc.acks(.frames_shm)) fail("stage 24 gpu: frames-shm must stay advertised even in GPU mode");

        // 640x480 logical at 1.5 = 960x720 physical, which is also the
        // scale contract the GPU path has to reproduce THROUGH a
        // different mechanism (browser zoom instead of the screen
        // info's device scale factor).
        gc.send(proto.ViewCreate{ .view = view_id, .w = 640, .h = 480, .scale_x1000 = 1500, .context = 0 });
        gc.send(proto.Navigate{ .view = view_id, .url = anim_page });
        _ = gc.drive(3000, 0);
        const run = gc.drive(2000, 0);

        if (gc.acks(.frames_dmabuf)) {
            std.debug.print(
                "smoke-web: MEASURED gpu mode: {d} dma-buf frames, {d} memfd frames, {d} distinct pool buffers, fourcc 0x{x} modifier 0x{x} planes {d}\n",
                .{ gc.dma_seq, gc.dmg_seq, gc.dma_nids, gc.dma.?.fourcc, gc.dma.?.modifier, gc.dma.?.nplanes },
            );
            if (gc.dma_seq == 0) fail("stage 24 gpu: frames-dmabuf advertised but no dma-buf frame ever arrived");
            const f = gc.dma.?;
            if (f.w != 960 or f.h != 720) {
                std.debug.print("smoke-web: dma-buf was {d}x{d}\n", .{ f.w, f.h });
                fail("stage 24 gpu: the GPU frame is not the PHYSICAL size (the scale contract)");
            }
            if (f.nplanes == 0 or f.nplanes > proto.MAX_PLANES) fail("stage 24 gpu: implausible plane count");
            if (f.planes[0].stride < @as(u32, f.w) * 4) fail("stage 24 gpu: plane 0 cannot hold a row of pixels");
            if (f.fourcc == 0) fail("stage 24 gpu: no DRM format on the wire");
            if (run.paints == 0) fail("stage 24 gpu: the animating page produced no frames");
            // Pool identity: several frames out of a handful of
            // buffers. One id per paint would mean the client cannot
            // cache its import at all.
            if (gc.dma_seq > 8 and gc.dma_nids >= gc.dma_seq) {
                fail("stage 24 gpu: every frame announced a new buffer id, so the pool is not identified");
            }
            pass("stage 24 gpu frames (dma-buf planes, physical geometry, identified pool)");
        } else {
            if (gc.dma_seq != 0) fail("stage 24 gpu: dma-buf frames without the capability");
            if (run.paints == 0) fail("stage 24 gpu: no GPU here and the software fallback painted nothing");
            if (gc.fb == null) fail("stage 24 gpu: the software fallback announced no memfd buffer");
            if (gc.fb.?.w != 960 or gc.fb.?.h != 720) fail("stage 24 gpu: the fallback buffer is not physical");
            pass("stage 24 gpu frames (no GPU available: automatic software fallback, memfd frames)");
        }
        gc.send(proto.ViewDestroy{ .view = view_id });
        gc.deinit();
        reapHelper(gpu_pid, "stage 24 gpu");
    }

    // ── Stage 25: the GPU path can be refused ─────────────────────
    //
    // `SKETERM_WEB_GPU=0` is the escape hatch for a driver quirk no
    // fallback caught: same binary, same host, no shared textures, no
    // capability, and the memfd path serving pixels as before.
    {
        var sock3_buf: [96]u8 = undefined;
        const sock3 = std.fmt.bufPrintSentinel(&sock3_buf, "{s}/s.sock", .{dir}, 0) catch fail("socket path");
        const sw_pid = spawnHelper(exe, sock3.ptr, cache.ptr, null, null, true);
        g_pid = sw_pid;
        var sc = Client{ .gpa = gpa, .fd = connectWithRetry(sock3.ptr, sock3.len) };
        sc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-sw" });
        {
            const deadline = nowMs() + 20_000;
            while (sc.ack_proto == 0 and nowMs() < deadline) sc.pump(100);
        }
        if (sc.ack_proto != proto.PROTO_VERSION) fail("stage 25 forced software: no hello_ack");
        if (sc.acks(.frames_dmabuf)) fail("stage 25 forced software: frames-dmabuf advertised despite SKETERM_WEB_GPU=0");
        sc.send(proto.ViewCreate{ .view = view_id, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        sc.send(proto.Navigate{ .view = view_id, .url = red_page });
        const run = sc.drive(4000, 0);
        if (sc.dma_seq != 0) fail("stage 25 forced software: a dma-buf frame arrived anyway");
        if (run.paints == 0 or sc.fb == null) fail("stage 25 forced software: nothing painted into a memfd");
        pass("stage 25 forced software (no capability, no GPU frames, memfd path intact)");
        sc.send(proto.ViewDestroy{ .view = view_id });
        sc.deinit();
        reapHelper(sw_pid, "stage 25 forced software");
    }

    // ── Stage 37: cookie JAR isolation between containers ─────
    //
    // Stages 26/27 prove two containers EGRESS independently. They say
    // nothing about storage, which is the other half of what an identity
    // context is for and the half a user actually notices: staying
    // logged into two accounts on one site at once.
    //
    // Both views load the SAME loopback origin, so same-origin policy
    // cannot be the thing keeping the cookie apart -- only the request
    // context can. The query string decides which side writes it.
    //
    // Own helper, after the main teardown, for the same reason the
    // egress stages have one: a rig that has created extra request
    // contexts makes cef_shutdown slower and noisier than stage 23's
    // budget allows.
    {
        var sock5_buf: [96]u8 = undefined;
        const sock5 = std.fmt.bufPrintSentinel(&sock5_buf, "{s}/j.sock", .{dir}, 0) catch fail("socket path");
        var cache5_buf: [128]u8 = undefined;
        const cache5 = std.fmt.bufPrintSentinel(&cache5_buf, "{s}/cache-jar", .{dir}, 0) catch fail("cache path");
        const jar_pid = spawnHelper(exe, sock5.ptr, cache5.ptr, "--ozone-platform=headless", null, false);
        g_pid = jar_pid;
        var jc = Client{ .gpa = gpa, .fd = connectWithRetry(sock5.ptr, sock5.len) };
        jc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-jar" });
        {
            const deadline = nowMs() + 20_000;
            while (jc.ack_proto == 0 and nowMs() < deadline) jc.pump(100);
        }
        if (jc.ack_proto != proto.PROTO_VERSION) fail("stage 37 jars: no hello_ack from the jar helper");
        if (!jc.acks(.contexts)) fail("stage 37 jars: hello_ack lacks the contexts capability");
        if (!jc.acks(.sitedata)) fail("stage 37 jars: hello_ack lacks the sitedata capability");

        var http = HttpProbe{ .body = jar_page };
        if (!http.start()) fail("stage 37 jars: could not start the loopback http probe");
        defer http.shutdown();
        var base_buf: [64]u8 = undefined;
        const base_url = std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/", .{http.lis.port}) catch unreachable;
        var set_buf: [72]u8 = undefined;
        const set_url = std.fmt.bufPrint(&set_buf, "http://127.0.0.1:{d}/?set", .{http.lis.port}) catch unreachable;
        var plain_buf: [72]u8 = undefined;
        const plain_url = std.fmt.bufPrint(&plain_buf, "http://127.0.0.1:{d}/?plain", .{http.lis.port}) catch unreachable;

        jc.send(proto.ContextCreate{ .id = 20, .ephemeral = 1, .name = "jar-a", .proxy = "" });
        jc.send(proto.ContextCreate{ .id = 21, .ephemeral = 1, .name = "jar-b", .proxy = "" });

        // -- container A writes the cookie ---------------------------
        jc.send(proto.ViewCreate{ .view = jar_view_a, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 20 });
        jc.send(proto.Navigate{ .view = jar_view_a, .url = set_url });
        if (!jc.waitTitle("jarA:", 20_000)) {
            std.debug.print(
                "smoke-web: served {d} http requests, last title was \"{s}\"\n",
                .{ http.served.load(.acquire), jc.titleSlice() },
            );
            fail("stage 37 jars: container A never ran the cookie script");
        }
        if (std.mem.indexOf(u8, jc.titleSlice(), jar_cookie) == null)
            fail("stage 37 jars: container A could not store its own cookie");

        // Snapshot A's enumeration before asking about B: the client's
        // cookie fields are one slot and the second reply overwrites it.
        const req_a: u32 = 971;
        const seq_a = jc.cookie_seq;
        jc.send(proto.CookiesReq{ .view = jar_view_a, .req = req_a, .url = base_url });
        if (!jc.waitSeq(&jc.cookie_seq, seq_a, 10_000))
            fail("stage 37 jars: no ev_cookies answered container A");
        if (jc.cookie_ok == 0) fail("stage 37 jars: container A's cookie store could not be read");
        var names_a_buf: [4096]u8 = undefined;
        const na = @min(jc.cookie_names_len, names_a_buf.len);
        @memcpy(names_a_buf[0..na], jc.cookie_names[0..na]);
        const names_a = names_a_buf[0..na];
        if (std.mem.indexOf(u8, names_a, jar_cookie) == null) {
            std.debug.print("smoke-web: container A cookies were:\n{s}\n", .{names_a});
            fail("stage 37 jars: container A's own cookie was not enumerated");
        }

        // -- container B, same origin, must see none of it ------------
        jc.send(proto.ViewCreate{ .view = jar_view_b, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 21 });
        jc.send(proto.Navigate{ .view = jar_view_b, .url = plain_url });
        if (!jc.waitTitle("jarB:", 20_000)) {
            std.debug.print(
                "smoke-web: served {d} http requests, last title was \"{s}\"\n",
                .{ http.served.load(.acquire), jc.titleSlice() },
            );
            fail("stage 37 jars: container B never loaded the shared origin");
        }
        // The DOM's own view: the page running IN container B, on the
        // very origin container A wrote to, cannot read that cookie.
        if (std.mem.indexOf(u8, jc.titleSlice(), jar_cookie) != null) {
            std.debug.print("smoke-web: container B title was \"{s}\"\n", .{jc.titleSlice()});
            fail("stage 37 jars: container B's document.cookie exposed container A's cookie");
        }

        const req_b: u32 = 972;
        const seq_b = jc.cookie_seq;
        jc.send(proto.CookiesReq{ .view = jar_view_b, .req = req_b, .url = base_url });
        if (!jc.waitSeq(&jc.cookie_seq, seq_b, 10_000))
            fail("stage 37 jars: no ev_cookies answered container B");
        if (jc.cookie_ok == 0) fail("stage 37 jars: container B's cookie store could not be read");
        const names_b = jc.cookie_names[0..jc.cookie_names_len];
        if (std.mem.indexOf(u8, names_b, jar_cookie) != null) {
            std.debug.print(
                "smoke-web: container A saw:\n{s}\ncontainer B saw:\n{s}\n",
                .{ names_a, names_b },
            );
            fail("stage 37 jars: container A's cookie was enumerated in container B (jars not isolated)");
        }

        jc.send(proto.ViewDestroy{ .view = jar_view_a });
        jc.send(proto.ViewDestroy{ .view = jar_view_b });
        jc.teardown_allow_close = true;
        {
            const d = nowMs() + 3000;
            while (nowMs() < d) jc.pump(50);
        }
        if (jc.fd >= 0) {
            jc.send(proto.ContextDestroy{ .id = 20 });
            jc.send(proto.ContextDestroy{ .id = 21 });
            const d = nowMs() + 2000;
            while (nowMs() < d and jc.fd >= 0) jc.pump(50);
        }
        jc.deinit();
        reapHelperTimeout(jar_pid, "stage 37 jars", 30_000);
        pass("stage 37 jars (same origin in two containers, cookie confined to the one that wrote it)");
    }

    // ── Stage 28: remote helper — inline frames over a mux channel ──
    //
    // The whole remote-browsing path on one machine: a PRIVATE
    // sketerm-mux daemon is asked (`web_helper_open`) to spawn the
    // helper with `--socket-fd`/`--frames-inline`; the helper protocol
    // then rides a mux byte channel bridged onto a socketpair, and the
    // ordinary rig Client proves frames arrive IN-BAND (no descriptor
    // ever crosses), damage stays partial, and input works end to end.
    if (argv.len >= 3) {
        var msock_buf: [96]u8 = undefined;
        const msock = std.fmt.bufPrintSentinel(&msock_buf, "{s}/m.sock", .{dir}, 0) catch fail("mux socket path");
        var cache5_buf: [128]u8 = undefined;
        const cache5 = std.fmt.bufPrintSentinel(&cache5_buf, "{s}/cache-rmt", .{dir}, 0) catch fail("cache path");
        _ = cache5;
        var state_buf: [128:0]u8 = undefined;
        const state_dir = std.fmt.bufPrintSentinel(&state_buf, "{s}/state", .{dir}, 0) catch fail("state path");
        _ = c.mkdir(state_dir.ptr, 0o700);
        {
            const mpid = c.fork();
            if (mpid < 0) fail("stage 32: fork mux");
            if (mpid == 0) {
                // The daemon resolves the helper through findbin; the
                // env pin points it at the freshly built binary.
                _ = c.setenv("SKETERM_WEB_BIN", exe, 1);
                _ = c.setenv("XDG_STATE_HOME", state_dir.ptr, 1);
                _ = c.setenv("SKETERM_MUX_NO_WAYLAND", "1", 1);
                var vec: [4:null]?[*:0]const u8 = @splat(null);
                vec[0] = argv[2];
                vec[1] = "--socket";
                vec[2] = msock.ptr;
                _ = c.execv(argv[2], @ptrCast(@constCast(&vec)));
                c._exit(127);
            }
            g_mux_pid = mpid;
        }

        // Connect with retry while the daemon binds.
        var mux = MuxLite{ .gpa = gpa, .fd = -1 };
        {
            var addr = std.mem.zeroes(c.struct_sockaddr_un);
            addr.sun_family = c.AF_UNIX;
            @memcpy(addr.sun_path[0..msock.len], msock);
            const deadline = nowMs() + 15_000;
            while (mux.fd < 0) {
                if (nowMs() > deadline) fail("stage 32: mux daemon never listened");
                const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM, 0);
                if (fd < 0) fail("socket");
                if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) == 0) {
                    mux.fd = fd;
                } else {
                    _ = c.close(fd);
                    _ = c.usleep(100_000);
                }
            }
        }

        // hello -> welcome, which must advertise the capability.
        mux.send(.hello, "{\"proto\":6,\"min_proto\":1,\"negotiation\":1}");
        {
            const f = mux.next(10_000) orelse fail("stage 32: no welcome");
            defer gpa.free(f.payload);
            if (f.ftype != .welcome) fail("stage 32: first frame was not the welcome");
            if (std.mem.indexOf(u8, f.payload, "\"web_helper\":true") == null)
                fail("stage 32: welcome lacks web_helper:true");
        }

        // web_helper_open -> chan_open (kind web_helper) + ok reply.
        mux.send(.web_helper_open, "{\"req\":9}");
        var chan: u32 = 0;
        var got_reply = false;
        {
            const deadline = nowMs() + 20_000;
            while (!got_reply or chan == 0) {
                if (nowMs() > deadline) fail("stage 32: no web_helper_reply");
                const f = mux.next(1_000) orelse continue;
                defer gpa.free(f.payload);
                switch (f.ftype) {
                    .chan_open => {
                        const co = mux_wire.decodeChanOpen(f.payload) orelse fail("stage 32: bad chan_open");
                        if (co.kind != .web_helper) fail("stage 32: wrong channel kind");
                        chan = co.id;
                    },
                    .web_helper_reply => {
                        if (std.mem.indexOf(u8, f.payload, "\"ok\":true") == null) {
                            say(f.payload);
                            fail("stage 32: web_helper_open refused");
                        }
                        got_reply = true;
                    },
                    else => {},
                }
            }
        }

        // Bridge the channel onto a socketpair and speak the helper
        // protocol on the other end.
        var pair: [2]c_int = .{ -1, -1 };
        if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &pair) != 0) fail("stage 32: socketpair");
        var bridge = RigBridge{ .gpa = gpa, .mux = &mux, .chan = chan, .fd = pair[1] };
        bridge.spawn();
        var rc = Client{ .gpa = gpa, .fd = pair[0] };
        rc.send(proto.Hello{ .proto = proto.PROTO_VERSION, .client_name = "smoke-web-remote" });
        rc.send(proto.FrameMode{ .mode = proto.frame_mode_inline });
        {
            const deadline = nowMs() + 30_000;
            while (rc.ack_proto == 0 and nowMs() < deadline) rc.pump(100);
        }
        if (rc.ack_proto != proto.PROTO_VERSION) fail("stage 32: no hello_ack over the bridge");
        if (!rc.acks(.frames_inline)) fail("stage 32: hello_ack lacks the frames-inline capability");

        // Paint: the red page must arrive as in-band pixels, with NO
        // memfd announcement and NO descriptor ever crossing.
        rc.send(proto.ViewCreate{ .view = view_id, .w = 320, .h = 240, .scale_x1000 = 1000, .context = 0 });
        rc.send(proto.Navigate{ .view = view_id, .url = red_page });
        if (!rc.waitInlineCenter(.{ 0, 0, 255 }, 30_000)) fail("stage 32: no red inline frame");
        if (rc.fb_seq != 0) fail("stage 32: a frame_buffer crossed the bridge (memfd family leaked through)");
        if (rc.nfds != 0) fail("stage 32: a descriptor crossed the bridge");
        if (!rc.inline_deflate_seen) fail("stage 32: a flat red page never compressed (deflate path unused)");
        pass("stage 32a remote helper (inline frames over a mux byte channel, no descriptors)");

        // Damage economy: after the small-box page settles, steady
        // frames must cover a small fraction of the surface.
        rc.send(proto.Navigate{ .view = view_id, .url = small_anim_page });
        if (!rc.waitInlineCenter(.{ 0, 0, 255 }, 30_000)) fail("stage 32: the animating page never painted");
        {
            const deadline = nowMs() + 10_000;
            var small_seen = false;
            var settle_frames: u32 = 0;
            const surface_area: u32 = @as(u32, rc.iw) * @as(u32, rc.ih);
            while (nowMs() < deadline and !small_seen) {
                const seq = rc.inline_seq;
                rc.pump(100);
                if (rc.inline_seq != seq) {
                    settle_frames += 1;
                    // Skip the first few (navigation repaints in full).
                    if (settle_frames > 4 and rc.inline_last_area * 8 <= surface_area) small_seen = true;
                }
            }
            if (!small_seen) fail("stage 32: every inline frame was (near-)full — damage economy lost");
        }
        pass("stage 32b inline damage economy (steady frames stay partial)");

        // Input rides the bridge: a mousedown flips the page colour.
        rc.send(proto.Navigate{ .view = view_id, .url = click_paint_page });
        if (!rc.waitInlineCenter(.{ 0, 255, 0 }, 30_000)) fail("stage 32: click page never painted green");
        rc.send(proto.InputPointer{
            .view = view_id,
            .kind = @intFromEnum(proto.PointerKind.down),
            .x = 160,
            .y = 120,
            .button = 0,
            .clicks = 1,
            .mods = 0,
        });
        rc.send(proto.InputPointer{
            .view = view_id,
            .kind = @intFromEnum(proto.PointerKind.up),
            .x = 160,
            .y = 120,
            .button = 0,
            .clicks = 1,
            .mods = 0,
        });
        if (!rc.waitInlineCenter(.{ 255, 0, 255 }, 15_000)) fail("stage 32: the click never repainted magenta");
        pass("stage 32c input over the bridge (mousedown repaints)");

        // The `on:<host>` shape: a remote helper's PDF only ever leaves it
        // staged, so the CSS page flags must survive that path too.
        deckStagedPrint(&rc, dir, "stage 32d remote print_pdf css page");
        pass("stage 32d remote print_pdf css page (staged deck over the bridge: 3 x 1440x810pt pages)");

        // Teardown: closing the protocol socket ends the channel; the
        // daemon kills the helper (it dies with the channel) and the
        // daemon itself goes by exact pid.
        rc.deinit(); // closes pair[0]; the bridge sees EOF and exits
        bridge.stop();
        mux.deinit();
        _ = c.kill(g_mux_pid, c.SIGTERM);
        {
            const deadline = nowMs() + 10_000;
            var status: c_int = 0;
            var reaped = false;
            while (nowMs() < deadline) {
                if (c.waitpid(g_mux_pid, &status, c.WNOHANG) == g_mux_pid) {
                    reaped = true;
                    break;
                }
                _ = c.usleep(50_000);
            }
            if (!reaped) {
                _ = c.kill(g_mux_pid, c.SIGKILL);
                _ = c.waitpid(g_mux_pid, &status, 0);
                fail("stage 32: the private daemon did not exit on SIGTERM");
            }
            g_mux_pid = -1;
        }
        pass("stage 32 remote helper teardown (helper died with the channel, daemon reaped by pid)");
    } else {
        say("smoke-web: NOTE stage 32 skipped (no sketerm-mux path in argv[2])");
    }
    cleanup();
    if (gpa_state.deinit() == .leak) {
        say("smoke-web: FAIL leaked memory (see GPA report above)");
        return 1;
    }
    say("smoke-web: PASS");
    return 0;
}
