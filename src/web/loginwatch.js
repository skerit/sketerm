// Runs in a world of its own: the page sees neither this nor `sketermLogin`.
// Says which login somebody sends, when a form goes, on Enter and on a click
// on a button: {u, p}. Then {gone: 1} once the password's field has left the
// page, which is what a login that worked without a new page looks like.
(() => {
  let typed = null, timer = 0;
  const say = what => sketermLogin(JSON.stringify({at: location.origin, ...what}));
  const is = (el, what) => what.test(el.autocomplete);

  const watch = field => {
    let left = 40;
    clearInterval(timer);
    timer = setInterval(() => {
      const gone = !field.isConnected || !field.checkVisibility({visibilityProperty: true});
      if (gone) say({gone: 1});
      if (gone || !--left) clearInterval(timer);
    }, 500);
  };

  const sent = () => {
    if (!typed || !typed.value) return;
    const all = [...(typed.form || typed.getRootNode()).querySelectorAll('input')];
    const secrets = all.filter(el => (el.type == 'password' || el == typed) && el.value && !is(el, /cc-|one-time-code/));
    if (!secrets.length) return;
    // Old, new and new again, or the new one twice.
    const password = secrets.find(el => is(el, /new-password/)) ||
      secrets.find((el, i) => i && el.value == secrets[i - 1].value) || secrets.at(-1);
    const before = all.slice(0, all.indexOf(secrets[0])).filter(el => el.value);
    const shown = before.filter(el => /^(text|email|tel)$/.test(el.type));
    const user = before.findLast(el => is(el, /username|email/)) ||
      shown.findLast(el => /user|login|e-?mail|account/i.test(el.name + ' ' + el.id)) || shown.at(-1);
    say({u: user ? user.value : '', p: password.value});
    watch(typed);
  };

  const button = 'button,input[type=submit],input[type=button],input[type=image],[role=button],a:not([href]),a[href^="#"],a[href^="javascript:"]';
  addEventListener('input', e => {
    const el = e.composedPath()[0];
    if (e.isTrusted && el.localName == 'input' && el.type == 'password') typed = el;
  }, true);
  addEventListener('submit', e => e.isTrusted && sent(), true);
  addEventListener('keydown', e => e.isTrusted && e.key == 'Enter' && !e.isComposing && sent(), true);
  addEventListener('click', e => e.isTrusted && e.composedPath().some(n => n.matches && n.matches(button)) && sent(), true);
})()
