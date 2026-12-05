#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Management operations exposed by the authenticated web panel."""

import copy
import base64
import functools
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import urllib.parse

import telegram_proxy
import backup_manager
import s3_backup


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
DATA_DIR = Path(
    os.environ.get("ALIYUN_GUARD_CONFIG", APP_DIR / "config.json")
).parent
UPDATE_LOG_NAME = "web-update.log"
UPDATE_STATE_NAME = "web-update-state.json"
UPDATE_EXIT_MARKER = "__AG_UPDATE_EXIT_CODE="
MAX_SUBSCRIPTION_FAILURE_DETAILS = 20

CONNECTION_LABELS = {
    "direct": "直连",
    "socks5": "SOCKS5 代理",
    "http": "HTTP/HTTPS 代理",
    "node": "节点链接",
    "api_proxy": "Telegram API 反向代理",
}

BILLING_PRESETS = {
    "china": {
        "enabled": True,
        "site": "china",
        "endpoint": "business.aliyuncs.com",
        "region": "cn-hangzhou",
        "currency_code": "CNY",
        "currency_symbol": "¥",
    },
    "international": {
        "enabled": True,
        "site": "international",
        "endpoint": "business.ap-southeast-1.aliyuncs.com",
        "region": "ap-southeast-1",
        "currency_code": "USD",
        "currency_symbol": "$",
    },
}


class ManagementError(RuntimeError):
    def __init__(self, message, status=400, details=None):
        super().__init__(message)
        self.status = status
        self.details = details


def _config_transaction(function):
    @functools.wraps(function)
    def wrapped(guard, *args, **kwargs):
        with guard.config_lock():
            return function(guard, *args, **kwargs)

    return wrapped


def _copy(value):
    return copy.deepcopy(value)


def _required_text(data, name, current="", label=None):
    value = data.get(name, current)
    value = str(value or "").strip()
    if not value:
        raise ManagementError("{}不能为空".format(label or name))
    return value


def _optional_secret(data, name, current="", label=None):
    value = str(data.get(name, "") or "").strip()
    if value:
        return value
    current = str(current or "").strip()
    if not current:
        raise ManagementError("{}不能为空".format(label or name))
    return current


def _boolean(data, name, current=False):
    value = data.get(name, current)
    if not isinstance(value, bool):
        raise ManagementError("{}必须是布尔值".format(name))
    return value


def _integer(data, name, current, minimum, maximum):
    try:
        value = int(data.get(name, current))
    except (TypeError, ValueError):
        raise ManagementError("{}必须是整数".format(name))
    if value < minimum or value > maximum:
        raise ManagementError(
            "{}必须在 {} 到 {} 之间".format(name, minimum, maximum)
        )
    return value


def _number(data, name, current, minimum):
    try:
        value = float(data.get(name, current))
    except (TypeError, ValueError):
        raise ManagementError("{}必须是数字".format(name))
    if value < minimum:
        raise ManagementError("{}不能小于 {}".format(name, minimum))
    return value


def _save_config(guard, config):
    try:
        # users was just edited here: mirror it into accounts so the
        # scheduling panel shows the same instances and thresholds.
        guard.sync_account_views(config, source="users")
        guard.validate_config(config)
        config["telegram"]["node_urls"] = guard.telegram_node_urls(
            config.get("telegram", {})
        )
        guard.atomic_write_json(guard.CONFIG_FILE, config, mode=0o600)
    except ManagementError:
        raise
    except Exception as exc:
        raise ManagementError(guard.compact_error(exc))


def _node_description(node_url):
    try:
        return telegram_proxy.describe_node_link(node_url)
    except telegram_proxy.ProxyError:
        return "无效节点"


def _billing_payload(guard, user):
    billing = guard.get_billing_config(user)
    return {
        "enabled": bool(billing.get("enabled", True)),
        "site": str(billing.get("site", "china")),
        "endpoint": str(billing.get("endpoint", "")),
        "region": str(billing.get("region", "")),
        "currency_code": str(billing.get("currency_code", "")),
        "currency_symbol": str(billing.get("currency_symbol", "")),
    }


def _instance_payload(guard, user, index, config=None):
    schedule = guard.get_schedule_config(user)
    if config is None:
        config = guard.load_config()
    return {
        "index": index,
        "name": str(user.get("name", "")),
        "access_key_configured": bool(str(user.get("ak", "")).strip()),
        "secret_key_configured": bool(str(user.get("sk", "")).strip()),
        "region": str(user.get("region", "")),
        "instance_id": str(user.get("instance_id", "")),
        "traffic_limit_gb": float(user.get("traffic_limit_gb", 0) or 0),
        "actions_enabled": bool(user.get("actions_enabled", True)),
        "instance_log_enabled": bool(user.get("instance_log_enabled", False)),
        "paused": bool(user.get("paused", False)),
        "stop_mode": guard.get_stop_mode(user, config),
        "stop_mode_inherited": not str(user.get("stop_mode", "") or "").strip(),
        "billing": _billing_payload(guard, user),
        "schedule": {
            "enabled": schedule["enabled"],
            "start_time": schedule["start_time"],
            "stop_time": schedule["stop_time"],
        },
    }


def telegram_payload(guard, telegram):
    nodes = guard.telegram_node_urls(telegram)
    active = str(telegram.get("node_url", "") or "").strip()
    mode = str(telegram.get("connection_mode", "direct") or "direct")
    explicit_admins = guard.normalize_telegram_control_admin_ids(
        telegram.get("control_admin_ids", [])
    )
    effective_admins = guard.telegram_control_admin_ids(telegram)
    return {
        "bot_token_configured": bool(str(telegram.get("bot_token", "")).strip()),
        "chat_id": str(telegram.get("chat_id", "")),
        "timeout_seconds": int(telegram.get("timeout_seconds", 12)),
        "retries": int(telegram.get("retries", 3)),
        "control_enabled": bool(telegram.get("control_enabled", True)),
        "control_admin_ids": explicit_admins,
        "control_effective_admin_ids": effective_admins,
        "control_uses_chat_id": bool(effective_admins and not explicit_admins),
        "connection_mode": mode,
        "connection_label": CONNECTION_LABELS.get(mode, "未知"),
        "connection_description": guard.telegram_connection_description(telegram),
        "proxy_configured": bool(str(telegram.get("proxy_url", "")).strip()),
        "api_base_configured": bool(str(telegram.get("api_base_url", "")).strip()),
        "subscription_configured": bool(
            str(telegram.get("subscription_url", "") or "").strip()
        ),
        "subscription_last_refresh_epoch": float(
            telegram.get("subscription_last_refresh_epoch", 0) or 0
        ),
        "subscription_refresh_seconds": guard.SUBSCRIPTION_REFRESH_SECONDS,
        "nodes": [
            {
                "index": index,
                "description": _node_description(node_url),
                "active": mode == "node" and node_url == active,
            }
            for index, node_url in enumerate(nodes)
        ],
    }


def management_payload(guard, backend="unknown"):
    config = guard.load_config()
    raw_web = config.get("web_panel", {})
    web = raw_web if isinstance(raw_web, dict) else {}
    return {
        "instances": [
            _instance_payload(guard, user, index, config)
            for index, user in enumerate(config.get("users", []))
        ],
        "telegram": telegram_payload(guard, config.get("telegram", {})),
        "settings": {
            "interval_seconds": int(config.get("interval_seconds", 300)),
            "billing_cache_seconds": int(config.get("billing_cache_seconds", 3600)),
            "notification_mode": str(config.get("notification_mode", "always")),
            "force_ipv4": bool(config.get("force_ipv4", True)),
            "notify_on_daemon_start": bool(config.get("notify_on_daemon_start", False)),
            "start_wait_seconds": int(config.get("start_wait_seconds", 90)),
            "stop_wait_seconds": int(config.get("stop_wait_seconds", 45)),
            "start_poll_seconds": int(config.get("start_poll_seconds", 5)),
            "stop_mode": str(
                config.get(
                    "stop_mode",
                    guard.DEFAULT_STOP_MODE,
                )
            ),
            "watchdog": {
                "enabled": bool(config.get("watchdog", {}).get("enabled", True)),
                "timeout_seconds": int(
                    config.get("watchdog", {}).get("timeout_seconds", 600)
                ),
                "failure_threshold": int(
                    config.get("watchdog", {}).get("failure_threshold", 2)
                ),
            },
        },
        "web": {
            "enabled": bool(web.get("enabled", False)),
            "host": str(web.get("host", "127.0.0.1")),
            "port": int(web.get("port", 8765)),
            "username": str(web.get("username", "admin")),
            "password_configured": bool(str(web.get("password_hash", "")).strip()),
        },
        "backend": backend,
        "s3_backup": s3_backup_payload(config.get("s3_backup", {})),
        "rollback_snapshots": [
            {
                "name": path.name,
                "size": path.stat().st_size,
                "modified_at": int(path.stat().st_mtime),
            }
            for path in backup_manager.list_program_snapshots(app_dir=APP_DIR)
        ],
    }


def s3_backup_payload(value):
    config = s3_backup.normalized_config(value)
    status = s3_backup.read_status(DATA_DIR)
    return {
        "enabled": bool(config.get("enabled", False)),
        "bucket": config["bucket"],
        "region": config["region"],
        "endpoint_url": config["endpoint_url"],
        "prefix": config["prefix"],
        "addressing_style": config["addressing_style"],
        "access_key_configured": bool(config["access_key_id"]),
        "uses_iam_role": not bool(config["access_key_id"]),
        "session_token_configured": bool(config["session_token"]),
        "backup_password_configured": bool(config["backup_password"]),
        "schedule": config["schedule"],
        "time": config["time"],
        "weekday": int(config["weekday"]),
        "retention": int(config["retention"]),
        "include_state": bool(config["include_state"]),
        "include_logs": bool(config["include_logs"]),
        "notification_mode": config["notification_mode"],
        "server_side_encryption": config["server_side_encryption"],
        "kms_key_configured": bool(config["kms_key_id"]),
        "status": {
            "last_attempt_at": status.get("last_attempt_at"),
            "last_success_at": status.get("last_success_at"),
            "last_key": status.get("last_key"),
            "last_error": status.get("last_error"),
        },
    }


def _s3_candidate(guard, data, save=False):
    if not isinstance(data, dict):
        raise ManagementError("S3 配置必须是对象")
    config = guard.load_config()
    current = s3_backup.normalized_config(config.get("s3_backup", {}))
    candidate = dict(current)
    for field in (
        "bucket",
        "region",
        "endpoint_url",
        "prefix",
        "schedule",
        "time",
        "notification_mode",
        "server_side_encryption",
        "addressing_style",
    ):
        if field in data:
            candidate[field] = str(data.get(field, "") or "").strip()
    for field in ("enabled", "include_state", "include_logs"):
        if field in data:
            candidate[field] = _boolean(data, field, candidate[field])
    candidate["weekday"] = _integer(
        data, "weekday", candidate["weekday"], 0, 6
    )
    candidate["retention"] = _integer(
        data, "retention", candidate["retention"], 1, 365
    )
    use_iam_role = _boolean(
        data, "use_iam_role", not bool(current["access_key_id"])
    )
    if use_iam_role:
        candidate["access_key_id"] = ""
        candidate["secret_access_key"] = ""
        candidate["session_token"] = ""
    else:
        for field in ("access_key_id", "secret_access_key", "session_token"):
            entered = str(data.get(field, "") or "").strip()
            if entered:
                candidate[field] = entered
        if _boolean(data, "clear_session_token", False):
            candidate["session_token"] = ""
        if (
            (candidate["enabled"] or not save)
            and (not candidate["access_key_id"] or not candidate["secret_access_key"])
        ):
            raise ManagementError("未使用 IAM Role 时必须填写 S3 Access Key 和 Secret")
    entered_password = str(data.get("backup_password", "") or "").strip()
    if entered_password:
        candidate["backup_password"] = entered_password
    entered_kms = str(data.get("kms_key_id", "") or "").strip()
    if entered_kms:
        candidate["kms_key_id"] = entered_kms
    elif candidate.get("server_side_encryption") != "aws:kms":
        candidate["kms_key_id"] = ""
    try:
        candidate = s3_backup.validate_config(
            candidate, require_ready=bool(candidate.get("enabled")) or not save
        )
    except s3_backup.S3BackupError as exc:
        raise ManagementError(str(exc))
    if save:
        config["s3_backup"] = candidate
        _save_config(guard, config)
    return candidate


@_config_transaction
def save_s3_backup_settings(guard, data):
    candidate = _s3_candidate(guard, data, save=True)
    return s3_backup_payload(candidate)


def test_s3_backup_settings(guard, data):
    candidate = _s3_candidate(guard, data, save=False)
    try:
        return s3_backup.test_connection(candidate)
    except s3_backup.S3BackupError as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(
                    candidate["access_key_id"],
                    candidate["secret_access_key"],
                    candidate["session_token"],
                    candidate["backup_password"],
                ),
            ),
            502,
        )


def run_s3_backup_now(guard):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    try:
        return s3_backup.create_and_upload(
            backup, DATA_DIR
        )
    except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(
                    backup["access_key_id"],
                    backup["secret_access_key"],
                    backup["session_token"],
                    backup["backup_password"],
                ),
            ),
            502,
        )


def list_s3_backups(guard):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    try:
        return s3_backup.list_backups(backup, limit=100)
    except s3_backup.S3BackupError as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(backup["access_key_id"], backup["secret_access_key"], backup["session_token"]),
            ),
            502,
        )


def preview_s3_backup(guard, key):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    path = None
    try:
        path = s3_backup.download_backup(backup, key, DATA_DIR)
        return backup_manager.preview_restore(
            path, backup["backup_password"], DATA_DIR
        )
    except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(backup["access_key_id"], backup["secret_access_key"], backup["session_token"], backup["backup_password"]),
            ),
            502,
        )
    finally:
        if path is not None:
            path.unlink(missing_ok=True)


@_config_transaction
def restore_s3_backup(guard, key, include_logs=True):
    config = guard.load_config()
    backup = s3_backup.normalized_config(config.get("s3_backup", {}))
    path = None
    try:
        path = s3_backup.download_backup(backup, key, DATA_DIR)
        return backup_manager.restore_backup(
            path,
            backup["backup_password"],
            DATA_DIR,
            include_logs=bool(include_logs),
        )
    except (s3_backup.S3BackupError, backup_manager.BackupError) as exc:
        raise ManagementError(
            guard.compact_error(
                exc,
                secrets=(backup["access_key_id"], backup["secret_access_key"], backup["session_token"], backup["backup_password"]),
            ),
            502,
        )
    finally:
        if path is not None:
            path.unlink(missing_ok=True)


def _decode_backup(data):
    encoded = str(data.get("backup_base64", "") or "").strip()
    if not encoded:
        raise ManagementError("请选择备份文件")
    try:
        content = base64.b64decode(encoded.encode("ascii"), validate=True)
    except Exception as exc:
        raise ManagementError("备份文件编码无效") from exc
    if len(content) > backup_manager.MAX_BACKUP_FILE_BYTES:
        raise ManagementError("备份文件过大", 413)
    return content


def _backup_tempfile(content):
    directory = DATA_DIR / "backups"
    directory.mkdir(parents=True, exist_ok=True)
    temporary = directory / ".web-upload-{}-{}.agbackup".format(
        os.getpid(), int(time.time() * 1000)
    )
    temporary.write_bytes(content)
    os.chmod(str(temporary), 0o600)
    return temporary


def create_encrypted_backup(data):
    password = str(data.get("password", "") or "")
    include_state = _boolean(data, "include_state", True)
    include_logs = _boolean(data, "include_logs", True)
    try:
        path = backup_manager.create_backup(
            password,
            app_dir=DATA_DIR,
            include_state=include_state,
            include_logs=include_logs,
        )
        content = path.read_bytes()
        return {
            "filename": path.name,
            "backup_base64": base64.b64encode(content).decode("ascii"),
            "size": len(content),
        }
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc))


def preview_encrypted_backup(data):
    content = _decode_backup(data)
    temporary = _backup_tempfile(content)
    try:
        return backup_manager.preview_restore(
            temporary, str(data.get("password", "") or ""), app_dir=DATA_DIR
        )
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc))
    finally:
        temporary.unlink(missing_ok=True)


def restore_encrypted_backup(data):
    content = _decode_backup(data)
    include_logs = _boolean(data, "include_logs", True)
    temporary = _backup_tempfile(content)
    try:
        return backup_manager.restore_backup(
            temporary,
            str(data.get("password", "") or ""),
            app_dir=DATA_DIR,
            include_logs=include_logs,
        )
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc))
    finally:
        temporary.unlink(missing_ok=True)


def rollback_program(snapshot_name=None):
    snapshot = None
    if snapshot_name:
        name = Path(str(snapshot_name)).name
        if name != str(snapshot_name) or not name.startswith("program-"):
            raise ManagementError("程序快照名称无效")
        snapshot = APP_DIR / "backups" / name
    try:
        return backup_manager.restore_program_snapshot(snapshot, app_dir=APP_DIR)
    except backup_manager.BackupError as exc:
        raise ManagementError(str(exc), 409)


def discover_instances(guard, data):
    if not isinstance(data, dict):
        raise ManagementError("实例发现参数无效")
    ak = _required_text(data, "ak", label="AccessKey ID")
    sk = _required_text(data, "sk", label="AccessKey Secret")
    regions = data.get("regions", [])
    if isinstance(regions, str):
        regions = [item.strip() for item in regions.replace(";", ",").split(",") if item.strip()]
    if not isinstance(regions, list):
        raise ManagementError("Region 列表格式无效")
    if not regions:
        try:
            regions = guard.discover_ecs_regions(ak, sk)
        except Exception as exc:
            raise ManagementError(
                "自动获取 Region 失败: {}".format(
                    guard.compact_error(exc, secrets=(ak, sk))
                ),
                502,
            )
    try:
        result = guard.discover_ecs_instances(
            ak,
            sk,
            regions,
            tag_key=str(data.get("tag_key", "") or "").strip(),
            tag_value=str(data.get("tag_value", "") or "").strip(),
        )
    except Exception as exc:
        raise ManagementError(
            guard.compact_error(exc, secrets=(ak, sk)), 502
        )
    existing = {
        (str(item.get("ak", "")), str(item.get("region", "")), str(item.get("instance_id", "")))
        for item in guard.load_config().get("users", [])
    }
    for item in result.get("instances", []):
        item["already_configured"] = (ak, item["region"], item["instance_id"]) in existing
    return result


@_config_transaction
def import_discovered_instances(guard, data):
    ak = _required_text(data, "ak", label="AccessKey ID")
    sk = _required_text(data, "sk", label="AccessKey Secret")
    selected = data.get("instances", [])
    if not isinstance(selected, list) or not selected:
        raise ManagementError("请选择至少一个实例")
    if len(selected) > 100:
        raise ManagementError("一次最多导入 100 个实例")
    limit = _number(data, "traffic_limit_gb", 180, 0.01)
    actions_enabled = _boolean(data, "actions_enabled", True)
    billing_site = str(data.get("billing_site", "china") or "china")
    billing = _copy(BILLING_PRESETS.get(billing_site, BILLING_PRESETS["china"]))
    config = guard.load_config()
    users = config.setdefault("users", [])
    identities = {
        (str(item.get("ak", "")), str(item.get("region", "")), str(item.get("instance_id", "")))
        for item in users
    }
    imported = []
    skipped = []
    for raw in selected:
        if not isinstance(raw, dict):
            continue
        region = str(raw.get("region", "") or "").strip()
        instance_id = str(raw.get("instance_id", "") or "").strip()
        identity = (ak, region, instance_id)
        if not region or not instance_id or identity in identities:
            skipped.append(instance_id or "无效实例")
            continue
        user = {
            "name": str(raw.get("name", "") or instance_id).strip()[:80],
            "ak": ak,
            "sk": sk,
            "region": region,
            "instance_id": instance_id,
            "traffic_limit_gb": limit,
            "actions_enabled": actions_enabled,
            "instance_log_enabled": False,
            "paused": False,
            "billing": _copy(billing),
            "schedule": _copy(guard.DEFAULT_SCHEDULE),
        }
        users.append(user)
        identities.add(identity)
        imported.append(instance_id)
    if not imported:
        raise ManagementError("所选实例均已存在或数据无效", 409)
    _save_config(guard, config)
    return {"imported": imported, "skipped": skipped, "count": len(imported)}


def _normalize_billing(guard, raw, existing):
    raw = raw if isinstance(raw, dict) else {}
    current = guard.get_billing_config(existing)
    enabled = _boolean(raw, "enabled", bool(current.get("enabled", True)))
    site = str(raw.get("site", current.get("site", "china")) or "china")
    if not enabled:
        result = _copy(current)
        result["enabled"] = False
        return result
    if site in BILLING_PRESETS:
        return _copy(BILLING_PRESETS[site])
    if site != "custom":
        raise ManagementError("账单站点无效")
    return {
        "enabled": True,
        "site": "custom",
        "endpoint": _required_text(raw, "endpoint", current.get("endpoint"), "BSS Endpoint"),
        "region": _required_text(raw, "region", current.get("region"), "BSS 签名 Region"),
        "currency_code": _required_text(
            raw, "currency_code", current.get("currency_code"), "币种代码"
        ).upper(),
        "currency_symbol": _required_text(
            raw, "currency_symbol", current.get("currency_symbol"), "币种符号"
        ),
    }


def _normalize_schedule(guard, raw, existing):
    raw = raw if isinstance(raw, dict) else {}
    current = guard.get_schedule_config(existing)
    enabled = _boolean(raw, "enabled", current["enabled"])
    try:
        start_time = guard.normalize_schedule_time(
            raw.get("start_time", current["start_time"]), "开机时间"
        )
        stop_time = guard.normalize_schedule_time(
            raw.get("stop_time", current["stop_time"]), "关机时间"
        )
    except Exception as exc:
        raise ManagementError(str(exc))
    if enabled and start_time == stop_time:
        raise ManagementError("开机时间和关机时间不能相同")
    return {
        "enabled": enabled,
        "start_time": start_time,
        "stop_time": stop_time,
    }


def build_instance_candidate(guard, data, existing=None):
    if not isinstance(data, dict):
        raise ManagementError("实例配置格式无效")
    existing = _copy(existing or {})
    candidate = _copy(existing)
    candidate["name"] = _required_text(data, "name", existing.get("name"), "备注名称")
    candidate["ak"] = _optional_secret(
        data, "ak", existing.get("ak"), "AccessKey ID"
    )
    candidate["sk"] = _optional_secret(
        data, "sk", existing.get("sk"), "AccessKey Secret"
    )
    candidate["region"] = _required_text(
        data, "region", existing.get("region"), "Region ID"
    )
    candidate["instance_id"] = _required_text(
        data, "instance_id", existing.get("instance_id"), "实例 ID"
    )
    candidate["traffic_limit_gb"] = _number(
        data, "traffic_limit_gb", existing.get("traffic_limit_gb", 180), 0.01
    )
    candidate["actions_enabled"] = _boolean(
        data, "actions_enabled", bool(existing.get("actions_enabled", True))
    )
    candidate["instance_log_enabled"] = _boolean(
        data,
        "instance_log_enabled",
        bool(existing.get("instance_log_enabled", False)),
    )
    candidate["paused"] = bool(existing.get("paused", False))
    if "stop_mode" in data:
        raw_stop_mode = str(data.get("stop_mode", "") or "").strip()
        if raw_stop_mode:
            candidate["stop_mode"] = guard.normalize_stop_mode(raw_stop_mode)
        else:
            candidate.pop("stop_mode", None)
    elif "stop_mode" in existing:
        candidate["stop_mode"] = guard.normalize_stop_mode(
            existing.get("stop_mode")
        )
    candidate["billing"] = _normalize_billing(
        guard, data.get("billing"), existing
    )
    # 站点同时写顶层 site，让调度面板读到同一个值；billing.site 只作为
    # 兼容旧配置的账单预设别名保留。
    candidate["site"] = guard.normalize_site(
        guard.site_from_billing(candidate["billing"])
        or guard.site_key(existing.get("site") if isinstance(existing, dict) else None)
    )
    candidate["schedule"] = _normalize_schedule(
        guard, data.get("schedule"), existing
    )
    for legacy in ("bill_endpoint", "currency", "billing_enabled"):
        candidate.pop(legacy, None)
    return candidate


def _validate_candidate_config(guard, config):
    try:
        guard.validate_config(config)
    except Exception as exc:
        raise ManagementError(guard.compact_error(exc))


@_config_transaction
def save_instance(guard, data, index=None):
    config = guard.load_config()
    users = config.setdefault("users", [])
    if index is None:
        existing = None
    elif index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    else:
        existing = users[index]
    candidate = build_instance_candidate(guard, data, existing)
    candidate_config = _copy(config)
    if index is None:
        candidate_config["users"].append(candidate)
        candidate_index = len(candidate_config["users"]) - 1
    else:
        candidate_config["users"][index] = candidate
        candidate_index = index
    _validate_candidate_config(guard, candidate_config)
    try:
        result = guard.validate_user_connection(
            candidate, bool(config.get("force_ipv4", True))
        )
    except Exception as exc:
        raise ManagementError(
            "实例校验失败: {}".format(
                guard.compact_error(exc, secrets=(candidate.get("ak"), candidate.get("sk")))
            ),
            502,
        )
    force_save = data.get("force_save", False)
    if not isinstance(force_save, bool):
        raise ManagementError("force_save 必须是布尔值")
    if not result.get("ok") and not force_save:
        raise ManagementError("实例校验未通过，配置尚未保存", 422, result)
    _save_config(guard, candidate_config)
    return {
        "saved": True,
        "index": candidate_index,
        "validation": result,
        "instance": _instance_payload(guard, candidate, candidate_index),
    }


def validate_instance(guard, index):
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    user = users[index]
    try:
        return guard.validate_user_connection(
            user, bool(config.get("force_ipv4", True))
        )
    except Exception as exc:
        raise ManagementError(
            guard.compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            502,
        )


@_config_transaction
def update_instance_logging(guard, index, enabled):
    if not isinstance(enabled, bool):
        raise ManagementError("enabled 必须是布尔值")
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    users[index]["instance_log_enabled"] = enabled
    _save_config(guard, config)
    return {
        "enabled": enabled,
        "instance": _instance_payload(guard, users[index], index),
    }


@_config_transaction
def delete_instance(guard, index, instance_id):
    config = guard.load_config()
    users = config.get("users", [])
    if index < 0 or index >= len(users):
        raise ManagementError("实例不存在", 404)
    current_id = str(users[index].get("instance_id", ""))
    if str(instance_id or "") != current_id:
        raise ManagementError("删除确认信息不匹配", 409)
    deleted = users.pop(index)
    _save_config(guard, config)
    return {"name": deleted.get("name"), "instance_id": current_id}


@_config_transaction
def update_global_settings(guard, data):
    config = guard.load_config()
    mode = str(data.get("notification_mode", config.get("notification_mode", "always")))
    if mode not in ("always", "events", "errors"):
        raise ManagementError("通知模式无效")
    config["interval_seconds"] = _integer(
        data, "interval_seconds", config.get("interval_seconds", 300), 60, 86400
    )
    config["billing_cache_seconds"] = _integer(
        data,
        "billing_cache_seconds",
        config.get("billing_cache_seconds", 3600),
        300,
        86400,
    )
    config["notification_mode"] = mode
    config["force_ipv4"] = _boolean(
        data, "force_ipv4", bool(config.get("force_ipv4", True))
    )
    config["notify_on_daemon_start"] = _boolean(
        data,
        "notify_on_daemon_start",
        bool(config.get("notify_on_daemon_start", False)),
    )
    config["start_wait_seconds"] = _integer(
        data, "start_wait_seconds", config.get("start_wait_seconds", 90), 0, 600
    )
    config["stop_wait_seconds"] = _integer(
        data, "stop_wait_seconds", config.get("stop_wait_seconds", 45), 0, 600
    )
    config["start_poll_seconds"] = _integer(
        data, "start_poll_seconds", config.get("start_poll_seconds", 5), 1, 60
    )
    if "stop_mode" in data:
        config["stop_mode"] = guard.normalize_stop_mode(data.get("stop_mode"))
    watchdog_data = data.get("watchdog", {})
    if not isinstance(watchdog_data, dict):
        raise ManagementError("watchdog 必须是对象")
    current_watchdog = config.get("watchdog", {})
    if not isinstance(current_watchdog, dict):
        current_watchdog = {}
    config["watchdog"] = {
        "enabled": _boolean(
            watchdog_data,
            "enabled",
            bool(current_watchdog.get("enabled", True)),
        ),
        "timeout_seconds": _integer(
            watchdog_data,
            "timeout_seconds",
            current_watchdog.get("timeout_seconds", 600),
            120,
            86400,
        ),
        "failure_threshold": _integer(
            watchdog_data,
            "failure_threshold",
            current_watchdog.get("failure_threshold", 2),
            1,
            10,
        ),
    }
    _save_config(guard, config)
    return management_payload(guard)["settings"]


def refresh_billing(guard):
    try:
        with guard.cycle_lock() as locked:
            if not locked:
                raise ManagementError("检测任务正在运行，请稍后刷新账单", 409)
            result = guard.refresh_billing_cache()
    except ManagementError:
        raise
    except Exception as exc:
        raise ManagementError(guard.compact_error(exc), 502)
    if not result.get("ok"):
        raise ManagementError(
            "账单刷新完成，但有 {} 个实例失败".format(result.get("failed", 0)),
            502,
            result,
        )
    return result


@_config_transaction
def update_web_settings(guard, data):
    import web_panel

    config = guard.load_config()
    current = web_panel.get_web_config(config)
    enabled = _boolean(data, "enabled", current["enabled"])
    host = str(data.get("host", current["host"]) or "").strip()
    if host not in ("127.0.0.1", "0.0.0.0"):
        raise ManagementError("网页监听地址无效")
    container = os.environ.get("ALIYUN_GUARD_CONTAINER") == "1"
    container_port = int(
        os.environ.get("ALIYUN_GUARD_CONTAINER_WEB_PORT", "8765")
    )
    requested_port = _integer(data, "port", current["port"], 1024, 65535)
    if container and (host != "0.0.0.0" or requested_port != container_port):
        raise ManagementError(
            "Docker 内网页固定监听 0.0.0.0:{}；外部端口请修改 Compose 映射".format(
                container_port
            ),
            409,
        )
    if (
        host == "0.0.0.0"
        and current["host"] != "0.0.0.0"
        and data.get("confirm_public") is not True
    ):
        raise ManagementError("监听所有网卡需要确认 HTTP 明文传输风险", 409)
    candidate = dict(current)
    candidate.update(
        {
            "enabled": enabled,
            "host": host,
            "port": requested_port,
            "username": _required_text(
                data, "username", current["username"], "网页登录用户名"
            ),
            "cookie_secure": False,
        }
    )
    password = str(data.get("password", "") or "")
    confirmation = str(data.get("password_confirm", "") or "")
    if password or confirmation:
        if password != confirmation:
            raise ManagementError("两次输入的网页登录密码不一致")
        try:
            candidate["password_hash"] = web_panel.hash_password(password)
        except ValueError as exc:
            raise ManagementError(str(exc))
    if enabled and not str(candidate.get("password_hash", "")).strip():
        raise ManagementError("启用网页面板前必须设置登录密码")
    config["web_panel"] = candidate
    _save_config(guard, config)
    persisted = web_panel.get_web_config(guard.load_config())
    if (
        persisted.get("password_hash") != candidate.get("password_hash")
        or (
            password
            and not web_panel.verify_password(
                password, persisted.get("password_hash", "")
            )
        )
    ):
        raise ManagementError("网页密码未能持久保存，请检查配置文件所在磁盘", 500)
    return {
        "enabled": candidate["enabled"],
        "host": candidate["host"],
        "port": candidate["port"],
        "username": candidate["username"],
        "password_configured": bool(candidate.get("password_hash")),
        "restart_required": any(
            candidate.get(field) != current.get(field)
            for field in ("enabled", "host", "port", "username", "password_hash")
        ),
    }


@_config_transaction
def update_telegram_identity(guard, data):
    config = guard.load_config()
    telegram = config.setdefault("telegram", {})
    token = str(data.get("bot_token", "") or "").strip()
    if token:
        telegram["bot_token"] = token
    if not str(telegram.get("bot_token", "")).strip():
        raise ManagementError("Telegram Bot Token 不能为空")
    telegram["chat_id"] = _required_text(
        data, "chat_id", telegram.get("chat_id"), "Telegram Chat ID"
    )
    telegram["timeout_seconds"] = _integer(
        data, "timeout_seconds", telegram.get("timeout_seconds", 12), 3, 60
    )
    telegram["retries"] = _integer(
        data, "retries", telegram.get("retries", 3), 1, 5
    )
    telegram["control_enabled"] = _boolean(
        data,
        "control_enabled",
        bool(telegram.get("control_enabled", True)),
    )
    if "control_admin_ids" in data:
        try:
            telegram["control_admin_ids"] = guard.normalize_telegram_control_admin_ids(
                data.get("control_admin_ids")
            )
        except Exception as exc:
            raise ManagementError(str(exc))
    _save_config(guard, config)
    return telegram_payload(guard, telegram)


def _telegram_test(
    guard, telegram, force_ipv4=True, install_core=True, latency_attempts=3
):
    try:
        guard.validate_telegram_config(telegram)
        if telegram.get("connection_mode") == "node" and not telegram_proxy.find_sing_box():
            if not install_core:
                raise ManagementError("节点模式需要先安装 sing-box", 409)
            telegram_proxy.install_sing_box()
        if force_ipv4:
            guard.enable_ipv4_only()
        details = {}
        username = guard.test_telegram(
            telegram,
            latency_attempts=max(1, min(5, int(latency_attempts))),
            result_details=details,
        )
        return {
            "username": username,
            "latency_ms": round(float(details.get("latency_ms", 0)), 1),
            "latency_attempts": int(details.get("latency_attempts", 3)),
            "connection": guard.telegram_connection_description(telegram),
        }
    except ManagementError:
        raise
    except Exception as exc:
        raise ManagementError(
            "Telegram 测试失败: {}".format(
                guard.compact_error(exc, secrets=guard.telegram_secrets(telegram))
            ),
            502,
        )


def test_current_telegram(guard):
    config = guard.load_config()
    return _telegram_test(
        guard,
        config.get("telegram", {}),
        bool(config.get("force_ipv4", True)),
    )


def _connection_candidate(guard, data, config):
    telegram = _copy(config.get("telegram", {}))
    mode = str(data.get("connection_mode", "") or "").strip()
    if mode not in CONNECTION_LABELS:
        raise ManagementError("Telegram 连接方式无效")
    telegram["connection_mode"] = mode
    if mode in ("socks5", "http"):
        proxy_url = str(data.get("proxy_url", "") or "").strip()
        if proxy_url:
            telegram["proxy_url"] = proxy_url
    elif mode == "api_proxy":
        api_base_url = str(data.get("api_base_url", "") or "").strip()
        if api_base_url:
            telegram["api_base_url"] = api_base_url.rstrip("/")
    elif mode == "node":
        try:
            index = int(data.get("node_index"))
        except (TypeError, ValueError):
            raise ManagementError("请选择节点")
        nodes = guard.telegram_node_urls(telegram)
        if index < 0 or index >= len(nodes):
            raise ManagementError("节点不存在", 404)
        telegram["node_url"] = nodes[index]
    telegram["node_urls"] = guard.telegram_node_urls(telegram)
    return telegram


@_config_transaction
def configure_telegram_connection(guard, data):
    config = guard.load_config()
    candidate = _connection_candidate(guard, data, config)
    result = _telegram_test(
        guard,
        candidate,
        bool(config.get("force_ipv4", True)),
        bool(data.get("install_core", True)),
    )
    save = data.get("save", True)
    if not isinstance(save, bool):
        raise ManagementError("save 必须是布尔值")
    if save:
        config["telegram"] = candidate
        _save_config(guard, config)
    result["saved"] = save
    result["telegram"] = telegram_payload(guard, candidate)
    return result


@_config_transaction
def add_telegram_node(guard, data):
    node_url = str(data.get("node_url", "") or "").strip()
    if not node_url:
        raise ManagementError("节点或订阅链接不能为空")
    try:
        scheme = urllib.parse.urlsplit(node_url).scheme.lower()
    except ValueError:
        raise ManagementError("节点或订阅链接格式无效")
    if scheme in ("http", "https"):
        return _add_telegram_subscription(guard, data, node_url)
    try:
        description = telegram_proxy.describe_node_link(node_url)
    except telegram_proxy.ProxyError as exc:
        raise ManagementError("节点链接无效: {}".format(exc))
    config = guard.load_config()
    current = config.setdefault("telegram", {})
    nodes = guard.telegram_node_urls(current)
    if node_url in nodes:
        raise ManagementError("该节点已经保存", 409)
    candidate = _copy(current)
    candidate["node_url"] = node_url
    candidate["node_urls"] = nodes + [node_url]
    candidate["connection_mode"] = "node"
    result = _telegram_test(
        guard,
        candidate,
        bool(config.get("force_ipv4", True)),
        bool(data.get("install_core", True)),
    )
    current["node_urls"] = nodes + [node_url]
    config["telegram"] = current
    _save_config(guard, config)
    telegram_proxy.stop_node_proxy()
    result.update(
        {"saved": True, "description": description, "source": "single"}
    )
    return result


def _add_telegram_subscription(guard, data, subscription_url):
    try:
        subscription_nodes = telegram_proxy.fetch_subscription_nodes(
            subscription_url
        )
    except telegram_proxy.ProxyError as exc:
        raise ManagementError("订阅导入失败: {}".format(exc), 400)
    except Exception as exc:
        guard.LOGGER.warning(
            "Unexpected subscription import error: %s", type(exc).__name__
        )
        raise ManagementError("订阅导入失败: 无法下载或解析订阅", 502)
    config = guard.load_config()
    current = config.setdefault("telegram", {})
    existing_nodes = guard.telegram_node_urls(current)
    merged_nodes = guard.set_telegram_subscription_nodes(
        current, subscription_url, subscription_nodes
    )
    refreshed_at = time.time()
    current["subscription_last_attempt_epoch"] = refreshed_at
    current["subscription_last_refresh_epoch"] = refreshed_at
    config["telegram"] = current
    _save_config(guard, config)
    failures = []
    failed_count = 0
    selected_node = None
    selected_result = None
    for node_url in subscription_nodes:
        candidate = _copy(current)
        candidate["node_url"] = node_url
        candidate["node_urls"] = merged_nodes
        candidate["connection_mode"] = "node"
        candidate["timeout_seconds"] = min(
            8, max(3, int(candidate.get("timeout_seconds", 12)))
        )
        candidate["retries"] = 1
        try:
            selected_result = _telegram_test(
                guard,
                candidate,
                bool(config.get("force_ipv4", True)),
                bool(data.get("install_core", True)),
                latency_attempts=1,
            )
            selected_node = node_url
            break
        except ManagementError as exc:
            failed_count += 1
            if len(failures) < MAX_SUBSCRIPTION_FAILURE_DETAILS:
                failures.append(
                    {
                        "description": _node_description(node_url),
                        "error": str(exc)[:300],
                    }
                )
            telegram_proxy.stop_node_proxy()
    if selected_node is None:
        telegram_proxy.stop_node_proxy()
        tested = len(subscription_nodes)
        current["connection_mode"] = "direct"
        config["telegram"] = current
        _save_config(guard, config)
        notification_sent = False
        notification_error = None
        notification_text = (
            "Telegram 节点订阅降级通知\n"
            "订阅解析到 {} 个节点，但全部检测均无法连接 Telegram。\n"
            "已自动切换为直连；已保存节点未删除。"
        ).format(len(subscription_nodes))
        try:
            guard.send_telegram_message(current, notification_text)
            notification_sent = True
        except Exception as exc:
            notification_error = guard.compact_error(
                exc, secrets=guard.telegram_secrets(current)
            )
            guard.LOGGER.warning(
                "Subscription fallback Telegram notification failed: %s",
                notification_error,
            )
        message = (
            "订阅解析到 {} 个节点，但全数检测的 {} 个节点均无法连接 Telegram；"
            "已自动切换为直连{}".format(
                len(subscription_nodes),
                tested,
                "，并已通过 Telegram Bot 发送通知"
                if notification_sent
                else "，但 Telegram Bot 通知发送失败",
            )
        )
        raise ManagementError(
            message,
            502,
            details={
                "subscription_nodes": len(subscription_nodes),
                "tested_nodes": tested,
                "failed_nodes": failed_count,
                "failures": failures,
                "fallback_connection_mode": "direct",
                "fallback_notification_sent": notification_sent,
                "fallback_notification_error": notification_error,
            },
        )
    current["node_urls"] = merged_nodes
    current["node_url"] = selected_node
    current["connection_mode"] = "node"
    config["telegram"] = current
    _save_config(guard, config)
    imported_count = len(merged_nodes) - len(existing_nodes)
    selected_result.update(
        {
            "saved": True,
            "source": "subscription",
            "subscription_count": len(subscription_nodes),
            "imported_count": imported_count,
            "duplicate_count": len(subscription_nodes) - imported_count,
            "tested_count": failed_count + 1,
            "description": _node_description(selected_node),
            "telegram": telegram_payload(guard, current),
        }
    )
    return selected_result


@_config_transaction
def delete_all_telegram_nodes(guard):
    """Remove every saved Telegram node and its subscription in one call.

    Node deletion used to be one-at-a-time; clearing a long list meant
    clicking through each row. This drops the node list, the subscription and
    its cached import, and falls back to a direct connection when the active
    node was one of them.
    """
    config = guard.load_config()
    telegram = config.setdefault("telegram", {})
    nodes = guard.telegram_node_urls(telegram)
    subscription_nodes = guard.telegram_subscription_node_urls(telegram)
    total = len(nodes)
    active = str(telegram.get("node_url", "") or "").strip()
    was_node_mode = str(telegram.get("connection_mode", "") or "") == "node"

    telegram["node_urls"] = []
    telegram["subscription_node_urls"] = []
    telegram["subscription_url"] = ""
    telegram["subscription_last_refresh_epoch"] = 0
    telegram["subscription_last_attempt_epoch"] = 0
    telegram["node_url"] = ""
    if was_node_mode:
        telegram["connection_mode"] = "direct"
    _save_config(guard, config)
    if was_node_mode or active:
        telegram_proxy.stop_node_proxy()
    return {
        "deleted_nodes": total,
        "deleted_subscription_nodes": len(subscription_nodes),
        "connection_mode": str(telegram.get("connection_mode", "direct")),
        "was_node_mode": was_node_mode,
    }


def telegram_node_action(guard, index, action):
    config = guard.load_config()
    telegram = config.setdefault("telegram", {})
    nodes = guard.telegram_node_urls(telegram)
    if index < 0 or index >= len(nodes):
        raise ManagementError("节点不存在", 404)
    node_url = nodes[index]
    if action == "delete":
        remaining = [value for value in nodes if value != node_url]
        telegram["node_urls"] = remaining
        subscription_nodes = [
            value
            for value in guard.telegram_subscription_node_urls(telegram)
            if value != node_url
        ]
        telegram["subscription_node_urls"] = subscription_nodes
        if not subscription_nodes:
            telegram["subscription_url"] = ""
            telegram["subscription_last_refresh_epoch"] = 0
            telegram["subscription_last_attempt_epoch"] = 0
        if str(telegram.get("node_url", "")) == node_url:
            telegram["node_url"] = ""
            telegram["connection_mode"] = "direct"
        _save_config(guard, config)
        telegram_proxy.stop_node_proxy()
        return {"deleted": _node_description(node_url)}
    if action not in ("test", "select"):
        raise ManagementError("节点操作无效")
    candidate = _copy(telegram)
    candidate["node_url"] = node_url
    candidate["connection_mode"] = "node"
    result = _telegram_test(
        guard, candidate, bool(config.get("force_ipv4", True)), True
    )
    if action == "select":
        config["telegram"] = candidate
        _save_config(guard, config)
        result["saved"] = True
    else:
        result["saved"] = False
        telegram_proxy.stop_node_proxy()
    return result


def check_update():
    try:
        import manager

        remote = manager.check_for_github_update()
    except Exception as exc:
        raise ManagementError("无法检查 GitHub 更新: {}".format(exc), 502)
    return {
        "current_version": manager.APP_VERSION,
        "available": bool(remote and remote.get("available")),
        "latest_version": remote.get("version") if remote else None,
        "deployment": "docker"
        if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1"
        else "native",
    }


def _update_paths():
    log_dir = APP_DIR / "logs"
    return log_dir / UPDATE_LOG_NAME, log_dir / UPDATE_STATE_NAME


def _write_update_state(data):
    _log_path, state_path = _update_paths()
    state_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = state_path.with_name(state_path.name + ".tmp")
    temporary.write_text(
        json.dumps(data, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )
    os.chmod(temporary, 0o600)
    os.replace(str(temporary), str(state_path))


def _read_update_state():
    _log_path, state_path = _update_paths()
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _prepare_update_tracking(target_version=None, backend=""):
    log_path, _state_path = _update_paths()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.write_text("网页更新任务已启动。\n", encoding="utf-8")
    os.chmod(log_path, 0o600)
    version = str(target_version or "").strip()
    if len(version) > 32 or any(
        character not in "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+"
        for character in version
    ):
        version = ""
    state = {
        "status": "running",
        "started_at": int(time.time()),
        "target_version": version or None,
        "backend": str(backend or ""),
        "job": None,
    }
    _write_update_state(state)
    return state


def _update_log_text(limit=262144):
    log_path, _state_path = _update_paths()
    try:
        with log_path.open("rb") as handle:
            handle.seek(0, os.SEEK_END)
            size = handle.tell()
            handle.seek(max(0, size - int(limit)), os.SEEK_SET)
            return handle.read().decode("utf-8", "replace")
    except OSError:
        return ""


def update_progress():
    state = _read_update_state()
    text = _update_log_text()
    if not state and not text:
        return {
            "status": "idle",
            "progress": 0,
            "message": "尚未启动更新",
            "target_version": None,
        }

    stages = [
        ("网页更新任务已启动", 3, "正在启动更新任务"),
        ("正在下载更新和校验文件", 12, "正在下载正式版文件"),
        ("SHA-256 校验通过", 25, "文件校验通过"),
        ("[1/6]", 35, "正在检查系统依赖"),
        ("[2/6]", 48, "正在更新 Python 环境"),
        ("[3/6]", 62, "正在写入程序文件"),
        ("[4/6]", 74, "正在恢复本机配置"),
        ("[5/6]", 86, "正在重启后台服务"),
        ("[6/6]", 95, "正在验证更新结果"),
        ("安装完成。", 98, "程序文件已安装"),
    ]
    progress = 0
    message = "等待更新进程输出"
    for marker, value, label in stages:
        if marker in text and value >= progress:
            progress = value
            message = label

    exit_code = None
    if UPDATE_EXIT_MARKER in text:
        tail = text.rsplit(UPDATE_EXIT_MARKER, 1)[-1].splitlines()[0].strip()
        try:
            exit_code = int(tail)
        except ValueError:
            exit_code = None
    success = "GitHub 最新版本已安装，后台服务已重启" in text or exit_code == 0
    started_at = int(state.get("started_at", 0) or 0)
    timed_out = bool(started_at and time.time() - started_at > 3600)
    failure = (
        state.get("status") == "error"
        or timed_out
        or exit_code not in (None, 0)
        or any(
            marker in text
            for marker in (
                "更新下载失败:",
                "执行更新失败:",
                "更新安装器退出码:",
                "错误:",
            )
        )
    )
    if success:
        status = "success"
        progress = 100
        message = "更新完成，后台服务已重新加载"
    elif failure:
        status = "error"
        message = "更新失败，请查看 web-update.log"
    else:
        status = "running"

    return {
        "status": status,
        "progress": max(0, min(100, int(progress))),
        "message": message,
        "target_version": state.get("target_version"),
        "started_at": state.get("started_at"),
        "job": state.get("job"),
    }


def detached_process(command, log_name):
    log_path = APP_DIR / "logs" / log_name
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_handle = log_path.open("ab", buffering=0)
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            stdout=log_handle,
            stderr=subprocess.STDOUT,
            close_fds=True,
            start_new_session=True,
        )
    except Exception:
        raise
    finally:
        log_handle.close()
    return process.pid


def _update_wrapper_command(command, log_path):
    shell_command = (
        'log_path=$1; shift; "$@" >>"$log_path" 2>&1; '
        'rc=$?; printf "\\n{}%s\\n" "$rc" >>"$log_path"; exit "$rc"'
    ).format(UPDATE_EXIT_MARKER)
    return [
        "/bin/sh",
        "-c",
        shell_command,
        "aliyun-guard-update",
        str(log_path),
        *command,
    ]


def systemd_update_process(command, log_name):
    systemd_run = shutil.which("systemd-run")
    if not systemd_run:
        raise ManagementError(
            "当前 systemd 环境缺少 systemd-run，无法从网页安全更新；"
            "请通过 SSH 执行 aliyun-guard update",
            500,
        )
    log_path = APP_DIR / "logs" / log_name
    log_path.parent.mkdir(parents=True, exist_ok=True)
    log_path.touch(mode=0o600, exist_ok=True)
    os.chmod(log_path, 0o600)
    unit = "aliyun-guard-update-{}-{}".format(os.getpid(), int(time.time() * 1000))
    launcher = [
        systemd_run,
        "--quiet",
        "--no-block",
        "--property=StandardInput=null",
        "--unit={}".format(unit),
        *_update_wrapper_command(command, log_path),
    ]
    try:
        result = subprocess.run(
            launcher,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=10,
            check=False,
        )
    except Exception as exc:
        raise ManagementError("启动独立更新服务失败: {}".format(exc), 500)
    if result.returncode != 0:
        detail = str(result.stdout or "systemd-run 返回错误").strip()
        raise ManagementError("启动独立更新服务失败: {}".format(detail), 500)
    return unit


def service_command(action):
    if action != "restart":
        raise ManagementError("服务操作无效")
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        try:
            return detached_process(
                ["/bin/sh", "-c", "sleep 1; kill -TERM 1"],
                "web-service.log",
            )
        except Exception as exc:
            raise ManagementError("容器重启请求失败: {}".format(exc), 500)
    control = APP_DIR / "control.sh"
    if not control.exists():
        raise ManagementError("控制脚本不存在", 500)
    try:
        return detached_process([str(control), action], "web-service.log")
    except Exception as exc:
        raise ManagementError("服务重启失败: {}".format(exc), 500)


def install_update(target_version=None):
    if os.environ.get("ALIYUN_GUARD_CONTAINER") == "1":
        raise ManagementError(
            "Docker 部署请在宿主机执行 git pull && docker compose up -d --build",
            409,
        )
    manager_path = APP_DIR / "manager.py"
    if not manager_path.exists():
        raise ManagementError("更新程序不存在", 500)
    if update_progress().get("status") == "running":
        raise ManagementError("已有更新任务正在运行，请等待当前任务完成", 409)
    command = [sys.executable, "-u", str(manager_path), "update", "--yes"]
    backend_path = APP_DIR / "service_backend"
    try:
        backend = backend_path.read_text(encoding="utf-8").strip().lower()
    except OSError:
        backend = ""
    state = _prepare_update_tracking(target_version=target_version, backend=backend)
    try:
        if backend == "systemd":
            job = systemd_update_process(command, UPDATE_LOG_NAME)
        else:
            log_path, _state_path = _update_paths()
            job = detached_process(
                _update_wrapper_command(command, log_path), UPDATE_LOG_NAME
            )
        state["job"] = str(job)
        _write_update_state(state)
        return job
    except ManagementError as exc:
        state["status"] = "error"
        state["message"] = str(exc)
        _write_update_state(state)
        raise
    except Exception as exc:
        state["status"] = "error"
        state["message"] = str(exc)
        _write_update_state(state)
        raise ManagementError("启动更新失败: {}".format(exc), 500)
