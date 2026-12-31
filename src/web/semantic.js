// Semantic-layer content script for sketerm-web.
//
// This file is a FUNCTION EXPRESSION, not a statement: cefhost's
// render-process handler evaluates it in the V8 context of every frame
// (on_context_created), calls the resulting function with the native
// reply function, and keeps the command handler it RETURNS. Everything
// here is engine-agnostic DOM work: the script walks the document,
// assigns per-document engine-local ids (WeakMap + counter) and answers
// commands. It owns NO stable ids and computes NO deltas -- those live
// in src/web/semantic.zig, which diffs the full walks this script
// emits.
//
// Transport: strings both ways. Out through `post`, in through the
// returned `handle`, which the renderer calls for each `sketerm.cmd`
// process message. Both are values only this closure and the renderer
// hold: nothing is installed on `window`, a prototype or any other
// object page script can reach, so the page can neither call the
// handler nor forge a reply, and it cannot even tell the layer is
// there by enumerating its own globals (smoke-web's globals stage
// asserts exactly that). The one page-facing hook is the extension
// bootstrap's one-shot event, and it exists only in an extension's own
// documents (see `extBootListen`).
//
// SECURITY: this runs at context creation, BEFORE any page script, so
// the intrinsics captured below are the pristine ones. Page script can
// still lie about its OWN DOM (that is not defensible from inside the
// page), but it cannot forge, alter or observe a reply.

(function (post, testHooks) {
  if (typeof window === "undefined") return;
  if (typeof post !== "function") return;

  // Captured while they are still the originals: a page that later
  // patches JSON.stringify must not get to rewrite our replies.
  var stringify = JSON.stringify;
  var parseJson = JSON.parse;
  var ownDescriptor = Object.getOwnPropertyDescriptor;
  var applyFn = Reflect.apply;
  // A page may call something of its own `performance`, or stop its clock.
  var perf = window.performance, entriesByName = perf && perf.getEntriesByName;
  var clockNow = Date.now, later = setTimeout;
  // What evaluate() itself needs. A page that wraps one of these to see who
  // calls it must see the assistant's code alone, never the way it got in.
  // The same holds for how a value is written down, except for an element:
  // its role and name are read from the page like everything of its tree.
  var evalGlobal = eval, stopTimer = clearTimeout, promiseThen = Promise.prototype.then;
  var uncurry = Function.prototype.bind.bind(Function.prototype.call);
  var unitOf = uncurry(String.prototype.charCodeAt), tagOf = uncurry(Object.prototype.toString);
  var pushTo = uncurry(Array.prototype.push), popFrom = uncurry(Array.prototype.pop);
  var isoOf = uncurry(Date.prototype.toISOString);
  var keysOf = Object.keys, bareObject = Object.create, least = Math.min;
  // The event accessors the error hooks read. Read through a patched
  // prototype getter, every page error would call page code from here.
  function getterOf(C, key) {
    try {
      return ownDescriptor(C.prototype, key).get || null;
    } catch (e) {
      return null;
    }
  }
  var errorMessageOf = getterOf(ErrorEvent, "message");
  var rejectionReasonOf = getterOf(PromiseRejectionEvent, "reason");

  // Per-context token: a fresh document means a fresh script instance,
  // which is exactly how the helper detects a navigation.
  var DOC = ((Math.random() * 0x7ffffffe) | 0) + 1;
  // Context-owned identity, not an application window marker and not semantic
  // ids (which deliberately carry across documents). BFCache restores retain it.
  var reviewNonce = new Uint32Array(4);
  crypto.getRandomValues(reviewNonce);
  var reviewDocument = Array.prototype.map.call(reviewNonce, function (n) {
    return ("00000000" + n.toString(16)).slice(-8);
  }).join("");
  // The last REVIEW_KEEP page errors, by id. This runs on every page
  // error whether or not anyone is driving the page, so it touches no
  // page-patchable binding: a prototype-less record table instead of an
  // Array (push/shift and index setters live on prototypes), and the
  // String intrinsics captured above instead of the globals.
  var REVIEW_KEEP = 32;
  var reviewErrors = Object.create(null), reviewErrorId = 0;
  var toStr = String, strSlice = String.prototype.slice;
  function reviewError(kind, message) {
    var id = ++reviewErrorId;
    reviewErrors[id] = { id: id, kind: kind, message: applyFn(strSlice, toStr(message || ""), [0, 400]) };
    delete reviewErrors[id - REVIEW_KEEP];
  }
  // Where a piece of `s` that starts at `from` ends, so that a surrogate pair
  // stays whole: one unit before `end`, or after it when the piece is no more
  // than that pair. Half of one reaches the reader as U+FFFD.
  var unitAt = String.prototype.charCodeAt;
  function wholeEnd(s, from, end) {
    var a = applyFn(unitAt, s, [end - 1]), b = applyFn(unitAt, s, [end]);
    if (!(a >= 0xd800 && a <= 0xdbff && b >= 0xdc00 && b <= 0xdfff)) return end;
    return end - 1 > from ? end - 1 : end + 1;
  }
  function clip(s, max) {
    return applyFn(strSlice, s, [0, wholeEnd(s, 0, max)]);
  }
  function reviewErrorsSince(since) {
    var out = [];
    for (var id = Math.max(since, reviewErrorId - REVIEW_KEEP) + 1; id <= reviewErrorId; id++) {
      if (reviewErrors[id]) out.push(reviewErrors[id]);
    }
    return out;
  }
  window.addEventListener("error", function (e) {
    // Resource-error events are plain Events with no message; don't
    // mislabel them JS exceptions.
    var message;
    if (!errorMessageOf) return;
    try { message = applyFn(errorMessageOf, e, []); } catch (x) { return; }
    if (message) reviewError("uncaught_exception", message);
  });
  window.addEventListener("unhandledrejection", function (e) {
    // Don't enumerate arbitrary rejection objects or storage-bearing properties.
    var reason;
    if (!rejectionReasonOf) return;
    try { reason = applyFn(rejectionReasonOf, e, []); } catch (x) { return; }
    var desc = reason && typeof reason === "object" ? ownDescriptor(reason, "message") : null;
    reviewError("unhandled_rejection", typeof reason === "string" ? reason :
      (desc && typeof desc.value === "string" ? desc.value : "unhandled promise rejection"));
  });
  var NAVGEN = 0;
  var QUIESCE_MS = 120;
  var CLAMP = [40, 160, 4000];
  var MAX_NODES = 4000;
  var VALUE_CLAMP = 200;

  // How many children of ONE list-ish container get described before the
  // rest collapse to a single marker. 500 table rows cost 450 rows of
  // tokens to say what the first 50 already said.
  var LIST_CAP = 50;
  // Gated on tag OR aria role, and both are needed: a <table>'s rows are
  // children of a role-less <tbody>, which reaches `descend` as a
  // transparent "generic" container, so a role-only gate would miss the
  // single biggest case.
  var LIST_TAGS = { UL: 1, OL: 1, DL: 1, MENU: 1, TABLE: 1, TBODY: 1, SELECT: 1, DATALIST: 1 };
  var LIST_ROLES = { list: 1, listbox: 1, table: 1, grid: 1, menu: 1, menubar: 1, tablist: 1, tree: 1, feed: 1, rowgroup: 1 };

  var ids = new WeakMap();
  // Marker ids, keyed on the CONTAINER element so a re-walk reuses one.
  var moreIds = new WeakMap();
  // Exact raw href state stays renderer-local. The bounded token changes
  // whenever the same element's target changes, without putting an
  // attacker-sized href into every semantic walk.
  var linkGuards = new WeakMap();
  var nextId = 1;
  var nextLinkGuard = 1;
  var byId = new Map(); // rebuilt by every walk: stale nodes drop out
  // Elements the current walk recognised as ROWS of a repeated-sibling
  // list (see `repeatedRows`); rebuilt per walk like `byId`.
  var rowEls = new WeakSet();
  var detail = 1;
  var observer = null;
  var quiesce = null;
  // What tells a query whether the last walk still describes the page: its
  // number, whether anything happened since, and the state that changes
  // without an event or a mutation (see `current`).
  var walks = 0;
  var changed = true;
  var walkFocus = null;
  var walkControls = []; // element, its value, its states, ...
  var shadowRoots = [];

  // Test-only latency hook used by smoke-web to put a navigation
  // deterministically between command receipt and reply production.
  function delayed(kind, req, fn) {
    if (!testHooks) return false;
    var attr = document.documentElement && document.documentElement.getAttribute("data-sketerm-delay-" + kind);
    var ms = attr ? parseInt(attr, 10) : 0;
    if (ms > 0) {
      document.documentElement.removeAttribute("data-sketerm-delay-" + kind);
      setTimeout(fn, Math.min(ms, 5000));
      return true;
    }
    return false;
  }

  function send(obj) {
    try {
      obj.doc = DOC;
      obj.gen = NAVGEN;
      post(stringify(obj));
    } catch (e) {}
  }

  function idOf(el) {
    var v = ids.get(el);
    if (!v) {
      v = nextId++;
      ids.set(el, v);
    }
    return v;
  }

  // -- role derivation ------------------------------------------------

  var TAG_ROLE = {
    A: "link",
    ARTICLE: "article",
    ASIDE: "complementary",
    BLOCKQUOTE: "blockquote",
    BUTTON: "button",
    CODE: "code",
    DETAILS: "group",
    DIALOG: "dialog",
    FIELDSET: "group",
    FIGCAPTION: "caption",
    FOOTER: "contentinfo",
    FORM: "form",
    H1: "heading",
    H2: "heading",
    H3: "heading",
    H4: "heading",
    H5: "heading",
    H6: "heading",
    HEADER: "banner",
    HTML: "document",
    IFRAME: "iframe",
    IMG: "image",
    LABEL: "label",
    LEGEND: "label",
    LI: "listitem",
    MAIN: "main",
    NAV: "navigation",
    OL: "list",
    OPTION: "option",
    P: "paragraph",
    PRE: "code",
    PROGRESS: "progressbar",
    SECTION: "region",
    SELECT: "combobox",
    SUMMARY: "summary",
    TABLE: "table",
    TD: "cell",
    TEXTAREA: "textbox",
    TH: "columnheader",
    TR: "row",
    UL: "list"
  };

  var INPUT_ROLE = {
    button: "button",
    checkbox: "checkbox",
    color: "colorpicker",
    file: "button",
    image: "button",
    radio: "radio",
    range: "slider",
    reset: "button",
    submit: "button"
  };

  // Roles whose accessible name is their own text content.
  var TEXTY = {
    blockquote: 1,
    button: 1,
    caption: 1,
    cell: 1,
    code: 1,
    columnheader: 1,
    heading: 1,
    label: 1,
    link: 1,
    listitem: 1,
    option: 1,
    paragraph: 1,
    summary: 1,
    text: 1
  };

  var SKIP_TAG = {
    BASE: 1,
    HEAD: 1,
    LINK: 1,
    META: 1,
    NOSCRIPT: 1,
    SCRIPT: 1,
    STYLE: 1,
    TEMPLATE: 1,
    TITLE: 1
  };

  function roleOf(el) {
    var explicit = el.getAttribute && el.getAttribute("role");
    if (explicit) return explicit.split(/\s+/)[0];
    var tag = el.tagName;
    if (tag === "INPUT") {
      var t = (el.getAttribute("type") || "text").toLowerCase();
      if (t === "hidden") return "";
      return INPUT_ROLE[t] || "textbox";
    }
    if (tag === "A") return el.hasAttribute("href") ? "link" : "generic";
    if (tag === "BODY") return "generic";
    return TAG_ROLE[tag] || "generic";
  }

  function textOf(el) {
    var s = el.textContent || "";
    return s.replace(/\s+/g, " ").trim();
  }

  function labelledBy(el) {
    var ref = el.getAttribute("aria-labelledby");
    if (!ref) return "";
    var parts = [];
    ref.split(/\s+/).forEach(function (id) {
      var target = document.getElementById(id);
      if (target) parts.push(textOf(target));
    });
    return parts.join(" ").trim();
  }

  function fieldLabel(el) {
    if (el.id) {
      var lab = document.querySelector('label[for="' + cssEscape(el.id) + '"]');
      if (lab) return labelText(lab);
    }
    var p = el.parentElement;
    while (p) {
      if (p.tagName === "LABEL") return labelText(p);
      p = p.parentElement;
    }
    return "";
  }

  // A label's text WITHOUT the control it wraps: `<label>Tier
  // <select><option>Free<option>Pro</select></label>` names the field
  // "Tier", not "Tier FreePro".
  var CONTROL_TAG = { INPUT: 1, SELECT: 1, TEXTAREA: 1, BUTTON: 1 };

  function labelText(lab) {
    var out = "";
    for (var i = 0; i < lab.childNodes.length; i++) {
      var n = lab.childNodes[i];
      if (n.nodeType === 3) out += n.nodeValue;
      else if (n.nodeType === 1 && !CONTROL_TAG[n.tagName]) out += " " + labelText(n) + " ";
    }
    return out.replace(/\s+/g, " ").trim();
  }

  function cssEscape(s) {
    return s.replace(/["\\]/g, "\\$&");
  }

  // accname-lite: aria-label > aria-labelledby > alt/label > title >
  // placeholder > own text. Deliberately not the full accname spec.
  function nameOf(el, role) {
    var aria = el.getAttribute && el.getAttribute("aria-label");
    if (aria && aria.trim()) return aria.trim();
    var by = labelledBy(el);
    if (by) return by;
    if (el.tagName === "IMG") {
      var alt = el.getAttribute("alt");
      if (alt !== null) return alt.trim();
    }
    if (el.tagName === "INPUT" || el.tagName === "TEXTAREA" || el.tagName === "SELECT") {
      var lab = fieldLabel(el);
      if (lab) return lab;
      if (el.tagName === "INPUT" && (role === "button") && el.value) return String(el.value);
      var ph = el.getAttribute("placeholder");
      if (ph) return ph.trim();
    }
    var title = el.getAttribute && el.getAttribute("title");
    if (title && title.trim()) return title.trim();
    if (role === "document") return (document.title || "").trim();
    if (role === "row" && rowEls.has(el)) return rowLabel(el);
    if (TEXTY[role]) return textOf(el);
    // Last resort for custom widgets (a div with role=combobox, a
    // menu item, a switch): its own short text is what a user reads
    // off it, and a nameless node is unusable to an agent.
    if (ownText(el)) {
        var own = textOf(el);
        if (own && own.length <= 120) return own;
    }
    return "";
  }

  // A password's CURRENT VALUE never leaves the page: the agent-facing
  // answer is its length, which is all a "did the fill land" check
  // needs (the old browser_form_state made the same call).
  function valueOf(el) {
    var tag = el.tagName;
    if (tag === "INPUT") {
      var t = (el.getAttribute("type") || "text").toLowerCase();
      if (t === "checkbox" || t === "radio") return "";
      if (t === "password") {
        var n = String(el.value || "").length;
        return n ? "(" + n + " chars)" : "";
      }
      return clip(String(el.value || ""), VALUE_CLAMP);
    }
    if (tag === "TEXTAREA") return clip(String(el.value || ""), VALUE_CLAMP);
    if (tag === "SELECT") return clip(String(el.value || ""), VALUE_CLAMP);
    if (tag === "PROGRESS" || tag === "METER") return String(el.value);
    var vn = el.getAttribute && el.getAttribute("aria-valuenow");
    if (vn) return clip(String(vn), VALUE_CLAMP);
    return "";
  }

  // Form-validation state travels in `states`, so one snapshot answers
  // what the old browser_form_state tool answered: required, invalid,
  // checked, disabled -- plus the ARIA spellings custom controls use,
  // since a div-based widget has none of the DOM properties.
  function aria(el, name) {
    return (el.getAttribute && el.getAttribute(name)) || "";
  }

  function invalidOf(el) {
    if (aria(el, "aria-invalid") === "true") return true;
    try {
      if (el.willValidate && el.validity && el.validity.valid === false) return true;
    } catch (e) {}
    return false;
  }

  function statesOf(el) {
    var out = [];
    if (document.activeElement === el) out.push("focused");
    if (el.disabled || aria(el, "aria-disabled") === "true") out.push("disabled");
    if (el.checked || aria(el, "aria-checked") === "true") out.push("checked");
    if (aria(el, "aria-checked") === "mixed") out.push("mixed");
    if (el.readOnly || aria(el, "aria-readonly") === "true") out.push("readonly");
    if (el.required || aria(el, "aria-required") === "true") out.push("required");
    if (el.selected || aria(el, "aria-selected") === "true") out.push("selected");
    if (invalidOf(el)) out.push("invalid");
    var exp = aria(el, "aria-expanded");
    if (exp === "true") out.push("expanded");
    if (exp === "false") out.push("collapsed");
    var cur = aria(el, "aria-current");
    if (cur && cur !== "false") out.push("current");
    return out.join(",");
  }

  function hidden(el) {
    if (el.getAttribute && el.getAttribute("aria-hidden") === "true") return true;
    var st = window.getComputedStyle ? window.getComputedStyle(el) : null;
    if (st && (st.display === "none" || st.visibility === "hidden")) return true;
    return false;
  }

  function ownText(el) {
    for (var i = 0; i < el.childNodes.length; i++) {
      var n = el.childNodes[i];
      if (n.nodeType === 3 && n.nodeValue && n.nodeValue.trim()) return true;
    }
    return false;
  }

  // -- repeated rows ----------------------------------------------------
  //
  // A grid built from divs (a router's device list: 59 identical
  // `div.flexRow` siblings, zero <tr>, no role anywhere) reached the
  // walk as transparent containers and the reader as nothing at all:
  // the one thing on the page was invisible to both. Siblings sharing a
  // structural signature ARE that page's rows. Naming them lets the
  // snapshot list them (role `row` under a `list`, so the list cap
  // applies), the reader tabulate them, an action echo say which row it
  // acted in, and `within_text` scope a lookup to one of them.

  var ROW_MIN = 3;

  // tag + classes + the first child tags: what "the same kind of block"
  // means to a template that stamped these out.
  function sigOf(el) {
    var cls = el.classList ? Array.prototype.slice.call(el.classList).sort().join(".") : "";
    var s = el.tagName + "." + cls + ">";
    var kids = el.children;
    var n = Math.min(kids.length, 8);
    for (var i = 0; i < n; i++) s += kids[i].tagName + ",";
    return s;
  }

  // The row elements of `el` when its element children repeat, else
  // null. A majority of the children, or a run long enough to be a
  // list on its own: three matching blocks among twenty mixed ones are
  // layout, not rows.
  function repeatedRows(el) {
    var kids = el.children;
    if (!kids || kids.length < ROW_MIN) return null;
    var counts = {};
    var sigs = [];
    var live = 0;
    for (var i = 0; i < kids.length; i++) {
      var k = kids[i];
      if (SKIP_TAG[k.tagName] || hidden(k)) {
        sigs.push(null);
        continue;
      }
      live++;
      var sg = sigOf(k);
      sigs.push(sg);
      counts[sg] = (counts[sg] || 0) + 1;
    }
    var best = null;
    var bestN = 0;
    for (var key in counts) {
      if (counts[key] > bestN) {
        bestN = counts[key];
        best = key;
      }
    }
    if (bestN < ROW_MIN) return null;
    if (bestN * 2 < live && bestN < 8) return null;
    var rows = [];
    for (var j = 0; j < kids.length; j++) {
      if (sigs[j] === best && textOf(kids[j])) rows.push(kids[j]);
    }
    return rows.length >= ROW_MIN ? rows : null;
  }

  // The visible text pieces of a row in order: its cells, whatever
  // elements they are made of.
  function leafTexts(el, out, depth) {
    if (depth > 12 || out.length >= 32) return out;
    var kids = el.children;
    if (!kids.length || ownText(el)) {
      var t = textOf(el);
      if (t) out.push(t);
      return out;
    }
    for (var i = 0; i < kids.length; i++) {
      if (SKIP_TAG[kids[i].tagName] || hidden(kids[i])) continue;
      leafTexts(kids[i], out, depth + 1);
    }
    return out;
  }

  function rowLabel(el) {
    return leafTexts(el, [], 0).join(" / ");
  }

  // -- the walk -------------------------------------------------------

  function walkTree(rootEl) {
    walks++;
    changed = false;
    walkFocus = document.activeElement;
    walkControls = [];
    shadowRoots = [];
    var out = [];
    byId = new Map();
    rowEls = new WeakSet();
    var clamp = CLAMP[detail] || CLAMP[1];

    function emit(el, role, parent) {
      var name = nameOf(el, role);
      var full = name.length;
      if (full > clamp) name = clip(name, clamp);
      var r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
      var id = idOf(el);
      byId.set(id, el);
      var value = valueOf(el), states = statesOf(el);
      if (LIVE_TAG[el.tagName]) walkControls.push(el, value, states);
      var node = {
        id: id,
        parent: parent,
        role: role,
        name: name,
        value: value,
        states: states,
        x: r ? Math.round(r.left) : 0,
        y: r ? Math.round(r.top) : 0,
        w: r ? Math.round(r.width) : 0,
        h: r ? Math.round(r.height) : 0,
        full: full
      };
      // The resolved link target, for "open this hint in a new tab"
      // (and any consumer that wants the destination without a click).
      // Only anchors carry one; String() flattens SVG's animated href.
      if ((role === "link" || el.tagName === "A" || el.tagName === "a") && el.href) {
        try {
          var u = String(el.href);
          if (u) node.url = u.slice(0, 300);
          var raw = String(el.getAttribute("href") || "");
          var guard = linkGuards.get(el);
          if (!guard || guard.href !== raw) {
            guard = { href: raw, token: nextLinkGuard++ };
            linkGuards.set(el, guard);
          }
          node.guard = String(guard.token);
        } catch (e) {}
      }
      out.push(node);
      return id;
    }

    // Open shadow roots are walked as part of the tree: a custom
    // element's real controls live there, and a walk that stopped at
    // the host would report a page of empty <pl-input> boxes.
    // A synthetic "N more" marker. It stands for children the walk
    // deliberately did NOT describe, so it is not registered in `byId`:
    // there is no element behind it and `web_act` must refuse it rather
    // than act on something arbitrary.
    //
    // Its id is keyed on the PARENT element, not minted per walk, or a
    // re-walk would report the marker as removed-and-added every time
    // and the delta stream would churn on a list that never changed.
    function emitMore(el, parent, label) {
      var id = moreIds.get(el);
      if (!id) {
        id = nextId++;
        moreIds.set(el, id);
      }
      out.push({
        id: id,
        parent: parent,
        role: "more",
        name: label,
        value: "",
        // A STRING, like every other node's: `statesOf` returns
        // `join(",")` and the Zig side declares `states: []const u8`.
        // Emitting 0 here made the whole snapshot payload fail to parse,
        // so the frame was dropped and the client waited forever — a
        // hang that only appeared once a list crossed the cap.
        states: "",
        x: 0,
        y: 0,
        w: 0,
        h: 0,
        full: 0
      });
    }

    function descend(el, parent, depth, role) {
      if (out.length >= MAX_NODES || depth > 64) return;
      var root = el.shadowRoot;
      if (root && root.children) {
        shadowRoots.push(root);
        watch(root);
        for (var s = 0; s < root.children.length; s++) {
          visit(root.children[s], parent, depth + 1);
          if (out.length >= MAX_NODES) return;
        }
      }
      // Collapse a LONG LIST to its first `LIST_CAP` rows plus a
      // marker. Gated on the container's role rather than applied to
      // every element: a page body legitimately has many children and
      // truncating it would hide the page, whereas a 500-row table
      // describes its shape in the first 50 and costs tokens for the
      // other 450. `role` is the emitted role of `el`; a transparent
      // container arrives here as "generic" and is never collapsed.
      var kids = el.children;
      var stop = kids.length;
      var omitted = 0;
      if (stop > LIST_CAP && (LIST_TAGS[el.tagName] || LIST_ROLES[role])) {
        omitted = stop - LIST_CAP;
        stop = LIST_CAP;
      }
      for (var i = 0; i < stop; i++) {
        visit(kids[i], parent, depth + 1);
        if (out.length >= MAX_NODES) return;
      }
      if (omitted) emitMore(el, parent, "\u2026 and " + omitted + " more");
    }

    function visit(el, parent, depth) {
      if (SKIP_TAG[el.tagName]) return;
      if (hidden(el)) return;
      var role = roleOf(el);
      if (role === "generic" && rowEls.has(el)) {
        role = "row";
      } else if (role === "generic" && ownText(el)) {
        role = "text";
      } else if (role === "generic") {
        var rows = repeatedRows(el);
        if (rows) {
          for (var ri = 0; ri < rows.length; ri++) rowEls.add(rows[ri]);
          role = "list";
        }
      }
      if (!role || role === "generic") {
        // Transparent container: its children attach to the nearest
        // emitted ancestor, which is what keeps the tree compact.
        descend(el, parent, depth, "generic");
        return;
      }
      var id = emit(el, role, parent);
      descend(el, id, depth, role);
    }

    var rootId = emit(rootEl, "document", 0);
    descend(rootEl, rootId, 0, "document");
    // The GLOBAL cap used to stop the walk with no trace, so a client
    // could not tell a page that ends here from one truncated here —
    // and "the element is not in the tree" reads as "it is not on the
    // page". The count is unknown by construction (we stopped looking),
    // so say that rather than invent one.
    if (out.length >= MAX_NODES)
      emitMore(rootEl, rootId, "\u2026 and more: the walk stopped at " + MAX_NODES + " nodes");
    return out;
  }

  function snapshot(req) {
    if (req && delayed("snapshot", req, function () { snapshot(req); })) return;
    send({
      op: "tree",
      req: req,
      doc: DOC,
      url: String(location.href),
      nodes: walkTree(document.documentElement || document.body),
      walk: walks
    });
  }

  // Elements whose value and states script can set without a mutation or an event.
  var LIVE_TAG = { INPUT: 1, TEXTAREA: 1, SELECT: 1, OPTION: 1 };

  function controlsChanged() {
    for (var i = 0; i < walkControls.length; i += 3) {
      var el = walkControls[i];
      if (valueOf(el) !== walkControls[i + 1] || statesOf(el) !== walkControls[i + 2]) return true;
    }
    return false;
  }

  // The tree a query is answered from. `have` is the number of the last walk
  // the helper folded; it is asked to use that one when nothing can have
  // changed since, and gets a walk otherwise.
  function current(req, have) {
    if (!observer || changed || have !== walks || document.activeElement !== walkFocus || controlsChanged())
      return snapshot(req);
    send({ op: "current", req: req });
  }

  // What may show or hide a part of the page while its DOM stays as it is:
  // a popover, a stylesheet that arrives, a transition that ends, :hover.
  ["click", "keydown", "input", "change", "mouseover", "toggle", "load", "resize", "transitionend", "animationend"].forEach(function (type) {
    window.addEventListener(type, function () { changed = true; }, { capture: true, passive: true });
  });

  // -- mutation batching ----------------------------------------------

  function schedule() {
    changed = true;
    if (quiesce) clearTimeout(quiesce);
    quiesce = setTimeout(function () {
      quiesce = null;
      snapshot(0);
    }, QUIESCE_MS);
  }

  function observe(on) {
    if (!on) {
      if (observer) observer.disconnect();
      observer = null;
      return;
    }
    if (observer) return;
    observer = new MutationObserver(schedule);
    changed = true;
    watch(document.documentElement || document.body);
    shadowRoots.forEach(watch);
  }

  // A shadow root is a tree of its own: an observer of the document hears nothing from it.
  function watch(root) {
    if (observer) observer.observe(root, { subtree: true, childList: true, characterData: true, attributes: true });
  }

  // -- actions --------------------------------------------------------

  function elFor(eid) {
    return byId.get(eid) || null;
  }

  // Whether a pointer at el's centre (the point every act clicks) lands
  // on el or something inside it, open shadow roots included.
  function hitAtCentre(el) {
    var r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    var x = r.left + r.width / 2;
    var y = r.top + r.height / 2;
    if (x < 0 || y < 0 || x >= innerWidth || y >= innerHeight) return false;
    var hit = document.elementFromPoint(x, y);
    while (hit && hit.shadowRoot) {
      var inner = hit.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === hit) break;
      hit = inner;
    }
    for (var n = hit; n; n = parentOf(n)) {
      if (n === el) return true;
    }
    return false;
  }

  // Make el hittable at its centre while moving the page as little as
  // possible. An element already hit there is left alone: centring a
  // cell of a sticky table column scrolled the table to its far end,
  // which reads as a bug in the page. "nearest" can leave el under a
  // sticky header or footer; only then is it centred.
  function reveal(el) {
    try {
      if (hitAtCentre(el)) return;
      el.scrollIntoView({ block: "nearest", inline: "nearest" });
      if (hitAtCentre(el)) return;
      el.scrollIntoView({ block: "center", inline: "center" });
    } catch (e) {}
  }

  // A click is queued input and answered when it was sent, so the script of
  // the action after it can run first; the press then takes the focus from
  // the field that action went to. `pressesDue` counts the clicks the helper
  // was told a place for and the page has not seen.
  var pressesDue = 0;
  var watchesPresses = false;

  function expectPress() {
    pressesDue++;
    if (watchesPresses) return;
    watchesPresses = true;
    window.addEventListener(
      "mouseup",
      function (e) {
        if (e.isTrusted && pressesDue > 0) pressesDue--;
      },
      true
    );
  }

  // The engine throws away the clicks of a document that has painted nothing
  // yet, and tells nobody. One that never paints is waited for once.
  var paintDue = true;
  function hasPainted() {
    try {
      return applyFn(entriesByName, perf, ["first-paint"]).length !== 0;
    } catch (e) {
      return true;
    }
  }
  function whenPainted(then) {
    var until = clockNow() + 1000;
    function look() {
      if (paintDue && !hasPainted() && clockNow() < until) return later(look, 10);
      paintDue = false;
      then();
    }
    look();
  }

  // Bounded: a press can end where this window does not see it (a frame).
  function afterPress(then) {
    var until = Date.now() + 1500;
    function look() {
      if (pressesDue === 0) return then();
      if (Date.now() < until) return setTimeout(look, 10);
      pressesDue = 0;
      then();
    }
    look();
  }

  function rectReply(req, el, click) {
    if (!el) return send({ op: "rect", req: req, ok: 0 });
    reveal(el);
    var r = el.getBoundingClientRect();
    if (click && r.width > 0 && r.height > 0) expectPress();
    send({
      op: "rect",
      req: req,
      ok: r.width > 0 && r.height > 0 ? 1 : 0,
      x: Math.round(r.left + r.width / 2),
      y: Math.round(r.top + r.height / 2),
      w: Math.round(r.width),
      h: Math.round(r.height)
    });
  }

  var TYPEABLE = {
    text: 1,
    search: 1,
    url: 1,
    tel: 1,
    email: 1,
    password: 1,
    number: 1,
    "": 1
  };

  function typeable(el) {
    if (el.tagName === "TEXTAREA") return true;
    if (el.isContentEditable) return true;
    if (el.tagName !== "INPUT") return false;
    var t = (el.getAttribute("type") || "text").toLowerCase();
    return !!TYPEABLE[t];
  }

  // -- dropdowns (native <select> AND ARIA/custom listboxes) ----------
  //
  // Carries over what browser_choose did: a native select is picked by
  // option TEXT or value, and a custom dropdown is opened with a
  // trusted click (synthesized helper-side from the rect this file
  // reports), its appearing [role=option] items polled for through open
  // shadow roots, and the match clicked -- also trusted.

  function collectDeep(root, sel, out) {
    if (!root || !root.querySelectorAll) return;
    var list = root.querySelectorAll(sel);
    for (var i = 0; i < list.length; i++) out.push(list[i]);
    var all = root.querySelectorAll("*");
    for (var j = 0; j < all.length && out.length < 500; j++) {
      if (all[j].shadowRoot) collectDeep(all[j].shadowRoot, sel, out);
    }
  }

  function deepAll(sel) {
    var out = [];
    collectDeep(document, sel, out);
    return out;
  }

  // Compact review shares the snapshot's name/role/visibility semantics, but
  // does not consume its delta base. References below are report-local, NOT
  // web_act ids. Values, hrefs, cookies and storage are never collected.
  function review(options) {
    var opt = options ? parseJson(options) : {};
    var selector = opt.selector || "";
    if (selector) document.querySelector(selector); // reject invalid CSS early
    var nodes = [], refs = new Map(), landmarks = [], controls = [], issues = [];
    var visited = 0, truncated = false, scopeFound = !selector, mains = [];
    var focus = document.activeElement;
    while (focus && focus.shadowRoot && focus.shadowRoot.activeElement) focus = focus.shadowRoot.activeElement;
    var attrs = ["aria-label", "aria-labelledby", "aria-expanded", "aria-controls", "aria-haspopup"];
    function attributes(el) {
      var out = {};
      attrs.forEach(function (a) { if (el.hasAttribute(a)) out[a] = el.getAttribute(a).slice(0, 160); });
      return out;
    }
    function focusable(el) {
      return !el.disabled && (el.tabIndex >= 0 || el.matches("button,input:not([type=hidden]),select,textarea,a[href],[tabindex],[contenteditable=true]"));
    }
    function ref(el) {
      if (refs.has(el)) return refs.get(el);
      if (nodes.length >= 120) { truncated = true; return null; }
      var id = nodes.length + 1, role = roleOf(el);
      var item = { ref: id, tag: el.tagName.toLowerCase(), role: role, name: nameOf(el, role).slice(0, 160) };
      if (el.id) item.dom_id = el.id.slice(0, 160);
      item.attributes = attributes(el);
      item.focusable = focusable(el);
      nodes.push(item); refs.set(el, id); return id;
    }
    function issue(kind, el, related, extra) {
      if (issues.length >= 50) { truncated = true; return; }
      var id = ref(el);
      if (!id) return;
      var item = { kind: kind, element: id };
      if (related) item.related = ref(related);
      if (extra) item.detail = extra;
      issues.push(item);
    }
    var focusRef = focus ? ref(focus) : null;
    function walk(el, inScope, main, disclosure, depth) {
      if (++visited > 5000 || depth > 80) { truncated = true; return; }
      if (SKIP_TAG[el.tagName] || hidden(el)) return;
      inScope = inScope || !!(selector && el.matches(selector));
      if (inScope) scopeFound = true;
      var role = roleOf(el), isMain = role === "main";
      var hasDisclosure = el.hasAttribute("aria-expanded") || el.hasAttribute("aria-controls");
      if (inScope) {
        if (/^(main|navigation|banner|contentinfo|complementary|search)$/.test(role) ||
            (/^(region|form)$/.test(role) && nameOf(el, role))) {
          var lr = ref(el); if (lr) landmarks.push(lr);
        }
        if (isMain) {
          mains.push(el);
          if (main) issue("nested_main", el, main);
        }
        var canFocus = focusable(el);
        if (canFocus || hasDisclosure) {
          var cr = ref(el); if (cr) controls.push(cr);
        }
        if (canFocus && disclosure) {
          var missing = ["aria-expanded", "aria-controls"].filter(function (a) {
            return disclosure.hasAttribute(a) && !el.hasAttribute(a);
          });
          if (missing.length) issue("disclosure_on_wrapper", el, disclosure, missing.join(", ") + " absent on focusable control");
        }
        if (el.clientWidth > 0 && el.scrollWidth > el.clientWidth + 1)
          issue("horizontal_overflow", el, null, "scrollWidth=" + el.scrollWidth + ", clientWidth=" + el.clientWidth);
      }
      var nextMain = isMain ? el : main, nextDisclosure = hasDisclosure ? el : disclosure;
      if (el.shadowRoot) children(el.shadowRoot, inScope, nextMain, nextDisclosure, depth + 1);
      children(el, inScope, nextMain, nextDisclosure, depth + 1);
    }
    function children(root, scoped, main, disclosure, depth) {
      for (var i = 0; i < root.children.length && visited <= 5000; i++) walk(root.children[i], scoped, main, disclosure, depth);
    }
    if (!opt.identity_only && document.documentElement) walk(document.documentElement, !selector, null, null, 0);
    if (mains.length > 1) issue("multiple_main", mains[0], mains[1], mains.length + " main landmarks in scope");
    var url = new URL(location.href); url.username = ""; url.password = ""; url.search = ""; url.hash = "";
    var since = opt.errors_document && opt.errors_document !== reviewDocument ? 0 : Math.max(0, Number(opt.errors_since) || 0);
    var out = {
      version: 1, document_id: reviewDocument, url: (/^(https?|file|about):$/.test(url.protocol) ? url.href : url.protocol).slice(0, 2048),
      condition_met: (!opt.ready_selector || !!document.querySelector(opt.ready_selector)) &&
        (!opt.url_contains || location.href.indexOf(opt.url_contains) >= 0),
      viewport: { width: innerWidth, height: innerHeight },
      scope_found: scopeFound, elements: nodes, focus: focusRef,
      landmarks: landmarks, controls: controls, issues: issues,
      document_overflow: Math.max(0, (document.documentElement ? document.documentElement.scrollWidth : 0) - innerWidth),
      truncated: truncated, visited: visited,
      page_errors: reviewErrorsSince(since),
      error_cursor: reviewErrorId,
      errors_dropped: Math.max(0, reviewErrorId - Math.min(reviewErrorId, REVIEW_KEEP) - since),
      coverage: "main document and open shadow roots; accname-lite (same as snapshots), not a full accessibility audit; URL query/userinfo/fragment omitted"
    };
    return out;
  }

  // -- page reading (sem_query kind "page", capability page-read) -------
  //
  // web_read's scoped text, subtree markup, link list and script/iframe
  // list, read straight off the live DOM. Like everything in this file it
  // installs nothing a page can reach and consumes no snapshot base. The
  // three lists below are pageread.zig's vocabularies; a test there holds
  // them to these spellings.

  var PAGE_WHAT = ["text", "html", "links", "resources"];
  var LINK_AREAS = ["nav", "header", "main", "footer", "aside", "other"];
  var PAGE_ERRORS = ["invalid_selector", "no_match", "failed"];
  var PAGE_TEXT_MAX = 2000000;
  var PAGE_LINKS_MAX = 5000;
  var PAGE_SCRIPTS_MAX = 1000;
  var PAGE_FRAMES_MAX = 500;
  var PAGE_SCOPE_MAX = 20000;
  // Set only while a chrome-less page read renders: markdownNode then
  // drops navigation, banner, footer and aside landmarks, except the
  // element the caller selected itself.
  var dropChrome = false;
  var chromeExempt = null;

  var AREA_ROLE = { navigation: "nav", banner: "header", contentinfo: "footer", complementary: "aside", main: "main" };
  var SECTIONING = { ARTICLE: 1, ASIDE: 1, MAIN: 1, NAV: 1, SECTION: 1 };

  // The parent element, crossing out of an open shadow root to its host.
  function parentOf(n) {
    var p = n.parentNode;
    if (p && p.nodeType === 11 && p.host) return p.host;
    return n.parentElement;
  }

  // <header>/<footer> are page landmarks only outside sectioning content.
  function inSection(el) {
    for (var p = parentOf(el); p; p = parentOf(p)) {
      if (SECTIONING[p.tagName]) return true;
    }
    return false;
  }

  // The area an element IS (not the one it sits in), or null.
  function landmarkOf(el) {
    var r = el.getAttribute && el.getAttribute("role");
    if (r) {
      var a = AREA_ROLE[r.toLowerCase().split(/\s+/)[0]];
      if (a) return a;
    }
    var t = el.tagName;
    if (t === "NAV") return "nav";
    if (t === "ASIDE") return "aside";
    if (t === "MAIN") return "main";
    if (t === "HEADER") return inSection(el) ? null : "header";
    if (t === "FOOTER") return inSection(el) ? null : "footer";
    return null;
  }

  function areaOf(el) {
    for (var n = el; n; n = parentOf(n)) {
      var a = landmarkOf(n);
      if (a) return a;
    }
    return "other";
  }

  function isChrome(el) {
    var a = landmarkOf(el);
    return a !== null && a !== "main";
  }

  // Every element matching `sel` under `root`, through open shadow roots,
  // `root` itself included, at most `cap`.
  function collectAll(root, sel, out, cap) {
    if (root.matches && root.matches(sel) && out.length < cap) out.push(root);
    var stack = [root];
    while (stack.length && out.length < cap) {
      var r = stack.pop();
      if (!r.querySelectorAll) continue;
      var list = r.querySelectorAll(sel);
      for (var i = 0; i < list.length && out.length < cap; i++) out.push(list[i]);
      var all = r.querySelectorAll("*");
      for (var j = 0; j < all.length; j++) {
        if (all[j].shadowRoot) stack.push(all[j].shadowRoot);
      }
    }
    return out;
  }

  // The outermost elements `sel` matches: a match inside another is
  // already part of it.
  function pageScope(sel) {
    var found = collectAll(document, sel, [], PAGE_SCOPE_MAX);
    var kept = new Set();
    var out = [];
    for (var i = 0; i < found.length; i++) {
      var inside = false;
      for (var p = parentOf(found[i]); p && !inside; p = parentOf(p)) inside = kept.has(p);
      if (inside) continue;
      kept.add(found[i]);
      out.push(found[i]);
    }
    return out;
  }

  // Elements matching `sel` across the scope (the document without one),
  // each once.
  function inScope(scope, sel, cap) {
    var roots = scope || [document];
    var out = [];
    for (var i = 0; i < roots.length && out.length < cap; i++) collectAll(roots[i], sel, out, cap);
    return Array.from(new Set(out));
  }

  // Query keys that only tell a site (or its ad and mail tools) where a
  // click came from: exact names, then prefixes. Nothing that changes
  // what the URL addresses is on this list, so stripping is lossless.
  var TRACKING_KEYS = {
    fbclid: 1,
    gclid: 1,
    gclsrc: 1,
    dclid: 1,
    gbraid: 1,
    wbraid: 1,
    msclkid: 1,
    yclid: 1,
    twclid: 1,
    ttclid: 1,
    igshid: 1,
    mc_cid: 1,
    mc_eid: 1,
    _hsenc: 1,
    _hsmi: 1,
    mkt_tok: 1,
    ref_src: 1,
    srsltid: 1,
    _ga: 1,
    _gl: 1,
    pk_campaign: 1,
    pk_kwd: 1,
    pk_keyword: 1,
    pk_source: 1,
    pk_medium: 1,
    pk_content: 1,
    pk_cid: 1
  };
  var TRACKING_PREFIXES = ["utm_", "oly_", "vero_", "mtm_", "hsa_"];

  function isTrackingKey(key) {
    var k = key.toLowerCase();
    if (TRACKING_KEYS[k]) return true;
    for (var i = 0; i < TRACKING_PREFIXES.length; i++) if (k.indexOf(TRACKING_PREFIXES[i]) === 0) return true;
    return false;
  }

  // `url` without its tracking query parameters. The rest of the query is
  // kept byte for byte (not re-encoded), and a URL with none is returned
  // as it came.
  function cleanUrl(url) {
    var q = url.indexOf("?");
    if (q < 0) return url;
    var h = url.indexOf("#", q);
    var query = h < 0 ? url.slice(q + 1) : url.slice(q + 1, h);
    var frag = h < 0 ? "" : url.slice(h);
    var parts = query.split("&");
    var kept = [];
    for (var i = 0; i < parts.length; i++) {
      var key = parts[i].split("=")[0];
      try {
        key = decodeURIComponent(key.replace(/\+/g, " "));
      } catch (e) {}
      if (!isTrackingKey(key)) kept.push(parts[i]);
    }
    if (kept.length === parts.length) return url;
    return url.slice(0, q) + (kept.length ? "?" + kept.join("&") : "") + frag;
  }

  function absUrl(el, attr) {
    var v = el[attr];
    if (typeof v === "string") return v;
    var raw = el.getAttribute(attr) || el.getAttribute("xlink:" + attr) || "";
    try {
      return new URL(raw, document.baseURI).href;
    } catch (e) {
      return raw;
    }
  }

  function visibleBox(el) {
    try {
      return el.getClientRects().length > 0;
    } catch (e) {
      return false;
    }
  }

  function linkText(el) {
    var name = nameOf(el, "link");
    if (!name) {
      var img = el.querySelector && el.querySelector("img[alt]");
      if (img) name = (img.getAttribute("alt") || "").trim();
    }
    return name.slice(0, 300);
  }

  function pageText(res, scope, chrome) {
    var out = [];
    var entities = [];
    dropChrome = !chrome;
    try {
      if (scope) {
        for (var i = 0; i < scope.length; i++) {
          chromeExempt = scope[i];
          markdownNode(scope[i], 0, out, entities);
        }
      } else {
        var title = (document.title || "").trim();
        if (title) out.push("# " + title);
        var region = chrome ? document.body || document.documentElement : mainRegion();
        chromeExempt = region;
        if (region) markdownNode(region, 0, out, entities);
      }
    } finally {
      dropChrome = false;
      chromeExempt = null;
    }
    var md = distinctBlocks(out).join("\n\n") + "\n";
    res.total_chars = md.length;
    res.truncated = md.length > PAGE_TEXT_MAX;
    res.text = res.truncated ? md.slice(0, PAGE_TEXT_MAX) : md;
  }

  function pageHtml(res, scope) {
    var s;
    if (scope) {
      var parts = [];
      for (var i = 0; i < scope.length; i++) parts.push(scope[i].outerHTML || "");
      s = parts.join("\n");
    } else {
      var dt = document.doctype ? "<!DOCTYPE " + document.doctype.name + ">\n" : "";
      s = dt + (document.documentElement ? document.documentElement.outerHTML : "");
    }
    res.total_chars = s.length;
    res.truncated = s.length > PAGE_TEXT_MAX;
    res.text = res.truncated ? s.slice(0, PAGE_TEXT_MAX) : s;
  }

  function pageLinks(res, scope) {
    var els = inScope(scope, "a[href],area[href]", PAGE_SCOPE_MAX);
    var links = [];
    for (var i = 0; i < els.length && links.length < PAGE_LINKS_MAX; i++) {
      var el = els[i];
      if (SKIP_TAG[el.tagName]) continue;
      links.push({ text: linkText(el), href: cleanUrl(absUrl(el, "href")).slice(0, 2000), area: areaOf(el), visible: visibleBox(el) });
    }
    res.links = links;
    res.links_total = els.length;
    res.truncated = els.length > links.length || els.length >= PAGE_SCOPE_MAX;
  }

  function pageResources(res, scope) {
    var scripts = inScope(scope, "script", PAGE_SCOPE_MAX);
    var frames = inScope(scope, "iframe,frame", PAGE_SCOPE_MAX);
    res.scripts = [];
    for (var i = 0; i < scripts.length && res.scripts.length < PAGE_SCRIPTS_MAX; i++) {
      var s = scripts[i];
      var external = s.hasAttribute("src");
      res.scripts.push({
        src: external ? absUrl(s, "src").slice(0, 2000) : null,
        inline: !external,
        size: external ? null : (s.textContent || "").length,
        type: (s.getAttribute("type") || "").slice(0, 100),
        async: s.hasAttribute("async"),
        defer: s.hasAttribute("defer")
      });
    }
    res.iframes = [];
    for (var j = 0; j < frames.length && res.iframes.length < PAGE_FRAMES_MAX; j++) {
      var f = frames[j];
      res.iframes.push({
        src: (f.hasAttribute("src") ? absUrl(f, "src") : "").slice(0, 2000),
        name: (f.getAttribute("name") || "").slice(0, 200),
        title: (f.getAttribute("title") || "").slice(0, 200),
        visible: visibleBox(f)
      });
    }
    res.scripts_total = scripts.length;
    res.iframes_total = frames.length;
    res.truncated = scripts.length > res.scripts.length || frames.length > res.iframes.length;
  }

  function pageRead(options) {
    var opt = options ? parseJson(options) : {};
    if (PAGE_WHAT.indexOf(opt.what) < 0) return { error: "unknown page read", code: "failed" };
    var scope = null;
    var sel = typeof opt.selector === "string" ? opt.selector : "";
    if (sel) {
      try {
        document.querySelector(sel);
      } catch (e) {
        return { error: "'" + sel.slice(0, 200) + "' is not a valid CSS selector", code: "invalid_selector" };
      }
      scope = pageScope(sel);
      if (!scope.length) return { error: "the selector '" + sel.slice(0, 200) + "' matched no element", code: "no_match" };
    }
    var res = { what: opt.what, url: String(location.href), selector_matches: scope ? scope.length : 0 };
    if (opt.what === "text") pageText(res, scope, !!opt.chrome);
    else if (opt.what === "html") pageHtml(res, scope);
    else if (opt.what === "links") pageLinks(res, scope);
    else pageResources(res, scope);
    return { result: res };
  }

  function norm(s) {
    return String(s == null ? "" : s).replace(/\s+/g, " ").trim().toLowerCase();
  }

  // Exact (case-insensitive) wins over prefix, prefix over substring:
  // "Belgium" must not be beaten by "Belgium (BE) - shipping".
  function bestMatch(items, want, textOf2) {
    var w = norm(want);
    if (!w) return null;
    var pref = null;
    var sub = null;
    for (var i = 0; i < items.length; i++) {
      var t = norm(textOf2(items[i]));
      if (!t) continue;
      if (t === w) return items[i];
      if (!pref && t.indexOf(w) === 0) pref = items[i];
      if (!sub && t.indexOf(w) >= 0) sub = items[i];
    }
    return pref || sub;
  }

  function optionTexts(items, cap) {
    var out = [];
    for (var i = 0; i < items.length && out.length < cap; i++) {
      var t = textOf(items[i]) || items[i].getAttribute("aria-label") || "";
      if (t) out.push(t.slice(0, 60));
    }
    return out;
  }

  function nativeSelect(el) {
    if (el.tagName === "SELECT") return el;
    if (el.shadowRoot && el.shadowRoot.querySelector) return el.shadowRoot.querySelector("select");
    return null;
  }

  function chooseNative(req, sel, arg) {
    var opts = [];
    for (var i = 0; i < sel.options.length; i++) opts.push(sel.options[i]);
    var hit =
      bestMatch(opts, arg, function (o) {
        return o.textContent;
      }) ||
      bestMatch(opts, arg, function (o) {
        return o.value;
      });
    if (!hit) {
      return send({
        op: "setvalue",
        req: req,
        ok: 0,
        typeable: 0,
        msg: 'no option matches "' + arg + '"; visible options: ' + optionTexts(opts, 12).join(" | ")
      });
    }
    try {
      sel.focus();
      sel.selectedIndex = hit.index;
      sel.dispatchEvent(new Event("input", { bubbles: true }));
      sel.dispatchEvent(new Event("change", { bubbles: true }));
    } catch (e) {
      return send({ op: "setvalue", req: req, ok: 0, typeable: 0, msg: String(e) });
    }
    send({
      op: "setvalue",
      req: req,
      ok: 1,
      typeable: 0,
      msg:
        'selected "' +
        String(hit.textContent).replace(/\s+/g, " ").trim() +
        '" (value "' +
        hit.value +
        '") in a native <select>'
    });
  }

  // A control that opens a popup list rather than holding a value.
  function listish(el) {
    var r = norm(aria(el, "role"));
    if (r === "combobox" || r === "listbox" || r === "menu" || r === "select") return true;
    if (aria(el, "aria-haspopup")) return true;
    if (el.getAttribute && el.hasAttribute("aria-expanded")) return true;
    if (aria(el, "aria-controls") || aria(el, "aria-owns")) return true;
    return false;
  }

  var OPTION_SEL = "[role=option],[role=menuitem],[role=menuitemradio],option,li[role]";

  function visibleOptions() {
    var all = deepAll(OPTION_SEL);
    var out = [];
    for (var i = 0; i < all.length; i++) {
      var el = all[i];
      if (hidden(el)) continue;
      var r = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
      if (!r || r.width <= 0 || r.height <= 0) continue;
      out.push(el);
    }
    return out;
  }

  function optionText(el) {
    return el.getAttribute("aria-label") || textOf(el) || el.getAttribute("data-value") || el.value || "";
  }

  // Poll for the options to appear: a custom dropdown animates open,
  // so the first look after the click routinely sees nothing.
  function pickOption(req, arg, budget) {
    var deadline = Date.now() + (budget || 4000);
    function attempt() {
      var opts = visibleOptions();
      var hit = bestMatch(opts, arg, optionText);
      if (hit) {
        reveal(hit);
        var r = hit.getBoundingClientRect();
        return send({
          op: "optrect",
          req: req,
          ok: 1,
          x: Math.round(r.left + r.width / 2),
          y: Math.round(r.top + r.height / 2),
          w: Math.round(r.width),
          h: Math.round(r.height),
          text: String(optionText(hit)).replace(/\s+/g, " ").trim().slice(0, 120)
        });
      }
      if (Date.now() < deadline) return setTimeout(attempt, 100);
      send({
        op: "optrect",
        req: req,
        ok: 0,
        x: 0,
        y: 0,
        text: "",
        seen: optionTexts(visibleOptions(), 12).join(" | ")
      });
    }
    attempt();
  }

  // What the control reads as after a pick, for the act result.
  function controlState(req, eid) {
    var el = elFor(eid);
    if (!el) return send({ op: "ack", req: req, ok: 1, msg: "" });
    var v = valueOf(el);
    if (!v) {
      var owned = aria(el, "aria-activedescendant");
      if (owned) {
        var t = document.getElementById(owned);
        if (t) v = textOf(t);
      }
    }
    if (!v) v = textOf(el).slice(0, 120);
    send({ op: "ack", req: req, ok: 1, msg: String(v).slice(0, 200) });
  }

  function setValue(req, eid, arg) {
    var el = elFor(eid);
    if (!el) return send({ op: "setvalue", req: req, ok: 0, typeable: 0, msg: "unknown id" });
    reveal(el);
    // A native select -- including one inside a custom element's open
    // shadow root -- is picked by option text or value.
    var sel = nativeSelect(el);
    if (sel) return chooseNative(req, sel, arg);
    if (!typeable(el) && listish(el)) {
      var r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) {
        return send({ op: "setvalue", req: req, ok: 0, typeable: 0, msg: "dropdown has no box to click" });
      }
      // The helper clicks HERE (trusted), then asks for the option.
      return send({
        op: "setvalue",
        req: req,
        ok: 1,
        typeable: 0,
        custom: 1,
        x: Math.round(r.left + r.width / 2),
        y: Math.round(r.top + r.height / 2),
        w: Math.round(r.width),
        h: Math.round(r.height),
        msg: "custom dropdown"
      });
    }
    if (typeable(el)) {
      // The helper types the characters as real key events; all this
      // side does is focus and select what is there to be replaced.
      el.focus();
      if (el.select) el.select();
      else if (el.setSelectionRange) el.setSelectionRange(0, (el.value || "").length);
      return send({ op: "setvalue", req: req, ok: 1, typeable: 1, msg: "" });
    }
    // Non-typeable control (select, range, color, ...): the only way in
    // is a scripted assignment, which the reply flags to the client.
    try {
      el.focus();
      el.value = arg;
      el.dispatchEvent(new Event("input", { bubbles: true }));
      el.dispatchEvent(new Event("change", { bubbles: true }));
    } catch (e) {
      return send({ op: "setvalue", req: req, ok: 0, typeable: 0, msg: String(e) });
    }
    send({ op: "setvalue", req: req, ok: 1, typeable: 0, msg: "" });
  }

  // Where the typed text may have gone when it is not in `el`; "" while
  // `el` has the focus.
  function focusElsewhere(el) {
    var at = el.getRootNode().activeElement;
    if (at === el || (at && (el.contains(at) || (at.isContentEditable && at.contains(el))))) return "";
    if (!at || at === document.body) return "nothing holds the focus now, so what was typed may be lost";
    var role = roleOf(at) || at.tagName.toLowerCase();
    return "the focus is on " + role + ' "' + String(nameOf(at, role) || "").slice(0, 60) + '" now, so what was typed may have gone there';
  }

  // The helper queues the keystrokes as trusted input and sends this
  // command right after; the two race, and this script can run BEFORE
  // the keys land. `want` is what was typed: the read
  // waits, bounded, until it shows up in the value, then reports. Each
  // character is a whole key press (down/char/up, plus Shift), so the
  // budget grows with the text and every change to the value restarts
  // the quiet window: under load the first keys land late, not never.
  function commitValue(req, eid, want) {
    var el = elFor(eid);
    if (!el) return send({ op: "ack", req: req, ok: 0, msg: "unknown id" });
    var quiet = 1500 + 60 * (want ? want.length : 0);
    var hard = Date.now() + Math.min(10000, 3 * quiet);
    var deadline = Date.now() + quiet;
    var last = null;
    function attempt() {
      // Report the value that LANDED, read after typing. A framework
      // that re-created the control mid-typing leaves `el` detached
      // reading "" while the keystrokes went to its successor - the
      // focused element is then the honest thing to read, and the
      // replacement itself is worth reporting (it is how
      // input-recreation bugs surface).
      var read = el;
      var note = "";
      if (!el.isConnected) {
        var live = document.activeElement;
        if (live && live.value !== undefined) {
          read = live;
          note = "the control was replaced while typing; this is its successor's value";
        } else {
          note = "the control was replaced while typing and nothing holds focus";
        }
      }
      var value = String(read.value === undefined ? (read.isContentEditable ? read.textContent : "") : read.value);
      if (value !== last) {
        last = value;
        deadline = Math.min(hard, Date.now() + quiet);
      }
      if (want && value.indexOf(want) < 0 && Date.now() < deadline) return setTimeout(attempt, 40);
      if (!note && want && value.indexOf(want) < 0) note = focusElsewhere(el);
      try {
        read.dispatchEvent(new Event("change", { bubbles: true }));
      } catch (e) {}
      send({ op: "ack", req: req, ok: 1, msg: value, note: note });
    }
    attempt();
  }

  function act(req, eid, action) {
    var el = elFor(eid);
    if (!el) return send({ op: "ack", req: req, ok: 0, msg: "unknown id" });
    var msg = action;
    try {
      if (action === "focus") {
        el.focus();
        msg = document.activeElement === el ? "focused" : "focus() ran, but the element did not take focus";
      } else if (action === "scroll") {
        // Say whether anything MOVED: "scroll" alone cannot distinguish
        // an element already in view from one brought into it.
        var before = el.getBoundingClientRect();
        reveal(el);
        var after = el.getBoundingClientRect();
        var moved = Math.round(Math.abs(after.top - before.top) + Math.abs(after.left - before.left));
        msg = moved > 0 ? "scrolled into view (moved " + moved + "px)" : "already in view (nothing moved)";
      }
    } catch (e) {
      return send({ op: "ack", req: req, ok: 0, msg: String(e) });
    }
    send({ op: "ack", req: req, ok: 1, msg: msg });
  }

  function expand(req, eid, off, len) {
    var el = elFor(eid);
    var whole = el ? textOf(el) : "";
    send({
      op: "text",
      req: req,
      off: off,
      total: whole.length,
      text: whole.slice(off, wholeEnd(whole, off, off + len))
    });
  }

  // -- reader-mode extraction ------------------------------------------
  //
  // Readability-lite: score block candidates by their own text length
  // minus link text (nav blocks are mostly links), prefer an explicit
  // <article>/<main>, then convert that subtree to markdown HERE --
  // the helper would otherwise need the live DOM and its CSS to know
  // what is visible at all.

  function densityScore(el) {
    var text = textOf(el).length;
    if (text < 100) return 0;
    var link = 0;
    var links = el.querySelectorAll("a");
    for (var i = 0; i < links.length; i++) link += textOf(links[i]).length;
    return text - link * 2;
  }

  function mainRegion() {
    // A flat selector also finds descendants of inactive SPA panels. Prune
    // those subtrees before selecting a landmark or scoring its text.
    var walk = document.createTreeWalker(document.documentElement, NodeFilter.SHOW_ELEMENT, {
      acceptNode: function (el) {
        return hidden(el) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
      },
    });
    var candidates = [];
    for (var el = walk.nextNode(); el; el = walk.nextNode()) {
      if (el.matches("article, main, [role=main]") && textOf(el).length > 40) return el;
      if (el.matches("div, section, article, main, td")) candidates.push(el);
    }
    var best = null;
    var bestScore = 0;
    for (var i = 0; i < candidates.length; i++) {
      var s = densityScore(candidates[i]);
      if (s > bestScore) {
        bestScore = s;
        best = candidates[i];
      }
    }
    return best || document.body;
  }

  function readerEntity(el, kind, entities) {
    if (entities.length >= MAX_NODES) return;
    var entity = {
      eid: idOf(el),
      kind: kind,
      text: textOf(el).slice(0, 300),
      url: ""
    };
    if (kind === "link") {
      try {
        entity.url = String(el.href || el.getAttribute("href") || "").slice(0, 1000);
      } catch (e) {}
    }
    entities.push(entity);
  }

  // -- reader units ----------------------------------------------------
  //
  // A reader UNIT is one line of output: a paragraph, a list item (a
  // card), a layout-table row. Inside one, a second link to the same
  // target that says nothing new (a card's "read more", the invisible
  // overlay link spanning it) is dropped, and a card whose title is not
  // itself a link gets the card's one target as the title's link.
  var unit = null;

  function newUnit() {
    return { hrefs: {}, suppress: "", noImages: false, skip: null };
  }

  function withUnit(fn) {
    var saved = unit;
    unit = newUnit();
    try {
      return fn();
    } finally {
      unit = saved;
    }
  }

  // Computed display decides what renders apart: textContent glues two
  // stacked divs ("PriceAdd to cart"), which is the soup this avoids.
  var BLOCK_DISPLAY = {
    block: 1,
    flex: 1,
    grid: 1,
    "list-item": 1,
    "flow-root": 1,
    table: 1,
    "table-row": 1,
    "table-row-group": 1,
    "table-header-group": 1,
    "table-footer-group": 1,
    "table-cell": 1,
    "table-caption": 1
  };

  function displayOf(el) {
    try {
      return window.getComputedStyle(el).display || "";
    } catch (e) {
      return "";
    }
  }

  function isBlockEl(el) {
    return !!BLOCK_DISPLAY[displayOf(el)];
  }

  function spacesChildren(el) {
    var d = displayOf(el);
    return d === "flex" || d === "inline-flex" || d === "grid" || d === "inline-grid";
  }

  function hasBlockChild(el) {
    for (var i = 0; i < el.children.length; i++) {
      if (!hidden(el.children[i]) && isBlockEl(el.children[i])) return true;
    }
    return false;
  }

  // Collapse whitespace runs (keeping the line breaks a <br> made).
  function squash(s) {
    return s.replace(/[ \t ]+/g, " ").replace(/ *\n */g, "\n").replace(/\n{2,}/g, "\n").trim();
  }

  function oneLine(s) {
    return squash(s).replace(/\n/g, " ");
  }

  // The resolved target: what a reader can open from anywhere, not the
  // page-relative "item?id=4" it was written as. A script URL is none.
  function linkUrl(a) {
    var abs = "";
    try {
      abs = String(a.href || "");
    } catch (e) {}
    var url = abs || a.getAttribute("href") || "";
    return /^\s*javascript:/i.test(url) ? "" : cleanUrl(url);
  }

  // An image without alt text is decorative (that is what an empty alt
  // means); a data: URI is bytes, not something to read.
  function imageMd(img) {
    var alt = oneLine(img.getAttribute("alt") || "");
    // In a captioned figure the image is content even when the author
    // leaves alt empty. Keep the target; the caption renders separately.
    if (!alt) {
      var figure = img.closest("figure");
      if (!figure || !figure.querySelector(":scope > figcaption")) return "";
    }
    var src = "";
    try {
      src = String(img.currentSrc || img.src || "");
    } catch (e) {}
    if (!src || /^data:/i.test(src)) return alt ? "[image: " + alt + "]" : "";
    return "![" + alt + "](" + cleanUrl(src) + ")";
  }

  function wrap(mark, s) {
    return s ? mark + s + mark : "";
  }

  function inline(el, entities) {
    if (!unit)
      return withUnit(function () {
        return inlineKids(el, entities);
      });
    return inlineKids(el, entities);
  }

  function inlineKids(el, entities) {
    var spaced = el.nodeType === 1 && spacesChildren(el);
    var out = "";
    for (var i = 0; i < el.childNodes.length; i++) out += inlineNode(el.childNodes[i], entities, spaced);
    return out;
  }

  function inlineNode(n, entities, spaced) {
    if (n.nodeType === 3) return n.nodeValue.replace(/\s+/g, " ");
    if (n.nodeType !== 1) return "";
    var t = n.tagName;
    if (SKIP_TAG[t] || hidden(n) || (unit && unit.skip === n)) return "";
    if (t === "svg") return svgLabel(n);
    var piece = inlineEl(n, t, entities);
    if (!piece) return "";
    return spaced || isBlockEl(n) ? " " + piece + " " : piece;
  }

  function inlineEl(n, t, entities) {
    if (t === "BUTTON") return buttonText(n, entities);
    if (t === "A" && n.hasAttribute("href")) {
      var url = linkUrl(n);
      if (url && unit.suppress === url) return "";
      var text = oneLine(inline(n, entities));
      // An icon-only link (a vote arrow, a bare logo) reads as nothing.
      if (!text) return "";
      if (!url) return text;
      var first = unit.hrefs[url];
      if (first !== undefined && (first === text || first.indexOf(text) >= 0 || text.indexOf(first) >= 0)) return "";
      if (first === undefined) unit.hrefs[url] = text;
      readerEntity(n, "link", entities);
      return "[" + text + "](" + url + ")";
    }
    if (t === "STRONG" || t === "B") return wrap("**", oneLine(inline(n, entities)));
    if (t === "EM" || t === "I") return wrap("*", oneLine(inline(n, entities)));
    if (t === "CODE") return wrap("`", oneLine(inline(n, entities)));
    if (t === "BR") return "\n";
    if (t === "IMG") return unit.noImages ? "" : imageMd(n);
    return inline(n, entities);
  }

  function markdown(el, depth, out, entities) {
    if (depth > 24) return;
    for (var i = 0; i < el.children.length; i++) markdownNode(el.children[i], depth, out, entities);
  }

  function buttonText(n, entities) {
    var label = oneLine(inline(n, entities)) || n.getAttribute("aria-label") || n.title;
    return (n.matches(":disabled,[aria-disabled=true]") ? "[button, disabled]" : "[button]") + (label ? " " + label : "");
  }
  // A block's own text with its block children rendered apart: inline
  // runs become paragraphs, a block child goes through markdownNode.
  function blockSplit(el, depth, out, entities) {
    if (!unit)
      return withUnit(function () {
        blockSplit(el, depth, out, entities);
      });
    var run = "";
    var flush = function () {
      var s = squash(run);
      if (s) out.push(s);
      run = "";
    };
    var spaced = spacesChildren(el);
    for (var i = 0; i < el.childNodes.length; i++) {
      var k = el.childNodes[i];
      if (k.nodeType === 1 && !SKIP_TAG[k.tagName] && !hidden(k) && (isBlockEl(k) || hasStructure(k) || STRUCTURE_TAG[k.tagName])) {
        flush();
        markdownNode(k, depth + 1, out, entities);
      } else {
        run += inlineNode(k, entities, spaced);
      }
    }
    flush();
  }

  var STRUCTURE_TAG = { TABLE: 1, UL: 1, OL: 1, DL: 1, P: 1, PRE: 1, BLOCKQUOTE: 1, H1: 1, H2: 1, H3: 1, H4: 1, H5: 1, H6: 1 };

  // The one target every visible link of `el` points at, or "".
  function soleTarget(el) {
    var links = el.querySelectorAll("a[href]");
    var target = "";
    for (var i = 0; i < links.length; i++) {
      if (hidden(links[i])) continue;
      var u = linkUrl(links[i]);
      if (!u) continue;
      if (target && u !== target) return "";
      target = u;
    }
    return target;
  }

  function firstVisible(el, sel) {
    var all = el.querySelectorAll(sel);
    for (var i = 0; i < all.length; i++) if (!hidden(all[i])) return all[i];
    return null;
  }

  // A list item as one line: a card's title linked to the card's target,
  // then its other text; nested lists and tables stay indented below.
  function itemLine(li, depth, entities) {
    return withUnit(function () {
      var title = "";
      var heading = firstVisible(li, "h1,h2,h3,h4,h5,h6");
      var target = soleTarget(li);
      if (heading && target && !heading.querySelector("a[href]")) {
        var h = oneLine(inline(heading, entities));
        if (h) {
          title = "[" + h + "](" + target + ")";
          unit.suppress = target;
          unit.skip = heading;
          var a = firstVisible(li, "a[href]");
          if (a) readerEntity(a, "link", entities);
        }
      }
      unit.noImages = textOf(li).length > 0;
      var pieces = [];
      if (hasStructure(li) || hasBlockChild(li)) blockSplit(li, depth + 1, pieces, entities);
      else {
        var s = squash(inline(li, entities));
        if (s) pieces.push(s);
      }
      return joinItem(title, pieces);
    });
  }

  function joinItem(title, pieces) {
    var head = [];
    var tail = [];
    for (var i = 0; i < pieces.length; i++) {
      var p = pieces[i].replace(/^#{1,6} /, "");
      if (/\n/.test(p) || /^(- |\d+\. |\| )/.test(p)) tail.push(p);
      else head.push(p);
    }
    var line = oneLine(head.join(" "));
    if (title) line = line ? title + ": " + line : title;
    for (var k = 0; k < tail.length; k++) line += "\n  " + tail[k].replace(/\n/g, "\n  ");
    return line.replace(/^\n\s*/, "");
  }

  // A table used for LAYOUT (Hacker News is one: nested tables, rows of
  // spans and colspans, no header) is read row by row; forcing it into a
  // pipe table flattened the whole front page into one cell.
  function isLayoutTable(tbl) {
    if (tbl.tagName !== "TABLE") return false;
    var role = roleAttr(tbl);
    if (role === "presentation" || role === "none") return true;
    if (tbl.querySelector("table")) return true;
    if (tbl.caption || tbl.tHead || tbl.querySelector("th")) return false;
    var rows = tbl.rows;
    if (rows.length < 2) return true;
    var cols = 0;
    for (var r = 0; r < rows.length; r++) {
      var cells = rows[r].cells;
      if (cells.length > cols) cols = cells.length;
      for (var c = 0; c < cells.length; c++) if (cells[c].colSpan > 1 || cells[c].rowSpan > 1) return true;
    }
    return cols < 2;
  }

  function layoutTable(tbl, depth, out, entities) {
    var lines = [];
    var flushLines = function () {
      if (lines.length) out.push(lines.join("\n"));
      lines = [];
    };
    var rows = tbl.rows;
    for (var r = 0; r < rows.length; r++) {
      if (hidden(rows[r])) continue;
      withUnit(function () {
        var parts = [];
        var cells = rows[r].cells;
        for (var c = 0; c < cells.length; c++) {
          var cell = cells[c];
          if (hidden(cell)) continue;
          if (hasStructure(cell)) {
            var before = oneLine(parts.join(" "));
            if (before) lines.push(before);
            parts = [];
            flushLines();
            blockSplit(cell, depth + 1, out, entities);
          } else {
            var s = oneLine(inline(cell, entities));
            if (s) parts.push(s);
          }
        }
        var line = oneLine(parts.join(" "));
        if (line) lines.push(line);
      });
    }
    flushLines();
  }

  // A <label for> whose control renders its own "name: value" line.
  function labelsControl(label) {
    var id = label.getAttribute("for");
    if (!id) return false;
    var el = document.getElementById(id);
    return !!el && /^(INPUT|SELECT|TEXTAREA)$/.test(el.tagName) && !hidden(el);
  }

  // One element. The region `read` picks can itself be the row
  // container (the densest div on a device list IS the list), so the
  // region goes through here too rather than straight to its children.
  function markdownNode(n, depth, out, entities) {
    var t = n.tagName;
    if (SKIP_TAG[t] || hidden(n) || (unit && unit.skip === n)) return;
    if (dropChrome && n !== chromeExempt && isChrome(n)) return;
    if (/^H[1-6]$/.test(t)) {
      var h = oneLine(inline(n, entities));
      if (!h) return;
      readerEntity(n, "heading", entities);
      out.push(new Array(+t[1] + 1).join("#") + " " + h);
    } else if (t === "BUTTON") {
      out.push(buttonText(n, entities));
    } else if (t === "DETAILS") {
      var summary = n.querySelector(":scope > summary");
      out.push((n.open ? "[expanded] " : "[collapsed] ") + (summary ? oneLine(inline(summary, entities)) : "Details"));
      if (n.open) withUnit(function () {
        unit.skip = summary;
        blockSplit(n, depth, out, entities);
      });
    } else if (t === "P") {
      var p = squash(inline(n, entities));
      if (p) out.push(p);
    } else if (t === "PRE") {
      out.push("```\n" + (n.textContent || "").replace(/\s+$/, "") + "\n```");
    } else if (t === "BLOCKQUOTE") {
      var q = oneLine(inline(n, entities));
      if (q) out.push("> " + q);
    } else if (t === "UL" || t === "OL") {
      var items = n.children;
      var lines = [];
      for (var k = 0, num = 0; k < items.length; k++) {
        if (items[k].tagName !== "LI" || hidden(items[k])) continue;
        num++;
        readerEntity(items[k], "item", entities);
        var line = itemLine(items[k], depth, entities);
        if (line) lines.push((t === "OL" ? num + ". " : "- ") + line);
      }
      if (lines.length) out.push(lines.join("\n"));
    } else if (t === "HR") {
      out.push("---");
    } else if (t === "IMG") {
      var img = unit && unit.noImages ? "" : imageMd(n);
      if (img) out.push(img);
    } else if (t === "TABLE" || TABLE_ROLES[roleAttr(n)]) {
      if (isLayoutTable(n)) layoutTable(n, depth, out, entities);
      else table(n, out, entities);
    } else if (t === "DL") {
      definitions(n, out, entities);
    } else if (t === "A" && n.hasAttribute("href")) {
      // A link the walk reaches as a block keeps its target and the
      // unit's suppression, exactly as one met inline does.
      var al = hasStructure(n) || hasBlockChild(n) ? linkCard(n, depth, entities) : linkPiece(n, entities);
      if (al) out.push(al);
    } else if (t === "LABEL" && labelsControl(n)) {
      return;
    } else if (t === "LABEL" && n.querySelector("input,select,textarea")) {
      // A label wrapping its control: the label's text IS the control's
      // name, which the control's own "name: value" line carries.
      markdown(n, depth + 1, out, entities);
    } else if (t === "INPUT" || t === "SELECT" || t === "TEXTAREA") {
      var fl = fieldLine(n);
      if (fl) out.push(fl);
    } else if (!hasStructure(n) && repeatedRows(n)) {
      rowsBlock(n, repeatedRows(n), depth, out, entities);
    } else if (shortFlexRow(n)) {
      // A metadata row ("[738d2be] · Nov 27, 2025") is laid out side
      // by side: one line, not one paragraph per piece.
      var fr = squash(inline(n, entities));
      if (fr) out.push(fr);
    } else if (!hasStructure(n) && ownText(n)) {
      // A block that carries text of its own is a paragraph, whatever
      // its tag: an admin page is divs and spans, and dropping every
      // one of them read the page as its heading alone. Its block
      // children render apart rather than glued onto that text.
      if (hasBlockChild(n)) blockSplit(n, depth, out, entities);
      else {
        var own = squash(inline(n, entities));
        if (own) out.push(own);
      }
    } else {
      // A custom element keeps its content in an open shadow root
      // (a <pl-table>'s rows live there); the walk descends, so the
      // reader must too, or an admin page reads as its heading alone.
      if (n.shadowRoot && n.shadowRoot.children) markdown(n.shadowRoot, depth + 1, out, entities);
      if (ownText(n)) blockSplit(n, depth, out, entities);
      else markdown(n, depth + 1, out, entities);
    }
  }

  // An icon reads as nothing; a labelled graphic (a logo that IS the
  // page's <h1>) reads as its label.
  function svgLabel(svg) {
    var label = svg.getAttribute("aria-label") || "";
    if (!label && svg.getAttribute("role") === "img") {
      var title = svg.querySelector("title");
      label = title ? title.textContent || "" : "";
    }
    return oneLine(label);
  }

  function shortFlexRow(el) {
    if (el.children.length < 2 || hasStructure(el)) return false;
    var st;
    try {
      st = window.getComputedStyle(el);
    } catch (e) {
      return false;
    }
    if (st.display !== "flex" && st.display !== "inline-flex") return false;
    if (st.flexDirection !== "row" && st.flexDirection !== "row-reverse") return false;
    if (st.flexWrap !== "nowrap") return false;
    return textOf(el).length <= 200;
  }

  function linkPiece(a, entities) {
    if (!unit)
      return withUnit(function () {
        return linkPiece(a, entities);
      });
    return oneLine(inlineEl(a, "A", entities));
  }

  // A link wrapping a whole card (a teaser that is one big <a>): its
  // heading, else its first text, becomes the link; the rest follows.
  // Inside a card already linked to the same target it adds nothing.
  function linkCard(a, depth, entities) {
    var url = linkUrl(a);
    if (unit && url && (unit.suppress === url || unit.hrefs[url] !== undefined)) return "";
    if (unit && url) unit.hrefs[url] = textOf(a);
    return withUnit(function () {
      unit.suppress = url;
      unit.noImages = textOf(a).length > 0;
      var title = "";
      var heading = firstVisible(a, "h1,h2,h3,h4,h5,h6");
      if (heading) {
        title = oneLine(inline(heading, entities));
        unit.skip = heading;
      }
      var pieces = [];
      blockSplit(a, depth + 1, pieces, entities);
      if (!title && pieces.length && !/\n/.test(pieces[0])) title = oneLine(pieces.shift().replace(/^#{1,6} /, ""));
      if (!title) return joinItem("", pieces);
      if (url) readerEntity(a, "link", entities);
      return joinItem(url ? "[" + title + "](" + url + ")" : title, pieces);
    });
  }

  // The output without a block that repeats the one before it (a
  // responsive page renders the same teaser for two breakpoints).
  function distinctBlocks(out) {
    var kept = [];
    for (var i = 0; i < out.length; i++) if (!kept.length || kept[kept.length - 1] !== out[i]) kept.push(out[i]);
    return kept;
  }

  // -- tables and forms: what an admin page is made of -------------
  //
  // Reader mode used to reduce a list page to its heading, because
  // everything on it is a <table> or a form control and neither had a
  // markdown rendering. A table becomes a pipe table (first row as the
  // header), a <dl> a "term: definition" list, and a control a
  // "label: value" line -- so web_read stays the cheap tool on the
  // pages an agent actually spends its time on.

  var TABLE_ROWS = 100;
  // An ARIA table (a `role=table`/`grid` built from divs, the way a
  // component library renders a list) has no <tr>/<td>; its rows and
  // cells are found by role, through open shadow roots, stopping at a
  // nested table so its rows stay its own.
  var TABLE_ROLES = { table: 1, grid: 1, treegrid: 1 };
  var ROW_ROLE = { row: 1 };
  var CELL_ROLES = { cell: 1, gridcell: 1, columnheader: 1, rowheader: 1 };

  function roleAttr(el) {
    var r = el.getAttribute ? el.getAttribute("role") : null;
    return r ? r.toLowerCase().split(/\s+/)[0] : "";
  }

  function isTableEl(el) {
    return el.tagName === "TABLE" || !!TABLE_ROLES[roleAttr(el)];
  }

  // Descendants matching `want` (by tag set or role set), through open
  // shadow roots, not descending into a match or a nested table.
  function collectParts(root, isMatch, out, depth) {
    if (depth > 32 || out.length >= 4000) return;
    var kids = root.children || [];
    for (var i = 0; i < kids.length; i++) {
      var k = kids[i];
      if (hidden(k)) continue;
      if (isMatch(k)) {
        out.push(k);
        continue;
      }
      if (isTableEl(k)) continue;
      if (k.shadowRoot && k.shadowRoot.children) collectParts(k.shadowRoot, isMatch, out, depth + 1);
      collectParts(k, isMatch, out, depth + 1);
    }
  }

  function isRow(el) {
    return el.tagName === "TR" || !!ROW_ROLE[roleAttr(el)];
  }

  function isCell(el) {
    return el.tagName === "TD" || el.tagName === "TH" || !!CELL_ROLES[roleAttr(el)];
  }

  function tableRows(tbl) {
    var out = [];
    if (tbl.shadowRoot && tbl.shadowRoot.children) collectParts(tbl.shadowRoot, isRow, out, 0);
    collectParts(tbl, isRow, out, 0);
    return out;
  }

  function rowCells(row) {
    var out = [];
    if (row.shadowRoot && row.shadowRoot.children) collectParts(row.shadowRoot, isCell, out, 0);
    collectParts(row, isCell, out, 0);
    return out;
  }

  function cellText(cell, entities) {
    return inline(cell, entities).replace(/\s+/g, " ").replace(/\|/g, "\\|").trim();
  }

  function table(tbl, out, entities) {
    var rows = tableRows(tbl);
    if (!rows.length) return;
    var lines = [];
    var caption = tbl.tagName === "TABLE" ? tbl.caption : null;
    if (caption && textOf(caption)) lines.push("**" + textOf(caption) + "**");
    else if (aria(tbl, "aria-label")) lines.push("**" + aria(tbl, "aria-label").trim() + "**");
    var headerDone = false;
    var shown = 0;
    for (var r = 0; r < rows.length && shown < TABLE_ROWS; r++) {
      var cells = rowCells(rows[r]);
      var vals = [];
      for (var c = 0; c < cells.length; c++) vals.push(cellText(cells[c], entities));
      if (!vals.length) continue;
      lines.push("| " + vals.join(" | ") + " |");
      shown++;
      if (!headerDone) {
        var sep = "|";
        for (var k = 0; k < vals.length; k++) sep += " --- |";
        lines.push(sep);
        headerDone = true;
      }
    }
    if (rows.length > shown) lines.push("| ... and " + (rows.length - shown) + " more rows |");
    out.push(lines.join("\n"));
  }

  // Descendants the markdown walk renders on their own (controls,
  // blocks, tables): a container holding one is walked, never
  // flattened to a paragraph or a table row.
  var STRUCTURE_SEL = "details,input,select,textarea,table,ul,ol,dl,h1,h2,h3,h4,h5,h6,p,pre,blockquote,[role=table],[role=grid],[role=treegrid]";

  function hasStructure(el) {
    try {
      return !!el.querySelector(STRUCTURE_SEL);
    } catch (e) {
      return false;
    }
  }

  // Repetition gives us a reading unit, not column boundaries or headers.
  // Use the ordinary inline renderer so links, emphasis and controls survive.
  function rowsBlock(el, rows, depth, out, entities) {
    var isRow = new Set(rows);
    for (var i = 0; i < el.children.length; i++) {
      var k = el.children[i];
      if (!isRow.has(k)) markdownNode(k, depth + 1, out, entities);
      else {
        readerEntity(k, "item", entities);
        var line = oneLine(withUnit(function () { return inlineNode(k, entities, false); }));
        if (line) out.push(line);
      }
    }
  }

  function definitions(dl, out, entities) {
    var lines = [];
    var term = "";
    for (var i = 0; i < dl.children.length; i++) {
      var n = dl.children[i];
      if (hidden(n)) continue;
      if (n.tagName === "DT") term = inline(n, entities).trim();
      else if (n.tagName === "DD") lines.push("- " + (term ? term + ": " : "") + inline(n, entities).trim());
    }
    if (lines.length) out.push(lines.join("\n"));
  }

  function fieldLine(el) {
    var role = roleOf(el);
    if (!role) return "";
    var name = nameOf(el, role);
    if (el.tagName === "INPUT") {
      var t = (el.getAttribute("type") || "text").toLowerCase();
      if (t === "submit" || t === "button" || t === "reset" || t === "image" || t === "file") return "";
      if (t === "checkbox" || t === "radio") return "- [" + (el.checked ? "x" : " ") + "] " + (name || role);
    }
    var v = valueOf(el);
    if (el.tagName === "SELECT" && el.selectedIndex >= 0 && el.options[el.selectedIndex]) {
      v = textOf(el.options[el.selectedIndex]) || v;
    }
    return "- " + (name || role) + ": " + (v ? v : "(empty)");
  }

  function read(req, withIds) {
    if (req && delayed("read", req, function () { read(req, withIds); })) return;
    var region = mainRegion();
    var out = [];
    var entities = [];
    var nodes = withIds ? walkTree(document.documentElement || document.body) : null;
    var title = (document.title || "").trim();
    if (title) out.push("# " + title);
    if (withIds && /^(ARTICLE|MAIN|SECTION)$/.test(region.tagName || "")) readerEntity(region, "section", entities);
    // As pageText without include_chrome: navigation, banners and asides
    // inside the region are not the content (a wiki's menus live in <main>).
    dropChrome = true;
    chromeExempt = region;
    try {
      markdownNode(region, 0, out, entities);
    } finally {
      dropChrome = false;
      chromeExempt = null;
    }
    var reply = { op: "markdown", req: req, url: String(location.href), md: distinctBlocks(out).join("\n\n") + "\n" };
    if (withIds) {
      reply.doc = DOC;
      reply.nodes = nodes;
      reply.walk = walks;
      reply.entities = entities;
    }
    send(reply);
  }

  // -- script evaluation ------------------------------------------------
  //
  // The escape hatch. Everything here degrades rather than fails: a
  // getter that throws, a cyclic object, a function, `undefined` -- all
  // become a described placeholder, because a caller debugging a page
  // needs an answer far more than it needs a clean type.

  // Per-string budget when the command names none (an older browser
  // process). A cut is always MARKED: this used to slice silently, so a
  // 40KB string came back as 4046 bytes of perfectly valid JSON and
  // every consumer downstream - total_chars, strict, web_expand -
  // reported the cut length as the whole length.
  var EVAL_MAXSTR = 4000;
  var EVAL_MAXITEMS = 200;
  var EVAL_MAXDEPTH = 6;
  // A whole value is bounded by its JSON text alone, and by a depth every
  // parser takes. The byte budget holds for every result: a value that names
  // one object twice at every level would never end.
  var EVAL_WHOLE_DEPTH = 100;
  var EVAL_MAXBYTES = 14 * 1024 * 1024;

  function evalLimits(max, whole) {
    if (whole) return { str: Infinity, items: Infinity, depth: EVAL_WHOLE_DEPTH, left: max > 0 ? max : EVAL_MAXBYTES };
    return { str: max > 0 ? max : EVAL_MAXSTR, items: EVAL_MAXITEMS, depth: EVAL_MAXDEPTH, left: EVAL_MAXBYTES };
  }

  // How many units of `s` (at most `max`) the budget pays for as JSON in
  // UTF-8, which it then has. A lone half costs more than counted here; the
  // helper refuses a text that comes out too large.
  function fitting(s, max, lim) {
    var n = least(s.length, max), left = lim.left - 3, i = 0;
    for (; i < n; i++) {
      var c = unitOf(s, i);
      left -= c < 0x20 ? (c > 7 && c < 14 && c !== 11 ? 2 : 6)
        : c === 0x22 || c === 0x5c ? 2
        : c < 0x80 ? 1
        : c < 0x800 || (c >= 0xd800 && c <= 0xdfff) ? 2
        : 3;
      if (left < 0) break;
    }
    lim.left = left;
    return i;
  }

  function nodeRef(el) {
    var role = roleOf(el);
    var known = ids.get(el);
    // Only an id the CURRENT walk emitted can be fed back to web_act;
    // eid 0 tells the helper to answer semantic_id null.
    if (!known || !byId.has(known)) known = 0;
    return { __kind: "node", eid: known, role: role, name: clip(toStr(nameOf(el, role) || ""), 200) };
  }

  // A value that is no container, or undefined for one that is.
  function encodeLeaf(v, depth, seen, lim) {
    var t = typeof v;
    if (v === undefined) return { __kind: "undefined" };
    if (v === null || t === "boolean") return v;
    if (t === "number") return isFinite(v) ? v : { __kind: "number", text: toStr(v) };
    if (t === "bigint") return { __kind: "bigint", text: toStr(v) };
    if (t === "symbol") return { __kind: "symbol", text: toStr(v) };
    if (t === "function") return { __kind: "function", name: toStr(v.name || "(anonymous)") };
    if (t !== "object") return { __kind: "unknown", text: toStr(t) };
    for (var s = 0; s < seen.length; s++) if (seen[s] === v) return { __kind: "cyclic" };
    if (depth >= lim.depth) return { __kind: "truncated", note: "max depth " + lim.depth };
    try {
      if (v.nodeType === 1) return nodeRef(v);
      if (v.nodeType) return { __kind: "node", node_type: v.nodeType, text: clip(toStr(v.nodeValue || ""), 200) };
      if (v instanceof Error) {
        return { __kind: "error", message: toStr(v.message || v), stack: toStr(v.stack || "") };
      }
      if (v instanceof Date) return { __kind: "date", text: isoOf(v) };
      if (v instanceof RegExp) return { __kind: "regexp", text: toStr(v) };
    } catch (e) {}
    return undefined;
  }

  // Every cut leaves a marker that src/web/evalcuts.zig counts: a string's
  // `total_chars`, "N more items", "N more keys", "max depth N".
  function encodeVal(v, depth, seen, lim) {
    if (typeof v === "string") {
      var fit = fitting(v, lim.str, lim);
      return fit < v.length ? { __kind: "string", text: clip(v, fit), total_chars: v.length, truncated: true } : v;
    }
    var leaf = encodeLeaf(v, depth, seen, lim);
    if (leaf !== undefined) {
      lim.left -= typeof leaf === "object" ? stringify(leaf).length + 1 : toStr(leaf).length + 1;
      return leaf;
    }
    lim.left -= 3;
    pushTo(seen, v);
    try {
      var arrayish =
        tagOf(v) === "[object Array]" ||
        (typeof v.length === "number" && typeof v.item === "function");
      if (arrayish) {
        var arr = [];
        var n = least(v.length, lim.items);
        for (var i = 0; i < n && lim.left > 0; i++) {
          try {
            pushTo(arr, encodeVal(v[i], depth + 1, seen, lim));
          } catch (e2) {
            pushTo(arr, { __kind: "throwing", text: toStr(e2) });
          }
        }
        if (v.length > i) pushTo(arr, { __kind: "truncated", note: v.length - i + " more items" });
        return arr;
      }
      // No prototype: a key named __proto__ is a key like any other.
      var obj = bareObject(null);
      var keys;
      try {
        keys = keysOf(v);
      } catch (e3) {
        keys = [];
      }
      var kn = least(keys.length, lim.items);
      for (var k = 0; k < kn && lim.left > 0; k++) {
        if (fitting(keys[k], Infinity, lim) < keys[k].length) break;
        try {
          obj[keys[k]] = encodeVal(v[keys[k]], depth + 1, seen, lim);
        } catch (e4) {
          obj[keys[k]] = { __kind: "throwing", text: toStr(e4) };
        }
      }
      if (keys.length > k) obj.__truncated = keys.length - k + " more keys";
      if (keys.length === 0) {
        var tag = tagOf(v);
        if (tag !== "[object Object]") return { __kind: "opaque", text: tag };
      }
      return obj;
    } finally {
      popFrom(seen);
    }
  }

  function evalJson(payload) {
    try {
      return stringify(payload);
    } catch (e) {
      return '{"value":{"__kind":"unserializable","text":' + stringify(String(e)) + "}}";
    }
  }

  function sendEvalOk(req, v, lim) {
    changed = true;
    var body;
    try {
      body = { value: encodeVal(v, 0, [], lim) };
    } catch (e) {
      body = { value: { __kind: "unserializable", text: String(e) } };
    }
    send({ op: "eval", req: req, ok: 1, json: evalJson(body) });
  }

  function sendEvalErr(req, e, note) {
    changed = true;
    var msg = "";
    var stack = "";
    try {
      msg = String((e && e.message) || e);
      stack = String((e && e.stack) || "");
    } catch (e2) {
      msg = "non-reportable exception";
    }
    send({
      op: "eval",
      req: req,
      ok: 0,
      json: evalJson({ error: msg, stack: stack.slice(0, 4000), note: note || "" })
    });
  }

  // Requests that reached evaluate() at all, so `evalprobe` can tell a
  // CSP-spliced script that failed to PARSE (the whole command script
  // died and nothing ran) from one that ran and will answer. Plain
  // object keyed by req; pruned wholesale so it stays bounded.
  var evalSeen = {};
  var evalSeenCount = 0;

  function evaluate(req, code, wantAwait, timeout, fn, lim) {
    evalSeen[req] = 1;
    if (++evalSeenCount > 256) {
      evalSeen = {};
      evalSeen[req] = 1;
      evalSeenCount = 1;
    }
    var v;
    if (typeof fn === "function") {
      // The CSP lane: the code was compiled as part of the command
      // script, so eval() never runs.
      try {
        v = fn();
      } catch (e0) {
        return sendEvalErr(req, e0, "thrown while evaluating");
      }
    } else {
      try {
        // Indirect eval: global scope, so `var` declarations and function
        // hoisting behave the way a console user expects.
        v = evalGlobal(code);
      } catch (e) {
        // A CSP that lacks 'unsafe-eval' rejects the STRING, not the
        // code: flag it so the browser process can re-send the code
        // spliced into the command script, which CSP does not govern.
        var cspish = false;
        try {
          cspish = e instanceof EvalError || /Content Security Policy/i.test(String((e && e.message) || e));
        } catch (e2) {}
        if (cspish) {
          // The spliced retry reuses this req id: unmark it so the
          // probe judges THAT attempt, not this one.
          delete evalSeen[req];
          return send({
            op: "eval",
            req: req,
            ok: 0,
            csp: 1,
            json: evalJson({ error: "eval() is blocked by this page's Content Security Policy" })
          });
        }
        return sendEvalErr(req, e, "thrown while evaluating");
      }
    }
    if (!wantAwait || !v || typeof v.then !== "function") return sendEvalOk(req, v, lim);
    var done = false;
    var timer = later(function () {
      if (done) return;
      done = true;
      sendEvalErr(req, new Error("await timed out after " + timeout + "ms"), "the promise never settled");
    }, timeout);
    var settled = [
      function (r) {
        if (done) return;
        done = true;
        stopTimer(timer);
        sendEvalOk(req, r, lim);
      },
      function (e) {
        if (done) return;
        done = true;
        stopTimer(timer);
        sendEvalErr(req, e, "the promise rejected");
      }
    ];
    try {
      applyFn(promiseThen, v, settled);
    } catch (e3) {
      // Not a promise of the engine's: a thenable is asked by its own `then`.
      try {
        v.then(settled[0], settled[1]);
      } catch (e4) {
        if (done) return;
        done = true;
        stopTimer(timer);
        sendEvalErr(req, e4, "thenable refused a callback");
      }
    }
  }

  // -- WebExtensions content-script runtime ----------------------------
  //
  // Reuses this SAME channel: the browser process injects an
  // extension's content scripts with an "ext-inject" command, the
  // injected `browser`/`chrome` object posts async calls back over
  // `post`, and replies arrive as further commands. Each extension runs in its own
  // closure with its own `browser`, so extensions do not see each
  // other's state. This is NOT a separate V8 world (a CEF OSR limit,
  // see src/web/CLAUDE.md): the closure isolates the API surface, not
  // the intrinsics, so page and content script still share globals.
  var extReqSeq = 1;
  var extPending = {}; // req -> {resolve,reject,ext,cap}
  var extCtx = {}; // ext id -> { listeners:[], changed:[] }
  var extApiOf = {}; // ext id -> the `browser` object built for it

  // `SKETERM_WEB_EXT_DEBUG=1` in the helper: log every browser.* call
  // and its reply. A hung extension is almost always a Promise this
  // bridge never settled, and the pairing is invisible without this.
  var extDebug = false;

  function extApiCall(extId, capability, ns, method, args) {
    if (!capability) return Promise.reject(new Error("extension context is unavailable"));
    var req = extReqSeq++;
    if (extDebug) {
      try {
        console.log("SKEXT call#" + req + " " + ns + "." + method + " " +
          JSON.stringify(args).slice(0, 200));
      } catch (e) {}
    }
    return new Promise(function (resolve, reject) {
      extPending[req] = { resolve: resolve, reject: reject, ext: extId, cap: capability };
      send({ op: "ext-call", ext: extId, cap: capability, ns: ns, method: method, args: args, req: req });
    });
  }

  function extSendMessage(extId, capability, msg) {
    if (!capability) return Promise.reject(new Error("extension context is unavailable"));
    var req = extReqSeq++;
    return new Promise(function (resolve, reject) {
      extPending[req] = { resolve: resolve, reject: reject, ext: extId, cap: capability };
      send({ op: "ext-send", ext: extId, cap: capability, req: req, msg: msg });
    });
  }

  function extEvent() {
    var fns = [];
    return {
      _fns: fns,
      addListener: function (fn) {
        if (typeof fn === "function" && fns.indexOf(fn) < 0) fns.push(fn);
      },
      removeListener: function (fn) {
        var i = fns.indexOf(fn);
        if (i >= 0) fns.splice(i, 1);
      },
      hasListener: function (fn) {
        return fns.indexOf(fn) >= 0;
      }
    };
  }

  // -- blocking webRequest (MV2) ---------------------------------------
  //
  // The listener FUNCTIONS live here, in the background page's renderer;
  // only their RequestFilter and extraInfoSpec go to the browser
  // process, which is what lets it decide whether a request needs JS at
  // all without asking. A held request arrives as one "ext-wreq"
  // command and is answered by exactly one "ext-wreq-decision" — the
  // browser process is holding a real network request open across that
  // gap, so every path below answers, including the ones that throw.
  var extWreqSeq = 1;

  function extWebRequestEvent(extId, ctx, eventName) {
    var entries = []; // {fn, id, blocking}
    ctx.wreq[eventName] = entries;
    return {
      addListener: function (fn, filter, extraInfoSpec) {
        if (typeof fn !== "function") return;
        for (var i = 0; i < entries.length; i++) {
          if (entries[i].fn === fn) return;
        }
        var spec = extraInfoSpec || [];
        var id = extWreqSeq++;
        entries.push({
          fn: fn,
          id: id,
          blocking: spec.indexOf("blocking") >= 0
        });
        extApiCall(extId, ctx.cap, "webRequest", "addListener", [
          eventName, id, filter || {}, spec
        ]);
      },
      removeListener: function (fn) {
        for (var i = 0; i < entries.length; i++) {
          if (entries[i].fn !== fn) continue;
          var id = entries[i].id;
          entries.splice(i, 1);
          extApiCall(extId, ctx.cap, "webRequest", "removeListener", [id]);
          return;
        }
      },
      hasListener: function (fn) {
        for (var i = 0; i < entries.length; i++) {
          if (entries[i].fn === fn) return true;
        }
        return false;
      }
    };
  }

  // MV2's ResourceType enum. uBlock Origin reads this object directly
  // (`browser.webRequest.ResourceType.WEBSOCKET`) to decide whether it
  // may filter websockets at all, so it is a value, not a stub.
  var extResourceType = {
    MAIN_FRAME: "main_frame",
    SUB_FRAME: "sub_frame",
    STYLESHEET: "stylesheet",
    SCRIPT: "script",
    IMAGE: "image",
    FONT: "font",
    OBJECT: "object",
    XMLHTTPREQUEST: "xmlhttprequest",
    PING: "ping",
    CSP_REPORT: "csp_report",
    MEDIA: "media",
    WEBSOCKET: "websocket",
    OTHER: "other"
  };

  // The two webRequest events the engine has NO hook for:
  // `onBeforeRedirect` (CEF reports a redirect only by re-entering the
  // request path) and `onAuthRequired` (credentials are the client's
  // prompt, not an extension's). Registering on either is REPORTED on
  // the page console (an `ext-error`, which reaches the client log)
  // rather than thrown: the object must exist because extensions reach
  // for these unconditionally at boot and a TypeError there aborts the
  // rest of it, but a silently inert event was a lie nobody could see.
  // `onSendHeaders`, `onResponseStarted`, `onCompleted` and
  // `onErrorOccurred` are real notifications (the helper delivers them
  // to every extension whose filter matches).
  function unsupportedEvent(extId, ctx, name) {
    var ev = extEvent();
    var add = ev.addListener;
    ev.addListener = function (fn) {
      add(fn);
      try {
        send({ op: "ext-error", ext: extId, cap: ctx.cap,
          msg: "webRequest." + name + " is not supported: this listener will never be called" });
      } catch (e) {}
    };
    return ev;
  }

  function makeWebRequest(extId, ctx) {
    return {
      ResourceType: extResourceType,
      MAX_HANDLER_BEHAVIOR_CHANGED_CALLS_PER_10_MINUTES: 20,
      onBeforeRequest: extWebRequestEvent(extId, ctx, "onBeforeRequest"),
      onBeforeSendHeaders: extWebRequestEvent(extId, ctx, "onBeforeSendHeaders"),
      onHeadersReceived: extWebRequestEvent(extId, ctx, "onHeadersReceived"),
      onSendHeaders: extWebRequestEvent(extId, ctx, "onSendHeaders"),
      onResponseStarted: extWebRequestEvent(extId, ctx, "onResponseStarted"),
      onBeforeRedirect: unsupportedEvent(extId, ctx, "onBeforeRedirect"),
      onCompleted: extWebRequestEvent(extId, ctx, "onCompleted"),
      onErrorOccurred: extWebRequestEvent(extId, ctx, "onErrorOccurred"),
      onAuthRequired: unsupportedEvent(extId, ctx, "onAuthRequired"),
      handlerBehaviorChanged: function () {
        return extApiCall(extId, ctx.cap, "webRequest", "handlerBehaviorChanged", []);
      }
    };
  }

  // One held request. Runs the matching listeners in registration order
  // and answers with the FIRST decisive BlockingResponse; a cancel beats
  // a redirect, matching Firefox's own resolution. A listener that
  // throws is skipped, never fatal — the browser process would fail the
  // request open on a timeout anyway, and answering promptly is better.
  function extWebRequest(m) {
    var answered = false;
    var ctx = extCtx[m.ext];
    // An "obs" notification is a mailbox drop: the browser process has
    // already continued the request and retired its slot, so answering
    // would name a hold that no longer exists.
    var wantAnswer = m.obs !== true;
    function answer(d) {
      if (answered) return;
      answered = true;
      if (!wantAnswer) return;
      try {
        if (!ctx || ctx.cap !== m.cap) return;
        send({ op: "ext-wreq-decision", ext: m.ext, cap: ctx.cap, hid: m.hid, g: m.g || 0, d: d || {} });
      } catch (e) {}
    }
    if (!ctx || ctx.cap !== m.cap || !ctx.wreq) {
      answer(null);
      return;
    }
    var entries = ctx.wreq[m.event];
    if (!entries || entries.length === 0) {
      answer(null);
      return;
    }
    var details = m.details || {};
    var pending = null;
    var merged = null;
    // ONLY the listeners whose own RequestFilter matched. The browser
    // process evaluated each filter and names the survivors in `lids`;
    // an absent list means "all", which is only the case for commands
    // predating this field.
    var lids = m.lids;
    for (var i = 0; i < entries.length; i++) {
      if (lids && lids.indexOf(entries[i].id) < 0) continue;
      var r;
      try {
        r = entries[i].fn(details);
      } catch (e) {
        if (m.dbg) {
          try {
            console.log("SKWREQ listener " + i + " THREW on " + details.url + ": " +
              (e && e.stack ? e.stack : String(e)));
          } catch (e9) {}
        }
        continue;
      }
      if (m.dbg) {
        try {
          console.log("SKWREQ listener " + i + "/" + entries.length +
            " blocking=" + entries[i].blocking + " on " + details.url +
            " -> " + JSON.stringify(r));
        } catch (e8) {}
      }
      if (!entries[i].blocking) continue;
      if (r && typeof r.then === "function") {
        // Firefox lets a blocking listener return a Promise. Take the
        // first one and let it decide; the browser process's deadline
        // is the backstop if it never settles.
        pending = r;
        break;
      }
      if (!r || typeof r !== "object") continue;
      if (r.cancel === true) {
        answer({ cancel: true });
        return;
      }
      if (typeof r.redirectUrl === "string" && r.redirectUrl.length) {
        answer({ redirectUrl: r.redirectUrl });
        return;
      }
      if (r.requestHeaders || r.responseHeaders) merged = r;
    }
    if (pending) {
      pending.then(function (r2) {
        answer(r2 && typeof r2 === "object" ? r2 : null);
      }, function () {
        answer(null);
      });
      return;
    }
    answer(merged);
  }

  function makeBrowser(extId, capability, baseUrl, manifestObj, messages) {
    invalidateExtContext(extId, null, "extension context was replaced");
    var ctx = {
      cap: capability,
      listeners: extEvent(),
      changed: extEvent(),
      wreq: {},
      connect: extEvent(),
      ports: {},
      pending_ports: {}
    };
    extCtx[extId] = ctx;
    var storageLocal = {
      get: function (keys) {
        return extApiCall(extId, ctx.cap, "storage", "get", [keys === undefined ? null : keys]);
      },
      set: function (obj) {
        return extApiCall(extId, ctx.cap, "storage", "set", [obj]);
      },
      remove: function (keys) {
        return extApiCall(extId, ctx.cap, "storage", "remove", [keys]);
      },
      clear: function () {
        return extApiCall(extId, ctx.cap, "storage", "clear", []);
      },
      onChanged: ctx.changed
    };
    var api = {
      runtime: {
        id: extId,
        lastError: null,
        getManifest: function () {
          return manifestObj;
        },
        getURL: function (path) {
          return baseUrl + String(path == null ? "" : path).replace(/^\//, "");
        },
        sendMessage: function (msg) {
          // The 1-arg form; an extension id / options arg is tolerated
          // by ignoring everything but the last message-shaped arg.
          var m = arguments.length > 1 ? arguments[arguments.length - 1] : msg;
          return extSendMessage(extId, ctx.cap, m);
        },
        connect: function (a, b) {
          // MV2: connect(connectInfo) or connect(extensionId, connectInfo).
          var info = (b && typeof b === "object") ? b : (a && typeof a === "object" ? a : {});
          return extConnect(extId, ctx, info.name || "");
        },
        onConnect: ctx.connect,
        onMessage: ctx.listeners
      },
      storage: { local: storageLocal, onChanged: ctx.changed },
      webRequest: makeWebRequest(extId, ctx),
      i18n: {
        // Resolved from the inlined catalogue when it can be — this is
        // the SYNCHRONOUS form the API promises and a Promise would
        // break every caller. `$1`/`$name$` substitution matches the
        // browser-process implementation in webext/i18n.zig; keeping
        // both is the price of a synchronous getMessage.
        getMessage: function (key, subs) {
          var e = messages && messages[key];
          if (!e || typeof e.message !== "string") return "";
          return extExpandMessage(e.message, e.placeholders, subs);
        },
        getUILanguage: function () {
          return extUiLanguage;
        }
      },
      tabs: {
        query: function (q) {
          return extApiCall(extId, ctx.cap, "tabs", "query", [q || {}]);
        },
        get: function (id) {
          return extApiCall(extId, ctx.cap, "tabs", "get", [id]);
        },
        sendMessage: function (id, msg) {
          return extApiCall(extId, ctx.cap, "tabs", "sendMessage", [id, msg]);
        },
        update: function (a, b) {
          // update(props) or update(tabId, props).
          var id = typeof a === "number" ? a : -1;
          var props = (typeof a === "object" ? a : b) || {};
          return extApiCall(extId, ctx.cap, "tabs", "update", [id, props]);
        },
        create: function (props) {
          return extApiCall(extId, ctx.cap, "tabs", "create", [props || {}]);
        },
        reload: function (id) {
          return extApiCall(extId, ctx.cap, "tabs", "reload", [typeof id === "number" ? id : -1]);
        },
        // Closing a tab is the browser UI's decision, and no wire frame
        // hands it to the client: rejected, naming the API.
        remove: unsupportedAsync("tabs.remove"),
        // (tabId?, details): executed in the tab's frame by the browser
        // process, answered with the frame's result.
        insertCSS: function (a, b) {
          return extApiCall(extId, ctx.cap, "tabs", "insertCSS", extTabArgs(a, b));
        },
        removeCSS: function (a, b) {
          return extApiCall(extId, ctx.cap, "tabs", "removeCSS", extTabArgs(a, b));
        },
        executeScript: function (a, b) {
          return extApiCall(extId, ctx.cap, "tabs", "executeScript", extTabArgs(a, b));
        },
        getZoom: function (id) {
          return extApiCall(extId, ctx.cap, "tabs", "getZoom", [typeof id === "number" ? id : -1]);
        },
        // Zoom belongs to the browser UI (it is persisted per site by
        // the client, which no frame tells): rejected, naming the API.
        setZoom: unsupportedAsync("tabs.setZoom"),
        onUpdated: extEvent(),
        onRemoved: extEvent(),
        onActivated: extEvent(),
        onCreated: extEvent()
      }
    };
    addExtStubs(api, extId, ctx, manifestObj || {});
    ctx.tabs = api.tabs;
    extApiOf[extId] = api;
    return api;
  }

  function invalidateExtContext(extId, capability, reason) {
    var ctx = extCtx[extId];
    if (!ctx || (capability && ctx.cap !== capability)) return;
    var oldCap = ctx.cap;
    ctx.cap = "";
    for (var gid in ctx.ports) {
      var port = ctx.ports[gid];
      if (!port || port.dead) continue;
      port.dead = true;
      fireAll(port.onDisconnect, [port]);
    }
    for (var lid in ctx.pending_ports) {
      var pendingPort = ctx.pending_ports[lid];
      if (!pendingPort || pendingPort.dead) continue;
      pendingPort.dead = true;
      fireAll(pendingPort.onDisconnect, [pendingPort]);
    }
    for (var req in extPending) {
      var pending = extPending[req];
      if (!pending || pending.ext !== extId || pending.cap !== oldCap) continue;
      delete extPending[req];
      pending.reject(new Error(reason || "extension context is unavailable"));
    }
    delete extCtx[extId];
    delete extApiOf[extId];
  }

  // The UI language, filled in by the first ext-inject that carries one.
  var extUiLanguage = "en";

  // -- extension namespaces ----------------------------------------------
  //
  // MV2 surfaces a real extension calls UNCONDITIONALLY, on paths it
  // does not feature-detect. uBlock Origin's very first act after its
  // module graph loads is `browserAction.setIcon`, and an `undefined`
  // there is a TypeError that takes the whole background page down —
  // an extension that is "enabled" and does nothing at all.
  //
  // Manifest-declared actions are real: state crosses the bridge and
  // trusted clicks come back from GTK. The remaining namespaces below
  // are stubs whose asynchronous methods REJECT naming the API (a
  // resolved no-op would lie to feature detection). What they buy is
  // that an extension RUNS instead of dying on line one. Anything an extension feature-
  // detects (`privacy`, `dns`, `contentScripts`, `storage.sync`/`managed`,
  // `filterResponseData`) is deliberately LEFT ABSENT, because degrading
  // gracefully is what that detection is for and a stub would defeat it.
  function unsupportedAsync(name) {
    return function () {
      return Promise.reject(new Error(name + " is not supported"));
    };
  }

  // `tabs.executeScript(tabId?, details)` and friends: normalised to
  // `[tabId, details]`, -1 meaning the active tab.
  function extTabArgs(a, b) {
    var id = typeof a === "number" ? a : -1;
    var details = (typeof a === "object" && a !== null ? a : b) || {};
    return [id, details];
  }

  // The permission model is the MANIFEST: sketerm grants what the
  // manifest declares at install and nothing at runtime, so these are
  // answered from it rather than asked of anyone.
  function extPermissionSets(manifestObj) {
    var perms = [];
    var origins = [];
    var all = (manifestObj.permissions || []).concat(manifestObj.host_permissions || []);
    for (var i = 0; i < all.length; i++) {
      var p = String(all[i]);
      if (p === "<all_urls>" || p.indexOf("://") >= 0) {
        if (origins.indexOf(p) < 0) origins.push(p);
      } else if (perms.indexOf(p) < 0) {
        perms.push(p);
      }
    }
    return { permissions: perms, origins: origins };
  }

  function extPermissionsContain(held, want) {
    var wp = (want && want.permissions) || [];
    var wo = (want && want.origins) || [];
    for (var i = 0; i < wp.length; i++) {
      if (held.permissions.indexOf(wp[i]) < 0) return false;
    }
    for (var j = 0; j < wo.length; j++) {
      if (held.origins.indexOf(wo[j]) >= 0) continue;
      if (held.origins.indexOf("<all_urls>") >= 0) continue;
      if (held.origins.indexOf("*://*/*") >= 0 && /^(https?|\*):\/\//.test(wo[j])) continue;
      return false;
    }
    return true;
  }

  // `tabs.executeScript` / `insertCSS` / `removeCSS`, run in THIS frame
  // on the browser process's behalf. The script runs in the page's main
  // world, like a content script here (no isolated world exists on this
  // path) and without the extension's `browser` object. `code` is tried
  // through indirect eval first because only eval yields the completion
  // value executeScript resolves with; a CSP that forbids eval falls back
  // to `fn`, the same code compiled as part of the command itself.
  function extExec(m) {
    var ok = true;
    var err = "";
    var result = null;
    try {
      if (typeof m.css === "string") {
        var attr = "data-sketerm-ext-css";
        if (m.remove) {
          var els = document.querySelectorAll("style[" + attr + "]");
          for (var i = 0; i < els.length; i++) {
            if (els[i].getAttribute(attr) === m.ext && els[i].textContent === m.css) {
              els[i].parentNode.removeChild(els[i]);
              break;
            }
          }
        } else {
          var s = document.createElement("style");
          s.setAttribute(attr, m.ext);
          s.textContent = m.css;
          (document.head || document.documentElement).appendChild(s);
        }
      } else {
        try {
          result = (0, eval)(String(m.code || ""));
        } catch (e) {
          var cspish = false;
          try {
            cspish = e instanceof EvalError || /Content Security Policy/i.test(String((e && e.message) || e));
          } catch (e2) {}
          if (!cspish || typeof m.fn !== "function") throw e;
          result = m.fn();
        }
      }
    } catch (e3) {
      ok = false;
      err = String((e3 && e3.message) || e3);
    }
    var out = null;
    try {
      out = result === undefined ? null : JSON.parse(JSON.stringify(result));
    } catch (e4) {
      out = null;
    }
    send({ op: "ext-exec-result", ext: m.ext, cap: m.cap, gid: m.gid, ok: ok, err: err, result: out });
  }

  // -- userscripts: the GM_* API ---------------------------------------
  //
  // The browser process hands each matching userscript over as an
  // OBJECT command whose `fn` is the script's source compiled as a
  // function body (CSP-safe: nothing is eval'd). Only the functions the
  // script `@grant`ed are passed; an ungranted GM_* name is undefined
  // inside it, so calling one fails loudly. `@grant none` gets GM_info
  // alone. Values are an inlined snapshot (the GM value API is
  // SYNCHRONOUS) and writes go back to the helper, which persists them.
  // This is the page's main world, like content scripts: a hostile page
  // can observe the objects the script builds; `@connect` bounds what
  // GM_xmlhttpRequest can reach even then.
  var usXhr = {};
  var usXhrSeq = 1;

  function usClone(v) {
    return v === undefined ? undefined : JSON.parse(JSON.stringify(v));
  }

  function usRun(m) {
    var grants = m.grants || [];
    function has(n) {
      var tail = n.slice(3).toLowerCase();
      for (var i = 0; i < grants.length; i++) {
        var g = String(grants[i]);
        if (g === n) return true;
        if ((g.indexOf("GM.") === 0 || g.indexOf("GM_") === 0) && g.slice(3).toLowerCase() === tail) return true;
      }
      return false;
    }
    var vals = m.values || {};
    var info = m.info || {};
    function call(msg) {
      msg.op = "us-call";
      msg.sid = m.sid;
      msg.cap = m.cap;
      send(msg);
    }
    var getValue = function (k, def) {
      return Object.prototype.hasOwnProperty.call(vals, k) ? usClone(vals[k]) : def;
    };
    var setValue = function (k, v) {
      vals[k] = usClone(v);
      call({ method: "setValue", key: String(k), value: v === undefined ? null : v });
    };
    var deleteValue = function (k) {
      delete vals[k];
      call({ method: "deleteValue", key: String(k) });
    };
    var listValues = function () {
      return Object.keys(vals);
    };
    var addStyle = function (css) {
      var s = document.createElement("style");
      s.textContent = String(css);
      (document.head || document.documentElement).appendChild(s);
      return s;
    };
    var xhr = function (d) {
      d = d || {};
      var req = usXhrSeq++;
      var url;
      try {
        url = String(new URL(d.url, location.href));
      } catch (e) {
        url = String(d.url);
      }
      usXhr[req] = d;
      call({ method: "xhr", req: req, url: url, xmethod: d.method || "GET",
        headers: d.headers || {}, data: d.data == null ? null : String(d.data) });
      return { abort: function () { delete usXhr[req]; } };
    };
    var GM = { info: info };
    if (has("GM_getValue")) GM.getValue = function (k, d) { return Promise.resolve(getValue(k, d)); };
    if (has("GM_setValue")) GM.setValue = function (k, v) { setValue(k, v); return Promise.resolve(); };
    if (has("GM_deleteValue")) GM.deleteValue = function (k) { deleteValue(k); return Promise.resolve(); };
    if (has("GM_listValues")) GM.listValues = function () { return Promise.resolve(listValues()); };
    if (has("GM_addStyle")) GM.addStyle = function (c) { return Promise.resolve(addStyle(c)); };
    if (has("GM_xmlhttpRequest")) {
      GM.xmlHttpRequest = function (d) {
        return new Promise(function (res, rej) {
          var dd = {};
          for (var k in d) dd[k] = d[k];
          dd.onload = function (r) { if (d.onload) d.onload(r); res(r); };
          dd.onerror = function (r) { if (d.onerror) d.onerror(r); rej(r); };
          xhr(dd);
        });
      };
    }
    function run() {
      try {
        m.fn(
          info,
          has("GM_getValue") ? getValue : undefined,
          has("GM_setValue") ? setValue : undefined,
          has("GM_deleteValue") ? deleteValue : undefined,
          has("GM_listValues") ? listValues : undefined,
          has("GM_addStyle") ? addStyle : undefined,
          has("GM_xmlhttpRequest") ? xhr : undefined,
          grants.length ? GM : { info: info },
          window
        );
      } catch (e) {
        try { console.error("[sketerm userscript]", m.name, e); } catch (e2) {}
      }
    }
    if (typeof m.fn !== "function") return;
    if (m.run === "start") run();
    else if (m.run === "idle") {
      if (document.readyState === "complete") run();
      else window.addEventListener("load", run);
    } else if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", run);
    else run();
  }

  function usXhrDone(m) {
    var d = usXhr[m.req];
    if (!d) return;
    delete usXhr[m.req];
    var r = {
      readyState: 4,
      status: m.status || 0,
      statusText: m.statusText || "",
      responseHeaders: m.headers || "",
      responseText: m.body || "",
      response: m.body || "",
      finalUrl: m.finalUrl || "",
      error: m.error || undefined
    };
    try {
      if (m.error) {
        if (d.onerror) d.onerror(r);
      } else {
        if (d.onreadystatechange) d.onreadystatechange(r);
        if (d.onload) d.onload(r);
      }
      if (d.onloadend) d.onloadend(r);
    } catch (e) {}
  }

  // A namespace event pushed from the browser process
  // (`webNavigation.on*`, ...).
  function extNsEvent(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) return;
    var api = extApiOf[m.ext];
    if (!api || !api[m.ns]) return;
    var ev = api[m.ns][m.ev];
    if (!ev || !ev._fns) return;
    fireAll(ev, m.args || []);
  }

  function addExtStubs(api, extId, ctx, manifestObj) {
    var actionNs = manifestObj.page_action ? "pageAction" : "browserAction";
    var action = {
      setIcon: function (d) { return extApiCall(extId, ctx.cap, actionNs, "setIcon", [d || {}]); },
      setTitle: function (d) { return extApiCall(extId, ctx.cap, actionNs, "setTitle", [d || {}]); },
      setPopup: function (d) { return extApiCall(extId, ctx.cap, actionNs, "setPopup", [d || {}]); },
      getPopup: function (d) { return extApiCall(extId, ctx.cap, actionNs, "getPopup", [d || {}]); },
      getTitle: function (d) { return extApiCall(extId, ctx.cap, actionNs, "getTitle", [d || {}]); },
      onClicked: extEvent()
    };
    if (manifestObj.browser_action) {
      action.setBadgeText = function (d) { return extApiCall(extId, ctx.cap, actionNs, "setBadgeText", [d || {}]); };
      action.setBadgeTextColor = function (d) { return extApiCall(extId, ctx.cap, actionNs, "setBadgeTextColor", [d || {}]); };
      action.setBadgeBackgroundColor = function (d) { return extApiCall(extId, ctx.cap, actionNs, "setBadgeBackgroundColor", [d || {}]); };
      action.getBadgeText = function (d) { return extApiCall(extId, ctx.cap, actionNs, "getBadgeText", [d || {}]); };
      action.enable = function (tabId) { return extApiCall(extId, ctx.cap, actionNs, "enable", tabId === undefined ? [] : [tabId]); };
      action.disable = function (tabId) { return extApiCall(extId, ctx.cap, actionNs, "disable", tabId === undefined ? [] : [tabId]); };
      action.isEnabled = function (d) { return extApiCall(extId, ctx.cap, actionNs, "isEnabled", d && d.tabId !== undefined ? [d.tabId] : []); };
      action.openPopup = function () { return extApiCall(extId, ctx.cap, actionNs, "openPopup", []); };
      api.browserAction = action;
    } else if (manifestObj.page_action) {
      action.show = function (tabId) { return extApiCall(extId, ctx.cap, "pageAction", "show", [tabId]); };
      action.hide = function (tabId) { return extApiCall(extId, ctx.cap, "pageAction", "hide", [tabId]); };
      api.pageAction = action;
    }

    // There is no extension context-menu surface in the client, so
    // `create` FAILS the way the spec reports a failed create: through
    // `runtime.lastError` inside its callback (and on the page console
    // via `ext-error`). It still returns the item id the spec promises,
    // so an extension that ignores the callback keeps running; it used
    // to return 0 and report success, which no caller could detect.
    var menuSeq = 1;
    var menus = {
      create: function (props, cb) {
        var id = props && props.id !== undefined ? props.id : menuSeq++;
        var msg = "menus.create is not supported: this browser has no extension context-menu surface";
        try {
          send({ op: "ext-error", ext: extId, cap: ctx.cap, msg: msg });
        } catch (e0) {}
        if (typeof cb === "function") {
          setTimeout(function () {
            api.runtime.lastError = { message: msg };
            try {
              cb();
            } catch (e1) {}
            api.runtime.lastError = null;
          }, 0);
        }
        return id;
      },
      update: unsupportedAsync("menus.update"),
      remove: unsupportedAsync("menus.remove"),
      removeAll: unsupportedAsync("menus.removeAll"),
      refresh: unsupportedAsync("menus.refresh"),
      onClicked: extEvent(),
      onShown: extEvent(),
      onHidden: extEvent(),
      ACTION_MENU_TOP_LEVEL_LIMIT: 6
    };
    api.menus = menus;
    api.contextMenus = menus;

    // Alarms: real, because they are pure timers and an extension that
    // schedules its housekeeping on them would otherwise never do it.
    var alarms = {};
    api.alarms = {
      create: function (name, info) {
        var n = typeof name === "string" ? name : "";
        var opts = (typeof name === "object" ? name : info) || {};
        var delay = opts.when ? Math.max(0, opts.when - Date.now())
          : (opts.delayInMinutes || opts.periodInMinutes || 0) * 60000;
        if (alarms[n]) clearTimeout(alarms[n].timer);
        var period = (opts.periodInMinutes || 0) * 60000;
        var fire = function () {
          fireAll(api.alarms.onAlarm, [{ name: n, scheduledTime: Date.now() }]);
          if (period > 0) alarms[n] = { timer: setTimeout(fire, period), period: period };
          else delete alarms[n];
        };
        alarms[n] = { timer: setTimeout(fire, delay || period || 60000), period: period };
      },
      clear: function (name) {
        var n = typeof name === "string" ? name : "";
        if (alarms[n]) {
          clearTimeout(alarms[n].timer);
          delete alarms[n];
        }
        return Promise.resolve(true);
      },
      clearAll: function () {
        for (var k in alarms) clearTimeout(alarms[k].timer);
        alarms = {};
        return Promise.resolve(true);
      },
      get: unsupportedAsync("alarms.get"),
      getAll: unsupportedAsync("alarms.getAll"),
      onAlarm: extEvent()
    };

    api.windows = {
      WINDOW_ID_NONE: -1,
      WINDOW_ID_CURRENT: -2,
      // Read from the client's mirrored tab table (`webext_tabs`).
      get: function (id, info) {
        return extApiCall(extId, ctx.cap, "windows", "get", [id, info || {}]);
      },
      getCurrent: function (info) {
        return extApiCall(extId, ctx.cap, "windows", "getLastFocused", [info || {}]);
      },
      getLastFocused: function (info) {
        return extApiCall(extId, ctx.cap, "windows", "getLastFocused", [info || {}]);
      },
      getAll: function (info) {
        return extApiCall(extId, ctx.cap, "windows", "getAll", [info || {}]);
      },
      // Creating, moving and closing windows is the client's; no frame
      // hands it over, so these reject naming the API.
      create: unsupportedAsync("windows.create"),
      update: unsupportedAsync("windows.update"),
      remove: unsupportedAsync("windows.remove"),
      onCreated: extEvent(),
      onRemoved: extEvent(),
      onFocusChanged: extEvent()
    };

    // webNavigation: real, pushed by the browser process from the
    // engine's load handler (`ext-ns-event`) to extensions holding the
    // `webNavigation` permission. The three events the engine gives no
    // hook for report themselves on registration instead of lying.
    function navUnsupported(name) {
      var ev = extEvent();
      var add = ev.addListener;
      ev.addListener = function (fn) {
        add(fn);
        try {
          send({ op: "ext-error", ext: extId, cap: ctx.cap,
            msg: "webNavigation." + name + " is not supported: this listener will never be called" });
        } catch (e) {}
      };
      return ev;
    }
    api.webNavigation = {
      getFrame: function (d) {
        return extApiCall(extId, ctx.cap, "webNavigation", "getFrame", [d || {}]);
      },
      getAllFrames: function (d) {
        return extApiCall(extId, ctx.cap, "webNavigation", "getAllFrames", [d || {}]);
      },
      onBeforeNavigate: extEvent(),
      onCommitted: extEvent(),
      onDOMContentLoaded: extEvent(),
      onCompleted: extEvent(),
      onErrorOccurred: extEvent(),
      onCreatedNavigationTarget: navUnsupported("onCreatedNavigationTarget"),
      onHistoryStateUpdated: navUnsupported("onHistoryStateUpdated"),
      onReferenceFragmentUpdated: navUnsupported("onReferenceFragmentUpdated")
    };

    // No notification surface reaches the client: create/clear reject
    // naming the API; `getAll` truthfully has nothing to list.
    api.notifications = {
      create: unsupportedAsync("notifications.create"),
      clear: unsupportedAsync("notifications.clear"),
      getAll: function () {
        return Promise.resolve({});
      },
      onClicked: extEvent(),
      onClosed: extEvent(),
      onButtonClicked: extEvent()
    };

    // The manifest's commands, each with the shortcut the spec uses
    // for "not assigned": the empty string. Nothing binds them to a
    // key, so `onCommand` never fires — which `shortcut: ""` states.
    api.commands = {
      getAll: function () {
        var out = [];
        var cmds = manifestObj.commands || {};
        for (var name in cmds) {
          var c = cmds[name] || {};
          out.push({ name: name, description: c.description || "", shortcut: "" });
        }
        return Promise.resolve(out);
      },
      onCommand: extEvent()
    };

    var held = extPermissionSets(manifestObj);
    api.permissions = {
      contains: function (want) {
        return Promise.resolve(extPermissionsContain(held, want));
      },
      getAll: function () {
        return Promise.resolve({ permissions: held.permissions.slice(), origins: held.origins.slice() });
      },
      // Granting at runtime needs a prompt this browser does not have:
      // already-held permissions resolve true, anything else REJECTS.
      request: function (want) {
        if (extPermissionsContain(held, want)) return Promise.resolve(true);
        return Promise.reject(new Error("permissions.request: this browser cannot grant optional permissions at runtime"));
      },
      remove: function (want) {
        var wp = (want && want.permissions) || [];
        var wo = (want && want.origins) || [];
        if (wp.length === 0 && wo.length === 0) return Promise.resolve(false);
        return Promise.reject(new Error("permissions.remove: required permissions cannot be removed"));
      },
      onAdded: extEvent(),
      onRemoved: extEvent()
    };

    api.extension = {
      getURL: api.runtime.getURL,
      getViews: function () {
        return [];
      },
      isAllowedFileSchemeAccess: unsupportedAsync("extension.isAllowedFileSchemeAccess"),
      inIncognitoContext: false
    };

    // `storage.session` is a real in-memory store — cheap, and an
    // extension that keeps its hot state there otherwise loses it on
    // every write. `sync` and `managed` stay ABSENT on purpose: an
    // extension feature-detects them and degrades, and a stub that
    // silently drops synced settings would be worse than neither.
    var session = {};
    api.storage.session = {
      get: function (keys) {
        var out = {};
        if (keys === undefined || keys === null) {
          for (var k in session) out[k] = session[k];
        } else if (typeof keys === "string") {
          if (keys in session) out[keys] = session[keys];
        } else if (keys && keys.length !== undefined) {
          for (var i = 0; i < keys.length; i++) {
            if (keys[i] in session) out[keys[i]] = session[keys[i]];
          }
        } else if (keys) {
          for (var d in keys) out[d] = (d in session) ? session[d] : keys[d];
        }
        return Promise.resolve(out);
      },
      set: function (obj) {
        for (var k2 in obj) session[k2] = obj[k2];
        return Promise.resolve();
      },
      remove: function (keys) {
        var list = typeof keys === "string" ? [keys] : (keys || []);
        for (var i2 = 0; i2 < list.length; i2++) delete session[list[i2]];
        return Promise.resolve();
      },
      clear: function () {
        session = {};
        return Promise.resolve();
      },
      onChanged: extEvent()
    };

    api.runtime.getPlatformInfo = function () { return Promise.resolve({ os: "linux", arch: "x86-64" }); };
    api.runtime.getBrowserInfo = function () { return Promise.resolve({
      name: "sketerm", vendor: "sketerm", version: "1.0", buildID: "0"
    }); };
    api.runtime.setUninstallURL = unsupportedAsync("runtime.setUninstallURL");
    api.runtime.openOptionsPage = unsupportedAsync("runtime.openOptionsPage");
    // REAL, not a stub: an extension that asks to restart and is not
    // restarted simply stops. uBO's first run ends on this call.
    api.runtime.reload = function () {
        return extApiCall(extId, ctx.cap, "runtime", "reload", []);
    };
    api.runtime.onInstalled = extEvent();
    api.runtime.onStartup = extEvent();
    api.runtime.onSuspend = extEvent();
    api.runtime.onUpdateAvailable = extEvent();
    api.runtime.onConnectExternal = extEvent();
    api.runtime.onMessageExternal = extEvent();


  }

  // `$1`..`$9` and `$name$` expansion. Named placeholders resolve to
  // their `content` FIRST, then every numbered marker resolves once —
  // doing it the other way round would let a substitution's own text be
  // re-read as a placeholder.
  function extExpandMessage(message, placeholders, subs) {
    var list = [];
    if (typeof subs === "string") list = [subs];
    else if (subs && subs.length) {
      for (var i = 0; i < subs.length; i++) list.push(String(subs[i]));
    }
    var named = String(message).replace(/\$([A-Za-z0-9_@]+)\$/g, function (whole, name) {
      if (!placeholders) return "";
      var lower = String(name).toLowerCase();
      for (var k in placeholders) {
        if (String(k).toLowerCase() !== lower) continue;
        var p = placeholders[k];
        return (p && typeof p.content === "string") ? p.content : "";
      }
      return "";
    });
    return named.replace(/\$(\$|[1-9])/g, function (whole, d) {
      if (d === "$") return "$";
      var idx = Number(d) - 1;
      return idx < list.length ? list[idx] : "";
    });
  }

  // -- runtime.connect Ports --------------------------------------------
  //
  // Every content script of uBlock Origin and Violentmonkey opens one as
  // its first act and TEARS ITSELF DOWN if it throws
  // (`vAPI.shutdown.exec()`), so "no Port API" is not a missing feature
  // to those extensions, it is a fatal one.
  //
  // The browser process mints the global id, because only it can see
  // both ends. A Port is therefore usable IMMEDIATELY but not yet
  // numbered: posts before the id arrives queue in `pre`, and are
  // flushed in order once `ext-port-open` lands. Firefox has the same
  // observable behaviour (a Port is returned synchronously and delivery
  // is asynchronous), so nothing here is a workaround for the delay.
  var extPortSeq = 1;

  function makePort(extId, ctx, name, sender) {
    var port = {
      name: name || "",
      sender: sender || null,
      gid: 0,
      pre: [],
      dead: false,
      onMessage: extEvent(),
      onDisconnect: extEvent(),
      postMessage: function (msg) {
        if (port.dead) return;
        if (!port.gid) {
          port.pre.push(msg);
          return;
        }
        send({ op: "ext-port-msg", ext: extId, cap: ctx.cap, gid: port.gid, msg: msg === undefined ? null : msg });
      },
      disconnect: function () {
        if (port.dead) return;
        port.dead = true;
        if (port.gid) {
          delete ctx.ports[port.gid];
          send({ op: "ext-port-close", ext: extId, cap: ctx.cap, gid: port.gid });
        }
      }
    };
    return port;
  }

  function extConnect(extId, ctx, name) {
    var lid = extPortSeq++;
    var port = makePort(extId, ctx, name, null);
    ctx.pending_ports[lid] = port;
    send({ op: "ext-connect", ext: extId, cap: ctx.cap, lid: lid, name: name || "" });
    return port;
  }

  /// The browser process numbered a port we opened: flush anything the
  /// caller already posted, in order.
  function extPortOpen(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) return;
    var port = ctx.pending_ports[m.lid];
    if (!port) return;
    delete ctx.pending_ports[m.lid];
    if (!m.gid) {
      // Nothing on the other end. MV2 answers that with an immediate
      // onDisconnect rather than a hang.
      port.dead = true;
      fireAll(port.onDisconnect, [port]);
      return;
    }
    port.gid = m.gid;
    ctx.ports[m.gid] = port;
    var queued = port.pre;
    port.pre = [];
    for (var i = 0; i < queued.length; i++) {
      send({ op: "ext-port-msg", ext: m.ext, cap: ctx.cap, gid: m.gid, msg: queued[i] === undefined ? null : queued[i] });
    }
  }

  /// Somebody connected TO this frame: build the receiving Port and hand
  /// it to `runtime.onConnect`.
  function extPortIncoming(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) {
      return;
    }
    var port = makePort(m.ext, ctx, m.name || "", m.sender || null);
    port.gid = m.gid;
    ctx.ports[m.gid] = port;
    fireAll(ctx.connect, [port]);
  }

  function extPortRecv(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) return;
    var port = ctx.ports[m.gid];
    if (!port) return;
    fireAll(port.onMessage, [m.msg, port]);
  }

  function extPortClosed(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) return;
    var port = ctx.ports[m.gid];
    if (!port) return;
    delete ctx.ports[m.gid];
    port.dead = true;
    fireAll(port.onDisconnect, [port]);
  }

  function fireAll(ev, args) {
    var fns = ev._fns.slice();
    for (var i = 0; i < fns.length; i++) {
      try {
        fns[i].apply(null, args);
      } catch (e) {}
    }
  }

  /// A `tabs.on*` event pushed from the browser process.
  function extTabEvent(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap || !ctx.tabs) return;
    var ev = ctx.tabs[m.ev];
    if (!ev) return;
    fireAll(ev, m.args || []);
  }

  function extActionClicked(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) return;
    var api = extApiOf[m.ext];
    if (!api) return;
    var action = api.browserAction || api.pageAction;
    if (!action) return;
    fireAll(action.onClicked, [m.tab || {}]);
  }

  // A PRIVILEGED `ext-inject` may publish `browser`/`chrome` as real
  // globals on this document, which is what an extension page
  // (background, popup, options) needs before its own first statement
  // runs. Content scripts must not get them: this is the page's main
  // world, and a page holding `browser` would reach the extension's
  // storage.local. Commands arrive only from the browser process, and
  // the bootstrap event only in the extension's own document, so `priv`
  // needs no authentication beyond the origin match below.
  function extPrivileged(m) {
    if (m.priv !== true) return false;
    try {
      var u = new URL(m.base || "");
      return location.protocol === "sketerm-extension:" &&
        u.protocol === "sketerm-extension:" && location.host === u.host;
    } catch (e) {
      return false;
    }
  }

  // The extension API bootstrap (`buildExtBootstrap` in
  // cefhost/webext.zig) is a classic script spliced ahead of every
  // author script of an extension document, and must hand its
  // privileged `ext-inject` over SYNCHRONOUSLY, before the author's
  // first statement. With no global to call it dispatches this event:
  // heard only in an extension document, and only ONCE, so by the time
  // any author script runs the listener is gone and a forged event
  // reaches nothing.
  function extBootListen() {
    if (location.protocol !== "sketerm-extension:") return;
    var name = "sketerm-ext-boot";
    function onBoot(e) {
      window.removeEventListener(name, onBoot, true);
      var m;
      try {
        m = parseJson(e.detail);
      } catch (x) {
        return;
      }
      if (m && m.op === "ext-inject" && m.priv === true) extInject(m);
    }
    window.addEventListener(name, onBoot, true);
  }

  // Says when this document of the extension can take messages: once its
  // scripts have run, for they add the listeners. Not at the load event,
  // which waits for every image and frame. A script that never arrives holds
  // DOMContentLoaded back for ever, so after 5 s a listener is enough, and
  // after 10 s nothing is waited for. Runs before every author script, so
  // these are the original functions and this listener is the first.
  function extTellReady(extId, cap) {
    var told = false;
    var looks = 0;
    function tell() {
      if (told) return;
      told = true;
      send({ op: "ext-ready", ext: extId, cap: cap });
    }
    function look() {
      var ctx = extCtx[extId];
      if (++looks > 1 || (ctx && ctx.listeners._fns.length)) tell();
      else setTimeout(look, 5000);
    }
    if (document.readyState !== "loading") return tell();
    window.addEventListener("DOMContentLoaded", tell, true);
    setTimeout(look, 5000);
  }

  function extInject(m) {
    // The scripts this runs are handed `api`, a live `browser.*` bound
    // to `m.ext`, so whoever chooses the script text holds that
    // extension's authority. That is why the command handler must stay
    // unreachable from page script: when it was a discoverable
    // `window` property, any page could post
    // `{op:"ext-inject",ext:"uBlock0@raymondhill.net",scripts:[...]}`.
    var extId = m.ext;
    if (typeof m.cap !== "string" || m.cap.length !== 32) return;
    if (m.dbg) extDebug = true;
    if (typeof m.uilang === "string" && m.uilang) extUiLanguage = m.uilang;
    if (m.css) {
      for (var i = 0; i < m.css.length; i++) {
        try {
          var style = document.createElement("style");
          style.textContent = m.css[i];
          (document.head || document.documentElement).appendChild(style);
        } catch (e) {}
      }
    }
    var privileged = extPrivileged(m);
    if (privileged) extTellReady(extId, m.cap);
    if (!m.scripts || !m.scripts.length) {
      // A background page with no scripts to run here, or css-only
      // content: still register the ctx so messages can be delivered.
      var api0 = extCtx[extId] && extCtx[extId].cap === m.cap
        ? extApiOf[extId]
        : makeBrowser(extId, m.cap, m.base || "", m.manifest || {}, m.messages || null);
      if (privileged) publishGlobals(api0);
      return;
    }
    var api = extCtx[extId] && extCtx[extId].cap === m.cap
      ? extApiOf[extId]
      : makeBrowser(extId, m.cap, m.base || "", m.manifest || {}, m.messages || null);
    if (privileged) publishGlobals(api);
    for (var j = 0; j < m.scripts.length; j++) {
      try {
        var fn = new Function("browser", "chrome", "self", m.scripts[j]);
        fn(api, api, api);
      } catch (e2) {
        try {
          send({ op: "ext-error", ext: extId, cap: m.cap, msg: String(e2 && e2.message || e2) });
        } catch (e3) {}
      }
    }
  }

  function extRevoke(m) {
    if (typeof m.cap !== "string") return;
    invalidateExtContext(m.ext, m.cap, m.reason || "extension context was revoked");
  }

  // `browser` and `chrome` as real globals, for a document that IS the
  // extension. An author script says `browser.runtime.getManifest()` at
  // top level and there is no closure to hand it one.
  function publishGlobals(api) {
    if (!api) return;
    try {
      if (!window.browser) window.browser = api;
    } catch (e) {}
    try {
      if (!window.chrome) window.chrome = api;
    } catch (e2) {}
  }

  // A runtime message routed to THIS frame's listeners (the background
  // receives a content script's sendMessage this way). A listener may
  // return a value, a Promise, or call the sendResponse callback; the
  // first defined response wins and is posted back under `gid`.
  function extDeliver(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) {
      return;
    }
    var fns = ctx.listeners._fns.slice();
    var answered = false;
    function respond(resp) {
      if (answered) return;
      answered = true;
      send({ op: "ext-reply", ext: m.ext, cap: ctx.cap, gid: m.gid, resp: resp === undefined ? null : resp });
    }
    var sender = m.sender || {};
    for (var i = 0; i < fns.length; i++) {
      var r;
      try {
        r = fns[i](m.msg, sender, respond);
      } catch (e) {
        continue;
      }
      if (r && typeof r.then === "function") {
        r.then(respond, function () {
          respond(null);
        });
        return;
      }
      if (r !== undefined && r !== true) {
        respond(r);
        return;
      }
      // `true` means the listener will call respond asynchronously; keep
      // waiting for it rather than answering now.
      if (r === true) return;
    }
    if (!answered) respond(null);
  }

  function extResult(m) {
    var pending = extPending[m.req];
    if (extDebug) {
      try {
        console.log("SKEXT result#" + m.req + " ok=" + m.ok + " pending=" + !!pending +
          " " + JSON.stringify(m.result).slice(0, 160));
      } catch (e) {}
    }
    if (!pending || pending.ext !== m.ext || pending.cap !== m.cap) return;
    delete extPending[m.req];
    if (m.ok === false) {
      var message = typeof m.result === "string" && m.result ? m.result : "extension API call failed";
      pending.reject(new Error(message));
    } else {
      pending.resolve(m.result);
    }
  }

  function extChanged(m) {
    var ctx = extCtx[m.ext];
    if (!ctx || ctx.cap !== m.cap) return;
    var fns = ctx.changed._fns.slice();
    for (var i = 0; i < fns.length; i++) {
      try {
        fns[i](m.changes || {}, m.area || "local");
      } catch (e) {}
    }
  }

  // -- command entry point ---------------------------------------------

  function handle(json, navgen) {
    if (typeof navgen === "number" && navgen > 0) NAVGEN = navgen;
    var m;
    // An object command is the CSP lane: code the browser process could
    // not ship as data (eval() is blocked) arrives pre-compiled as a
    // function literal inside the command itself. Same authority as the
    // string form.
    if (json !== null && typeof json === "object") {
      m = json;
    } else {
      try {
        m = parseJson(json);
      } catch (e) {
        return;
      }
    }
    switch (m.op) {
      case "snapshot":
        if (typeof m.detail === "number") detail = m.detail;
        snapshot(m.req || 0);
        break;
      case "observe":
        observe(!!m.on);
        break;
      case "current":
        if (typeof m.detail === "number") detail = m.detail;
        current(m.req, m.walk);
        break;
      case "locate":
        whenPainted(function () {
          rectReply(m.req, elFor(m.eid), !!m.click);
        });
        break;
      case "act":
        afterPress(function () {
          act(m.req, m.eid, m.action);
        });
        break;
      case "setvalue":
        afterPress(function () {
          setValue(m.req, m.eid, m.arg || "");
        });
        break;
      case "commit":
        commitValue(m.req, m.eid, m.want || "");
        break;
      case "expand":
        expand(m.req, m.eid, m.off || 0, m.len || 4096);
        break;
      case "read":
        read(m.req, !!m.ids);
        break;
      case "review":
        try { send({ op: "review", req: m.req, result: review(m.options) }); }
        catch (e) { send({ op: "review", req: m.req, error: String(e.message || e).slice(0, 240) }); }
        break;
      case "page":
        var pr;
        try {
          pr = pageRead(m.options);
        } catch (e) {
          pr = { error: String((e && e.message) || e).slice(0, 240), code: "failed" };
        }
        pr.op = "page";
        pr.req = m.req;
        send(pr);
        break;
      case "pickoption":
        pickOption(m.req, m.arg || "", m.timeout || 4000);
        break;
      case "chosen":
        controlState(m.req, m.eid);
        break;
      case "eval":
        evaluate(m.req, String(m.code || ""), !!m.await, m.timeout || 10000, m.fn, evalLimits(m.maxstr, m.whole));
        break;
      case "evalprobe":
        // Sent right after a CSP-spliced eval: scripts run in order, so
        // a request evaluate() never saw means the spliced script did
        // not PARSE - under CSP only a single expression can be
        // compiled this way, and a statement list dies silently.
        if (!evalSeen[m.req])
          sendEvalErr(
            m.req,
            new Error("the code did not compile as one expression"),
            "this page's CSP blocks eval(), so only a single JavaScript EXPRESSION can run; wrap statements in (()=>{ ... })() (a returned promise is awaited)"
          );
        break;
      case "ext-inject":
        extInject(m);
        break;
      case "ext-revoke":
        extRevoke(m);
        break;
      case "ext-message":
        extDeliver(m);
        break;
      case "ext-wreq":
        extWebRequest(m);
        break;
      case "ext-result":
        extResult(m);
        break;
      case "ext-changed":
        extChanged(m);
        break;
      case "ext-port-open":
        extPortOpen(m);
        break;
      case "ext-port-incoming":
        extPortIncoming(m);
        break;
      case "ext-port-recv":
        extPortRecv(m);
        break;
      case "ext-port-closed":
        extPortClosed(m);
        break;
      case "ext-tab-event":
        extTabEvent(m);
        break;
      case "ext-ns-event":
        extNsEvent(m);
        break;
      case "ext-exec":
        extExec(m);
        break;
      case "us-run":
        usRun(m);
        break;
      case "us-xhr":
        usXhrDone(m);
        break;
      case "ext-action-clicked":
        extActionClicked(m);
        break;
      default:
        break;
    }
  }

  extBootListen();
  return handle;
})
