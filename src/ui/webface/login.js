// Puts the cursor into a field of the page's login form, its text selected;
// the browser then types. `step` is the field wanted: "user", which is the
// password when the form has no user name, or "password". `typed` is the name
// just typed: keys are slower than this script, and those on their way must
// not land in the next field.
//
// Answers "ORIGIN user", "ORIGIN password", "ORIGIN frame" when the cursor is
// in a frame of another site, which stays closed, or "ORIGIN ".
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
  for (const until = performance.now() + 1000; typed && at && at.value != typed && performance.now() < until; )
    await new Promise(done => setTimeout(done, 20));

  walk(document);
  const isUser = el => /^(text|email|tel)$/.test(el.type);
  const calls = (el, what) => what.test(el.autocomplete + ' ' + el.name + ' ' + el.id);
  const passwords = fields.filter(el => el.type == 'password');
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
  const field = step == 'user' && user || password;
  if (!field) return says(at && at.localName == 'iframe' ? 'frame' : '');
  field.focus();
  field.select();
  return says(cursor() != field ? '' : field == password ? 'password' : 'user');
}
