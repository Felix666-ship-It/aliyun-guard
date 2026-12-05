#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Management operations for CDT flow scheduling (accounts/groups/domains).

Split from :mod:`web_actions` because the scheduling surface is large and
changes independently; the panel and the bot both call into here.
"""

import aliyun_rpc
import cdt_engine
import cdt_panel


class CdtActionError(RuntimeError):
    def __init__(self, message, status=400, details=None):
        super().__init__(message)
        self.status = status
        self.details = details


EXTRA_ACCOUNT_NUMBERS = {
    "quota_gb": (1.0, 100000.0),
    "priority": (0, 10000),
}
ACCOUNT_OVERRIDES = {
    "protection_threshold_pct": (1.0, 100.0),
    "switch_diff_pct": (0.0, 100.0),
    "switch_diff_gb": (0.0, 100000.0),
}
GROUP_NUMBERS = {
    "interval_hours": (0, 24),
    "custom_interval_minutes": (0, 1440),
    "switch_diff_pct": (0.0, 100.0),
    "switch_diff_gb": (0.0, 100000.0),
    "dynamic_interval_minutes": (30, 1440),
}


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------


def _require_text(data, name, current="", label=None):
    value = str(data.get(name, current) or "").strip()
    if not value:
        raise CdtActionError("{}不能为空".format(label or name))
    return value


def _resolve_index(index, rows, label):
    """Validate an edit index. ``None`` means create; anything else must
    address an existing row, so a negative index cannot silently hit the
    last entry and overwrite it."""
    if index is None:
        return None
    try:
        value = int(index)
    except (TypeError, ValueError):
        raise CdtActionError("{}序号无效".format(label))
    if value < 0 or value >= len(rows):
        raise CdtActionError("{}序号无效: {}".format(label, index), 404)
    return value


def _keep_secret(data, name, current=""):
    value = str(data.get(name, "") or "").strip()
    return value or str(current or "").strip()


def _bool(data, name, current):
    value = data.get(name, current)
    if not isinstance(value, bool):
        raise CdtActionError("{}必须是布尔值".format(name))
    return value


def _number(data, name, current, minimum, maximum):
    try:
        value = float(data.get(name, current))
    except (TypeError, ValueError):
        raise CdtActionError("{}必须是数字".format(name))
    if value < minimum or value > maximum:
        raise CdtActionError("{}必须在 {} 到 {} 之间".format(name, minimum, maximum))
    return value


def _integer(data, name, current, minimum, maximum):
    try:
        value = int(float(data.get(name, current)))
    except (TypeError, ValueError):
        raise CdtActionError("{}必须是整数".format(name))
    if value < minimum or value > maximum:
        raise CdtActionError("{}必须在 {} 到 {} 之间".format(name, minimum, maximum))
    return value


def _hhmm(data, name, current, label):
    value = str(data.get(name, current) or "").strip() or current
    parts = value.split(":")
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        raise CdtActionError("{}必须使用 HH:MM 格式".format(label))
    hour, minute = int(parts[0]), int(parts[1])
    if hour > 23 or minute > 59:
        raise CdtActionError("{}超出有效范围".format(label))
    return "{:02d}:{:02d}".format(hour, minute)


def _save(guard, config):
    try:
        # accounts was just edited here: mirror it into users so the classic
        # console, the daemon cycle and the bot see the same instances.
        guard.sync_account_views(config, source="accounts")
        guard.validate_config(config)
        guard.atomic_write_json(guard.CONFIG_FILE, config, mode=0o600)
    except CdtActionError:
        raise
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc))


# ---------------------------------------------------------------------------
# payload
# ---------------------------------------------------------------------------


_STATUS_DOTS = {
    "Running": ("green", "在线"),
    "Starting": ("green_pulse", "启动中"),
    "Pending": ("green_pulse", "启动中"),
    "Stopping": ("red_pulse", "停止中"),
    "Stopped": ("red", "停机"),
}


def status_dot(account, evicted=False, threshold=None):
    """Map an instance row to the panel's status dot + label pair.

    The reference UI is built around colored dots, so the backend computes
    them once instead of letting every view re-derive the mapping.
    """
    status = str(account.get("status") or "").strip()
    if evicted:
        return "gray", "已跳出"
    if not account.get("ddns_enabled", True):
        return "gray", "未参与"
    dot, label = _STATUS_DOTS.get(status, ("gray", "未知"))
    rate = account.get("traffic_percent")
    if dot == "green" and threshold is not None and rate is not None:
        try:
            if float(rate) >= float(threshold) - 5:
                return "yellow", "排队"
        except (TypeError, ValueError):
            pass
    return dot, label


def account_public(account, cdt):
    billing = account.get("billing") if isinstance(account.get("billing"), dict) else {}
    used = account.get("traffic_gb")
    quota = float(account.get("quota_gb") or cdt["quota_gb"])
    percent = None
    if used is not None and quota > 0:
        percent = round(float(used) / quota * 100.0, 2)
    return {
        "id": str(account.get("id") or ""),
        "name": str(account.get("name") or ""),
        "region": str(account.get("region") or ""),
        "instance_id": str(account.get("instance_id") or ""),
        "site": aliyun_rpc.normalize_site(account.get("site")),
        "quota_gb": quota,
        "priority": int(account.get("priority") or 0),
        "group_ids": [str(item) for item in account.get("group_ids") or []],
        "ddns_enabled": bool(account.get("ddns_enabled", True)),
        "billing_enabled": bool(account.get("billing_enabled", True)),
        "daily_schedule_enabled": bool(account.get("daily_schedule_enabled", False)),
        "daily_on_time": str(account.get("daily_on_time") or "08:00"),
        "daily_off_time": str(account.get("daily_off_time") or "20:00"),
        "protection_threshold_pct": account.get("protection_threshold_pct"),
        "switch_diff_pct": account.get("switch_diff_pct"),
        "switch_diff_mode": account.get("switch_diff_mode"),
        "switch_diff_gb": account.get("switch_diff_gb"),
        "exclusion_action": account.get("exclusion_action"),
        "recovery_action": account.get("recovery_action"),
        "stop_reason": str(account.get("stop_reason") or ""),
        "access_key_configured": bool(str(account.get("access_key_id") or "").strip()),
        "secret_key_configured": bool(str(account.get("access_key_secret") or "").strip()),
        "traffic_gb": used,
        "traffic_percent": percent,
        "status": str(account.get("status") or "Unknown"),
        "public_ip": str(account.get("public_ip") or ""),
        "billing_cost": billing.get("cost"),
        "billing_currency": billing.get("currency") or "",
        "billing_balance": billing.get("balance"),
        "billing_balance_currency": billing.get("balance_currency") or "",
        "last_seen_at": account.get("last_seen_at"),
        "instance_type": str(account.get("instance_type") or ""),
        "zone_id": str(account.get("zone_id") or ""),
    }


def group_public(group, index):
    return {
        "index": index,
        "name": str(group.get("name") or ""),
        "switch_mode": str(group.get("switch_mode") or ""),
        "interval_hours": group.get("interval_hours"),
        "custom_interval_minutes": group.get("custom_interval_minutes"),
        "interval_start_time": str(group.get("interval_start_time") or ""),
        "fixed_switch_time": str(group.get("fixed_switch_time") or ""),
        "switch_diff_mode": group.get("switch_diff_mode") or "",
        "switch_diff_gb": group.get("switch_diff_gb"),
        "switch_diff_pct": group.get("switch_diff_pct"),
        "time_switch_mode": group.get("time_switch_mode") or "",
        "dynamic_interval_minutes": group.get("dynamic_interval_minutes"),
        "exclusion_action": group.get("exclusion_action") or "",
        "recovery_action": group.get("recovery_action") or "",
        "idle_action": group.get("idle_action") or "",
        "paused": bool(group.get("paused", False)),
    }


def domain_public(domain, index):
    return {
        "index": index,
        "name": str(domain.get("name") or ""),
        "zone": str(domain.get("zone") or ""),
        "priority": int(domain.get("priority") or 0),
        "record_type": str(domain.get("record_type") or "A"),
        "ttl": int(domain.get("ttl") or 1),
        "proxied": bool(domain.get("proxied", False)),
        "enabled": bool(domain.get("enabled", True)),
        "group": str(domain.get("group") or ""),
        "current_account_id": str(domain.get("current_account_id") or ""),
        "current_ip": str(domain.get("current_ip") or ""),
        "fallback_active": bool(domain.get("fallback_active", False)),
        "last_synced_at": domain.get("last_synced_at"),
    }


def payload(guard):
    config = guard.load_config()
    cdt = cdt_engine.cdt_config(config)
    state = guard.load_state()
    cdt_state = state.get("cdt") if isinstance(state.get("cdt"), dict) else {}
    accounts = cdt_panel.configured_accounts(config)
    accounts_public = [account_public(account, cdt) for account in accounts]
    known = {item["id"] for item in accounts_public}
    evicted_ids = [item for item in (cdt_state.get("evicted_ids") or []) if item in known]
    evicted_set = set(evicted_ids)

    # Status dots and pool totals: the reference UI is built around them, so
    # they are computed here instead of being re-derived in every view.
    groups = config.get("groups") or []
    domains = config.get("domains") or []
    members = {}
    for group in groups:
        name = str(group.get("name") or "")
        members[name] = [
            item["id"] for item in accounts_public if name in (item.get("group_ids") or [])
        ]
    total_used = 0.0
    total_quota = 0.0
    cost_totals = {}
    for item in accounts_public:
        if item.get("traffic_gb") is not None:
            total_used += float(item["traffic_gb"])
        if item.get("quota_gb"):
            total_quota += float(item["quota_gb"])
        currency = str(item.get("billing_currency") or "").strip()
        cost = item.get("billing_cost")
        if currency and cost is not None:
            cost_totals[currency] = round(cost_totals.get(currency, 0.0) + float(cost), 6)
    dot_map = {}
    for item in accounts_public:
        dot, label = status_dot(
            item,
            evicted=item["id"] in evicted_set,
            threshold=item.get("protection_threshold_pct") or cdt["protection_threshold_pct"],
        )
        dot_map[item["id"]] = (dot, label)
    for item in accounts_public:
        dot, label = dot_map[item["id"]]
        item["status_dot"] = dot
        item["status_label"] = label
        item["evicted"] = item["id"] in evicted_set
        item["fallback_active"] = any(
            str(domain.get("current_account_id") or "") == item["id"]
            and domain.get("fallback_active")
            for domain in domains
        )
    return {
        "enabled": bool(cdt.get("enabled")),
        "summary": {
            "accounts": len(accounts_public),
            "online": sum(1 for d, _l in dot_map.values() if d == "green"),
            "starting": sum(1 for d, _l in dot_map.values() if d == "green_pulse"),
            "queued": sum(1 for d, _l in dot_map.values() if d == "yellow"),
            "stopped": sum(1 for d, _l in dot_map.values() if d in ("red", "red_pulse")),
            "evicted": len(evicted_ids),
            "idle": sum(1 for _l in dot_map.values() if _l == "未参与"),
            "total_used_gb": round(total_used, 2),
            "total_quota_gb": round(total_quota, 2),
            "total_cost": cost_totals,
            "groups": len(groups),
            "domains": len(domains),
            "members": members,
        },
        "settings": {
            "switch_mode": cdt["switch_mode"],
            "quota_gb": cdt["quota_gb"],
            "protection_threshold_pct": cdt["protection_threshold_pct"],
            "switch_diff_pct": cdt["switch_diff_pct"],
            "switch_diff_mode": cdt["switch_diff_mode"],
            "switch_diff_gb": cdt["switch_diff_gb"],
            "exclusion_action": cdt["exclusion_action"],
            "idle_action": cdt["idle_action"],
            "check_interval_minutes": cdt["check_interval_minutes"],
            "fixed_switch_time": cdt["fixed_switch_time"],
            "time_switch_mode": cdt["time_switch_mode"],
            "interval_hours": cdt["interval_hours"],
            "custom_interval_minutes": cdt["custom_interval_minutes"],
            "interval_start_time": cdt["interval_start_time"],
            "dynamic_interval_minutes": cdt["dynamic_interval_minutes"],
            "fallback_address": cdt["fallback_address"],
            "threshold_recovery_action": cdt["threshold_recovery_action"],
            "cloudflare_configured": bool(str(cdt.get("cloudflare_token") or "").strip()),
            "cloudflare_zone": str(cdt.get("cloudflare_zone") or ""),
            "cloudflare_email": str(cdt.get("cloudflare_email") or ""),
            "daily_report_enabled": bool(cdt.get("daily_report_enabled", True)),
            "daily_report_time": cdt.get("daily_report_time") or "00:00",
            "notify_threshold_alarm": bool(cdt.get("notify_threshold_alarm", True)),
            "notify_group_change": bool(cdt.get("notify_group_change", True)),
            "notify_eip_replace": bool(cdt.get("notify_eip_replace", True)),
        },
        "accounts": accounts_public,
        "groups": [group_public(group, index) for index, group in enumerate(config.get("groups") or [])],
        "domains": [domain_public(domain, index) for index, domain in enumerate(config.get("domains") or [])],
        "state": {
            "last_planned_at": cdt_state.get("last_planned_at"),
            "last_summary": cdt_state.get("last_summary"),
            "evicted_ids": [item for item in (cdt_state.get("evicted_ids") or []) if item in known],
            "daily_report_date": cdt_state.get("daily_report_date"),
            "last_refresh_at": cdt_state.get("last_refresh_at"),
            "refresh_errors": list(cdt_state.get("refresh_errors") or []),
        },
    }


# ---------------------------------------------------------------------------
# settings
# ---------------------------------------------------------------------------


def update_settings(guard, data):
    with guard.config_lock():
        config = guard.load_config()
        cdt = cdt_engine.cdt_config(config)
        if "enabled" in data:
            cdt["enabled"] = _bool(data, "enabled", cdt["enabled"])
        if "switch_mode" in data:
            mode = str(data.get("switch_mode") or "").strip().lower()
            if mode not in cdt_engine.SWITCH_MODES:
                raise CdtActionError("切换模式必须是 time、load_balance、dynamic 或 both")
            cdt["switch_mode"] = mode
        for field, (minimum, maximum) in (
            ("quota_gb", (1.0, 100000.0)),
            ("protection_threshold_pct", (1.0, 100.0)),
            ("switch_diff_pct", (0.0, 100.0)),
            ("switch_diff_gb", (0.0, 100000.0)),
        ):
            if field in data:
                cdt[field] = _number(data, field, cdt[field], minimum, maximum)
        if "switch_diff_mode" in data:
            mode = str(data.get("switch_diff_mode") or "").strip().lower()
            if mode not in ("percent", "gb"):
                raise CdtActionError("差值模式必须是 percent 或 gb")
            cdt["switch_diff_mode"] = mode
        for field in ("exclusion_action", "idle_action"):
            if field in data:
                value = str(data.get(field) or "").strip().lower()
                if value not in cdt_engine.EXCLUSION_ACTIONS:
                    raise CdtActionError("{} 必须是 none、stop 或 stop_charging".format(field))
                cdt[field] = value
        for field, (minimum, maximum) in (
            ("check_interval_minutes", (1, 1440)),
            ("interval_hours", (0, 24)),
            ("custom_interval_minutes", (0, 1440)),
            ("dynamic_interval_minutes", (30, 1440)),
        ):
            if field in data:
                cdt[field] = _integer(data, field, cdt[field], minimum, maximum)
        if "fixed_switch_time" in data:
            value = str(data.get("fixed_switch_time") or "").strip()
            if value:
                _hhmm({"fixed_switch_time": value}, "fixed_switch_time", value, "固定切换时间")
            cdt["fixed_switch_time"] = value
        if "time_switch_mode" in data:
            value = str(data.get("time_switch_mode") or "").strip().lower()
            if value not in cdt_engine.TIME_SWITCH_MODES:
                raise CdtActionError("按时间切换模式非法")
            cdt["time_switch_mode"] = value
        if "interval_start_time" in data:
            value = str(data.get("interval_start_time") or "").strip() or "00:00:00"
            if cdt_engine.parse_hhmmss(value) is None:
                raise CdtActionError("间隔起点必须是 HH:MM 或 HH:MM:SS")
            cdt["interval_start_time"] = value
        if "fallback_address" in data:
            value = str(data.get("fallback_address") or "").strip()
            if not cdt_engine.is_plausible_fallback(value):
                raise CdtActionError("备用地址必须是 IPv4 或域名")
            cdt["fallback_address"] = value
        if "threshold_recovery_action" in data:
            value = str(data.get("threshold_recovery_action") or "").strip().lower()
            if value not in cdt_engine.RECOVERY_ACTIONS:
                raise CdtActionError("阈值恢复动作必须是 start 或 keep_stopped")
            cdt["threshold_recovery_action"] = value
        if "cloudflare_token" in data:
            token = str(data.get("cloudflare_token") or "").strip()
            if token:
                cdt["cloudflare_token"] = token
        if data.get("clear_cloudflare_token"):
            cdt["cloudflare_token"] = ""
        for field in ("cloudflare_zone", "cloudflare_email"):
            if field in data:
                cdt[field] = str(data.get(field) or "").strip()
        if "daily_report_time" in data:
            cdt["daily_report_time"] = _hhmm(
                data, "daily_report_time", cdt["daily_report_time"], "日报时间"
            )
        for field in (
            "daily_report_enabled",
            "notify_threshold_alarm",
            "notify_group_change",
            "notify_eip_replace",
        ):
            if field in data:
                cdt[field] = _bool(data, field, cdt[field])
        config["cdt"] = cdt
        _save(guard, config)
    return payload(guard)


# ---------------------------------------------------------------------------
# accounts
# ---------------------------------------------------------------------------


def save_account(guard, data, index=None):
    with guard.config_lock():
        config = guard.load_config()
        accounts = config.setdefault("accounts", [])
        index = _resolve_index(index, accounts, "账号")
        existing = accounts[index] if index is not None else None
        candidate = dict(existing or {})
        candidate["name"] = _require_text(data, "name", candidate.get("name", ""), "名称")
        candidate["region"] = _require_text(data, "region", candidate.get("region", ""), "地域")
        candidate["instance_id"] = _require_text(
            data, "instance_id", candidate.get("instance_id", ""), "实例 ID"
        )
        candidate["access_key_id"] = _require_text(
            data, "access_key_id", candidate.get("access_key_id", ""), "AccessKey ID"
        )
        candidate["access_key_secret"] = _keep_secret(
            data, "access_key_secret", candidate.get("access_key_secret", "")
        )
        if not candidate["access_key_secret"]:
            raise CdtActionError("AccessKey Secret 不能为空")
        candidate["id"] = str(candidate.get("id") or candidate["instance_id"])
        candidate["site"] = guard.normalize_site(
            data.get("site", candidate.get("site")), default="global"
        )
        for field, (minimum, maximum) in EXTRA_ACCOUNT_NUMBERS.items():
            candidate[field] = _number(
                data, field, candidate.get(field, minimum), minimum, maximum
            )
        for field, (minimum, maximum) in ACCOUNT_OVERRIDES.items():
            raw = data.get(field, candidate.get(field))
            if raw in ("", None):
                candidate[field] = None
            else:
                candidate[field] = _number(data, field, raw, minimum, maximum)
        for field, default in (
            ("ddns_enabled", True),
            ("billing_enabled", True),
            ("daily_schedule_enabled", False),
        ):
            candidate[field] = _bool(data, field, bool(candidate.get(field, default)))
        for field, default in (("daily_on_time", "08:00"), ("daily_off_time", "20:00")):
            candidate[field] = _hhmm(data, field, candidate.get(field, default) or default, field)
        raw = data.get("switch_diff_mode", candidate.get("switch_diff_mode"))
        if raw in ("", None):
            candidate["switch_diff_mode"] = None
        else:
            value = str(raw).strip().lower()
            if value not in ("percent", "gb"):
                raise CdtActionError("switch_diff_mode 必须是 percent 或 gb")
            candidate["switch_diff_mode"] = value
        for field, allowed in (
            ("exclusion_action", cdt_engine.EXCLUSION_ACTIONS),
            ("recovery_action", cdt_engine.RECOVERY_ACTIONS),
        ):
            raw = data.get(field, candidate.get(field))
            if raw in ("", None):
                candidate[field] = None
            else:
                value = str(raw).strip().lower()
                if value not in allowed:
                    raise CdtActionError("{} 取值非法".format(field))
                candidate[field] = value
        groups = data.get("group_ids", candidate.get("group_ids", []))
        if groups is None:
            groups = []
        if not isinstance(groups, list):
            raise CdtActionError("group_ids 必须是数组")
        known = {str(item.get("name")) for item in config.get("groups") or []}
        candidate["group_ids"] = [str(item) for item in groups if str(item) in known]
        if index is None:
            accounts.append(candidate)
        else:
            accounts[index] = candidate
        _save(guard, config)
    return {
        "index": index if index is not None else len(accounts) - 1,
        "account": account_public(candidate, cdt_engine.cdt_config(config)),
    }


def delete_account(guard, index):
    with guard.config_lock():
        config = guard.load_config()
        accounts = config.get("accounts") or []
        if index < 0 or index >= len(accounts):
            raise CdtActionError("账号不存在", 404)
        removed = accounts.pop(index)
        for domain in config.get("domains") or []:
            if str(domain.get("current_account_id") or "") == str(removed.get("id")):
                domain["current_account_id"] = None
                domain["fallback_active"] = True
        _save(guard, config)
    return {"deleted": removed.get("name")}


def set_account_groups(guard, index, group_ids):
    with guard.config_lock():
        config = guard.load_config()
        accounts = config.get("accounts") or []
        if index < 0 or index >= len(accounts):
            raise CdtActionError("账号不存在", 404)
        if not isinstance(group_ids, list):
            raise CdtActionError("group_ids 必须是数组")
        known = {str(item.get("name")) for item in config.get("groups") or []}
        accounts[index]["group_ids"] = [str(item) for item in group_ids if str(item) in known]
        _save(guard, config)
        return account_public(accounts[index], cdt_engine.cdt_config(config))


# ---------------------------------------------------------------------------
# groups
# ---------------------------------------------------------------------------


def save_group(guard, data, index=None):
    with guard.config_lock():
        config = guard.load_config()
        groups = config.setdefault("groups", [])
        index = _resolve_index(index, groups, "分组")
        existing = groups[index] if index is not None else None
        candidate = dict(existing or {})
        name = _require_text(data, "name", candidate.get("name", ""), "分组名称")
        for other_index, other in enumerate(groups):
            if other_index == index:
                continue
            if str(other.get("name")) == name:
                raise CdtActionError("分组名称已存在")
        previous_name = str(candidate.get("name") or "")
        candidate["name"] = name
        mode = str(data.get("switch_mode", candidate.get("switch_mode", "")) or "").strip().lower()
        if mode and mode not in ("time", "load_balance", "dynamic"):
            raise CdtActionError("分组切换模式必须是 time、load_balance、dynamic 或留空")
        candidate["switch_mode"] = mode
        for field, (minimum, maximum) in GROUP_NUMBERS.items():
            raw = data.get(field, candidate.get(field))
            if raw in ("", None):
                candidate[field] = None
            else:
                candidate[field] = _integer(data, field, raw, minimum, maximum)
        for field in ("interval_start_time", "fixed_switch_time"):
            raw = str(data.get(field, candidate.get(field, "")) or "").strip()
            candidate[field] = (
                _hhmm({"value": raw}, "value", raw, field) if raw else ""
            )
        raw_mode = str(
            data.get("switch_diff_mode", candidate.get("switch_diff_mode", "")) or ""
        ).strip().lower()
        if raw_mode and raw_mode not in ("percent", "gb"):
            raise CdtActionError("分组 switch_diff_mode 必须是 percent 或 gb")
        candidate["switch_diff_mode"] = raw_mode
        for field, allowed in (
            ("exclusion_action", cdt_engine.EXCLUSION_ACTIONS),
            ("recovery_action", cdt_engine.RECOVERY_ACTIONS),
            ("idle_action", cdt_engine.EXCLUSION_ACTIONS),
        ):
            raw = str(data.get(field, candidate.get(field, "")) or "").strip().lower()
            if raw and raw not in allowed:
                raise CdtActionError("分组 {} 取值非法".format(field))
            candidate[field] = raw
        raw_tmode = str(
            data.get("time_switch_mode", candidate.get("time_switch_mode", "")) or ""
        ).strip().lower()
        if raw_tmode and raw_tmode not in cdt_engine.TIME_SWITCH_MODES:
            raise CdtActionError("分组 time_switch_mode 非法")
        candidate["time_switch_mode"] = raw_tmode
        candidate["paused"] = _bool(data, "paused", bool(candidate.get("paused", False)))
        if index is None:
            groups.append(candidate)
        else:
            groups[index] = candidate
        if previous_name and previous_name != name:
            for account in config.get("accounts") or []:
                account["group_ids"] = [
                    name if str(item) == previous_name else str(item)
                    for item in account.get("group_ids") or []
                ]
            for domain in config.get("domains") or []:
                if str(domain.get("group") or "") == previous_name:
                    domain["group"] = name
        _save(guard, config)
        resolved = index if index is not None else len(groups) - 1
    return {"index": resolved, "group": group_public(candidate, resolved)}


def delete_group(guard, index):
    with guard.config_lock():
        config = guard.load_config()
        groups = config.get("groups") or []
        if index < 0 or index >= len(groups):
            raise CdtActionError("分组不存在", 404)
        removed = groups.pop(index)
        name = str(removed.get("name") or "")
        for account in config.get("accounts") or []:
            account["group_ids"] = [
                item for item in account.get("group_ids") or [] if str(item) != name
            ]
        for domain in config.get("domains") or []:
            if str(domain.get("group") or "") == name:
                domain["group"] = ""
        _save(guard, config)
    return {"deleted": name}


def toggle_group(guard, index, paused):
    with guard.config_lock():
        config = guard.load_config()
        groups = config.get("groups") or []
        if index < 0 or index >= len(groups):
            raise CdtActionError("分组不存在", 404)
        groups[index]["paused"] = bool(paused)
        _save(guard, config)
        return group_public(groups[index], index)


# ---------------------------------------------------------------------------
# domains
# ---------------------------------------------------------------------------


def save_domain(guard, data, index=None):
    with guard.config_lock():
        config = guard.load_config()
        domains = config.setdefault("domains", [])
        index = _resolve_index(index, domains, "域名")
        existing = domains[index] if index is not None else None
        candidate = dict(existing or {})
        name = _require_text(data, "name", candidate.get("name", ""), "域名").lower()
        if any(char.isspace() for char in name):
            raise CdtActionError("域名不能包含空白")
        for other_index, other in enumerate(domains):
            if other_index == index:
                continue
            if str(other.get("name") or "").lower() == name:
                raise CdtActionError("域名已存在")
        candidate["name"] = name
        candidate["zone"] = str(data.get("zone", candidate.get("zone", "")) or "").strip()
        candidate["priority"] = _integer(
            data, "priority", candidate.get("priority", 0), 0, 10000
        )
        record_type = str(
            data.get("record_type", candidate.get("record_type", "A")) or "A"
        ).upper()
        if record_type not in ("A", "AAAA", "CNAME"):
            raise CdtActionError("记录类型只支持 A、AAAA、CNAME")
        candidate["record_type"] = record_type
        candidate["ttl"] = _integer(data, "ttl", candidate.get("ttl", 1), 1, 86400)
        candidate["proxied"] = _bool(data, "proxied", bool(candidate.get("proxied", False)))
        candidate["enabled"] = _bool(data, "enabled", bool(candidate.get("enabled", True)))
        group = str(data.get("group", candidate.get("group", "")) or "").strip()
        if group:
            known = {str(item.get("name")) for item in config.get("groups") or []}
            if group not in known:
                raise CdtActionError("分组不存在: {}".format(group))
        candidate["group"] = group
        candidate.setdefault("current_account_id", None)
        candidate.setdefault("current_ip", "")
        candidate.setdefault("fallback_active", False)
        if index is None:
            domains.append(candidate)
        else:
            domains[index] = candidate
        _save(guard, config)
        resolved = index if index is not None else len(domains) - 1
    return {"index": resolved, "domain": domain_public(candidate, resolved)}


def delete_domain(guard, index):
    with guard.config_lock():
        config = guard.load_config()
        domains = config.get("domains") or []
        if index < 0 or index >= len(domains):
            raise CdtActionError("域名不存在", 404)
        removed = domains.pop(index)
        _save(guard, config)
    return {"deleted": removed.get("name")}


def assign_domain(guard, index, account_id):
    """Manually point a domain at one account (or release it)."""
    with _exclusive(guard, "域名指定"):
        with guard.config_lock():
            config = guard.load_config()
            domains = config.get("domains") or []
            index = _resolve_index(index, domains, "域名")
            entry = domains[index]
            target = None
            for account in config.get("accounts") or []:
                if account_id and str(account.get("id")) == str(account_id):
                    target = account
                    break
            entry["current_account_id"] = str(target.get("id")) if target else None
            entry["fallback_active"] = False
            if target and target.get("public_ip"):
                entry["current_ip"] = str(target["public_ip"])
            _save(guard, config)
        if target is None:
            return {"domain": entry.get("name"), "account": None}
        try:
            client = cdt_panel.ddns_client(config)
            result = cdt_panel.sync_domain(
                config, entry, str(target.get("public_ip") or ""), client=client
            )
        except cdt_panel.CdtPanelError as exc:
            raise CdtActionError(str(exc), 409)
        with guard.config_lock():
            current = guard.load_config()
            current["domains"] = config.get("domains", current.get("domains", []))
            _save(guard, current)
        return {"domain": entry.get("name"), "account": target.get("name"), "ddns": result}


def _exclusive(guard, label):
    """Take the scheduler's cycle lock so manual operations cannot race a
    running round and overwrite config.json with stale account/domain data."""
    return _Exclusive(guard, label)


class _Exclusive:
    def __init__(self, guard, label):
        self.guard = guard
        self.label = label
        self.context = None

    def __enter__(self):
        self.context = self.guard.cycle_lock()
        locked = self.context.__enter__()
        if not locked:
            self.context.__exit__(None, None, None)
            raise CdtActionError("{} 正在执行调度，请稍后重试".format(self.label), 409)
        return self

    def __exit__(self, *args):
        return self.context.__exit__(*args)


def sync_domains(guard):
    """Force one Cloudflare sync round for every enabled domain."""
    with _exclusive(guard, "DNS 同步"):
        return _sync_domains_locked(guard)


def _sync_domains_locked(guard):
    config = guard.load_config()
    accounts = cdt_panel.configured_accounts(config)
    views = cdt_engine.build_domain_views(config)
    if not views:
        raise CdtActionError("没有配置域名", 409)
    try:
        client = cdt_panel.ddns_client(config)
    except cdt_panel.CdtPanelError as exc:
        raise CdtActionError(str(exc), 409)
    by_account = {str(item.get("id")): item for item in accounts}
    results = []
    for view in views:
        if not view.get("enabled"):
            continue
        entry = None
        for candidate in config.get("domains") or []:
            if str(candidate.get("name") or "").lower() == view["name"].lower():
                entry = candidate
                break
        if entry is None:
            continue
        ip = str(entry.get("current_ip") or "")
        account_id = str(entry.get("current_account_id") or "")
        if account_id and account_id in by_account:
            ip = str(by_account[account_id].get("public_ip") or ip)
        if not ip:
            results.append({"domain": view["name"], "status": "skipped", "detail": "无目标 IP"})
            continue
        result = cdt_panel.sync_domain(config, entry, ip, client=client)
        result["domain"] = view["name"]
        results.append(result)
    with guard.config_lock():
        current = guard.load_config()
        current["domains"] = config.get("domains", current.get("domains", []))
        _save(guard, current)
    return {"results": results}


# ---------------------------------------------------------------------------
# runtime operations
# ---------------------------------------------------------------------------


def run_round(guard, dry_run=False):
    """Manual scheduling round.

    ``run_cdt_round`` already serialises through the cycle lock, so this must
    not take it again: the lock is non-reentrant and a nested acquisition
    always fails, which surfaced as a 500 on ``/api/cdt/run``.
    """
    try:
        result = guard.run_cdt_round(dry_run=dry_run, force=True)
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)
    if result is None:
        raise CdtActionError("CDT 调度未启用或未到检查间隔", 409)
    return result


def refresh_accounts(guard):
    with _exclusive(guard, "账号刷新"):
        config = guard.load_config()
        state = guard.load_state()
        cache = (state.get("cdt") or {}).get("billing")
        if not isinstance(cache, dict):
            cache = {}
        report = cdt_panel.refresh_accounts(config, billing_cache=cache)
        state.setdefault("cdt", {})["billing"] = cache
        guard.save_state(state)
        with guard.config_lock():
            current = guard.load_config()
            current["accounts"] = config.get("accounts", current.get("accounts", []))
            _save(guard, current)
    return report


def replace_eip(guard, account_id):
    try:
        return guard.replace_instance_eip(None, account_id)
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)


def probe_account(guard, index):
    config = guard.load_config()
    accounts = config.get("accounts") or []
    if index < 0 or index >= len(accounts):
        raise CdtActionError("账号不存在", 404)
    account = accounts[index]
    try:
        client = cdt_panel.client_for(account)
        instance_id = str(account.get("instance_id") or "")
        status = client.describe_instances([instance_id]).get(instance_id, {})
        traffic = client.cdt_traffic_gb()
        eip = None
        if instance_id.startswith("i-"):
            eip = client.describe_eip_for_instance(instance_id)
        try:
            bill = client.billing(currency=aliyun_rpc.currency_for_site(account.get("site")))
        except Exception as exc:
            bill = {"error": aliyun_rpc.brief_error(exc)}
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)
    return {
        "instance": status,
        "traffic_gb": round(float(traffic), 4),
        "eip": eip,
        "billing": bill,
    }


def send_daily_report(guard):
    config = guard.load_config()
    chunks = cdt_panel.daily_report_chunks(config, state=guard.load_state())
    if not chunks:
        raise CdtActionError("没有可发送的日报内容", 409)
    telegram = config.get("telegram", {})
    try:
        for chunk in chunks:
            guard.send_telegram_message(telegram, chunk["text"])
    except Exception as exc:
        raise CdtActionError(guard.compact_error(exc), 502)
    return {"chunks": len(chunks), "preview": chunks[0]["text"]}
