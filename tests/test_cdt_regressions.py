"""Regression tests for the defects found in the CDT scheduling review.

Each test names the concrete symptom it pins down, so a later refactor that
reintroduces the bug fails here instead of silently degrading in production.
"""
import datetime as dt
import json
import sys
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))
sys.path.insert(0, str(ROOT / "tests"))

import aliyun_guard as guard
import cdt_actions
import cdt_engine as engine
import cdt_panel
import ddns
import web_actions
from test_cdt_panel import ConfigSandbox, base_config, make_account, make_domain


def utc(hour=0, minute=0):
    return dt.datetime(2026, 7, 16, hour, minute, tzinfo=dt.timezone.utc)


def account(ident="a", used=10.0, **kw):
    data = {
        "id": ident,
        "name": ident.upper(),
        "instance_id": "i-" + ident,
        "region": "cn-hongkong",
        "quota_gb": 200.0,
        "used_gb": used,
        "status": "Running",
        "public_ip": "1.1.1.1",
        "ddns_enabled": True,
        "group_ids": [],
    }
    data.update(kw)
    return data


def domain(ident="d", current=None, ip="1.1.1.1", group="", order=0, record_type="A"):
    return {
        "id": ident,
        "order": order,
        "name": ident + ".example.com",
        "zone": "example.com",
        "priority": 0,
        "record_type": record_type,
        "ttl": 1,
        "proxied": False,
        "current_account_id": current,
        "current_ip": ip,
        "fallback_active": False,
        "enabled": True,
        "group_id": group,
    }


def cdt_cfg(**kw):
    value = dict(engine.DEFAULT_CDT_CONFIG)
    value.update(kw)
    return value


class FakeCloud:
    """Reads the configured row so a per-account usage stays per-account;
    ``traffic`` overrides every row when a test needs to move the value."""

    traffic = None
    # (site, currency) that 阿里云 reports for this credential; None mirrors an
    # account too restricted to answer QueryAccountBalance.
    native = (None, None)

    def __init__(self, account_row):
        self.account = account_row

    def cdt_traffic_gb(self):
        if FakeCloud.traffic is not None:
            return FakeCloud.traffic
        return float(self.account.get("traffic_gb") or 0.0)

    def describe_instances(self, ids, region=None):
        return {
            ids[0]: {
                "status": self.account.get("status") or "Running",
                "public_ip": self.account.get("public_ip") or "",
            }
        }

    def billing(self, currency="USD"):
        return {"cost": 0.0, "currency": currency, "balance": 0.0}

    def native_site(self):
        return FakeCloud.native


class TimeModeTests(unittest.TestCase):
    def test_auto_mode_switches_on_interval(self):
        """switch_mode=time with no fixed time used to never switch anything."""
        conf = cdt_cfg(
            switch_mode="time",
            custom_interval_minutes=60,
            interval_start_time="00:00:00",
        )
        plan = engine.plan_reconcile(
            [account("a", 60.0), account("b", 10.0, public_ip="2.2.2.2")],
            [domain("d", current="a")],
            conf,
            utc(13, 0),
            flags={"last_switch_at": utc(11, 0)},
        )
        dns = [item for item in plan["actions"] if item["kind"] == engine.ACTION_DNS]
        self.assertEqual(len(dns), 1)
        self.assertEqual(dns[0]["reason"], "interval_switch")

    def test_auto_mode_keeps_fixed_time_when_configured(self):
        conf = cdt_cfg(switch_mode="time", fixed_switch_time="12:00")
        plan = engine.plan_reconcile(
            [account("a", 60.0), account("b", 10.0, public_ip="2.2.2.2")],
            [domain("d", current="a")],
            conf,
            utc(12, 5),
            flags={},
        )
        dns = [item for item in plan["actions"] if item["kind"] == engine.ACTION_DNS]
        self.assertEqual(dns[0]["reason"], "fixed_time")


class FallbackRecordTypeTests(unittest.TestCase):
    def test_hostname_fallback_becomes_cname(self):
        """A hostname fallback used to fail forever with invalid_ip on an A record."""
        config = {"cdt": {"cloudflare_token": "t", "cloudflare_zone": ""},
                  "domains": [{"name": "a.example.com", "zone": "", "record_type": "A",
                               "ttl": 1, "proxied": False, "ddns_cache": {}}]}
        captured = {}

        class FakeCf:
            def sync(self, domain_name, ip, **kwargs):
                captured.update(kwargs)
                return {"status": "synced", "zone_id": "z", "record_id": "r", "ip": ip}

        result = cdt_panel.sync_domain(
            config, config["domains"][0], "fallback.example.xyz", client=FakeCf()
        )
        self.assertEqual(captured["record_type"], "CNAME")
        self.assertEqual(result["status"], "synced")

    def test_ip_stays_a_record(self):
        config = {"cdt": {"cloudflare_token": "t"},
                  "domains": [{"name": "a.example.com", "record_type": "A", "ttl": 1}]}
        captured = {}

        class FakeCf:
            def sync(self, domain_name, ip, **kwargs):
                captured.update(kwargs)
                return {"status": "synced", "zone_id": "z", "record_id": "r"}

        cdt_panel.sync_domain(config, config["domains"][0], "9.9.9.9", client=FakeCf())
        self.assertEqual(captured["record_type"], "A")

    def test_cname_validation(self):
        self.assertTrue(ddns.is_valid_target("fallback.example.xyz", "CNAME"))
        self.assertTrue(ddns.is_valid_target("9.9.9.9", "CNAME"))  # literal IP is legal for CNAME
        self.assertTrue(ddns.is_valid_target("9.9.9.9", "A"))
        self.assertFalse(ddns.is_valid_target("fallback.example.xyz", "A"))
        self.assertFalse(ddns.is_valid_target("", "CNAME"))


class GroupDomainCoverageTests(unittest.TestCase):
    def test_ungrouped_domain_falls_back(self):
        """An ungrouped domain used to get no action at all."""
        groups = [{"id": "g1", "name": "g1", "switch_mode": "load_balance"}]
        plan = engine.plan_reconcile(
            [account("a", group_ids=["g1"])],
            [domain("d", current="a", group="")],
            cdt_cfg(),
            utc(),
            groups=groups,
            flags={},
        )
        fallback = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS_FALLBACK]
        self.assertEqual(len(fallback), 1)
        self.assertEqual(fallback[0]["reason"], "ungrouped")
        self.assertIn("d", plan["fallback_domain_ids"])

    def test_every_domain_in_group_is_assigned(self):
        """Only the first domain of a group used to be scheduled."""
        groups = [{"id": "g1", "name": "g1", "switch_mode": "load_balance"}]
        plan = engine.plan_reconcile(
            [account("a", group_ids=["g1"])],
            [
                domain("one", current="a", group="g1", order=0),
                domain("two", current="a", group="g1", order=1),
            ],
            cdt_cfg(),
            utc(),
            groups=groups,
            flags={},
        )
        self.assertEqual(set(plan["assignments"]), {"one", "two"})

    def test_stale_second_domain_resyncs(self):
        groups = [{"id": "g1", "name": "g1", "switch_mode": "load_balance"}]
        plan = engine.plan_reconcile(
            [account("a", group_ids=["g1"], public_ip="5.5.5.5")],
            [
                domain("one", current="a", ip="5.5.5.5", group="g1", order=0),
                domain("two", current="a", ip="9.9.9.9", group="g1", order=1),
            ],
            cdt_cfg(),
            utc(),
            groups=groups,
            flags={},
        )
        resync = [
            a for a in plan["actions"]
            if a["kind"] == engine.ACTION_DNS and a["domain_id"] == "two"
        ]
        self.assertEqual(len(resync), 1)
        self.assertEqual(resync[0]["reason"], "ip_changed")


class ThresholdAlarmTests(unittest.TestCase):
    def _config(self):
        config = base_config(accounts=[make_account("a", used=170.0)], domains=[])
        config["cdt"]["enabled"] = True
        config["cdt"]["daily_report_enabled"] = False
        config["telegram"] = {"bot_token": "t", "chat_id": "1", "timeout_seconds": 5}
        return config

    def _count(self, pushed):
        return len([item for item in pushed if "已达到 80%" in item])

    def test_alarm_fires_once_and_rearms(self):
        """The 80% alarm used to push on every cycle."""
        with ConfigSandbox(self._config()):
            pushed = []
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)), \
                 mock.patch.object(cdt_panel, "ddns_client", side_effect=cdt_panel.CdtPanelError("x")), \
                 mock.patch.object(guard, "send_telegram_message", lambda t, x: pushed.append(x)):
                FakeCloud.traffic = 170.0
                guard.run_cdt_round(force=True, notify_events=True)
                self.assertEqual(self._count(pushed), 1)
                guard.run_cdt_round(force=True, notify_events=True)
                self.assertEqual(self._count(pushed), 1, "alarm repeated without recovery")
                FakeCloud.traffic = 100.0
                guard.run_cdt_round(force=True, notify_events=True)
                FakeCloud.traffic = 170.0
                guard.run_cdt_round(force=True, notify_events=True)
                self.assertEqual(self._count(pushed), 2, "alarm did not re-arm after recovery")


class DailyReportTests(unittest.TestCase):
    def test_report_shows_evicted_account(self):
        """The evicted set used to be hardcoded empty."""
        config = base_config(accounts=[make_account("a", used=199.0)], domains=[])
        config["cdt"]["enabled"] = True
        state = {"cdt": {"evicted_ids": ["a"]}}
        with ConfigSandbox(config):
            chunks = cdt_panel.daily_report_chunks(guard.load_config(), state=state)
        self.assertIn("超阈值已跳出", chunks[0]["text"])

    def test_report_without_state_has_no_eviction_claim(self):
        config = base_config(accounts=[make_account("a", used=10.0)], domains=[])
        with ConfigSandbox(config):
            chunks = cdt_panel.daily_report_chunks(guard.load_config())
        self.assertNotIn("超阈值已跳出", chunks[0]["text"])


class IntervalGateTests(unittest.TestCase):
    def test_interval_blocks_and_force_bypasses(self):
        """check_interval_minutes used to be a dead setting."""
        config = base_config(accounts=[make_account("a")], domains=[])
        config["cdt"]["enabled"] = True
        config["cdt"]["check_interval_minutes"] = 30
        config["cdt"]["daily_report_enabled"] = False
        with ConfigSandbox(config) as box:
            state = box.state()
            state["cdt"] = {
                "last_refresh_at": dt.datetime.now().astimezone().isoformat(timespec="seconds")
            }
            box.state_file.write_text(json.dumps(state), encoding="utf-8")
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)):
                self.assertIsNone(guard.run_cdt_round(notify_events=False))
                self.assertIsNotNone(guard.run_cdt_round(force=True, notify_events=False))

    def test_interval_due_without_history(self):
        config = base_config(accounts=[], domains=[])
        config["cdt"]["check_interval_minutes"] = 30
        self.assertTrue(guard.cdt_interval_due(config, {}))

    def test_interval_due_after_elapsed(self):
        config = base_config(accounts=[], domains=[])
        config["cdt"]["check_interval_minutes"] = 5
        state = {"cdt": {"last_refresh_at": "2026-07-16T00:00:00+00:00"}}
        self.assertTrue(
            guard.cdt_interval_due(
                config, state, now=dt.datetime(2026, 7, 16, 0, 6, tzinfo=dt.timezone.utc)
            )
        )
        self.assertFalse(
            guard.cdt_interval_due(
                config, state, now=dt.datetime(2026, 7, 16, 0, 3, tzinfo=dt.timezone.utc)
            )
        )


class DryRunTests(unittest.TestCase):
    def test_dry_run_has_no_side_effects(self):
        """A dry run used to write config, state and push messages."""
        config = base_config(
            accounts=[make_account("a", used=199.0), make_account("b", used=10.0, ip="2.2.2.2")],
            domains=[make_domain()],
        )
        config["cdt"]["enabled"] = True
        config["telegram"] = {"bot_token": "t", "chat_id": "1", "timeout_seconds": 5}
        with ConfigSandbox(config) as box:
            pushed = []
            state_before = box.state()
            mtime_before = box.config_file.stat().st_mtime_ns
            time.sleep(0.01)
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)), \
                 mock.patch.object(cdt_panel, "ddns_client", side_effect=cdt_panel.CdtPanelError("x")), \
                 mock.patch.object(guard, "send_telegram_message", lambda t, x: pushed.append(x)):
                result = guard.run_cdt_round(dry_run=True, force=True, notify_events=True)
            self.assertEqual(pushed, [])
            self.assertEqual(box.config_file.stat().st_mtime_ns, mtime_before)
            self.assertEqual(box.state(), state_before)
            self.assertTrue(result["plan"]["actions"])
            self.assertTrue(result["dry_run"])


class IndexValidationTests(unittest.TestCase):
    def test_negative_index_does_not_overwrite(self):
        """index=-1 used to address the last row and overwrite it."""
        payloads = {
            "account": (
                cdt_actions.save_account,
                {"name": "EVIL", "region": "r", "instance_id": "i-evil",
                 "access_key_id": "k", "access_key_secret": "s", "quota_gb": 200,
                 "daily_on_time": "08:00", "daily_off_time": "20:00"},
                "accounts",
            ),
            "group": (cdt_actions.save_group, {"name": "EVIL"}, "groups"),
            "domain": (cdt_actions.save_domain, {"name": "evil.example.com"}, "domains"),
        }
        for label, (function, payload, key) in payloads.items():
            base = base_config(accounts=[make_account("a"), make_account("b")])
            base["groups"] = [{"name": "g1"}, {"name": "g2"}]
            base["domains"] = [dict(make_domain("a.example.com")), dict(make_domain("b.example.com"))]
            with ConfigSandbox(base) as box:
                with self.assertRaises(cdt_actions.CdtActionError):
                    function(guard, payload, index=-1)
                names = [row.get("name") for row in box.load()[key]]
                self.assertNotIn("EVIL", names, label)
                self.assertNotIn("evil.example.com", names, label)

    def test_out_of_range_index_rejected(self):
        with ConfigSandbox(base_config(accounts=[make_account("a")])):
            with self.assertRaises(cdt_actions.CdtActionError):
                cdt_actions.save_account(
                    guard,
                    {"name": "X", "region": "r", "instance_id": "i-x",
                     "access_key_id": "k", "access_key_secret": "s", "quota_gb": 200,
                     "daily_on_time": "08:00", "daily_off_time": "20:00"},
                    index=5,
                )


class NotificationGateTests(unittest.TestCase):
    def test_no_notify_still_runs_scheduling(self):
        """Bot /check passes no_notify=True and used to skip all CDT work."""
        source = (ROOT / "src" / "aliyun_guard.py").read_text(encoding="utf-8")
        self.assertIn("notify_events=not no_notify", source)
        self.assertNotIn(
            "if not no_notify:\n        try:\n            run_cdt_round", source
        )


class ConcurrencyTests(unittest.TestCase):
    def test_manual_operations_take_cycle_lock(self):
        """Manual refresh/sync/assign used to race the scheduler and clobber config."""
        source = (ROOT / "src" / "cdt_actions.py").read_text(encoding="utf-8")
        for name in ("refresh_accounts", "sync_domains", "assign_domain"):
            body = source[source.index("def " + name):]
            cut = body.index("\ndef ", 5) if "\ndef " in body[5:] else len(body)
            self.assertIn("_exclusive(", body[:cut], name)

    def test_exclusive_raises_when_busy(self):
        class BusyGuard:
            def cycle_lock(self):
                import contextlib

                @contextlib.contextmanager
                def locked():
                    yield False

                return locked()

        with self.assertRaises(cdt_actions.CdtActionError) as ctx:
            with cdt_actions._exclusive(BusyGuard(), "测试"):
                pass
        self.assertEqual(ctx.exception.status, 409)


class EipRollbackTests(unittest.TestCase):
    def test_dns_failure_does_not_keep_new_ip(self):
        """The account's IP used to be overwritten before DNS had moved."""
        account = make_account("a")
        config = base_config(accounts=[account], domains=[make_domain("a.example.com")])

        class FakeClient:
            def describe_eip_for_instance(self, instance_id):
                return {"allocation_id": "old", "ip": "1.2.3.4", "bandwidth": 0,
                        "bandwidth_package_id": None}

            def allocate_eip(self):
                return {"allocation_id": "new", "ip": "9.9.9.9"}

            def unassociate_eip(self, allocation, instance):
                pass

            def wait_eip_unassociated(self, instance, timeout=0):
                pass

            def associate_eip(self, allocation, instance):
                pass

            def release_eip(self, allocation):
                pass

            def describe_instances(self, ids, region=None):
                return {ids[0]: {"status": "Running", "public_ip": "9.9.9.9"}}

        with ConfigSandbox(config):
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeClient()), \
                 mock.patch.object(
                     cdt_panel, "sync_domain",
                     return_value={"status": "failed", "detail": "nope"},
                 ):
                with self.assertRaises(cdt_panel.CdtPanelError):
                    cdt_panel.replace_eip(account, guard.load_config())
        # The in-memory account must still describe the old EIP after rollback.
        self.assertEqual(account.get("public_ip"), "1.2.3.4")


class MultiGroupTests(unittest.TestCase):
    def test_account_in_two_groups_stops_once(self):
        """An account sharing two groups used to queue 2-3 StopInstance calls."""
        groups = [
            {"id": "g1", "name": "g1", "switch_mode": "load_balance"},
            {"id": "g2", "name": "g2", "switch_mode": "load_balance"},
        ]
        plan = engine.plan_reconcile(
            [
                account("a", 199.0, group_ids=["g1", "g2"]),
                account("b", 10.0, group_ids=["g1"], public_ip="2.2.2.2"),
                account("c", 10.0, group_ids=["g2"], public_ip="3.3.3.3"),
            ],
            [domain("one", current="a", group="g1", order=0),
             domain("two", current="a", group="g2", order=1)],
            cdt_cfg(exclusion_action="stop"),
            utc(),
            groups=groups,
            flags={},
        )
        stops = [a for a in plan["actions"] if a["kind"] == engine.ACTION_STOP]
        self.assertEqual(len(stops), 1, [(s["account_id"], s["reason"]) for s in stops])
        self.assertEqual(plan["evicted_ids"], ["a"])

    def test_evicted_ids_are_unique(self):
        groups = [
            {"id": "g1", "name": "g1", "switch_mode": "load_balance"},
            {"id": "g2", "name": "g2", "switch_mode": "load_balance"},
        ]
        plan = engine.plan_reconcile(
            [
                account("a", 199.0, group_ids=["g1", "g2"]),
                account("b", 10.0, group_ids=["g1"], public_ip="2.2.2.2"),
                account("c", 10.0, group_ids=["g2"], public_ip="3.3.3.3"),
            ],
            [domain("one", current="a", group="g1", order=0),
             domain("two", current="a", group="g2", order=1)],
            cdt_cfg(),
            utc(),
            groups=groups,
            flags={},
        )
        self.assertEqual(plan["evicted_ids"], ["a"])


class AnchorRoundTripTests(unittest.TestCase):
    def test_persisted_anchor_is_usable_next_round(self):
        """State round-trips datetimes as ISO strings; feeding the raw string
        back into interval arithmetic used to raise TypeError on round two."""
        conf = cdt_cfg(
            switch_mode="time",
            time_switch_mode="interval",
            custom_interval_minutes=60,
            interval_start_time="00:00:00",
        )
        accounts = [account("a", 60.0), account("b", 10.0, public_ip="2.2.2.2")]
        domains = [domain("d", current="a")]
        state = {}
        first = engine.plan_reconcile(
            accounts, domains, conf, utc(11, 5), groups=None, flags={}
        )
        engine.persist_plan_state(state, first, utc(11, 5))
        flags = engine.state_flags(state)
        # Second round must not raise, and the anchor must be a datetime.
        self.assertIsInstance(flags["interval_anchor_by_group"]["__legacy__"], dt.datetime)
        second = engine.plan_reconcile(
            accounts, domains, conf, utc(12, 10), groups=None, flags=flags
        )
        self.assertIsNotNone(second)


class LockReentrancyTests(unittest.TestCase):
    def test_manual_round_does_not_nest_cycle_lock(self):
        """cdt_actions.run_round used to take the lock and then call a helper
        that took it again; the non-reentrant lock made /api/cdt/run a 500."""
        source = (ROOT / "src" / "cdt_actions.py").read_text(encoding="utf-8")
        body = source[source.index("def run_round(guard"):]
        marker = chr(10) + "def "
        cut = body.index(marker, 5) if marker in body[5:] else len(body)
        self.assertNotIn("cycle_lock", body[:cut])

    def test_manual_round_works_end_to_end(self):
        config = base_config(accounts=[make_account("a")], domains=[make_domain()])
        config["cdt"]["enabled"] = True
        config["cdt"]["daily_report_enabled"] = False
        with ConfigSandbox(config):
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)),                  mock.patch.object(cdt_panel, "ddns_client", side_effect=cdt_panel.CdtPanelError("x")):
                result = cdt_actions.run_round(guard, dry_run=True)
        self.assertTrue(result["dry_run"])

    def test_menu_does_not_wrap_run_cdt_round(self):
        source = (ROOT / "src" / "cdt_menu.py").read_text(encoding="utf-8")
        for line in source.splitlines():
            if "run_cdt_round" in line:
                self.assertNotIn("cycle_lock", line)


class AccountBridgeTests(unittest.TestCase):
    """The scheduling panel edits accounts, the console reads users."""

    def test_users_derived_from_accounts(self):
        config = base_config(accounts=[make_account("a", quota_gb=300)])
        config["users"] = []
        with ConfigSandbox(config):
            loaded = guard.load_config()
        self.assertEqual(len(loaded["users"]), 1)
        self.assertEqual(loaded["users"][0]["instance_id"], "i-a")
        self.assertEqual(loaded["users"][0]["traffic_limit_gb"], 300)

    def test_classic_only_instance_imported_into_accounts(self):
        config = base_config(accounts=[])
        config["users"] = [{
            "name": "OLD", "ak": "ak-o", "sk": "sk-o", "region": "cn-hongkong",
            "instance_id": "i-old", "traffic_limit_gb": 170,
        }]
        with ConfigSandbox(config):
            loaded = guard.load_config()
        self.assertTrue(any(a["instance_id"] == "i-old" for a in loaded["accounts"]))
        imported = next(a for a in loaded["accounts"] if a["instance_id"] == "i-old")
        self.assertEqual(imported["quota_gb"], 170)
        # the classic row itself is untouched
        self.assertEqual(len(loaded["users"]), 1)

    def test_console_only_fields_survive(self):
        config = base_config(accounts=[make_account("a")])
        config["users"] = [{
            "name": "A", "ak": "ak-a", "sk": "sk-a", "region": "cn-hongkong",
            "instance_id": "i-a", "traffic_limit_gb": 200,
            "actions_enabled": False, "paused": True, "instance_log_enabled": True,
        }]
        with ConfigSandbox(config):
            row = guard.load_config()["users"][0]
        self.assertFalse(row["actions_enabled"])
        self.assertTrue(row["paused"])
        self.assertTrue(row["instance_log_enabled"])

    def test_bridge_is_idempotent(self):
        config = base_config(accounts=[make_account("a")])
        config["users"] = [{
            "name": "A", "ak": "ak-a", "sk": "sk-a", "region": "cn-hongkong",
            "instance_id": "i-a", "traffic_limit_gb": 200,
        }]
        with ConfigSandbox(config) as box:
            guard.atomic_write_json(guard.CONFIG_FILE, guard.load_config(), mode=0o600)
            first = guard.load_config()
            second = guard.load_config()
        self.assertEqual(len(first["users"]), len(second["users"]))
        self.assertEqual(len(first["accounts"]), len(second["accounts"]))

    def test_instance_added_in_console_reaches_accounts(self):
        config = base_config(accounts=[])
        config["users"] = []
        with ConfigSandbox(config) as box:
            current = guard.load_config()
            current["users"] = [{
                "name": "ADDED", "ak": "ak-x", "sk": "sk-x", "region": "cn-hongkong",
                "instance_id": "i-added", "traffic_limit_gb": 150,
            }]
            guard.atomic_write_json(guard.CONFIG_FILE, current, mode=0o600)
            reloaded = guard.load_config()
        added = next(a for a in reloaded["accounts"] if a["instance_id"] == "i-added")
        self.assertEqual(added["quota_gb"], 150)


class BulkNodeDeleteTests(unittest.TestCase):
    def _config(self):
        config = base_config()
        config["telegram"] = {
            "bot_token": "t", "chat_id": "1", "timeout_seconds": 5, "retries": 3,
            "connection_mode": "node", "node_url": "vless://a@1.1.1.1:443",
            "node_urls": ["vless://a@1.1.1.1:443", "vmess://b", "trojan://d"],
            "subscription_url": "https://sub.example/x",
            "subscription_node_urls": ["trojan://d"],
            "subscription_last_refresh_epoch": 111,
        }
        return config

    def test_deletes_every_node_and_subscription(self):
        with ConfigSandbox(self._config()) as box:
            with mock.patch.object(web_actions.telegram_proxy, "stop_node_proxy") as stop:
                before = len(guard.telegram_node_urls(guard.load_config()["telegram"]))
                result = web_actions.delete_all_telegram_nodes(guard)
            self.assertEqual(result["deleted_nodes"], before)
            telegram = box.load()["telegram"]
            self.assertEqual(telegram.get("node_urls"), [])
            self.assertEqual(telegram.get("subscription_url"), "")
            self.assertEqual(telegram.get("subscription_node_urls"), [])
            self.assertEqual(telegram.get("node_url"), "")
            self.assertEqual(telegram.get("connection_mode"), "direct")
            self.assertEqual(telegram.get("subscription_last_refresh_epoch"), 0)
            self.assertTrue(stop.called)

    def test_no_op_when_already_empty(self):
        config = base_config()
        config["telegram"] = {"bot_token": "t", "chat_id": "1",
                              "node_urls": [], "subscription_node_urls": []}
        with ConfigSandbox(config):
            result = web_actions.delete_all_telegram_nodes(guard)
        self.assertEqual(result["deleted_nodes"], 0)
        self.assertFalse(result["was_node_mode"])

    def test_direct_mode_is_not_switched(self):
        config = base_config()
        config["telegram"] = {"bot_token": "t", "chat_id": "1",
                              "connection_mode": "direct",
                              "node_urls": ["vless://z@9.9.9.9:443"],
                              "subscription_node_urls": []}
        with ConfigSandbox(config) as box:
            web_actions.delete_all_telegram_nodes(guard)
            telegram = box.load()["telegram"]
        self.assertEqual(telegram.get("connection_mode"), "direct")

    def test_route_is_registered(self):
        source = (ROOT / "src" / "web_panel.py").read_text(encoding="utf-8")
        self.assertIn('["api", "telegram", "nodes", "delete-all"]', source)


class UiMemoryTests(unittest.TestCase):
    """The chosen interface survives a reload."""

    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")
        self.js = (ROOT / "src" / "web_panel_cdt.js").read_text(encoding="utf-8")

    def test_classic_console_reads_choice_first(self):
        self.assertIn('localStorage.getItem("ag-ui")', self.html)
        self.assertIn('location.replace("/cdt-panel")', self.html)

    def test_redirect_does_not_overwrite_choice(self):
        # The outbound page must not stamp "console" while being redirected.
        self.assertIn("__agRedirecting", self.html)
        idx = self.html.index('setItem("ag-ui", "console")')
        guard_idx = self.html.index("__agRedirecting")
        self.assertLess(guard_idx, idx)

    def test_replica_records_itself(self):
        self.assertIn('setItem("ag-ui", "cdt")', self.js)

    def test_both_pages_have_cross_links(self):
        # Forward: a link from the console to the replica.
        self.assertIn('href="/cdt-panel"', self.html)
        # Back: a button (it must clear the ag-ui memory before navigating).
        cdt_html = (ROOT / "src" / "web_panel_cdt.html").read_text(encoding="utf-8")
        self.assertIn('id="backToConsoleBtn"', cdt_html)


class TwoWaySyncTests(unittest.TestCase):
    """Saving in either panel must be visible in the other."""

    def _seed(self):
        config = base_config(accounts=[make_account("a", quota_gb=180)])
        config["users"] = [{
            "name": "A", "ak": "ak-a", "sk": "sk-a", "region": "cn-hongkong",
            "instance_id": "i-a", "traffic_limit_gb": 180,
        }]
        return config

    def _billing(self):
        return {"enabled": False, "site": "china",
                "endpoint": "business.aliyuncs.com", "region": "cn-hangzhou",
                "currency_code": "CNY", "currency_symbol": "¥"}

    def _save_classic(self, limit, actions=True):
        with mock.patch.object(guard, "validate_user_connection",
                               return_value={"ok": True}):
            web_actions.save_instance(guard, {
                "name": "A", "ak": "ak-a", "sk": "sk-a", "region": "cn-hongkong",
                "instance_id": "i-a", "traffic_limit_gb": limit,
                "actions_enabled": actions, "billing": self._billing(),
                "schedule": {"enabled": False, "start_time": "08:00", "stop_time": "23:00"},
            }, index=0)

    def test_classic_edit_reaches_accounts(self):
        """Editing the threshold in the classic console used to be reverted on
        the next load, because accounts still held the old quota."""
        with ConfigSandbox(self._seed()):
            self._save_classic(300)
            loaded = guard.load_config()
        self.assertEqual(loaded["users"][0]["traffic_limit_gb"], 300)
        self.assertEqual(loaded["accounts"][0]["quota_gb"], 300)

    def test_account_edit_reaches_users(self):
        with ConfigSandbox(self._seed()):
            cdt_actions.save_account(guard, {
                "name": "A", "region": "cn-hongkong", "instance_id": "i-a",
                "access_key_id": "ak-a", "access_key_secret": "sk-a", "quota_gb": 250,
                "daily_on_time": "08:00", "daily_off_time": "23:00",
            }, index=0)
            loaded = guard.load_config()
        self.assertEqual(loaded["accounts"][0]["quota_gb"], 250)
        self.assertEqual(loaded["users"][0]["traffic_limit_gb"], 250)

    def test_classic_switches_survive(self):
        with ConfigSandbox(self._seed()):
            self._save_classic(180, actions=False)
            loaded = guard.load_config()
        self.assertFalse(loaded["users"][0]["actions_enabled"])

    def test_repeated_edits_do_not_drift(self):
        with ConfigSandbox(self._seed()):
            for limit in (190, 191, 192):
                self._save_classic(limit)
                loaded = guard.load_config()
                self.assertEqual(loaded["accounts"][0]["quota_gb"], limit)

    def test_sync_source_argument(self):
        config = {"users": [{"instance_id": "i-1", "name": "U", "ak": "u", "sk": "u",
                             "region": "r", "traffic_limit_gb": 300}],
                  "accounts": [{"instance_id": "i-1", "name": "A", "access_key_id": "a",
                                "access_key_secret": "a", "region": "r", "quota_gb": 180}]}
        guard.sync_account_views(config, source="users")
        self.assertEqual(config["accounts"][0]["quota_gb"], 300)
        config2 = {"users": [{"instance_id": "i-1", "name": "U", "ak": "u", "sk": "u",
                              "region": "r", "traffic_limit_gb": 300}],
                   "accounts": [{"instance_id": "i-1", "name": "A", "access_key_id": "a",
                                 "access_key_secret": "a", "region": "r", "quota_gb": 180}]}
        guard.sync_account_views(config2, source="accounts")
        self.assertEqual(config2["users"][0]["traffic_limit_gb"], 180)


class UiSwitchBackTests(unittest.TestCase):
    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")
        self.cdt_html = (ROOT / "src" / "web_panel_cdt.html").read_text(encoding="utf-8")
        self.js = (ROOT / "src" / "web_panel_cdt.js").read_text(encoding="utf-8")

    def test_back_button_clears_memory_before_navigating(self):
        """The replica's back button kept its "cdt" memory, so the console's
        boot redirect sent the user straight back — no way to leave.

        It is now an <a href="/?ui=console">: the query flag both clears the
        stored choice and suppresses the redirect, which also works when this
        page's JS came from cache."""
        cdt_html = (ROOT / "src" / "web_panel_cdt.html").read_text(encoding="utf-8")
        self.assertIn('href="/?ui=console"', cdt_html)
        self.assertIn('setItem("ag-ui", "console")', self.js)

    def test_replica_exposes_update_and_logs(self):
        self.assertIn('id="updateCheckBtn"', self.cdt_html)
        self.assertIn('id="backToConsoleBtn"', self.cdt_html)
        self.assertIn('["logs", "运行日志"]', self.js)

    def test_logs_tab_has_its_own_body(self):
        self.assertIn('state.tab === "logs"', self.js)
        self.assertIn("function loadLogs()", self.js)


class ChartHoverTests(unittest.TestCase):
    """Hover targets and the tooltip must line up with the drawn points."""

    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")

    def test_hit_areas_are_columns_not_circles(self):
        # The SVG stretches horizontally, so a circle renders as an ellipse and
        # misses the visible point; full-height rect columns fix that.
        self.assertIn("chart-hit", self.html)
        self.assertIn('<rect class="chart-hit"', self.html)
        self.assertNotIn('<circle class="chart-hit"', self.html)

    def test_tooltip_escapes_card_clipping(self):
        # Cards lift on hover (transform), which becomes the containing block
        # for position:fixed — the tooltip must be moved to <body>.
        self.assertIn("document.body.appendChild(tooltip)", self.html)

    def test_tooltip_text_contrast_is_pinned(self):
        # Reparenting to <body> made the light theme's dark --ink leak onto the
        # dark tooltip panel.
        self.assertIn(".chart-tooltip, [data-theme=\"light\"] .chart-tooltip { color: #dbe7f5; }", self.html)

    def test_arrow_follows_the_sample(self):
        self.assertIn('--tip-arrow', self.html)
        self.assertNotIn('setProperty("--tip-arrow", "50%")', self.html)


class UiEscapeHatchTests(unittest.TestCase):
    """?ui=console must always get the user back, even with a stale memory."""

    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")
        self.js = (ROOT / "src" / "web_panel_cdt.js").read_text(encoding="utf-8")
        self.cdt_html = (ROOT / "src" / "web_panel_cdt.html").read_text(encoding="utf-8")

    def test_console_accepts_ui_query(self):
        self.assertIn("ui=(console|cdt)", self.html)
        self.assertIn('localStorage.setItem("ag-ui", forced)', self.html)

    def test_replica_redirects_on_ui_console(self):
        self.assertIn('uiMatch[1] === "console"', self.js)
        self.assertIn('window.location.replace("/")', self.js)

    def test_back_link_carries_the_flag(self):
        # An anchor (not a button) so it works even when this page's JS is
        # cached, and the query flag clears the stored choice.
        self.assertIn('href="/?ui=console"', self.cdt_html)
        self.assertIn('id="backToConsoleBtn"', self.cdt_html)

    def test_regex_has_no_control_characters(self):
        """A stray  turned into a backspace byte once, silently breaking the
        redirect. Guard both files against any control character."""
        for name, text in (("web_panel.html", self.html), ("web_panel_cdt.js", self.js)):
            for index, char in enumerate(text):
                if ord(char) < 32 and char not in (chr(10), chr(13), chr(9)):
                    self.fail("{} contains control char {} at {}".format(
                        name, ord(char), index))

    def test_ui_regex_actually_matches(self):
        import re
        pattern = re.compile(r"[?&]ui=(console|cdt)(?:$|[&#])")
        self.assertTrue(pattern.search("?ui=console"))
        self.assertTrue(pattern.search("?ui=console&x=1"))
        self.assertTrue(pattern.search("?ui=cdt"))
        self.assertFalse(pattern.search("?uix=console"))


class ChartTooltipSingletonTests(unittest.TestCase):
    """Hover must keep working on every point, not just the first one."""

    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")

    def test_single_shared_tooltip_on_body(self):
        # Per-chart tooltips were appended to <body> on first hover, so the
        # copy vanished from its .sparkline and later hovers found nothing.
        self.assertIn('id = "chartTooltip"', self.html)
        self.assertIn("document.body.appendChild(tooltip)", self.html)
        self.assertNotIn('class="chart-tooltip" role="tooltip" hidden', self.html)

    def test_lookup_is_not_scoped_to_the_sparkline(self):
        self.assertIn("function chartTooltipElement()", self.html)
        self.assertNotIn('container?.querySelector(".chart-tooltip")', self.html)

    def test_hide_uses_the_shared_element(self):
        self.assertIn("function hideChartTooltip(_target)", self.html)
        # and it is wired for pointerout, window leave and scroll
        self.assertIn('document.addEventListener("pointerleave"', self.html)
        self.assertIn('window.addEventListener("scroll"', self.html)

    def test_console_entry_link_survives(self):
        # sanity: the console still links to the replica
        self.assertIn('href="/cdt-panel"', self.html)


class RefreshWithoutSchedulingTests(unittest.TestCase):
    """Reading traffic/status must not require opting into auto-switching."""

    def _config(self):
        config = base_config(accounts=[make_account("a")], domains=[])
        config["cdt"]["enabled"] = False
        config["cdt"]["check_interval_minutes"] = 1
        config["cdt"]["daily_report_enabled"] = False
        return config

    def test_round_refreshes_even_when_disabled(self):
        """`run_cdt_round` used to return immediately when cdt.enabled was
        false, so the panel showed 未知 / 0 GB / no IP forever."""
        with ConfigSandbox(self._config()) as box:
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)):
                result = guard.run_cdt_round(force=True, notify_events=False)
            self.assertIsNotNone(result, "refresh round returned None")
            self.assertFalse(result["enabled"])
            stored = box.load()["accounts"][0]
            self.assertEqual(stored.get("status"), "Running")
            self.assertAlmostEqual(stored.get("traffic_gb"), 10.0)
            self.assertTrue(stored.get("public_ip"))

    def test_disabled_round_does_not_stamp_plan_time(self):
        with ConfigSandbox(self._config()):
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)):
                guard.run_cdt_round(force=True, notify_events=False)
            loaded = guard.load_config()
        self.assertEqual(str(loaded.get("cdt_last_planned_at") or ""), "")

    def test_payload_exposes_refreshed_values(self):
        with ConfigSandbox(self._config()) as box:
            with mock.patch.object(cdt_panel, "client_for", lambda row, **kw: FakeCloud(row)):
                guard.run_cdt_round(force=True, notify_events=False)
            payload = cdt_actions.payload(guard)
        account = payload["accounts"][0]
        self.assertEqual(account["status"], "Running")
        self.assertIsNotNone(account["traffic_gb"])
        self.assertTrue(account["public_ip"])
        self.assertEqual(account["status_dot"], "green")


class SiteConsistencyTests(unittest.TestCase):
    """站点与币种必须出自同一真源。

    线上事故：调度面板显示「国际站 / $1.11 USD」，经典控制台同一实例显示
    「中国站 / ¥」。原因是 accounts.site（cn/global）与 users.billing.site
    （china/international）各写各的，谁也没镜像到对方。
    """

    CN = {
        "enabled": True,
        "site": "china",
        "endpoint": "business.aliyuncs.com",
        "region": "cn-hangzhou",
        "currency_code": "CNY",
        "currency_symbol": "¥",
    }
    INTL = {
        "enabled": True,
        "site": "international",
        "endpoint": "business.ap-southeast-1.aliyuncs.com",
        "region": "ap-southeast-1",
        "currency_code": "USD",
        "currency_symbol": "$",
    }

    def _config(self, region, user_site, billing, account_site):
        config = base_config(accounts=[make_account("a", quota_gb=200, region=region)])
        config["accounts"][0]["site"] = account_site
        config["users"] = [{
            "name": "A", "ak": "ak-a", "sk": "sk-a", "region": region,
            "instance_id": "i-a", "traffic_limit_gb": 200,
            "site": user_site, "billing": dict(billing),
        }]
        return config

    def test_site_aliases_fold(self):
        self.assertEqual(guard.site_key("china"), "cn")
        self.assertEqual(guard.site_key("CN"), "cn")
        self.assertEqual(guard.site_key("international"), "global")
        self.assertEqual(guard.site_key("Global"), "global")
        self.assertIsNone(guard.site_key(""))

    def test_currency_follows_site(self):
        import aliyun_rpc

        self.assertEqual(aliyun_rpc.currency_for_site("cn"), "CNY")
        self.assertEqual(aliyun_rpc.currency_for_site("china"), "CNY")
        self.assertEqual(aliyun_rpc.currency_for_site("global"), "USD")
        self.assertEqual(aliyun_rpc.currency_for_site("international"), "USD")

    def test_hongkong_region_resolves_global(self):
        """cn-hongkong 按国际站计费，不能因为 cn- 前缀被当成中国站。"""
        self.assertEqual(guard.site_for_region("cn-hongkong"), "global")
        self.assertEqual(guard.site_for_region("cn-hangzhou"), "cn")
        self.assertEqual(guard.site_for_region("ap-southeast-1"), "global")

    def test_classic_billing_wins_on_load(self):
        """加载时以经典控制台写全的账单预设为准。

        accounts.site 只是它的镜像，旧版本还在那里写死过默认值，不能反压。
        线上那次「国际站 + $1.11 USD vs 中国站 + ¥」就是这一对字段各说各话。
        """
        config = self._config("cn-hongkong", None, self.CN, "global")
        guard.sync_account_views(config, source=None)
        self.assertEqual(config["accounts"][0]["site"], "cn")
        self.assertEqual(config["users"][0]["billing"]["site"], "china")
        self.assertEqual(config["users"][0]["billing"]["currency_code"], "CNY")

    def test_billing_mirrors_into_account_on_load(self):
        config = self._config("cn-hangzhou", None, self.INTL, "cn")
        guard.sync_account_views(config, source=None)
        self.assertEqual(config["accounts"][0]["site"], "global")
        self.assertEqual(config["users"][0]["billing"]["currency_code"], "USD")

    def test_classic_site_edit_reaches_accounts(self):
        config = self._config("cn-hongkong", None, self.INTL, "cn")
        guard.sync_account_views(config, source="users")
        self.assertEqual(config["accounts"][0]["site"], "global")

    def test_account_site_edit_reaches_users_billing(self):
        config = self._config("cn-hongzhou", "global", self.INTL, "cn")
        guard.sync_account_views(config, source="accounts")
        self.assertEqual(config["accounts"][0]["site"], "cn")
        billing = config["users"][0]["billing"]
        self.assertEqual(billing["site"], "china")
        self.assertEqual(billing["currency_code"], "CNY")
        self.assertEqual(billing["currency_symbol"], "¥")

    def test_sync_is_idempotent(self):
        config = self._config("cn-hongkong", None, self.INTL, "global")
        for _ in range(3):
            guard.sync_account_views(config, source=None)
        self.assertEqual(config["accounts"][0]["site"], "global")
        self.assertEqual(config["users"][0]["billing"]["currency_code"], "USD")

    def test_replica_fmt_cost_prints_currency_once(self):
        js = (ROOT / "src" / "web_panel_cdt.js").read_text(encoding="utf-8")
        start = js.index("function fmtCost")
        end = js.index("function siteKey")
        body = js[start:end]
        # 返回串里已经有符号，调用方再拼币种就会出现「$1.11 USD」。
        self.assertIn("n.toFixed(2) + (code", body)
        self.assertNotIn('+ " " + esc(a.billing_currency', js)

    def test_native_site_overrides_stale_config(self):
        """阿里云自报的站点要纠正配置里的旧值。

        线上：香港实例被旧版本写成 global，实际账户走中国站域名才通得过鉴权，
        余额币种 CNY。刷新一轮后配置必须变成中国站，而不是继续显示国际站。
        """
        config = self._config("cn-hongkong", None, self.INTL, "global")
        old = FakeCloud.native
        FakeCloud.native = ("cn", "CNY")
        try:
            with ConfigSandbox(config) as box:
                with mock.patch.object(cdt_panel, "client_for",
                                       lambda row, **kw: FakeCloud(row)):
                    guard.run_cdt_round(force=True, notify_events=False)
                stored = box.load()
        finally:
            FakeCloud.native = old
        account = stored["accounts"][0]
        self.assertEqual(account["site"], "cn")
        billing = stored["users"][0]["billing"]
        self.assertEqual(billing["site"], "china")
        self.assertEqual(billing["currency_code"], "CNY")
        self.assertEqual(billing["currency_symbol"], "¥")

    def test_native_site_unknown_leaves_config_alone(self):
        config = self._config("cn-hongkong", None, self.INTL, "global")
        old = FakeCloud.native
        FakeCloud.native = (None, None)
        try:
            with ConfigSandbox(config) as box:
                with mock.patch.object(cdt_panel, "client_for",
                                       lambda row, **kw: FakeCloud(row)):
                    guard.run_cdt_round(force=True, notify_events=False)
                stored = box.load()
        finally:
            FakeCloud.native = old
        self.assertEqual(stored["accounts"][0]["site"], "global")
        self.assertEqual(stored["users"][0]["billing"]["currency_code"], "USD")

    def test_native_site_keeps_custom_billing_endpoint(self):
        """自定义账单端点不能被站点纠正覆盖。"""
        billing = {"enabled": True, "site": "custom",
                   "endpoint": "business.example.com", "region": "cn-hangzhou",
                   "currency_code": "USD", "currency_symbol": "$"}
        config = self._config("cn-hongkong", None, billing, "global")
        old = FakeCloud.native
        FakeCloud.native = ("cn", "CNY")
        try:
            with ConfigSandbox(config) as box:
                with mock.patch.object(cdt_panel, "client_for",
                                       lambda row, **kw: FakeCloud(row)):
                    guard.run_cdt_round(force=True, notify_events=False)
                stored = box.load()
        finally:
            FakeCloud.native = old
        self.assertEqual(stored["accounts"][0]["site"], "cn")
        kept = stored["users"][0]["billing"]
        self.assertEqual(kept["site"], "custom")
        self.assertEqual(kept["endpoint"], "business.example.com")

    def test_native_site_resolver_prefers_native_domain(self):
        import aliyun_rpc

        answers = {}

        class Stub(aliyun_rpc.RpcClient):
            def __init__(self):  # noqa: D401 - 不连接网络
                pass

            def call(self, domain, version, action, params, region=""):
                if domain in answers:
                    return {"Data": {"Currency": answers[domain]}}
                raise aliyun_rpc.AliyunRpcError("AuthSiteFail: auth site failed")

        answers[aliyun_rpc.BSS_DOMAIN] = "CNY"
        self.assertEqual(Stub().native_site(), ("cn", "CNY"))
        answers.clear()
        answers[aliyun_rpc.BSS_DOMAIN_INTL] = "USD"
        self.assertEqual(Stub().native_site(), ("global", "USD"))
        answers.clear()
        self.assertEqual(Stub().native_site(), (None, None))

    def test_classic_panel_uses_single_money_formatter(self):
        html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")
        self.assertIn("const fmtMoney = (amount, currency, symbol)", html)
        self.assertNotIn("${esc(item.bill_symbol)}${fmtNum(item.bill_amount)} ${esc(item.bill_currency", html)


if __name__ == "__main__":
    unittest.main()
