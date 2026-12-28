#!/usr/bin/env python3
"""End-to-end test of `web_open policy.public_subresources` against real addresses.

Three network namespaces, no root and no Internet:

  home   the browser and its MCP server. LAN 10.77.0.2, and a public address of its own.
  via    a second machine with a session daemon, for the `via:` route. LAN 10.88.0.2.
  world  every public address (93.184.216.x, 2606:4700:99::10), the name server, and one
         private server in each LAN.

So a name resolves to an address that IS public or private, the code under test has no hook to
fake one, and a sniffer on each LAN says what really left a machine.
"""

import argparse
import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import parse_qs, quote, urlsplit

HERE = Path(__file__).resolve().parent
HOME, VIA = "10.77.0", "10.88.0"
OWN = "93.184.216.200"
WORLD6, HOME6 = "2606:4700:99::10", "2606:4700:77::"
OPTIONS = None

PUBLIC = {name + ".test": "93.184.216.%d" % (10 + n) for n, name in enumerate(
    ("app", "css.cdn", "js.cdn", "img.cdn", "font.cdn", "api", "frame", "deep", "media", "ws", "mixed", "rebind"))}
NAMES = {name: ([address], []) for name, address in PUBLIC.items()}
NAMES.update({
    "six.test": ([], [WORLD6]),
    "lan.test": ([HOME + ".1"], []),
    "lan6.test": ([], [HOME6 + "1"]),
    "farlan.test": ([VIA + ".1"], []),
    "loop.test": (["127.0.0.1"], []),
    "own.test": ([OWN], []),
    "meta.test": (["169.254.169.254"], []),
    "mixed.test": ([HOME + ".1", PUBLIC["mixed.test"]], []),
})
PRIVATE_NAMES = ("lan.test", "lan6.test", "farlan.test", "loop.test", "own.test", "meta.test")
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")


def wav():
    samples = b"\x80" * 800
    return b"RIFF" + struct.pack("<I", 36 + len(samples)) + b"WAVEfmt " + struct.pack(
        "<IHHIIHH", 16, 1, 1, 8000, 8000, 1, 8) + b"data" + struct.pack("<I", len(samples)) + samples


# ---- the servers ------------------------------------------------------

WHOLE = """<!doctype html><title>Whole page</title>
<link rel=stylesheet href=http://css.cdn.test/style.css><script src=http://js.cdn.test/script.js></script>
<p id=css>styled</p><img id=img src=http://img.cdn.test/x.png><img id=six src=http://six.test/x.png>
<img id=mixed src=http://mixed.test/x.png><audio id=media preload=auto src=http://media.test/tone.wav></audio>
<iframe id=frame src=http://frame.test/frame.html></iframe>
<img id=moved src="http://api.test/redirect?to=http%3A%2F%2Fimg.cdn.test%2Fx.png">
"""


class Server:
    """HTTP and WebSocket on port 80 of every address here; each hit is logged with the address it came in on."""

    def __init__(self, where, log, font):
        self.where, self.log, self.font = where, open(log, "a", buffering=1), font
        self.lock = threading.Lock()
        for family, any_address in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
            for port in (80, 443):
                s = socket.socket(family, socket.SOCK_STREAM)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if family == socket.AF_INET6:
                    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                s.bind((any_address, port))
                s.listen(64)
                threading.Thread(target=self.accept, args=(s,), daemon=True).start()

    def note(self, **fact):
        with self.lock:
            self.log.write(json.dumps(dict(where=self.where, **fact)) + "\n")

    def accept(self, listener):
        while True:
            s, _ = listener.accept()
            threading.Thread(target=self.serve, args=(s,), daemon=True).start()

    def serve(self, s):
        at, peer = s.getsockname()[0], s.getpeername()[0]
        self.note(kind="accept", at=at, peer=peer)
        s.settimeout(20)
        try:
            data = b""
            while b"\r\n\r\n" not in data:
                more = s.recv(4096)
                if not more:
                    return
                data += more
            lines = data.split(b"\r\n\r\n")[0].decode("latin1").split("\r\n")
            method, target, _ = lines[0].split(" ")
            headers = {k.lower(): v.strip() for k, v in (line.split(":", 1) for line in lines[1:])}
            self.note(kind="request", at=at, peer=peer, host=headers.get("host", ""), path=target, method=method,
                      language=headers.get("accept-language"))
            if "sec-websocket-key" in headers:
                key = hashlib.sha1((headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode())
                s.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                          b"Sec-WebSocket-Accept: " + base64.b64encode(key.digest()) + b"\r\n\r\n\x81\x05hello")
                s.recv(64)
                return
            if target.startswith("/held"):
                time.sleep(1.5)
            status, kind, body, extra = self.answer(urlsplit(target), headers)
            s.sendall(("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n"
                       "Cache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\n%s\r\n"
                       % (status, kind, len(body), extra)).encode() + (b"" if method == "HEAD" else body))
        except (OSError, ValueError):
            pass
        finally:
            s.close()

    def answer(self, url, headers):
        ok = "200 OK"
        if url.path == "/redirect":
            return "302 Found", "text/plain", b"", "Location: %s\r\n" % parse_qs(url.query)["to"][0]
        if url.path == "/whole.html":
            return ok, "text/html", WHOLE.encode(), ""
        if url.path == "/frame.html":
            return ok, "text/html", b"<title>frame</title><img src=http://deep.test/x.png><script>parent.postMessage('frame','*')</script>", ""
        if url.path == "/style.css":
            return ok, "text/css", (b"@font-face{font-family:far;src:url(http://font.cdn.test/f.ttf)}"
                                    b"#css{color:rgb(1,2,3);font-family:far;background:url(http://img.cdn.test/bg.png)}"), ""
        if url.path == "/script.js":
            return ok, "text/javascript", b"window.farScript=true", ""
        if url.path == "/sw.js":
            return ok, "text/javascript", b"""self.onmessage=async e=>{const out={};
for(const u of e.data){try{await fetch(u,{mode:'no-cors'});out[u]='ok'}catch(x){out[u]='failed'}}
e.source.postMessage(out)};self.onactivate=e=>e.waitUntil(clients.claim())""", ""
        if url.path.endswith(".png"):
            return ok, "image/png", PNG, ""
        if url.path.endswith(".ttf"):
            return ok, "font/ttf", self.font, ""
        if url.path.endswith(".wav"):
            return ok, "audio/wav", wav(), ""
        if url.path in ("/data.json", "/held.json"):
            return ok, "application/json", b'{"far":true}', ""
        return ok, "text/html", b"<title>Plain page</title>", ""


class NameServer:
    """A and AAAA for NAMES; `rebind.test` is public the first time and private from then on."""

    def __init__(self):
        self.rebinds = 0
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("0.0.0.0", 53))
        threading.Thread(target=self.run, args=(s,), daemon=True).start()

    def run(self, s):
        while True:
            data, peer = s.recvfrom(1500)
            reply = self.answer(data)
            if reply:
                s.sendto(reply, peer)

    def answer(self, data):
        labels, at = [], 12
        while at < len(data) and data[at]:
            labels.append(data[at + 1:at + 1 + data[at]].decode("ascii", "replace").lower())
            at += 1 + data[at]
        if at + 5 > len(data):
            return None
        kind = struct.unpack("!H", data[at + 1:at + 3])[0]
        name = ".".join(labels)
        known = NAMES.get(name)
        four, six = known or ([], [])
        if name == "rebind.test" and kind == 1:
            self.rebinds += 1
            if self.rebinds > 1:
                four = [HOME + ".1"]
        found = [socket.inet_aton(a) for a in four] if kind == 1 else \
            [socket.inet_pton(socket.AF_INET6, a) for a in six] if kind == 28 else []
        out = data[:2] + struct.pack("!5H", 0x8580 | (0 if known else 3), 1, len(found), 0, 0) + data[12:at + 5]
        for address in found:
            out += b"\xc0\x0c" + struct.pack("!HHIH", kind, 1, 0, len(address)) + address
        return out


def sniff(interface, log):
    """Every IP packet that comes in from a machine's LAN side, one JSON line each."""
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3))
    s.bind((interface, 0))
    out = open(log, "a", buffering=1)
    while True:
        data, address = s.recvfrom(200)
        if address[2] == socket.PACKET_OUTGOING:
            continue
        ether, ip = struct.unpack("!H", data[12:14])[0], data[14:]
        if ether == 0x0800:
            proto, src, dst = ip[9], socket.inet_ntoa(ip[12:16]), socket.inet_ntoa(ip[16:20])
            ports = ip[(ip[0] & 15) * 4:]
        elif ether == 0x86DD:
            proto, src, dst = ip[6], *(socket.inet_ntop(socket.AF_INET6, ip[a:a + 16]) for a in (8, 24))
            ports = ip[40:]
        else:
            continue
        if proto not in (6, 17):
            continue
        out.write(json.dumps(dict(proto="tcp" if proto == 6 else "udp", src=src, dst=dst,
                                  port=struct.unpack("!H", ports[2:4])[0])) + "\n")


def serve(where, root, font):
    Server(where, "%s/%s.hits" % (root, where), Path(font).read_bytes())
    if where == "world":
        NameServer()
        for lan in ("home", "via"):
            threading.Thread(target=sniff, args=("w-" + lan, "%s/%s.wire" % (root, lan)), daemon=True).start()
    Path(root, where + ".ready").touch()
    signal.pause()


# ---- the networks -----------------------------------------------------

def run(*command):
    subprocess.run(command, check=True)


def at_rest(enter, device):
    """Whether the link has the IPv6 address the kernel gives it a second or two after it is up. That one settling is
    a network change, for which Chromium drops what it is loading (ERR_NETWORK_CHANGED)."""
    out = subprocess.run([*enter, "ip", "-6", "-o", "address", "show", "dev", device, "scope", "link"], check=True,
                         capture_output=True, text=True).stdout
    return "inet6" in out and "tentative" not in out


def inside(root, uid, gid, args):
    """As root of a fresh user, mount, network and pid namespace: build the three machines, then test as the user."""
    run("mount", "--make-rprivate", "/")
    run("mount", "-t", "tmpfs", "tmpfs", "/run")
    nss = Path(root, "nsswitch.conf")
    nss.write_text("passwd: files\ngroup: files\nhosts: files dns\n")
    run("mount", "--bind", str(nss), "/etc/nsswitch.conf")
    hosts = Path(root, "hosts")
    hosts.write_text("127.0.0.1 localhost\n::1 localhost\n")
    run("mount", "--bind", str(hosts), "/etc/hosts")
    for lan in ("home", "via"):
        Path(root, lan + ".resolv").write_text(
            "nameserver %s.1\noptions timeout:2 attempts:2\n" % (HOME if lan == "home" else VIA))
    children = []

    def machine(name, resolv):
        script = "mount --bind %s /etc/resolv.conf; ip link set lo up; echo; exec sleep infinity" % resolv
        child = subprocess.Popen(["unshare", "--net", "--mount", "sh", "-c", script], stdout=subprocess.PIPE)
        child.stdout.readline()
        children.append(child)
        return ["nsenter", "-t", str(child.pid), "-n", "-m", "--"], child.pid

    in_world, world = machine("world", Path(root, "home.resolv"))
    in_via, via = machine("via", Path(root, "via.resolv"))
    run("mount", "--bind", str(Path(root, "home.resolv")), "/etc/resolv.conf")
    run("ip", "link", "set", "lo", "up")
    for lan, net, pid, enter in (("home", HOME, None, []), ("via", VIA, via, in_via)):
        run("ip", "link", "add", "lan-" + lan, "type", "veth", "peer", "name", "w-" + lan)
        run("ip", "link", "set", "w-" + lan, "netns", str(world))
        if pid:
            run("ip", "link", "set", "lan-" + lan, "netns", str(pid))
        run(*enter, "ip", "address", "add", net + ".2/24", "dev", "lan-" + lan)
        run(*in_world, "ip", "address", "add", net + ".1/24", "dev", "w-" + lan)
        run(*in_world, "ip", "link", "set", "w-" + lan, "up")
        run(*enter, "ip", "link", "set", "lan-" + lan, "up")
        run(*enter, "ip", "route", "add", "default", "via", net + ".1")
    run("ip", "address", "add", OWN + "/32", "dev", "lan-home")
    run("ip", "-6", "address", "add", HOME6 + "2/64", "dev", "lan-home", "nodad")
    run(*in_world, "ip", "-6", "address", "add", HOME6 + "1/64", "dev", "w-home", "nodad")
    run("ip", "-6", "route", "add", "default", "via", HOME6 + "1")
    run(*in_world, "ip", "route", "add", OWN + "/32", "dev", "w-home")
    for address in sorted(set(PUBLIC.values())):
        run(*in_world, "ip", "address", "add", address + "/32", "dev", "lo")
    run(*in_world, "ip", "-6", "address", "add", WORLD6 + "/128", "dev", "lo")

    me = [sys.executable, "-B", str(Path(__file__).resolve())]
    font = subprocess.run(["fc-match", "-f", "%{file}", "monospace:fontformat=TrueType"], check=True,
                          capture_output=True, text=True).stdout
    for name, enter in (("home", []), ("via", in_via), ("world", in_world)):
        children.append(subprocess.Popen([*enter, *me, "--serve", name, root, font]))
    as_user = ["unshare", "--map-user=%d" % uid, "--map-group=%d" % gid, "--"]
    far = Path(root, "far")
    far.mkdir(mode=0o700)
    options = parser().parse_args(args)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("SKETERM_", "XDG_"))}
    env.update({k: str(far) for k in ("XDG_RUNTIME_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME", "HOME")})
    children.append(subprocess.Popen([*in_via, *as_user, str(options.far_mux or options.bin_dir / "sketerm-mux"), "--broker"], env=env,
                                     stderr=Path(root, "far.log").open("w")))
    deadline = time.monotonic() + 15
    wanted = [Path(root, n + ".ready") for n in ("home", "via", "world")] + [far / "sketerm/mux.sock"]
    while not all(p.exists() for p in wanted) or not (at_rest([], "lan-home") and at_rest(in_via, "lan-via")):
        if time.monotonic() > deadline:
            raise RuntimeError("not ready: %s" % ([str(p) for p in wanted if not p.exists()] or "the network"))
        time.sleep(0.05)
    try:
        # This is the namespace's init: what the browser leaves behind is adopted here and must be reaped.
        tests = subprocess.Popen([*as_user, *me, "--run", root, *args])
        ours = {child.pid for child in (*children, tests)}
        while tests.poll() is None:
            for pid in map(int, Path("/proc/self/task/%d/children" % os.getpid()).read_text().split()):
                if pid not in ours:
                    os.waitpid(pid, os.WNOHANG)
            time.sleep(0.05)
        return tests.returncode
    finally:
        for child in children:
            child.kill()


def parser():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--bin-dir", type=Path, default=HERE.parent / "zig-out/dev-bin", help="has sketerm-mcp, sketerm-mux")
    p.add_argument("--helper", type=Path, help="sketerm-webengine (default: the one in --bin-dir)")
    p.add_argument("--far-mux", type=Path, help="another sketerm-mux for the via host, an older one to see it refused")
    p.add_argument("--timeout", type=float, default=90)
    p.add_argument("--in-place", action="store_true", help="run the programs themselves, not copies (nothing is built meanwhile)")
    p.add_argument("--test", action="append", help="run only this test")
    return p


# ---- the tests --------------------------------------------------------

def rig():
    spec = importlib.util.spec_from_file_location("untrusted_rig", HERE / "test-web-untrusted.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Public(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.root = Path(OPTIONS.root)
        cls.rig = rig()
        cls.mcp = cls.start("m")

    @classmethod
    def start(cls, name, **env):
        root = cls.root / name
        root.mkdir(mode=0o700)
        ssh = root / "ssh"
        far = cls.root / "far"
        ssh.write_text("#!/bin/sh\n[ \"$1\" = -G ] && { echo hostname 127.0.0.1; exit 0; }\n"
                       "export XDG_RUNTIME_DIR=%s XDG_STATE_HOME=%s XDG_CONFIG_HOME=%s\nexec %s --proxy\n"
                       % (far, far, far, OPTIONS.far_mux or OPTIONS.bin_dir / "sketerm-mux"))
        ssh.chmod(0o700)
        command = [str(OPTIONS.bin_dir / "sketerm-mcp"), "--no-record", "--structured", "--tools", "browser,core"]
        mcp = cls.rig.MCP(root, command, OPTIONS.helper, OPTIONS.timeout,
                          dict(SKETERM_SSH=str(ssh), SKETERM_MUX_BIN=str(OPTIONS.bin_dir / "sketerm-mux"), **env),
                          # A service worker without a certificate, and Chromium's own check of public pages that
                          # reach into a private network out of the way: it knows no address behind a proxy, and
                          # would make the control (test_10) prove nothing.
                          ["--unsafely-treat-insecure-origin-as-secure=http://app.test",
                           "--disable-features=LocalNetworkAccessChecks"])
        mcp.initialize()
        return mcp

    @classmethod
    def tearDownClass(cls):
        cls.mcp.close()

    def setUp(self):
        self.marks = {p: p.stat().st_size for p in self.root.glob("*.hits")}
        self.marks.update({p: p.stat().st_size for p in self.root.glob("*.wire")})

    def lines(self, name):
        path = self.root / name
        with path.open() as f:
            f.seek(self.marks.get(path, 0))
            return [json.loads(line) for line in f if line.endswith("\n")]

    def hits(self, private):
        """What the private (or the public) servers saw since the test began."""
        found = [h for n in ("home", "via", "world") for h in self.lines(n + ".hits")]
        return [h for h in found if (h["at"] in PUBLIC.values() or h["at"] == WORLD6) is not private]

    def assert_nothing_private(self, allow=()):
        time.sleep(0.5)
        self.assertEqual([h for h in self.hits(True) if h["at"] not in allow], [], "a private server was reached")
        for lan, net in (("home", HOME), ("via", VIA)):
            stray = [p for p in self.lines(lan + ".wire") if p["dst"] not in PUBLIC.values() and p["dst"] != WORLD6
                     and p["dst"] not in allow and not (p["proto"] == "udp" and p["port"] == 53)]
            self.assertEqual(stray, [], "a packet left %s for a private address" % lan)
            udp = [p for p in self.lines(lan + ".wire") if p["proto"] == "udp" and p["port"] != 53]
            self.assertEqual(udp, [], "UDP left %s" % lan)

    def open(self, url="http://app.test/", route="direct", mcp=None, wait=True, **policy):
        merged = dict(public_subresources=True, allow_hosts=["app.test"], block_ads=False)
        merged.update(policy)
        mcp = mcp or self.mcp
        facts = mcp.tool("web_open", url=url, snapshot="none", ephemeral=True, route=route, policy=merged,
                         timeout_ms=30000)
        self.addCleanup(lambda: mcp.unusable or mcp.raw_tool("web_close", pane=facts["view"]))
        if wait:
            self.assertIsNone(facts.get("load_error"), facts)
        return facts["view"], facts

    def policy(self, pane, mcp=None):
        return (mcp or self.mcp).tool("web_policy", pane=pane)

    LOAD = """
const kind=%s, url=%s;
const done=(e,ok)=>new Promise(r=>{e[ok]=()=>r('ok');e.onerror=()=>r('failed');setTimeout(()=>r('timeout'),15000)});
if(kind==='fetch'){try{await fetch(url,{mode:'no-cors'});return 'ok'}catch(e){return 'failed'}}
if(kind==='xhr'){const x=new XMLHttpRequest();x.open('GET',url);const p=done(x,'onload');x.send();return p}
if(kind==='websocket'){const w=new WebSocket(url.replace('http','ws'));return done(w,'onmessage')}
if(kind==='font'){try{await new FontFace('f'+Math.random(),`url(${url})`).load();return 'ok'}catch(e){return 'failed'}}
if(kind==='iframe'){const f=document.createElement('iframe');f.src=url;const p=done(f,'onload');let said='failed';
  addEventListener('message',e=>{if(e.source===f.contentWindow)said='ok'});document.body.append(f);
  await p;await new Promise(r=>setTimeout(r,300));return said}
const e=document.createElement({image:'img',script:'script',style:'link',media:'audio'}[kind]);
if(kind==='style'){e.rel='stylesheet';e.href=url}else e.src=url;
const p=done(e,kind==='media'?'oncanplaythrough':'onload');if(kind==='media')e.preload='auto';document.body.append(e);return p;"""
    PATHS = dict(image="/x.png", script="/script.js", style="/style.css", font="/f.ttf", media="/tone.wav",
                 fetch="/data.json", xhr="/data.json", iframe="/frame.html", websocket="/ws")

    def load(self, pane, kind, url, mcp=None):
        return (mcp or self.mcp).evaluate(pane, self.LOAD % (json.dumps(kind), json.dumps(url)))

    def test_01_capability(self):
        caps = self.mcp.tool("capabilities")
        self.assertIs(caps["web_public_subresources"], True)
        self.assertEqual(sorted(caps["web_address_checked_routes"]), ["direct", "via"])
        self.assertIs(caps["web_policy_any_host"], True)

    def whole(self, route):
        pane, _ = self.open("http://app.test/whole.html", route)
        state = self.mcp.evaluate(pane, """
await document.fonts.ready;
const media=document.getElementById('media');
if(media.readyState<4&&!media.error)await new Promise(r=>{media.oncanplaythrough=media.onerror=r});
const img=i=>document.getElementById(i).naturalWidth, css=getComputedStyle(document.getElementById('css'));
return {script:window.farScript===true, color:css.color, font:document.fonts.check('12px far'),
 imgs:['img','six','mixed','moved'].map(img), media:media.readyState,
 json:await (await fetch('http://api.test/data.json')).json()};""")
        # A font is first looked for in the cache alone (ERR_CACHE_MISS); six.test has no address the via machine reaches.
        failed = [r for r in self.mcp.tool("web_network", pane=pane, max=128)["requests"]
                  if r.get("error_code") not in (None, 0, -400) and "six.test" not in r["url"]]
        self.assertEqual(failed, [], "a file of the page failed to load")
        six = 0 if route.startswith("via") else 1  # The via machine has no IPv6.
        self.assertEqual(state, dict(script=True, color="rgb(1, 2, 3)", font=True, imgs=[1, six, 1, 1], media=4,
                                     json=dict(far=True)))
        self.assertEqual(self.load(pane, "websocket", "http://ws.test/ws"), "ok")
        seen = {h["host"] for h in self.hits(False) if h["kind"] == "request"}
        wanted = {"app.test", "css.cdn.test", "js.cdn.test", "img.cdn.test", "font.cdn.test", "api.test", "frame.test",
                  "deep.test", "media.test", "mixed.test", "ws.test"} | ({"six.test"} if six else set())
        self.assertEqual(seen, wanted)
        peer = {h["peer"] for h in self.hits(False) if h["at"] != WORLD6}
        self.assertEqual(peer, {VIA + ".2"} if route.startswith("via") else {HOME + ".2"})
        facts = self.policy(pane)
        self.assertEqual({k: v for k, v in facts["denied"].items() if v}, {})
        self.assertGreaterEqual(facts["address_check"]["connections"], len(wanted))
        self.assertEqual(facts["address_check"]["refused"], 0)
        self.assert_nothing_private()
        return facts

    def test_02_whole_page_from_many_public_hosts(self):
        check = self.whole("direct")["address_check"]
        self.assertEqual((check["checked"], check["checked_by"], check["names_resolved_by"]),
                         (True, "this_host", "this_host"))

    def test_03_every_kind_of_file_is_refused_a_private_name(self):
        pane, _ = self.open()
        refused = 0
        for kind, path in self.PATHS.items():
            for name in PRIVATE_NAMES if kind in ("image", "fetch") else ("lan.test",):
                with self.subTest(kind=kind, name=name):
                    self.assertEqual(self.load(pane, kind, "http://" + name + path), "failed")
                    refused += kind != "websocket"
        facts = self.policy(pane)
        self.assertEqual(facts["denied"]["resolved_private_address"], refused)
        self.assertGreater(facts["address_check"]["refused"], refused)
        rows = [r for r in self.mcp.tool("web_network", pane=pane, max=128)["requests"] if "lan.test" in r["url"]]
        self.assertGreaterEqual(len(rows), 8)
        # A font is first looked for in the cache alone (ERR_CACHE_MISS), which asks for no connection.
        rows = [r for r in rows if r.get("error_code") != -400]
        self.assertEqual([r for r in rows if r.get("reason") != "resolved_private_address" or not r["blocked"]], [])
        # Written as an address, or a name that only this machine has: refused before any connection.
        for host in ("10.77.0.1", "127.0.0.1", "[::1]", "localhost", "2130706433"):
            with self.subTest(host=host):
                self.assertEqual(self.load(pane, "fetch", "http://%s/x.png" % host), "failed")
        self.assertEqual(self.policy(pane)["denied"]["private_address"], 5)
        self.assert_nothing_private()

    def test_04_redirects(self):
        pane, _ = self.open()
        for name in ("lan.test", "loop.test", "own.test"):
            for kind in ("image", "fetch", "iframe"):
                with self.subTest(kind=kind, name=name):
                    to = quote("http://" + name + self.PATHS[kind], safe="")
                    self.assertEqual(self.load(pane, kind, "http://api.test/redirect?to=" + to), "failed")
        self.assertEqual(self.policy(pane)["denied"]["resolved_private_address"], 9)
        self.assert_nothing_private()

    def test_05_the_page_itself(self):
        lan = quote("http://lan.test/", safe="")
        for url in ("http://lan.test/", "http://app.test/redirect?to=" + lan):
            with self.subTest(url=url):
                pane, facts = self.open(url, wait=False, allow_hosts=["app.test", "lan.test"])
                self.assertEqual(facts["load_error"]["msg"],
                                 "navigation refused by network policy: resolved_private_address")
                self.assertGreaterEqual(self.policy(pane)["denied"]["resolved_private_address"], 1)
        # The page still follows allow_hosts, whatever its files may do.
        pane, facts = self.open("http://frame.test/", wait=False)
        self.assertIn("top_host", facts["load_error"]["msg"])
        # A failure says what failed, not that a proxy did.
        for url, msg in (("http://nowhere.test/", "ERR_NAME_NOT_RESOLVED"), ("http://app.test:81/", "ERR_CONNECTION_REFUSED")):
            with self.subTest(url=url):
                _, facts = self.open(url, wait=False, allow_hosts=["app.test", "nowhere.test"])
                self.assertIn(msg.removeprefix("ERR_"), facts["load_error"]["msg"])
        self.assert_nothing_private()

    def test_06_a_name_that_turns_private(self):
        pane, _ = self.open()
        self.assertEqual(self.load(pane, "image", "http://rebind.test/x.png?1"), "ok")
        for kind in ("image", "fetch", "iframe"):
            self.assertEqual(self.load(pane, kind, "http://rebind.test" + self.PATHS[kind]), "failed")
        self.assertEqual(self.policy(pane)["denied"]["resolved_private_address"], 3)
        self.assert_nothing_private()

    def test_07_service_worker(self):
        pane, _ = self.open()
        before = self.policy(pane)["address_check"]["refused"]
        got = self.mcp.evaluate(pane, """
const reg=await navigator.serviceWorker.register('/sw.js');await navigator.serviceWorker.ready;
const answer=new Promise(r=>navigator.serviceWorker.onmessage=e=>r(e.data));
reg.active.postMessage(%s);return answer;""" % json.dumps(["http://api.test/data.json", "http://lan.test/x.png",
                                                            "http://loop.test/x.png", "http://10.77.0.1/x.png",
                                                            "http://api.test/redirect?to=http%3A%2F%2Flan.test%2F"]))
        self.assertEqual(list(got.values()), ["ok"] + ["failed"] * 4)
        self.assertGreaterEqual(self.policy(pane)["address_check"]["refused"] - before, 4)
        self.assert_nothing_private()

    def test_08_lanes_beside_http(self):
        pane, _ = self.open()
        out = self.mcp.evaluate(pane, """
for(const rel of ['preconnect','dns-prefetch','prefetch','modulepreload'])for(const h of ['lan.test','loop.test']){
  const l=document.createElement('link');l.rel=rel;l.href='http://'+h+'/x.png';document.head.append(l)}
const pc=new RTCPeerConnection({iceServers:[{urls:['stun:lan.test:3478','stun:10.77.0.1:3478','stun:api.test:3478']},
  {urls:['turn:lan.test:80?transport=tcp','turn:10.77.0.1:80?transport=tcp'],username:'u',credential:'p'}]});
const seen=[];pc.onicecandidate=e=>e.candidate&&seen.push(e.candidate.candidate);
pc.createDataChannel('x');await pc.setLocalDescription(await pc.createOffer());
const other=new RTCPeerConnection();other.createDataChannel('y');const offer=await other.createOffer();
await pc.setRemoteDescription({type:'answer',sdp:offer.sdp.replace('a=setup:actpass','a=setup:active')});
for(const c of ['candidate:1 1 tcp 1518280447 10.77.0.1 80 typ host tcptype passive',
                'candidate:2 1 udp 2113937151 10.77.0.1 9999 typ host',
                'candidate:3 1 tcp 1518280447 127.0.0.1 80 typ host tcptype passive'])
  try{await pc.addIceCandidate({candidate:c,sdpMid:'0',sdpMLineIndex:0})}catch(e){}
let transport='none';if(window.WebTransport){try{const t=new WebTransport('https://lan.test:443/');
  await Promise.race([t.ready,new Promise((_,r)=>setTimeout(r,3000))]);transport='open'}catch(e){transport='failed'}}
try{navigator.sendBeacon('http://lan.test/beacon','x')}catch(e){}
// Asks the local network for televisions, by multicast.
for(const ask of [()=>new PresentationRequest(['http://app.test/','cast:CC1AD845']).getAvailability(),
  ()=>{const v=document.createElement('video');v.src='http://media.test/tone.wav';document.body.append(v);
    return v.remote.watchAvailability(()=>{})}])try{ask().catch(()=>{})}catch(e){}
await new Promise(r=>setTimeout(r,6000));pc.close();other.close();return {seen,transport};""")
        self.assertEqual(out["seen"], [])
        self.assertNotEqual(out["transport"], "open")
        self.assert_nothing_private()

    def test_09_limits_and_tightening(self):
        pane, _ = self.open(block_types=["image"], max_requests=5)
        self.assertEqual(self.load(pane, "image", "http://img.cdn.test/x.png"), "failed")
        self.assertEqual(self.load(pane, "fetch", "http://api.test/data.json"), "ok")
        facts = self.policy(pane)
        self.assertGreaterEqual(facts["denied"]["resource_type"], 1)
        self.assertIs(facts["policy"]["public_subresources"], True)
        # Naming hosts ends the option; beside it they would change nothing.
        both = self.mcp.raw_tool("web_policy_set", pane=pane, policy=dict(public_subresources=True,
                                                                          allow_subresource_hosts=["js.cdn.test"]))
        self.assertTrue(both["isError"] and both["structuredContent"]["error"]["code"] == "refused", both)
        self.assertEqual(self.load(pane, "style", "http://css.cdn.test/style.css"), "ok")
        tightened = self.mcp.tool("web_policy_set", pane=pane, policy=dict(allow_subresource_hosts=["js.cdn.test"]))
        self.assertEqual(sorted(tightened["tightened"]), ["allow_subresource_hosts", "public_subresources"])
        self.assertEqual(self.load(pane, "fetch", "http://api.test/data.json"), "failed")
        self.assertEqual(self.load(pane, "script", "http://js.cdn.test/script.js"), "ok")
        self.assertEqual(self.policy(pane)["denied"]["sub_host"], 1)
        # Still the browser that checks, and still says so.
        self.assertIs(self.policy(pane)["address_check"]["checked"], True)
        back = self.mcp.raw_tool("web_policy_set", pane=pane, policy=dict(public_subresources=True))
        self.assertTrue(back["isError"] and back["structuredContent"]["error"]["code"] == "refused", back)
        self.assertEqual(self.load(pane, "fetch", "http://js.cdn.test/data.json"), "ok")
        self.assertEqual(self.load(pane, "fetch", "http://js.cdn.test/data.json"), "failed")
        self.assertEqual(self.policy(pane)["exhausted_reason"], "request_cap")

    def test_10_policies_without_the_option_are_as_before(self):
        # The control for every refusal above: the same servers, reached.
        facts = self.mcp.tool("web_open", url="http://app.test/", snapshot="none", ephemeral=True, timeout_ms=30000,
                              policy=dict(allow_hosts=["app.test"], allow_subresource_hosts=["lan.test", "loop.test"]))
        pane = facts["view"]
        self.addCleanup(lambda: self.mcp.raw_tool("web_close", pane=pane))
        for name, at in (("lan.test", HOME + ".1"), ("loop.test", "127.0.0.1")):
            self.assertEqual(self.load(pane, "image", "http://%s/x.png" % name), "ok")
            self.assertTrue([h for h in self.hits(True) if h["at"] == at])
        self.assertEqual(self.load(pane, "image", "http://img.cdn.test/x.png"), "failed")
        facts = self.policy(pane)
        self.assertEqual(facts["denied"]["sub_host"], 1)
        self.assertNotIn("address_check", facts)

    def test_11_what_it_refuses_to_open(self):
        base = dict(url="http://app.test/", snapshot="none", timeout_ms=30000)
        policy = dict(public_subresources=True, allow_hosts=["app.test"])
        cases = [dict(policy=policy), dict(policy=policy, profile="work"),
                 dict(policy=dict(policy, allow_private_addresses=True), ephemeral=True),
                 dict(policy=dict(policy, untrusted=True), ephemeral=True),
                 dict(policy=dict(policy, navigation_guard=dict(hosts=[dict(host="app.test")])), ephemeral=True)]
        for case in cases:
            with self.subTest(case=case):
                got = self.mcp.raw_tool("web_open", **base, **case)
                self.assertTrue(got.get("isError"), got)
                self.assertEqual(got["structuredContent"]["error"]["code"], "refused", got)
        got = self.mcp.raw_tool("web_policy_set", profile="work", policy=policy)
        self.assertEqual(got["structuredContent"]["error"]["code"], "refused", got)
        self.assertEqual(self.hits(False) + self.hits(True), [])

    def test_12_a_helper_that_cannot_check(self):
        for n, flag in enumerate(("SKETERM_WEB_DISABLE_PUBLIC_EGRESS", "SKETERM_WEB_DISABLE_PUBLIC_SUBRESOURCES")):
            with self.subTest(flag=flag):
                mcp = self.start("old%d" % n, **{flag: "1"})
                try:
                    got = mcp.raw_tool("web_open", url="http://app.test/", snapshot="none", ephemeral=True,
                                       policy=dict(public_subresources=True), timeout_ms=30000)
                    self.assertTrue(got.get("isError"), got)
                    self.assertEqual(got["structuredContent"]["error"]["code"], "unavailable", got)
                    self.assertEqual(self.hits(False) + self.hits(True), [])
                finally:
                    mcp.close()

    def crowd(self, route):
        """A page that wants more connections at once than any proxy on the way has room for by the old counts."""
        pane, _ = self.open(route=route)
        origins = ["http://%s:%d" % (name, port) for name in sorted(PUBLIC) for port in (80, 443)
                   if name not in ("rebind.test", "mixed.test")]
        got = self.mcp.evaluate(pane, """
const all=[];for(const o of %s)for(let i=0;i<12;i++)all.push(fetch(o+'/held.json?'+i,{cache:'no-store',priority:'high'})
  .then(r=>r.json()).then(j=>j.far===true,()=>false));
const done=await Promise.all(all);return [done.length,done.filter(x=>x).length];""" % json.dumps(origins))
        self.assertEqual(got, [240, 240])

    def test_13_a_page_with_very_many_connections(self):
        self.crowd("direct")

    def test_14_pages_that_are_no_web_page(self):
        # chrome://inspect looks for debuggers on this machine's own ports, and file: reads its disk.
        for url in ("chrome://inspect/", "chrome://version/", "file:///etc/hosts", "view-source:http://lan.test/",
                    "javascript:location='http://lan.test/'", "data:text/html,<img src=http://lan.test/x.png>"):
            with self.subTest(url=url):
                pane, facts = self.open(url, wait=False)
                self.assertEqual(facts["load_error"]["msg"], "navigation refused by network policy: scheme")
                self.assertEqual(self.policy(pane)["denied"]["scheme"], 1)
        self.assert_nothing_private()

    def any_host(self, **case):
        """A page that leads elsewhere, opened with '*' in place of a list."""
        away = "http://app.test/redirect?to=" + quote("http://frame.test/", safe="")
        facts = self.mcp.tool("web_open", url=away, snapshot="none", timeout_ms=30000, **case)
        self.addCleanup(lambda: self.mcp.raw_tool("web_close", pane=facts["view"]))
        return facts["view"], facts

    def test_15_any_host(self):
        proxy = SocksProxy()
        for route in ("direct", "proxy:socks5h://127.0.0.1:%d" % proxy.port):
            with self.subTest(route=route):
                pane, facts = self.any_host(route=route, policy=dict(allow_hosts=["*"], block_ads=False))
                self.assertIsNone(facts.get("load_error"), facts)
                self.assertEqual(self.mcp.evaluate(pane, "return location.host"), "frame.test")
                for kind, name in (("image", "img.cdn.test"), ("fetch", "api.test"), ("iframe", "deep.test")):
                    self.assertEqual(self.load(pane, kind, "http://%s%s" % (name, self.PATHS[kind])), "ok")
                # Written as a private address it is refused; a name that leads to one is not caught here.
                self.assertEqual(self.load(pane, "fetch", "http://10.77.0.1/x.png"), "failed")
                self.assertEqual(self.load(pane, "image", "http://lan.test/x.png"), "ok")
                facts = self.policy(pane)
                self.assertEqual(facts["denied"]["private_address"], 1)
                self.assertEqual(facts["policy"]["allow_hosts"], ["*"])
                self.assertNotIn("address_check", facts)

        # For files only, the page stays where it was opened.
        _, facts = self.any_host(policy=dict(allow_subresource_hosts=["*"]))
        self.assertIn("redirect_host", facts["load_error"]["msg"])

        # A list can take its place on a live view, and it does not come back.
        pane, _ = self.any_host(policy=dict(allow_hosts=["*"], block_ads=False))
        self.assertEqual(self.mcp.tool("web_policy_set", pane=pane, policy=dict(allow_hosts=["frame.test"]))["tightened"],
                         ["allow_hosts"])
        self.assertEqual(self.load(pane, "image", "http://img.cdn.test/x.png"), "failed")
        back = self.mcp.raw_tool("web_policy_set", pane=pane, policy=dict(allow_hosts=["*"]))
        self.assertTrue(back["isError"] and back["structuredContent"]["error"]["code"] == "refused", back)

        for policy in (dict(allow_hosts=["*", "app.test"]), dict(allow_hosts=["*.test"]),
                       dict(allow_hosts=["*"], untrusted=True)):
            got = self.mcp.raw_tool("web_open", url="http://app.test/", ephemeral=True, policy=policy)
            self.assertEqual(got["structuredContent"]["error"]["code"], "invalid_args", got)

    def test_16_any_public_host_for_the_page_too(self):
        any_public = dict(public_subresources=True, allow_hosts=["*"], block_ads=False)
        pane, facts = self.any_host(ephemeral=True, policy=any_public)
        self.assertIsNone(facts.get("load_error"), facts)
        self.assertEqual(self.mcp.evaluate(pane, "return location.host"), "frame.test")
        self.assertEqual(self.load(pane, "image", "http://img.cdn.test/x.png"), "ok")
        self.assertEqual(self.load(pane, "image", "http://lan.test/x.png"), "failed")
        lan = "http://app.test/redirect?to=" + quote("http://lan.test/", safe="")
        for url in ("http://lan.test/", lan):
            _, facts = self.open(url, wait=False, allow_hosts=["*"])
            self.assertIn("resolved_private_address", facts["load_error"]["msg"])
        # As wide as before and unchecked is no way to tighten.
        got = self.mcp.raw_tool("web_policy_set", pane=pane, policy=dict(allow_subresource_hosts=["*"]))
        self.assertTrue(got["isError"] and got["structuredContent"]["error"]["code"] == "refused", got)
        self.assertIs(self.policy(pane)["policy"]["public_subresources"], True)
        self.assert_nothing_private()

    def test_17_a_helper_that_does_not_know_any_host(self):
        mcp = self.start("older", SKETERM_WEB_DISABLE_POLICY_ANY_HOST="1")
        try:
            got = mcp.raw_tool("web_open", url="http://app.test/", policy=dict(allow_hosts=["*"]), timeout_ms=30000)
            self.assertEqual(got["structuredContent"]["error"]["code"], "unavailable", got)
            self.assertEqual(self.hits(False) + self.hits(True), [])
        finally:
            mcp.close()

    def test_18_with_languages_and_a_time_zone(self):
        wanted = dict(languages=["nl-BE", "nl", "en"], timezone="Asia/Tokyo")
        for route in ("direct", "via:far"):
            with self.subTest(route=route):
                facts = self.mcp.tool("web_open", url="http://app.test/", snapshot="none", ephemeral=True, route=route,
                                      policy=dict(public_subresources=True, block_ads=False), timeout_ms=30000, **wanted)
                pane = facts["view"]
                self.assertEqual(facts["page_locale"], wanted)
                self.assertEqual(self.mcp.evaluate(pane, "return [navigator.languages.join(),"
                                                         "Intl.DateTimeFormat().resolvedOptions().locale,"
                                                         "Intl.DateTimeFormat().resolvedOptions().timeZone].join(' ')"),
                                 "nl-BE,nl,en nl-BE Asia/Tokyo")
                self.assertEqual(self.load(pane, "fetch", "http://api.test/data.json"), "ok")
                self.assertEqual({h["language"] for h in self.hits(False) if h["kind"] == "request"},
                                 {"nl-BE,nl;q=0.9,en;q=0.8"})
                # Its addresses are checked like those of any other such view.
                self.assertEqual(self.load(pane, "image", "http://lan.test/x.png"), "failed")
                check = self.policy(pane)["address_check"]
                self.assertEqual((check["checked"], check["refused"]), (True, 1))
                self.mcp.tool("web_close", pane=pane)
        self.assert_nothing_private()

    def test_20_via_checks_on_the_far_machine(self):
        if OPTIONS.far_mux:
            got = self.mcp.raw_tool("web_open", url="http://app.test/", snapshot="none", ephemeral=True, route="via:far",
                                    policy=dict(public_subresources=True), timeout_ms=30000)
            self.assertTrue(got.get("isError"), got)
            self.assertIn("too old", got["content"][0]["text"])
            self.assertEqual(self.hits(False) + self.hits(True), [])
            return
        check = self.whole("via:far")["address_check"]
        self.assertEqual((check["checked"], check["checked_by"], check["names_resolved_by"]),
                         (True, "via_host", "via_host"))
        pane, _ = self.open(route="via:far")
        # Both machines' networks, the far one's own loopback and address, and a name that turns private.
        for name in ("lan.test", "farlan.test", "loop.test", "meta.test"):
            for kind in ("image", "fetch", "iframe", "websocket"):
                with self.subTest(kind=kind, name=name):
                    self.assertEqual(self.load(pane, kind, "http://" + name + self.PATHS[kind]), "failed")
        self.assertEqual(self.policy(pane)["denied"]["resolved_private_address"], 12)
        self.assert_nothing_private()

    def test_21_a_proxy_resolves_the_names(self):
        proxy = SocksProxy()
        pane, _ = self.open(route="proxy:socks5h://127.0.0.1:%d" % proxy.port)
        self.assertEqual(self.load(pane, "image", "http://img.cdn.test/x.png"), "ok")
        self.assertEqual(self.load(pane, "fetch", "http://10.77.0.1/x.png"), "failed")
        facts = self.policy(pane)
        self.assertEqual(facts["address_check"], dict(checked=False, checked_by="nobody", names_resolved_by="proxy",
                                                      connections=None, refused=None))
        self.assertEqual(facts["denied"]["private_address"], 1)
        # What the report says is true: this proxy reaches a private server and nobody stops it.
        self.assertEqual(self.load(pane, "image", "http://lan.test/x.png"), "ok")

    def test_22_via_outlives_the_far_daemon(self):
        if OPTIONS.far_mux:
            self.skipTest("the older daemon serves no such view")
        self.crowd("via:far")
        pane, _ = self.open(route="via:far")
        far = ("XDG_RUNTIME_DIR=%s/far" % self.root).encode()
        ended = 0
        for process in Path("/proc").iterdir():
            try:
                if process.name.isdigit() and (process / "comm").read_text().strip() == "sketerm-mux" and \
                        far in (process / "environ").read_bytes().split(b"\0"):
                    os.kill(int(process.name), signal.SIGTERM)
                    ended += 1
            except OSError:
                pass
        self.assertGreater(ended, 0)
        time.sleep(1)
        # The browser of this route is still the one that was started for the daemon that ended. Its `ssh` starts
        # another one, here at home, and that one checks as well.
        self.assertEqual(self.load(pane, "image", "http://img.cdn.test/x.png?again"), "ok")
        self.assertEqual(self.load(pane, "image", "http://lan.test/x.png?again"), "failed")
        self.assert_nothing_private()


class SocksProxy:
    """A caller's own proxy that connects anywhere, on the home machine's loopback."""

    def __init__(self):
        s = socket.create_server(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        threading.Thread(target=self.accept, args=(s,), daemon=True).start()

    def accept(self, listener):
        while True:
            threading.Thread(target=self.serve, args=(listener.accept()[0],), daemon=True).start()

    @staticmethod
    def serve(s):
        def take(n):
            data = b""
            while len(data) < n:
                more = s.recv(n - len(data))
                if not more:
                    raise OSError("closed")
                data += more
            return data
        try:
            take(take(2)[1])
            s.sendall(b"\x05\x00")
            host = take(take(5)[4]).decode()
            up = socket.create_connection((host, struct.unpack("!H", take(2))[0]), 10)
            s.sendall(b"\x05\x00\x00\x01" + bytes(6))
        except OSError:
            s.close()
            return

        def copy(a, b):
            try:
                while data := a.recv(65536):
                    b.sendall(data)
                b.shutdown(socket.SHUT_WR)
            except OSError:
                pass
        threading.Thread(target=copy, args=(up, s), daemon=True).start()
        copy(s, up)


def main():
    global OPTIONS
    args = sys.argv[1:]
    if args[:1] == ["--serve"]:
        return serve(*args[1:])
    if args[:1] == ["--inside"]:
        return inside(args[1], int(args[2]), int(args[3]), args[4:])
    if args[:1] == ["--run"]:
        OPTIONS = parser().parse_args(args[2:])
        OPTIONS.root = args[1]
        names = ["Public." + t for t in OPTIONS.test] if OPTIONS.test else None
        suite = unittest.defaultTestLoader.loadTestsFromNames(names, sys.modules[__name__]) if names else \
            unittest.defaultTestLoader.loadTestsFromTestCase(Public)
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1
    options = parser().parse_args(args)
    with tempfile.TemporaryDirectory(prefix="wp-", dir="/tmp") as root:
        # Copies: a build that finishes during a run replaces the originals.
        pins = Path(root, "bin")
        pins.mkdir()
        for name, source in (("sketerm-mcp", options.bin_dir / "sketerm-mcp"), ("sketerm-mux", options.bin_dir / "sketerm-mux"),
                             ("sketerm-webengine", options.helper or options.bin_dir / "sketerm-webengine")):
            (os.symlink if options.in_place else shutil.copy2)(source.resolve(), pins / name)
        args = ["--bin-dir", str(pins), "--helper", str(pins / "sketerm-webengine"), "--timeout", str(options.timeout)]
        if options.far_mux:
            args += ["--far-mux", shutil.copy2(options.far_mux.resolve(), pins / "far-mux")]
        args += [word for test in options.test or [] for word in ("--test", test)]
        return subprocess.call(["unshare", "--user", "--map-root-user", "--mount", "--net", "--pid", "--fork",
                                "--mount-proc", "--propagation", "private", "--kill-child=SIGKILL", sys.executable,
                                "-B", str(Path(__file__).resolve()), "--inside", root, str(os.getuid()),
                                str(os.getgid()), *args])


if __name__ == "__main__":
    sys.exit(main())
