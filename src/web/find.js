// Brings the match of a search on screen, which the engine does not do for a
// windowless page. `fx`, `fy`: its middle, as a share of the view, also when
// it lies outside. `text`: what was searched for.
//
// Only the place is known, not the element: something else that scrolls may
// reach over it. So a scroll is kept when the text is at that place then.
((fx, fy, text) => {
  let x = fx * innerWidth, y = fy * innerHeight;
  const want = text.toLowerCase();
  const seen = () => {
    if (x < 0 || y < 0 || x >= innerWidth || y >= innerHeight) return false;
    const at = document.caretRangeFromPoint(x, y);
    const node = at && at.startContainer;
    return !!node && node.nodeType == 3 &&
      node.data.slice(Math.max(0, at.startOffset - want.length), at.startOffset + want.length).toLowerCase().includes(want);
  };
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
  const page = document.scrollingElement || document.documentElement;
  // Not under a bar at the top or the bottom either.
  const intoPage = () => into(page, 0, innerHeight * .1, innerWidth, innerHeight * .8);
  const back = () => {
    for (const [el, was] of undo.splice(0).reverse()) el.scrollTo({left: was[0], top: was[1], behavior: 'instant'});
    x = fx * innerWidth;
    y = fy * innerHeight;
  };

  if (seen()) return;
  intoPage();
  if (seen()) return;
  back();
  const scrolls = el => el != page && (el.scrollHeight > el.clientHeight || el.scrollWidth > el.clientWidth) &&
    /auto|scroll|hidden/.test(getComputedStyle(el).overflow);
  const holds = el => {
    const box = el.getBoundingClientRect(), left = box.left - el.scrollLeft, top = box.top - el.scrollTop;
    return x >= left && x < left + el.scrollWidth && y >= top && y < top + el.scrollHeight;
  };
  // The innermost come last in the document.
  for (const inner of [...document.querySelectorAll('*')].filter(el => scrolls(el) && holds(el)).reverse().slice(0, 20)) {
    for (let el = inner; el; el = el.parentElement) {
      if (!scrolls(el)) continue;
      const box = el.getBoundingClientRect();
      into(el, box.left + el.clientLeft, box.top + el.clientTop, el.clientWidth, el.clientHeight);
    }
    intoPage();
    if (seen()) return;
    back();
  }
  intoPage();
})
