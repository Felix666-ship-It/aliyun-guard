#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Minimal Aliyun RPC client (Signature Version 1.0, HMAC-SHA1).

The scheduling panel needs VPC/EIP and BSS calls that the installed
aliyun-python-sdk-* packages do not wrap conveniently. This module signs
and sends the same requests with urllib only, so the panel also works in
containers where the SDK is absent.
"""

import base64
import datetime as dt
import hashlib
import hmac
import json
import random
import socket
import string
import time
import urllib.error
import urllib.parse
import urllib.request


CDT_DOMAIN = "cdt.aliyuncs.com"
CDT_REGION = "cn-hongkong"
CDT_VERSION = "2021-08-13"
ECS_DOMAIN = "ecs.aliyuncs.com"
ECS_VERSION = "2014-05-26"
VPC_VERSION = "2016-04-28"
BSS_DOMAIN = "business.aliyuncs.com"
BSS_DOMAIN_INTL = "business.ap-southeast-1.aliyuncs.com"
BSS_VERSION = "2017-12-14"

CONNECT_TIMEOUT_SECONDS = 5
READ_TIMEOUT_SECONDS = 15
DEFAULT_RETRIES = 3
EIP_BANDWIDTH_TRIES = (5000, 2000, 1000, 200)
EIP_UNASSOCIATE_TIMEOUT_SECONDS = 60
EIP_UNASSOCIATE_POLL_SECONDS = 2


class AliyunRpcError(RuntimeError):
    """One Aliyun API call failed."""


def percent_encode(value):
    """RFC 3986 encoding used by Aliyun RPC signing (space -> %20)."""
    return urllib.parse.quote(str(value), safe="-_.~")


def signature_nonce():
    return "".join(random.choice(string.ascii_letters + string.digits) for _ in range(32))


def sign_params(ak, sk, action, version, params, now=None, nonce=None):
    signed = {str(k): str(v) for k, v in (params or {}).items()}
    signed["Format"] = "JSON"
    signed["Version"] = version
    signed["AccessKeyId"] = ak
    signed["SignatureMethod"] = "HMAC-SHA1"
    signed["SignatureVersion"] = "1.0"
    signed["SignatureNonce"] = nonce or signature_nonce()
    timestamp = now or dt.datetime.now(dt.timezone.utc)
    signed["Timestamp"] = timestamp.strftime("%Y-%m-%dT%H:%M:%SZ")
    signed["Action"] = action
    canonical = "&".join(
        "{}={}".format(percent_encode(key), percent_encode(signed[key]))
        for key in sorted(signed)
    )
    string_to_sign = "GET&{}&{}".format(percent_encode("/"), percent_encode(canonical))
    digest = hmac.new(
        (sk + "&").encode("utf-8"), string_to_sign.encode("utf-8"), hashlib.sha1
    ).digest()
    signed["Signature"] = base64.b64encode(digest).decode("ascii")
    return signed


def build_url(domain, signed):
    query = "&".join(
        "{}={}".format(percent_encode(key), percent_encode(signed[key]))
        for key in sorted(signed)
    )
    return "https://{}?{}".format(domain, query)


def brief_error(exc, limit=300):
    text = str(exc or "").strip()
    if "RequestID" in text:
        text = text.split("RequestID", 1)[0].strip()
    if len(text) > limit:
        text = text[:limit]
    return text or exc.__class__.__name__


def is_retryable(exc):
    if isinstance(exc, (socket.timeout, TimeoutError, ConnectionError)):
        return True
    text = str(exc).lower()
    for marker in (
        "connection aborted",
        "connection reset",
        "connection refused",
        "timed out",
        "temporarily unavailable",
        "remote end closed",
        "ssl",
    ):
        if marker in text:
            return True
    return False


class RpcClient:
    """Signed RPC client bound to one credential pair."""

    def __init__(self, ak, sk, region="cn-hongkong", opener=None, sleep=None):
        self.ak = str(ak or "").strip()
        self.sk = str(sk or "").strip()
        self.region = str(region or "").strip() or "cn-hongkong"
        self.opener = opener or urllib.request.urlopen
        self.sleep = sleep or time.sleep

    def call(self, domain, version, action, params=None, region=None, retries=DEFAULT_RETRIES):
        payload = dict(params or {})
        region = self.region if region is None else region
        if region and "RegionId" not in payload:
            payload["RegionId"] = region
        last_error = None
        for attempt in range(1, max(1, retries) + 1):
            signed = sign_params(self.ak, self.sk, action, version, payload)
            url = build_url(domain, signed)
            try:
                request = urllib.request.Request(
                    url, headers={"User-Agent": "aliyun-guard-cdt/1.0"}
                )
                with self.opener(request, timeout=READ_TIMEOUT_SECONDS) as response:
                    body = response.read()
                data = json.loads(body.decode("utf-8"))
                if isinstance(data, dict) and data.get("Success") is False:
                    raise AliyunRpcError(
                        str(data.get("Message") or data.get("Code") or "接口返回 Success=false")
                    )
                return data
            except urllib.error.HTTPError as exc:
                raw = b""
                try:
                    raw = exc.read()
                except Exception:
                    raw = b""
                message = raw.decode("utf-8", "replace").strip()
                try:
                    parsed = json.loads(message)
                    message = "{}: {}".format(
                        parsed.get("Code", ""), parsed.get("Message", "")
                    ).strip(": ")
                except ValueError:
                    pass
                raise AliyunRpcError(
                    "阿里云接口错误（HTTP {}）：{}".format(
                        exc.code, brief_error(message) or exc.reason
                    )
                )
            except AliyunRpcError:
                raise
            except Exception as exc:
                last_error = exc
                if attempt >= retries or not is_retryable(exc):
                    raise AliyunRpcError("阿里云网络请求失败：{}".format(brief_error(exc)))
                self.sleep(min(2 ** attempt, 8))
        raise AliyunRpcError("阿里云网络请求失败：{}".format(brief_error(last_error)))

    # ---- ECS ----

    def describe_instances(self, instance_ids, region=None):
        region = region or self.region
        data = self.call(
            "ecs.{}.aliyuncs.com".format(region),
            ECS_VERSION,
            "DescribeInstances",
            {
                "RegionId": region,
                "InstanceIds": json.dumps(list(instance_ids)),
                "PageSize": min(100, max(1, len(list(instance_ids)))),
            },
            region=region,
        )
        items = ((data or {}).get("Instances") or {}).get("Instance") or []
        out = {}
        for item in items:
            eip = (item.get("EipAddress") or {}).get("IpAddress") or ""
            public = eip
            if not public:
                ips = (item.get("PublicIpAddress") or {}).get("IpAddress") or []
                if ips:
                    public = ips[0]
            out[str(item.get("InstanceId", ""))] = {
                "status": str(item.get("Status", "") or ""),
                "public_ip": str(public or ""),
                "instance_type": str(item.get("InstanceType", "") or ""),
                "zone_id": str(item.get("ZoneId", "") or ""),
            }
        return out

    def start_instance(self, instance_id, region=None):
        region = region or self.region
        return self.call(
            "ecs.{}.aliyuncs.com".format(region),
            ECS_VERSION,
            "StartInstance",
            {"RegionId": region, "InstanceId": instance_id},
            region=region,
        )

    def stop_instance(self, instance_id, stop_charging=False, region=None):
        region = region or self.region
        return self.call(
            "ecs.{}.aliyuncs.com".format(region),
            ECS_VERSION,
            "StopInstance",
            {
                "RegionId": region,
                "InstanceId": instance_id,
                "StoppedMode": "StopCharging" if stop_charging else "KeepCharging",
                "Force": "true",
            },
            region=region,
        )

    # ---- CDT ----

    def cdt_traffic_gb(self):
        data = self.call(CDT_DOMAIN, CDT_VERSION, "ListCdtInternetTraffic", {}, region="")
        total = 0.0
        for item in (data or {}).get("TrafficDetails") or []:
            try:
                total += float(item.get("Traffic") or 0)
            except (TypeError, ValueError):
                continue
        return total / (1024.0 ** 3)

    # ---- EIP (VPC) ----

    def _vpc(self, action, params, region=None):
        region = region or self.region
        return self.call(
            "vpc.{}.aliyuncs.com".format(region),
            VPC_VERSION,
            action,
            params,
            region=region,
        )

    def describe_eip_for_instance(self, instance_id, region=None):
        region = region or self.region
        data = self._vpc(
            "DescribeEipAddresses",
            {
                "RegionId": region,
                "InstanceId": instance_id,
                "InstanceType": "EcsInstance",
                "PageSize": "100",
            },
            region=region,
        )
        for item in ((data or {}).get("EipAddresses") or {}).get("EipAddress") or []:
            if str(item.get("InstanceId", "")) != str(instance_id):
                continue
            bandwidth = item.get("Bandwidth")
            try:
                bandwidth = int(bandwidth) if bandwidth is not None else None
            except (TypeError, ValueError):
                bandwidth = None
            package = str(item.get("BandwidthPackageId", "") or "") or None
            return {
                "allocation_id": str(item.get("AllocationId", "") or ""),
                "ip": str(item.get("IpAddress", "") or ""),
                "bandwidth": bandwidth,
                "bandwidth_package_id": package,
                "instance_id": str(item.get("InstanceId", "") or ""),
                "status": str(item.get("Status", "") or ""),
            }
        return None

    def _bandwidth_ladder(self, label, build_params):
        last_error = None
        for bandwidth in EIP_BANDWIDTH_TRIES:
            try:
                return self._vpc("AllocateEipAddress", build_params(bandwidth))
            except AliyunRpcError as exc:
                last_error = exc
                if "SaleValidate" not in str(exc):
                    raise AliyunRpcError("{}失败：{}".format(label, brief_error(exc)))
        raise AliyunRpcError("{}失败：{}".format(label, brief_error(last_error)))

    def allocate_eip(self):
        def build(bandwidth):
            return {
                "RegionId": self.region,
                "InstanceChargeType": "PostPaid",
                "InternetChargeType": "PayByTraffic",
                "Bandwidth": str(bandwidth),
            }

        data = self._bandwidth_ladder("申请 EIP", build)
        allocation_id = str((data or {}).get("AllocationId", "") or "")
        ip = str((data or {}).get("EipAddress", "") or "")
        if not allocation_id or not ip:
            raise AliyunRpcError("申请 EIP 失败：阿里云未返回 EIP 信息")
        return {"allocation_id": allocation_id, "ip": ip}

    def unassociate_eip(self, allocation_id, instance_id):
        self._vpc(
            "UnassociateEipAddress",
            {
                "RegionId": self.region,
                "AllocationId": allocation_id,
                "InstanceId": instance_id,
                "InstanceType": "EcsInstance",
            },
        )

    def associate_eip(self, allocation_id, instance_id):
        self._vpc(
            "AssociateEipAddress",
            {
                "RegionId": self.region,
                "AllocationId": allocation_id,
                "InstanceId": instance_id,
                "InstanceType": "EcsInstance",
            },
        )

    def wait_eip_unassociated(self, instance_id, timeout=EIP_UNASSOCIATE_TIMEOUT_SECONDS):
        deadline = time.time() + max(1, timeout)
        while True:
            try:
                if self.describe_eip_for_instance(instance_id) is None:
                    return
            except AliyunRpcError:
                pass
            if time.time() >= deadline:
                raise AliyunRpcError(
                    "解绑旧 EIP 后 {} 秒实例仍显示已绑定，超时".format(timeout)
                )
            self.sleep(EIP_UNASSOCIATE_POLL_SECONDS)

    def set_eip_bandwidth(self, allocation_id, bandwidth):
        last_error = None
        for candidate in EIP_BANDWIDTH_TRIES:
            try:
                self._vpc(
                    "ModifyEipAddressAttribute",
                    {
                        "RegionId": self.region,
                        "AllocationId": allocation_id,
                        "Bandwidth": str(candidate),
                    },
                )
                return
            except AliyunRpcError as exc:
                last_error = exc
                if "SaleValidate" not in str(exc):
                    raise AliyunRpcError("设置 EIP 带宽失败：{}".format(brief_error(exc)))
        raise AliyunRpcError("设置 EIP 带宽失败：{}".format(brief_error(last_error)))

    def remove_eip_from_package(self, package_id, allocation_id):
        self._vpc(
            "RemoveCommonBandwidthPackageIp",
            {
                "RegionId": self.region,
                "BandwidthPackageId": package_id,
                "IpInstanceId": allocation_id,
            },
        )

    def add_eip_to_package(self, package_id, allocation_id):
        self._vpc(
            "AddCommonBandwidthPackageIp",
            {
                "RegionId": self.region,
                "BandwidthPackageId": package_id,
                "IpInstanceId": allocation_id,
                "IpType": "EIP",
            },
        )

    def release_eip(self, allocation_id):
        self._vpc(
            "ReleaseEipAddress",
            {"RegionId": self.region, "AllocationId": allocation_id},
        )

    # ---- BSS billing ----

    def native_site(self):
        """账号实际所属站点，由阿里云自己回答。

        ``QueryAccountBalance`` 只在该账号所属站点的域名下成功，跨站返回
        ``AuthSiteFail: auth site failed``。这比任何本地默认值可靠：旧版本给
        香港实例写死过 global，结果「国际站 / $」与真实的中国站 CNY 账户不符。
        返回 (site, currency)；两个域名都失败时返回 (None, None)。
        """
        for domain, site, currency in (
            (BSS_DOMAIN, "cn", "CNY"),
            (BSS_DOMAIN_INTL, "global", "USD"),
        ):
            try:
                data = self.call(domain, BSS_VERSION, "QueryAccountBalance", {}, region="")
            except AliyunRpcError:
                continue
            payload = (data or {}).get("Data")
            if not isinstance(payload, dict):
                continue
            native = str(payload.get("Currency") or "").strip().upper()
            if native in ("CNY", "USD"):
                currency = native
            return site, currency
        return None, None

    def billing(self, currency="USD", cycle=None):
        cycle = cycle or dt.datetime.now(dt.timezone(dt.timedelta(hours=8))).strftime("%Y-%m")
        domains = [BSS_DOMAIN_INTL, BSS_DOMAIN]
        if str(currency).upper() == "CNY":
            domains = [BSS_DOMAIN, BSS_DOMAIN_INTL]
        cost = None
        last_error = None
        for action in ("DescribeInstanceBill", "QueryBillOverview"):
            for domain in domains:
                try:
                    data = self.call(
                        domain, BSS_VERSION, action, {"BillingCycle": cycle}, region=""
                    )
                except AliyunRpcError as exc:
                    last_error = exc
                    continue
                container = (data or {}).get("Data")
                if not isinstance(container, dict):
                    last_error = AliyunRpcError("BSS 返回缺少 Data 字段")
                    continue
                items = container.get("Items")
                if isinstance(items, dict):
                    items = items.get("Item") or []
                total = 0.0
                for item in items or []:
                    try:
                        total += float(item.get("PretaxAmount") or 0)
                    except (TypeError, ValueError):
                        continue
                cost = total
                if container.get("BillingCycle"):
                    cycle = str(container["BillingCycle"])
                break
            if cost is not None:
                break
        if cost is None:
            detail = brief_error(last_error) if last_error is not None else "无可用账单接口"
            raise AliyunRpcError("BSS 账单查询失败：{}".format(detail))
        result = {
            "cost": round(cost, 6),
            "currency": str(currency).upper(),
            "cycle": cycle,
            "balance": None,
            "balance_currency": str(currency).upper(),
        }
        for domain in domains:
            try:
                data = self.call(domain, BSS_VERSION, "QueryAccountBalance", {}, region="")
            except AliyunRpcError:
                continue
            payload = (data or {}).get("Data") or {}
            available = payload.get("AvailableAmount")
            if available is None:
                continue
            try:
                result["balance"] = round(float(available), 2)
            except (TypeError, ValueError):
                continue
            if payload.get("Currency"):
                result["balance_currency"] = str(payload["Currency"])
            break
        return result


SITE_KEYS = ("cn", "global")

SITE_ALIASES = {
    "cn": "cn",
    "china": "cn",
    "zh": "cn",
    "global": "global",
    "international": "global",
    "intl": "global",
}

SITE_BILLING_PRESETS = {
    "cn": {
        "site": "china",
        "endpoint": "business.aliyuncs.com",
        "region": "cn-hangzhou",
        "currency_code": "CNY",
        "currency_symbol": "¥",
    },
    "global": {
        "site": "international",
        "endpoint": "business.ap-southeast-1.aliyuncs.com",
        "region": "ap-southeast-1",
        "currency_code": "USD",
        "currency_symbol": "$",
    },
}


def site_key(value):
    """把任意站点写法折成 cn / global；认不出时返回 None。"""
    return SITE_ALIASES.get(str(value or "").strip().lower())


def normalize_site(value, default="global"):
    key = site_key(value)
    if key:
        return key
    return default if default in SITE_KEYS else "global"


def site_from_billing(billing):
    """账单配置里能读出的站点。

    ``site="custom"`` 表示用户自己配了端点（可能是任意区域/币种），它不携带
    站点信息，直接返回 None —— 否则反推出来的币种会反过来改写实例的真实站点。
    """
    if not isinstance(billing, dict):
        return None
    raw_site = str(billing.get("site") or "").strip().lower()
    key = site_key(raw_site)
    if key:
        return key
    if raw_site == "custom":
        return None
    currency = str(billing.get("currency_code") or "").strip().upper()
    if currency == "CNY":
        return "cn"
    if currency == "USD":
        return "global"
    return None


def billing_for_site(site):
    return dict(SITE_BILLING_PRESETS[normalize_site(site)])


# 地域是事实，站点是可配置项。中国站地域都以 cn- 开头，但香港属国际站，
# 所以单列出来。配置两侧冲突时用地域裁决，避免旧版本写死的默认站点压过真实值。
GLOBAL_CN_REGIONS = ("cn-hongkong",)


def site_for_region(region):
    value = str(region or "").strip().lower()
    if not value:
        return None
    for prefix in GLOBAL_CN_REGIONS:
        if value == prefix or value.startswith(prefix + "-"):
            return "global"
    if value.startswith("cn-"):
        return "cn"
    return "global"


def currency_for_site(site):
    return "CNY" if normalize_site(site) == "cn" else "USD"


def is_swas_instance_id(instance_id):
    """Lightweight servers use UUID-shaped ids; ECS ids always start with i-."""
    value = str(instance_id or "").strip()
    return bool(value) and not value.startswith("i-")
