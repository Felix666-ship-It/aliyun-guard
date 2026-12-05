/* Dev-only: render the panel in each appearance and save PNGs.
 *
 *   npm install --no-save puppeteer
 *   python3 -m http.server 8901 --directory src &
 *   node tools/appearance_shots.js
 *
 * Output goes to tools/shots/ (git-ignored). Not part of the test suite.
 */
const fs = require('fs');
const path = require('path');
const puppeteer = require('puppeteer');

const root = path.resolve(__dirname, '..');
const htmlPath = path.join(root, 'src', 'web_panel.html');
const outDir = path.join(root, 'tools', 'shots');

const combos = [
  { name: 'console-dark',  style: 'console', theme: 'dark',  accent: 'teal' },
  { name: 'console-light', style: 'console', theme: 'light', accent: 'teal' },
  { name: 'glass-dark',    style: 'glass',   theme: 'dark',  accent: 'teal' },
  { name: 'glass-light',   style: 'glass',   theme: 'light', accent: 'deepblue' },
  { name: 'glass-nebula',  style: 'glass',   theme: 'dark',  accent: 'nebula' },
];

(async () => {
  fs.mkdirSync(outDir, { recursive: true });
  const browser = await puppeteer.launch({ args: ['--no-sandbox', '--disable-dev-shm-usage'] });
  const page = await browser.newPage();
  await page.setViewport({ width: 1440, height: 1000, deviceScaleFactor: 1 });

  // Stub the API so the app renders a populated dashboard without a server.
  await page.setRequestInterception(true);
  page.on('request', (req) => {
    const url = new URL(req.url());
    if (url.pathname.startsWith('/api/')) {
      const payload = (() => {
        if (url.pathname === '/api/session') {
          return { authenticated: true, csrf: 'x', version: '1.7.1', secure_cookie: false };
        }
        if (url.pathname === '/api/dashboard') {
          return {
            version: '1.7.1', now: '2026-12-05T01:20:00+08:00',
            cdt_reset: { next_at: '2026-12-31T00:00:00+08:00', timezone: 'UTC+8' },
            users: [
              { index: 0, name: 'HK-A', instance_id: 'i-aaa', region: 'cn-hongkong',
                paused: false, actions_enabled: true, instance_log_enabled: false,
                stop_mode: 'KeepCharging', traffic_gb: 46.22, traffic_limit_gb: 180,
                traffic_percent: 25.68, status: 'Running', level: 'ok',
                message: '流量安全，实例运行正常', checked_at: '2026-12-05T01:19:00+08:00',
                bill_amount: 12.34, bill_currency: 'CNY', bill_symbol: '¥',
                bill_checked_at: '2026-12-05T01:19:00+08:00', bill_from_cache: false,
                billing_enabled: true,
                schedule: { enabled: true, start_time: '08:00', stop_time: '23:00', target: 'running', next_at: '2026-12-05T23:00', next_action: 'stop' },
                history: [{ at: '2026-12-05T00:00:00+08:00', value: 40 }, { at: '2026-12-05T00:30:00+08:00', value: 42 }, { at: '2026-12-05T01:00:00+08:00', value: 44 }, { at: '2026-12-05T01:19:00+08:00', value: 46.22 }] },
              { index: 1, name: 'SG-B', instance_id: 'i-bbb', region: 'ap-southeast-1',
                paused: false, actions_enabled: true, instance_log_enabled: false,
                stop_mode: 'StopCharging', traffic_gb: 120.5, traffic_limit_gb: 200,
                traffic_percent: 60.25, status: 'Stopped', level: 'warning',
                message: '流量安全，实例处于过渡状态 Stopped，本轮未操作', checked_at: '2026-12-05T01:19:00+08:00',
                bill_amount: 3.2, bill_currency: 'USD', bill_symbol: '$',
                bill_checked_at: '2026-12-05T01:19:00+08:00', bill_from_cache: true,
                billing_enabled: true,
                schedule: { enabled: false, start_time: '08:00', stop_time: '20:00', target: null, next_at: null, next_action: null },
                history: [{ at: '2026-12-05T00:00:00+08:00', value: 110 }, { at: '2026-12-05T00:30:00+08:00', value: 115 }, { at: '2026-12-05T01:00:00+08:00', value: 118 }, { at: '2026-12-05T01:19:00+08:00', value: 120.5 }] },
            ],
            service: { cycle_count: 128, last_finished_at: '2026-12-05T01:19:00+08:00', last_ok: true, last_error_count: 0, telegram_error: null, stale: false },
            settings: { interval_seconds: 300, notification_mode: 'always', force_ipv4: true },
            job: {},
          };
        }
        if (url.pathname === '/api/cdt') {
          return { ok: true, cdt: {
            enabled: true,
            settings: { switch_mode: 'dynamic', quota_gb: 200, protection_threshold_pct: 95,
              switch_diff_pct: 10, switch_diff_mode: 'percent', switch_diff_gb: 10,
              exclusion_action: 'none', idle_action: 'none', interval_hours: 6,
              custom_interval_minutes: 0, interval_start_time: '00:00:00', fixed_switch_time: '',
              time_switch_mode: '', dynamic_interval_minutes: 30,
              fallback_address: 'fallback.example.xyz', threshold_recovery_action: 'start',
              cloudflare_configured: true, cloudflare_zone: 'example.com', cloudflare_email: '',
              daily_report_enabled: true, daily_report_time: '00:00',
              notify_threshold_alarm: true, notify_group_change: true, notify_eip_replace: true,
              check_interval_minutes: 5 },
            accounts: [
              { id: 'i-aaa', name: 'HK-A', region: 'cn-hongkong', instance_id: 'i-aaa',
                site: 'global', quota_gb: 200, priority: 0, group_ids: ['pool'],
                ddns_enabled: true, billing_enabled: true, daily_schedule_enabled: true,
                daily_on_time: '08:00', daily_off_time: '23:00',
                protection_threshold_pct: null, switch_diff_pct: null, status: 'Running',
                public_ip: '45.196.221.102', traffic_gb: 46.22, traffic_percent: 23.11,
                billing_cost: 12.34, billing_currency: 'CNY', access_key_configured: true },
              { id: 'i-bbb', name: 'SG-B', region: 'ap-southeast-1', instance_id: 'i-bbb',
                site: 'global', quota_gb: 200, priority: 0, group_ids: ['pool'],
                ddns_enabled: true, billing_enabled: true, daily_schedule_enabled: false,
                daily_on_time: '08:00', daily_off_time: '20:00',
                protection_threshold_pct: 90, switch_diff_pct: null, status: 'Stopped',
                public_ip: '13.250.1.9', traffic_gb: 180.4, traffic_percent: 90.2,
                billing_cost: 3.2, billing_currency: 'USD', access_key_configured: true },
            ],
            groups: [{ index: 0, name: 'pool', switch_mode: 'dynamic', paused: false,
              fixed_switch_time: '', custom_interval_minutes: 30 }],
            domains: [{ index: 0, name: 'hk.example.com', zone: 'example.com', record_type: 'A',
              ttl: 1, priority: 0, group: 'pool', current_account_id: 'i-aaa',
              current_ip: '45.196.221.102', enabled: true, proxied: false, fallback_active: false }],
            state: { last_planned_at: '2026-12-05T01:15:00+08:00',
              last_summary: '分组 1 个，域名 1 个，可分配实例 1 个，踢出 1 个，备用 0 个，动作 2 条',
              evicted_ids: ['i-bbb'], refresh_errors: [] },
          }};
        }
        if (url.pathname === '/api/management') {
          return { instances: [
            { index: 0, name: 'HK-A', instance_id: 'i-aaa', instance_log_enabled: false },
            { index: 1, name: 'SG-B', instance_id: 'i-bbb', instance_log_enabled: false },
          ], telegram: { connection_description: '直连', control_enabled: true, bot_token_configured: true, chat_id: '123', timeout_seconds: 12, retries: 3, control_admin_ids: [], control_effective_admin_ids: ['123'], control_uses_chat_id: true, connection_mode: 'direct', proxy_configured: false, api_base_configured: false, subscription_configured: false, subscription_last_refresh_epoch: 0, nodes: [] },
            settings: { interval_seconds: 300, billing_cache_seconds: 3600, notification_mode: 'always', force_ipv4: true, notify_on_daemon_start: false, start_wait_seconds: 90, stop_wait_seconds: 45, start_poll_seconds: 5, stop_mode: 'KeepCharging', watchdog: { enabled: true, timeout_seconds: 600, failure_threshold: 2 } },
            web: { enabled: true, host: '127.0.0.1', port: 8765, username: 'admin', password_configured: true, local_ip: '45.196.221.102', browser_url: 'http://45.196.221.102:8765', http_warning: false },
            backend: 'systemd', version: '1.7.1', s3_backup: { enabled: false, bucket: '', region: '', endpoint_url: '', prefix: '', addressing_style: 'path', uses_iam_role: false, access_key_configured: false, session_token_configured: false, backup_password_configured: false, kms_key_configured: false, schedule: 'daily', time: '03:00', weekday: 0, retention: 14, include_state: true, include_logs: false, notification_mode: 'errors', server_side_encryption: '', status: { last_success_at: null, last_error: null } },
            rollback_snapshots: [],
          };
        }
        if (url.pathname === '/api/job') return { running: false };
        return { ok: true };
      })();
      req.respond({ status: 200, contentType: 'application/json', body: JSON.stringify(payload) });
    } else {
      req.continue();
    }
  });

  // Serve over HTTP: file:// blocks fetch and the page would stay on login.
  await page.goto('http://127.0.0.1:8901/web_panel.html', { waitUntil: 'domcontentloaded' });

  for (const combo of combos) {
    await page.evaluate((c) => {
      document.documentElement.dataset.style = c.style;
      document.documentElement.dataset.theme = c.theme;
      document.documentElement.dataset.accent = c.accent;
    }, combo);
    // Show the dashboard (login is stubbed as authenticated, so appView is visible).
    await page.waitForFunction(() => {
      const v = document.getElementById('appView');
      return v && !v.hidden;
    }, { timeout: 15000 }).catch(() => {});
    await new Promise(r => setTimeout(r, 700));
    const file = path.join(outDir, combo.name + '.png');
    await page.screenshot({ path: file });
    console.log('wrote', file);
  }

  // Also capture the CDP scheduler tab and the palette open.
  await page.evaluate(() => {
    document.documentElement.dataset.style = 'glass';
    document.documentElement.dataset.theme = 'dark';
    document.documentElement.dataset.accent = 'teal';
    const nav = document.querySelector('.nav-item[data-tab="cdt"]');
    if (nav) nav.click();
  });
  await new Promise(r => setTimeout(r, 900));
  await page.screenshot({ path: path.join(outDir, 'glass-cdt-tab.png') });
  console.log('wrote glass-cdt-tab.png');

  await page.evaluate(() => { document.getElementById('paletteToggle').click(); });
  await new Promise(r => setTimeout(r, 400));
  await page.screenshot({ path: path.join(outDir, 'palette-open.png') });
  console.log('wrote palette-open.png');

  await browser.close();
})();
