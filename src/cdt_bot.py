#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Telegram views and commands for CDT flow scheduling.

Kept apart from :mod:`telegram_control` so the bot's core state machine
stays readable; the service calls these builders and handlers.
"""

import datetime as dt

import cdt_actions
import cdt_engine
import cdt_panel


def _fmt(value, digits=2, unit=""):
    if value is None:
        return "--"
    try:
        number = float(value)
    except (TypeError, ValueError):
        return "--"
    text = "{:.{d}f}".format(number, d=digits)
    return text + unit if unit else text


def _mode_label(mode):
    return cdt_engine.SWITCH_MODE_LABELS.get(str(mode or "").lower(), "跟随全局")


def _status_label(status):
    mapping = {
        "Running": "🟢 运行中",
        "Stopped": "🔴 已停机",
        "Starting": "🟡 启动中",
        "Stopping": "🟡 停止中",
        "Pending": "🟡 创建中",
    }
    return mapping.get(str(status or ""), "⚪ 未知")


def build_overview(guard, config=None):
    """Panel-style overview: global mode, quota, pool size, per-group rows."""
    config = config or guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    data = cdt_actions.payload(guard)
    accounts = data["accounts"]
    groups = data["groups"]
    domains = data["domains"]
    accounts_cfg = cdt_panel.configured_accounts(config)
    views = [cdt_panel.account_view(account, cdt) for account in accounts_cfg]
    pool = [view for view in views if cdt_engine.is_allocatable(view, cdt, dt.datetime.now().astimezone())]
    evicted = set(data["state"]["evicted_ids"])
    mode = _mode_label(cdt["switch_mode"])

    lines = [
        "📈 CDT 流量调度",
        "状态: {}".format("已启用" if cdt["enabled"] else "已关闭"),
        "模式: {}".format(mode),
        "额度: {:.0f} GB · 保护阈值 {:.0f}% · 差值 {} {}".format(
            cdt["quota_gb"],
            cdt["protection_threshold_pct"],
            _fmt(cdt["switch_diff_gb" if cdt["switch_diff_mode"] == "gb" else "switch_diff_pct"], 0),
            "GB" if cdt["switch_diff_mode"] == "gb" else "%",
        ),
        "账号 {} 个 · 可分配 {} 个 · 分组 {} 个 · 域名 {} 个".format(
            len(accounts), len(pool), len(groups), len(domains)
        ),
        "排除动作: {} · 闲时动作: {}".format(
            _action_label(cdt["exclusion_action"]), _action_label(cdt["idle_action"])
        ),
    ]
    if data["state"]["last_planned_at"]:
        lines.append("上次调度: {}".format(data["state"]["last_planned_at"]))
    if data["state"]["last_summary"]:
        lines.append("结果: {}".format(data["state"]["last_summary"]))
    if evicted:
        names = [item["name"] for item in accounts if item["id"] in evicted]
        lines.append("已踢出: {}".format("、".join(names) or "-"))
    if groups:
        lines.append("")
        lines.append("分组:")
        for group in groups:
            members = [a for a in accounts if group["name"] in a["group_ids"]]
            doms = [d for d in domains if d["group"] == group["name"]]
            lines.append(
                "· {} {}｜{}｜实例 {} 域名 {}".format(
                    group["name"],
                    "（已暂停）" if group["paused"] else "",
                    _mode_label(group["switch_mode"]) if group["switch_mode"] else _mode_label(cdt["switch_mode"]),
                    len(members),
                    len(doms),
                )
            )
    else:
        lines.append("")
        lines.append("尚未创建分组，全部账号按全局模式调度。")
    return "\n".join(lines)


def _action_label(value):
    return {"none": "无", "stop": "停机", "stop_charging": "节省停机"}.get(
        str(value or "none"), str(value or "none")
    )


def build_domains(guard, config=None):
    config = config or guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    data = cdt_actions.payload(guard)
    accounts = {item["id"]: item for item in data["accounts"]}
    domains = data["domains"]
    lines = ["🌐 域名与 DDNS", "Cloudflare: {}".format(
        "已配置" if cdt["cloudflare_token"] else "未配置 Token"
    )]
    if cdt.get("cloudflare_zone"):
        lines.append("默认 Zone: {}".format(cdt["cloudflare_zone"]))
    lines.append("")
    if not domains:
        lines.append("尚未添加域名。")
        return "\n".join(lines)
    for domain in domains:
        account = accounts.get(domain["current_account_id"]) or {}
        state = []
        if not domain["enabled"]:
            state.append("已停用")
        if domain["fallback_active"]:
            state.append("备用地址")
        if domain["proxied"]:
            state.append("已代理")
        lines.append(
            "{} {}｜{}｜{}".format(
                "①" if domain["index"] == 0 else "·",
                domain["name"],
                account.get("name") or "未分配",
                domain["current_ip"] or "无 IP",
            )
        )
        meta = "   {} · {} · TTL {} · 优先级 {}{}".format(
            domain["record_type"],
            domain["group"] or "未分组",
            domain["ttl"],
            domain["priority"],
            (" · " + "、".join(state)) if state else "",
        )
        lines.append(meta)
    return "\n".join(lines)


def build_eip_choices(guard, config=None):
    data = cdt_actions.payload(guard)
    accounts = data["accounts"]
    if not accounts:
        return "尚未配置账号。", None
    rows = []
    lines = ["🔄 更换 EIP", "选择实例（ECS 专用，会分配新 IP 并释放旧 IP）："]
    for account in accounts:
        if not str(account["instance_id"]).startswith("i-"):
            continue
        rows.append(
            [
                {
                    "text": "{} · {}".format(account["name"], account["public_ip"] or "无 EIP"),
                    "callback_data": "ag:eip:do:{}".format(account["id"]),
                }
            ]
        )
        lines.append(
            "· {}（{}）：{}".format(
                account["name"], account["instance_id"], account["public_ip"] or "无 EIP"
            )
        )
    if not rows:
        return "没有可更换 EIP 的 ECS 实例（轻量服务器不支持）。", None
    rows.append([{"text": "⬅️ 返回调度面板", "callback_data": "ag:cdt"}])
    return "\n".join(lines), {"inline_keyboard": rows}


def build_account_detail(guard, account_id):
    config = guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    accounts = cdt_panel.configured_accounts(config)
    for account in accounts:
        if str(account.get("id")) != str(account_id):
            continue
        view = cdt_panel.account_view(account, cdt)
        rate = cdt_engine.usage_rate(view)
        billing = account.get("billing") if isinstance(account.get("billing"), dict) else {}
        lines = [
            "🖥 {}".format(view["name"]),
            "实例: {}（{}）".format(view["instance_id"], view["region"]),
            "状态: {}".format(_status_label(view["status"])),
            "公网 IP: {}".format(view["public_ip"] or "无"),
            "流量: {} / {:.0f} GB（{}）".format(
                _fmt(view["used_gb"]), view["quota_gb"],
                ("{:.2f}%".format(rate) if rate is not None else "--"),
            ),
        ]
        if billing:
            lines.append(
                "账单: {} {}".format(
                    _fmt(billing.get("cost")),
                    billing.get("currency") or "",
                )
            )
            if billing.get("balance") is not None:
                lines.append("余额: {}".format(_fmt(billing.get("balance"))))
        if view["stop_reason"]:
            lines.append("停机原因: {}".format(view["stop_reason"]))
        return "\n".join(lines)
    return "实例不存在。"


def handle_command(service, config, telegram, chat_id, command, argument, message_id=None):
    """Return True when the command was a CDT command and got handled."""
    guard = service.guard
    if command in ("/cdt", "/traffic"):
        service._display(
            telegram,
            chat_id,
            build_overview(guard, config),
            cdt_menu_markup(),
            message_id=message_id,
        )
        return True
    if command in ("/domains", "/ddns"):
        service._display(
            telegram,
            chat_id,
            build_domains(guard, config),
            cdt_menu_markup(),
            message_id=message_id,
        )
        return True
    if command == "/groups":
        cdt = cdt_engine.cdt_config(config)
        groups = config.get("groups") or []
        lines = ["🗂 分组（激活模式：{}）".format(_mode_label(cdt["switch_mode"]))]
        if not groups:
            lines.append("尚未创建分组。")
        for index, group in enumerate(groups, 1):
            lines.append(
                "{}. {} {}｜{}｜间隔 {} 分钟".format(
                    index,
                    group.get("name"),
                    "（已暂停）" if group.get("paused") else "",
                    _mode_label(group.get("switch_mode")) if group.get("switch_mode") else "跟随全局",
                    cdt_engine.effective_interval_minutes(
                        cdt_engine.group_config(group, cdt)
                    ),
                )
            )
        service._display(telegram, chat_id, "\n".join(lines), cdt_menu_markup(), message_id=message_id)
        return True
    if command == "/eip":
        text, markup = build_eip_choices(guard, config)
        service._send(telegram, chat_id, text, markup)
        return True
    if command in ("/trafficrun", "/cdtrun"):
        result = cdt_actions.run_round(guard, dry_run=(argument or "").strip() == "dry")
        service._send(
            telegram,
            chat_id,
            "调度完成：{}".format(result.get("summary") or "无动作"),
            cdt_menu_markup(),
        )
        return True
    return False


def cdt_menu_markup():
    return {
        "inline_keyboard": [
            [
                {"text": "🔄 立即调度", "callback_data": "ag:cdt:run"},
                {"text": "📊 刷新数据", "callback_data": "ag:cdt:refresh"},
            ],
            [
                {"text": "🌐 同步 DNS", "callback_data": "ag:cdt:dns"},
                {"text": "📝 发日报", "callback_data": "ag:cdt:report"},
            ],
            [
                {"text": "🔄 更换 EIP", "callback_data": "ag:eip"},
                {"text": "⬅️ 主菜单", "callback_data": "ag:menu"},
            ],
        ]
    }


def handle_callback(service, config, telegram, chat_id, data, callback_id, message_id):
    """Return True when the callback was a CDT callback and got handled."""
    guard = service.guard
    if data == "ag:cdt":
        service._answer_callback(telegram, callback_id)
        service._display(
            telegram, chat_id, build_overview(guard, config), cdt_menu_markup(), message_id=message_id
        )
        return True
    if data == "ag:domains":
        service._answer_callback(telegram, callback_id)
        service._display(
            telegram, chat_id, build_domains(guard, config), cdt_menu_markup(), message_id=message_id
        )
        return True
    if data == "ag:cdt:run":
        service._answer_callback(telegram, callback_id, "开始调度")
        try:
            result = cdt_actions.run_round(guard, dry_run=False)
            text = "调度完成\n{}\n动作 {} 条，失败 {} 条".format(
                result.get("summary") or "-",
                len((result.get("execution") or {}).get("executed") or []),
                len((result.get("execution") or {}).get("failed") or []),
            )
        except Exception as exc:
            text = "调度失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:cdt:refresh":
        service._answer_callback(telegram, callback_id, "刷新中")
        try:
            report = cdt_actions.refresh_accounts(guard)
            text = "刷新完成：账号 {} 个，错误 {} 条，账单错误 {} 条".format(
                report.get("updated", 0),
                len(report.get("errors") or []),
                len(report.get("billing_errors") or []),
            )
            errors = (report.get("errors") or [])[:3]
            if errors:
                text += "\n" + "\n".join("· " + item for item in errors)
        except Exception as exc:
            text = "刷新失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:cdt:dns":
        service._answer_callback(telegram, callback_id, "同步中")
        try:
            result = cdt_actions.sync_domains(guard)
            results = result.get("results") or []
            lines = ["DNS 同步：{} 条".format(len(results))]
            for item in results[:10]:
                lines.append(
                    "· {} {} {}".format(
                        item.get("domain"), item.get("status"), item.get("detail") or ""
                    ).strip()
                )
            text = "\n".join(lines)
        except Exception as exc:
            text = "同步失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:cdt:report":
        service._answer_callback(telegram, callback_id, "发送中")
        try:
            result = cdt_actions.send_daily_report(guard)
            text = "日报已发送（{} 条消息）".format(result.get("chunks", 1))
        except Exception as exc:
            text = "日报发送失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    if data == "ag:eip":
        service._answer_callback(telegram, callback_id)
        text, markup = build_eip_choices(guard, config)
        if markup is None:
            service._send(telegram, chat_id, text, cdt_menu_markup())
        else:
            service._display(telegram, chat_id, text, markup, message_id=message_id)
        return True
    if data.startswith("ag:eip:do:"):
        account_id = data.rsplit(":", 1)[-1]
        service._answer_callback(telegram, callback_id, "开始更换")
        try:
            result = cdt_actions.replace_eip(guard, account_id)
            text = "EIP 已更换：{} → {}{}".format(
                result.get("old_ip"),
                result.get("new_ip"),
                ("\n" + result["warning"]) if result.get("warning") else "",
            )
        except Exception as exc:
            text = "更换 EIP 失败：{}".format(exc)
        service._send(telegram, chat_id, text, cdt_menu_markup())
        return True
    return False
