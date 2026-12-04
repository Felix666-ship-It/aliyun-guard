#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Interactive terminal menu for CDT flow scheduling.

Reached from ``aliyun-guard`` menu item 22. Mirrors the web page: global
rules, accounts, groups, domains, immediate reconcile and the daily report.
"""

import cdt_actions
import cdt_engine


def _say(text=""):
    print(text)


def _pause():
    try:
        input("按回车继续")
    except (EOFError, KeyboardInterrupt):
        _say()


def _choose(options, prompt_text="请选择", allow_empty=True):
    """options: list of (label, value). Returns the chosen value or None."""
    for index, (label, _value) in enumerate(options, 1):
        _say(" {:>2}) {}".format(index, label))
    raw = input("{}: ".format(prompt_text)).strip()
    if not raw and allow_empty:
        return None
    try:
        index = int(raw)
    except ValueError:
        _say("序号无效")
        return None
    if index < 1 or index > len(options):
        _say("序号超出范围")
        return None
    return options[index - 1][1]


def _show_rules(guard):
    data = cdt_actions.payload(guard)
    settings = data["settings"]
    _say("启用: {}".format("是" if data["enabled"] else "否"))
    _say("全局模式: {}".format(settings["switch_mode"]))
    _say(
        "额度 {:.0f} GB · 保护阈值 {:.0f}% · 差值 {} {}".format(
            settings["quota_gb"],
            settings["protection_threshold_pct"],
            settings["switch_diff_pct"]
            if settings["switch_diff_mode"] == "percent"
            else settings["switch_diff_gb"],
            "%" if settings["switch_diff_mode"] == "percent" else "GB",
        )
    )
    _say(
        "超阈值动作 {} · 闲时动作 {} · 恢复动作 {}".format(
            settings["exclusion_action"],
            settings["idle_action"],
            settings["threshold_recovery_action"],
        )
    )
    _say(
        "间隔 {} 小时 / 自定义 {} 分钟 / 动态 {} 分钟".format(
            settings["interval_hours"],
            settings["custom_interval_minutes"],
            settings["dynamic_interval_minutes"],
        )
    )
    _say("固定切换: {}".format(settings["fixed_switch_time"] or "未设置"))
    _say("备用地址: {}".format(settings["fallback_address"]))
    _say("Cloudflare: {}".format("已配置" if settings["cloudflare_configured"] else "未配置"))
    _say("日报: {} {}".format(
        "启用" if settings["daily_report_enabled"] else "关闭",
        settings["daily_report_time"],
    ))
    _say("账号 {} · 分组 {} · 域名 {}".format(
        len(data["accounts"]), len(data["groups"]), len(data["domains"])
    ))


def _edit_rules(guard):
    data = cdt_actions.payload(guard)
    settings = data["settings"]
    payload = {"enabled": not data["enabled"]}
    _say("当前模式: {}".format(settings["switch_mode"]))
    _say(" 1) both（定时+负载均衡） 2) time 3) load_balance 4) dynamic  回车跳过")
    raw = input("切换模式: ").strip()
    if raw in ("1", "2", "3", "4"):
        payload["switch_mode"] = {
            "1": "both",
            "2": "time",
            "3": "load_balance",
            "4": "dynamic",
        }[raw]
    for field, label in (
        ("quota_gb", "默认额度 GB"),
        ("protection_threshold_pct", "保护阈值 %"),
        ("switch_diff_pct", "差值阈值 %"),
        ("switch_diff_gb", "差值阈值 GB"),
        ("check_interval_minutes", "检查间隔分钟"),
    ):
        raw = input("{} [{}]: ".format(label, settings[field])).strip()
        if raw:
            payload[field] = raw
    for field, label in (
        ("exclusion_action", "超阈值动作 none/stop/stop_charging"),
        ("idle_action", "闲时动作 none/stop/stop_charging"),
    ):
        raw = input("{} [{}]: ".format(label, settings[field])).strip()
        if raw:
            payload[field] = raw
    raw = input("备用地址 [{}]: ".format(settings["fallback_address"])).strip()
    if raw:
        payload["fallback_address"] = raw
    raw = input("Cloudflare Token（留空不改）: ").strip()
    if raw:
        payload["cloudflare_token"] = raw
    cdt_actions.update_settings(guard, payload)
    _say("已保存。")


def _list_accounts(guard):
    data = cdt_actions.payload(guard)
    if not data["accounts"]:
        _say("尚未配置账号。")
        return
    for index, account in enumerate(data["accounts"], 1):
        _say(
            "{:>2}. {} · {} · {} · 流量 {:.2f}/{:.0f} GB · {} · IP {}".format(
                index,
                account["name"],
                account["region"],
                account["instance_id"],
                float(account["traffic_gb"] or 0),
                account["quota_gb"],
                account["status"],
                account["public_ip"] or "无",
            )
        )


def _add_account(guard):
    data = cdt_actions.payload(guard)
    body = {
        "name": input("名称: ").strip(),
        "region": input("Region [cn-hongkong]: ").strip() or "cn-hongkong",
        "instance_id": input("实例 ID: ").strip(),
        "access_key_id": input("AccessKey ID: ").strip(),
        "access_key_secret": input("AccessKey Secret: ").strip(),
        "site": input("账单站点 global/cn [global]: ").strip() or "global",
        "quota_gb": input("月度额度 GB [200]: ").strip() or 200,
        "priority": input("优先级 [0]: ").strip() or 0,
        "daily_on_time": input("每日开机 [08:00]: ").strip() or "08:00",
        "daily_off_time": input("每日关机 [20:00]: ").strip() or "20:00",
        "ddns_enabled": (input("参与 DDNS 分配池 y/n [y]: ").strip().lower() or "y") == "y",
        "billing_enabled": (input("查询 BSS 账单 y/n [y]: ").strip().lower() or "y") == "y",
        "group_ids": [],
    }
    if data["groups"]:
        _say("可用分组: {}".format("、".join(group["name"] for group in data["groups"])))
        raw = input("加入分组（逗号分隔，可留空）: ").strip()
        known = {group["name"] for group in data["groups"]}
        body["group_ids"] = [
            item.strip() for item in raw.split(",") if item.strip() in known
        ]
    result = cdt_actions.save_account(guard, body)
    _say("已添加 {}。".format(result["account"]["name"]))


def _edit_account(guard):
    data = cdt_actions.payload(guard)
    if not data["accounts"]:
        _say("尚未配置账号。")
        return
    options = [(item["name"], index) for index, item in enumerate(data["accounts"])]
    index = _choose(options, "选择账号")
    if index is None:
        return
    account = data["accounts"][index]
    body = {
        "name": input("名称 [{}]: ".format(account["name"])).strip() or account["name"],
        "quota_gb": input("额度 GB [{}]: ".format(account["quota_gb"])).strip()
        or account["quota_gb"],
        "priority": account["priority"],
        "daily_on_time": account["daily_on_time"],
        "daily_off_time": account["daily_off_time"],
        "ddns_enabled": (input("参与 DDNS y/n [{}]: ".format(
            "y" if account["ddns_enabled"] else "n"
        )).strip().lower() or ("y" if account["ddns_enabled"] else "n")) == "y",
        "billing_enabled": account["billing_enabled"],
        "daily_schedule_enabled": account["daily_schedule_enabled"],
        "group_ids": account["group_ids"],
    }
    result = cdt_actions.save_account(guard, body, index)
    _say("已保存 {}。".format(result["account"]["name"]))


def _list_groups(guard):
    data = cdt_actions.payload(guard)
    if not data["groups"]:
        _say("尚未创建分组。")
        return
    for index, group in enumerate(data["groups"], 1):
        _say(
            "{:>2}. {} · {} · {} · 间隔 {} 分钟{}".format(
                index,
                group["name"],
                group["switch_mode"] or "跟随全局",
                "已暂停" if group["paused"] else "启用",
                cdt_engine.effective_interval_minutes(
                    cdt_engine.group_config(group, cdt_engine.cdt_config({"cdt": data["settings"]}))
                ),
                " · 固定 {}".format(group["fixed_switch_time"])
                if group["fixed_switch_time"]
                else "",
            )
        )


def _add_group(guard):
    body = {
        "name": input("分组名称: ").strip(),
        "switch_mode": input("模式 time/load_balance/dynamic（留空跟随）: ").strip(),
        "interval_hours": input("间隔小时（可空）: ").strip() or None,
        "custom_interval_minutes": input("自定义间隔分钟（可空）: ").strip() or None,
        "dynamic_interval_minutes": input("动态间隔分钟（可空）: ").strip() or None,
        "fixed_switch_time": input("每天固定切换 HH:MM（可空）: ").strip(),
        "paused": (input("暂停该分组 y/n [n]: ").strip().lower() or "n") == "y",
    }
    result = cdt_actions.save_group(guard, body)
    _say("已创建分组 {}。".format(result["group"]["name"]))


def _list_domains(guard):
    data = cdt_actions.payload(guard)
    if not data["domains"]:
        _say("尚未添加域名。")
        return
    accounts = {item["id"]: item["name"] for item in data["accounts"]}
    for index, domain in enumerate(data["domains"], 1):
        _say(
            "{:>2}. {} → {} · IP {} · 分组 {}{}".format(
                index,
                domain["name"],
                accounts.get(domain["current_account_id"], "未分配"),
                domain["current_ip"] or "无",
                domain["group"] or "未分组",
                " · 备用地址" if domain["fallback_active"] else "",
            )
        )


def _add_domain(guard):
    data = cdt_actions.payload(guard)
    body = {
        "name": input("域名: ").strip(),
        "zone": input("Zone（可空自动推导）: ").strip(),
        "record_type": input("记录类型 A/AAAA/CNAME [A]: ").strip().upper() or "A",
        "ttl": input("TTL（1=自动）[1]: ").strip() or 1,
        "priority": input("优先级 [0]: ").strip() or 0,
        "proxied": (input("Cloudflare 代理 y/n [n]: ").strip().lower() or "n") == "y",
        "enabled": True,
        "group": "",
    }
    if data["groups"]:
        _say("可用分组: {}".format("、".join(group["name"] for group in data["groups"])))
        raw = input("所属分组（可空）: ").strip()
        known = {group["name"] for group in data["groups"]}
        if raw in known:
            body["group"] = raw
    result = cdt_actions.save_domain(guard, body)
    _say("已添加域名 {}。".format(result["domain"]["name"]))


def cdt_menu(guard_module):
    guard = guard_module
    while True:
        _say("")
        _say("=" * 62)
        _say("CDT 流量调度")
        _say("=" * 62)
        _say(" 1) 查看调度规则与概况")
        _say(" 2) 修改调度规则 / Cloudflare")
        _say(" 3) 查看账号")
        _say(" 4) 添加账号")
        _say(" 5) 编辑账号（名称/额度/阈值）")
        _say(" 6) 删除账号")
        _say(" 7) 查看分组")
        _say(" 8) 新建分组")
        _say(" 9) 查看域名")
        _say("10) 添加域名")
        _say("11) 删除域名")
        _say("12) 立即调度一轮")
        _say("13) 演练调度（不执行）")
        _say("14) 刷新账号数据")
        _say("15) 同步 Cloudflare DNS")
        _say("16) 更换实例 EIP")
        _say("17) 发送每日报告")
        _say("18) 返回主菜单")
        raw = input("请输入序号: ").strip()
        if raw == "18" or raw == "":
            return
        try:
            if raw == "1":
                _show_rules(guard)
            elif raw == "2":
                _edit_rules(guard)
            elif raw == "3":
                _list_accounts(guard)
            elif raw == "4":
                _add_account(guard)
            elif raw == "5":
                _edit_account(guard)
            elif raw == "6":
                _list_accounts(guard)
                index = _choose(
                    [("删除账号 {}".format(item["name"]), item_index)
                     for item_index, item in enumerate(cdt_actions.payload(guard)["accounts"])],
                    "选择要删除的账号",
                )
                if index is not None:
                    if (input("确认删除 y/n [n]: ").strip().lower() or "n") == "y":
                        cdt_actions.delete_account(guard, index)
                        _say("已删除。")
            elif raw == "7":
                _list_groups(guard)
            elif raw == "8":
                _add_group(guard)
            elif raw == "9":
                _list_domains(guard)
            elif raw == "10":
                _add_domain(guard)
            elif raw == "11":
                _list_domains(guard)
                options = [
                    (item["name"], item_index)
                    for item_index, item in enumerate(cdt_actions.payload(guard)["domains"])
                ]
                index = _choose(options, "选择要删除的域名")
                if index is not None:
                    cdt_actions.delete_domain(guard, index)
                    _say("已删除。")
            elif raw == "12":
                with guard.cycle_lock() as locked:
                    if not locked:
                        _say("检测任务正在运行，请稍后。")
                    else:
                        result = guard.run_cdt_round(force=True)
                        _say(result["summary"] if result else "CDT 调度未启用。")
            elif raw == "13":
                with guard.cycle_lock() as locked:
                    if not locked:
                        _say("检测任务正在运行，请稍后。")
                    else:
                        result = guard.run_cdt_round(dry_run=True, force=True)
                        if not result:
                            _say("CDT 调度未启用。")
                        else:
                            for action in (result.get("plan") or {}).get("actions") or []:
                                _say("· {} {}".format(action["kind"], action["detail"]))
            elif raw == "14":
                report = cdt_actions.refresh_accounts(guard)
                _say(
                    "刷新完成：{} 个账号，错误 {} 条".format(
                        report["updated"], len(report["errors"])
                    )
                )
                for item in report["errors"][:5]:
                    _say("· " + item)
            elif raw == "15":
                result = cdt_actions.sync_domains(guard)
                for item in result["results"]:
                    _say("· {} {} {}".format(
                        item.get("domain"), item.get("status"), item.get("detail") or ""
                    ).strip())
            elif raw == "16":
                data = cdt_actions.payload(guard)
                options = [
                    (
                        "{} · {}".format(item["name"], item["public_ip"] or "无 EIP"),
                        item["id"],
                    )
                    for item in data["accounts"]
                    if str(item["instance_id"]).startswith("i-")
                ]
                if not options:
                    _say("没有可更换 EIP 的 ECS 实例。")
                else:
                    account_id = _choose(options, "选择实例")
                    if account_id:
                        if (input("确认更换 EIP y/n [n]: ").strip().lower() or "n") == "y":
                            result = guard.replace_instance_eip(None, account_id)
                            _say("{} → {}".format(result["old_ip"], result["new_ip"]))
                            if result.get("warning"):
                                _say("告警: " + result["warning"])
            elif raw == "17":
                result = cdt_actions.send_daily_report(guard)
                _say("已发送 {} 条消息。".format(result["chunks"]))
            else:
                _say("序号无效。")
        except Exception as exc:  # keep the menu alive on API errors
            _say("操作失败: {}".format(exc))
        _pause()
