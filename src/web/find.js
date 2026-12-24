// Brings the match of a search on screen. `text`: what was searched for.
// `at`, `count`: which match of how many. `fx`, `fy`: the middle of its
// place, as a share of the view, also when it lies outside.
//
// The engine scrolls a windowless page to its match at times, and at times
// not, and the place it tells is from before that. So the match is counted
// out in the page's own text; only when that has another number of matches
// (one in a frame or a field) the place is all there is to go by.
((fx, fy, text, at, count) => {
  const page = document.scrollingElement || document.documentElement;
  const fold = s => s.toLowerCase().replace(/\s/g, ' ');
  const want = fold(text);
  let x = fx * innerWidth, y = fy * innerHeight;

  const scrolls = el => el != page && (el.scrollHeight > el.clientHeight || el.scrollWidth > el.clientWidth) &&
    /auto|scroll|hidden/.test(getComputedStyle(el).overflow);
  const undo = [];
  // Centre the place in `el`, when it is outside `el`'s box.
  const into = (el, left, top, width, height) => {
    const dx = x < left || x >= left + width ? x - left - width / 2 : 0;
    const dy = y < top || y >= top + height ? y - top - height / 2 : 0;
    if (!dx && !dy) return;
    const was = [el.scrollLeft, el.scrollTop];
    el.scrollTo({left: was[0] + dx, top: was[1] + dy, behavior: 'instant'});
    undo.push([el, was]);
    x -= el.scrollLeft - was[0];
    y -= el.scrollTop - was[1];
  };
  // Not under a bar at the top or the bottom either.
  const intoPage = () => into(page, 0, innerHeight * .1, innerWidth, innerHeight * .8);
  const intoAll = inner => {
    for (let el = inner; el; el = el.parentElement || (el.getRootNode() || {}).host) {
      if (!scrolls(el)) continue;
      const box = el.getBoundingClientRect();
      into(el, box.left + el.clientLeft, box.top + el.clientTop, el.clientWidth, el.clientHeight);
    }
    intoPage();
  };

  // The element whose text runs on without a break around `node`.
  const blocks = new Map();
  const blockOf = node => {
    const el = node.parentElement;
    let block = blocks.get(el);
    if (!block) {
      for (block = el; block.parentElement && getComputedStyle(block).display == 'inline';) block = block.parentElement;
      blocks.set(el, block);
    }
    return block;
  };
  // Every match, each in one text, or in a run of them that `joined` allows.
  const matches = joined => {
    const found = [];
    let run = [], data = '', block = null;
    const search = () => {
      const all = fold(data);
      if (all.length == data.length) for (let i = all.indexOf(want); i >= 0; i = all.indexOf(want, i + want.length)) {
        const range = document.createRange();
        const spot = (at, end) => {
          for (const [node, from] of run) if (at < from + node.data.length + end) return [node, at - from];
        };
        range.setStart(...spot(i, 0));
        range.setEnd(...spot(i + want.length, 1));
        // What nobody sees is no match.
        if (range.getClientRects().length && getComputedStyle(range.startContainer.parentElement).visibility == 'visible') found.push(range);
      }
      run = [];
      data = '';
    };
    const walk = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT);
    let n = 0;
    for (let node; (node = walk.nextNode()) && found.length <= 5000;) {
      if (joined && ++n > 20000) return [];
      const own = joined ? blockOf(node) : node;
      if (own != block) search();
      block = own;
      run.push([node, data.length]);
      data += node.data;
    }
    search();
    return found;
  };
  let found = matches(false);
  if (found.length != count) found = matches(true);
  if (found.length == count && at <= count) {
    const place = found[at - 1].getClientRects()[0];
    x = place.left + place.width / 2;
    y = place.top + place.height / 2;
    return intoAll(found[at - 1].startContainer.parentElement);
  }

  // By the place: a scroll is kept when the text is there then, for something
  // else that scrolls may reach over it.
  const seen = () => {
    if (x < 0 || y < 0 || x >= innerWidth || y >= innerHeight) return false;
    const spot = document.caretRangeFromPoint(x, y);
    const node = spot && spot.startContainer;
    if (!node || node.nodeType != 3) return false;
    const block = blockOf(node);
    spot.setStart(block, 0);
    const before = spot.toString().length;
    return fold(block.textContent.slice(Math.max(0, before - want.length), before + want.length)).includes(want);
  };
  const back = () => {
    for (const [el, was] of undo.splice(0).reverse()) el.scrollTo({left: was[0], top: was[1], behavior: 'instant'});
    x = fx * innerWidth;
    y = fy * innerHeight;
  };
  if (seen()) return;
  intoPage();
  if (seen()) return;
  back();
  const holds = el => {
    const box = el.getBoundingClientRect(), left = box.left - el.scrollLeft, top = box.top - el.scrollTop;
    return x >= left && x < left + el.scrollWidth && y >= top && y < top + el.scrollHeight;
  };
  // The innermost come last in the document.
  for (const inner of [...document.querySelectorAll('*')].filter(el => scrolls(el) && holds(el)).reverse().slice(0, 20)) {
    intoAll(inner);
    if (seen()) return;
    back();
  }
  // The engine was there first: then the text is in view, in that column.
  for (y = 2; y < innerHeight; y += 4) if (seen()) return;
  back();
  intoPage();
})
