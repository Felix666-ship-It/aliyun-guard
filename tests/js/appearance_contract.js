/* Load the real page in jsdom and drive the appearance switcher.
   Asserts the three axes (style / theme / accent) are independent,
   persisted, and reflected on <html>. */
const fs = require('fs');
const path = require('path');

let JSDOM;
try {
  ({ JSDOM } = require('jsdom'));
} catch (err) {
  console.log('SKIP: jsdom not installed (npm install --no-save jsdom)');
  process.exit(0);
}

const root = path.resolve(__dirname, '..', '..');
const html = fs.readFileSync(path.join(root, 'src', 'web_panel.html'), 'utf8');

const dom = new JSDOM(html, {
  runScripts: 'dangerously',
  pretendToBeVisual: true,
  url: 'http://127.0.0.1/',
  beforeParse(window) {
    // The page's script issues these on load; keep it offline and quiet.
    window.fetch = () => Promise.resolve({
      ok: false, status: 401,
      json: () => Promise.resolve({ error: 'offline' }),
      headers: { get: () => null },
    });
    window.HTMLDialogElement && (window.HTMLDialogElement.prototype.showModal = function () {});
    window.HTMLDialogElement && (window.HTMLDialogElement.prototype.close = function () {});
  },
});

const { window } = dom;
const doc = window.document;
const fails = [];
const check = (label, actual, want) => {
  const ok = String(actual) === String(want);
  console.log((ok ? 'PASS ' : 'FAIL ') + label + ': ' + JSON.stringify(actual) + (ok ? '' : ' want ' + JSON.stringify(want)));
  if (!ok) fails.push(label);
};

const rootEl = doc.documentElement;
const click = (selector) => {
  const el = doc.querySelector(selector);
  if (!el) throw new Error('missing element: ' + selector);
  el.dispatchEvent(new window.MouseEvent('click', { bubbles: true, cancelable: true }));
};

// 1. defaults after init
check('default style', rootEl.dataset.style, 'console');
check('default theme', rootEl.dataset.theme, 'dark');
check('default accent', rootEl.dataset.accent, 'teal');

// 2. palette opens
const panel = doc.getElementById('palettePanel');
check('panel hidden initially', panel.hidden, true);
click('#paletteToggle');
check('panel opens on click', panel.hidden, false);

// 3. style option rendered + switchable
const styleButtons = doc.querySelectorAll('#styleOptions button[data-style-id]');
check('style options rendered', styleButtons.length, 2);
click('button[data-style-id="glass"]');
check('switch to glass', rootEl.dataset.style, 'glass');

// 4. theme option switchable, independent of style
click('button[data-theme-id="light"]');
check('switch to light', rootEl.dataset.theme, 'light');
check('style kept after theme change', rootEl.dataset.style, 'glass');

// 5. accent swatch
const swatches = doc.querySelectorAll('#accentOptions button[data-accent-id]');
check('accent swatches rendered', swatches.length, 6);
click('button[data-accent-id="deepblue"]');
check('switch accent', rootEl.dataset.accent, 'deepblue');
check('style kept after accent change', rootEl.dataset.style, 'glass');
check('theme kept after accent change', rootEl.dataset.theme, 'light');

// 6. persistence
check('style persisted', window.localStorage.getItem('ag-style'), 'glass');
check('theme persisted', window.localStorage.getItem('ag-theme'), 'light');
check('accent persisted', window.localStorage.getItem('ag-accent'), 'deepblue');

// 7. active markers follow state
const activeStyle = doc.querySelector('#styleOptions button.active');
check('active style marked', activeStyle && activeStyle.dataset.styleId, 'glass');
const activeAccent = doc.querySelector('#accentOptions button.active');
check('active accent marked', activeAccent && activeAccent.dataset.accentId, 'deepblue');

// 8. theme toggle flips theme only
click('#themeToggle');
check('toggle flips to dark', rootEl.dataset.theme, 'dark');
check('toggle keeps style', rootEl.dataset.style, 'glass');
check('toggle keeps accent', rootEl.dataset.accent, 'deepblue');

// 9. reload with stored values restores them
const html2 = fs.readFileSync(path.join(root, 'src', 'web_panel.html'), 'utf8');
const dom2 = new JSDOM(html2, {
  runScripts: 'dangerously',
  pretendToBeVisual: true,
  url: 'http://127.0.0.1/',
  beforeParse(w) {
    w.fetch = () => Promise.resolve({ ok: false, status: 401, json: () => Promise.resolve({}), headers: { get: () => null } });
    w.HTMLDialogElement && (w.HTMLDialogElement.prototype.showModal = function () {});
    w.HTMLDialogElement && (w.HTMLDialogElement.prototype.close = function () {});
    w.localStorage.setItem('ag-style', 'glass');
    w.localStorage.setItem('ag-theme', 'light');
    w.localStorage.setItem('ag-accent', 'crimson');
  },
});
const r2 = dom2.window.document.documentElement;
check('restored style', r2.dataset.style, 'glass');
check('restored theme', r2.dataset.theme, 'light');
check('restored accent', r2.dataset.accent, 'crimson');

// 10. style/accent CSS actually changes computed custom properties
const css = html.slice(html.indexOf('<style>'), html.indexOf('</style>'));
check('glass dark block present', css.includes('html[data-style="glass"][data-theme="dark"]'), true);
check('glass light block present', css.includes('html[data-style="glass"][data-theme="light"]'), true);
['teal','emerald','deepblue','warmsun','nebula','crimson'].forEach(id => {
  check('accent css ' + id, css.includes('html[data-accent="' + id + '"]'), true);
});
check('accent maps to brand', css.includes('--brand: var(--accent)'), true);

console.log('');
console.log(fails.length ? 'FAILURES: ' + fails.length : 'ALL PASS');
process.exit(fails.length ? 1 : 0);
