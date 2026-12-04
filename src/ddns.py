#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Cloudflare DDNS client used by the flow-scheduling groups."""

import ipaddress
import json
import re
import time
import urllib.error
import urllib.parse
import urllib.request


CF_API = "https://api.cloudflare.com/client/v4"
CF_TIMEOUT_SECONDS = 12
CF_RETRIES = 2

STATUS_SYNCED = "synced"
STATUS_UNCHANGED = "unchanged"
STATUS_INVALID_IP = "invalid_ip"
STATUS_NO_RECORD = "no_record"
STATUS_FAILED = "failed"
STATUS_CONFLICT = "conflict"


class CloudflareError(RuntimeError):
    pass


def is_valid_ip(value):
    try:
        ipaddress.ip_address(str(value or "").strip())
        return True
    except ValueError:
        return False


def is_valid_target(value, record_type="A"):
    """A/AAAA need a literal address; CNAME takes a hostname.

    ``fallback_address`` is allowed to be a hostname, so a group whose record
    type is A would otherwise fail forever with ``invalid_ip`` whenever it
    fell back.
    """
    record_type = str(record_type or "A").upper()
    if record_type == "CNAME":
        text = str(value or "").strip().rstrip(".")
        return bool(text) and bool(
            re.match(r"^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$", text)
        )
    return is_valid_ip(value)


def derive_zone(domain):
    """example.com -> example.com; a.b.example.com -> example.com."""
    value = str(domain or "").strip()
    parts = value.split(".", 1)
    if len(parts) < 2:
        return value
    if "." not in parts[1]:
        return value
    return parts[1]


class CloudflareClient:
    def __init__(self, token, opener=None, sleep=None, base_url=None):
        self.token = str(token or "").strip()
        self.opener = opener or urllib.request.urlopen
        self.sleep = sleep or time.sleep
        self.base_url = (base_url or CF_API).rstrip("/")

    def _request(self, method, path, params=None, payload=None):
        if not self.token:
            raise CloudflareError("Cloudflare API Token 未配置")
        url = self.base_url + path
        if params:
            url += "?" + urllib.parse.urlencode(params)
        data = None
        headers = {
            "Authorization": "Bearer " + self.token,
            "Content-Type": "application/json",
        }
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
        last_error = None
        for attempt in range(1, CF_RETRIES + 1):
            request = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with self.opener(request, timeout=CF_TIMEOUT_SECONDS) as response:
                    body = response.read()
                break
            except urllib.error.HTTPError as exc:
                raw = b""
                try:
                    raw = exc.read()
                except Exception:
                    raw = b""
                raise CloudflareError(
                    "Cloudflare HTTP {}: {}".format(
                        exc.code, raw.decode("utf-8", "replace")[:300]
                    )
                )
            except Exception as exc:
                last_error = exc
                if attempt >= CF_RETRIES:
                    raise CloudflareError("Cloudflare 请求失败：{}".format(exc))
                self.sleep(1)
        else:  # pragma: no cover - loop always breaks or raises
            raise CloudflareError("Cloudflare 请求失败：{}".format(last_error))
        try:
            envelope = json.loads(body.decode("utf-8"))
        except ValueError:
            raise CloudflareError("Cloudflare 返回解析失败")
        if not envelope.get("success"):
            raise CloudflareError(
                "Cloudflare API 错误：{}".format(envelope.get("errors"))
            )
        return envelope.get("result")

    def find_zone_id(self, zone):
        zones = self._request("GET", "/zones", {"name": zone, "per_page": "5"}) or []
        for item in zones:
            if item.get("name") == zone:
                return item.get("id")
        raise CloudflareError("Zone 未找到: {}".format(zone))

    def find_record(self, zone_id, name, record_type="A"):
        records = (
            self._request(
                "GET",
                "/zones/{}/dns_records".format(zone_id),
                {"name": name, "type": record_type, "per_page": "10"},
            )
            or []
        )
        if len(records) > 1:
            raise CloudflareError("同名存在多条记录，请先手动整理：{} {}".format(record_type, name))
        return records[0] if records else None

    def get_record(self, zone_id, record_id):
        try:
            record = self._request("GET", "/zones/{}/dns_records/{}".format(zone_id, record_id))
        except CloudflareError:
            return None
        if not isinstance(record, dict) or not record.get("id"):
            return None
        return record

    def sync(self, domain, new_ip, zone="", record_type="A", ttl=1, proxied=False, cached=None):
        record_type = str(record_type or "A").upper()
        if not is_valid_target(new_ip, record_type):
            return {
                "status": STATUS_INVALID_IP,
                "ip": new_ip,
                "detail": "{} 记录不接受该值 {}".format(record_type, new_ip),
            }
        ttl = int(ttl or 1) or 1
        try:
            return self._sync_once(domain, new_ip, zone, record_type, ttl, proxied, cached)
        except CloudflareError as exc:
            status = STATUS_CONFLICT if "多条记录" in str(exc) else STATUS_FAILED
            return {"status": status, "ip": new_ip, "detail": str(exc)[:300]}

    def _sync_once(self, domain, new_ip, zone, record_type, ttl, proxied, cached):
        zone_id = ""
        record = None
        cached = cached if isinstance(cached, dict) else {}
        if cached.get("zone_id") and cached.get("record_id"):
            zone_id = str(cached["zone_id"])
            got = self.get_record(zone_id, str(cached["record_id"]))
            if got and str(got.get("name", "")).lower() == str(domain).lower():
                record = got
        if record is None:
            zone_name = (
                str(zone or "").strip()
                or str(cached.get("zone") or "").strip()
                or derive_zone(domain)
            )
            zone_id = self.find_zone_id(zone_name)
            record = self.find_record(zone_id, domain, record_type)
        if record is None:
            return {
                "status": STATUS_NO_RECORD,
                "ip": new_ip,
                "zone_id": zone_id,
                "detail": "Cloudflare 上没有该记录，请先创建",
            }
        record_id = str(record.get("id"))
        current = str(record.get("content", "") or "")
        if current == new_ip:
            return {
                "status": STATUS_UNCHANGED,
                "changed": False,
                "ip": new_ip,
                "previous": current,
                "zone_id": zone_id,
                "record_id": record_id,
            }
        self._request(
            "PUT",
            "/zones/{}/dns_records/{}".format(zone_id, record_id),
            None,
            {
                "type": record_type,
                "name": domain,
                "content": new_ip,
                "ttl": ttl,
                "proxied": bool(proxied),
            },
        )
        after = self.get_record(zone_id, record_id) or self.find_record(zone_id, domain, record_type)
        if after and str(after.get("content", "") or "") == new_ip:
            return {
                "status": STATUS_SYNCED,
                "changed": True,
                "ip": new_ip,
                "previous": current,
                "zone_id": zone_id,
                "record_id": record_id,
            }
        return {
            "status": STATUS_FAILED,
            "ip": new_ip,
            "previous": current,
            "zone_id": zone_id,
            "record_id": record_id,
            "detail": "PUT 已发但回读不一致",
        }
