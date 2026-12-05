#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Runtime glue for flow scheduling: refresh, reconcile, DDNS, EIP swap.

The pure decision logic lives in :mod:`cdt_engine`. This module is the
part that talks to Aliyun and Cloudflare and persists results:
``config["accounts"]`` carries the live values, ``config["domains"]`` the
current DNS target, ``state["cdt"]`` the anchors and eviction memory.
"""

import datetime as dt
import hashlib

import aliyun_rpc
import cdt_engine
import ddns
import notify_templates


BILLING_CACHE_SECONDS = 3600
STATUS_CONCURRENCY_LIMIT = 100


class CdtPanelError(RuntimeError):
    pass


def _credential_key(account):
    raw = "{}\0{}".format(
        str(account.get("access_key_id") or account.get("ak") or "").strip(),
        str(account.get("access_key_secret") or account.get("sk") or "").strip(),
    )
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]


def _account_credentials(account):
    ak = str(account.get("access_key_id") or account.get("ak") or "").strip()
    sk = str(account.get("access_key_secret") or account.get("sk") or "").strip()
    if not ak or not sk:
        raise CdtPanelError("实例 {} 缺少 AccessKey".format(account.get("name") or account.get("id")))
    return ak, sk


def client_for(account, opener=None, sleep=None):
    ak, sk = _account_credentials(account)
    return aliyun_rpc.RpcClient(
        ak,
        sk,
        region=str(account.get("region") or "cn-hongkong"),
        opener=opener,
        sleep=sleep,
    )


def _now():
    return dt.datetime.now().astimezone()


def configured_accounts(config):
    accounts = config.get("accounts")
    if not isinstance(accounts, list):
        # Fall back to the classic per-instance list so an upgraded config
        # keeps working before the panel page is opened.
        accounts = []
        for index, user in enumerate(config.get("users") or []):
            accounts.append(
                {
                    "id": str(user.get("instance_id") or index),
                    "name": str(user.get("name") or user.get("instance_id") or ""),
                    "access_key_id": str(user.get("ak") or ""),
                    "access_key_secret": str(user.get("sk") or ""),
                    "region": str(user.get("region") or ""),
                    "instance_id": str(user.get("instance_id") or ""),
                    "site": aliyun_guard.normalize_site(
                        user.get("site")
                        or aliyun_guard.site_from_billing(user.get("billing"))
                    ),
                }
            )
        config["accounts"] = accounts
    if not isinstance(config.get("domains"), list):
        config["domains"] = []
    if not isinstance(config.get("groups"), list):
        config["groups"] = []
    return accounts


def account_view(account, cdt):
    groups = account.get("group_ids")
    if groups is None and account.get("group"):
        groups = [account["group"]]
    return cdt_engine.build_account_view(account, cdt, groups or [])


# ---------------------------------------------------------------------------
# cloud refresh
# ---------------------------------------------------------------------------


def refresh_accounts(config, opener=None, sleep=None, now=None, billing_cache=None,
                     native_site_cache=None):
    """Refresh traffic / status / IP / billing for every account.

    Returns ``{"updated": int, "errors": [str], "billing_errors": [str]}``.
    Errors are per account and never abort the whole refresh.

    ``native_site_cache`` maps a credential key to ``(site, currency)`` as
    reported by 阿里云, so a config whose stored site drifted from the real
    account gets corrected on the next refresh instead of displaying a
    mismatched currency forever.
    """
    accounts = configured_accounts(config)
    now = now or _now()
    report = {"updated": 0, "errors": [], "billing_errors": []}

    if native_site_cache is None:
        native_site_cache = {}

    traffic_cache = {}
    status_cache = {}
    clients = {}

    for account in accounts:
        key = _credential_key(account)
        try:
            client = clients.get(key)
            if client is None:
                client = client_for(account, opener=opener, sleep=sleep)
                clients[key] = client
        except CdtPanelError as exc:
            report["errors"].append(str(exc))
            account["status"] = account.get("status") or ""
            continue

        # --- traffic (account level, one call per credential) ---
        if key not in traffic_cache:
            try:
                traffic_cache[key] = (client.cdt_traffic_gb(), None)
            except Exception as exc:
                traffic_cache[key] = (None, exc)
        traffic, error = traffic_cache[key]
        if error is not None:
            report["errors"].append(
                "{} CDT 流量查询失败：{}".format(account.get("name"), aliyun_rpc.brief_error(error))
            )
        else:
            account["traffic_gb"] = round(float(traffic), 4)

        # --- status + public IP (one call per credential + region) ---
        status_key = (key, str(account.get("region") or ""))
        status_cache.setdefault(status_key, []).append(account)
        report["updated"] += 1

        # --- 站点校准 ---
        # QueryAccountBalance 只在该账号所属站点的域名下成功，跨站返回
        # AuthSiteFail，所以它比任何本地默认值都可靠。这一步与账单开关无关：
        # 关掉账单只表示不看费用，不表示站点可以继续显示错的。
        if key not in native_site_cache:
            try:
                native_site_cache[key] = client.native_site()
            except Exception:
                native_site_cache[key] = (None, None)
        claimed_site, native_currency = native_site_cache.get(key, (None, None))
        if claimed_site:
            account["site"] = claimed_site
        native_currency = native_currency or aliyun_rpc.currency_for_site(account.get("site"))

        # --- billing ---
        if not cdt_engine.to_bool(account.get("billing_enabled"), True):
            account["billing"] = None
            continue
        currency = native_currency
        bill_key = "{}|{}".format(key, currency)
        cached = (billing_cache or {}).get(bill_key)
        if cached and _cache_fresh(cached, now):
            account["billing"] = dict(cached.get("value") or {})
            continue
        try:
            value = client.billing(currency=currency)
        except Exception as exc:
            account["billing"] = _previous_billing(account)
            report["billing_errors"].append(
                "{} 账单查询失败：{}".format(account.get("name"), aliyun_rpc.brief_error(exc))
            )
            continue
        account["billing"] = value
        if billing_cache is not None:
            billing_cache[bill_key] = {"at": now.isoformat(timespec="seconds"), "value": value}

    # batch status per credential + region
    for (key, region), batch in status_cache.items():
        ids = [str(item.get("instance_id") or "") for item in batch if item.get("instance_id")]
        if not ids:
            continue
        client = clients.get(key)
        if client is None:
            continue
        try:
            result = client.describe_instances(ids, region=region or None)
        except Exception as exc:
            report["errors"].append(
                "ECS 状态查询失败（{} / {}）：{}".format(
                    batch[0].get("name"), region, aliyun_rpc.brief_error(exc)
                )
            )
            continue
        for account in batch:
            info = result.get(str(account.get("instance_id") or ""))
            if not info:
                account["status"] = "Unknown"
                report["errors"].append(
                    "实例 {} 在区域 {} 未找到".format(
                        account.get("instance_id"), region or account.get("region")
                    )
                )
                continue
            account["status"] = info["status"]
            if info.get("public_ip"):
                account["public_ip"] = info["public_ip"]
            if info.get("instance_type"):
                account["instance_type"] = info["instance_type"]
            if info.get("zone_id"):
                account["zone_id"] = info["zone_id"]
            account["last_seen_at"] = now.isoformat(timespec="seconds")

    return report


def _cache_fresh(entry, now):
    try:
        at = dt.datetime.fromisoformat(str(entry.get("at")))
    except (TypeError, ValueError):
        return False
    return (now - at).total_seconds() < BILLING_CACHE_SECONDS


def _previous_billing(account):
    value = account.get("billing")
    return value if isinstance(value, dict) else None


# ---------------------------------------------------------------------------
# DDNS
# ---------------------------------------------------------------------------


def ddns_client(config, opener=None, sleep=None):
    cdt = cdt_engine.cdt_config(config)
    token = str(cdt.get("cloudflare_token") or "").strip()
    if not token:
        raise CdtPanelError("Cloudflare API Token 未配置")
    return ddns.CloudflareClient(token, opener=opener, sleep=sleep)


def sync_domain(config, domain_entry, new_ip, client=None):
    """Point one configured domain at ``new_ip``; returns the DDNS result."""
    cdt = cdt_engine.cdt_config(config)
    client = client or ddns_client(config)
    cached = domain_entry.get("ddns_cache")
    if not isinstance(cached, dict):
        cached = {}
    if cdt.get("cloudflare_zone"):
        cached.setdefault("zone", cdt["cloudflare_zone"])
    target = str(new_ip or "")
    record_type = str(domain_entry.get("record_type") or "A").upper()
    # A/AAAA cannot hold the hostname fallback address. Fall back to a CNAME
    # write for this domain instead of failing every round with invalid_ip.
    if not ddns.is_valid_target(target, record_type) and ddns.is_valid_target(target, "CNAME"):
        record_type = "CNAME"
    result = client.sync(
        str(domain_entry.get("name") or ""),
        target,
        zone=str(domain_entry.get("zone") or ""),
        record_type=record_type,
        ttl=cdt_engine.to_int(domain_entry.get("ttl"), 1) or 1,
        proxied=cdt_engine.to_bool(domain_entry.get("proxied"), False),
        cached=cached,
    )
    if result.get("status") in (ddns.STATUS_SYNCED, ddns.STATUS_UNCHANGED):
        if result.get("zone_id") or result.get("record_id"):
            domain_entry["ddns_cache"] = {
                "zone": str(domain_entry.get("zone") or cached.get("zone") or ""),
                "zone_id": result.get("zone_id") or cached.get("zone_id", ""),
                "record_id": result.get("record_id") or cached.get("record_id", ""),
            }
        if result.get("status") == ddns.STATUS_SYNCED:
            domain_entry["current_ip"] = target
            domain_entry["last_synced_at"] = _now().isoformat(timespec="seconds")
    return result


def domain_by_id(config, domain_id):
    views = cdt_engine.build_domain_views(config)
    for view in views:
        if view["id"] == domain_id:
            for entry in config.get("domains") or []:
                if str(entry.get("name") or "").lower() == view["name"].lower():
                    return entry, view
    return None, None


def sync_plan_domains(config, plan, accounts, client=None, opener=None, sleep=None):
    """Execute every DNS action in a plan; returns per-domain results."""
    results = []
    views = cdt_engine.build_domain_views(config)
    by_id = {view["id"]: view for view in views}
    account_ip = {str(a.get("id")): str(a.get("public_ip") or "") for a in accounts}
    if client is None:
        try:
            client = ddns_client(config, opener=opener, sleep=sleep)
        except CdtPanelError as exc:
            client = None
            client_error = str(exc)
        else:
            client_error = ""
    else:
        client_error = ""
    for action in plan.get("actions") or []:
        if action["kind"] not in (
            cdt_engine.ACTION_DNS,
            cdt_engine.ACTION_DNS_FALLBACK,
            cdt_engine.ACTION_DNS_RESTORE,
        ):
            continue
        view = by_id.get(action.get("domain_id"))
        if view is None:
            continue
        entry = None
        for candidate in config.get("domains") or []:
            if str(candidate.get("name") or "").lower() == view["name"].lower():
                entry = candidate
                break
        if entry is None:
            continue
        target_ip = str(action.get("target_ip") or "")
        if not target_ip and action.get("account_id"):
            target_ip = account_ip.get(str(action["account_id"]), "")
        if client is None:
            results.append(
                {
                    "domain": view["name"],
                    "status": ddns.STATUS_FAILED,
                    "detail": client_error or "Cloudflare 未配置",
                    "ip": target_ip,
                }
            )
            continue
        result = sync_domain(config, entry, target_ip, client=client)
        result["domain"] = view["name"]
        result["reason"] = action.get("reason", "")
        results.append(result)
    return results


# ---------------------------------------------------------------------------
# EIP replacement
# ---------------------------------------------------------------------------


def replace_eip(account, config, opener=None, sleep=None, notify=None):
    """Swap one instance's EIP with full rollback.

    Sequence: allocate new -> unbind old -> wait -> bind new -> copy
    bandwidth -> refresh IP -> DNS -> share-bandwidth package -> release
    old. Any failure before DNS rolls back; after DNS it only warns.
    """
    instance_id = str(account.get("instance_id") or "")
    if not instance_id:
        raise CdtPanelError("实例 ID 为空，无法更换 EIP")
    if aliyun_rpc.is_swas_instance_id(instance_id):
        raise CdtPanelError("轻量应用服务器没有 EIP，不能更换 EIP")
    client = client_for(account, opener=opener, sleep=sleep)
    name = str(account.get("name") or instance_id)

    old = client.describe_eip_for_instance(instance_id)
    if not old or not old.get("allocation_id") or not old.get("ip"):
        raise CdtPanelError("该实例当前未绑定 EIP，不能更换 EIP")
    old_ip = old["ip"]
    old_allocation = old["allocation_id"]
    old_bandwidth = old.get("bandwidth") or 0
    old_package = old.get("bandwidth_package_id") or ""

    allocation = client.allocate_eip()
    new_ip = allocation["ip"]
    new_allocation = allocation["allocation_id"]
    state = {"old_unbound": False, "new_bound": False}

    def rollback(reason):
        notes = []
        if state["new_bound"]:
            try:
                client.unassociate_eip(new_allocation, instance_id)
                notes.append("新 EIP 已解绑")
                client.wait_eip_unassociated(instance_id)
            except Exception:
                notes.append("新 EIP 解绑失败")
        try:
            client.release_eip(new_allocation)
            notes.append("新 EIP 已释放")
        except Exception:
            notes.append("新 EIP 释放失败，请到阿里云控制台手动释放")
        if state["old_unbound"]:
            try:
                client.associate_eip(old_allocation, instance_id)
                notes.append("旧 EIP {} 已重新绑回，实例恢复使用旧 IP".format(old_ip))
            except Exception:
                notes.append(
                    "旧 EIP {} 未释放但已解绑，实例当前无公网 IP，请手动处理".format(old_ip)
                )
        else:
            notes.append("旧 EIP {} 未动，实例仍使用旧 IP".format(old_ip))
        note = "；".join(notes)
        detail = notify_templates.eip_rollback_text(name, reason, note)
        if notify is not None:
            try:
                notify("eip_replace", "更换 EIP 失败", detail)
            except Exception:
                pass
        raise CdtPanelError(detail)

    try:
        client.unassociate_eip(old_allocation, instance_id)
        state["old_unbound"] = True
        client.wait_eip_unassociated(instance_id)
    except CdtPanelError as exc:
        rollback("解绑旧 EIP 失败：{}".format(exc))
    except Exception as exc:
        rollback("解绑旧 EIP 失败：{}".format(aliyun_rpc.brief_error(exc)))

    try:
        client.associate_eip(new_allocation, instance_id)
        state["new_bound"] = True
    except Exception as exc:
        rollback("绑定新 EIP 失败：{}".format(aliyun_rpc.brief_error(exc)))

    if old_bandwidth:
        try:
            client.set_eip_bandwidth(new_allocation, int(old_bandwidth))
        except Exception as exc:
            rollback("设置新 EIP 带宽失败：{}".format(aliyun_rpc.brief_error(exc)))

    try:
        info = client.describe_instances([instance_id]).get(instance_id) or {}
    except Exception as exc:
        rollback("刷新实例 IP 失败：{}".format(aliyun_rpc.brief_error(exc)))
        info = {}
    public_ip = str(info.get("public_ip") or "")
    if public_ip != new_ip:
        rollback("刷新后实例 IP 仍为 {}，不是新 EIP {}".format(public_ip or "空", new_ip))

    # Deliberately not written to the account yet: if the DNS step below fails
    # we roll back and the stored IP must still describe the old EIP.
    dns_domains = []
    dns_error = ""
    for entry in config.get("domains") or []:
        if str(entry.get("current_account_id") or "") != str(account.get("id") or ""):
            continue
        try:
            result = sync_domain(config, entry, new_ip)
        except Exception as exc:
            dns_error = "DNS 同步失败：{} 未指向新 IP {}（{}）".format(
                entry.get("name"), new_ip, aliyun_rpc.brief_error(exc)
            )
            break
        if result.get("status") in (ddns.STATUS_SYNCED, ddns.STATUS_UNCHANGED):
            dns_domains.append(str(entry.get("name") or ""))
        else:
            dns_error = "DNS 同步失败：{} 未指向新 IP {}（{}）".format(
                entry.get("name"), new_ip, result.get("detail", result.get("status"))
            )
            break
    if dns_error:
        rollback(dns_error)

    # DNS now points at the new EIP, so the account record can follow.
    account["public_ip"] = new_ip
    account["eip_allocation_id"] = new_allocation

    warnings = []
    package_note = ""
    if old_package:
        try:
            client.remove_eip_from_package(old_package, old_allocation)
        except Exception as exc:
            warnings.append(
                "旧 EIP 移出共享带宽包失败（{}），请手动移出".format(aliyun_rpc.brief_error(exc))
            )
        try:
            client.add_eip_to_package(old_package, new_allocation)
            package_note = "；新 EIP 已加入共享带宽包 {}".format(old_package)
        except Exception as exc:
            warnings.append(
                "新 EIP 加入共享带宽包失败（{}），请手动加入".format(aliyun_rpc.brief_error(exc))
            )

    try:
        client.release_eip(old_allocation)
    except Exception as exc:
        warnings.append(
            "旧 EIP {} 释放失败（{}），请手动释放".format(old_ip, aliyun_rpc.brief_error(exc))
        )

    warning = "；".join(warnings)
    detail = notify_templates.eip_replace_text(
        name, old_ip, new_ip, dns_domains, package_note, warning
    )
    if notify is not None:
        try:
            notify("eip_replace", "EIP 已更换", detail)
        except Exception:
            pass
    return {
        "old_ip": old_ip,
        "new_ip": new_ip,
        "dns_domains": dns_domains,
        "warning": warning,
        "detail": detail,
    }


# ---------------------------------------------------------------------------
# one reconciliation round
# ---------------------------------------------------------------------------


def run_round(config, state, now=None, opener=None, sleep=None, notify=None, dry_run=False):
    """Refresh, reconcile, execute, sync DNS. Returns a result dict."""
    cdt = cdt_engine.cdt_config(config)
    now = now or _now()
    accounts_cfg = configured_accounts(config)
    billing_cache = (state.get("cdt") or {}).get("billing") if isinstance(state, dict) else None
    if not isinstance(billing_cache, dict):
        billing_cache = {}

    # A dry run still has to read traffic/status to build a meaningful plan;
    # what it must not do is persist anything or touch the cloud's state.
    native_site_cache = {}
    refresh = refresh_accounts(
        config,
        opener=opener,
        sleep=sleep,
        now=now,
        billing_cache=billing_cache,
        native_site_cache=native_site_cache,
    )
    if isinstance(state, dict):
        cdt_state = state.setdefault("cdt", {})
        if isinstance(cdt_state, dict):
            cdt_state["billing"] = billing_cache
            cdt_state["last_refresh_at"] = now.isoformat(timespec="seconds")
            cdt_state["refresh_errors"] = list(refresh["errors"])
            if not dry_run:
                cdt_state["native_site"] = {
                    key: {"site": site, "currency": currency}
                    for key, (site, currency) in native_site_cache.items()
                    if site or currency
                }

    if not cdt.get("enabled"):
        return {
            "enabled": False,
            "dry_run": dry_run,
            "summary": "CDT 调度未启用",
            "refresh": refresh,
            "plan": None,
            "execution": None,
            "ddns": [],
            "alarms": [],
        }

    groups = cdt_engine.build_group_views(config, cdt)
    account_views = [account_view(account, cdt) for account in accounts_cfg]
    domains = cdt_engine.build_domain_views(config)
    flags = cdt_engine.state_flags(state)

    # No groups configured means one implicit pool: use the legacy path so
    # every account and domain is scheduled by the global settings.
    use_groups = groups if groups and cdt.get("use_groups", True) else None
    plan = cdt_engine.plan_reconcile(
        account_views, domains, cdt, now, groups=use_groups, flags=flags
    )

    class _Cloud:
        def start(self, account):
            entry = _entry_for(account["id"])
            client_for(entry, opener=opener, sleep=sleep).start_instance(
                entry.get("instance_id")
            )

        def stop(self, account, stop_charging):
            entry = _entry_for(account["id"])
            client_for(entry, opener=opener, sleep=sleep).stop_instance(
                entry.get("instance_id"), stop_charging=stop_charging
            )

    lookup = {str(account.get("id")): account for account in accounts_cfg}

    def _entry_for(account_id):
        return lookup[str(account_id)]

    class _Dns:
        def set_record(self, domain, ip, reason):
            entry = None
            for candidate in config.get("domains") or []:
                if str(candidate.get("name") or "").lower() == domain["name"].lower():
                    entry = candidate
                    break
            if entry is None:
                return False, "域名 {} 未在配置中找到".format(domain["name"])
            result = sync_domain(config, entry, ip)
            if result.get("status") == ddns.STATUS_SYNCED:
                return True, "{} → {}（{}）".format(domain["name"], ip, result.get("status"))
            if result.get("status") == ddns.STATUS_UNCHANGED:
                return False, "{} 已是 {}（跳过）".format(domain["name"], ip)
            return False, "{} → {} 失败：{}".format(
                domain["name"], ip, result.get("detail", result.get("status"))
            )

    execution = cdt_engine.execute_plan(
        plan,
        account_views,
        domains,
        _Cloud(),
        _Dns(),
        notify=(lambda event, title, body: notify(event, title, body)) if notify else None,
        dry_run=dry_run,
    )

    alarms = []
    # A dry run is a read-only rehearsal: it may compute alarms but must not
    # re-arm them, push messages, or persist anything.
    if dry_run:
        for account in account_views:
            body = cdt_engine.threshold_alarm(account, cdt)
            if body:
                alarms.append(body)
        return {
            "enabled": True,
            "dry_run": True,
            "summary": plan.get("summary", ""),
            "refresh": refresh,
            "plan": plan,
            "execution": execution,
            "alarms": alarms,
            "groups": groups,
        }

    cdt_state = state.setdefault("cdt", {}) if isinstance(state, dict) else {}
    if not isinstance(cdt_state, dict):
        cdt_state = {}
        if isinstance(state, dict):
            state["cdt"] = cdt_state
    alarm_armed = set(str(item) for item in (cdt_state.get("threshold_alarm_armed") or []))
    for account in account_views:
        body = cdt_engine.threshold_alarm(account, cdt)
        key = str(account.get("id"))
        rate = cdt_engine.usage_rate(account)
        if body:
            alarms.append(body)
            # Re-arm only after the usage falls back under the alarm line, so a
            # crossing is reported once instead of every cycle.
            if key not in alarm_armed:
                alarm_armed.add(key)
                if notify is not None and cdt.get("notify_threshold_alarm", True):
                    try:
                        notify("threshold_alarm", "流量告警", body)
                    except Exception:
                        pass
        elif rate is not None and rate < cdt_engine.THRESHOLD_ALARM_PCT:
            alarm_armed.discard(key)
    if isinstance(state, dict):
        cdt_state["threshold_alarm_armed"] = sorted(alarm_armed)

    cdt_engine.apply_assignments_to_config(config, plan, account_views, domains, now)
    cdt_engine.persist_plan_state(state, plan, now)

    return {
        "enabled": True,
        "dry_run": dry_run,
        "summary": plan.get("summary", ""),
        "refresh": refresh,
        "plan": plan,
        "execution": execution,
        "alarms": alarms,
        "groups": groups,
    }


def build_report_accounts(config, evicted_ids=None):
    """Account rows for the daily report, mirroring the panel's fields.

    ``evicted_ids`` comes from the daemon state so the report can print
    「超阈值已跳出」 for accounts currently out of the pool.
    """
    cdt = cdt_engine.cdt_config(config)
    evicted = {str(item) for item in (evicted_ids or [])}
    rows = []
    for account in configured_accounts(config):
        view = account_view(account, cdt)
        rate = cdt_engine.usage_rate(view)
        billing = account.get("billing") if isinstance(account.get("billing"), dict) else {}
        rows.append(
            {
                "name": view["name"],
                "status": view["status"],
                "public_ip": view["public_ip"],
                "traffic_used_gb": view["used_gb"],
                "quota_gb": view["quota_gb"],
                "usage_rate": rate,
                "billing_cost": billing.get("cost"),
                "billing_currency": billing.get("currency") or "",
                "billing_balance": billing.get("balance"),
                "billing_balance_currency": billing.get("balance_currency") or "",
                "evicted": str(view["id"]) in evicted,
            }
        )
    return rows


def daily_report_chunks(config, now=None, state=None):
    now = now or _now()
    evicted_ids = []
    if isinstance(state, dict):
        cdt_state = state.get("cdt")
        if isinstance(cdt_state, dict):
            evicted_ids = cdt_state.get("evicted_ids") or []
    accounts = build_report_accounts(config, evicted_ids)
    site_name = cdt_engine.cdt_config(config).get("site_name") or "AliCloud"
    return notify_templates.build_daily_report(
        accounts, now.strftime("%Y-%m-%d"), site_name
    )
