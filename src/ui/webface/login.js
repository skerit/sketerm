// Puts the cursor into a field of the page's login form, its text selected;
// the browser then types. `step` is the field wanted: "user", which is the
// password when the form has no user name and the one-time code when it asks
// for nothing else, "password" or "code". `typed` is the name just typed, or
// how long the password is: keys are slower than this script, and those on
// their way must not land in the next field.
//
// Answers "ORIGIN user", "ORIGIN password", "ORIGIN code", "ORIGIN frame" when
// the cursor is in a frame of another site, which stays closed, or "ORIGIN ".
async (step, typed) => {
  const fields = [];
  const walk = root => {
    for (const el of root.querySelectorAll('*')) {
      if (el.localName == 'input' && !el.disabled && !el.readOnly && el.checkVisibility({visibilityProperty: true})) fields.push(el);
      if (el.shadowRoot) walk(el.shadowRoot);
      if (el.localName == 'iframe' && el.contentDocument) walk(el.contentDocument);
    }
  };
  const within = el => el.shadowRoot ? el.shadowRoot.activeElement : el.localName == 'iframe' && el.contentDocument ? el.contentDocument.activeElement : null;
  const cursor = () => {
    let el = document.activeElement;
    for (let next; el && (next = within(el)); ) el = next;
    return el;
  };
  const says = what => location.origin + ' ' + what;

  const at = cursor();
  // A field that writes the name its own way never holds it as typed.
  const missing = () => typeof typed == 'number' ? at.value.length != typed : at.value != typed;
  for (const until = performance.now() + 1000; typed && at && missing() && performance.now() < until; )
    await new Promise(done => setTimeout(done, 20));

  walk(document);
  const calls = (el, what) => what.test(el.autocomplete + ' ' + el.name + ' ' + el.id);
  const isCode = el => /one-time-code/.test(el.autocomplete) || /^(text|tel|number)$/.test(el.type) &&
    calls(el, /otp|2fa|mfa|two.?factor|one.?time|(auth\w*|verif\w*|security|login|access).?code/i);
  const isUser = el => /^(text|email|tel)$/.test(el.type) && !isCode(el);
  const code = fields.find(el => el == at && isCode(el)) || fields.find(isCode);
  const passwords = fields.filter(el => el.type == 'password' && !isCode(el));
  const password = passwords.find(el => el == at) || passwords.find(el => at && at.form && el.form == at.form) ||
    passwords.find(el => !calls(el, /new-password/i)) || passwords[0];
  let user;
  if (password) {
    const before = fields.slice(0, fields.indexOf(password)).filter(el => isUser(el) && el.form == password.form);
    user = before.findLast(el => calls(el, /username/i)) || before.pop();
  } else {
    // A site that asks for the name first, and for the password after it.
    user = fields.find(el => el == at && isUser(el)) || fields.find(el => isUser(el) && calls(el, /user|login|e-?mail|account/i));
  }
  const field = step == 'code' ? code : step == 'password' ? password : password ? user || password : code || user;
  if (!field) return says(at && at.localName == 'iframe' ? 'frame' : '');
  field.focus();
  field.select();
  return says(cursor() != field ? '' : field == password ? 'password' : field == code ? 'code' : 'user');
}
