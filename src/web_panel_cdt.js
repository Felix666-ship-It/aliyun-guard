/* Alicloud ECS CDT Panel — replica UI logic.
 *
 * Five tabs mirroring the reference project: 运行概览 / 实例管理 / 分组管理 /
 * 域名管理 / 设置（含 5 个子标签）. Card and list views, status dots,
 * accent/theme menus, auto-save settings, inline editing.
 */
(function () {
  "use strict";

  var TABS = [
    ["dash", "运行概览"],
    ["accounts", "实例管理"],
    ["groups", "分组管理"],
    ["domains", "域名管理"],
    ["logs", "运行日志"],
    ["config", "设置"],
  ];
  var SUB_TABS = [
    ["settings", "全局设置"],
    ["account", "账号设置"],
    ["other", "站点设置"],
    ["notify", "通知设置"],
    ["logs", "日志统计"],
  ];
  var ACCENTS = [
    { id: "teal", zh: "青碧", en: "Teal", color: "#0d9488" },
    { id: "emerald", zh: "森之韵", en: "Emerald", color: "#10b981" },
    { id: "deepblue", zh: "深海谧", en: "Deep Blue", color: "#3b82f6" },
    { id: "warmsun", zh: "暖阳橘", en: "Warm Sun", color: "#f97316" },
    { id: "nebula", zh: "紫微星", en: "Nebula", color: "#8b5cf6" },
    { id: "crimson", zh: "绯红月", en: "Crimson", color: "#ef4444" },
  ];
  var SECRET_MASK = "********";

  var state = {
    csrf: null,
    tab: "dash",
    subTab: "settings",
    dashSort: null,
    viewMode: "card",
    acctViewMode: "card",
    selected: null,
    data: null,
    sites: null,
    dashboard: null,
    timer: null,
    editingDomain: null,
    editingAccount: null,
    modal: null,
  };

  var $ = function (id) { return document.getElementById(id); };
  function esc(v) {
    return String(v == null ? "" : v).replace(/[&<>'"]/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", "'": "&#39;", '"': "&quot;" }[c];
    });
  }
  function fmtGb(v) {
    if (v == null || isNaN(v)) return "—";
    var n = Number(v);
    return n.toFixed(2).replace(/\.00$/, "");
  }
  function fmtNum(v) {
    return Number.isInteger(Number(v)) ? String(v) : Number(v).toFixed(2);
  }
  function fmtCost(v, cur) {
    if (v == null || v === "") return "—";
    var n = Number(v);
    if (isNaN(n)) return "—";
    var code = String(cur || "").trim().toUpperCase();
    var symbol = code === "CNY" ? "¥" : code === "USD" ? "$" : "";
    // 币种只出现一次：识别得了就带符号，识别不了就带代码。调用方不再追加。
    return symbol ? symbol + n.toFixed(2) : n.toFixed(2) + (code ? " " + code : "");
  }
  function siteKey(value) {
    var v = String(value || "").trim().toLowerCase();
    if (v === "cn" || v === "china" || v === "zh") return "cn";
    if (v === "global" || v === "international" || v === "intl") return "global";
    return "";
  }
  function siteLabel(value) {
    var key = siteKey(value);
    if (key === "cn") return "中国站";
    if (key === "global") return "国际站";
    return "—";
  }
  function maskIp(ip) {
    var s = String(ip || "").trim();
    if (!s) return "—";
    var parts = s.split(".");
    return parts.length === 4 ? parts[0] + "." + parts[1] + ".*.*" : s;
  }
  function dotEl(dot, title) {
    if (!dot) return "";
    var cls = "dot";
    if (dot === "green_pulse") cls += " green dot-pulse";
    else if (dot === "red_pulse") cls += " red dot-pulse-red";
    else cls += " " + dot;
    return '<span class="' + cls + '"' + (title ? ' title="' + esc(title) + '"' : "") + '></span>';
  }
  function pillClass(dot) {
    var map = { green: "st-green", green_pulse: "st-green", yellow: "st-yellow", red: "st-red", red_pulse: "st-red", gray: "st-gray" };
    return "pill " + (map[dot] || "st-gray");
  }

  function toast(msg, isError) {
    var box = $("toasts");
    var el = document.createElement("div");
    el.className = "toast" + (isError ? " error" : "");
    el.textContent = msg;
    box.appendChild(el);
    setTimeout(function () { el.remove(); }, 4200);
    while (box.children.length > 4) box.firstElementChild.remove();
  }

  function api(path, options) {
    options = options || {};
    var headers = Object.assign({ Accept: "application/json" }, options.headers || {});
    var body = options.body;
    if (body && typeof body !== "string") {
      headers["Content-Type"] = "application/json";
      body = JSON.stringify(body);
    }
    if (state.csrf && (options.method || "GET") !== "GET") headers["X-CSRF-Token"] = state.csrf;
    return fetch(path, {
      method: options.method || (body ? "POST" : "GET"),
      headers: headers,
      body: body,
      credentials: "same-origin",
    }).then(function (res) {
      return res.json().catch(function () { return { error: "HTTP " + res.status }; })
        .then(function (data) {
          if (res.status === 401 && path !== "/api/login") { showAuth(); }
          if (!res.ok) {
            var err = new Error(data.error || ("请求失败 (" + res.status + ")"));
            throw err;
          }
          return data;
        });
    });
  }

  /* ---------- appearance ---------- */
  function currentTheme() { return document.documentElement.dataset.theme || "dark"; }
  function currentAccent() { return document.documentElement.dataset.accent || "deepblue"; }

  function setTheme(v) {
    document.documentElement.dataset.theme = v;
    try { localStorage.setItem("ag-theme", v); } catch (_) {}
    renderMenus();
  }
  function setAccent(v) {
    document.documentElement.dataset.accent = v;
    try { localStorage.setItem("ag-accent", v); } catch (_) {}
    renderMenus();
  }

  var menuOpen = { theme: false, accent: false, authTheme: false };

  function themeMenuHtml(key) {
    var items = [
      ["light", "亮色", "☀"],
      ["dark", "暗色", "☾"],
    ];
    var html = '<button class="btn ghost theme-btn" type="button" data-menu="' + key + '" title="主题">'
      + (currentTheme() === "dark" ? "☾" : "☀") + "</button>";
    if (menuOpen[key]) {
      html += '<div class="menu-backdrop" data-close-menu="' + key + '"></div><div class="menu">';
      items.forEach(function (it) {
        var sel = currentTheme() === it[0] ? " sel" : "";
        html += '<button type="button" class="' + sel.trim() + '" data-set-theme="' + it[0] + '">'
          + '<span class="menu-ico">' + it[2] + "</span><span>" + it[1] + "</span>"
          + '<span class="menu-check">' + (currentTheme() === it[0] ? "✓" : "") + "</span></button>";
      });
      html += "</div>";
    }
    return html;
  }

  function accentMenuHtml(key) {
    var html = '<button class="btn ghost theme-btn" type="button" data-menu="' + key + '" title="主题风格">'
      + '<svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">'
      + '<path d="M12 22C6.49 22 2 17.51 2 12S6.49 2 12 2s10 4.04 10 9c0 3-2.5 5-5 5h-5c-1.66 0-3 1.34-3 3 0 1.66 1.34 3 3 3z"/>'
      + '<circle cx="6.5" cy="11.5" r="1.2" fill="currentColor" stroke="none"/>'
      + '<circle cx="9.5" cy="7.5" r="1.2" fill="currentColor" stroke="none"/>'
      + '<circle cx="14.5" cy="7.5" r="1.2" fill="currentColor" stroke="none"/>'
      + '<circle cx="17.5" cy="11.5" r="1.2" fill="currentColor" stroke="none"/>'
      + "</svg></button>";
    if (menuOpen[key]) {
      html += '<div class="menu-backdrop" data-close-menu="' + key + '"></div><div class="menu">';
      ACCENTS.forEach(function (a) {
        var sel = currentAccent() === a.id;
        html += '<button type="button" class="' + (sel ? "sel" : "") + '" data-set-accent="' + a.id + '">'
          + '<span class="menu-swatch" style="background:' + a.color + '"></span>'
          + "<span>" + a.zh + "</span>"
          + '<span class="menu-check">' + (sel ? "✓" : "") + "</span></button>";
      });
      html += "</div>";
    }
    return html;
  }

  function renderMenus() {
    if ($("themeMenu")) $("themeMenu").innerHTML = themeMenuHtml("theme");
    if ($("accentMenu")) $("accentMenu").innerHTML = accentMenuHtml("accent");
    if ($("authThemeMenu")) $("authThemeMenu").innerHTML = themeMenuHtml("authTheme");
  }

  document.addEventListener("click", function (event) {
    var openBtn = event.target.closest("[data-menu]");
    if (openBtn) {
      var key = openBtn.dataset.menu;
      Object.keys(menuOpen).forEach(function (k) { menuOpen[k] = (k === key) ? !menuOpen[k] : false; });
      renderMenus();
      event.stopPropagation();
      return;
    }
    var closeBtn = event.target.closest("[data-close-menu]");
    if (closeBtn) {
      menuOpen[closeBtn.dataset.closeMenu] = false;
      renderMenus();
      return;
    }
    var themeBtn = event.target.closest("[data-set-theme]");
    if (themeBtn) { setTheme(themeBtn.dataset.setTheme); menuOpen.theme = false; menuOpen.authTheme = false; renderMenus(); return; }
    var accentBtn = event.target.closest("[data-set-accent]");
    if (accentBtn) { setAccent(accentBtn.dataset.setAccent); menuOpen.accent = false; renderMenus(); return; }
    Object.keys(menuOpen).forEach(function (k) { menuOpen[k] = false; });
    renderMenus();
  });

  /* ---------- nav ---------- */
  function renderNav() {
    var nav = $("mainNav");
    nav.innerHTML = TABS.map(function (t) {
      return '<button type="button" class="' + (state.tab === t[0] ? "active" : "") + '" data-tab="' + t[0] + '">' + t[1] + "</button>";
    }).join("");
    nav.querySelectorAll("[data-tab]").forEach(function (btn) {
      btn.addEventListener("click", function () {
        state.tab = btn.dataset.tab;
        if (state.tab === "config") state.subTab = state.subTab || "settings";
        render();
        loadAll();
      });
    });
    var subs = $("subTabs");
    if (state.tab === "config") {
      subs.hidden = false;
      subs.innerHTML = SUB_TABS.map(function (s) {
        return '<button type="button" class="' + (state.subTab === s[0] ? "active" : "") + '" data-sub="' + s[0] + '">' + s[1] + "</button>";
      }).join("");
      subs.querySelectorAll("[data-sub]").forEach(function (btn) {
        btn.addEventListener("click", function () { state.subTab = btn.dataset.sub; render(); });
      });
    } else {
      subs.hidden = true;
      subs.innerHTML = "";
    }
  }

  /* ---------- data ---------- */
  function loadAll() {
    return Promise.all([
      api("/api/cdt").catch(function () { return null; }),
      api("/api/dashboard").catch(function () { return null; }),
      api("/api/management").catch(function () { return null; }),
    ]).then(function (res) {
      state.data = res[0] && res[0].cdt ? res[0].cdt : (res[0] || null);
      state.dashboard = res[1] || null;
      state.sites = res[2] || null;
      render();
    });
  }

  function accounts() { return (state.data && state.data.accounts) || []; }
  function groups() { return (state.data && state.data.groups) || []; }
  function domains() { return (state.data && state.data.domains) || []; }
  function settings() { return (state.data && state.data.settings) || {}; }
  function summary() { return (state.data && state.data.summary) || {}; }

  function accountById(id) {
    var found = null;
    accounts().forEach(function (a) { if (String(a.id) === String(id)) found = a; });
    return found;
  }
  function groupName(name) { return name || "未分组"; }
  function groupMode(name) {
    var found = null;
    groups().forEach(function (g) { if (g.name === name) found = g; });
    if (!found || !found.switch_mode) return settings().switch_mode || "both";
    return found.switch_mode;
  }
  function modeLabel(mode) {
    return { time: "定时轮巡", load_balance: "负载均衡", dynamic: "动态切换", both: "定时 + 负载均衡" }[mode] || "未设置";
  }
  function accountModes(a) {
    var out = [];
    var gs = a.group_ids || [];
    if (!gs.length) { out.push("未分组"); return out; }
    gs.forEach(function (g) { out.push(modeLabel(groupMode(g))); });
    return out;
  }
  function trafficCell(a) {
    if (a.traffic_gb == null) return '<b class="muted">—</b>';
    var pct = a.traffic_percent != null ? " (" + Number(a.traffic_percent).toFixed(2) + "%)" : "";
    return "<b>" + fmtGb(a.traffic_gb) + '</b> <span class="plain">/ ' + fmtGb(a.quota_gb) + " G" + pct + "</span>";
  }
  function regionWithZone(a) {
    return (a.region || "") + (a.zone_id ? " / " + a.zone_id.slice(-1).toUpperCase() : "");
  }

  /* ---------- dashboard ---------- */
  function overviewCards() {
    var s = summary();
    var cost = s.total_cost || {};
    var costText = Object.keys(cost).length
      ? Object.keys(cost).map(function (c) { return fmtCost(cost[c], c); }).join(" / ")
      : "—";
    var totalPct = s.total_quota_gb ? (s.total_used_gb / s.total_quota_gb * 100) : null;
    var sel = function (k) { return state.dashSort === k ? " selected" : ""; };
    return '<div class="dash-overview">'
      + '<div class="card dash-blue' + sel("total") + '" data-dash="total" style="display:flex;flex-direction:column">'
      + "<h3>服务器总数</h3>"
      + '<div style="font-size:14px;font-weight:700;line-height:1.2">' + (s.accounts || 0) + "</div>"
      + '<div style="margin-top:auto;padding-top:8px"><span style="color:var(--accent)">API频率：'
      + (settings().check_interval_minutes || 5) + " 分钟</span></div></div>"
      + '<div class="card dash-green' + sel("status") + '" data-dash="status" style="display:flex;flex-direction:column">'
      + "<h3>服务器状态</h3>"
      + '<div style="display:grid;grid-template-columns:1fr 1fr;gap:6px 8px;margin-top:8px">'
      + '<div style="white-space:nowrap">' + dotEl("green") + "在线 <b>" + (s.online || 0) + "</b></div>"
      + '<div style="white-space:nowrap">' + dotEl("yellow") + "排队 <b>" + (s.queued || 0) + "</b></div>"
      + '<div style="white-space:nowrap">' + dotEl("gray") + "离队 <b>" + (s.evicted || 0) + "</b></div>"
      + '<div style="white-space:nowrap">' + dotEl("red") + "停机 <b>" + (s.stopped || 0) + "</b></div>"
      + (s.idle ? '<div style="white-space:nowrap">' + dotEl("gray") + "未参与 <b>" + s.idle + "</b></div>" : "")
      + (s.starting ? '<div style="white-space:nowrap">' + dotEl("green_pulse") + "启动中 <b>" + s.starting + "</b></div>" : "")
      + "</div></div>"
      + '<div class="card dash-yellow' + sel("traffic") + '" data-dash="traffic" style="display:flex;flex-direction:column;justify-content:center">'
      + "<h3>本月流量</h3>"
      + '<div class="big"><b>' + fmtGb(s.total_used_gb) + '</b> <span class="plain">/ ' + fmtGb(s.total_quota_gb) + " G"
      + (totalPct != null ? " (" + totalPct.toFixed(2) + "%)" : "") + "</span></div></div>"
      + '<div class="card dash-red' + sel("cost") + '" data-dash="cost" style="display:flex;flex-direction:column">'
      + '<div style="flex:1;display:flex;flex-direction:column;justify-content:center">'
      + "<h3>当前费用</h3><div class=\"big\">" + esc(costText) + "</div></div></div>"
      + "</div>";
  }

  function serverCard(a) {
    var selected = state.selected === a.id ? " selected" : "";
    var pills = accountModes(a).map(function (m) {
      return '<span class="pill blue" style="margin-left:4px">' + esc(m) + "</span>";
    }).join("");
    var evicted = "";  // 已跳出已由状态标签表达，不再重复徽章
    var fallback = a.fallback_active ? '<span class="pill gray" style="margin-left:6px">备用地址</span>' : "";
    var warn = "";
    if (a.evicted && a.status === "Running") {
      warn = '<div style="margin-top:10px;padding:8px 10px;border-radius:8px;background:rgba(217,119,6,.12);'
        + 'border:1px solid rgba(217,119,6,.35);font-size:13px">已超保护阈值，下一轮调度将按策略处理</div>';
    }
    return '<div class="card server-card' + selected + '" data-account="' + esc(a.id) + '" style="margin-bottom:0;display:flex;flex-direction:column">'
      + '<div class="row server-card-head">'
      + '<div style="min-width:0">' + dotEl(a.status_dot, a.status_label)
      + '<b style="font-size:16px;white-space:nowrap">' + esc(a.name) + "</b> "
      + '<span class="' + pillClass(a.status_dot) + '">' + esc(a.status_label || "未知") + "</span>"
      + pills + evicted + fallback + "</div></div>"
      + warn
      + '<div class="server-card-body"><div class="stats">'
      + '<div class="stat"><span>实例</span><b>' + esc(a.instance_id) + "</b></div>"
      + '<div class="stat"><span>区域</span><b>' + esc(regionWithZone(a)) + "</b></div>"
      + '<div class="stat"><span>IP</span><b>' + esc(a.public_ip || "—") + "</b></div>"
      + '<div class="stat"><span>站点</span><b>' + esc(siteLabel(a.site)) + "</b></div>"
      + '<div class="stat"><span>流量</span>' + trafficCell(a) + "</div>"
      + '<div class="stat"><span>费用</span><b>' + fmtCost(a.billing_cost, a.billing_currency) + "</b></div>"
      + "</div></div></div>";
  }

  function sortedAccounts() {
    var list = accounts().slice();
    var order = { gray: 0, red: 1, red_pulse: 1, yellow: 2, green_pulse: 3, green: 3 };
    if (state.dashSort) {
      list.sort(function (x, y) { return (order[x.status_dot] || 9) - (order[y.status_dot] || 9); });
    }
    return list;
  }

  function dashBody() {
    var list = sortedAccounts();
    var head = '<div class="row" style="justify-content:space-between;align-items:center;margin-bottom:12px">'
      + '<div class="row" style="gap:8px">'
      + '<button class="btn btn-sm' + (state.dashSort === "status" ? " lang-on" : "") + '" type="button" data-sort="status">按状态排序</button>'
      + "</div>"
      + '<button class="view-toggle' + (state.viewMode === "list" ? " view-toggle-list" : "") + '" type="button" data-view="dash">'
      + (state.viewMode === "card" ? "卡片" : "列表") + "</button></div>";

    if (!list.length) {
      return overviewCards() + head
        + '<div class="card"><div class="muted">尚未添加实例。前往「实例管理」添加账号。</div></div>';
    }
    if (state.viewMode === "card") {
      return overviewCards() + head + '<div class="grid2">' + list.map(serverCard).join("") + "</div>";
    }
    var rows = list.map(function (a) {
      return '<tr data-account="' + esc(a.id) + '" class="' + (state.selected === a.id ? "selected" : "") + '">'
        + "<td>" + dotEl(a.status_dot, a.status_label) + "<b>" + esc(a.name) + "</b></td>"
        + "<td>" + esc(regionWithZone(a)) + "</td>"
        + "<td>" + esc(a.public_ip || "—") + "</td>"
        + "<td>" + esc(siteLabel(a.site)) + "</td>"
        + '<td style="white-space:nowrap">' + trafficCell(a) + "</td>"
        + "<td>" + fmtCost(a.billing_cost, a.billing_currency) + "</td>"
        + "<td>" + (a.protection_threshold_pct || settings().protection_threshold_pct || 95) + "%</td></tr>";
    }).join("");
    return overviewCards() + head
      + '<div class="card"><div class="table-wrap"><table class="overview-table"><thead><tr>'
      + "<th>服务器</th><th>区域</th><th>IP</th><th>站点</th><th>流量</th><th>实时费用</th><th>阈值</th>"
      + "</tr></thead><tbody>" + rows + "</tbody></table></div></div>";
  }

  /* ---------- accounts ---------- */
  function accountsBody() {
    var list = accounts();
    var head = '<div class="row" style="justify-content:space-between;align-items:center;margin-bottom:12px">'
      + '<div><b style="font-size:16px">实例列表</b>'
      + '<div class="muted">同一 AccessKey 下多台实例共用 CDT 流量</div></div>'
      + '<div class="row" style="gap:8px">'
      + '<button class="view-toggle' + (state.acctViewMode === "list" ? " view-toggle-list" : "") + '" type="button" data-view="acct">'
      + (state.acctViewMode === "card" ? "卡片" : "列表") + "</button>"
      + '<button class="btn" type="button" data-action="add-account">+ 添加实例</button>'
      + "</div></div>";

    if (!list.length) return head + '<div class="card"><div class="muted">尚未添加实例。</div></div>';

    if (state.acctViewMode === "card") {
      return head + '<div class="grid2">' + list.map(serverCard).join("") + "</div>";
    }
    var rows = list.map(function (a, i) {
      return '<tr data-account="' + esc(a.id) + '">'
        + "<td>" + (i + 1) + "</td>"
        + "<td><b>" + esc(a.name) + "</b></td>"
        + "<td>" + esc(a.instance_id) + "</td>"
        + "<td>" + esc(a.region) + "</td>"
        + "<td>" + esc(a.public_ip || "—") + "</td>"
        + "<td>" + esc((a.group_ids || []).join("、") || "未分组") + "</td>"
        + "<td>" + trafficCell(a) + "</td>"
        + "<td>" + dotEl(a.status_dot, a.status_label) + esc(a.status_label) + "</td>"
        + '<td><div class="row list-actions" style="gap:6px">'
        + '<button class="icon-btn blue" type="button" data-act="edit-account" data-id="' + esc(a.id) + '" title="编辑">✎</button>'
        + '<button class="icon-btn" type="button" data-act="probe" data-id="' + esc(a.id) + '" title="测试连接">◎</button>'
        + (String(a.instance_id).indexOf("i-") === 0
          ? '<button class="icon-btn blue" type="button" data-act="eip" data-id="' + esc(a.id) + '" title="更换 EIP">⇄</button>' : "")
        + '<button class="icon-btn danger" type="button" data-act="del-account" data-id="' + esc(a.id) + '" title="删除">✕</button>'
        + "</div></td></tr>";
    }).join("");
    return head
      + '<div class="card"><div class="table-wrap"><table class="accounts-table"><thead><tr>'
      + "<th>#</th><th>名称</th><th>实例 ID</th><th>区域</th><th>IP</th><th>分组</th><th>流量</th><th>状态</th><th>操作</th>"
      + "</tr></thead><tbody>" + rows + "</tbody></table></div></div>";
  }

  /* ---------- groups ---------- */
  function groupsBody() {
    var gs = groups();
    var head = '<div class="row" style="justify-content:space-between;align-items:center;margin-bottom:12px">'
      + '<div><b style="font-size:16px">分组列表</b>'
      + '<div class="muted">1 个分组 = 1 个 IP 池 + 最多 1 个域名</div></div>'
      + '<button class="btn" type="button" data-action="add-group">+ 新建分组</button></div>';
    if (!gs.length) {
      return head + '<div class="card"><div class="muted">尚未创建分组，全部实例按全局模式调度。</div></div>';
    }
    var cards = gs.map(function (g) {
      var members = (summary().members || {})[g.name] || [];
      var doms = domains().filter(function (d) { return d.group === g.name; });
      var memberRows = members.length
        ? members.map(function (id) {
            var a = accountById(id) || {};
            return '<div style="white-space:nowrap;margin:2px 0">' + dotEl(a.status_dot, a.status_label)
              + esc(a.name || id) + ' <span class="muted">' + esc(a.public_ip || "") + "</span></div>";
          }).join("")
        : '<div class="muted">组内暂无实例</div>';
      var domRow = doms.length
        ? doms.map(function (d) {
            return '<div class="row" style="justify-content:space-between;gap:8px">'
              + "<span>" + esc(d.name) + "</span>"
              + '<span class="muted">' + esc(d.current_ip || "—") + "</span></div>";
          }).join("")
        : '<div class="muted">未绑定域名</div>';
      return '<div class="card server-card" data-group="' + esc(g.name) + '" style="margin-bottom:0;display:flex;flex-direction:column">'
        + '<div class="row" style="justify-content:space-between;align-items:flex-start">'
        + "<div><b style=\"font-size:16px\">" + esc(g.name) + "</b>"
        + '<span class="pill blue" style="margin-left:6px">' + esc(modeLabel(g.switch_mode || settings().switch_mode)) + "</span>"
        + (g.paused ? '<span class="pill gray" style="margin-left:6px">已暂停</span>' : "")
        + "</div>"
        + '<button class="switch' + (g.paused ? "" : " on") + '" type="button" data-toggle-group="' + esc(g.name) + '" title="启用 / 暂停分组"></button>'
        + "</div>"
        + '<div class="stats">'
        + '<div class="stat"><span>实例</span><b>' + members.length + "</b></div>"
        + '<div class="stat"><span>域名</span><b>' + doms.length + "</b></div>"
        + '<div class="stat"><span>间隔</span><b>' + (g.dynamic_interval_minutes || g.custom_interval_minutes || (g.interval_hours ? g.interval_hours * 60 : 30)) + " 分</b></div>"
        + "</div>"
        + '<div style="margin-top:12px;padding-top:10px;border-top:1px dashed var(--border)">' + memberRows + "</div>"
        + '<div style="margin-top:8px;padding-top:8px;border-top:1px dashed var(--border)">' + domRow + "</div>"
        + '<div class="row" style="justify-content:flex-end;margin-top:12px;gap:6px">'
        + '<button class="btn btn-sm" type="button" data-act="edit-group" data-name="' + esc(g.name) + '">编辑</button>'
        + '<button class="btn btn-sm" type="button" data-act="del-group" data-name="' + esc(g.name) + '">删除</button>'
        + "</div></div>";
    }).join("");
    return head + '<div class="grid2">' + cards + "</div>";
  }

  /* ---------- domains ---------- */
  function domainsBody() {
    var list = domains();
    var s = settings();
    var rows = list.map(function (d, i) {
      var cur = accountById(d.current_account_id);
      var editing = state.editingDomain === d.index;
      var nameCell = editing
        ? '<input data-dom-name="' + d.index + '" value="' + esc(d.name) + '" style="width:100%">'
        : "<b>" + esc(d.name) + "</b>";
      var groupCell = editing
        ? '<select data-dom-group="' + d.index + '"><option value="">未分组</option>'
          + groups().map(function (g) {
              var bound = domains().some(function (x) { return x.index !== d.index && x.group === g.name; });
              return '<option value="' + esc(g.name) + '"' + (d.group === g.name ? " selected" : "") + (bound ? " disabled" : "") + ">"
                + esc(g.name) + (bound ? "（已绑定）" : "") + "</option>";
            }).join("") + "</select>"
        : groupName(d.group) + (d.group ? '<br><span class="pill">' + esc(modeLabel(groupMode(d.group))) + "</span>" : "");
      var actions = editing
        ? '<div class="row list-actions" style="gap:6px">'
          + '<button class="icon-btn" type="button" data-act="cancel-domain" title="取消">✕</button>'
          + '<button class="icon-btn danger" type="button" data-act="del-domain" data-index="' + d.index + '" title="删除">🗑</button></div>'
        : '<div class="row list-actions" style="gap:6px">'
          + '<button class="icon-btn" type="button" data-act="edit-domain" data-index="' + d.index + '" title="编辑">✎</button></div>';
      return "<tr>"
        + '<td title="优先顺序">' + (i + 1) + "</td>"
        + "<td>" + nameCell + "</td>"
        + "<td>" + groupCell + "</td>"
        + "<td>" + esc(d.zone || "自动发现") + "</td>"
        + "<td>" + dotEl(cur && cur.status_dot, cur && cur.status_label) + "A " + esc(d.current_ip || "—")
        + '<br><span class="muted">' + (d.fallback_active ? "备用地址生效中" : (cur ? esc(cur.name) : "")) + "</span></td>"
        + '<td><span class="pill blue">' + esc(d.record_type) + '</span><br><span class="muted">TTL ' + d.ttl + "</span></td>"
        + "<td>" + actions + "</td></tr>";
    }).join("");

    return '<div class="card">'
      + '<div style="margin-bottom:12px"><b style="font-size:16px">域名列表</b></div>'
      + (list.length
        ? '<div class="table-wrap"><table class="domains-table"><thead><tr>'
          + "<th>优先顺序</th><th>域名</th><th>分组</th><th>Zone</th><th>当前记录快照</th><th>记录设置</th><th>操作</th>"
          + "</tr></thead><tbody>" + rows + "</tbody></table></div>"
        : '<div class="muted">尚未添加域名。</div>')
      + '<div class="row" style="justify-content:flex-end;margin-top:12px">'
      + '<button class="btn" type="button" data-action="add-domain">+ 添加域名</button></div>'
      + "</div>"
      + '<div class="card"><h2>DDNS 设置</h2>'
      + '<div class="form2">'
      + '<div><label class="req">默认 Zone</label>'
      + '<input data-setting="cloudflare_zone" value="' + esc(s.cloudflare_zone || "") + '" placeholder="Zone 名，如 domainname.com"></div>'
      + '<div><label class="lbl">账户邮箱</label>'
      + '<input data-setting="cloudflare_email" value="' + esc(s.cloudflare_email || "") + '" placeholder="Cloudflare 账户邮箱"></div>'
      + '<div><label class="req">Cloudflare API Token</label>'
      + '<input type="password" data-setting="cloudflare_token" value="" placeholder="'
      + (s.cloudflare_configured ? "已配置，留空保持不变" : "未配置，填写 Cloudflare API Token") + '">'
      + '<p class="muted">' + (s.cloudflare_configured ? "已配置。留空保存时保持不变，填了新值才更新。" : "未配置。填写后才能执行 DDNS 更新。") + "</p></div>"
      + '<div><label class="req">备用地址</label>'
      + '<input data-setting="fallback_address" value="' + esc(s.fallback_address || "") + '">'
      + '<p class="muted">池内无可分配实例时指向这里</p></div>'
      + "</div></div>";
  }

  /* ---------- config ---------- */
  function settingsSubBody() {
    var s = settings();
    var cdt = state.data || {};
    function seg(name, opts, current) {
      return '<div class="seg">' + opts.map(function (o) {
        var on = String(current) === String(o[0]) ? " seg-on" : "";
        return '<button type="button" class="' + on.trim() + '" data-seg="' + name + '" data-val="' + o[0] + '">' + o[1] + "</button>";
      }).join("") + "</div>";
    }
    return '<div class="card"><h2>调度规则</h2>'
      + '<p class="muted">组内字段留空时跟随这里。</p>'
      + '<div class="form2">'
      + '<div><label class="lbl">启用 CDT 调度</label>'
      + '<label class="check"><input type="checkbox" data-setting="enabled" ' + (cdt.enabled ? "checked" : "") + ">启用后才会开关机、切 DNS</label></div>"
      + '<div><label class="lbl">全局切换模式</label>'
      + seg("switch_mode", [["both", "定时+负载"], ["time", "定时轮巡"], ["load_balance", "负载均衡"], ["dynamic", "动态切换"]], s.switch_mode) + "</div>"
      + '<div><label class="req">默认月度额度（GB）</label>'
      + '<input type="number" min="1" data-setting="quota_gb" value="' + esc(s.quota_gb) + '"></div>'
      + '<div><label class="req">保护阈值（%）</label>'
      + '<input type="number" min="1" max="100" data-setting="protection_threshold_pct" value="' + esc(s.protection_threshold_pct) + '"></div>'
      + '<div><label class="lbl">差值判定</label>'
      + seg("switch_diff_mode", [["percent", "按百分比"], ["gb", "按 GB"]], s.switch_diff_mode) + "</div>"
      + '<div><label class="req">差值阈值（%）</label>'
      + '<input type="number" min="0" data-setting="switch_diff_pct" value="' + esc(s.switch_diff_pct) + '"></div>'
      + '<div><label class="req">差值阈值（GB）</label>'
      + '<input type="number" min="0" data-setting="switch_diff_gb" value="' + esc(s.switch_diff_gb) + '"></div>'
      + '<div><label class="req">动态模式间隔（分钟）</label>'
      + '<input type="number" min="30" data-setting="dynamic_interval_minutes" value="' + esc(s.dynamic_interval_minutes) + '"></div>'
      + '<div><label class="lbl">超阈值动作</label>'
      + seg("exclusion_action", [["none", "只踢出"], ["stop", "停机"], ["stop_charging", "节省停机"]], s.exclusion_action) + "</div>"
      + '<div><label class="lbl">闲时动作</label>'
      + seg("idle_action", [["none", "不处理"], ["stop", "停机"], ["stop_charging", "节省停机"]], s.idle_action) + "</div>"
      + '<div><label class="req">间隔切换（小时）</label>'
      + '<input type="number" min="0" max="24" data-setting="interval_hours" value="' + esc(s.interval_hours) + '"></div>'
      + '<div><label class="req">自定义间隔（分钟）</label>'
      + '<input type="number" min="0" max="1440" data-setting="custom_interval_minutes" value="' + esc(s.custom_interval_minutes) + '"></div>'
      + '<div><label class="req">间隔起点</label>'
      + '<input data-setting="interval_start_time" value="' + esc(s.interval_start_time) + '"></div>'
      + '<div><label class="lbl">每天固定切换</label>'
      + '<input data-setting="fixed_switch_time" value="' + esc(s.fixed_switch_time) + '" placeholder="HH:MM，留空不启用"></div>'
      + '<div><label class="lbl">按时间切换方式</label>'
      + seg("time_switch_mode", [["", "自动"], ["interval", "间隔"], ["fixed_time", "固定时刻"], ["off", "关闭"]], s.time_switch_mode) + "</div>"
      + '<div><label class="req">用量回落动作</label>'
      + seg("threshold_recovery_action", [["start", "自动拉起"], ["keep_stopped", "保持停机"]], s.threshold_recovery_action) + "</div>"
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px;gap:8px">'
      + '<button class="btn ghost" type="button" data-action="run-dry">演练调度</button>'
      + '<button class="btn ghost" type="button" data-action="run-now">立即调度</button>'
      + '<button class="btn" type="button" data-action="save-settings">保存调度规则</button>'
      + "</div></div>";
  }

  function accountSubBody() {
    var web = (state.sites && state.sites.web) || {};
    return '<div class="card"><h2>网页登录</h2>'
      + '<div class="form2">'
      + '<div><label class="req">用户名</label>'
      + '<input data-web="username" value="' + esc(web.username || "admin") + '"></div>'
      + '<div><label class="req">新密码</label>'
      + '<input type="password" data-web="password" placeholder="已保存，留空不修改"></div>'
      + '<div><label class="req">确认新密码</label>'
      + '<input type="password" data-web="password_confirm" placeholder="再次输入"></div>'
      + '<div><label class="lbl">监听方式</label>'
      + '<select data-web="host"><option value="127.0.0.1"' + (web.host === "127.0.0.1" ? " selected" : "") + ">仅本机</option>"
      + '<option value="0.0.0.0"' + (web.host === "0.0.0.0" ? " selected" : "") + ">所有网卡</option></select></div>"
      + '<div><label class="req">端口</label>'
      + '<input type="number" min="1024" max="65535" data-web="port" value="' + esc(web.port) + '"></div>'
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px">'
      + '<button class="btn" type="button" data-action="save-web">保存并应用</button></div>'
      + '<p class="muted" style="margin-top:10px">修改监听地址或端口后需要重启后台服务。</p>'
      + "</div>"
      + '<div class="card"><h2>界面风格</h2>'
      + '<p class="muted">只改强调色与明暗，不改布局。</p>'
      + '<div class="theme-grid" style="margin-top:10px">'
      + ACCENTS.map(function (a) {
          var sel = currentAccent() === a.id;
          return '<button type="button" class="theme-card' + (sel ? " sel" : "") + '" data-set-accent="' + a.id + '">'
            + '<span class="theme-swatch" style="background:linear-gradient(135deg,#fff3,' + a.color + ')">'
            + (sel ? '<span class="theme-check">✓</span>' : "") + "</span>"
            + '<span class="theme-name">' + a.zh + "</span>"
            + '<span class="theme-en">' + a.en + "</span></button>";
        }).join("")
      + "</div></div>";
  }

  function otherSubBody() {
    var s = settings();
    var m = (state.sites && state.sites.settings) || {};
    return '<div class="card"><h2>站点信息</h2>'
      + '<div class="form2">'
      + '<div><label class="lbl">站点名称</label>'
      + '<input data-setting="site_name" value="' + esc(s.site_name || "") + '" placeholder="留空显示 Aliyun Guard"></div>'
      + '<div><label class="lbl">站点介绍</label>'
      + '<input data-setting="site_intro" value="' + esc(s.site_intro || "") + '" placeholder="显示在标题下方"></div>'
      + '<div><label class="lbl">每日报告时间</label>'
      + '<input data-setting="daily_report_time" value="' + esc(s.daily_report_time || "00:00") + '"></div>'
      + '<div><label class="lbl">调度检查间隔（分钟）</label>'
      + '<input type="number" min="1" max="1440" data-setting="check_interval_minutes" value="' + esc(s.check_interval_minutes) + '"></div>'
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px">'
      + '<button class="btn" type="button" data-action="save-settings">保存站点信息</button></div>'
      + "</div>"
      + '<div class="card"><h2>实例保活（按实例 CDT 阈值）</h2>'
      + '<p class="muted">这一层独立于流量调度，用于单实例的流量止损。</p>'
      + '<div class="form2">'
      + '<div><label class="req">检测间隔（秒）</label>'
      + '<input type="number" min="60" max="86400" data-mgmt="interval_seconds" value="' + esc(m.interval_seconds) + '"></div>'
      + '<div><label class="req">账单缓存（秒）</label>'
      + '<input type="number" min="300" max="86400" data-mgmt="billing_cache_seconds" value="' + esc(m.billing_cache_seconds) + '"></div>'
      + '<div><label class="req">开机确认等待（秒）</label>'
      + '<input type="number" min="0" max="600" data-mgmt="start_wait_seconds" value="' + esc(m.start_wait_seconds) + '"></div>'
      + '<div><label class="req">关机确认等待（秒）</label>'
      + '<input type="number" min="0" max="600" data-mgmt="stop_wait_seconds" value="' + esc(m.stop_wait_seconds) + '"></div>'
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px">'
      + '<button class="btn" type="button" data-action="save-mgmt">保存保活设置</button></div>'
      + "</div>";
  }

  function notifySubBody() {
    var s = settings();
    var tg = (state.sites && state.sites.telegram) || {};
    return '<div class="card"><h2>Telegram 通知</h2>'
      + '<div class="form2">'
      + '<div><label class="req">Bot Token</label>'
      + '<input type="password" data-tg="bot_token" placeholder="' + (tg.bot_token_configured ? "已保存，留空不修改" : "尚未配置") + '"></div>'
      + '<div><label class="req">Chat ID</label>'
      + '<input data-tg="chat_id" value="' + esc(tg.chat_id || "") + '"></div>'
      + "</div>"
      + '<div style="margin-top:12px">'
      + '<label class="check"><input type="checkbox" data-setting="notify_threshold_alarm" ' + (s.notify_threshold_alarm ? "checked" : "") + ">80% 阈值告警</label>"
      + '<label class="check"><input type="checkbox" data-setting="notify_group_change" ' + (s.notify_group_change ? "checked" : "") + ">分组切换通知</label>"
      + '<label class="check"><input type="checkbox" data-setting="notify_eip_replace" ' + (s.notify_eip_replace ? "checked" : "") + ">更换 EIP 通知</label>"
      + '<label class="check"><input type="checkbox" data-setting="daily_report_enabled" ' + (s.daily_report_enabled ? "checked" : "") + ">启用每日报告</label>"
      + "</div>"
      + '<div class="row" style="justify-content:flex-end;margin-top:14px;gap:8px">'
      + '<button class="btn ghost" type="button" data-action="test-tg">发送测试消息</button>'
      + '<button class="btn ghost" type="button" data-action="send-report">发送日报</button>'
      + '<button class="btn" type="button" data-action="save-tg">保存通知设置</button>'
      + "</div></div>"
      + '<div class="card"><h2>每日报告预览</h2>'
      + '<div id="reportPreview" class="report-card muted">点击右上「发送日报」前可先加载预览。</div>'
      + '<div class="row" style="justify-content:flex-end;margin-top:12px">'
      + '<button class="btn ghost" type="button" data-action="preview-report">加载预览</button></div>'
      + "</div>";
  }

  function logsSubBody() {
    var data = state.data || {};
    var st = data.state || {};
    var files = (state.sites && state.sites.rollback_snapshots) || [];
    return '<div class="card"><h2>调度统计</h2>'
      + '<div class="stats">'
      + '<div class="stat"><span>账号</span><b>' + (summary().accounts || 0) + "</b></div>"
      + '<div class="stat"><span>分组</span><b>' + (summary().groups || 0) + "</b></div>"
      + '<div class="stat"><span>域名</span><b>' + (summary().domains || 0) + "</b></div>"
      + '<div class="stat"><span>已踢出</span><b>' + (summary().evicted || 0) + "</b></div>"
      + '<div class="stat"><span>上次调度</span><b>' + esc(st.last_planned_at || "尚未执行") + "</b></div>"
      + "</div>"
      + (st.last_summary ? '<p class="muted" style="margin-top:12px">' + esc(st.last_summary) + "</p>" : "")
      + "</div>"
      + '<div class="card"><h2>最近日志</h2>'
      + '<pre id="logView">正在读取…</pre>'
      + '<div class="row" style="justify-content:flex-end;margin-top:10px">'
      + '<button class="btn ghost" type="button" data-action="load-logs">刷新日志</button></div>'
      + "</div>"
      + (st.refresh_errors && st.refresh_errors.length
        ? '<div class="card"><h2>刷新错误</h2><pre>' + esc(st.refresh_errors.join("\n")) + "</pre></div>"
        : "");
  }

  function configBody() {
    var map = {
      settings: settingsSubBody,
      account: accountSubBody,
      other: otherSubBody,
      notify: notifySubBody,
      logs: logsSubBody,
    };
    return (map[state.subTab] || settingsSubBody)();
  }

  /* ---------- render ---------- */
  function render() {
    renderNav();
    var body = $("tabBody");
    var header = $("siteName");
    var intro = $("siteIntro");
    var s = settings();
    if (header) header.textContent = s.site_name || "Aliyun Guard";
    if (intro) intro.textContent = s.site_intro || "掌握账户流量、VPS 状态和域名分配。";
    if ($("footerText")) {
      $("footerText").textContent = "Aliyun Guard · CDT 调度面板"
        + (state.data && state.data.enabled ? "" : " · 调度未启用");
    }
    var notice = $("noticeBox");
    var msgs = [];
    if (state.data && !state.data.enabled) msgs.push("CDT 调度未启用：当前只监控，不开关机、不切 DNS。");
    var errs = (state.data && state.data.state && state.data.state.refresh_errors) || [];
    errs.slice(0, 3).forEach(function (e) { msgs.push(e); });
    if (msgs.length) { notice.hidden = false; notice.textContent = msgs.join("；"); }
    else { notice.hidden = true; notice.textContent = ""; }

    if (!state.data) { body.innerHTML = '<div class="card"><div class="muted">正在加载…</div></div>'; return; }
    if (state.tab === "dash") body.innerHTML = dashBody();
    else if (state.tab === "accounts") body.innerHTML = accountsBody();
    else if (state.tab === "groups") body.innerHTML = groupsBody();
    else if (state.tab === "domains") body.innerHTML = domainsBody();
    else if (state.tab === "logs") {
      body.innerHTML = logsSubBody();
      loadLogs();
    }
    else body.innerHTML = configBody();
    bindBody();
  }

  function bindBody() {
    document.querySelectorAll("[data-dash]").forEach(function (el) {
      el.addEventListener("click", function () {
        state.dashSort = state.dashSort === el.dataset.dash ? null : el.dataset.dash;
        render();
      });
    });
    document.querySelectorAll("[data-view]").forEach(function (el) {
      el.addEventListener("click", function () {
        if (el.dataset.view === "dash") state.viewMode = state.viewMode === "card" ? "list" : "card";
        else state.acctViewMode = state.acctViewMode === "card" ? "list" : "card";
        render();
      });
    });
    document.querySelectorAll("[data-sort]").forEach(function (el) {
      el.addEventListener("click", function () {
        state.dashSort = state.dashSort === el.dataset.sort ? null : el.dataset.sort;
        render();
      });
    });
    document.querySelectorAll("[data-account]").forEach(function (el) {
      el.addEventListener("click", function (ev) {
        if (ev.target.closest("[data-act]")) return;
        state.selected = state.selected === el.dataset.account ? null : el.dataset.account;
        render();
      });
    });
    document.querySelectorAll("[data-act]").forEach(function (el) {
      el.addEventListener("click", function (ev) { ev.stopPropagation(); handleAction(el.dataset.act, el.dataset); });
    });
    document.querySelectorAll("[data-action]").forEach(function (el) {
      el.addEventListener("click", function () { handleAction(el.dataset.action, el.dataset); });
    });
    document.querySelectorAll("[data-seg]").forEach(function (el) {
      el.addEventListener("click", function () { saveSetting(el.dataset.seg, el.dataset.val); });
    });
    document.querySelectorAll("[data-toggle-group]").forEach(function (el) {
      el.addEventListener("click", function () {
        var g = null;
        groups().forEach(function (x) { if (x.name === el.dataset.toggleGroup) g = x; });
        if (!g) return;
        api("/api/cdt/groups/" + g.index + "/pause", { method: "POST", body: { paused: !g.paused } })
          .then(function () { toast("已更新分组状态"); loadAll(); })
          .catch(function (e) { toast(e.message, true); });
      });
    });
    document.querySelectorAll("[data-dom-name],[data-dom-group]").forEach(function (el) {
      el.addEventListener("change", function () { saveDomainInline(Number(el.dataset.domName || el.dataset.domGroup)); });
    });
  }

  function saveSetting(field, value) {
    var body = {};
    body[field] = value;
    api("/api/cdt/settings", { method: "POST", body: body })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveDomainInline(index) {
    var nameEl = document.querySelector('[data-dom-name="' + index + '"]');
    var groupEl = document.querySelector('[data-dom-group="' + index + '"]');
    var d = null;
    domains().forEach(function (x) { if (x.index === index) d = x; });
    if (!d) return;
    var name = nameEl ? nameEl.value.trim() : d.name;
    var group = groupEl ? groupEl.value : d.group;
    if (!name) { toast("请填写域名", true); return; }
    if (name === d.name && group === d.group) return;
    api("/api/cdt/domains/" + index + "/save", {
      method: "POST",
      body: { name: name, group: group, zone: d.zone, record_type: d.record_type, ttl: d.ttl, priority: d.priority },
    }).then(function () { toast("已保存"); state.editingDomain = null; loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  /* ---------- modal ---------- */
  function openModal(html) {
    $("modalBox").innerHTML = html;
    $("modalOverlay").hidden = false;
  }
  function closeModal() { $("modalOverlay").hidden = true; $("modalBox").innerHTML = ""; }
  $("modalOverlay").addEventListener("click", function (ev) {
    if (ev.target === $("modalOverlay")) closeModal();
  });

  // Forms are built as arrays and joined: long string concatenations kept
  // slipping a quote and silently truncating the markup.
  function accountForm(a) {
    a = a || {};
    var parts = [
      "<h3>" + (a.id ? "编辑实例" : "添加实例") + "</h3>",
      '<div class="form2">',
      '<div><label class="req">名称 *</label><input data-f="name" value="' + esc(a.name || "") + '"></div>',
      '<div><label class="req">区域 *</label><input data-f="region" value="' + esc(a.region || "cn-hongkong") + '"></div>',
      '<div><label class="req">实例 ID *</label><input data-f="instance_id" value="' + esc(a.instance_id || "") + '"></div>',
      '<div><label class="lbl">账单站点</label><select data-f="site">',
      '<option value="global"' + (siteKey(a.site) !== "cn" ? " selected" : "") + '>国际站</option>',
      '<option value="cn"' + (siteKey(a.site) === "cn" ? " selected" : "") + '>中国站</option></select></div>',
      '<div><label class="req">AccessKey ID *</label><input data-f="access_key_id" value="" placeholder="'
        + (a.access_key_configured ? "已保存，留空不修改" : "LTAI…") + '"></div>',
      '<div><label class="req">AccessKey Secret</label><input type="password" data-f="access_key_secret" value="" placeholder="留空保留原值"></div>',
      '<div><label class="req">月度额度（GB）</label><input type="number" min="1" data-f="quota_gb" value="' + esc(a.quota_gb || 200) + '"></div>',
      '<div><label class="lbl">保护阈值（%）</label><input type="number" min="1" max="100" data-f="protection_threshold_pct" value="'
        + esc(a.protection_threshold_pct || "") + '" placeholder="留空跟随全局"></div>',
      '<div><label class="lbl">每日开机</label><input data-f="daily_on_time" value="' + esc(a.daily_on_time || "08:00") + '"></div>',
      '<div><label class="lbl">每日关机</label><input data-f="daily_off_time" value="' + esc(a.daily_off_time || "20:00") + '"></div>',
      "</div>",
    ];
    var picker = groups().map(function (g) {
      var on = (a.group_ids || []).indexOf(g.name) >= 0;
      return '<button type="button" class="' + (on ? "seg-on" : "") + '" data-pick-group="' + esc(g.name) + '">'
        + esc(g.name) + "</button>";
    }).join("");
    parts.push(
      '<div style="margin-top:10px"><label class="lbl">加入分组</label><div class="seg">'
        + (picker || '<span class="muted">尚未创建分组</span>') + "</div></div>"
    );
    parts.push('<div style="margin-top:12px">');
    parts.push('<label class="check"><input type="checkbox" data-f="ddns_enabled" '
      + (a.ddns_enabled !== false ? " checked" : "") + ">参与 DDNS 分配池</label>");
    parts.push('<label class="check"><input type="checkbox" data-f="daily_schedule_enabled" '
      + (a.daily_schedule_enabled ? " checked" : "") + ">启用每日开关机窗口</label>");
    parts.push('<label class="check"><input type="checkbox" data-f="billing_enabled" '
      + (a.billing_enabled !== false ? " checked" : "") + ">查询 BSS 账单</label>");
    parts.push("</div>");
    parts.push('<div class="row" style="justify-content:flex-end;margin-top:16px;gap:8px">');
    parts.push('<button class="btn ghost" type="button" data-close-modal>取消</button>');
    parts.push('<button class="btn" type="button" data-save-account="' + esc(a.id || "") + '">保存</button></div>');
    return parts.join("");
  }

  function groupForm(g) {
    g = g || {};
    var parts = [
      "<h3>" + (g.name ? "编辑分组" : "新建分组") + "</h3>",
      '<div class="form2">',
      '<div><label class="req">分组名称 *</label><input data-gf="name" value="' + esc(g.name || "") + '"></div>',
      '<div><label class="lbl">切换模式</label><select data-gf="switch_mode">',
      '<option value=""' + (!g.switch_mode ? " selected" : "") + ">跟随全局</option>",
      '<option value="time"' + (g.switch_mode === "time" ? " selected" : "") + ">定时轮巡</option>",
      '<option value="load_balance"' + (g.switch_mode === "load_balance" ? " selected" : "") + ">负载均衡</option>",
      '<option value="dynamic"' + (g.switch_mode === "dynamic" ? " selected" : "") + ">动态切换</option></select></div>",
      '<div><label class="lbl">间隔（小时）</label><input type="number" min="0" max="24" data-gf="interval_hours" value="' + esc(g.interval_hours || "") + '"></div>',
      '<div><label class="lbl">动态间隔（分钟）</label><input type="number" min="30" max="1440" data-gf="dynamic_interval_minutes" value="' + esc(g.dynamic_interval_minutes || "") + '"></div>',
      '<div><label class="lbl">每天固定切换</label><input data-gf="fixed_switch_time" value="' + esc(g.fixed_switch_time || "") + '" placeholder="HH:MM"></div>',
      '<div><label class="lbl">差值（%）</label><input type="number" min="0" data-gf="switch_diff_pct" value="' + esc(g.switch_diff_pct || "") + '"></div>',
      "</div>",
      '<div style="margin-top:12px"><label class="check"><input type="checkbox" data-gf="paused" '
        + (g.paused ? " checked" : "") + ">暂停该分组（域名指向 0.0.0.0）</label></div>",
      '<div class="row" style="justify-content:flex-end;margin-top:16px;gap:8px">',
      '<button class="btn ghost" type="button" data-close-modal>取消</button>',
      '<button class="btn" type="button" data-save-group="' + esc(g.index == null ? "" : g.index) + '">保存</button></div>',
    ];
    return parts.join("");
  }

  function domainForm(d) {
    d = d || {};
    var groupOptions = groups().map(function (g) {
      return '<option value="' + esc(g.name) + '">' + esc(g.name) + "</option>";
    }).join("");
    return [
      "<h3>添加域名</h3>",
      '<div style="margin-top:4px"><label class="req">域名 *</label>',
      '<input data-df="name" placeholder="域名，如 www.example.xyz" value="' + esc(d.name || "") + '"></div>',
      '<div class="form2">',
      '<div><label class="lbl">Zone</label><input data-df="zone" placeholder="留空自动推导" value="' + esc(d.zone || "") + '"></div>',
      '<div><label class="lbl">分组</label><select data-df="group"><option value="">未分组</option>',
      groupOptions + "</select></div>",
      '<div><label class="lbl">记录类型</label><select data-df="record_type">',
      ["A", "AAAA", "CNAME"].map(function (t) { return '<option value="' + t + '">' + t + "</option>"; }).join(""),
      "</select></div>",
      '<div><label class="lbl">TTL</label><input type="number" min="1" data-df="ttl" value="1"></div>',
      "</div>",
      '<div class="row" style="justify-content:flex-end;margin-top:16px;gap:8px">',
      '<button class="btn ghost" type="button" data-close-modal>取消</button>',
      '<button class="btn" type="button" data-save-domain>添加</button></div>',
    ].join("");
  }

  document.addEventListener("click", function (ev) {
    if (ev.target.closest("[data-close-modal]")) { closeModal(); return; }
    var pick = ev.target.closest("[data-pick-group]");
    if (pick) { pick.classList.toggle("seg-on"); return; }
    var saveAcct = ev.target.closest("[data-save-account]");
    if (saveAcct) { submitAccount(saveAcct.dataset.saveAccount); return; }
    var saveGroup = ev.target.closest("[data-save-group]");
    if (saveGroup) { submitGroup(saveGroup.dataset.saveGroup); return; }
    var saveDom = ev.target.closest("[data-save-domain]");
    if (saveDom) { submitDomain(); return; }
  });

  function fieldVal(name) {
    var el = document.querySelector('[data-f="' + name + '"]');
    return el ? el.value : "";
  }
  function fieldChecked(name) {
    var el = document.querySelector('[data-f="' + name + '"]');
    return el ? el.checked : false;
  }

  function submitAccount(id) {
    var picked = [];
    document.querySelectorAll("[data-pick-group].seg-on").forEach(function (b) { picked.push(b.dataset.pickGroup); });
    var body = {
      name: fieldVal("name").trim(),
      region: fieldVal("region").trim(),
      instance_id: fieldVal("instance_id").trim(),
      site: fieldVal("site"),
      quota_gb: Number(fieldVal("quota_gb") || 200),
      priority: 0,
      protection_threshold_pct: fieldVal("protection_threshold_pct") === "" ? "" : Number(fieldVal("protection_threshold_pct")),
      daily_on_time: fieldVal("daily_on_time") || "08:00",
      daily_off_time: fieldVal("daily_off_time") || "20:00",
      ddns_enabled: fieldChecked("ddns_enabled"),
      daily_schedule_enabled: fieldChecked("daily_schedule_enabled"),
      billing_enabled: fieldChecked("billing_enabled"),
      group_ids: picked,
    };
    var ak = fieldVal("access_key_id").trim();
    var sk = fieldVal("access_key_secret").trim();
    if (ak) body.access_key_id = ak;
    if (sk) body.access_key_secret = sk;
    if (!body.name || !body.instance_id) { toast("名称和实例 ID 必填", true); return; }
    var url = id ? "/api/cdt/accounts/" + id + "/save" : "/api/cdt/accounts";
    api(url, { method: "POST", body: body })
      .then(function () { closeModal(); toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function submitGroup(index) {
    function v(name) {
      var el = document.querySelector('[data-gf="' + name + '"]');
      return el ? el.value : "";
    }
    function c(name) {
      var el = document.querySelector('[data-gf="' + name + '"]');
      return el ? el.checked : false;
    }
    var body = {
      name: v("name").trim(),
      switch_mode: v("switch_mode"),
      interval_hours: v("interval_hours") === "" ? null : Number(v("interval_hours")),
      dynamic_interval_minutes: v("dynamic_interval_minutes") === "" ? null : Number(v("dynamic_interval_minutes")),
      fixed_switch_time: v("fixed_switch_time"),
      switch_diff_pct: v("switch_diff_pct") === "" ? null : Number(v("switch_diff_pct")),
      paused: c("paused"),
    };
    if (!body.name) { toast("分组名称必填", true); return; }
    var url = index !== "" ? "/api/cdt/groups/" + index + "/save" : "/api/cdt/groups";
    api(url, { method: "POST", body: body })
      .then(function () { closeModal(); toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function submitDomain() {
    function v(name) {
      var el = document.querySelector('[data-df="' + name + '"]');
      return el ? el.value : "";
    }
    var body = {
      name: v("name").trim(),
      zone: v("zone").trim(),
      group: v("group"),
      record_type: v("record_type") || "A",
      ttl: Number(v("ttl") || 1),
      priority: 0,
      enabled: true,
    };
    if (!body.name) { toast("域名必填", true); return; }
    api("/api/cdt/domains", { method: "POST", body: body })
      .then(function () { closeModal(); toast("已添加"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  /* ---------- actions ---------- */
  function handleAction(action, data) {
    var id = data.id;
    var index = Number(data.index);
    if (action === "add-account") { state.editingAccount = null; openModal(accountForm(null)); return; }
    if (action === "edit-account") { openModal(accountForm(accountById(id))); return; }
    if (action === "del-account") {
      if (!confirm("确认删除该实例？")) return;
      var a = accountById(id);
      var idx = accounts().indexOf(a);
      api("/api/cdt/accounts/" + idx + "/delete", { method: "POST", body: {} })
        .then(function () { toast("已删除"); loadAll(); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "probe") {
      var ai = accounts().indexOf(accountById(id));
      api("/api/cdt/accounts/" + ai + "/probe", { method: "POST", body: {} })
        .then(function (r) {
          var res = r.result || {};
          toast("连接正常：" + ((res.instance && res.instance.status) || "未知") + " · 流量 " + fmtGb(res.traffic_gb) + " GB");
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "eip") {
      if (!confirm("更换该实例的 EIP？期间公网会短暂中断。")) return;
      var ei = accounts().indexOf(accountById(id));
      toast("正在更换 EIP…");
      api("/api/cdt/accounts/" + ei + "/eip", { method: "POST", body: { account_id: id } })
        .then(function (r) {
          var res = r.result || {};
          toast("EIP 已更换：" + res.old_ip + " → " + res.new_ip + (res.warning ? "（有告警）" : ""));
          loadAll();
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "add-group") { openModal(groupForm(null)); return; }
    if (action === "edit-group") {
      var g = null;
      groups().forEach(function (x) { if (x.name === data.name) g = x; });
      openModal(groupForm(g));
      return;
    }
    if (action === "del-group") {
      if (!confirm("确认删除分组 " + data.name + "？")) return;
      var gi = groups().indexOf(groups().filter(function (x) { return x.name === data.name; })[0]);
      api("/api/cdt/groups/" + gi + "/delete", { method: "POST", body: {} })
        .then(function () { toast("已删除"); loadAll(); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "add-domain") { openModal(domainForm(null)); return; }
    if (action === "edit-domain") { state.editingDomain = index; render(); return; }
    if (action === "cancel-domain") { state.editingDomain = null; render(); return; }
    if (action === "del-domain") {
      if (!confirm("确认删除该域名？不会删除 Cloudflare 记录。")) return;
      api("/api/cdt/domains/" + index + "/delete", { method: "POST", body: {} })
        .then(function () { state.editingDomain = null; toast("已删除"); loadAll(); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "run-now" || action === "run-dry") {
      var dry = action === "run-dry";
      api("/api/cdt/run", { method: "POST", body: { dry_run: dry } })
        .then(function (r) {
          var res = r.result || {};
          var ex = res.execution || {};
          toast((dry ? "演练完成：" : "调度完成：") + (res.summary || "")
            + "（动作 " + (ex.executed || []).length + "，失败 " + (ex.failed || []).length + "）");
          loadAll();
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "save-settings") { saveAllSettings(); return; }
    if (action === "save-web") { saveWeb(); return; }
    if (action === "save-mgmt") { saveMgmt(); return; }
    if (action === "save-tg") { saveTelegram(); return; }
    if (action === "test-tg") {
      api("/api/telegram/test", { method: "POST", body: {} })
        .then(function () { toast("测试消息已发送"); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "send-report") {
      api("/api/cdt/report/send", { method: "POST", body: {} })
        .then(function (r) { toast("日报已发送（" + ((r.result || {}).chunks || 1) + " 条）"); })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "preview-report") {
      api("/api/cdt/report/preview")
        .then(function (r) {
          var chunks = r.chunks || [];
          var box = $("reportPreview");
          if (box && chunks.length) {
            box.classList.remove("muted");
            box.innerHTML = chunks.map(function (c) {
              return '<div style="margin-bottom:10px"><div class="report-title">预览</div>'
                + '<div class="report-body">' + esc(c.text) + "</div></div>";
            }).join("");
          }
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
    if (action === "load-logs") {
      api("/api/logs?limit=200")
        .then(function (r) {
          var box = $("logView");
          if (box) box.textContent = (r.lines || []).join("\n") || "没有日志";
        })
        .catch(function (e) { toast(e.message, true); });
      return;
    }
  }

  function loadLogs() {
    var box = $("logView");
    if (!box) return;
    api("/api/logs?limit=300")
      .then(function (r) {
        var lines = r.lines || [];
        box.textContent = lines.length ? lines.join(String.fromCharCode(10)) : "暂无日志";
      })
      .catch(function (e) {
        box.textContent = "读取日志失败：" + e.message;
      });
  }

  function collectSettings() {
    var body = {};
    document.querySelectorAll("[data-setting]").forEach(function (el) {
      var key = el.dataset.setting;
      var type = el.type;
      if (type === "checkbox") body[key] = el.checked;
      else if (el.value !== "") body[key] = el.value;
    });
    return body;
  }

  function saveAllSettings() {
    var body = collectSettings();
    api("/api/cdt/settings", { method: "POST", body: body })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveWeb() {
    var body = { enabled: true, confirm_public: true };
    document.querySelectorAll("[data-web]").forEach(function (el) {
      body[el.dataset.web] = el.value;
    });
    body.port = Number(body.port);
    api("/api/web-settings", { method: "POST", body: body })
      .then(function () { toast("已保存，如改动监听需重启服务"); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveMgmt() {
    var body = {};
    document.querySelectorAll("[data-mgmt]").forEach(function (el) {
      body[el.dataset.mgmt] = Number(el.value);
    });
    api("/api/settings", { method: "POST", body: body })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  function saveTelegram() {
    var body = { chat_id: "", timeout_seconds: 12, retries: 3, control_enabled: true };
    document.querySelectorAll("[data-tg]").forEach(function (el) {
      if (el.value !== "") body[el.dataset.tg] = el.value;
    });
    var settingsBody = collectSettings();
    api("/api/telegram/identity", { method: "POST", body: body })
      .then(function () {
        if (Object.keys(settingsBody).length) {
          return api("/api/cdt/settings", { method: "POST", body: settingsBody });
        }
      })
      .then(function () { toast("已保存"); loadAll(); })
      .catch(function (e) { toast(e.message, true); });
  }

  /* ---------- auth ---------- */
  function showAuth() {
    clearInterval(state.timer);
    state.timer = null;
    state.csrf = null;
    $("appView").hidden = true;
    $("authView").hidden = false;
    renderMenus();
    setTimeout(function () { var u = $("authUser"); if (u) u.focus(); }, 30);
  }

  function showApp() {
    $("authView").hidden = true;
    $("appView").hidden = false;
    renderMenus();
    loadAll();
    clearInterval(state.timer);
    state.timer = setInterval(function () { if (!document.hidden) loadAll(); }, 15000);
  }

  $("authForm").addEventListener("submit", function (ev) {
    ev.preventDefault();
    $("authError").textContent = "";
    var btn = $("authSubmit");
    btn.disabled = true;
    api("/api/login", { method: "POST", body: { username: $("authUser").value, password: $("authPass").value } })
      .then(function (data) {
        state.csrf = data.csrf;
        $("authPass").value = "";
        showApp();
      })
      .catch(function (e) { $("authError").textContent = e.message; })
      .then(function () { btn.disabled = false; });
  });

  $("logoutBtn").addEventListener("click", function () {
    api("/api/logout", { method: "POST", body: {} }).catch(function () {}).then(showAuth);
  });

  // Switching back must clear the remembered choice first, otherwise the
  // classic console's boot redirect sends us straight back here.
  // #backToConsoleBtn is an <a href="/?ui=console">: the query flag both
  // clears the stored choice and stops the console's boot redirect, so it works
  // even if this page's JS was served from cache.

  $("updateCheckBtn").addEventListener("click", function () {
    var button = $("updateCheckBtn");
    button.disabled = true;
    api("/api/update")
      .then(function (data) {
        var current = data.current_version || "";
        if (!data.available) {
          toast("当前已是 v" + current + "，没有新版本");
          return;
        }
        var latest = data.latest_version || "未知";
        api("/api/update/install", { method: "POST", body: { target_version: latest } })
          .then(function () { toast("已开始更新到 v" + latest + "，服务会自动重启"); })
          .catch(function (err) { toast("更新失败：" + err.message, true); });
      })
      .catch(function (err) { toast("检查更新失败：" + err.message, true); })
      .then(function () { button.disabled = false; });
  });

  /* ---------- boot ---------- */
  $("brandMark").innerHTML = '<svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M22 12h-4l-3 9L9 3l-3 9H2"/></svg>';
  $("authMark").innerHTML = $("brandMark").innerHTML;
  renderMenus();

  // ?ui=console forces the classic console and clears the stored choice, so a
  // stale "cdt" can always be escaped even if this page got cached.
  try {
    var uiMatch = /[?&]ui=(console|cdt)(?:$|[&#])/.exec(window.location.search);
    if (uiMatch && uiMatch[1] === "console") {
      localStorage.setItem("ag-ui", "console");
      window.location.replace("/");
    } else {
      localStorage.setItem("ag-ui", "cdt");
    }
  } catch (_) {}

  api("/api/session").then(function (data) {
    if (data.authenticated) { state.csrf = data.csrf; showApp(); }
    else showAuth();
  }).catch(function () { showAuth(); });
})();
