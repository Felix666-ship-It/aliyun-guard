const fs = require('fs');
const html = fs.readFileSync('src/web_panel.html', 'utf8');

// Take the whole CDT block: from the state declaration to loadCdt.
const start = html.indexOf('const cdtState = {');
const end = html.indexOf('async function loadCdt(');
if (start < 0 || end < 0) { console.log('BLOCK NOT FOUND'); process.exit(1); }
let src = html.slice(start, end);
// Drop the DOM event wiring (uses showModal etc.), keep pure renderers.
src = src.split('\n').filter(line =>
  !/addEventListener\(/.test(line) &&
  !/showModal\(/.test(line) &&
  !/\.close\(\)/.test(line) &&
  !/^    \$\(/.test(line) &&
  !/querySelector/.test(line)
).join('\n');

const store = {};
const el = (id) => (store[id] = store[id] || { textContent:'', innerHTML:'', value:'', checked:false, placeholder:'', hidden:false });
global.$ = el;
global.fmtDate = (v) => String(v);
global.fmtNum = (v, d=2) => (v===null||v===undefined?'--':Number(v).toFixed(d));
global.esc = (v) => String(v ?? '');
global.icon = () => '';
global.toast = () => {};
global.api = async () => ({});
global.setInlineResult = () => {};
global.confirmAction = async () => true;

['cdtSummaryAccounts','cdtSummaryPool','cdtSummaryEvicted','cdtSummaryGroups','cdtSummary','cdtNoticeText','cdtAccountCount','cdtGroupCount','cdtDomainCount','cdtEnabled','cdtSwitchMode','cdtQuotaGb','cdtProtection','cdtDiffMode','cdtDiffPct','cdtDiffGb','cdtExclusion','cdtIdle','cdtIntervalHours','cdtCustomMinutes','cdtStartTime','cdtFixedTime','cdtTimeMode','cdtDynamicMinutes','cdtFallback','cdtRecovery','cdtReportTime','cdtCheckMinutes','cdtCfToken','cdtCfZone','cdtCfEmail','cdtReportEnabled','cdtNotifyAlarm','cdtNotifyGroup','cdtNotifyEip','cdtNotice','cdtAccounts','cdtGroups','cdtDomains'].forEach(el);

// Evaluate the block, then hand back renderCdt / cdtState.
const factory = new Function(src + '\n; return { renderCdt, cdtState };');
const mod = factory();

const envelope = { ok: true, cdt: {
  enabled: true,
  settings: { switch_mode:'dynamic', quota_gb:250, protection_threshold_pct:95,
    switch_diff_pct:10, switch_diff_mode:'percent', switch_diff_gb:10,
    exclusion_action:'none', idle_action:'none', interval_hours:6,
    custom_interval_minutes:0, interval_start_time:'00:00:00', fixed_switch_time:'',
    time_switch_mode:'', dynamic_interval_minutes:30,
    fallback_address:'fallback.example.xyz', threshold_recovery_action:'start',
    cloudflare_configured:true, cloudflare_zone:'example.com', cloudflare_email:'',
    daily_report_enabled:true, daily_report_time:'00:00',
    notify_threshold_alarm:true, notify_group_change:true, notify_eip_replace:true,
    check_interval_minutes:5 },
  accounts: [{id:'i-a',name:'HK',instance_id:'i-a',region:'cn-hongkong',status:'Running',
    quota_gb:200,traffic_gb:20,traffic_percent:10,ddns_enabled:true,billing_enabled:false,
    public_ip:'1.1.1.1',group_ids:['pool'],site:'global'}],
  groups: [{index:0,name:'pool',switch_mode:'dynamic',paused:false}],
  domains: [{index:0,name:'hk.example.com',record_type:'A',ttl:1,priority:0,
    group:'pool',current_account_id:'i-a',current_ip:'1.1.1.1',enabled:true,proxied:false}],
  state: { last_planned_at:'2026-07-16T12:00:00+08:00', last_summary:'ok',
    evicted_ids:['i-a'], refresh_errors:['warn'], daily_report_date:'2026-07-16' }
}};

try {
  mod.renderCdt(envelope);
  console.log('RENDER OK');
  console.log('  accounts :', store.cdtSummaryAccounts.textContent);
  console.log('  pool/evict:', store.cdtSummaryPool.textContent, '/', store.cdtSummaryEvicted.textContent);
  console.log('  groups   :', store.cdtSummaryGroups.textContent);
  console.log('  summary  :', store.cdtSummary.textContent);
  console.log('  enabled  :', store.cdtEnabled.checked);
  console.log('  quota    :', store.cdtQuotaGb.value);
  console.log('  notice   :', store.cdtNoticeText.textContent);
  console.log('  rows     :', store.cdtAccounts.innerHTML.length, 'chars');
} catch (e) {
  console.log('RENDER FAILED:', e.message);
  process.exit(1);
}
