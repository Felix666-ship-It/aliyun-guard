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


if __name__ == "__main__":
    unittest.main()
