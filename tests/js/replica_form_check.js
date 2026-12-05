const fs = require('fs');
const path = require('path');
const root = path.resolve(__dirname, '..', '..');
const src = fs.readFileSync(path.join(root, 'src', 'web_panel_cdt.js'), 'utf8');

// Evaluate the whole module in a fake DOM so the real form builders can be
// called; this catches truncation and missing controls without a browser.
const store = {};
const el = () => ({ innerHTML: '', textContent: '', value: '', checked: false,
  hidden: false, dataset: {}, classList: { add() {}, remove() {}, toggle() {},
  contains: () => false }, querySelectorAll: () => [], addEventListener() {},
  appendChild() {}, querySelector: () => null, closest: () => null });
global.document = {
  getElementById: (id) => (store[id] = store[id] || el()),
  querySelector: () => null,
  querySelectorAll: () => [],
  addEventListener() {},
  documentElement: { dataset: { theme: 'dark', accent: 'deepblue' } },
  createElement: () => el(),
  hidden: false,
};
global.window = { matchMedia: () => ({ matches: false }), localStorage: null };
global.localStorage = { getItem: () => null, setItem() {} };
global.fetch = () => Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve({}) });
global.setInterval = () => 0;
global.clearInterval = () => {};
global.confirm = () => true;

const esc = (v) => String(v == null ? '' : v);
const groups = () => [{ name: 'pool' }];
// 表单构造函数会调用模块里的 helper，只有函数体被抽出来时要一并注入。
const siteKey = (value) => {
  const v = String(value == null ? '' : value).trim().toLowerCase();
  if (v === 'cn' || v === 'china' || v === 'zh') return 'cn';
  if (v === 'global' || v === 'international' || v === 'intl') return 'global';
  return '';
};

function extract(slice, name) {
  const start = slice.indexOf('function ' + name);
  let depth = 0, started = false, end = slice.length;
  for (let p = start; p < slice.length; p++) {
    if (slice[p] === '{') { depth++; started = true; }
    else if (slice[p] === '}') { depth--; if (started && depth === 0) { end = p + 1; break; } }
  }
  return slice.slice(start, end).replace('function ' + name, 'function');
}

const checks = [];
const want = (label, ok) => { if (!ok) checks.push(label); };

try {
  const account = new Function('esc', 'groups', 'siteKey', 'return (' + extract(src, 'accountForm') + ')')(esc, groups, siteKey)(null);
  const group = new Function('esc', 'groups', 'siteKey', 'return (' + extract(src, 'groupForm') + ')')(esc, groups, siteKey)(null);
  const domain = new Function('esc', 'groups', 'siteKey', 'return (' + extract(src, 'domainForm') + ')')(esc, groups, siteKey)(null);

  want('account save button', account.includes('data-save-account'));
  want('account 3 checkboxes', (account.match(/type="checkbox"/g) || []).length === 3);
  want('account group picker', account.includes('data-pick-group'));
  want('account fields >= 13', (account.match(/data-f=/g) || []).length >= 13);
  want('group save button', group.includes('data-save-group'));
  want('group name field', group.includes('data-gf="name"'));
  want('domain save button', domain.includes('data-save-domain'));
  want('domain name field', domain.includes('data-df="name"'));

  if (checks.length) { console.log('FORMS FAIL: ' + checks.join(', ')); process.exit(1); }
  console.log('FORMS OK');
} catch (e) {
  console.log('FORMS FAIL: ' + e.message);
  process.exit(1);
}
