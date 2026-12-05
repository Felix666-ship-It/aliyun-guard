/* Render the CDTPanel replica UI across tabs and save screenshots. */
const fs = require('fs');
const path = require('path');
const puppeteer = require('puppeteer');

const root = path.resolve(__dirname, '..');
const outDir = path.join(root, 'tools', 'shots');
const BASE = 'http://127.0.0.1:18795';

(async () => {
  fs.mkdirSync(outDir, { recursive: true });
  const browser = await puppeteer.launch({ args: ['--no-sandbox', '--disable-dev-shm-usage'] });
  const page = await browser.newPage();
  await page.setCacheEnabled(false);
  await page.setViewport({ width: 1400, height: 1000, deviceScaleFactor: 1 });
  const errors = [];
  page.on('pageerror', (e) => errors.push('pageerror: ' + e.message));
  page.on('console', (m) => { if (m.type() === 'error') errors.push('console: ' + m.text()); });

  await page.goto(BASE + '/cdt-panel', { waitUntil: 'networkidle2' });
  await page.waitForSelector('#authForm', { timeout: 10000 });

  await page.type('#authUser', 'admin');
  await page.type('#authPass', 'cdttest123');
  await Promise.all([
    page.click('#authSubmit'),
    page.waitForSelector('#appView:not([hidden])', { timeout: 10000 }),
  ]);
  await new Promise((r) => setTimeout(r, 900));

  const shot = async (name) => {
    await new Promise((r) => setTimeout(r, 500));
    await page.screenshot({ path: path.join(outDir, name + '.png'), fullPage: true });
    console.log('wrote', name + '.png');
  };

  await shot('cdt-01-dash-card');

  // dashboard list view
  await page.evaluate(() => { const b = document.querySelector('[data-view="dash"]'); if (b) b.click(); });
  await shot('cdt-02-dash-list');

  // accounts tab (card then list)
  await page.evaluate(() => { document.querySelector('[data-tab="accounts"]').click(); });
  await shot('cdt-03-accounts-card');
  await page.evaluate(() => { const b = document.querySelector('[data-view="acct"]'); if (b) b.click(); });
  await shot('cdt-04-accounts-list');

  // groups
  await page.evaluate(() => { document.querySelector('[data-tab="groups"]').click(); });
  await shot('cdt-05-groups');

  // domains
  await page.evaluate(() => { document.querySelector('[data-tab="domains"]').click(); });
  await shot('cdt-06-domains');

  // config settings
  await page.evaluate(() => { document.querySelector('[data-tab="config"]').click(); });
  await shot('cdt-07-config-settings');

  // config account sub-tab (holds theme cards)
  await page.evaluate(() => { const b = document.querySelector('[data-sub="account"]'); if (b) b.click(); });
  await shot('cdt-08-config-account');

  // config notify
  await page.evaluate(() => { const b = document.querySelector('[data-sub="notify"]'); if (b) b.click(); });
  await shot('cdt-09-config-notify');

  // light theme + emerald accent on dashboard
  await page.evaluate(() => {
    document.documentElement.dataset.theme = 'light';
    document.documentElement.dataset.accent = 'emerald';
    document.querySelector('[data-tab="dash"]').click();
  });
  await shot('cdt-10-light-dash');

  // dark nebula
  await page.evaluate(() => {
    document.documentElement.dataset.theme = 'dark';
    document.documentElement.dataset.accent = 'nebula';
  });
  await shot('cdt-11-dark-nebula');

  // add-account modal
  await page.evaluate(() => {
    document.documentElement.dataset.accent = 'deepblue';
    document.querySelector('[data-tab="accounts"]').click();
  });
  await new Promise((r) => setTimeout(r, 400));
  await page.evaluate(() => { const b = document.querySelector('[data-action="add-account"]'); if (b) b.click(); });
  await shot('cdt-12-modal-account');

  console.log('');
  console.log('ERRORS:', errors.length);
  errors.slice(0, 15).forEach((e) => console.log('  ' + e));
  await browser.close();
  process.exit(errors.length ? 1 : 0);
})();
