#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Multi-account flow scheduling: groups, thresholds, switch modes, DDNS.

This is the reconciliation core shared by the scheduler, the web panel and
the Telegram bot. It is pure logic plus injected operations, so the whole
decision layer is testable without touching Aliyun or Cloudflare:

    accounts + domains + config -> Plan(actions, notifications)
    Plan -> execute_plan(...)  -> calls cloud.start/stop and dns.set_record

Semantics ported from Alicloud_ECS_CDTPanel:

* allocatable = ddns_enabled and usage known and usage < threshold and
  status in (Running, Stopped, Starting, Pending) and inside daily window
* eviction uses 2% hysteresis around the protection threshold
* per-group switch modes: time / load_balance / dynamic (no "both" at
  group level; a group with no mode follows the global mode)
* switch reasons, in priority order: threshold_eviction, daily_window,
  initial_assign, fixed_time, interval_switch, dynamic_switch, traffic_diff
* execute order is strictly start -> dns -> stop, so a DNS change never
  points at a stopped instance while the old one gets stopped last
"""

import datetime as dt
import re


RECOVERY_HYSTERESIS_PCT = 2.0
IDLE_PRESTART_LEAD_SECONDS = 30
PRESTART_GB_LEAD = 1.0
PRESTART_PCT_LEAD = 1.0
THRESHOLD_ALARM_PCT = 80.0
MIN_DYNAMIC_INTERVAL_MINUTES = 30

ACTION_START = "start"
ACTION_STOP = "stop"
ACTION_DNS = "dns"
ACTION_DNS_FALLBACK = "dns_fallback"
ACTION_DNS_RESTORE = "dns_restore"

SWITCH_MODES = ("time", "load_balance", "dynamic", "both")
GROUP_SWITCH_MODES = ("", "time", "load_balance", "dynamic")
EXCLUSION_ACTIONS = ("none", "stop", "stop_charging")
RECOVERY_ACTIONS = ("start", "keep_stopped")
TIME_SWITCH_MODES = ("", "auto", "off", "interval", "fixed_time")

SWITCH_MODE_LABELS = {
    "time": "定时轮巡",
    "load_balance": "负载均衡",
    "dynamic": "动态切换",
    "both": "定时 + 负载均衡",
}

SWITCH_RULE_LABELS = {
    "threshold_eviction": "流量超阈值踢出",
    "daily_window": "每日开机窗口外",
    "initial_assign": "首次分配",
    "fixed_time": "每天固定时刻切换",
    "interval_switch": "定时轮巡切换",
    "dynamic_switch": "动态切换（切到剩余流量最多）",
    "traffic_diff": "流量差值达标切换",
    "traffic_diff_gb": "流量差值达标切换（GB 模式）",
    "ip_changed": "实例公网 IP 变化",
    "keepalive": "保活拉起",
    "keepalive_before_switch": "切换目标已停机，先保活拉起",
    "idle": "闲时停机",
    "exclusion": "流量保护停机",
    "no_allocatable": "无可分配实例",
    "group_paused": "分组已暂停",
}

DEFAULT_CDT_CONFIG = {
    "enabled": False,
    "switch_mode": "both",
    "quota_gb": 200,
    "protection_threshold_pct": 95,
    "switch_diff_pct": 10,
    "switch_diff_mode": "percent",
    "switch_diff_gb": 10,
    "exclusion_action": "none",
    "idle_action": "none",
    "check_interval_minutes": 5,
    "fixed_switch_time": "",
    "time_switch_mode": "",
    "interval_hours": 6,
    "custom_interval_minutes": 0,
    "interval_start_time": "00:00:00",
    "dynamic_interval_minutes": 30,
    "fallback_address": "fallback.example.xyz",
    "threshold_recovery_action": "start",
    "cloudflare_token": "",
    "cloudflare_zone": "",
    "cloudflare_email": "",
    "daily_report_enabled": True,
    "daily_report_time": "00:00",
    "notify_threshold_alarm": True,
    "notify_group_change": True,
    "notify_eip_replace": True,
}


class CdtEngineError(RuntimeError):
    pass


# ---------------------------------------------------------------------------
# normalization helpers
# ---------------------------------------------------------------------------


def parse_hhmm(value):
    """HH:MM -> (hour, minute); anything malformed falls back to (0, 0)."""
    parts = str(value or "").strip().split(":")
    if len(parts) != 2:
        return 0, 0
    try:
        hour, minute = int(parts[0]), int(parts[1])
    except (TypeError, ValueError):
        return 0, 0
    if not 0 <= hour <= 23 or not 0 <= minute <= 59:
        return 0, 0
    return hour, minute


def parse_hhmmss(value):
    """HH:MM[:SS] -> (hour, minute, second); empty or malformed -> None."""
    text = str(value or "").strip()
    if not text:
        return None
    parts = text.split(":")
    if len(parts) not in (2, 3):
        return None
    try:
        numbers = [int(item) for item in parts]
    except (TypeError, ValueError):
        return None
    while len(numbers) < 3:
        numbers.append(0)
    hour, minute, second = numbers
    if not 0 <= hour < 24 or not 0 <= minute < 60 or not 0 <= second < 60:
        return None
    return hour, minute, second


def normalize_switch_mode(value, allow_both=True):
    mode = str(value or "").strip().lower()
    allowed = SWITCH_MODES if allow_both else GROUP_SWITCH_MODES
    return mode if mode in allowed else ("both" if allow_both else "")


def normalize_exclusion(value):
    mode = str(value or "").strip().lower()
    if mode == "evict_ddns":
        return "none"
    return mode if mode in EXCLUSION_ACTIONS else "none"


def normalize_recovery(value):
    mode = str(value or "").strip().lower()
    return mode if mode in RECOVERY_ACTIONS else "start"


def normalize_time_switch_mode(value):
    mode = str(value or "").strip().lower()
    if mode == "night_only":
        return "off"
    return mode if mode in TIME_SWITCH_MODES else ""


def normalize_diff_mode(value):
    mode = str(value or "").strip().lower()
    return mode if mode in ("percent", "gb") else "percent"


def to_float(value, default=0.0):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return default
    return number


def to_int(value, default=0):
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return default


def to_bool(value, default=False):
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return bool(value)
    text = str(value or "").strip().lower()
    if text in ("1", "true", "yes", "on"):
        return True
    if text in ("0", "false", "no", "off", ""):
        return False
    return default


def cdt_config(config):
    """Return the normalized ``cdt`` block of the daemon config."""
    raw = config.get("cdt", {}) if isinstance(config, dict) else {}
    if not isinstance(raw, dict):
        raw = {}
    merged = dict(DEFAULT_CDT_CONFIG)
    merged.update({key: value for key, value in raw.items() if value is not None})
    merged["enabled"] = to_bool(merged.get("enabled"), False)
    merged["switch_mode"] = normalize_switch_mode(merged.get("switch_mode"), True)
    merged["quota_gb"] = max(1.0, to_float(merged.get("quota_gb"), 200.0))
    threshold = to_float(merged.get("protection_threshold_pct"), 95.0)
    merged["protection_threshold_pct"] = min(100.0, max(1.0, threshold))
    merged["switch_diff_pct"] = max(0.0, to_float(merged.get("switch_diff_pct"), 10.0))
    merged["switch_diff_mode"] = normalize_diff_mode(merged.get("switch_diff_mode"))
    merged["switch_diff_gb"] = max(0.0, to_float(merged.get("switch_diff_gb"), 10.0))
    merged["exclusion_action"] = normalize_exclusion(merged.get("exclusion_action"))
    merged["idle_action"] = normalize_exclusion(merged.get("idle_action"))
    merged["check_interval_minutes"] = max(1, to_int(merged.get("check_interval_minutes"), 5))
    merged["fixed_switch_time"] = str(merged.get("fixed_switch_time") or "").strip()
    merged["time_switch_mode"] = normalize_time_switch_mode(merged.get("time_switch_mode"))
    merged["interval_hours"] = max(0, to_int(merged.get("interval_hours"), 6))
    merged["custom_interval_minutes"] = max(0, to_int(merged.get("custom_interval_minutes"), 0))
    merged["interval_start_time"] = (
        str(merged.get("interval_start_time") or "").strip() or "00:00:00"
    )
    merged["dynamic_interval_minutes"] = max(
        MIN_DYNAMIC_INTERVAL_MINUTES, to_int(merged.get("dynamic_interval_minutes"), 30)
    )
    merged["fallback_address"] = (
        str(merged.get("fallback_address") or "").strip() or "fallback.example.xyz"
    )
    merged["threshold_recovery_action"] = normalize_recovery(
        merged.get("threshold_recovery_action")
    )
    merged["daily_report_enabled"] = to_bool(merged.get("daily_report_enabled"), True)
    merged["daily_report_time"] = str(merged.get("daily_report_time") or "00:00")
    for key in ("notify_threshold_alarm", "notify_group_change", "notify_eip_replace"):
        merged[key] = to_bool(merged.get(key), True)
    return merged


def validate_cdt_config(config):
    """Raise CdtEngineError for values the scheduler cannot run with."""
    cdt = cdt_config(config)
    if cdt.get("enabled"):
        if cdt["switch_mode"] not in SWITCH_MODES:
            raise CdtEngineError("switch_mode 必须是 time、load_balance、dynamic 或 both")
        if cdt["time_switch_mode"] in ("", "auto", "fixed_time") and cdt["fixed_switch_time"]:
            if parse_hhmm(cdt["fixed_switch_time"]) == (0, 0) and cdt["fixed_switch_time"] not in (
                "00:00",
                "0:00",
            ):
                raise CdtEngineError("fixed_switch_time 必须是 HH:MM")
        if parse_hhmmss(cdt["interval_start_time"]) is None:
            raise CdtEngineError("interval_start_time 必须是 HH:MM 或 HH:MM:SS")
        if not is_plausible_fallback(cdt["fallback_address"]):
            raise CdtEngineError("fallback_address 必须是有效的 IPv4 地址或域名")
    groups = config.get("groups") if isinstance(config, dict) else None
    if groups is not None:
        if not isinstance(groups, list):
            raise CdtEngineError("groups 必须是数组")
        seen = set()
        for index, group in enumerate(groups, 1):
            if not isinstance(group, dict):
                raise CdtEngineError("第 {} 个分组不是对象".format(index))
            name = str(group.get("name") or "").strip()
            if not name:
                raise CdtEngineError("第 {} 个分组缺少 name".format(index))
            if name in seen:
                raise CdtEngineError("分组名称重复: {}".format(name))
            seen.add(name)
            mode = group.get("switch_mode", "")
            if mode and normalize_switch_mode(mode, False) != mode:
                raise CdtEngineError(
                    "第 {} 个分组的 switch_mode 非法（只允许 time/load_balance/dynamic 或留空）".format(
                        index
                    )
                )
            if group.get("fixed_switch_time"):
                hour, minute = parse_hhmm(group["fixed_switch_time"])
                if (hour, minute) == (0, 0) and str(group["fixed_switch_time"]).strip() not in (
                    "00:00",
                    "0:00",
                ):
                    raise CdtEngineError("第 {} 个分组的 fixed_switch_time 必须是 HH:MM".format(index))
    domains = config.get("domains") if isinstance(config, dict) else None
    if domains is not None:
        if not isinstance(domains, list):
            raise CdtEngineError("domains 必须是数组")
        names = set()
        for index, domain in enumerate(domains, 1):
            if not isinstance(domain, dict):
                raise CdtEngineError("第 {} 个域名不是对象".format(index))
            name = str(domain.get("name") or "").strip()
            if not name:
                raise CdtEngineError("第 {} 个域名缺少 name".format(index))
            lowered = name.lower()
            if lowered in names:
                raise CdtEngineError("域名重复配置: {}".format(name))
            names.add(lowered)
            if re.search(r"\s", name):
                raise CdtEngineError("域名不能包含空白: {}".format(name))
    return cdt


def is_plausible_fallback(value):
    text = str(value or "").strip()
    if not text:
        return False
    if re.match(r"^\d{1,3}(\.\d{1,3}){3}$", text):
        try:
            parts = [int(item) for item in text.split(".")]
        except ValueError:
            return False
        return all(0 <= part <= 255 for part in parts)
    return bool(re.match(r"^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$", text))


# ---------------------------------------------------------------------------
# views
# ---------------------------------------------------------------------------


def build_account_view(account, cdt, group_ids=None):
    """Turn one configured account entry into the scheduling view."""
    quota = to_float(account.get("quota_gb"), cdt["quota_gb"]) or cdt["quota_gb"]
    used = account.get("traffic_gb")
    if used is None:
        used = account.get("traffic_used_gb")
    view = {
        "id": str(account.get("id") or account.get("name") or ""),
        "name": str(account.get("name") or account.get("id") or "未命名"),
        "account_id": str(account.get("account_id") or ""),
        "region": str(account.get("region") or ""),
        "instance_id": str(account.get("instance_id") or ""),
        "site": str(account.get("site") or "global"),
        "quota_gb": float(quota),
        "used_gb": None if used is None else float(used),
        "status": str(account.get("status") or ""),
        "public_ip": str(account.get("public_ip") or ""),
        "priority": to_int(account.get("priority"), 0),
        "group_ids": list(group_ids if group_ids is not None else account.get("group_ids") or []),
        "daily_schedule_enabled": to_bool(account.get("daily_schedule_enabled"), False),
        "daily_on_time": str(account.get("daily_on_time") or "08:00"),
        "daily_off_time": str(account.get("daily_off_time") or "20:00"),
        "ddns_enabled": to_bool(account.get("ddns_enabled"), True),
        "stop_reason": str(account.get("stop_reason") or ""),
        "threshold_override_action": str(account.get("threshold_override_action") or ""),
        "threshold_override_month": str(account.get("threshold_override_month") or ""),
        "paused": to_bool(account.get("paused"), False),
        "last_bill": account.get("billing"),
    }
    for key in (
        "protection_threshold_pct",
        "switch_diff_pct",
        "switch_diff_gb",
        "switch_diff_mode",
        "exclusion_action",
        "recovery_action",
    ):
        if account.get(key) is not None:
            view[key] = account.get(key)
    return view


def build_group_views(config, cdt):
    groups = config.get("groups")
    if not isinstance(groups, list):
        return None
    out = []
    for group in groups:
        out.append(
            {
                "id": str(group.get("name")),
                "name": str(group.get("name") or "默认分组"),
                "switch_mode": normalize_switch_mode(group.get("switch_mode"), False),
                "interval_hours": group.get("interval_hours"),
                "custom_interval_minutes": group.get("custom_interval_minutes"),
                "interval_start_time": group.get("interval_start_time"),
                "fixed_switch_time": group.get("fixed_switch_time"),
                "switch_diff_mode": group.get("switch_diff_mode"),
                "switch_diff_gb": group.get("switch_diff_gb"),
                "switch_diff_pct": group.get("switch_diff_pct"),
                "time_switch_mode": group.get("time_switch_mode"),
                "dynamic_interval_minutes": group.get("dynamic_interval_minutes"),
                "exclusion_action": group.get("exclusion_action"),
                "recovery_action": group.get("recovery_action"),
                "idle_action": group.get("idle_action"),
                "paused": to_bool(group.get("paused"), False),
            }
        )
    return out


def build_domain_views(config):
    domains = config.get("domains")
    if not isinstance(domains, list):
        return []
    out = []
    for index, domain in enumerate(domains):
        out.append(
            {
                "id": "{}#{}".format(str(domain.get("name") or ""), index),
                "order": index,
                "name": str(domain.get("name") or ""),
                "zone": str(domain.get("zone") or ""),
                "priority": to_int(domain.get("priority"), 0),
                "record_type": str(domain.get("record_type") or "A").upper(),
                "ttl": to_int(domain.get("ttl"), 1) or 1,
                "proxied": to_bool(domain.get("proxied"), False),
                "current_account_id": domain.get("current_account_id") or None,
                "current_ip": str(domain.get("current_ip") or ""),
                "fallback_active": to_bool(domain.get("fallback_active"), False),
                "enabled": to_bool(domain.get("enabled"), True),
                "group_id": str(domain.get("group") or domain.get("group_id") or ""),
            }
        )
    return out


# ---------------------------------------------------------------------------
# effective values
# ---------------------------------------------------------------------------


def usage_rate(account):
    used = account.get("used_gb")
    quota = to_float(account.get("quota_gb"), 0.0)
    if used is None or quota <= 0:
        return None
    return (float(used) / quota) * 100.0


def eff_protection(account, cfg):
    value = account.get("protection_threshold_pct")
    return float(value) if value is not None else cfg["protection_threshold_pct"]


def eff_diff(account, cfg):
    value = account.get("switch_diff_pct")
    return float(value) if value is not None else cfg["switch_diff_pct"]


def eff_diff_mode(account, cfg):
    value = account.get("switch_diff_mode")
    return normalize_diff_mode(value if value else cfg["switch_diff_mode"])


def eff_diff_gb(account, cfg):
    value = account.get("switch_diff_gb")
    return float(value) if value is not None else cfg["switch_diff_gb"]


def eff_exclusion(account, cfg):
    value = account.get("exclusion_action")
    return normalize_exclusion(value if value else cfg["exclusion_action"])


def eff_recovery(account, cfg):
    value = account.get("recovery_action")
    return normalize_recovery(value if value else cfg["threshold_recovery_action"])


def threshold_override_active(account, now):
    if str(account.get("threshold_override_action") or "").strip().lower() != "none":
        return False
    month = str(account.get("threshold_override_month") or "").strip()
    if not month or now is None:
        return False
    return month == now.strftime("%Y-%m")


def eff_exclusion_now(account, cfg, now):
    if threshold_override_active(account, now):
        return "none"
    return eff_exclusion(account, cfg)


def keepalive_blocked(account):
    reason = str(account.get("stop_reason") or "").strip().lower()
    return reason if reason in ("manual", "threshold") else ""


def group_config(group, cfg):
    """Group fields override global ones; empty fields inherit."""
    if not group:
        return cfg
    out = dict(cfg)
    mode = group.get("switch_mode") or ""
    if mode:
        out["switch_mode"] = normalize_switch_mode(mode, False)
    for key, cast in (
        ("interval_hours", to_int),
        ("custom_interval_minutes", to_int),
        ("dynamic_interval_minutes", to_int),
    ):
        if group.get(key) is not None:
            out[key] = cast(group.get(key), out.get(key) or 0)
    for key in ("interval_start_time", "fixed_switch_time"):
        if group.get(key) is not None and str(group.get(key)).strip():
            out[key] = str(group[key]).strip()
    if group.get("switch_diff_mode"):
        out["switch_diff_mode"] = normalize_diff_mode(group["switch_diff_mode"])
    if group.get("switch_diff_gb") is not None:
        out["switch_diff_gb"] = to_float(group["switch_diff_gb"], out["switch_diff_gb"])
    if group.get("switch_diff_pct") is not None:
        out["switch_diff_pct"] = to_float(group["switch_diff_pct"], out["switch_diff_pct"])
    if group.get("time_switch_mode") is not None:
        out["time_switch_mode"] = normalize_time_switch_mode(group["time_switch_mode"])
    elif out.get("switch_mode") == "time":
        out["time_switch_mode"] = "interval"
    if group.get("idle_action"):
        out["idle_action"] = normalize_exclusion(group["idle_action"])
    if group.get("dynamic_interval_minutes") is not None:
        out["dynamic_interval_minutes"] = max(
            MIN_DYNAMIC_INTERVAL_MINUTES,
            to_int(group["dynamic_interval_minutes"], out["dynamic_interval_minutes"]),
        )
    return out


def effective_dynamic_interval(cfg):
    value = to_int(cfg.get("dynamic_interval_minutes"), 30) or 30
    return max(MIN_DYNAMIC_INTERVAL_MINUTES, value)


def effective_interval_minutes(cfg):
    if str(cfg.get("switch_mode") or "").lower() == "dynamic":
        return effective_dynamic_interval(cfg)
    custom = to_int(cfg.get("custom_interval_minutes"), 0)
    if custom > 0:
        return custom
    hours = to_int(cfg.get("interval_hours"), 0)
    if hours > 0:
        return hours * 60
    return 360


def latest_scheduled_moment(now, start, minutes):
    hour, minute, second = start
    base = now.replace(hour=hour, minute=minute, second=second, microsecond=0)
    if base > now:
        base -= dt.timedelta(days=1)
    if minutes > 0:
        step = dt.timedelta(minutes=minutes)
        steps = int((now - base).total_seconds() // step.total_seconds())
        if steps > 0:
            base += step * steps
    return base


def interval_anchor_for(now, cfg):
    start = parse_hhmmss(cfg.get("interval_start_time"))
    if start is None:
        return None
    return latest_scheduled_moment(now, start, effective_interval_minutes(cfg))


def interval_due(now, anchor, cfg):
    minutes = effective_interval_minutes(cfg)
    if anchor is None:
        start = parse_hhmmss(cfg.get("interval_start_time"))
        if start is not None:
            moment = latest_scheduled_moment(now, start, minutes)
            return (now - moment) < dt.timedelta(minutes=1)
        if to_int(cfg.get("custom_interval_minutes"), 0) > 0:
            return False
        hours = to_int(cfg.get("interval_hours"), 0) or 6
        return now.minute == 0 and now.hour % hours == 0
    return (now - anchor) >= dt.timedelta(minutes=minutes)


def in_daily_window(account, now):
    if not account.get("daily_schedule_enabled"):
        return True
    on_hour, on_minute = parse_hhmm(account.get("daily_on_time") or "08:00")
    off_hour, off_minute = parse_hhmm(account.get("daily_off_time") or "20:00")
    on_at = now.replace(hour=on_hour, minute=on_minute, second=0, microsecond=0)
    off_at = now.replace(hour=off_hour, minute=off_minute, second=0, microsecond=0)
    if off_at <= on_at:
        off_at += dt.timedelta(days=1)
    if now < on_at:
        on_at -= dt.timedelta(days=1)
        off_at -= dt.timedelta(days=1)
    return on_at <= now < off_at


def is_allocatable(account, cfg, now):
    if not account.get("ddns_enabled"):
        return False
    if usage_rate(account) is None:
        return False
    if usage_rate(account) >= eff_protection(account, cfg):
        return False
    if str(account.get("status") or "") not in ("Running", "Stopped", "Starting", "Pending"):
        return False
    if now is not None and not in_daily_window(account, now):
        return False
    return True


def sorted_accounts(accounts):
    return sorted(
        accounts,
        key=lambda item: (
            usage_rate(item) is None,
            usage_rate(item) if usage_rate(item) is not None else 0.0,
            to_int(item.get("priority"), 0),
            str(item.get("id") or ""),
        ),
    )


def assign_domains(domains, accounts, cfg, now, exclude_ids):
    pool = [
        account
        for account in sorted_accounts(accounts)
        if str(account.get("id")) not in exclude_ids and is_allocatable(account, cfg, now)
    ]
    if not pool:
        return {}
    enabled = [domain for domain in domains if domain.get("enabled")]
    enabled.sort(key=lambda item: (to_int(item.get("priority"), 0), to_int(item.get("order"), 0)))
    return {
        domain["id"]: str(pool[index % len(pool)].get("id"))
        for index, domain in enumerate(enabled)
    }


def switch_rule_text(reason):
    return SWITCH_RULE_LABELS.get(str(reason or "").lower(), str(reason or ""))


def group_change_body(group_name, current_name, target_name, reason, switch_mode):
    rule = switch_rule_text(reason)
    label = SWITCH_MODE_LABELS.get(str(switch_mode or "").lower(), "")
    suffix = rule
    if label and label != rule:
        suffix = "{}：{}".format(label, rule)
    return "【{}】{} 已替换为 {}（{}）".format(group_name, current_name, target_name, suffix)


# ---------------------------------------------------------------------------
# plan
# ---------------------------------------------------------------------------


def new_plan():
    return {
        "assignments": {},
        "actions": [],
        "notifications": [],
        "evicted_ids": [],
        "fallback_domain_ids": [],
        "paused_domain_ids": [],
        "fixed_done_by_group": {},
        "time_switch_by_group": {},
        "interval_anchor_by_group": {},
        "keepalive_skipped": [],
        "summary": "",
        "group_ids": [],
    }


def _action(kind, domain_id=None, account_id=None, target_ip="", reason="", detail="", stop_charging=False):
    return {
        "kind": kind,
        "domain_id": domain_id,
        "account_id": account_id,
        "target_ip": target_ip,
        "reason": reason,
        "detail": detail,
        "stop_charging": bool(stop_charging),
    }


def _notify(event, title, body):
    return {"event": event, "title": title, "body": body}


def _record_skip(plan, account, reason):
    for item in plan["keepalive_skipped"]:
        if item["account_id"] == account.get("id") and item["reason"] == reason:
            return
    plan["keepalive_skipped"].append({"account_id": account.get("id"), "reason": reason})


def _already_queued_stop(plan, account_id):
    key = str(account_id)
    return any(
        action["kind"] == ACTION_STOP and str(action.get("account_id")) == key
        for action in plan["actions"]
    )


def _maybe_stop_evicted(plan, account, cfg, stopped_ids, domain, now):
    key = str(account.get("id"))
    if key in stopped_ids or _already_queued_stop(plan, key):
        stopped_ids.add(key)
        return
    action = eff_exclusion_now(account, cfg, now)
    if action == "none":
        stopped_ids.add(key)
        return
    if action in ("stop", "stop_charging"):
        stopped_ids.add(key)
        rate = usage_rate(account)
        usage = ""
        if rate is not None and account.get("used_gb") is not None:
            usage = "（用量 {:.2f}% / {:.2f} G，阈值 {:.0f}%）".format(
                rate, float(account["used_gb"]), eff_protection(account, cfg)
            )
        verb = "节省停机" if action == "stop_charging" else "停机"
        plan["actions"].append(
            _action(
                ACTION_STOP,
                domain_id=domain["id"],
                account_id=key,
                reason="exclusion",
                detail="{} 排除操作：{}{}".format(account.get("name"), verb, usage),
                stop_charging=(action == "stop_charging"),
            )
        )
        plan["notifications"].append(
            _notify("exclusion", "排除操作完成", "{} 已执行{}".format(account.get("name"), verb))
        )


def _account_in_group(account, group_id):
    group_ids = account.get("group_ids") or []
    if group_ids:
        return str(group_id) in [str(item) for item in group_ids]
    return False


def _sorted_domains(domains):
    enabled = [domain for domain in domains if domain.get("enabled")]
    enabled.sort(key=lambda item: (to_int(item.get("priority"), 0), to_int(item.get("order"), 0)))
    return enabled


def plan_single(
    accounts,
    domains,
    cfg,
    now,
    fixed_done_dates,
    last_switch_at,
    grouped,
    previously_evicted,
    group_name,
    force_dynamic=False,
    shared_stopped=None,
):
    fixed_done_dates = fixed_done_dates or set()
    previously_evicted = previously_evicted or set()
    today = now.strftime("%Y-%m-%d")
    by_id = {str(account.get("id")): account for account in accounts}
    plan = new_plan()

    # --- threshold eviction with hysteresis ---
    evicted = set()
    for account in accounts:
        rate = usage_rate(account)
        if rate is None:
            continue
        threshold = eff_protection(account, cfg)
        if rate >= threshold or (
            str(account.get("id")) in previously_evicted
            and rate >= threshold - RECOVERY_HYSTERESIS_PCT
        ):
            evicted.add(str(account.get("id")))
    plan["evicted_ids"] = [
        account["id"] for account in sorted_accounts(accounts) if str(account.get("id")) in evicted
    ]

    pool = [
        account
        for account in sorted_accounts(accounts)
        if str(account.get("id")) not in evicted and is_allocatable(account, cfg, now)
    ]
    pool_ids = {str(account.get("id")) for account in pool}

    # --- switch-mode gating ---
    mode = cfg.get("switch_mode")
    time_enabled = mode in ("time", "both")
    diff_enabled = mode in ("load_balance", "both")
    dynamic_enabled = mode == "dynamic"
    tmode = normalize_time_switch_mode(cfg.get("time_switch_mode")) or "auto"

    # An explicit fixed time wins; otherwise "auto" must still switch, so it
    # degrades to interval switching. Without this, selecting 定时轮巡 with no
    # fixed time configured would silently never switch anything.
    if time_enabled and tmode == "auto" and not cfg.get("fixed_switch_time"):
        tmode = "interval"

    fixed_due = False
    if time_enabled and tmode in ("auto", "fixed_time") and cfg.get("fixed_switch_time"):
        hour, minute = parse_hhmm(cfg["fixed_switch_time"])
        fixed_due = (
            now.hour * 60 + now.minute >= hour * 60 + minute
        ) and today not in fixed_done_dates

    interval_due_flag = False
    dynamic_due_flag = False
    if time_enabled and tmode == "interval":
        if interval_due(now, last_switch_at, cfg):
            interval_due_flag = True
        elif last_switch_at is None:
            anchor = interval_anchor_for(now, cfg) or now
            plan["interval_anchor_by_group"][group_name] = anchor
    if dynamic_enabled:
        if force_dynamic or interval_due(now, last_switch_at, cfg):
            dynamic_due_flag = True
        elif last_switch_at is None:
            anchor = interval_anchor_for(now, cfg) or now
            plan["interval_anchor_by_group"][group_name] = anchor

    if grouped:
        # One group is one pool: every enabled domain in the group points at
        # the same best instance. Skipping the extra domains would leave them
        # on a stale IP forever (their ip_changed resync never runs).
        assignments = {}
        enabled = _sorted_domains(domains)
        if pool:
            best = str(pool[0].get("id"))
            for domain in enabled:
                assignments[domain["id"]] = best
    else:
        assignments = assign_domains(domains, accounts, cfg, now, evicted)

    fixed_triggered = False
    interval_triggered = False
    dynamic_triggered = False
    # ``shared_stopped`` lets the group passes agree on which accounts were
    # already queued for a stop, so one round never stops an instance twice.
    stopped_ids = shared_stopped if shared_stopped is not None else set()
    started_ids = set()

    for domain in _sorted_domains(domains):
        target_id = assignments.get(domain["id"])
        has_target = target_id is not None
        current = None
        if domain.get("current_account_id"):
            current = by_id.get(str(domain["current_account_id"]))

        if not has_target:
            plan["assignments"][domain["id"]] = None
            plan["fallback_domain_ids"].append(domain["id"])
            if not domain.get("fallback_active"):
                plan["actions"].append(
                    _action(
                        ACTION_DNS_FALLBACK,
                        domain_id=domain["id"],
                        target_ip=cfg["fallback_address"],
                        reason="no_allocatable",
                        detail="{} 无可分配实例，切备用地址".format(domain["name"]),
                    )
                )
                plan["notifications"].append(
                    _notify(
                        "fallback",
                        "备用地址已启用",
                        "{}：无可分配实例，已指向备用地址 {}".format(
                            domain["name"], cfg["fallback_address"]
                        ),
                    )
                )
            if current is not None and str(current.get("id")) in evicted:
                rate = usage_rate(current) or 0.0
                suffix = ""
                if eff_exclusion(current, cfg) == "none":
                    suffix = "；排除操作=无，不停机，用量回落后自动恢复。"
                plan["notifications"].append(
                    _notify(
                        "traffic_protection",
                        "流量保护：账户已跳出",
                        "{} 使用率 {:.2f}% ≥ 阈值 {:.0f}%，{} 已切到备用地址{}".format(
                            current.get("name"),
                            rate,
                            eff_protection(current, cfg),
                            domain["name"],
                            suffix,
                        ),
                    )
                )
                _maybe_stop_evicted(plan, current, cfg, stopped_ids, domain, now)
            continue

        target = by_id[target_id]
        plan["assignments"][domain["id"]] = target_id

        if domain.get("fallback_active"):
            plan["notifications"].append(
                _notify(
                    "fallback",
                    "备用地址已恢复",
                    "{}：已有可分配实例，恢复指向 {}".format(domain["name"], target.get("name")),
                )
            )

        # --- already the target: keepalive and IP resync only ---
        if current is not None and str(current.get("id")) == target_id:
            if current.get("status") == "Stopped" and str(current.get("id")) not in started_ids:
                blocked = keepalive_blocked(current)
                if blocked:
                    _record_skip(plan, current, blocked)
                else:
                    started_ids.add(str(current.get("id")))
                    plan["actions"].append(
                        _action(
                            ACTION_START,
                            domain_id=domain["id"],
                            account_id=str(current.get("id")),
                            reason="keepalive",
                            detail="{} 已停机，保活拉起".format(current.get("name")),
                        )
                    )
            elif (
                current.get("status") == "Running"
                and current.get("public_ip")
                and current.get("public_ip") != domain.get("current_ip")
            ):
                plan["actions"].append(
                    _action(
                        ACTION_DNS,
                        domain_id=domain["id"],
                        account_id=str(current.get("id")),
                        target_ip=current.get("public_ip"),
                        reason="ip_changed",
                        detail="{} IP 已变（{} → {}），重新同步".format(
                            domain["name"],
                            domain.get("current_ip") or "—",
                            current.get("public_ip"),
                        ),
                    )
                )
            continue

        # --- switching: decide why ---
        serving = (
            current is not None
            and str(current.get("id")) in pool_ids
            and current.get("status") == "Running"
            and usage_rate(current) is not None
        )
        reason = ""
        if current is not None and str(current.get("id")) in evicted:
            reason = "threshold_eviction"
        elif current is not None and not in_daily_window(current, now):
            reason = "daily_window"
        elif not serving:
            reason = "initial_assign"
        elif fixed_due:
            reason = "fixed_time"
            fixed_triggered = True
        elif interval_due_flag:
            reason = "interval_switch"
            interval_triggered = True
        elif dynamic_due_flag:
            reason = "dynamic_switch"
            dynamic_triggered = True
        elif diff_enabled and current is not None:
            cur_rate, tgt_rate = usage_rate(current), usage_rate(target)
            if cur_rate is not None and tgt_rate is not None:
                if eff_diff_mode(current, cfg) == "gb":
                    gap_gb = float(current.get("used_gb") or 0.0) - float(
                        target.get("used_gb") or 0.0
                    )
                    threshold_gb = eff_diff_gb(current, cfg)
                    if gap_gb >= threshold_gb:
                        reason = "traffic_diff_gb"
                    elif (
                        target.get("status") == "Stopped"
                        and str(target.get("stop_reason") or "").strip().lower() in ("", "idle")
                        and gap_gb >= threshold_gb - PRESTART_GB_LEAD
                    ):
                        if str(target.get("id")) not in started_ids:
                            started_ids.add(str(target.get("id")))
                            plan["actions"].append(
                                _action(
                                    ACTION_START,
                                    domain_id=domain["id"],
                                    account_id=str(target.get("id")),
                                    reason="idle_prestart",
                                    detail="{} 流量差值进入预启动区（差 {:.1f} GB，阈值 {:.0f} GB），提前开机".format(
                                        target.get("name"), gap_gb, threshold_gb
                                    ),
                                )
                            )
                else:
                    gap = cur_rate - tgt_rate
                    threshold_pct = eff_diff(current, cfg)
                    if gap >= threshold_pct:
                        reason = "traffic_diff"
                    elif (
                        target.get("status") == "Stopped"
                        and str(target.get("stop_reason") or "").strip().lower() in ("", "idle")
                        and gap >= threshold_pct - PRESTART_PCT_LEAD
                    ):
                        if str(target.get("id")) not in started_ids:
                            started_ids.add(str(target.get("id")))
                            plan["actions"].append(
                                _action(
                                    ACTION_START,
                                    domain_id=domain["id"],
                                    account_id=str(target.get("id")),
                                    reason="idle_prestart",
                                    detail="{} 流量差值进入预启动区（差 {:.2f}%，阈值 {:.0f}%），提前开机".format(
                                        target.get("name"), gap, threshold_pct
                                    ),
                                )
                            )
        if not reason:
            continue

        dns_queued = False
        target_status = str(target.get("status") or "")
        if target_status == "Stopped":
            blocked = keepalive_blocked(target)
            if blocked:
                _record_skip(plan, target, blocked)
                continue
            if str(target.get("id")) not in started_ids:
                started_ids.add(str(target.get("id")))
                plan["actions"].append(
                    _action(
                        ACTION_START,
                        domain_id=domain["id"],
                        account_id=str(target.get("id")),
                        reason="keepalive_before_switch",
                        detail="切换目标 {} 已停机，先保活拉起".format(target.get("name")),
                    )
                )
            if target.get("public_ip"):
                plan["actions"].append(
                    _action(
                        ACTION_DNS,
                        domain_id=domain["id"],
                        account_id=str(target.get("id")),
                        target_ip=target.get("public_ip"),
                        reason=reason,
                        detail="{} 待 {} Running 后切过去".format(domain["name"], target.get("name")),
                    )
                )
                dns_queued = True
        elif target_status == "Running":
            if not target.get("public_ip"):
                continue
            plan["actions"].append(
                _action(
                    ACTION_DNS,
                    domain_id=domain["id"],
                    account_id=str(target.get("id")),
                    target_ip=target.get("public_ip"),
                    reason=reason,
                    detail="{} → {}（{}）".format(domain["name"], target.get("name"), reason),
                )
            )
            dns_queued = True
        else:
            if not target.get("public_ip"):
                continue
            plan["actions"].append(
                _action(
                    ACTION_DNS,
                    domain_id=domain["id"],
                    account_id=str(target.get("id")),
                    target_ip=target.get("public_ip"),
                    reason=reason,
                    detail="{} → {}（{}，实例启动中）".format(
                        domain["name"], target.get("name"), reason
                    ),
                )
            )
            dns_queued = True

        if reason == "threshold_eviction" and current is not None:
            action = eff_exclusion(current, cfg)
            rate = usage_rate(current) or 0.0
            suffix = ""
            if action == "none":
                suffix = "；排除操作=无，只踢出、不停机，用量回落后自动恢复。"
            plan["notifications"].append(
                _notify(
                    "traffic_protection",
                    "流量保护：账户已跳出",
                    "{} 使用率 {:.2f}% ≥ 阈值 {:.0f}%，{} 已切到 {}{}".format(
                        current.get("name"),
                        rate,
                        eff_protection(current, cfg),
                        domain["name"],
                        target.get("name"),
                        suffix,
                    ),
                )
            )
            plan["notifications"].append(
                _notify(
                    "group_change",
                    "分组动态",
                    group_change_body(
                        group_name,
                        current.get("name"),
                        target.get("name"),
                        reason,
                        cfg.get("switch_mode"),
                    ),
                )
            )
            _maybe_stop_evicted(plan, current, cfg, stopped_ids, domain, now)
        elif reason in (
            "traffic_diff",
            "traffic_diff_gb",
            "fixed_time",
            "interval_switch",
            "dynamic_switch",
            "daily_window",
        ):
            if reason == "daily_window":
                detail = "{} → {}（当前实例 {} 不在每日开机窗口内）".format(
                    domain["name"], target.get("name"), current.get("name") if current else "—"
                )
            elif reason == "traffic_diff_gb":
                detail = "{} → {}（按流量差值切换：{:.1f} - {:.1f} = {:.1f} GB ≥ {:.0f} GB）".format(
                    domain["name"],
                    target.get("name"),
                    float(current.get("used_gb") or 0.0),
                    float(target.get("used_gb") or 0.0),
                    float(current.get("used_gb") or 0.0) - float(target.get("used_gb") or 0.0),
                    eff_diff_gb(current, cfg),
                )
            elif reason == "interval_switch":
                detail = "{} → {}（间隔切换：每 {} 分钟，不论差值切到用量最低）".format(
                    domain["name"], target.get("name"), effective_interval_minutes(cfg)
                )
            elif reason == "dynamic_switch":
                detail = "{} → {}（动态切换：每 {} 分钟，切到剩余流量最多）".format(
                    domain["name"], target.get("name"), effective_dynamic_interval(cfg)
                )
            else:
                detail = "{} → {}（{}）".format(domain["name"], target.get("name"), reason)
            plan["notifications"].append(_notify("dns_change", "DNS 指向变化", detail))
            plan["notifications"].append(
                _notify(
                    "group_change",
                    "分组动态",
                    group_change_body(
                        group_name,
                        current.get("name") if current else "—",
                        target.get("name"),
                        reason,
                        cfg.get("switch_mode"),
                    ),
                )
            )

        # --- idle action: stop the replaced instance after DNS moved ---
        if (
            dns_queued
            and reason != "threshold_eviction"
            and current is not None
            and str(current.get("id")) != target_id
            and str(current.get("id")) in pool_ids
            and current.get("status") == "Running"
        ):
            idle = normalize_exclusion(cfg.get("idle_action"))
            if idle in ("stop", "stop_charging") and str(current.get("id")) not in stopped_ids:
                stopped_ids.add(str(current.get("id")))
                verb = "节省停机" if idle == "stop_charging" else "停机"
                plan["actions"].append(
                    _action(
                        ACTION_STOP,
                        domain_id=domain["id"],
                        account_id=str(current.get("id")),
                        reason="idle",
                        detail="{} 已被 {} 接替，闲时动作：{}".format(
                            current.get("name"), target.get("name"), verb
                        ),
                        stop_charging=(idle == "stop_charging"),
                    )
                )

    # --- keepalive sweep: start every eligible stopped standby ---
    for account in sorted_accounts(accounts):
        key = str(account.get("id"))
        if key in started_ids or key in evicted:
            continue
        if account.get("status") != "Stopped":
            continue
        if not is_allocatable(account, cfg, now):
            continue
        if eff_recovery(account, cfg) == "keep_stopped":
            continue
        blocked = keepalive_blocked(account)
        if not blocked and str(account.get("stop_reason") or "").strip().lower() == "idle":
            blocked = "idle"
        if blocked:
            _record_skip(plan, account, blocked)
            continue
        started_ids.add(key)
        plan["actions"].append(
            _action(
                ACTION_START,
                account_id=key,
                reason="keepalive",
                detail="{} 已停机，保活拉起".format(account.get("name")),
            )
        )

    if fixed_triggered:
        plan["fixed_done_by_group"][group_name] = today
    if interval_triggered or dynamic_triggered:
        plan["time_switch_by_group"][group_name] = now
    plan["summary"] = "域名 {} 个，可分配实例 {} 个，踢出 {} 个，备用 {} 个，动作 {} 条".format(
        len(_sorted_domains(domains)),
        len(pool),
        len(plan["evicted_ids"]),
        len(plan["fallback_domain_ids"]),
        len(plan["actions"]),
    )
    return plan


def _threshold_apply_all(plan, accounts, cfg, previously_evicted, now):
    """Group-mode pass: apply exclusions for accounts evicted in any group."""
    # Accounts already queued for a stop by a group pass must not be stopped
    # again here, otherwise one round sends several StopInstance calls.
    stopped_ids = {
        str(action.get("account_id"))
        for action in plan["actions"]
        if action["kind"] == ACTION_STOP and action.get("account_id")
    }
    for account in accounts:
        key = str(account.get("id"))
        if key not in [str(item) for item in plan["evicted_ids"]]:
            continue
        rate = usage_rate(account)
        if rate is None:
            continue
        action = eff_exclusion_now(account, cfg, now)
        if action == "none" or key in stopped_ids:
            continue
        if account.get("status") != "Running":
            continue
        stopped_ids.add(key)
        verb = "节省停机" if action == "stop_charging" else "停机"
        plan["actions"].append(
            _action(
                ACTION_STOP,
                account_id=key,
                reason="exclusion",
                detail="{} 使用率 {:.2f}% ≥ 阈值 {:.0f}%，阈值动作：{}".format(
                    account.get("name"), rate, eff_protection(account, cfg), verb
                ),
                stop_charging=(action == "stop_charging"),
            )
        )


def plan_reconcile(accounts, domains, cfg, now, groups=None, flags=None, force_dynamic=False):
    """Entry point. ``groups=None`` keeps the legacy single-group behaviour."""
    flags = flags or {}
    previously_evicted = {str(item) for item in flags.get("previously_evicted") or []}
    fixed_done_by_group = {
        str(key): set(value) for key, value in (flags.get("fixed_done_by_group") or {}).items()
    }
    switch_by_group = dict(flags.get("switch_by_group") or {})
    legacy_fixed = {str(item) for item in flags.get("fixed_done") or []}
    legacy_switch = flags.get("last_switch_at")

    if groups is None:
        plan = plan_single(
            accounts,
            domains,
            cfg,
            now,
            legacy_fixed,
            legacy_switch,
            False,
            previously_evicted,
            "__legacy__",
            force_dynamic,
        )
        _threshold_apply_all(plan, accounts, cfg, previously_evicted, now)
        return plan

    by_group = {str(group["id"]): group for group in groups}
    ordered_ids = sorted(by_group)
    merged = new_plan()
    merged["group_ids"] = ordered_ids
    shared_stopped = set()

    # Domains and accounts without a group are not part of any pool. They must
    # still get a defined outcome, otherwise their DNS record silently keeps
    # pointing at a stale IP forever.
    orphan_domains = [
        d for d in domains if not str(d.get("group_id") or "").strip()
    ]
    for domain in orphan_domains:
        if not domain.get("enabled"):
            continue
        merged["fallback_domain_ids"].append(domain["id"])
        if not domain.get("fallback_active"):
            merged["actions"].append(
                _action(
                    ACTION_DNS_FALLBACK,
                    domain_id=domain["id"],
                    target_ip=cfg["fallback_address"],
                    reason="ungrouped",
                    detail="{} 未加入分组，切备用地址 {}".format(
                        domain["name"], cfg["fallback_address"]
                    ),
                )
            )
            merged["notifications"].append(
                _notify(
                    "fallback",
                    "未分组域名已切备用",
                    "{} 未加入任何分组，已指向 {}".format(
                        domain["name"], cfg["fallback_address"]
                    ),
                )
            )
    for group_id in ordered_ids:
        group = by_group[group_id]
        gcfg = group_config(group, cfg)
        group_accounts = [a for a in accounts if _account_in_group(a, group_id)]
        group_domains = [d for d in domains if str(d.get("group_id") or "") == group_id]
        if not group_accounts and not group_domains:
            continue
        if group.get("paused"):
            for domain in group_domains:
                if not domain.get("enabled"):
                    continue
                merged["paused_domain_ids"].append(domain["id"])
                if domain.get("current_ip") != "0.0.0.0":
                    merged["actions"].append(
                        _action(
                            ACTION_DNS,
                            domain_id=domain["id"],
                            target_ip="0.0.0.0",
                            reason="group_paused",
                            detail="分组 {} 已暂停，{} 指向 0.0.0.0".format(
                                group["name"], domain["name"]
                            ),
                        )
                    )
            continue
        sub = plan_single(
            group_accounts,
            group_domains,
            gcfg,
            now,
            fixed_done_by_group.get(group_id, set()),
            switch_by_group.get(group_id),
            True,
            previously_evicted,
            group["name"],
            force_dynamic,
            shared_stopped,
        )
        merged["assignments"].update(sub["assignments"])
        merged["actions"].extend(sub["actions"])
        merged["notifications"].extend(sub["notifications"])
        merged["evicted_ids"].extend(sub["evicted_ids"])
        # An account can belong to several groups; keep the list unique so the
        # summary count and per-account handling stay accurate.
        merged["evicted_ids"] = list(dict.fromkeys(merged["evicted_ids"]))
        merged["fallback_domain_ids"].extend(sub["fallback_domain_ids"])
        merged["keepalive_skipped"].extend(sub["keepalive_skipped"])
        merged["fixed_done_by_group"].update(sub["fixed_done_by_group"])
        merged["time_switch_by_group"].update(sub["time_switch_by_group"])
        merged["interval_anchor_by_group"].update(sub["interval_anchor_by_group"])

    _threshold_apply_all(merged, accounts, cfg, previously_evicted, now)
    enabled_count = len([domain for domain in domains if domain.get("enabled")])
    allocatable = len([a for a in accounts if is_allocatable(a, cfg, now)])
    merged["summary"] = "分组 {} 个，域名 {} 个，可分配实例 {} 个，踢出 {} 个，备用 {} 个，动作 {} 条".format(
        len(groups),
        enabled_count,
        allocatable,
        len(merged["evicted_ids"]),
        len(merged["fallback_domain_ids"]),
        len(merged["actions"]),
    )
    return merged


# ---------------------------------------------------------------------------
# execution
# ---------------------------------------------------------------------------


def execution_order(actions):
    """start -> dns/dns_fallback -> stop, so stop is always last."""
    rank = {ACTION_START: 0, ACTION_DNS: 1, ACTION_DNS_FALLBACK: 1, ACTION_DNS_RESTORE: 1, ACTION_STOP: 2}
    return sorted(actions, key=lambda item: rank.get(item["kind"], 1))


def execute_plan(plan, accounts, domains, cloud, dns_ops, notify=None, dry_run=False):
    """Run a plan. Each action failure is recorded; the round continues."""
    by_account = {str(item.get("id")): item for item in accounts}
    by_domain = {item["id"]: item for item in domains}
    report = {"executed": [], "failed": [], "dry_run": bool(dry_run), "summary": plan.get("summary", "")}
    if dry_run:
        report["planned"] = [dict(action) for action in plan.get("actions", [])]
        return report

    started = set()
    stopped = set()
    for action in execution_order(plan.get("actions", [])):
        kind = action["kind"]
        try:
            if kind == ACTION_START:
                account = by_account.get(str(action.get("account_id")))
                if account is None:
                    raise CdtEngineError("账目不存在: {}".format(action.get("account_id")))
                key = str(account.get("id"))
                if key in started:
                    continue
                cloud.start(account)
                started.add(key)
                report["executed"].append(action["detail"] or "开机 {}".format(account.get("name")))
            elif kind == ACTION_STOP:
                account = by_account.get(str(action.get("account_id")))
                if account is None:
                    raise CdtEngineError("账目不存在: {}".format(action.get("account_id")))
                key = str(account.get("id"))
                if key in stopped:
                    continue
                cloud.stop(account, bool(action.get("stop_charging")))
                stopped.add(key)
                report["executed"].append(action["detail"] or "关机 {}".format(account.get("name")))
            elif kind in (ACTION_DNS, ACTION_DNS_FALLBACK, ACTION_DNS_RESTORE):
                domain = by_domain.get(action.get("domain_id"))
                if domain is None:
                    raise CdtEngineError("域名不存在: {}".format(action.get("domain_id")))
                changed, detail = dns_ops.set_record(
                    domain, action.get("target_ip") or "", action.get("reason") or ""
                )
                report["executed"].append(
                    detail or "{} → {}".format(domain.get("name"), action.get("target_ip"))
                )
        except Exception as exc:  # one action never aborts the round
            report["failed"].append(
                {
                    "kind": kind,
                    "detail": action.get("detail", ""),
                    "error": str(exc)[:300],
                }
            )
    if notify is not None:
        for item in plan.get("notifications", []):
            try:
                notify(item["event"], item["title"], item["body"])
            except Exception:
                continue
    return report


def threshold_alarm(account, cfg):
    """Return an alarm body when usage first lands in [80%, threshold)."""
    rate = usage_rate(account)
    if rate is None:
        return None
    threshold = eff_protection(account, cfg)
    if rate < THRESHOLD_ALARM_PCT or rate >= threshold:
        return None
    return "{} 使用率 {:.2f}% 已达到 {:.0f}%，阈值 {:.0f}%（已用 {:.2f} / {:.0f} G），请注意流量余量".format(
        account.get("name"),
        rate,
        THRESHOLD_ALARM_PCT,
        threshold,
        float(account.get("used_gb") or 0.0),
        to_float(account.get("quota_gb"), 0.0),
    )


def apply_assignments_to_config(config, plan, accounts, domains, now=None):
    """Persist assignment results back onto ``config["domains"]``.

    ``current_ip`` is only written when the target instance has a known
    public IP; a pending DNS action therefore leaves the old value until
    the next round reads the real record back.
    """
    account_ip = {str(item.get("id")): str(item.get("public_ip") or "") for item in accounts}
    assignments = plan.get("assignments") or {}
    fallback_ids = set(plan.get("fallback_domain_ids") or [])
    paused_ids = set(plan.get("paused_domain_ids") or [])
    views_by_name = {}
    for view in domains:
        views_by_name.setdefault(view["name"].lower(), []).append(view)
    entries = config.get("domains")
    if not isinstance(entries, list):
        return config
    for entry in entries:
        name = str(entry.get("name") or "").lower()
        views = views_by_name.get(name) or []
        view = views[0] if views else None
        if view is None:
            continue
        domain_id = view["id"]
        target = assignments.get(domain_id)
        if target:
            entry["current_account_id"] = target
            entry["fallback_active"] = False
            ip = account_ip.get(str(target)) or ""
            if ip:
                entry["current_ip"] = ip
        elif domain_id in fallback_ids:
            entry["current_account_id"] = None
            entry["fallback_active"] = True
            entry["current_ip"] = ""
        elif domain_id in paused_ids:
            entry["fallback_active"] = False
    if now is not None:
        config["cdt_last_planned_at"] = now.isoformat(timespec="seconds")
    return config


def _parse_anchor(value):
    """State round-trips datetimes as ISO strings; turn them back into aware
    datetimes so interval arithmetic does not blow up on the second round."""
    if isinstance(value, dt.datetime):
        return value
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip())
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.datetime.now().astimezone().tzinfo)
    return parsed


def state_flags(state):
    """Extract reconciliation flags from persisted daemon state."""
    cdt = state.get("cdt") if isinstance(state, dict) else None
    if not isinstance(cdt, dict):
        return {}
    anchors = {}
    for name, value in (cdt.get("interval_anchor_by_group") or {}).items():
        parsed = _parse_anchor(value)
        if parsed is not None:
            anchors[str(name)] = parsed
    switches = {}
    for name, value in (cdt.get("switch_by_group") or {}).items():
        parsed = _parse_anchor(value)
        if parsed is not None:
            switches[str(name)] = parsed
    fixed = {}
    for name, value in (cdt.get("fixed_done_by_group") or {}).items():
        if isinstance(value, str) and value.strip():
            fixed[str(name)] = value.strip()
    return {
        "fixed_done_by_group": fixed,
        "switch_by_group": switches,
        "interval_anchor_by_group": anchors,
        "previously_evicted": cdt.get("evicted_ids") or [],
    }


def persist_plan_state(state, plan, now):
    """Write anchors/flags back into the daemon state dict."""
    if not isinstance(state, dict):
        return state
    cdt = state.setdefault("cdt", {})
    if not isinstance(cdt, dict):
        cdt = {}
        state["cdt"] = cdt
    key_map = {
        "fixed_done_by_group": "fixed_done_by_group",
        "time_switch_by_group": "switch_by_group",
        "interval_anchor_by_group": "interval_anchor_by_group",
    }
    for plan_key, state_key in key_map.items():
        merged = dict(cdt.get(state_key) or {})
        for name, value in (plan.get(plan_key) or {}).items():
            merged[str(name)] = (
                value.isoformat(timespec="seconds") if isinstance(value, dt.datetime) else value
            )
        cdt[state_key] = merged
    cdt["evicted_ids"] = list(plan.get("evicted_ids") or [])
    cdt["last_planned_at"] = now.isoformat(timespec="seconds")
    cdt["last_summary"] = plan.get("summary", "")
    return state
