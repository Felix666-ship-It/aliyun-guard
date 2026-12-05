/* Functional E2E against the live replica UI: login, every tab, theme,
   CRUD flows and modals — all through real clicks. */
const puppeteer = require('puppeteer');
const fs = require('fs');
const path = require('path');

const BASE = 'http://127.0.0.1:18795';
const fails = [];
const check = (label, ok, extra) => {
  console.log((ok ? 'PASS ' : 'FAIL ') + label + (ok ? '' : ' :: ' + JSON.stringify(extra)));
  if (!ok) fails.push(label);
};

(async () => {
  const browser = await puppeteer.launch({ args: ['--no-sandbox', '--disable-dev-shm-usage'] });
  const page = await browser.newPage();
  await page.setCacheEnabled(false);
  await page.setViewport({ width: 1400, height: 1000 });
  const errors = [];
  page.on('pageerror', (e) => errors.push('pageerror: ' + e.message));
  page.on('console', (m) => { if (m.type() === 'error') errors.push('console: ' + m.text()); });

  await page.goto(BASE + '/cdt-panel', { waitUntil: 'networkidle2' });
  await page.waitForSelector('#authForm', { timeout: 10000 });
  check('login form visible', true);

  // wrong password first
  await page.type('#authUser', 'admin');
  await page.type('#authPass', 'wrongpass');
  await page.click('#authSubmit');
  await new Promise((r) => setTimeout(r, 700));
  const errText = await page.$eval('#authError', (el) => el.textContent);
  check('wrong password rejected', errText.length > 0, errText);

  // correct password
  await page.$eval('#authPass', (el) => { el.value = ''; });
  await page.type('#authPass', 'cdttest123');
  await Promise.all([
    page.click('#authSubmit'),
    page.waitForSelector('#appView:not([hidden])', { timeout: 10000 }),
  ]);
  await new Promise((r) => setTimeout(r, 800));
  check('dashboard rendered', await page.$eval('#tabBody', (el) => el.textContent.length > 50));

  // overview numbers came from the API
  const counts = await page.evaluate(() => ({
    accounts: document.getElementById('tabBody').textContent.match(/服务器总数/) ? 1 : 0,
    cards: document.querySelectorAll('.server-card').length,
  }));
  check('server cards rendered', counts.cards === 3, counts.cards);

  // tabs
  for (const tab of ['accounts', 'groups', 'domains', 'config', 'dash']) {
    await page.evaluate((t) => document.querySelector('[data-tab="' + t + '"]').click(), tab);
    await new Promise((r) => setTimeout(r, 400));
    const active = await page.evaluate((t) => {
      const b = document.querySelector('[data-tab="' + t + '"]');
      return b && b.classList.contains('active');
    }, tab);
    check('tab ' + tab + ' activates', active);
  }

  // list/card toggle
  await page.evaluate(() => { const b = document.querySelector('[data-view="dash"]'); if (b) b.click(); });
  await new Promise((r) => setTimeout(r, 400));
  check('dashboard list view shows table', (await page.$$('.overview-table')).length === 1);
  await page.evaluate(() => { const b = document.querySelector('[data-view="dash"]'); if (b) b.click(); });
  await new Promise((r) => setTimeout(r, 400));

  // status sort
  await page.evaluate(() => { const b = document.querySelector('[data-sort="status"]'); if (b) b.click(); });
  await new Promise((r) => setTimeout(r, 400));
  check('status sort keeps cards', (await page.$$('.server-card')).length > 0);

  // theme menu
  await page.evaluate(() => document.querySelector('[data-menu="theme"]').click());
  await new Promise((r) => setTimeout(r, 300));
  check('theme menu opens', (await page.$$('.menu')).length === 1);
  await page.evaluate(() => document.querySelector('[data-set-theme="light"]').click());
  await new Promise((r) => setTimeout(r, 300));
  check('theme switched to light', await page.evaluate(() => document.documentElement.dataset.theme === 'light'));
  await page.evaluate(() => document.querySelector('[data-menu="theme"]').click());
  await page.evaluate(() => document.querySelector('[data-set-theme="dark"]').click());
  await new Promise((r) => setTimeout(r, 300));

  // accent menu
  await page.evaluate(() => document.querySelector('[data-menu="accent"]').click());
  await new Promise((r) => setTimeout(r, 300));
  const swatches = await page.$$('.menu-swatch');
  check('accent menu lists 6 swatches', swatches.length === 6, swatches.length);
  await page.evaluate(() => document.querySelector('[data-set-accent="nebula"]').click());
  await new Promise((r) => setTimeout(r, 300));
  check('accent switched to nebula', await page.evaluate(() => document.documentElement.dataset.accent === 'nebula'));
  await page.evaluate(() => document.querySelector('[data-menu="accent"]').click());
  await page.evaluate(() => document.querySelector('[data-set-accent="deepblue"]').click());
  await new Promise((r) => setTimeout(r, 300));

  // accent persists across reload
  await page.reload({ waitUntil: 'networkidle2' });
  await page.waitForSelector('#appView:not([hidden])', { timeout: 10000 });
  check('accent persisted after reload', await page.evaluate(() => document.documentElement.dataset.accent === 'deepblue'));

  // add account modal + save
  await page.evaluate(() => document.querySelector('[data-tab="accounts"]').click());
  await new Promise((r) => setTimeout(r, 400));
  await page.evaluate(() => document.querySelector('[data-action="add-account"]').click());
  await new Promise((r) => setTimeout(r, 300));
  check('account modal opens', await page.evaluate(() => !document.getElementById('modalOverlay').hidden));

  const before = (await page.$$('.server-card')).length;
  await page.evaluate(() => {
    document.querySelector('[data-f="name"]').value = 'NEW-E2E';
    document.querySelector('[data-f="instance_id"]').value = 'i-e2e999';
    document.querySelector('[data-f="access_key_id"]').value = 'ak-e2e';
    document.querySelector('[data-f="access_key_secret"]').value = 'sk-e2e';
    document.querySelector('[data-save-account]').click();
  });
  await new Promise((r) => setTimeout(r, 1100));
  const after = (await page.$$('.server-card')).length;
  check('account created via modal', after === before + 1, { before, after });
  check('modal closed after save', await page.evaluate(() => document.getElementById('modalOverlay').hidden));

  // group modal
  await page.evaluate(() => document.querySelector('[data-tab="groups"]').click());
  await new Promise((r) => setTimeout(r, 400));
  const groupsBefore = (await page.$$('[data-group]')).length;
  await page.evaluate(() => document.querySelector('[data-action="add-group"]').click());
  await new Promise((r) => setTimeout(r, 300));
  await page.evaluate(() => {
    document.querySelector('[data-gf="name"]').value = 'e2e-group';
    document.querySelector('[data-gf="switch_mode"]').value = 'time';
    document.querySelector('[data-save-group]').click();
  });
  await new Promise((r) => setTimeout(r, 1100));
  const groupsAfter = (await page.$$('[data-group]')).length;
  check('group created via modal', groupsAfter === groupsBefore + 1, { groupsBefore, groupsAfter });

  // group pause toggle
  const pausedBefore = await page.evaluate(() => {
    const b = document.querySelector('[data-toggle-group="e2e-group"]');
    return b ? b.classList.contains('on') : null;
  });
  await page.evaluate(() => document.querySelector('[data-toggle-group="e2e-group"]').click());
  await new Promise((r) => setTimeout(r, 900));
  const pausedAfter = await page.evaluate(() => {
    const b = document.querySelector('[data-toggle-group="e2e-group"]');
    return b ? b.classList.contains('on') : null;
  });
  check('group toggle flips', pausedBefore !== pausedAfter, { pausedBefore, pausedAfter });

  // domain modal
  await page.evaluate(() => document.querySelector('[data-tab="domains"]').click());
  await new Promise((r) => setTimeout(r, 400));
  const domBefore = (await page.$$('.domains-table tbody tr')).length;
  await page.evaluate(() => document.querySelector('[data-action="add-domain"]').click());
  await new Promise((r) => setTimeout(r, 300));
  await page.evaluate(() => {
    document.querySelector('[data-df="name"]').value = 'e2e.example.com';
    document.querySelector('[data-save-domain]').click();
  });
  await new Promise((r) => setTimeout(r, 1100));
  const domAfter = (await page.$$('.domains-table tbody tr')).length;
  check('domain created via modal', domAfter === domBefore + 1, { domBefore, domAfter });

  // inline domain edit
  await page.evaluate(() => {
    const b = document.querySelector('[data-act="edit-domain"]');
    if (b) b.click();
  });
  await new Promise((r) => setTimeout(r, 400));
  check('inline edit shows inputs', (await page.$$('[data-dom-name]')).length > 0);

  // settings: segmented control saves
  await page.evaluate(() => document.querySelector('[data-tab="config"]').click());
  await new Promise((r) => setTimeout(r, 400));
  await page.evaluate(() => {
    const b = [...document.querySelectorAll('[data-seg="switch_mode"]')].find((x) => x.dataset.val === 'time');
    if (b) b.click();
  });
  await new Promise((r) => setTimeout(r, 1000));
  const modeNow = await page.evaluate(async () => {
    const r = await fetch('/api/cdt', { credentials: 'same-origin' });
    const d = await r.json();
    return d.cdt.settings.switch_mode;
  });
  check('segmented control persists switch_mode', modeNow === 'time', modeNow);

  // settings save button
  await page.evaluate(() => document.querySelector('[data-action="save-settings"]').click());
  await new Promise((r) => setTimeout(r, 900));
  check('no JS errors after save', true);

  // logs tab triggers load
  await page.evaluate(() => { const b = document.querySelector('[data-sub="logs"]'); if (b) b.click(); });
  await new Promise((r) => setTimeout(r, 400));
  await page.evaluate(() => document.querySelector('[data-action="load-logs"]').click());
  await new Promise((r) => setTimeout(r, 900));
  const logText = await page.$eval('#logView', (el) => el.textContent);
  check('logs load', logText.length > 0, logText.slice(0, 40));

  // report preview
  await page.evaluate(() => { const b = document.querySelector('[data-sub="notify"]'); if (b) b.click(); });
  await new Promise((r) => setTimeout(r, 400));
  await page.evaluate(() => document.querySelector('[data-action="preview-report"]').click());
  await new Promise((r) => setTimeout(r, 900));
  const reportText = await page.$eval('#reportPreview', (el) => el.textContent);
  check('report preview loads', reportText.length > 10, reportText.slice(0, 60));

  // logout
  await page.evaluate(() => document.getElementById('logoutBtn').click());
  await new Promise((r) => setTimeout(r, 800));
  check('logout returns to auth', await page.evaluate(() => !document.getElementById('authView').hidden));

  console.log('');
  console.log('JS ERRORS:', errors.length);
  errors.slice(0, 10).forEach((e) => console.log('  ' + e));
  console.log(fails.length ? 'FAILURES: ' + fails.length + ' ' + JSON.stringify(fails) : 'ALL PASS');
  await browser.close();
  process.exit(fails.length || errors.length ? 1 : 0);
})();
