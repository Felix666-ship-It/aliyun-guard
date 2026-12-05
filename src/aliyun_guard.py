#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Aliyun ECS keepalive and CDT traffic guard."""

import argparse
import contextlib
import datetime as dt
import hashlib
import json
import logging
from logging.handlers import TimedRotatingFileHandler
import os
from pathlib import Path
import re
import signal
import socket
import sys
import tempfile
import threading
import time
import urllib.parse

try:
    import requests
    REQUESTS_IMPORT_ERROR = None
except ImportError as exc:
    requests = None
    REQUESTS_IMPORT_ERROR = exc

import telegram_proxy
import s3_backup
import aliyun_rpc
import cdt_engine
import cdt_panel
import notify_templates

try:
    import fcntl
except ImportError:  # pragma: no cover - the deployed target is Linux
    fcntl = None

try:
    from aliyunsdkcore.client import AcsClient
    from aliyunsdkcore.request import CommonRequest
    from aliyunsdkecs.request.v20140526.DescribeInstancesRequest import DescribeInstancesRequest
    from aliyunsdkecs.request.v20140526.StartInstanceRequest import StartInstanceRequest
    from aliyunsdkecs.request.v20140526.StopInstanceRequest import StopInstanceRequest
    SDK_IMPORT_ERROR = None
except ImportError as exc:  # Allows the manager to show a useful installation error.
    AcsClient = None
    CommonRequest = None
    DescribeInstancesRequest = None
    StartInstanceRequest = None
    StopInstanceRequest = None
    SDK_IMPORT_ERROR = exc


APP_DIR = Path(os.environ.get("ALIYUN_GUARD_HOME", Path(__file__).resolve().parent))
CONFIG_FILE = Path(os.environ.get("ALIYUN_GUARD_CONFIG", APP_DIR / "config.json"))
STATE_FILE = Path(os.environ.get("ALIYUN_GUARD_STATE", APP_DIR / "state.json"))
LOCK_FILE = Path(os.environ.get("ALIYUN_GUARD_LOCK", APP_DIR / "cycle.lock"))
HEARTBEAT_FILE = Path(
    os.environ.get("ALIYUN_GUARD_HEARTBEAT", APP_DIR / "heartbeat.json")
)
LOG_DIR = Path(os.environ.get("ALIYUN_GUARD_LOG_DIR", APP_DIR / "logs"))
LOG_FILE = LOG_DIR / "guard.log"
SUBSCRIPTION_REFRESH_SECONDS = 7 * 24 * 60 * 60
SUBSCRIPTION_RETRY_SECONDS = 60 * 60
SUBSCRIPTION_NODE_FAILURE_LOG_LIMIT = 20
CDT_TIMEZONE = dt.timezone(dt.timedelta(hours=8))

DEFAULT_CONFIG = {
    "version": 2,
    "interval_seconds": 300,
    "billing_cache_seconds": 3600,
    "notification_mode": "always",
    "notify_on_daemon_start": False,
    "force_ipv4": True,
    "web_panel": {
        "enabled": False,
        "host": "127.0.0.1",
        "port": 8765,
        "username": "admin",
        "password_hash": "",
        "cookie_secure": False,
    },
    "telegram": {
        "bot_token": "",
        "chat_id": "",
        "timeout_seconds": 12,
        "retries": 3,
        "connection_mode": "direct",
        "proxy_url": "",
        "node_url": "",
        "node_urls": [],
        "subscription_url": "",
        "subscription_node_urls": [],
        "subscription_last_refresh_epoch": 0,
        "subscription_last_attempt_epoch": 0,
        "api_base_url": "https://api.telegram.org",
        "control_enabled": True,
        "control_admin_ids": [],
    },
    "start_wait_seconds": 90,
    "stop_wait_seconds": 45,
    "start_poll_seconds": 5,
    "stop_mode": "KeepCharging",
    "watchdog": {
        "enabled": True,
        "timeout_seconds": 600,
        "failure_threshold": 2,
    },
    "s3_backup": dict(s3_backup.DEFAULT_CONFIG),
    "users": [],
    "accounts": [],
    "groups": [],
    "domains": [],
    "cdt": dict(cdt_engine.DEFAULT_CDT_CONFIG),
    "cdt_last_planned_at": "",
}

DEFAULT_BILLING = {
    "enabled": True,
    "site": "china",
    "endpoint": "business.aliyuncs.com",
    "region": "cn-hangzhou",
    "currency_code": "CNY",
    "currency_symbol": "¥",
}

# 站点在本程序里有两种叫法：调度面板用 cn/global，经典控制台的账单预设用
# china/international。它们描述的是同一件事，混着存会让「站点」显示与账单币种
# 对不上（国际站 + ¥，或中国站 + $）。规范定义放在 aliyun_rpc，这里是转发，
# 保证 cdt_panel（只 import aliyun_rpc）与面板层用同一份判定。
SITE_KEYS = aliyun_rpc.SITE_KEYS
SITE_ALIASES = aliyun_rpc.SITE_ALIASES
SITE_BILLING_PRESETS = aliyun_rpc.SITE_BILLING_PRESETS
site_key = aliyun_rpc.site_key
normalize_site = aliyun_rpc.normalize_site
site_from_billing = aliyun_rpc.site_from_billing
site_for_region = aliyun_rpc.site_for_region
billing_for_site = aliyun_rpc.billing_for_site


DEFAULT_SCHEDULE = {
    "enabled": False,
    "start_time": "08:00",
    "stop_time": "23:00",
}

LOGGER = logging.getLogger("aliyun_guard")
LOGGER.addHandler(logging.NullHandler())
_IPV4_PATCHED = False
_STOP_EVENT = threading.Event()
_CYCLE_THREAD_LOCK = threading.Lock()
_CONFIG_THREAD_LOCK = threading.RLock()
_JSON_WRITE_LOCK = threading.RLock()
_INSTANCE_LOG_LOCK = threading.Lock()
MAX_ECS_STATUS_BATCH_CALLS = 32
_TELEGRAM_LOCAL = threading.local()

# 阿里云 ECS StopInstance 的 StoppedMode 参数：KeepCharging=普通停机模式，StopCharging=节省停机模式。
STOP_MODES = ("KeepCharging", "StopCharging")
DEFAULT_STOP_MODE = "KeepCharging"

# 阿里云 SDK 对可重试的 HTTP 错误可能进行额外重试。检测服务是周期任务，
# 请求失败时应尽快结束本轮并保留下一轮重试机会，不能让一次网络故障阻塞数十分钟。
ALIYUN_API_CONNECT_TIMEOUT_SECONDS = 5
ALIYUN_API_READ_TIMEOUT_SECONDS = 15
CDT_REQUEST_ATTEMPTS = 3
CDT_RETRY_BACKOFF_SECONDS = (1, 2)


class GuardError(RuntimeError):
    pass


def configure_logging(console=True):
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(str(LOG_FILE.parent), 0o700)
    LOGGER.handlers = []
    LOGGER.setLevel(logging.INFO)
    formatter = logging.Formatter("%(asctime)s - %(levelname)s - %(message)s")
    file_handler = TimedRotatingFileHandler(
        str(LOG_FILE), when="midnight", interval=1, backupCount=14, encoding="utf-8"
    )
    file_handler.setFormatter(formatter)
    LOGGER.addHandler(file_handler)
    os.chmod(str(LOG_FILE), 0o600)
    if console:
        console_handler = logging.StreamHandler(sys.stdout)
        console_handler.setFormatter(formatter)
        LOGGER.addHandler(console_handler)


def deep_merge(defaults, current):
    result = dict(defaults)
    for key, value in current.items():
        if isinstance(value, dict) and isinstance(result.get(key), dict):
            result[key] = deep_merge(result[key], value)
        else:
            result[key] = value
    return result


def telegram_node_urls(telegram):
    """Return saved node links, including a legacy active node_url."""
    nodes = []
    seen_nodes = set()
    raw_nodes = telegram.get("node_urls", []) if isinstance(telegram, dict) else []
    if isinstance(raw_nodes, list):
        for value in raw_nodes:
            node_url = str(value or "").strip()
            if node_url and node_url not in seen_nodes:
                seen_nodes.add(node_url)
                nodes.append(node_url)
    active_node = (
        str(telegram.get("node_url", "") or "").strip()
        if isinstance(telegram, dict)
        else ""
    )
    if active_node and active_node not in seen_nodes:
        nodes.append(active_node)
    return nodes


def telegram_subscription_node_urls(telegram):
    """Return tracked subscription nodes without exposing the subscription URL."""
    nodes = []
    seen_nodes = set()
    raw_nodes = (
        telegram.get("subscription_node_urls", [])
        if isinstance(telegram, dict)
        else []
    )
    if isinstance(raw_nodes, list):
        for value in raw_nodes:
            node_url = str(value or "").strip()
            if node_url and node_url not in seen_nodes:
                seen_nodes.add(node_url)
                nodes.append(node_url)
    return nodes


def set_telegram_subscription_nodes(telegram, subscription_url, subscription_nodes):
    """Replace nodes from one subscription while preserving manually added nodes."""
    subscription_url = str(subscription_url or "").strip()
    new_subscription_nodes = []
    seen_nodes = set()
    for value in subscription_nodes:
        node_url = str(value or "").strip()
        if node_url and node_url not in seen_nodes:
            seen_nodes.add(node_url)
            new_subscription_nodes.append(node_url)
    previous_subscription_nodes = set(telegram_subscription_node_urls(telegram))
    manual_nodes = [
        node_url
        for node_url in telegram_node_urls(telegram)
        if node_url not in previous_subscription_nodes
    ]
    all_nodes = list(manual_nodes)
    seen_nodes = set(all_nodes)
    for node_url in new_subscription_nodes:
        if node_url not in seen_nodes:
            seen_nodes.add(node_url)
            all_nodes.append(node_url)
    telegram["node_urls"] = all_nodes
    telegram["subscription_url"] = subscription_url
    telegram["subscription_node_urls"] = new_subscription_nodes
    active_node = str(telegram.get("node_url", "") or "").strip()
    if active_node and active_node not in seen_nodes:
        telegram["node_url"] = ""
        if telegram.get("connection_mode") == "node":
            telegram["connection_mode"] = "direct"
    return all_nodes


def normalize_telegram_control_admin_ids(value):
    if value in (None, ""):
        return []
    if isinstance(value, str):
        values = [item for item in re.split(r"[\s,;]+", value.strip()) if item]
    elif isinstance(value, (list, tuple)):
        values = list(value)
    else:
        raise GuardError("Telegram Bot 管理员用户 ID 必须是数组或分隔文本")
    if len(values) > 20:
        raise GuardError("Telegram Bot 管理员用户 ID 最多配置 20 个")
    result = []
    for raw in values:
        if isinstance(raw, bool):
            raise GuardError("Telegram Bot 管理员用户 ID 必须是正整数")
        try:
            user_id = int(str(raw).strip())
        except (TypeError, ValueError):
            raise GuardError("Telegram Bot 管理员用户 ID 必须是正整数")
        if user_id <= 0:
            raise GuardError("Telegram Bot 管理员用户 ID 必须是正整数")
        if user_id not in result:
            result.append(user_id)
    return result


def telegram_control_admin_ids(telegram):
    configured = normalize_telegram_control_admin_ids(
        telegram.get("control_admin_ids", []) if isinstance(telegram, dict) else []
    )
    if configured:
        return configured
    try:
        chat_id = int(str(telegram.get("chat_id", "") or "").strip())
    except (TypeError, ValueError):
        return []
    return [chat_id] if chat_id > 0 else []


def load_json(path, default):
    if not path.exists():
        return json.loads(json.dumps(default))
    try:
        with path.open("r", encoding="utf-8") as handle:
            value = json.load(handle)
    except (OSError, ValueError) as exc:
        raise GuardError("无法读取 {}: {}".format(path, exc))
    if not isinstance(value, dict):
        raise GuardError("{} 的顶层必须是 JSON 对象".format(path))
    return value


def load_config():
    config = deep_merge(DEFAULT_CONFIG, load_json(CONFIG_FILE, DEFAULT_CONFIG))
    sync_account_views(config)
    validate_config(config)
    config["telegram"]["node_urls"] = telegram_node_urls(config["telegram"])
    return config


def sync_account_views(config, source=None, override_custom=None):
    """Keep ``accounts`` and ``users`` describing the same instances.

    The scheduling panel edits ``accounts``; the classic console, the daemon
    cycle, the bot and the backup format all read ``users``. Two separate
    stores drift apart, so every save path calls this to write both sides.

    ``source`` names the side that was just edited and therefore wins when the
    two disagree (``"users"`` from the classic console, ``"accounts"`` from the
    scheduling panel). ``None`` means load time: no side is authoritative, so
    each field is taken from whichever side actually holds a value and stored
    values are never replaced by stale defaults.

    ``override_custom`` decides whether a 账单站点 saved as "custom" may be
    replaced by the cn/global preset. It defaults to True when the scheduling
    panel saves (that panel only offers the two presets) and False otherwise,
    so the site-calibration path never clobbers a hand-configured endpoint.

    Shared fields map 1:1: name/ak/sk/region/instance_id and
    ``quota_gb`` <-> ``traffic_limit_gb``. Fields that only the classic console
    has (actions_enabled, instance_log_enabled, paused, billing, schedule,
    stop_mode, site) stay on ``users`` and are carried over untouched.

    Idempotent, and only mutates the dict it is given; nothing is written to
    disk here.
    """
    users = config.get("users")
    if not isinstance(users, list):
        users = []
    accounts = config.get("accounts")
    if not isinstance(accounts, list):
        accounts = []

    # Classic-only install: no accounts yet. Import every classic instance so
    # the scheduling panel can see them, and leave the users list untouched —
    # rebuilding it from an empty accounts list would wipe the configuration.
    if not accounts:
        for user in users:
            if not isinstance(user, dict):
                continue
            instance_id = str(user.get("instance_id") or "").strip()
            if not instance_id:
                continue
            try:
                quota = float(user.get("traffic_limit_gb") or 200)
            except (TypeError, ValueError):
                quota = 200.0
            accounts.append(
                {
                    "id": instance_id,
                    "name": str(user.get("name") or instance_id),
                    "access_key_id": str(user.get("ak") or ""),
                    "access_key_secret": str(user.get("sk") or ""),
                    "region": str(user.get("region") or ""),
                    "instance_id": instance_id,
                    "quota_gb": quota,
                    "site": normalize_site(
                        user.get("site") or site_from_billing(user.get("billing"))
                    ),
                    "ddns_enabled": bool(user.get("ddns_enabled", True)),
                    "billing_enabled": bool(user.get("billing_enabled", True)),
                    "group_ids": list(user.get("group_ids") or []),
                }
            )
        config["accounts"] = accounts
        return config

    by_instance = {}
    for user in users:
        if not isinstance(user, dict):
            continue
        key = str(user.get("instance_id") or "").strip()
        if key:
            by_instance[key] = user

    def pick(account, user, user_key, account_key):
        acc_val = account.get(account_key)
        user_val = user.get(user_key)
        if source == "accounts":
            return acc_val if acc_val not in (None, "") else user_val
        if source == "users":
            return user_val if user_val not in (None, "") else acc_val
        # Load time: a present user value wins, so a value saved by the
        # classic console is never reverted to a stale account copy.
        if user_val not in (None, ""):
            return user_val
        return acc_val

    def as_float(value):
        if value in (None, ""):
            return None
        try:
            return float(value)
        except (TypeError, ValueError):
            return None

    def resolve_site(account, user):
        """站点只有一个真源，谁刚被编辑就以谁为准。

        经典控制台写的是 ``billing.site``（china/international），调度面板写的是
        ``site``（cn/global）。两者都要读，否则改动一侧另一侧永远显示旧值。

        加载时（source=None）以 ``users.billing.site`` 为准：经典控制台每次保存
        都会把整套账单预设（site/endpoint/region/currency_code）写全，那是有据可查
        的用户选择；``accounts.site`` 只是由它派生出来的镜像，旧版本还曾在这里
        写死默认值，不能反压回去。地域只做最后兜底，因为 cn-hongkong 在中国站与
        国际站都能买到，它不构成站点证据。
        """
        account_site = site_key(account.get("site")) if isinstance(account, dict) else None
        user_site = site_key(user.get("site"))
        user_billing_site = site_from_billing(user.get("billing"))
        region_site = site_for_region(
            (user.get("region") if isinstance(user, dict) else None)
            or (account.get("region") if isinstance(account, dict) else None)
        )
        if source == "accounts":
            return account_site or user_site or user_billing_site or region_site or "global"
        if source == "users":
            return user_billing_site or user_site or account_site or region_site or "global"
        return (
            user_billing_site
            or user_site
            or account_site
            or region_site
            or "global"
        )

    def apply_billing_site(row, site, override_custom=False):
        """把规范站点同步进账单预设，让币种与站点一致。

        自定义账单（site=custom、手工 endpoint）默认保留；调度面板只提供
        cn/global 两个选项，用户在那一侧选了站点就是要放弃自定义预设。
        """
        billing = row.get("billing")
        if not isinstance(billing, dict):
            billing = dict(DEFAULT_BILLING)
            row["billing"] = billing
        if site_key(billing.get("site")) is None and not override_custom:
            return
        preset = SITE_BILLING_PRESETS[site]
        for key in ("site", "endpoint", "region", "currency_code", "currency_symbol"):
            billing[key] = preset[key]
        billing.setdefault("enabled", True)

    rebuilt = []
    seen = set()
    for account in accounts:
        if not isinstance(account, dict):
            continue
        instance_id = str(account.get("instance_id") or "").strip()
        if not instance_id or instance_id in seen:
            continue
        seen.add(instance_id)
        user = by_instance.get(instance_id, {})

        acc_quota = as_float(account.get("quota_gb"))
        user_quota = as_float(user.get("traffic_limit_gb"))
        if source == "users" and user_quota is not None:
            quota_value = user_quota
        elif acc_quota is not None:
            quota_value = acc_quota
        elif user_quota is not None:
            quota_value = user_quota
        else:
            quota_value = 200.0

        site = resolve_site(account, user)

        row = {
            "name": pick(account, user, "name", "name") or instance_id,
            "ak": pick(account, user, "ak", "access_key_id") or "",
            "sk": pick(account, user, "sk", "access_key_secret") or "",
            "region": pick(account, user, "region", "region") or "",
            "instance_id": instance_id,
            "traffic_limit_gb": quota_value,
            "actions_enabled": bool(user.get("actions_enabled", True)),
            "paused": bool(user.get("paused", False)),
            "instance_log_enabled": bool(user.get("instance_log_enabled", False)),
            "site": site,
        }
        for key in ("stop_mode", "billing", "schedule"):
            if user.get(key) is not None:
                row[key] = user[key]
        if override_custom is None:
            allow_custom_override = source == "accounts"
        else:
            allow_custom_override = bool(override_custom)
        apply_billing_site(row, site, override_custom=allow_custom_override)
        rebuilt.append(row)

        # Mirror the merged result back so both stores agree after this call.
        account["name"] = row["name"]
        account["access_key_id"] = row["ak"]
        account["access_key_secret"] = row["sk"]
        account["region"] = row["region"]
        account["instance_id"] = instance_id
        account["quota_gb"] = quota_value
        account["site"] = site
        account.setdefault("id", instance_id)
        account.setdefault("ddns_enabled", True)
        account.setdefault("billing_enabled", True)
        account.setdefault("group_ids", [])

    # A users row with no accounts twin becomes an account, so a classic-only
    # install (or an instance added in the classic console) is visible in the
    # scheduling panel.
    for instance_id, user in by_instance.items():
        if instance_id in seen:
            continue
        quota = as_float(user.get("traffic_limit_gb"))
        accounts.append(
            {
                "id": instance_id,
                "name": str(user.get("name") or instance_id),
                "access_key_id": str(user.get("ak") or ""),
                "access_key_secret": str(user.get("sk") or ""),
                "region": str(user.get("region") or ""),
                "instance_id": instance_id,
                "quota_gb": quota if quota is not None else 200.0,
                "site": normalize_site(
                    user.get("site") or site_from_billing(user.get("billing"))
                ),
                "ddns_enabled": bool(user.get("ddns_enabled", True)),
                "billing_enabled": bool(user.get("billing_enabled", True)),
                "group_ids": list(user.get("group_ids") or []),
            }
        )

    config["users"] = rebuilt
    config["accounts"] = accounts
    return config


def load_state():
    try:
        return load_json(STATE_FILE, {})
    except GuardError as exc:
        LOGGER.warning("状态文件损坏，将重新创建: %s", exc)
        return {}


def fsync_directory(path):
    """Make a replaced directory entry durable across a host reboot."""
    if os.name == "nt":  # pragma: no cover - deployed targets are Linux
        return
    flags = os.O_RDONLY
    if hasattr(os, "O_DIRECTORY"):
        flags |= os.O_DIRECTORY
    descriptor = os.open(str(Path(path)), flags)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def atomic_write_json(path, value, mode=0o600, durable=True):
    path = Path(path)
    with _JSON_WRITE_LOCK:
        path.parent.mkdir(parents=True, exist_ok=True)
        descriptor, temporary_name = tempfile.mkstemp(
            prefix=".{}-".format(path.name), suffix=".tmp", dir=str(path.parent)
        )
        temporary = Path(temporary_name)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                json.dump(value, handle, ensure_ascii=False, indent=2, sort_keys=False)
                handle.write("\n")
                if durable:
                    handle.flush()
                    os.fsync(handle.fileno())
            os.chmod(str(temporary), mode)
            os.replace(str(temporary), str(path))
            if durable:
                fsync_directory(path.parent)
        finally:
            temporary.unlink(missing_ok=True)


@contextlib.contextmanager
def config_lock():
    """Serialize config read-modify-write transactions across threads/processes."""
    with _CONFIG_THREAD_LOCK:
        lock_path = CONFIG_FILE.with_name(CONFIG_FILE.name + ".lock")
        lock_path.parent.mkdir(parents=True, exist_ok=True)
        handle = lock_path.open("a+")
        try:
            if fcntl is not None:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
            yield
        finally:
            if fcntl is not None:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
            handle.close()


def save_state(state):
    atomic_write_json(STATE_FILE, state)


def write_heartbeat(status="running", detail=None, now=None):
    now = now or dt.datetime.now().astimezone()
    value = {
        "at": now.isoformat(timespec="seconds"),
        "epoch": now.timestamp(),
        "status": str(status or "running"),
        "pid": os.getpid(),
    }
    if detail:
        value["detail"] = str(detail)[:500]
    atomic_write_json(HEARTBEAT_FILE, value, durable=False)
    return value


def validate_config(config):
    try:
        interval = int(config.get("interval_seconds", 0))
    except (TypeError, ValueError):
        raise GuardError("interval_seconds 必须是整数")
    if interval < 60:
        raise GuardError("interval_seconds 不能小于 60 秒")
    try:
        billing_cache_seconds = int(
            config.get("billing_cache_seconds", DEFAULT_CONFIG["billing_cache_seconds"])
        )
    except (TypeError, ValueError):
        raise GuardError("billing_cache_seconds 必须是整数")
    if not 300 <= billing_cache_seconds <= 86400:
        raise GuardError("billing_cache_seconds 必须在 300 到 86400 秒之间")
    for field, minimum in (("start_wait_seconds", 0), ("stop_wait_seconds", 0), ("start_poll_seconds", 1)):
        try:
            value = int(config.get(field, DEFAULT_CONFIG[field]))
        except (TypeError, ValueError):
            raise GuardError("{} 必须是整数".format(field))
        if value < minimum:
            raise GuardError("{} 不能小于 {}".format(field, minimum))
    mode = config.get("notification_mode")
    if mode not in ("always", "events", "errors"):
        raise GuardError("notification_mode 必须是 always、events 或 errors")
    if "stop_mode" in config:
        try:
            normalize_stop_mode(config["stop_mode"])
        except GuardError as exc:
            raise GuardError("全局停机模式无效: {}".format(exc))
    watchdog = config.get("watchdog", {})
    if not isinstance(watchdog, dict):
        raise GuardError("watchdog 必须是对象")
    if "enabled" in watchdog and not isinstance(watchdog.get("enabled"), bool):
        raise GuardError("watchdog.enabled 必须是布尔值")
    try:
        watchdog_timeout = int(watchdog.get("timeout_seconds", 600))
        watchdog_failures = int(watchdog.get("failure_threshold", 2))
    except (TypeError, ValueError):
        raise GuardError("看门狗超时和连续失败次数必须是整数")
    if watchdog_timeout < 120 or watchdog_timeout > 86400:
        raise GuardError("看门狗超时必须在 120 到 86400 秒之间")
    if watchdog_failures < 1 or watchdog_failures > 10:
        raise GuardError("看门狗连续失败次数必须在 1 到 10 之间")
    try:
        config["s3_backup"] = s3_backup.validate_config(
            config.get("s3_backup", {}), require_ready=None
        )
    except s3_backup.S3BackupError as exc:
        raise GuardError(str(exc))
    try:
        import web_panel
    except ImportError as exc:
        raise GuardError("网页面板模块缺失: {}".format(exc))
    try:
        web_panel.validate_web_config(config)
    except web_panel.WebPanelError as exc:
        raise GuardError(str(exc))
    validate_telegram_config(config.get("telegram", {}))
    users = config.get("users")
    if not isinstance(users, list):
        raise GuardError("users 必须是数组")
    seen = set()
    for index, user in enumerate(users, 1):
        if not isinstance(user, dict):
            raise GuardError("第 {} 个实例配置不是对象".format(index))
        if "instance_log_enabled" in user and not isinstance(
            user["instance_log_enabled"], bool
        ):
            raise GuardError("第 {} 个实例的独立日志开关必须是布尔值".format(index))
        for field in ("name", "ak", "sk", "region", "instance_id"):
            if not str(user.get(field, "")).strip():
                raise GuardError("第 {} 个实例缺少 {}".format(index, field))
        identity = (str(user["ak"]).strip(), str(user["region"]).strip(), str(user["instance_id"]).strip())
        if identity in seen:
            raise GuardError("第 {} 个实例重复配置".format(index))
        seen.add(identity)
        try:
            limit = float(user.get("traffic_limit_gb", 0))
        except (TypeError, ValueError):
            raise GuardError("第 {} 个实例的流量阈值无效".format(index))
        if limit <= 0:
            raise GuardError("第 {} 个实例的流量阈值必须大于 0".format(index))
        configured_schedule = user.get("schedule")
        if configured_schedule is not None and not isinstance(configured_schedule, dict):
            raise GuardError("第 {} 个实例的定时开关机配置必须是对象".format(index))
        if isinstance(configured_schedule, dict) and "enabled" in configured_schedule:
            if not isinstance(configured_schedule["enabled"], bool):
                raise GuardError("第 {} 个实例的定时开关机 enabled 必须是布尔值".format(index))
        schedule = get_schedule_config(user)
        if schedule["enabled"]:
            start_time = normalize_schedule_time(schedule["start_time"], "开机时间")
            stop_time = normalize_schedule_time(schedule["stop_time"], "关机时间")
            if start_time == stop_time:
                raise GuardError("第 {} 个实例的开机时间和关机时间不能相同".format(index))
        billing = get_billing_config(user)
        if billing.get("enabled", True):
            for field in ("endpoint", "region", "currency_code", "currency_symbol"):
                if not str(billing.get(field, "")).strip():
                    raise GuardError("第 {} 个实例的账单配置缺少 {}".format(index, field))
        if "stop_mode" in user:
            try:
                normalize_stop_mode(user["stop_mode"])
            except GuardError as exc:
                raise GuardError("第 {} 个实例的停机模式无效: {}".format(index, exc))
    validate_cdt_config(config)


def validate_cdt_config(config):
    """Validate the account/group/domain blocks used by CDT scheduling."""
    for field, label in (
        ("accounts", "账号"),
        ("groups", "分组"),
        ("domains", "域名"),
    ):
        value = config.get(field, [])
        if value is None:
            config[field] = []
            continue
        if not isinstance(value, list):
            raise GuardError("{} 必须是数组".format(field))
    accounts = config.get("accounts") or []
    seen = set()
    for index, account in enumerate(accounts, 1):
        if not isinstance(account, dict):
            raise GuardError("第 {} 个账号不是对象".format(index))
        for field in ("name", "access_key_id", "access_key_secret", "region", "instance_id"):
            if not str(account.get(field, "")).strip():
                raise GuardError("第 {} 个账号缺少 {}".format(index, field))
        identity = (
            str(account["access_key_id"]).strip(),
            str(account["region"]).strip(),
            str(account["instance_id"]).strip(),
        )
        if identity in seen:
            raise GuardError("第 {} 个账号重复配置".format(index))
        seen.add(identity)
        try:
            quota = float(account.get("quota_gb", 200) or 200)
        except (TypeError, ValueError):
            raise GuardError("第 {} 个账号的 quota_gb 无效".format(index))
        if quota <= 0:
            raise GuardError("第 {} 个账号的 quota_gb 必须大于 0".format(index))
        if "ddns_enabled" in account and not isinstance(account["ddns_enabled"], bool):
            raise GuardError("第 {} 个账号的 ddns_enabled 必须是布尔值".format(index))
        groups = account.get("group_ids") or []
        if not isinstance(groups, list):
            raise GuardError("第 {} 个账号的 group_ids 必须是数组".format(index))
        on_time = str(account.get("daily_on_time") or "")
        off_time = str(account.get("daily_off_time") or "")
        for value, label in ((on_time, "开机时间"), (off_time, "关机时间")):
            if value:
                try:
                    normalize_schedule_time(value, label)
                except GuardError as exc:
                    raise GuardError("第 {} 个账号的{}".format(index, exc))
    try:
        cdt_engine.validate_cdt_config(config)
    except cdt_engine.CdtEngineError as exc:
        raise GuardError(str(exc))


def validate_telegram_config(telegram):
    if not isinstance(telegram, dict):
        raise GuardError("telegram 必须是对象")
    try:
        timeout = int(telegram.get("timeout_seconds", 12))
        retries = int(telegram.get("retries", 3))
    except (TypeError, ValueError):
        raise GuardError("Telegram 超时和重试次数必须是整数")
    if timeout < 3 or timeout > 60:
        raise GuardError("Telegram 请求超时必须在 3 到 60 秒之间")
    if retries < 1 or retries > 5:
        raise GuardError("Telegram 重试次数必须在 1 到 5 之间")
    if "control_enabled" in telegram and not isinstance(
        telegram.get("control_enabled"), bool
    ):
        raise GuardError("Telegram Bot 控制开关必须是布尔值")
    normalize_telegram_control_admin_ids(telegram.get("control_admin_ids", []))
    mode = str(telegram.get("connection_mode", "direct") or "direct").strip().lower()
    if mode not in ("direct", "socks5", "http", "node", "api_proxy"):
        raise GuardError("Telegram 连接方式无效")
    saved_nodes = telegram.get("node_urls", [])
    if not isinstance(saved_nodes, list):
        raise GuardError("Telegram 已保存节点必须是数组")
    saved_node_values = set()
    for index, node_url in enumerate(saved_nodes, 1):
        if not isinstance(node_url, str) or not node_url.strip():
            raise GuardError("Telegram 第 {} 个已保存节点无效".format(index))
        saved_node_values.add(node_url.strip())
    subscription_url = str(telegram.get("subscription_url", "") or "").strip()
    if len(subscription_url) > 4096:
        raise GuardError("Telegram 订阅地址过长")
    if subscription_url:
        try:
            parsed_subscription = urllib.parse.urlsplit(subscription_url)
            parsed_subscription.port
        except ValueError:
            raise GuardError("Telegram 订阅地址格式无效")
        if (
            parsed_subscription.scheme.lower() not in ("http", "https")
            or not parsed_subscription.hostname
        ):
            raise GuardError("Telegram 订阅地址必须是 HTTP 或 HTTPS 地址")
    subscription_nodes = telegram.get("subscription_node_urls", [])
    if not isinstance(subscription_nodes, list):
        raise GuardError("Telegram 订阅节点必须是数组")
    for index, node_url in enumerate(subscription_nodes, 1):
        if not isinstance(node_url, str) or not node_url.strip():
            raise GuardError("Telegram 第 {} 个订阅节点无效".format(index))
        if node_url.strip() not in saved_node_values:
            raise GuardError("Telegram 订阅节点必须同时保存在节点列表中")
    for field in ("subscription_last_refresh_epoch", "subscription_last_attempt_epoch"):
        try:
            timestamp = float(telegram.get(field, 0) or 0)
        except (TypeError, ValueError):
            raise GuardError("Telegram 订阅刷新时间无效")
        if timestamp < 0:
            raise GuardError("Telegram 订阅刷新时间无效")
    if mode in ("socks5", "http"):
        proxy_url = str(telegram.get("proxy_url", "")).strip()
        parsed = urllib.parse.urlsplit(proxy_url)
        allowed = ("socks5", "socks5h") if mode == "socks5" else ("http", "https")
        try:
            port = parsed.port
        except ValueError:
            port = None
        if parsed.scheme.lower() not in allowed or not parsed.hostname or not port:
            raise GuardError("Telegram {} 代理地址无效".format("SOCKS5" if mode == "socks5" else "HTTP"))
    if mode == "node":
        try:
            telegram_proxy.parse_node_link(telegram.get("node_url", ""))
        except telegram_proxy.ProxyError as exc:
            raise GuardError("Telegram 节点链接无效: {}".format(exc))
    if mode == "api_proxy":
        base_url = str(telegram.get("api_base_url", "")).strip().rstrip("/")
        parsed = urllib.parse.urlsplit(base_url)
        try:
            parsed.port
        except ValueError:
            raise GuardError("Telegram API 反向代理端口无效")
        if parsed.scheme.lower() not in ("http", "https") or not parsed.hostname:
            raise GuardError("Telegram API 反向代理地址无效")
        if parsed.scheme.lower() != "https" and parsed.hostname not in ("127.0.0.1", "localhost", "::1"):
            raise GuardError("远程 Telegram API 反向代理必须使用 HTTPS")
        if parsed.query or parsed.fragment:
            raise GuardError("Telegram API 反向代理基础地址不能包含查询参数或片段")
        if "/bot" in parsed.path.lower():
            raise GuardError("Telegram API 反向代理只填写基础地址，不要包含 /botTOKEN")


def enable_ipv4_only():
    global _IPV4_PATCHED
    if _IPV4_PATCHED:
        return
    original = socket.getaddrinfo

    def ipv4_getaddrinfo(host, port, family=0, type=0, proto=0, flags=0):
        results = original(host, port, family, type, proto, flags)
        ipv4_results = [item for item in results if item[0] == socket.AF_INET]
        return ipv4_results or results

    socket.getaddrinfo = ipv4_getaddrinfo
    _IPV4_PATCHED = True
    try:
        from aliyunsdkcore.vendored.requests.packages.urllib3.util import ssl_
        ssl_.HAS_SNI = True
    except Exception:
        pass


def _redact_request_details(text):
    """Remove signed API request details from errors shown in logs/notifications."""
    def redact_url(match):
        value = match.group(0)
        try:
            parsed = urllib.parse.urlsplit(value)
            path = parsed.path or "/"
            suffix = "?[请求参数已隐藏]" if parsed.query else ""
            return urllib.parse.urlunsplit(
                (parsed.scheme, parsed.netloc, path, "", "")
            ) + suffix
        except ValueError:
            return "[请求地址已隐藏]"

    text = re.sub(r"https?://[^\s<>\"']+", redact_url, text, flags=re.IGNORECASE)

    # urllib3 会把签名后的 query string 放在 `with url:` 后面，而不是完整 URL。
    text = re.sub(
        r"(with url:\s+)(/[^\s)]*)",
        lambda match: match.group(1)
        + ("/[请求参数已隐藏]" if "?" in match.group(2) else match.group(2)),
        text,
        flags=re.IGNORECASE,
    )

    # SSLEOFError 的原始 repr 很长，且通常伴随已签名 URL；保留服务端点和可操作结论即可。
    if "SSLEOFError" in text or "UNEXPECTED_EOF_WHILE_READING" in text:
        endpoint = re.search(
            r"(?:host=|HTTPSConnectionPool\(host=)[\'\"]?([^,\'\")]+)[\'\"]?,\s*port=(\d+)",
            text,
            flags=re.IGNORECASE,
        )
        target = "{}:{}".format(endpoint.group(1), endpoint.group(2)) if endpoint else "阿里云 API"
        return "{}：TLS/SSL 连接被对端提前关闭（可能与出口网络、代理或 IPv4/IPv6 路径有关）".format(target)

    # 其他连接池错误也不需要把完整签名请求复制到 Telegram。
    if "Max retries exceeded" in text and "ConnectionPool" in text:
        endpoint = re.search(
            r"(?:host=|ConnectionPool\(host=)[\'\"]?([^,\'\")]+)[\'\"]?,\s*port=(\d+)",
            text,
            flags=re.IGNORECASE,
        )
        target = "{}:{}".format(endpoint.group(1), endpoint.group(2)) if endpoint else "远程 API"
        return "{}：网络请求重试次数已耗尽".format(target)
    return text


def compact_error(exc, limit=500, secrets=None):
    text = " ".join(str(exc).replace("\r", " ").replace("\n", " ").split())
    for secret in secrets or []:
        secret = str(secret or "")
        if secret:
            text = text.replace(secret, "***")
    text = _redact_request_details(text)
    return text[:limit] if text else exc.__class__.__name__


def instance_log_enabled(user):
    return bool(user.get("instance_log_enabled", False))


def instance_log_path(user):
    """Return a deterministic path below the private instance log directory."""
    instance_id = str(user.get("instance_id", "") or "").strip()
    region = str(user.get("region", "") or "").strip()
    safe_id = re.sub(r"[^A-Za-z0-9._-]+", "-", instance_id)
    safe_id = safe_id.strip(".-_")[:64] or "instance"
    digest = hashlib.sha256(
        "{}\0{}".format(region, instance_id).encode("utf-8")
    ).hexdigest()[:10]
    return LOG_FILE.parent / "instances" / "{}-{}.log".format(safe_id, digest)


def _instance_log_value(value, user, limit=500):
    text = " ".join(str(value or "").replace("\r", " ").replace("\n", " ").split())
    for secret in (user.get("ak"), user.get("sk")):
        secret = str(secret or "")
        if secret:
            text = text.replace(secret, "***")
    text = re.sub(
        r"(?i)\b(?:https?|socks5h?|vless|vmess|ss|trojan|hysteria2|hy2|tuic|anytls)://[^\s；，,]+",
        "[链接已隐藏]",
        text,
    )
    text = re.sub(
        r"(?<![A-Za-z0-9_])\d{6,12}:[A-Za-z0-9_-]{20,}",
        "[Bot Token 已隐藏]",
        text,
    )
    return text[:limit] or "-"


def _instance_log_message(user, result, dry_run=False, event="周期检测"):
    traffic = result.get("traffic_gb")
    limit = result.get("limit_gb")
    if traffic is None:
        traffic_text = "无数据"
    elif limit is None:
        traffic_text = "{:.2f} GB".format(float(traffic))
    else:
        traffic_text = "{:.2f}/{:.2f} GB".format(float(traffic), float(limit))

    before = result.get("status_before") or "Unknown"
    after = result.get("status_after") or before
    status_text = str(before) if before == after else "{}->{}".format(before, after)

    if result.get("billing_checked", True) is False:
        bill_text = "未查询"
    elif not result.get("billing_enabled", False):
        bill_text = "已关闭"
    elif result.get("bill_error"):
        bill_text = "失败: {}".format(
            _instance_log_value(result.get("bill_error"), user)
        )
    elif result.get("bill_amount") is not None:
        bill_text = "{}{:.2f} {}".format(
            result.get("bill_symbol", ""),
            float(result["bill_amount"]),
            result.get("bill_currency") or "",
        ).strip()
    else:
        bill_text = "无数据"

    errors = result.get("errors", [])
    if not isinstance(errors, list):
        errors = [errors]
    errors_text = "；".join(
        _instance_log_value(value, user) for value in errors if value
    ) or "无"
    return " | ".join(
        (
            "事件={}".format(_instance_log_value(event, user, 80)),
            "实例={} ({})".format(
                _instance_log_value(result.get("name") or user.get("name"), user, 120),
                _instance_log_value(result.get("instance_id") or user.get("instance_id"), user, 120),
            ),
            "结果={}".format(_instance_log_value(result.get("level", "unknown"), user, 40)),
            "流量={}".format(traffic_text),
            "ECS={}".format(_instance_log_value(status_text, user, 120)),
            "账单={}".format(_instance_log_value(bill_text, user, 500)),
            "动作={}".format(_instance_log_value(result.get("action", "none"), user, 80)),
            "已执行={}".format("是" if result.get("action_performed") else "否"),
            "演练={}".format("是" if dry_run else "否"),
            "说明={}".format(_instance_log_value(result.get("message"), user, 500)),
            "错误={}".format(errors_text),
        )
    )


def write_instance_log(user, result, dry_run=False, event="周期检测"):
    """Write one redacted result line when per-instance logging is enabled."""
    if not instance_log_enabled(user):
        return False
    path = instance_log_path(user)
    try:
        with _INSTANCE_LOG_LOCK:
            path.parent.mkdir(parents=True, exist_ok=True)
            os.chmod(str(path.parent), 0o700)
            handler = TimedRotatingFileHandler(
                str(path),
                when="midnight",
                interval=1,
                backupCount=14,
                encoding="utf-8",
                delay=True,
            )
            try:
                handler.setFormatter(
                    logging.Formatter("%(asctime)s - %(levelname)s - %(message)s")
                )
                level = {
                    "error": logging.ERROR,
                    "warning": logging.WARNING,
                    "action": logging.INFO,
                    "paused": logging.INFO,
                }.get(result.get("level"), logging.INFO)
                record = logging.LogRecord(
                    "aliyun_guard.instance",
                    level,
                    __file__,
                    0,
                    _instance_log_message(user, result, dry_run=dry_run, event=event),
                    (),
                    None,
                )
                handler.handle(record)
            finally:
                handler.close()
            os.chmod(str(path), 0o600)
        return True
    except Exception as exc:
        LOGGER.error(
            "[%s] 独立日志写入失败: %s",
            user.get("name") or user.get("instance_id") or "未命名",
            compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
        )
        return False


def require_sdk():
    if SDK_IMPORT_ERROR is not None:
        raise GuardError("阿里云 SDK 未安装: {}".format(SDK_IMPORT_ERROR))


def configure_aliyun_request(
    request,
    connect_timeout_seconds=ALIYUN_API_CONNECT_TIMEOUT_SECONDS,
    read_timeout_seconds=ALIYUN_API_READ_TIMEOUT_SECONDS,
):
    """Apply bounded network settings to an individual API request."""
    request.set_connect_timeout(int(connect_timeout_seconds))
    request.set_read_timeout(int(read_timeout_seconds))
    return request


def format_duration(seconds):
    """Render long cycle durations in a form that is easy to scan."""
    try:
        seconds = max(0.0, float(seconds))
    except (TypeError, ValueError):
        return "未知"
    if seconds < 60:
        return "{:.1f} 秒".format(seconds)
    minutes, remainder = divmod(seconds, 60)
    if minutes < 60:
        return "{} 分 {:.1f} 秒".format(int(minutes), remainder)
    hours, minutes = divmod(int(minutes), 60)
    return "{} 小时 {} 分 {:.1f} 秒".format(hours, minutes, remainder)


def make_client(user, region=None):
    require_sdk()
    return AcsClient(
        str(user["ak"]).strip(),
        str(user["sk"]).strip(),
        region or str(user["region"]).strip(),
        # CommonRequest 转换后不会把其超时字段完整传递到底层请求；
        # 在客户端层同时设置超时，并关闭 SDK 的隐式重试，确保单轮有界。
        auto_retry=False,
        connect_timeout=ALIYUN_API_CONNECT_TIMEOUT_SECONDS,
        timeout=ALIYUN_API_READ_TIMEOUT_SECONDS,
    )


def is_retryable_aliyun_network_error(exc):
    """Identify transport failures that are likely to succeed on a fresh request."""
    pending = [exc]
    seen = set()
    markers = (
        "connection aborted",
        "connection reset",
        "connection reset by peer",
        "connection refused",
        "connection broken",
        "remote end closed connection",
        "unexpected_eof_while_reading",
        "ssleoferror",
        "read timed out",
        "connect timeout",
        "connection timed out",
        "timed out",
    )
    while pending:
        current = pending.pop(0)
        if not isinstance(current, BaseException) or id(current) in seen:
            continue
        seen.add(id(current))
        if isinstance(current, (ConnectionError, TimeoutError, socket.timeout)):
            return True
        text = str(current).lower()
        if any(marker in text for marker in markers):
            return True
        pending.extend(
            nested
            for nested in (
                getattr(current, "__cause__", None),
                getattr(current, "__context__", None),
            )
            if isinstance(nested, BaseException)
        )
        pending.extend(
            nested
            for nested in getattr(current, "args", ())
            if isinstance(nested, BaseException)
        )
    return False


def get_billing_config(user):
    configured = user.get("billing")
    if isinstance(configured, dict):
        return deep_merge(DEFAULT_BILLING, configured)
    # Compatible with the field names used by the referenced project.
    endpoint = str(user.get("bill_endpoint", DEFAULT_BILLING["endpoint"]) or DEFAULT_BILLING["endpoint"])
    international = endpoint != "business.aliyuncs.com"
    legacy = {
        "enabled": bool(user.get("billing_enabled", True)),
        "site": "international" if international else "china",
        "endpoint": endpoint,
        "region": "ap-southeast-1" if international else "cn-hangzhou",
        "currency_code": "USD" if international else "CNY",
        "currency_symbol": str(user.get("currency", "$" if international else "¥")),
    }
    return deep_merge(DEFAULT_BILLING, legacy)


def normalize_schedule_time(value, field_name="时间"):
    text = str(value or "").strip()
    if len(text) != 5 or text[2] != ":" or not (text[:2] + text[3:]).isdigit():
        raise GuardError("{}必须使用 HH:MM 格式，例如 08:30".format(field_name))
    hour = int(text[:2])
    minute = int(text[3:])
    if hour > 23 or minute > 59:
        raise GuardError("{}超出有效范围".format(field_name))
    return "{:02d}:{:02d}".format(hour, minute)


def normalize_stop_mode(value):
    """Normalize and validate one stop mode value."""
    mode = str(value or "").strip()
    if mode and mode not in STOP_MODES:
        raise GuardError(
            "停机模式必须为 KeepCharging（普通停机）或 StopCharging（节省停机）"
        )
    return mode or DEFAULT_STOP_MODE


def get_stop_mode(user, config=None):
    """Return the effective stop mode for a user: instance override, then global default."""
    if isinstance(user, dict) and str(user.get("stop_mode", "") or "").strip():
        return normalize_stop_mode(user.get("stop_mode"))
    if isinstance(config, dict) and str(config.get("stop_mode", "") or "").strip():
        return normalize_stop_mode(config.get("stop_mode"))
    return DEFAULT_STOP_MODE


def get_schedule_config(user):
    configured = user.get("schedule")
    if not isinstance(configured, dict):
        configured = {}
    schedule = deep_merge(DEFAULT_SCHEDULE, configured)
    schedule["enabled"] = bool(schedule.get("enabled", False))
    if schedule["enabled"]:
        schedule["start_time"] = normalize_schedule_time(
            schedule.get("start_time"), "开机时间"
        )
        schedule["stop_time"] = normalize_schedule_time(
            schedule.get("stop_time"), "关机时间"
        )
    return schedule


def schedule_target(user, now=None):
    """Return the desired ECS state for the current daily schedule."""
    schedule = get_schedule_config(user)
    if not schedule["enabled"]:
        return None
    now = now or dt.datetime.now().astimezone()
    current = now.hour * 60 + now.minute
    start = int(schedule["start_time"][:2]) * 60 + int(schedule["start_time"][3:])
    stop = int(schedule["stop_time"][:2]) * 60 + int(schedule["stop_time"][3:])
    if start < stop:
        running = start <= current < stop
    else:
        running = current >= start or current < stop
    return "running" if running else "stopped"


def schedule_signature(user):
    schedule = get_schedule_config(user)
    if not schedule["enabled"]:
        return "disabled"
    return "{}|{}".format(schedule["start_time"], schedule["stop_time"])


def schedule_transition(user, previous_instance, now=None):
    if user.get("paused") or not get_schedule_config(user)["enabled"]:
        return None
    if not isinstance(previous_instance, dict):
        previous_instance = {}
    target = schedule_target(user, now)
    if (
        previous_instance.get("schedule_signature") != schedule_signature(user)
        or previous_instance.get("schedule_target") != target
    ):
        return "start" if target == "running" else "stop"
    return None


def has_due_schedule(config, state, now=None):
    now = now or dt.datetime.now().astimezone()
    previous = state.get("instances", {})
    if not isinstance(previous, dict):
        previous = {}
    for user in config.get("users", []):
        instance_id = str(user.get("instance_id", ""))
        if schedule_transition(user, previous.get(instance_id, {}), now):
            return True
    return False


def next_schedule_event(user, now=None):
    schedule = get_schedule_config(user)
    if not schedule["enabled"]:
        return None
    now = now or dt.datetime.now().astimezone()
    events = []
    for action, value in (("start", schedule["start_time"]), ("stop", schedule["stop_time"])):
        candidate = now.replace(
            hour=int(value[:2]), minute=int(value[3:]), second=0, microsecond=0
        )
        if candidate <= now:
            candidate += dt.timedelta(days=1)
        events.append((candidate, action))
    return min(events, key=lambda item: item[0])


def normalize_bill_items(data):
    items = data.get("Data", {}).get("Items", []) if isinstance(data, dict) else []
    if isinstance(items, dict):
        items = items.get("Item", [])
    if isinstance(items, dict):
        items = [items]
    if not isinstance(items, list):
        raise GuardError("BSS 返回的 Data.Items 格式无法识别")
    return [item for item in items if isinstance(item, dict)]


def query_instance_bill(user):
    require_sdk()
    billing = get_billing_config(user)
    if not billing.get("enabled", True):
        return None, None
    response = None
    for attempt in range(1, CDT_REQUEST_ATTEMPTS + 1):
        request = CommonRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_method("POST")
        request.set_domain(str(billing["endpoint"]).strip())
        request.set_version("2017-12-14")
        request.set_action_name("DescribeInstanceBill")
        configure_aliyun_request(request)
        request.add_query_param("BillingCycle", dt.datetime.now().strftime("%Y-%m"))
        request.add_query_param("InstanceID", str(user["instance_id"]).strip())
        request.add_query_param("ProductCode", "ecs")
        request.add_query_param("PageNum", "1")
        request.add_query_param("PageSize", "300")
        try:
            response = make_client(
                user, str(billing["region"]).strip()
            ).do_action_with_exception(request)
            break
        except Exception as exc:
            if attempt >= CDT_REQUEST_ATTEMPTS or not is_retryable_aliyun_network_error(exc):
                raise
            delay = CDT_RETRY_BACKOFF_SECONDS[attempt - 1]
            LOGGER.warning(
                "[BSS] 账单查询网络失败，将在 %s 秒后重试（第 %s/%s 次）: %s",
                delay,
                attempt + 1,
                CDT_REQUEST_ATTEMPTS,
                compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            )
            time.sleep(delay)
    data = json.loads(response.decode("utf-8"))
    if data.get("Success") is False:
        raise GuardError(
            "{}: {}".format(data.get("Code", "BSSRequestFailed"), data.get("Message", "请求失败"))
        )
    if "Data" not in data:
        raise GuardError("BSS 返回缺少 Data 字段")
    items = normalize_bill_items(data)
    amount = sum(float(item.get("PretaxAmount", 0) or 0) for item in items)
    currency = str(data.get("Data", {}).get("Currency", "") or "")
    if not currency:
        for item in items:
            if item.get("Currency"):
                currency = str(item["Currency"])
                break
    return amount, currency or str(billing.get("currency_code", ""))


def billing_cache_key(user, now=None):
    billing = get_billing_config(user)
    now = now or dt.datetime.now().astimezone()
    material = "\0".join(
        (
            str(user.get("ak", "") or "").strip(),
            str(user.get("sk", "") or "").strip(),
            str(user.get("instance_id", "") or "").strip(),
            str(billing.get("endpoint", "") or "").strip(),
            str(billing.get("region", "") or "").strip(),
            now.strftime("%Y-%m"),
        )
    )
    return hashlib.sha256(material.encode("utf-8")).hexdigest()


def billing_cache_entries(state):
    if not isinstance(state, dict):
        return {}
    cache = state.get("billing_cache")
    if not isinstance(cache, dict):
        cache = {}
        state["billing_cache"] = cache
    return cache


def query_instance_bill_cached(
    user,
    state,
    cache_seconds=3600,
    now=None,
    force_refresh=False,
):
    now = now or dt.datetime.now().astimezone()
    cache = billing_cache_entries(state)
    key = billing_cache_key(user, now)
    cached = cache.get(key)
    if isinstance(cached, dict) and not force_refresh and int(cache_seconds) > 0:
        try:
            next_refresh_at = dt.datetime.fromisoformat(
                str(cached.get("next_refresh_at") or cached["checked_at"])
            )
        except (KeyError, TypeError, ValueError):
            next_refresh_at = None
        if next_refresh_at is not None and now < next_refresh_at:
            return (
                cached.get("amount"),
                str(cached.get("currency", "") or ""),
                str(cached.get("checked_at", "") or ""),
                True,
                None,
            )
    try:
        amount, currency = query_instance_bill(user)
    except Exception as exc:
        if isinstance(cached, dict) and cached.get("checked_at"):
            cached["next_refresh_at"] = (
                now + dt.timedelta(seconds=min(int(cache_seconds), 900))
            ).isoformat(timespec="seconds")
            return (
                cached.get("amount"),
                str(cached.get("currency", "") or ""),
                str(cached.get("checked_at", "") or ""),
                True,
                exc,
            )
        raise
    checked_at = now.isoformat(timespec="seconds")
    cache[key] = {
        "amount": amount,
        "currency": currency,
        "checked_at": checked_at,
        "next_refresh_at": (
            now + dt.timedelta(seconds=int(cache_seconds))
        ).isoformat(timespec="seconds"),
        "instance_id": str(user.get("instance_id", "") or ""),
        "billing_cycle": now.strftime("%Y-%m"),
    }
    for old_key, old_value in list(cache.items()):
        if old_key != key and (
            not isinstance(old_value, dict)
            or old_value.get("billing_cycle") not in (None, now.strftime("%Y-%m"))
        ):
            cache.pop(old_key, None)
    if len(cache) > 1024:
        retained = sorted(
            cache.items(),
            key=lambda item: str(item[1].get("checked_at", ""))
            if isinstance(item[1], dict)
            else "",
            reverse=True,
        )[:512]
        cache.clear()
        cache.update(retained)
    return amount, currency, checked_at, False, None


def query_cdt_traffic_gb(user):
    require_sdk()
    response = None
    for attempt in range(1, CDT_REQUEST_ATTEMPTS + 1):
        request = CommonRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_method("POST")
        request.set_domain("cdt.aliyuncs.com")
        request.set_version("2021-08-13")
        request.set_action_name("ListCdtInternetTraffic")
        configure_aliyun_request(request)
        try:
            response = make_client(
                user, "cn-hangzhou"
            ).do_action_with_exception(request)
            break
        except Exception as exc:
            if attempt >= CDT_REQUEST_ATTEMPTS or not is_retryable_aliyun_network_error(exc):
                raise
            delay = CDT_RETRY_BACKOFF_SECONDS[attempt - 1]
            LOGGER.warning(
                "[CDT] 流量查询网络失败，将在 %s 秒后重试（第 %s/%s 次）: %s",
                delay,
                attempt + 1,
                CDT_REQUEST_ATTEMPTS,
                compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            )
            time.sleep(delay)
    data = json.loads(response.decode("utf-8"))
    details = data.get("TrafficDetails", [])
    total_bytes = sum(float(item.get("Traffic", 0) or 0) for item in details)
    return total_bytes / (1024.0 ** 3)


def cdt_account_cache_key(user):
    """Return an in-memory fingerprint for one configured credential pair."""
    credentials = "{}\0{}".format(
        str(user.get("ak", "") or "").strip(),
        str(user.get("sk", "") or "").strip(),
    )
    return hashlib.sha256(credentials.encode("utf-8")).digest()


def query_cdt_traffic_gb_for_cycle(user, cycle_cache=None):
    """Reuse one account-level CDT result within a single monitoring cycle."""
    if cycle_cache is None:
        return query_cdt_traffic_gb(user)

    cache_key = cdt_account_cache_key(user)
    if cache_key not in cycle_cache:
        try:
            cycle_cache[cache_key] = (query_cdt_traffic_gb(user), None)
        except Exception as exc:
            cycle_cache[cache_key] = (None, exc)

    traffic_gb, error = cycle_cache[cache_key]
    if error is not None:
        raise error
    return traffic_gb


def retry_aliyun_call(user, label, func):
    """Run one Aliyun API call, retrying transient transport failures."""
    for attempt in range(1, CDT_REQUEST_ATTEMPTS + 1):
        try:
            return func()
        except Exception as exc:
            if attempt >= CDT_REQUEST_ATTEMPTS or not is_retryable_aliyun_network_error(exc):
                raise
            delay = CDT_RETRY_BACKOFF_SECONDS[attempt - 1]
            LOGGER.warning(
                "[%s] 网络失败，将在 %s 秒后重试（第 %s/%s 次）: %s",
                label,
                delay,
                attempt + 1,
                CDT_REQUEST_ATTEMPTS,
                compact_error(exc, secrets=(user.get("ak"), user.get("sk"))),
            )
            time.sleep(delay)


def query_instance_status(user):
    require_sdk()

    def _request():
        request = DescribeInstancesRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_InstanceIds(json.dumps([str(user["instance_id"]).strip()]))
        configure_aliyun_request(request)
        return make_client(user).do_action_with_exception(request)

    response = retry_aliyun_call(user, "ECS", _request)
    data = json.loads(response.decode("utf-8"))
    instances = data.get("Instances", {}).get("Instance", [])
    if not instances:
        raise GuardError("区域 {} 中未找到实例 {}".format(user["region"], user["instance_id"]))
    return str(instances[0].get("Status", "Unknown"))


def ecs_status_group_key(user):
    credentials = "{}\0{}".format(
        str(user.get("ak", "") or "").strip(),
        str(user.get("sk", "") or "").strip(),
    )
    return (
        hashlib.sha256(credentials.encode("utf-8")).digest(),
        str(user.get("region", "") or "").strip(),
    )


def ecs_status_cache_key(user):
    group_key = ecs_status_group_key(user)
    return group_key + (str(user.get("instance_id", "") or "").strip(),)


def query_instance_statuses(users):
    users = list(users or [])
    if not users:
        return {}
    require_sdk()

    def _request():
        request = DescribeInstancesRequest()
        request.set_protocol_type("https")
        request.set_accept_format("json")
        request.set_InstanceIds(
            json.dumps([str(user.get("instance_id", "") or "").strip() for user in users])
        )
        request.set_PageSize(min(100, len(users)))
        configure_aliyun_request(request)
        return make_client(users[0]).do_action_with_exception(request)

    response = retry_aliyun_call(users[0], "ECS", _request)
    data = json.loads(response.decode("utf-8"))
    instances = data.get("Instances", {}).get("Instance", [])
    if not isinstance(instances, list):
        raise GuardError("ECS 返回实例列表格式无法识别")
    return {
        str(item.get("InstanceId", "")): str(item.get("Status", "Unknown"))
        for item in instances
        if isinstance(item, dict) and item.get("InstanceId")
    }


def _prefetch_instance_status_batch(batch, results, budget=None):
    if budget is None:
        budget = {"remaining": MAX_ECS_STATUS_BATCH_CALLS, "last_error": None}
    if budget["remaining"] <= 0:
        error = budget.get("last_error") or GuardError(
            "ECS 批量查询失败次数过多，本轮停止继续拆分"
        )
        for user in batch:
            results[ecs_status_cache_key(user)] = (None, error)
        return
    budget["remaining"] -= 1
    try:
        statuses = query_instance_statuses(batch)
    except Exception as exc:
        budget["last_error"] = exc
        if len(batch) == 1:
            results[ecs_status_cache_key(batch[0])] = (None, exc)
            return
        midpoint = len(batch) // 2
        _prefetch_instance_status_batch(batch[:midpoint], results, budget)
        _prefetch_instance_status_batch(batch[midpoint:], results, budget)
        return

    for user in batch:
        instance_id = str(user.get("instance_id", "") or "").strip()
        if instance_id in statuses:
            results[ecs_status_cache_key(user)] = (statuses[instance_id], None)
            continue
        try:
            results[ecs_status_cache_key(user)] = (query_instance_status(user), None)
        except Exception as exc:
            results[ecs_status_cache_key(user)] = (None, exc)


def prefetch_instance_statuses(users):
    groups = {}
    for user in users or []:
        if user.get("paused"):
            continue
        groups.setdefault(ecs_status_group_key(user), []).append(user)
    results = {}
    if SDK_IMPORT_ERROR is not None:
        for user in users or []:
            if user.get("paused"):
                continue
            try:
                results[ecs_status_cache_key(user)] = (
                    query_instance_status(user),
                    None,
                )
            except Exception as exc:
                results[ecs_status_cache_key(user)] = (None, exc)
        return results
    for group in groups.values():
        for offset in range(0, len(group), 100):
            batch = group[offset : offset + 100]
            _prefetch_instance_status_batch(batch, results)
    return results


def _instance_tags(instance):
    raw = instance.get("Tags", {}).get("Tag", []) if isinstance(instance, dict) else []
    if isinstance(raw, dict):
        raw = [raw]
    if not isinstance(raw, list):
        raw = []
    return {
        str(item.get("TagKey", "")): str(item.get("TagValue", ""))
        for item in raw
        if isinstance(item, dict) and str(item.get("TagKey", ""))
    }


def discover_ecs_regions(ak, sk):
    require_sdk()
    access_key = str(ak or "").strip()
    secret_key = str(sk or "").strip()
    if not access_key or not secret_key:
        raise GuardError("AccessKey ID 和 AccessKey Secret 不能为空")
    request = CommonRequest()
    request.set_protocol_type("https")
    request.set_accept_format("json")
    request.set_method("POST")
    request.set_domain("ecs.aliyuncs.com")
    request.set_version("2014-05-26")
    request.set_action_name("DescribeRegions")
    configure_aliyun_request(request)
    credentials = {"ak": access_key, "sk": secret_key}
    response = make_client(credentials, "cn-hangzhou").do_action_with_exception(request)
    data = json.loads(response.decode("utf-8"))
    regions = data.get("Regions", {}).get("Region", [])
    if isinstance(regions, dict):
        regions = [regions]
    if not isinstance(regions, list):
        raise GuardError("ECS 返回 Region 列表格式无法识别")
    result = []
    for item in regions:
        region = str(item.get("RegionId", "") if isinstance(item, dict) else "").strip()
        if region and region not in result:
            result.append(region)
    return result


def discover_ecs_instances(ak, sk, regions, tag_key="", tag_value=""):
    require_sdk()
    access_key = str(ak or "").strip()
    secret_key = str(sk or "").strip()
    if not access_key or not secret_key:
        raise GuardError("AccessKey ID 和 AccessKey Secret 不能为空")
    region_values = []
    for value in regions if isinstance(regions, (list, tuple)) else [regions]:
        region = str(value or "").strip()
        if region and region not in region_values:
            region_values.append(region)
    if not region_values:
        raise GuardError("至少需要一个 Region ID")
    if len(region_values) > 50:
        raise GuardError("一次最多扫描 50 个 Region")
    tag_key = str(tag_key or "").strip()
    tag_value = str(tag_value or "").strip()
    results = []
    errors = []
    credentials = {"ak": access_key, "sk": secret_key}
    for region in region_values:
        try:
            page = 1
            while page <= 100:
                request = DescribeInstancesRequest()
                request.set_protocol_type("https")
                request.set_accept_format("json")
                request.set_PageNumber(page)
                request.set_PageSize(100)
                configure_aliyun_request(request, read_timeout_seconds=20)
                response = make_client(credentials, region).do_action_with_exception(request)
                data = json.loads(response.decode("utf-8"))
                instances = data.get("Instances", {}).get("Instance", [])
                if isinstance(instances, dict):
                    instances = [instances]
                if not isinstance(instances, list):
                    raise GuardError("ECS 返回实例列表格式无法识别")
                for instance in instances:
                    if not isinstance(instance, dict):
                        continue
                    tags = _instance_tags(instance)
                    if tag_key and tag_key not in tags:
                        continue
                    if tag_key and tag_value and tags.get(tag_key) != tag_value:
                        continue
                    instance_id = str(instance.get("InstanceId", "")).strip()
                    if not instance_id:
                        continue
                    results.append(
                        {
                            "region": region,
                            "instance_id": instance_id,
                            "name": str(instance.get("InstanceName", "") or instance_id),
                            "status": str(instance.get("Status", "Unknown")),
                            "zone_id": str(instance.get("ZoneId", "")),
                            "instance_type": str(instance.get("InstanceType", "")),
                            "public_ip": str(
                                (instance.get("PublicIpAddress", {}).get("IpAddress", []) or [""])[0]
                            ),
                            "tags": tags,
                        }
                    )
                total = int(data.get("TotalCount", len(instances)) or 0)
                if page * 100 >= total or not instances:
                    break
                page += 1
        except Exception as exc:
            errors.append(
                {
                    "region": region,
                    "error": compact_error(exc, secrets=(access_key, secret_key)),
                }
            )
    return {"instances": results, "errors": errors, "regions": region_values}


def start_instance(user):
    require_sdk()
    request = StartInstanceRequest()
    request.set_protocol_type("https")
    request.set_accept_format("json")
    request.set_InstanceId(str(user["instance_id"]).strip())
    configure_aliyun_request(request)
    make_client(user).do_action_with_exception(request)


def stop_instance(user, stop_mode=None):
    require_sdk()
    request = StopInstanceRequest()
    request.set_protocol_type("https")
    request.set_accept_format("json")
    request.set_InstanceId(str(user["instance_id"]).strip())
    effective_mode = normalize_stop_mode(stop_mode)
    if effective_mode != DEFAULT_STOP_MODE:
        request.set_StoppedMode(effective_mode)
    configure_aliyun_request(request)
    make_client(user).do_action_with_exception(request)


def validate_user_connection(user, force_ipv4=True):
    if force_ipv4:
        enable_ipv4_only()
    result = {
        "ok": False,
        "traffic_gb": None,
        "status": None,
        "bill_amount": None,
        "bill_currency": None,
        "billing_enabled": bool(get_billing_config(user).get("enabled", True)),
        "errors": [],
    }
    try:
        result["traffic_gb"] = query_cdt_traffic_gb(user)
    except Exception as exc:
        result["errors"].append(
            "CDT 流量查询失败: {}".format(compact_error(exc, secrets=(user.get("ak"), user.get("sk"))))
        )
    try:
        result["status"] = query_instance_status(user)
    except Exception as exc:
        result["errors"].append(
            "ECS 实例查询失败: {}".format(compact_error(exc, secrets=(user.get("ak"), user.get("sk"))))
        )
    if result["billing_enabled"]:
        try:
            result["bill_amount"], result["bill_currency"] = query_instance_bill(user)
        except Exception as exc:
            result["errors"].append(
                "BSS 账单查询失败: {}".format(
                    compact_error(exc, secrets=(user.get("ak"), user.get("sk")))
                )
            )
    result["ok"] = not result["errors"]
    return result


def telegram_secrets(config):
    secrets = []
    for field in ("bot_token", "proxy_url", "api_base_url", "subscription_url"):
        value = str(config.get(field, "") or "").strip()
        if value:
            secrets.append(value)
    proxy_url = str(config.get("proxy_url", "") or "").strip()
    if proxy_url:
        try:
            parsed = urllib.parse.urlsplit(proxy_url)
            secrets.extend(
                value for value in (parsed.username, parsed.password) if value
            )
        except ValueError:
            pass
    for node_url in telegram_node_urls(config):
        secrets.append(node_url)
        try:
            outbound = telegram_proxy.parse_node_link(node_url)
            secrets.extend(
                str(outbound[field]) for field in ("uuid", "password")
                if outbound.get(field)
            )
        except telegram_proxy.ProxyError:
            pass
    return tuple(dict.fromkeys(secrets))


def telegram_connection(config):
    validate_telegram_config(config)
    mode = str(config.get("connection_mode", "direct") or "direct").strip().lower()
    if mode != "node":
        telegram_proxy.stop_node_proxy()
    base_url = "https://api.telegram.org"
    proxies = None
    if mode in ("socks5", "http"):
        proxy_url = str(config.get("proxy_url", "")).strip()
        proxies = {"http": proxy_url, "https": proxy_url}
    elif mode == "node":
        try:
            proxy_url = telegram_proxy.ensure_node_proxy(config.get("node_url", ""))
        except telegram_proxy.ProxyError as exc:
            detail = compact_error(exc, secrets=telegram_secrets(config))
            raise GuardError("Telegram 节点代理失败: {}".format(detail)) from exc
        proxies = {"http": proxy_url, "https": proxy_url}
    elif mode == "api_proxy":
        base_url = str(config.get("api_base_url", "")).strip().rstrip("/")
    return base_url, proxies


def _safe_connection_endpoint(value):
    try:
        parsed = urllib.parse.urlsplit(str(value or ""))
        host = parsed.hostname or ""
        if ":" in host:
            host = "[{}]".format(host)
        if parsed.port:
            return "{}:{}".format(host, parsed.port)
        return host
    except ValueError:
        return "地址无效"


def telegram_connection_description(config):
    mode = str(config.get("connection_mode", "direct") or "direct").strip().lower()
    if mode == "socks5":
        return "SOCKS5 代理（{}）".format(
            _safe_connection_endpoint(config.get("proxy_url"))
        )
    if mode == "http":
        return "HTTP/HTTPS 代理（{}）".format(
            _safe_connection_endpoint(config.get("proxy_url"))
        )
    if mode == "node":
        try:
            return telegram_proxy.describe_node_link(config.get("node_url", ""))
        except telegram_proxy.ProxyError:
            return "节点代理（配置无效）"
    if mode == "api_proxy":
        return "Telegram API 反向代理（{}）".format(
            _safe_connection_endpoint(config.get("api_base_url"))
        )
    return "直连"


def append_telegram_connection_notice(telegram, text):
    mode = str(telegram.get("connection_mode", "direct") or "direct").strip().lower()
    text = str(text or "").rstrip()
    if mode == "direct":
        return text
    return "{}\n\nTelegram 连接：{}".format(
        text,
        telegram_connection_description(telegram),
    )


def _telegram_post(url, data, timeout, proxies):
    if REQUESTS_IMPORT_ERROR is not None:
        raise GuardError("Telegram HTTP 依赖未安装: {}".format(REQUESTS_IMPORT_ERROR))
    connection_key = (
        urllib.parse.urlsplit(url).scheme,
        urllib.parse.urlsplit(url).netloc,
        repr(proxies),
    )
    session = getattr(_TELEGRAM_LOCAL, "session", None)
    if getattr(_TELEGRAM_LOCAL, "connection_key", None) != connection_key:
        close_telegram_session()
        session = None
    if session is None:
        session = requests.Session()
        session.trust_env = False
        _TELEGRAM_LOCAL.session = session
        _TELEGRAM_LOCAL.connection_key = connection_key
    return session.post(url, data=data, timeout=timeout, proxies=proxies)


def close_telegram_session():
    session = getattr(_TELEGRAM_LOCAL, "session", None)
    if session is not None:
        try:
            session.close()
        finally:
            delattr(_TELEGRAM_LOCAL, "session")
    if hasattr(_TELEGRAM_LOCAL, "connection_key"):
        delattr(_TELEGRAM_LOCAL, "connection_key")


def telegram_api(config, method, data=None, request_timeout=None):
    token = str(config.get("bot_token", "")).strip()
    if not token:
        raise GuardError("Telegram Bot Token 未配置")
    timeout = max(
        3,
        int(
            request_timeout
            if request_timeout is not None
            else config.get("timeout_seconds", 12)
        ),
    )
    retries = max(1, min(5, int(config.get("retries", 3))))
    base_url, proxies = telegram_connection(config)
    url = "{}/bot{}/{}".format(base_url, token, method)
    secrets = telegram_secrets(config)
    body = ""
    for attempt in range(1, retries + 1):
        try:
            response = _telegram_post(url, data or {}, timeout, proxies)
            body = response.text
            if response.status_code >= 400:
                if response.status_code not in (429, 500, 502, 503, 504) or attempt >= retries:
                    raise GuardError(
                        "Telegram HTTP {}: {}".format(response.status_code, body[:300])
                    )
                delay = min(2 ** attempt, 8)
                if response.status_code == 429:
                    retry_after = None
                    try:
                        retry_after = response.headers.get("Retry-After")
                    except Exception:
                        pass
                    if not retry_after:
                        try:
                            retry_after = (
                                json.loads(body).get("parameters", {}).get(
                                    "retry_after"
                                )
                            )
                        except (AttributeError, TypeError, ValueError):
                            retry_after = None
                    try:
                        delay = max(1, min(60, int(float(retry_after))))
                    except (TypeError, ValueError):
                        pass
                time.sleep(delay)
                continue
            break
        except GuardError:
            raise
        except Exception as exc:
            if attempt >= retries:
                raise GuardError(
                    "Telegram 网络请求失败（已重试 {} 次）: {}".format(
                        retries, compact_error(exc, secrets=secrets)
                    )
                )
            time.sleep(min(2 ** attempt, 8))
    try:
        result = json.loads(body)
    except ValueError:
        raise GuardError("Telegram 返回了无效 JSON")
    if not result.get("ok"):
        raise GuardError("Telegram API 拒绝请求: {}".format(result.get("description", body[:300])))
    return result.get("result")


def split_message(text, limit=3900):
    chunks = []
    current = []
    current_size = 0
    for line in text.splitlines(True):
        if len(line) > limit:
            if current:
                chunks.append("".join(current).rstrip())
                current = []
                current_size = 0
            for offset in range(0, len(line), limit):
                chunks.append(line[offset:offset + limit].rstrip())
            continue
        if current and current_size + len(line) > limit:
            chunks.append("".join(current).rstrip())
            current = []
            current_size = 0
        current.append(line)
        current_size += len(line)
    if current:
        chunks.append("".join(current).rstrip())
    return chunks or [""]


def send_telegram_message(telegram, text):
    chat_id = str(telegram.get("chat_id", "")).strip()
    if not chat_id:
        raise GuardError("Telegram Chat ID 未配置")
    text = append_telegram_connection_notice(telegram, text)
    results = []
    for chunk in split_message(text):
        results.append(telegram_api(telegram, "sendMessage", {"chat_id": chat_id, "text": chunk}))
    return results


def _subscription_timestamp(telegram, field):
    try:
        return max(0.0, float(telegram.get(field, 0) or 0))
    except (TypeError, ValueError):
        return 0.0


def telegram_subscription_refresh_due(telegram, now=None):
    now = time.time() if now is None else float(now)
    if not str(telegram.get("subscription_url", "") or "").strip():
        return False
    last_refresh = _subscription_timestamp(telegram, "subscription_last_refresh_epoch")
    last_attempt = _subscription_timestamp(telegram, "subscription_last_attempt_epoch")
    return (
        now - last_refresh >= SUBSCRIPTION_REFRESH_SECONDS
        and now - last_attempt >= SUBSCRIPTION_RETRY_SECONDS
    )


def _subscription_node_reachable(
    telegram, node_url, force_ipv4=True, log_failure=True
):
    candidate = json.loads(json.dumps(telegram, ensure_ascii=False))
    candidate["node_url"] = node_url
    candidate["connection_mode"] = "node"
    candidate["timeout_seconds"] = min(
        8, max(3, int(candidate.get("timeout_seconds", 12)))
    )
    candidate["retries"] = 1
    try:
        validate_telegram_config(candidate)
        if force_ipv4:
            enable_ipv4_only()
        telegram_api(
            candidate,
            "getMe",
            request_timeout=int(candidate["timeout_seconds"]),
        )
        return True
    except Exception as exc:
        if log_failure:
            LOGGER.info(
                "Telegram subscription node check failed: %s",
                compact_error(exc, secrets=telegram_secrets(candidate)),
            )
        telegram_proxy.stop_node_proxy()
        return False


def refresh_telegram_subscription_if_due(now=None):
    """Refresh a saved subscription at most once per seven days.

    Network and node checks run outside the config lock. The subscription URL is
    checked again before saving so a concurrent settings update is never replaced.
    """
    now = time.time() if now is None else float(now)
    with config_lock():
        config = load_config()
        telegram = config.get("telegram", {})
        if not telegram_subscription_refresh_due(telegram, now):
            return {"attempted": False, "updated": False}
        subscription_url = str(telegram.get("subscription_url", "") or "").strip()
        telegram["subscription_last_attempt_epoch"] = now
        validate_config(config)
        atomic_write_json(CONFIG_FILE, config, mode=0o600)
        snapshot = json.loads(json.dumps(telegram, ensure_ascii=False))
        force_ipv4 = bool(config.get("force_ipv4", True))

    try:
        subscription_nodes = telegram_proxy.fetch_subscription_nodes(subscription_url)
    except Exception as exc:
        LOGGER.warning(
            "Telegram subscription refresh download failed: %s",
            compact_error(exc, secrets=telegram_secrets(snapshot)),
        )
        return {"attempted": True, "updated": False, "downloaded": False}

    selected_node = None
    failed_checks = 0
    for node_url in subscription_nodes:
        if _subscription_node_reachable(
            snapshot,
            node_url,
            force_ipv4,
            log_failure=failed_checks < SUBSCRIPTION_NODE_FAILURE_LOG_LIMIT,
        ):
            selected_node = node_url
            break
        failed_checks += 1
    omitted_failures = max(
        0, failed_checks - SUBSCRIPTION_NODE_FAILURE_LOG_LIMIT
    )
    if omitted_failures:
        LOGGER.info(
            "Telegram subscription node check failed for %d additional nodes; "
            "individual errors omitted",
            omitted_failures,
        )

    with config_lock():
        current_config = load_config()
        current = current_config.get("telegram", {})
        if str(current.get("subscription_url", "") or "").strip() != subscription_url:
            return {"attempted": True, "updated": False, "source_changed": True}
        set_telegram_subscription_nodes(current, subscription_url, subscription_nodes)
        current["subscription_last_attempt_epoch"] = now
        current["subscription_last_refresh_epoch"] = now
        if selected_node:
            current["node_url"] = selected_node
            current["connection_mode"] = "node"
        else:
            current["connection_mode"] = "direct"
            telegram_proxy.stop_node_proxy()
        current_config["telegram"] = current
        validate_config(current_config)
        atomic_write_json(CONFIG_FILE, current_config, mode=0o600)
        saved_telegram = json.loads(json.dumps(current, ensure_ascii=False))

    if selected_node:
        LOGGER.info(
            "Telegram subscription refreshed: %d nodes, selected one available node",
            len(subscription_nodes),
        )
        return {
            "attempted": True,
            "updated": True,
            "subscription_nodes": len(subscription_nodes),
            "selected": True,
        }

    notification_sent = False
    try:
        send_telegram_message(
            saved_telegram,
            "Telegram 节点订阅降级通知\n"
            "订阅刷新解析到 {} 个节点，但全部检测均无法连接 Telegram。\n"
            "已自动切换为直连；已保存节点未删除。".format(
                len(subscription_nodes)
            ),
        )
        notification_sent = True
    except Exception as exc:
        LOGGER.warning(
            "Telegram subscription fallback notification failed: %s",
            compact_error(exc, secrets=telegram_secrets(saved_telegram)),
        )
    return {
        "attempted": True,
        "updated": True,
        "subscription_nodes": len(subscription_nodes),
        "selected": False,
        "fallback_notification_sent": notification_sent,
    }


def test_telegram(telegram, latency_attempts=3, result_details=None):
    latency_attempts = max(1, min(5, int(latency_attempts)))
    bot = telegram_api(telegram, "getMe")
    latencies = []
    for _index in range(latency_attempts):
        started = time.perf_counter()
        bot = telegram_api(telegram, "getMe")
        latencies.append((time.perf_counter() - started) * 1000.0)
    latency_ms = sum(latencies) / len(latencies)
    username = bot.get("username", "unknown") if isinstance(bot, dict) else "unknown"
    now = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    message = "阿里云保活通知测试成功\n时间: {}\nBot: @{}".format(now, username)
    message += "\nTelegram 往返延迟: {:.0f} ms（{} 次平均）".format(
        latency_ms,
        latency_attempts,
    )
    send_telegram_message(telegram, message)
    if result_details is not None:
        result_details["latency_ms"] = latency_ms
        result_details["latency_attempts"] = latency_attempts
    return username


def wait_for_status(user, expected, timeout, poll_seconds):
    deadline = time.monotonic() + max(0, timeout)
    latest = None
    latest_error = None
    while time.monotonic() < deadline and not _STOP_EVENT.is_set():
        _STOP_EVENT.wait(max(1, poll_seconds))
        if _STOP_EVENT.is_set():
            break
        try:
            latest = query_instance_status(user)
            latest_error = None
            if latest == expected:
                return latest, None
        except Exception as exc:
            latest_error = compact_error(exc, secrets=(user.get("ak"), user.get("sk")))
    return latest, latest_error


def check_one(
    user,
    config,
    dry_run=False,
    now=None,
    scheduled_action=None,
    cdt_cycle_cache=None,
    ecs_cycle_cache=None,
    billing_state=None,
    billing_force_refresh=False,
):
    name = str(user.get("name") or user.get("instance_id") or "未命名")
    billing = get_billing_config(user)
    schedule = get_schedule_config(user)
    target = schedule_target(user, now) if schedule["enabled"] else None
    result = {
        "name": name,
        "instance_id": str(user.get("instance_id", "")),
        "traffic_gb": None,
        "limit_gb": float(user.get("traffic_limit_gb", 0) or 0),
        "status_before": None,
        "status_after": None,
        "billing_enabled": bool(billing.get("enabled", True)),
        "bill_amount": None,
        "bill_currency": None,
        "bill_symbol": str(billing.get("currency_symbol", "")),
        "bill_error": None,
        "bill_checked_at": None,
        "bill_from_cache": False,
        "action": "none",
        "action_performed": False,
        "level": "ok",
        "message": "",
        "errors": [],
        "paused": bool(user.get("paused", False)),
        "schedule_enabled": schedule["enabled"],
        "schedule_start_time": schedule["start_time"],
        "schedule_stop_time": schedule["stop_time"],
        "schedule_target": target,
        "schedule_event": scheduled_action,
    }
    if result["paused"]:
        result["level"] = "paused"
        result["message"] = "监控已暂停"
        LOGGER.info("[%s] 监控已暂停", name)
        return result

    user_secrets = (user.get("ak"), user.get("sk"))

    try:
        result["traffic_gb"] = query_cdt_traffic_gb_for_cycle(user, cdt_cycle_cache)
    except Exception as exc:
        message = "CDT 流量查询失败: {}".format(compact_error(exc, secrets=user_secrets))
        result["errors"].append(message)
        LOGGER.error("[%s] %s", name, message)

    try:
        if ecs_cycle_cache is None:
            status = query_instance_status(user)
        else:
            status, status_error = ecs_cycle_cache.get(
                ecs_status_cache_key(user),
                (None, GuardError("ECS 批量查询缺少实例结果")),
            )
            if status_error is not None:
                raise status_error
        result["status_before"] = status
        result["status_after"] = status
    except Exception as exc:
        message = "ECS 实例查询失败: {}".format(compact_error(exc, secrets=user_secrets))
        result["errors"].append(message)
        LOGGER.error("[%s] %s", name, message)

    core_error_count = len(result["errors"])
    if result["billing_enabled"]:
        try:
            cached_bill_error = None
            if billing_state is None:
                result["bill_amount"], result["bill_currency"] = query_instance_bill(user)
                result["bill_checked_at"] = (now or dt.datetime.now().astimezone()).isoformat(
                    timespec="seconds"
                )
            else:
                (
                    result["bill_amount"],
                    result["bill_currency"],
                    result["bill_checked_at"],
                    result["bill_from_cache"],
                    cached_bill_error,
                ) = query_instance_bill_cached(
                    user,
                    billing_state,
                    cache_seconds=int(
                        config.get(
                            "billing_cache_seconds",
                            DEFAULT_CONFIG["billing_cache_seconds"],
                        )
                    ),
                    now=now,
                    force_refresh=billing_force_refresh,
                )
            LOGGER.info(
                "[%s] 本月实例账单 %s%.2f (%s)%s",
                name,
                result["bill_symbol"],
                result["bill_amount"],
                result["bill_currency"],
                "（缓存）" if result["bill_from_cache"] else "",
            )
            if cached_bill_error is not None:
                result["bill_error"] = "BSS 账单刷新失败，继续使用缓存: {}".format(
                    compact_error(cached_bill_error, secrets=user_secrets)
                )
                if result["level"] == "ok":
                    result["level"] = "warning"
                LOGGER.warning("[%s] %s", name, result["bill_error"])
        except Exception as exc:
            result["bill_error"] = "BSS 账单查询失败: {}".format(
                compact_error(exc, secrets=user_secrets)
            )
            result["errors"].append(result["bill_error"])
            LOGGER.error("[%s] %s", name, result["bill_error"])

    status = result["status_before"]
    actions_enabled = bool(user.get("actions_enabled", True))
    wait_seconds = max(0, int(config.get("start_wait_seconds", 90)))
    stop_wait_seconds = max(0, int(config.get("stop_wait_seconds", 45)))
    poll_seconds = max(1, int(config.get("start_poll_seconds", 5)))

    # A planned shutdown only depends on a readable ECS state. CDT or BSS
    # failures remain visible, but they must not leave an instance running.
    if target == "stopped" and status is not None:
        if status == "Running":
            result["action"] = "schedule_stop"
            if dry_run:
                result["level"] = "action"
                result["message"] = "演练：当前处于计划关机时段，应停止实例"
            elif not actions_enabled:
                result["level"] = "warning"
                result["message"] = "当前处于计划关机时段，但自动操作未启用"
            else:
                try:
                    stop_instance(user, get_stop_mode(user, config))
                    result["action_performed"] = True
                    LOGGER.info("[%s] 已提交定时关机请求", name)
                    latest, poll_error = wait_for_status(
                        user, "Stopped", stop_wait_seconds, poll_seconds
                    )
                    if latest:
                        result["status_after"] = latest
                    if latest == "Stopped":
                        result["level"] = "action"
                        result["message"] = "定时关机已执行并确认实例停止"
                    elif poll_error:
                        result["level"] = "warning"
                        result["message"] = "已提交定时关机，状态复查失败: {}".format(
                            poll_error
                        )
                    else:
                        result["level"] = "warning"
                        result["message"] = "已提交定时关机，等待 {} 秒后状态为 {}".format(
                            stop_wait_seconds, latest or "Unknown"
                        )
                except Exception as exc:
                    result["level"] = "error"
                    result["message"] = "定时关机失败: {}".format(
                        compact_error(exc, secrets=user_secrets)
                    )
                    result["errors"].append(result["message"])
                    LOGGER.error("[%s] %s", name, result["message"])
        elif status == "Stopped":
            result["message"] = "当前处于计划关机时段，实例保持关机"
        else:
            result["level"] = "warning"
            result["message"] = "当前处于计划关机时段，实例状态为 {}，本轮不重复操作".format(
                status
            )
        if result["errors"]:
            result["level"] = "error"
        LOGGER.info("[%s] 计划关机时段，状态 %s，结果: %s", name, status, result["message"])
        return result

    if core_error_count:
        result["level"] = "error"
        result["message"] = "CDT 或 ECS 核心查询失败，本轮未执行开关机"
        return result

    traffic = result["traffic_gb"]
    limit = result["limit_gb"]

    if traffic < limit:
        if status == "Running":
            if scheduled_action == "start":
                result["message"] = "已进入计划运行时段，实例正在运行"
            else:
                result["message"] = "流量安全，实例运行正常"
        elif status == "Stopped":
            result["action"] = "schedule_start" if scheduled_action == "start" else "start"
            if dry_run:
                result["level"] = "action"
                result["message"] = (
                    "演练：当前处于计划运行时段，应启动实例"
                    if schedule["enabled"]
                    else "演练：应启动实例"
                )
            elif not actions_enabled:
                result["level"] = "warning"
                result["message"] = (
                    "当前处于计划运行时段，但自动操作未启用"
                    if schedule["enabled"]
                    else "流量安全但实例已停止，自动操作未启用"
                )
            else:
                try:
                    start_instance(user)
                    result["action_performed"] = True
                    LOGGER.info(
                        "[%s] 已提交%s启动请求",
                        name,
                        "定时" if scheduled_action == "start" else "保活",
                    )
                    latest, poll_error = wait_for_status(user, "Running", wait_seconds, poll_seconds)
                    if latest:
                        result["status_after"] = latest
                    if latest == "Running":
                        result["level"] = "action"
                        result["message"] = (
                            "定时开机已执行并确认实例运行"
                            if scheduled_action == "start"
                            else "已启动并确认实例运行"
                        )
                    elif poll_error:
                        result["level"] = "warning"
                        result["message"] = "已提交{}启动请求，状态复查失败: {}".format(
                            "定时" if scheduled_action == "start" else "保活",
                            poll_error,
                        )
                    else:
                        result["level"] = "warning"
                        result["message"] = "已提交{}启动请求，等待 {} 秒后状态为 {}".format(
                            "定时" if scheduled_action == "start" else "保活",
                            wait_seconds,
                            latest or "Unknown",
                        )
                except Exception as exc:
                    result["level"] = "error"
                    result["message"] = "启动实例失败: {}".format(
                        compact_error(exc, secrets=user_secrets)
                    )
                    result["errors"].append(result["message"])
                    LOGGER.error("[%s] %s", name, result["message"])
        else:
            result["level"] = "warning"
            result["message"] = "流量安全，实例处于过渡状态 {}，本轮不操作".format(status)
    else:
        if status == "Running":
            result["action"] = "stop"
            if dry_run:
                result["level"] = "action"
                result["message"] = "演练：流量达到阈值，应停止实例"
            elif not actions_enabled:
                result["level"] = "warning"
                result["message"] = "流量达到阈值，但自动操作未启用"
            else:
                try:
                    stop_instance(user, get_stop_mode(user, config))
                    result["action_performed"] = True
                    LOGGER.warning("[%s] 流量达到阈值，已提交停止请求", name)
                    latest, poll_error = wait_for_status(user, "Stopped", stop_wait_seconds, poll_seconds)
                    if latest:
                        result["status_after"] = latest
                    if latest == "Stopped":
                        result["level"] = "action"
                        result["message"] = "流量达到阈值，已停止并确认实例关机"
                    elif poll_error:
                        result["level"] = "warning"
                        result["message"] = "已提交停止请求，状态复查失败: {}".format(poll_error)
                    else:
                        result["level"] = "warning"
                        result["message"] = "已提交停止请求，等待 {} 秒后状态为 {}".format(
                            stop_wait_seconds, latest or "Unknown"
                        )
                except Exception as exc:
                    result["level"] = "error"
                    result["message"] = "停止实例失败: {}".format(
                        compact_error(exc, secrets=user_secrets)
                    )
                    result["errors"].append(result["message"])
                    LOGGER.error("[%s] %s", name, result["message"])
        elif status == "Stopped":
            result["level"] = "warning"
            result["message"] = "流量达到阈值，实例保持关机"
        else:
            result["level"] = "warning"
            result["message"] = "流量达到阈值，实例状态为 {}，本轮不重复操作".format(status)

    if result["errors"]:
        result["level"] = "error"

    LOGGER.info(
        "[%s] 流量 %.2f/%.2f GB，状态 %s，结果: %s",
        name,
        traffic,
        limit,
        status,
        result["message"],
    )
    return result


def level_icon(level):
    return {
        "ok": "[OK]",
        "action": "[ACTION]",
        "warning": "[WARN]",
        "error": "[ERROR]",
        "paused": "[PAUSED]",
    }.get(level, "[INFO]")


def build_summary(results, started_at, duration, dry_run=False):
    error_count = sum(1 for item in results if item["level"] == "error")
    action_count = sum(1 for item in results if item.get("action_performed", False))
    warning_count = sum(1 for item in results if item["level"] == "warning")
    title = "阿里云保活检测完成"
    if dry_run:
        title += "（演练）"
    lines = [
        title,
        "时间: {}".format(started_at.strftime("%Y-%m-%d %H:%M:%S")),
        "汇总: {} 个实例，{} 个动作，{} 个警告，{} 个错误".format(
            len(results), action_count, warning_count, error_count
        ),
        "",
    ]
    for item in results:
        lines.append("{} {} ({})".format(level_icon(item["level"]), item["name"], item["instance_id"]))
        if item["paused"]:
            lines.append("  结果: {}".format(item["message"]))
            continue
        if item.get("schedule_enabled"):
            target_label = "运行" if item.get("schedule_target") == "running" else "关机"
            lines.append(
                "  计划: {} 开机 / {} 关机（当前{}时段）".format(
                    item.get("schedule_start_time"),
                    item.get("schedule_stop_time"),
                    target_label,
                )
            )
        if item["traffic_gb"] is None:
            lines.append("  流量: 查询失败（阈值 {:.2f} GB）".format(item["limit_gb"]))
        else:
            lines.append("  流量: {:.2f} / {:.2f} GB".format(item["traffic_gb"], item["limit_gb"]))
        status = item["status_before"] or "查询失败"
        if item["status_after"] and item["status_after"] != item["status_before"]:
            status = "{} -> {}".format(status, item["status_after"])
        lines.append("  ECS: {}".format(status))
        if item.get("billing_enabled", True):
            if item.get("bill_error") and item.get("bill_amount") is not None:
                currency = str(item.get("bill_currency") or "")
                symbol = item.get("bill_symbol") or {"CNY": "¥", "USD": "$"}.get(
                    currency, ""
                )
                lines.append(
                    "  账单: {}{:.2f} ({}, 缓存；刷新失败)".format(
                        symbol, item["bill_amount"], currency or "未知币种"
                    )
                )
            elif item.get("bill_error"):
                lines.append("  账单: 查询失败")
            elif item.get("bill_amount") is not None:
                currency = str(item.get("bill_currency") or "")
                symbol = item.get("bill_symbol") or {"CNY": "¥", "USD": "$"}.get(currency, "")
                if currency == "CNY":
                    symbol = "¥"
                elif currency == "USD":
                    symbol = "$"
                lines.append("  账单: {}{:.2f} ({})".format(symbol, item["bill_amount"], currency or "未知币种"))
            else:
                lines.append("  账单: 无数据")
        else:
            lines.append("  账单: 已关闭")
        lines.append("  结果: {}".format(item["message"]))
        for error in item.get("errors", []):
            if error != item["message"]:
                lines.append("  错误: {}".format(error))
    lines.extend(["", "耗时: {}".format(format_duration(duration))])
    if float(duration or 0) >= 600:
        lines.append("提示: 本轮耗时较长，请检查阿里云 API 出口网络、代理和 SDK 重试配置")
    return "\n".join(lines), error_count, action_count, warning_count


def should_notify(config, results, previous_state):
    mode = config.get("notification_mode", "always")
    if mode == "always":
        return True
    if any(item["level"] == "error" for item in results):
        return True
    if mode == "errors":
        return False
    if any(
        item["action"] != "none"
        or item["level"] == "warning"
        or item.get("schedule_event")
        for item in results
    ):
        return True
    previous = previous_state.get("instances", {})
    if not isinstance(previous, dict):
        previous = {}
    for item in results:
        old = previous.get(item["instance_id"], {})
        if old.get("status_after") and old.get("status_after") != item.get("status_after"):
            return True
    return False


def update_state(
    state,
    results,
    started_at,
    duration,
    summary,
    error_count,
    notify_error=None,
    dry_run=False,
):
    state["last_cycle_started_at"] = started_at.isoformat(timespec="seconds")
    state["last_cycle_finished_at"] = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    state["last_cycle_duration_seconds"] = round(duration, 3)
    state["last_cycle_error_count"] = error_count
    state["last_cycle_ok"] = error_count == 0
    state["last_summary"] = summary
    state["cycle_count"] = int(state.get("cycle_count", 0)) + 1
    state["telegram_error"] = notify_error
    if not dry_run:
        state["last_cycle_epoch"] = started_at.timestamp()
        state["cdt_month_checked"] = cdt_month_key(started_at)
    if not isinstance(state.get("instances"), dict):
        state["instances"] = {}
    for item in results:
        previous_instance = state["instances"].get(item["instance_id"], {})
        instance_state = {
            "name": item["name"],
            "traffic_gb": item["traffic_gb"],
            "limit_gb": item["limit_gb"],
            "status_after": item["status_after"],
            "bill_amount": item.get("bill_amount"),
            "bill_currency": item.get("bill_currency"),
            "bill_error": item.get("bill_error"),
            "bill_checked_at": item.get("bill_checked_at"),
            "bill_from_cache": bool(item.get("bill_from_cache", False)),
            "level": item["level"],
            "message": item["message"],
            "checked_at": started_at.isoformat(timespec="seconds"),
        }
        if not dry_run and not item.get("paused"):
            instance_state["schedule_signature"] = (
                "{}|{}".format(
                    item.get("schedule_start_time"), item.get("schedule_stop_time")
                )
                if item.get("schedule_enabled")
                else "disabled"
            )
            instance_state["schedule_target"] = item.get("schedule_target")
        else:
            for field in ("schedule_signature", "schedule_target"):
                if field in previous_instance:
                    instance_state[field] = previous_instance[field]
        state["instances"][item["instance_id"]] = instance_state
    if not dry_run:
        history = state.get("history")
        if not isinstance(history, list):
            history = []
        history.append(
            {
                "at": started_at.isoformat(timespec="seconds"),
                "instances": {
                    item["instance_id"]: {
                        "traffic_gb": item.get("traffic_gb"),
                        "status": item.get("status_after"),
                        "status_before": item.get("status_before"),
                        "status_after": item.get("status_after"),
                        "bill_amount": item.get("bill_amount"),
                        "action": item.get("action", "none"),
                        "action_performed": bool(item.get("action_performed", False)),
                        "message": item.get("message", ""),
                        "level": item.get("level", "unknown"),
                    }
                    for item in results
                },
            }
        )
        state["history"] = history[-576:]


@contextlib.contextmanager
def cycle_lock():
    thread_locked = _CYCLE_THREAD_LOCK.acquire(False)
    if not thread_locked:
        yield False
        return
    handle = None
    locked = True
    try:
        LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
        handle = LOCK_FILE.open("a+")
        if fcntl is not None:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                locked = False
        yield locked
    finally:
        if handle is not None and locked and fcntl is not None:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        if handle is not None:
            handle.close()
        _CYCLE_THREAD_LOCK.release()


def run_cycle(dry_run=False, no_notify=False, started_at=None):
    config = load_config()
    if config.get("force_ipv4", True):
        enable_ipv4_only()
    started_at = started_at or dt.datetime.now().astimezone()
    monotonic_start = time.monotonic()
    previous_state = load_state()
    previous_instances = previous_state.get("instances", {})
    if not isinstance(previous_instances, dict):
        previous_instances = {}
    results = []
    cdt_cycle_cache = {}
    ecs_cycle_cache = prefetch_instance_statuses(config.get("users", []))
    billing_state = previous_state
    for user in config.get("users", []):
        if _STOP_EVENT.is_set():
            break
        instance_id = str(user.get("instance_id", ""))
        transition = schedule_transition(
            user, previous_instances.get(instance_id, {}), started_at
        )
        result = check_one(
            user,
            config,
            dry_run=dry_run,
            now=started_at,
            scheduled_action=transition,
            cdt_cycle_cache=cdt_cycle_cache,
            ecs_cycle_cache=ecs_cycle_cache,
            billing_state=billing_state,
            billing_force_refresh=False,
        )
        results.append(result)
        write_instance_log(user, result, dry_run=dry_run)
    duration = time.monotonic() - monotonic_start
    summary, error_count, action_count, warning_count = build_summary(
        results, started_at, duration, dry_run=dry_run
    )
    print(summary)
    notify_error = None
    if not no_notify and should_notify(config, results, previous_state):
        telegram = config.get("telegram", {})
        try:
            send_telegram_message(telegram, summary)
            LOGGER.info("Telegram 本轮汇总通知发送成功")
        except Exception as exc:
            notify_error = compact_error(exc, secrets=telegram_secrets(telegram))
            LOGGER.error("Telegram 本轮汇总通知发送失败: %s", notify_error)
    update_state(
        previous_state,
        results,
        started_at,
        duration,
        summary,
        error_count,
        notify_error,
        dry_run=dry_run,
    )
    save_state(previous_state)
    if not dry_run:
        write_heartbeat(
            "cycle_error" if error_count else "cycle_ok",
            "{} 个错误".format(error_count) if error_count else "检测完成",
        )
    # ``no_notify`` only suppresses outbound messages; the scheduling round
    # must still run, otherwise a Bot ``/check`` or ``run --no-notify`` would
    # silently skip every DNS/switch decision. The cycle lock is already held
    # here, so call the panel layer directly instead of re-entering the lock.
    try:
        run_cdt_round_locked(
            config,
            started_at=started_at,
            dry_run=dry_run,
            notify_events=not no_notify,
            force=True,
        )
    except Exception as exc:
        LOGGER.error(
            "CDT 流量调度本轮失败: %s",
            compact_error(exc, secrets=telegram_secrets(config.get("telegram", {}))),
        )
    return 1 if error_count else 0


def cdt_configured(config):
    try:
        return bool(cdt_engine.cdt_config(config).get("enabled"))
    except Exception:
        return False


def reconcile_account_sites(config, state):
    """用阿里云自报的站点纠正配置，返回是否有改动。

    账号属于中国站还是国际站，阿里云自己最清楚：QueryAccountBalance 只在该
    账号所属站点的域名下成功，跨站返回 AuthSiteFail。旧版本给实例写死过默认
    站点，于是出现「国际站 / $1.11 USD」配一个中国站 CNY 账户的显示。

    每轮刷新都会把实测结果记进 state["cdt"]["native_site"]，这里把它落回配置，
    让下一轮 load_config 的合并不会再被旧值覆盖。
    """
    accounts = config.get("accounts")
    if not isinstance(accounts, list):
        return False
    cdt_state = state.get("cdt") if isinstance(state, dict) else None
    native = cdt_state.get("native_site") if isinstance(cdt_state, dict) else None
    if not isinstance(native, dict) or not native:
        return False
    by_instance = {}
    for user in config.get("users") or []:
        if isinstance(user, dict):
            key = str(user.get("instance_id") or "").strip()
            if key:
                by_instance[key] = user
    changed = False
    for account in accounts:
        if not isinstance(account, dict):
            continue
        instance_id = str(account.get("instance_id") or "").strip()
        key = cdt_panel._credential_key(account)
        entry = native.get(key)
        if not instance_id or not isinstance(entry, dict):
            continue
        site = site_key(entry.get("site"))
        if not site:
            continue
        if site_key(account.get("site")) != site:
            account["site"] = site
            changed = True
        user = by_instance.get(instance_id)
        if not isinstance(user, dict):
            continue
        # users 侧的顶层 site 也必须跟上：刷新阶段只改了 accounts，若这里不补，
        # 下一次 load_config 的合并会拿旧的 users.site 把 accounts 改回去。
        if site_key(user.get("site")) != site:
            user["site"] = site
            changed = True
        billing = user.get("billing")
        if not isinstance(billing, dict):
            billing = dict(DEFAULT_BILLING)
            user["billing"] = billing
        # 只改预设账单；自定义端点（site=custom）保留，避免覆盖手工配置。
        if site_key(billing.get("site")) is None:
            continue
        preset = SITE_BILLING_PRESETS[site]
        for field in ("site", "endpoint", "region", "currency_code", "currency_symbol"):
            if billing.get(field) != preset[field]:
                billing[field] = preset[field]
                changed = True
    return changed


def cdt_event_notifier(config):
    """Build the ``notify(event, title, body)`` callback used by the engine."""
    telegram = config.get("telegram", {})
    cdt = cdt_engine.cdt_config(config)
    enabled_events = {
        "threshold_alarm": bool(cdt.get("notify_threshold_alarm", True)),
        "group_change": bool(cdt.get("notify_group_change", True)),
        "eip_replace": bool(cdt.get("notify_eip_replace", True)),
    }

    def notify(event, title, body):
        if not enabled_events.get(event, True):
            return
        text = notify_templates.event_message(event, title, body)
        try:
            send_telegram_message(telegram, text)
        except Exception as exc:
            LOGGER.warning(
                "CDT 事件通知发送失败（%s）: %s",
                event,
                compact_error(exc, secrets=telegram_secrets(telegram)),
            )

    return notify


def cdt_interval_due(config, state, now=None, force=False):
    """Respect ``check_interval_minutes`` for the scheduling round.

    The scheduler ticks on the instance interval (often 60s), while the flow
    layer may only want to re-read accounts every N minutes. Manual runs pass
    ``force=True``.
    """
    if force:
        return True
    cdt = cdt_engine.cdt_config(config)
    minutes = max(1, int(cdt.get("check_interval_minutes") or 5))
    cdt_state = state.get("cdt") if isinstance(state.get("cdt"), dict) else {}
    last = str(cdt_state.get("last_refresh_at") or "")
    if not last:
        return True
    try:
        previous = dt.datetime.fromisoformat(last)
    except (TypeError, ValueError):
        return True
    now = now or dt.datetime.now().astimezone()
    if previous.tzinfo is None:
        previous = previous.replace(tzinfo=now.tzinfo)
    return (now - previous).total_seconds() >= minutes * 60


def run_cdt_round(config=None, started_at=None, dry_run=False, notify_events=True, force=False):
    """Refresh accounts, reconcile groups, execute actions, sync DDNS.

    This is the single place that takes the cycle lock for flow scheduling, so
    callers (web, bot, CLI) must not wrap it again.

    Refreshing is *not* gated on ``cdt.enabled``: reading traffic, status and
    the public IP is what the panel displays, and a user who has not opted
    into automatic switching still needs to see it. Only the switch/DNS work
    is skipped when scheduling is off.
    """
    config = config or load_config()
    with cycle_lock() as locked:
        if not locked:
            LOGGER.info("已有检测正在运行，本轮 CDT 调度跳过")
            return None
        return run_cdt_round_locked(
            config,
            started_at=started_at,
            dry_run=dry_run,
            notify_events=notify_events,
            force=force,
        )


def run_cdt_round_locked(config=None, started_at=None, dry_run=False, notify_events=True, force=False):
    """Scheduling body; the caller must already hold the cycle lock."""
    config = config or load_config()
    state = load_state()
    now = started_at or dt.datetime.now().astimezone()
    if not cdt_interval_due(config, state, now, force=force):
        return None
    notify = cdt_event_notifier(config) if notify_events else None
    result = cdt_panel.run_round(config, state, now=now, notify=notify, dry_run=dry_run)
    if not dry_run:
        with config_lock():
            current = load_config()
            current["accounts"] = config.get("accounts", current.get("accounts", []))
            current["groups"] = config.get("groups", current.get("groups", []))
            current["domains"] = config.get("domains", current.get("domains", []))
            # 刷新实测出的真实站点要落回配置，否则下一轮合并又读回旧值。
            # 纠正后以 accounts 为准重同步：刚写入的 site 才是实测事实，不能让
            # billing 里的旧预设反过来把它改回去。
            if reconcile_account_sites(current, state):
                sync_account_views(current, source="accounts", override_custom=False)
            # Only a real scheduling pass stamps the plan time; a refresh-only
            # round (scheduling disabled) must not look like it planned.
            if result and result.get("enabled"):
                current["cdt_last_planned_at"] = now.isoformat(timespec="seconds")
            atomic_write_json(CONFIG_FILE, current, mode=0o600)
        save_state(state)
    if result and result.get("summary"):
        LOGGER.info("CDT 调度%s: %s", "演练" if dry_run else "", result["summary"])
    if result and result.get("execution") and (dry_run or notify_events):
        if dry_run:
            planned = (result.get("plan") or {}).get("actions") or []
            if planned:
                LOGGER.info("CDT 演练计划 %s 条动作", len(planned))
        failed = result["execution"].get("failed") or []
        if failed:
            LOGGER.warning("CDT 调度有 %s 个动作失败", len(failed))
    if not dry_run:
        send_daily_report_if_due(config, now)
    return result


def send_daily_report_if_due(config=None, now=None):
    config = config or load_config()
    cdt = cdt_engine.cdt_config(config)
    if not cdt.get("daily_report_enabled", True):
        return None
    telegram = config.get("telegram", {})
    # Without a token/chat id every round would log the same failure; let the
    # operator see it once per day instead of once per cycle.
    if not str(telegram.get("bot_token") or "").strip() or not str(
        telegram.get("chat_id") or ""
    ).strip():
        return None
    now = now or dt.datetime.now().astimezone()
    today = now.strftime("%Y-%m-%d")
    state = load_state()
    cdt_state = state.get("cdt") if isinstance(state.get("cdt"), dict) else {}
    if cdt_state.get("daily_report_date") == today:
        return None
    hour, minute = cdt_engine.parse_hhmm(cdt.get("daily_report_time") or "00:00")
    if now.hour * 60 + now.minute < hour * 60 + minute:
        return None
    try:
        chunks = cdt_panel.daily_report_chunks(config, now=now, state=state)
    except Exception as exc:
        LOGGER.error("CDT 日报生成失败: %s", compact_error(exc))
        return None
    if not chunks:
        return None
    for chunk in chunks:
        try:
            send_telegram_message(telegram, chunk["text"])
        except Exception as exc:
            LOGGER.warning("CDT 日报发送失败: %s", compact_error(exc))
            return None
    cdt_state["daily_report_date"] = today
    state["cdt"] = cdt_state
    save_state(state)
    return len(chunks)


def replace_instance_eip(config, account_id, dry_run=False):
    """Swap one instance EIP and persist the new IP. Used by web/Bot/CLI."""
    config = config or load_config()
    accounts = cdt_panel.configured_accounts(config)
    target = None
    for account in accounts:
        if str(account.get("id")) == str(account_id) or str(
            account.get("instance_id")
        ) == str(account_id):
            target = account
            break
    if target is None:
        raise cdt_panel.CdtPanelError("实例不存在: {}".format(account_id))
    if dry_run:
        current = cdt_panel.client_for(target).describe_eip_for_instance(
            str(target.get("instance_id") or "")
        )
        return {"dry_run": True, "instance": target.get("name"), "current_eip": current}
    result = cdt_panel.replace_eip(target, config, notify=cdt_event_notifier(config))
    with config_lock():
        current = load_config()
        for entry in current.get("accounts") or []:
            if str(entry.get("id")) == str(target.get("id")):
                entry["public_ip"] = result["new_ip"]
        current["domains"] = config.get("domains", current.get("domains", []))
        atomic_write_json(CONFIG_FILE, current, mode=0o600)
    return result


def refresh_billing_cache(started_at=None):
    config = load_config()
    if config.get("force_ipv4", True):
        enable_ipv4_only()
    started_at = started_at or dt.datetime.now().astimezone()
    state = load_state()
    results = []
    for user in config.get("users", []):
        billing = get_billing_config(user)
        item = {
            "name": str(user.get("name") or user.get("instance_id") or "未命名"),
            "instance_id": str(user.get("instance_id", "") or ""),
            "enabled": bool(billing.get("enabled", True)),
            "ok": True,
            "amount": None,
            "currency": None,
            "checked_at": None,
            "from_cache": False,
            "error": None,
            "skipped": False,
        }
        if not item["enabled"] or user.get("paused"):
            item["skipped"] = True
            results.append(item)
            continue
        try:
            (
                item["amount"],
                item["currency"],
                item["checked_at"],
                item["from_cache"],
                refresh_error,
            ) = query_instance_bill_cached(
                user,
                state,
                cache_seconds=int(
                    config.get(
                        "billing_cache_seconds", DEFAULT_CONFIG["billing_cache_seconds"]
                    )
                ),
                now=started_at,
                force_refresh=True,
            )
            if refresh_error is not None:
                raise refresh_error
        except Exception as exc:
            item["ok"] = False
            item["error"] = compact_error(
                exc, secrets=(user.get("ak"), user.get("sk"))
            )
        if not isinstance(state.get("instances"), dict):
            state["instances"] = {}
        current = state["instances"].get(item["instance_id"], {})
        if not isinstance(current, dict):
            current = {}
        current.update(
            {
                "name": item["name"],
                "bill_amount": item["amount"],
                "bill_currency": item["currency"],
                "bill_checked_at": item["checked_at"],
                "bill_from_cache": item["from_cache"],
                "bill_error": (
                    "BSS 账单刷新失败，继续使用缓存: {}".format(item["error"])
                    if item["error"] and item["amount"] is not None
                    else (
                        "BSS 账单查询失败: {}".format(item["error"])
                        if item["error"]
                        else None
                    )
                ),
            }
        )
        state["instances"][item["instance_id"]] = current
        results.append(item)
    save_state(state)
    return {
        "ok": all(item["ok"] for item in results),
        "at": started_at.isoformat(timespec="seconds"),
        "refreshed": sum(
            1 for item in results if not item["skipped"] and item["ok"]
        ),
        "failed": sum(1 for item in results if not item["ok"]),
        "items": results,
    }


def is_due(config, state, now=None):
    now = now or time.time()
    last = state.get("last_cycle_epoch")
    if last is None:
        finished = state.get("last_cycle_finished_at")
        if finished:
            try:
                last = dt.datetime.fromisoformat(finished).timestamp()
            except (TypeError, ValueError):
                last = None
    if last is None:
        return True
    return now - float(last) >= int(config["interval_seconds"])


def cdt_month_key(now=None):
    now = now or dt.datetime.now().astimezone()
    if now.tzinfo is None:
        now = now.replace(tzinfo=CDT_TIMEZONE)
    return now.astimezone(CDT_TIMEZONE).strftime("%Y-%m")


def next_cdt_reset_at(now=None):
    now = now or dt.datetime.now().astimezone()
    if now.tzinfo is None:
        now = now.replace(tzinfo=CDT_TIMEZONE)
    now = now.astimezone(CDT_TIMEZONE)
    if now.month == 12:
        return dt.datetime(now.year + 1, 1, 1, tzinfo=CDT_TIMEZONE)
    return dt.datetime(now.year, now.month + 1, 1, tzinfo=CDT_TIMEZONE)


def cdt_monthly_reset_due(state, now=None):
    now = now or dt.datetime.now().astimezone()
    current_month = cdt_month_key(now)
    checked_month = str(state.get("cdt_month_checked", "") or "")
    if checked_month:
        return checked_month != current_month

    previous = state.get("last_cycle_started_at") or state.get(
        "last_cycle_finished_at"
    )
    if previous:
        try:
            return cdt_month_key(dt.datetime.fromisoformat(str(previous))) != current_month
        except (TypeError, ValueError):
            pass

    last_epoch = state.get("last_cycle_epoch")
    if last_epoch is not None:
        try:
            previous = dt.datetime.fromtimestamp(float(last_epoch), tz=dt.timezone.utc)
            return cdt_month_key(previous) != current_month
        except (TypeError, ValueError, OverflowError):
            pass
    return False


def run_scheduled():
    if (APP_DIR / "disabled").exists():
        return 0
    config = load_config()
    now = dt.datetime.now().astimezone()
    result = 0
    with cycle_lock() as locked:
        if not locked:
            LOGGER.info("已有检测正在运行，本次计划任务跳过")
        else:
            write_heartbeat("scheduled", "计划任务已唤醒")
            try:
                if telegram_subscription_refresh_due(
                    config.get("telegram", {}), now.timestamp()
                ):
                    refresh_telegram_subscription_if_due(now.timestamp())
                    config = load_config()
            except Exception as exc:
                LOGGER.error(
                    "Telegram 订阅自动刷新失败: %s",
                    compact_error(
                        exc, secrets=telegram_secrets(config.get("telegram", {}))
                    ),
                )
            state = load_state()
            if (
                is_due(config, state, now.timestamp())
                or has_due_schedule(config, state, now)
                or cdt_monthly_reset_due(state, now)
            ):
                result = run_cycle(started_at=now)
    run_s3_backup_if_due(config, now)
    return result


def scheduler_wait_seconds(config, state, now=None):
    now = time.time() if now is None else float(now)
    last = state.get("last_cycle_epoch")
    if last is None:
        regular_wait = 60.0
    else:
        regular_wait = max(1.0, int(config["interval_seconds"]) - (now - float(last)))
    minute_wait = 60.05 - (now % 60.0)
    return max(1.0, min(regular_wait, minute_wait))


def s3_backup_secrets(config):
    backup = config.get("s3_backup", {}) if isinstance(config, dict) else {}
    return tuple(
        str(backup.get(field, "") or "")
        for field in (
            "access_key_id",
            "secret_access_key",
            "session_token",
            "backup_password",
        )
        if str(backup.get(field, "") or "")
    )


def run_s3_backup_if_due(config, now=None):
    backup = config.get("s3_backup", {})
    if not isinstance(backup, dict) or not backup.get("enabled", False):
        return None
    now = now or dt.datetime.now().astimezone()
    secrets = s3_backup_secrets(config)
    heartbeat_stop = threading.Event()

    def refresh_backup_heartbeat():
        while not heartbeat_stop.wait(30):
            try:
                write_heartbeat("s3_backup", "S3 加密备份正在上传")
            except Exception:
                pass

    write_heartbeat("s3_backup", "检查 S3 自动备份计划")
    heartbeat_thread = threading.Thread(
        target=refresh_backup_heartbeat,
        name="aliyun-guard-s3-heartbeat",
        daemon=True,
    )
    heartbeat_thread.start()
    try:
        try:
            result = s3_backup.run_if_due(backup, CONFIG_FILE.parent, now=now)
        except Exception as exc:
            result = {"ok": False, "error": compact_error(exc, secrets=secrets)}
    finally:
        heartbeat_stop.set()
        heartbeat_thread.join(timeout=2)
        write_heartbeat("daemon_running", "S3 自动备份检查完成")
    if result is None or result.get("skipped"):
        return result
    mode = str(backup.get("notification_mode", "errors"))
    if result.get("ok"):
        LOGGER.info(
            "S3 自动备份成功: %s，清理 %s 份旧备份",
            result.get("key"),
            len(result.get("deleted", [])),
        )
        should_send = mode == "always"
        text = (
            "Aliyun Guard S3 自动备份成功\n"
            "时间: {}\n"
            "Bucket: {}\n"
            "对象: {}\n"
            "大小: {:.2f} MiB\n"
            "清理旧备份: {} 份"
        ).format(
            now.strftime("%Y-%m-%d %H:%M:%S"),
            result.get("bucket", ""),
            result.get("key", ""),
            float(result.get("size", 0)) / 1048576,
            len(result.get("deleted", [])),
        )
    else:
        LOGGER.error("S3 自动备份失败: %s", result.get("error", "未知错误"))
        should_send = mode in ("always", "errors")
        text = (
            "Aliyun Guard S3 自动备份失败\n"
            "时间: {}\n"
            "错误: {}"
        ).format(
            now.strftime("%Y-%m-%d %H:%M:%S"),
            compact_error(result.get("error", "未知错误"), secrets=secrets),
        )
    if should_send:
        try:
            send_telegram_message(config.get("telegram", {}), text)
        except Exception as exc:
            LOGGER.error(
                "S3 备份结果 Telegram 通知失败: %s",
                compact_error(
                    exc,
                    secrets=telegram_secrets(config.get("telegram", {})) + secrets,
                ),
            )
    return result


def handle_stop(signum, frame):
    del signum, frame
    _STOP_EVENT.set()


def run_daemon():
    signal.signal(signal.SIGTERM, handle_stop)
    signal.signal(signal.SIGINT, handle_stop)
    config = load_config()
    if config.get("force_ipv4", True):
        enable_ipv4_only()
    if config.get("notify_on_daemon_start", False):
        telegram = config.get("telegram", {})
        try:
            send_telegram_message(
                telegram,
                "阿里云保活服务已启动\n时间: {}".format(dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
            )
        except Exception as exc:
            LOGGER.error(
                "启动通知发送失败: %s",
                compact_error(exc, secrets=telegram_secrets(telegram)),
            )
    web_server = None
    try:
        import web_panel

        web_server = web_panel.start_background(sys.modules[__name__], config)
    except Exception as exc:
        LOGGER.error("网页控制面板启动失败，保活服务继续运行: %s", compact_error(exc))
    telegram_control_service = None
    try:
        import telegram_control

        telegram_control_service = telegram_control.start_background(sys.modules[__name__])
    except Exception as exc:
        LOGGER.error("Telegram Bot 控制启动失败，保活服务继续运行: %s", compact_error(exc))
    LOGGER.info("保活服务已启动")
    write_heartbeat("daemon_started", "后台服务已启动")
    first_cycle = True
    while not _STOP_EVENT.is_set():
        write_heartbeat("daemon_running", "调度循环正常")
        now = dt.datetime.now().astimezone()
        with cycle_lock() as locked:
            if locked:
                try:
                    config = load_config()
                    state = load_state()
                    now = dt.datetime.now().astimezone()
                    if telegram_subscription_refresh_due(
                        config.get("telegram", {}), now.timestamp()
                    ):
                        refresh_telegram_subscription_if_due(now.timestamp())
                        config = load_config()
                    if (
                        first_cycle
                        or is_due(config, state, now.timestamp())
                        or has_due_schedule(config, state, now)
                        or cdt_monthly_reset_due(state, now)
                    ):
                        run_cycle(started_at=now)
                except Exception as exc:
                    LOGGER.exception(
                        "本轮检测发生未处理错误: %s",
                        compact_error(
                            exc,
                            secrets=telegram_secrets(config.get("telegram", {})),
                        ),
                    )
            else:
                LOGGER.warning("已有检测正在运行，本轮跳过")
        try:
            run_s3_backup_if_due(config, now)
        except Exception as exc:
            LOGGER.error("S3 自动备份调度失败: %s", compact_error(exc))
        first_cycle = False
        try:
            config = load_config()
            state = load_state()
            remaining = scheduler_wait_seconds(config, state)
        except Exception:
            remaining = 60
        _STOP_EVENT.wait(remaining)
    if web_server is not None:
        web_server.shutdown()
        web_server.server_close()
    if telegram_control_service is not None:
        telegram_control_service.shutdown()
    LOGGER.info("保活服务已停止")
    return 0


def show_status():
    try:
        config = load_config()
    except Exception as exc:
        print("配置状态: 错误 - {}".format(exc))
        return 1
    state = load_state()
    print("配置状态: 正常")
    print("实例数量: {}".format(len(config.get("users", []))))
    telegram = config.get("telegram", {})
    control_enabled = bool(telegram.get("control_enabled", True))
    control_admins = telegram_control_admin_ids(telegram) if control_enabled else []
    print(
        "Bot 控制: {}{}".format(
            "已启用" if control_enabled else "已关闭",
            "（{} 个管理员）".format(len(control_admins)) if control_enabled else "",
        )
    )
    scheduled_users = [
        user
        for user in config.get("users", [])
        if get_schedule_config(user)["enabled"] and not user.get("paused")
    ]
    print("定时计划: {} 个已启用".format(len(scheduled_users)))
    upcoming = []
    now = dt.datetime.now().astimezone()
    for user in scheduled_users:
        event = next_schedule_event(user, now)
        if event:
            upcoming.append((event[0], event[1], str(user.get("name") or user.get("instance_id"))))
    if upcoming:
        event_at, action, name = min(upcoming, key=lambda item: item[0])
        print(
            "下一计划: {} {} {}".format(
                event_at.strftime("%Y-%m-%d %H:%M"),
                name,
                "开机" if action == "start" else "关机",
            )
        )
    print("检测间隔: {} 秒".format(config["interval_seconds"]))
    print("通知模式: {}".format(config["notification_mode"]))
    try:
        import web_panel

        web = web_panel.get_web_config(config)
        print(
            "网页面板: {} (http://{}:{})".format(
                "已启用" if web["enabled"] else "已关闭", web["host"], web["port"]
            )
        )
    except Exception:
        print("网页面板: 配置异常")
    print("累计检测: {} 次".format(state.get("cycle_count", 0)))
    print("最后完成: {}".format(state.get("last_cycle_finished_at", "尚未运行")))
    print("最后结果: {}".format("正常" if state.get("last_cycle_ok") else "有错误或尚未运行"))
    if state.get("telegram_error"):
        print("通知错误: {}".format(state["telegram_error"]))
    return 0


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description="阿里云 ECS 保活与 CDT 流量止损")
    subparsers = parser.add_subparsers(dest="command")
    once = subparsers.add_parser("once", help="立即执行一轮检测")
    once.add_argument("--dry-run", action="store_true", help="仅演练，不执行开关机")
    once.add_argument("--no-notify", action="store_true", help="本轮不发送 Telegram")
    subparsers.add_parser("scheduled", help="由 cron 调用，仅在到期时执行")
    subparsers.add_parser("daemon", help="以前台守护进程运行")
    subparsers.add_parser("status", help="显示最近运行状态")
    subparsers.add_parser("test-telegram", help="测试 Telegram 配置")
    subparsers.add_parser("refresh-billing", help="强制刷新账单缓存")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    configure_logging(console=True)
    command = args.command or "once"
    try:
        if command == "daemon":
            return run_daemon()
        if command == "scheduled":
            return run_scheduled()
        if command == "status":
            return show_status()
        if command == "test-telegram":
            config = load_config()
            if config.get("force_ipv4", True):
                enable_ipv4_only()
            details = {}
            username = test_telegram(
                config.get("telegram", {}),
                latency_attempts=3,
                result_details=details,
            )
            print("Telegram 测试成功: @{}".format(username))
            print(
                "Telegram 往返延迟: {:.0f} ms（{} 次平均）".format(
                    details["latency_ms"],
                    details["latency_attempts"],
                )
            )
            return 0
        if command == "refresh-billing":
            with cycle_lock() as locked:
                if not locked:
                    print("已有检测正在运行，请稍后再试", file=sys.stderr)
                    return 3
                result = refresh_billing_cache()
            print(
                "账单刷新完成：{} 个成功，{} 个失败".format(
                    result["refreshed"], result["failed"]
                )
            )
            for item in result["items"]:
                if item["error"]:
                    print("[ERROR] {}: {}".format(item["name"], item["error"]))
            return 0 if result["ok"] else 1
        with cycle_lock() as locked:
            if not locked:
                print("已有检测正在运行，请稍后再试", file=sys.stderr)
                return 3
            return run_cycle(dry_run=args.dry_run, no_notify=args.no_notify)
    except GuardError as exc:
        LOGGER.error("%s", exc)
        return 2
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        LOGGER.exception("未处理错误: %s", compact_error(exc))
        return 2


if __name__ == "__main__":
    sys.exit(main())
