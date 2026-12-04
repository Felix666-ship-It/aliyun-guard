#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Notification templates ported from Alicloud_ECS_CDTPanel.

Two families:

* daily report  — one message per 5 accounts, 4000-char cap, parts are
  numbered 「（第 x/y 部分）」; each account block carries name / status /
  masked IP / traffic / bill / balance / verdict.
* event push    — one short line per event (threshold alarm, group change,
  EIP swap, exclusion, fallback, keepalive), same Chinese wording as the
  panel's notifier.

All builders return plain text plus an HTML variant for Telegram
parse_mode=HTML. Escaping is done here, callers never pre-escape.
"""

import html as html_lib


DAILY_MAX_ACCOUNTS_PER_MESSAGE = 5
DAILY_MAX_CHARS = 4000
DAILY_SEPARATOR = "──────"
MASKED_IP_SUFFIX = ".*.*"

DOT_EMOJI = {
    "green": "🟢",
    "yellow": "🟡",
    "gray": "⚪",
    "red": "🔴",
    "green_pulse": "🟢",
    "red_pulse": "🔴",
}

STATUS_LABELS = {
    "Running": ("🟢", "在线"),
    "Starting": ("🟢", "启动中"),
    "Pending": ("🟢", "启动中"),
    "Stopping": ("🔴", "停止中"),
    "Stopped": ("🔴", "已停机"),
}


def daily_title(site_name):
    name = str(site_name or "").strip() or "AliCloud"
    return "[{}每日报告]".format(name)


def escape(value):
    return html_lib.escape(str(value if value is not None else ""))


def format_money(amount, currency):
    if amount is None:
        return "—"
    try:
        value = float(amount)
    except (TypeError, ValueError):
        return "—"
    code = str(currency or "").strip().upper()
    if code == "CNY":
        return "¥{:.2f}".format(value)
    if code in ("USD", ""):
        return "${:.2f}".format(value)
    return "{:.2f} {}".format(value, currency)


def mask_ip(value):
    text = str(value or "").strip()
    if not text:
        return "—"
    parts = text.split(".")
    if len(parts) == 4:
        return parts[0] + "." + parts[1] + MASKED_IP_SUFFIX
    return text


def status_text(dot, label, status):
    dot = str(dot or "").strip()
    label = str(label or "").strip()
    if dot:
        emoji = DOT_EMOJI.get(dot, "⚪")
        return emoji, label or str(status or "未知")
    status = str(status or "").strip()
    if status in STATUS_LABELS:
        return STATUS_LABELS[status]
    return "🔴", "离线"


def account_warnings(account):
    """Collect the 「评价」 reasons for one account, in panel order."""
    reasons = []
    status = str(account.get("status") or "").strip()
    if account.get("evicted"):
        rate = account.get("usage_rate")
        if rate is not None:
            reasons.append("超阈值已跳出（使用率 {:.2f}% ≥ 阈值）".format(float(rate)))
        else:
            reasons.append("超阈值已跳出")
    if status == "Stopped":
        reasons.append("已停机")
    elif status and status not in ("Running", "Starting", "Pending"):
        reasons.append("离线")
    elif not status:
        reasons.append("状态未知")
    if account.get("traffic_used_gb") is None:
        reasons.append("流量未知")
    bill = account.get("billing_cost")
    if bill is not None:
        try:
            if float(bill) < 0:
                reasons.append("费用异常")
        except (TypeError, ValueError):
            pass
    return reasons


def account_block(account):
    """Render one report block. Returns ``{"html": [...], "text": [...]}``."""
    name = str(account.get("name") or "").strip() or "未命名"
    emoji, label = status_text(
        account.get("status_dot"), account.get("status_label"), account.get("status")
    )
    ip = mask_ip(account.get("public_ip"))

    used = account.get("traffic_used_gb")
    if used is None:
        traffic_html = "📊 流量：<b>—（未知）</b>"
        traffic_text = "📊 流量：—（未知）"
    else:
        percent = ""
        rate = account.get("usage_rate")
        if rate is not None:
            percent = " ({:.2f}%)".format(float(rate))
        traffic_html = "📊 流量：<b>{:.2f}</b> G{}".format(float(used), percent)
        traffic_text = "📊 流量：{:.2f} G{}".format(float(used), percent)

    currency = str(account.get("billing_currency") or "USD").strip() or "USD"
    balance_currency = (
        str(account.get("billing_balance_currency") or "").strip() or currency
    )
    cost = format_money(account.get("billing_cost"), currency)
    balance = format_money(account.get("billing_balance"), balance_currency)

    reasons = account_warnings(account)
    verdict = "✅" if not reasons else "⚠️ " + "、".join(reasons)

    html_lines = [
        "👤 名称：<b>{}</b>".format(escape(name)),
        "💻 状态：<b>{}（{}）</b>".format(label, emoji),
        "🌐 IP：<b>{}</b>".format(escape(ip)),
        traffic_html,
        "💰 账单：<b>{}</b>".format(escape(cost)),
        "💰 余额：<b>{}</b>".format(escape(balance)),
        "💬 评价：<b>{}</b>".format(escape(verdict)),
    ]
    text_lines = [
        "👤 名称：{}".format(name),
        "💻 状态：{}（{}）".format(label, emoji),
        "🌐 IP：{}".format(ip),
        traffic_text,
        "💰 账单：{}".format(cost),
        "💰 余额：{}".format(balance),
        "💬 评价：{}".format(verdict),
    ]
    return {"html": html_lines, "text": text_lines}


def _chunk_length(blocks, date_text, title):
    header = "<b>{}</b>\n日期：{}".format(title, date_text)
    bodies = ["\n".join(block["html"]) for block in blocks]
    body = "\n\n" + ("\n\n" + DAILY_SEPARATOR + "\n\n").join(bodies)
    return len(header + body)


def build_daily_report(accounts, date_text, site_name=""):
    """Return a list of chunks: {html, text, email_html, accounts}."""
    title = daily_title(site_name)
    blocks = [account_block(account) for account in accounts]

    groups = []
    current = []
    for block in blocks:
        if len(current) >= DAILY_MAX_ACCOUNTS_PER_MESSAGE:
            groups.append(current)
            current = []
        current.append(block)
    if current:
        groups.append(current)

    sized = []
    for group in groups:
        remaining = list(group)
        while remaining:
            take = list(remaining)
            while take and _chunk_length(take, date_text, title) > DAILY_MAX_CHARS:
                take.pop()
            if not take:
                take = remaining[:1]
            sized.append(take)
            remaining = remaining[len(take):]

    total = len(sized)
    chunks = []
    for index, group in enumerate(sized):
        part = "（第 {}/{} 部分）".format(index + 1, total) if total > 1 else ""
        html_bodies = ["\n".join(block["html"]) for block in group]
        text_bodies = ["\n".join(block["text"]) for block in group]
        email_parts = "".join(
            '<div style="font-size:14px;line-height:1.6;margin:12px 0">'
            + "<br>".join(block["html"])
            + "</div><hr>"
            for block in group
        )
        chunks.append(
            {
                "html": "<b>{}</b>\n日期：{}{}\n\n{}".format(
                    title, date_text, part, ("\n\n" + DAILY_SEPARATOR + "\n\n").join(html_bodies)
                ),
                "text": "{}\n日期：{}{}\n\n{}".format(
                    title, date_text, part, ("\n\n" + DAILY_SEPARATOR + "\n\n").join(text_bodies)
                ),
                "email_html": (
                    '<div style="font-size:16px;font-weight:700">{}</div>'
                    '<div style="font-size:12px;color:#666">日期：{}{}</div>{}'
                ).format(escape(title), escape(date_text), escape(part), email_parts),
                "accounts": len(group),
            }
        )
    return chunks


# ---------------------------------------------------------------------------
# event templates
# ---------------------------------------------------------------------------


def event_message(event, title, body):
    """Event push body: 「标题\n正文」 exactly like the panel's notifier."""
    head = str(title or "").strip()
    text = str(body or "").strip()
    if not head:
        return text
    if not text:
        return head
    return "{}\n{}".format(head, text)


def threshold_alarm_text(account_name, rate, threshold, used_gb, quota_gb):
    return (
        "{} 使用率 {:.2f}% 已达到 80%，阈值 {:.0f}%（已用 {:.2f} / {:.0f} G），请注意流量余量"
    ).format(account_name, rate, threshold, used_gb, quota_gb)


def eip_replace_text(account_name, old_ip, new_ip, dns_domains=None, package_note="", warning=""):
    dns_note = ""
    if dns_domains:
        dns_note = "；DNS 已切：{}".format(", ".join(dns_domains))
    warn_note = "；{}".format(warning) if warning else ""
    return "{} EIP 已更换：{} → {}{}{}{}".format(
        account_name, old_ip, new_ip, dns_note, package_note, warn_note
    )


def eip_rollback_text(account_name, error, note):
    return "{} 更换 EIP 失败：{}；{}".format(account_name, error, note)


def dns_change_text(domain_name, target_name, reason_label):
    return "{} → {}（{}）".format(domain_name, target_name, reason_label)


def exclusion_text(account_name, verb, rate=None, used_gb=None, threshold=None):
    usage = ""
    if rate is not None and used_gb is not None and threshold is not None:
        usage = "（用量 {:.2f}% / {:.2f} G，阈值 {:.0f}%）".format(
            float(rate), float(used_gb), float(threshold)
        )
    return "{} 已执行{}{}".format(account_name, verb, usage)


def fallback_text(domain_name, fallback_address):
    return "{}：无可分配实例，已指向备用地址 {}".format(domain_name, fallback_address)


def fallback_restore_text(domain_name, target_name):
    return "{}：已有可分配实例，恢复指向 {}".format(domain_name, target_name)


def group_paused_text(group_name, domain_name):
    return "分组 {} 已暂停，{} 指向 0.0.0.0".format(group_name, domain_name)


def keepalive_text(account_name):
    return "{} 已停机，保活拉起".format(account_name)


def prestart_text(target_name, gap, threshold, mode="percent"):
    if mode == "gb":
        return "{} 流量差值进入预启动区（差 {:.1f} GB，阈值 {:.0f} GB），提前开机".format(
            target_name, gap, threshold
        )
    return "{} 流量差值进入预启动区（差 {:.2f}%，阈值 {:.0f}%），提前开机".format(
        target_name, gap, threshold
    )


def idle_stop_text(current_name, target_name, verb):
    return "{} 已被 {} 接替，闲时动作：{}".format(current_name, target_name, verb)
