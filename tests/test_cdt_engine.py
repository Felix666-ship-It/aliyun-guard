import datetime as dt
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

import cdt_engine as engine
import notify_templates


def utc(hour=0, minute=0, second=0, day=16):
    return dt.datetime(2026, 7, day, hour, minute, second, tzinfo=dt.timezone.utc)


def account(
    ident,
    used=10.0,
    quota=200.0,
    status="Running",
    ip="1.1.1.1",
    groups=None,
    **extra
):
    data = {
        "id": ident,
        "name": ident.upper(),
        "instance_id": "i-" + ident,
        "region": "cn-hongkong",
        "quota_gb": quota,
        "used_gb": used,
        "status": status,
        "public_ip": ip,
        "ddns_enabled": True,
        "group_ids": groups or [],
    }
    data.update(extra)
    return data


def domain(ident, current=None, ip="1.1.1.1", group=""):
    return {
        "id": ident,
        "name": ident + ".example.com",
        "zone": "example.com",
        "priority": 0,
        "record_type": "A",
        "ttl": 1,
        "proxied": False,
        "current_account_id": current,
        "current_ip": ip,
        "fallback_active": False,
        "enabled": True,
        "group_id": group,
    }


def cfg(**overrides):
    value = dict(engine.DEFAULT_CDT_CONFIG)
    value.update(overrides)
    return value


class NormalizationTests(unittest.TestCase):
    def test_parse_hhmm_and_hhmmss(self):
        self.assertEqual(engine.parse_hhmm("08:30"), (8, 30))
        self.assertEqual(engine.parse_hhmm("24:00"), (0, 0))
        self.assertEqual(engine.parse_hhmm("8:30:00"), (0, 0))
        self.assertIsNone(engine.parse_hhmmss(""))
        self.assertEqual(engine.parse_hhmmss("23:59:59"), (23, 59, 59))
        self.assertEqual(engine.parse_hhmmss("06:00"), (6, 0, 0))

    def test_switch_mode_and_actions(self):
        self.assertEqual(engine.normalize_switch_mode("dynamic"), "dynamic")
        self.assertEqual(engine.normalize_switch_mode("junk"), "both")
        self.assertEqual(engine.normalize_switch_mode("junk", allow_both=False), "")
        self.assertEqual(engine.normalize_exclusion("evict_ddns"), "none")
        self.assertEqual(engine.normalize_exclusion("stop_charging"), "stop_charging")
        self.assertEqual(engine.normalize_time_switch_mode("night_only"), "off")
        self.assertEqual(engine.normalize_recovery("bad"), "start")

    def test_config_defaults_and_clamps(self):
        value = engine.cdt_config({"cdt": {"quota_gb": 0, "protection_threshold_pct": 200,
                                           "dynamic_interval_minutes": 5,
                                           "fallback_address": ""}})
        self.assertEqual(value["quota_gb"], 1.0)
        self.assertEqual(value["protection_threshold_pct"], 100.0)
        self.assertEqual(value["dynamic_interval_minutes"], 30)
        self.assertEqual(value["fallback_address"], "fallback.example.xyz")

    def test_validate_rejects_bad_fallback_and_duplicates(self):
        bad = cfg(enabled=True, fallback_address="not a host!")
        with self.assertRaises(engine.CdtEngineError):
            engine.validate_cdt_config({"cdt": bad})
        duplicate = {
            "groups": [{"name": "A"}, {"name": "A"}],
            "cdt": dict(cfg()),
        }
        with self.assertRaises(engine.CdtEngineError):
            engine.validate_cdt_config(duplicate)
        repeated_domain = {
            "domains": [{"name": "a.example.com"}, {"name": "A.example.com"}],
            "cdt": dict(cfg()),
        }
        with self.assertRaises(engine.CdtEngineError):
            engine.validate_cdt_config(repeated_domain)


class AllocationTests(unittest.TestCase):
    def test_usage_rate_none_without_quota(self):
        self.assertIsNone(engine.usage_rate({"used_gb": 5, "quota_gb": 0}))
        self.assertEqual(engine.usage_rate({"used_gb": 50, "quota_gb": 200}), 25.0)

    def test_allocatable_filters(self):
        conf = cfg()
        self.assertTrue(engine.is_allocatable(account("a"), conf, utc()))
        self.assertFalse(
            engine.is_allocatable(account("a", ddns_enabled=False), conf, utc())
        )
        self.assertFalse(engine.is_allocatable(account("a", used=None), conf, utc()))
        self.assertFalse(
            engine.is_allocatable(account("a", used=199.0), conf, utc())
        )
        self.assertFalse(engine.is_allocatable(account("a", status="Bogus"), conf, utc()))

    def test_daily_window_crosses_midnight(self):
        item = account(
            "a",
            daily_schedule_enabled=True,
            daily_on_time="23:00",
            daily_off_time="07:00",
        )
        self.assertTrue(engine.in_daily_window(item, utc(23, 30)))
        self.assertTrue(engine.in_daily_window(item, utc(2, 0)))
        self.assertFalse(engine.in_daily_window(item, utc(12, 0)))

    def test_sorted_accounts_and_assignment_rotation(self):
        items = [account("b", used=40), account("a", used=10), account("c", used=None)]
        ordered = engine.sorted_accounts(items)
        self.assertEqual([item["id"] for item in ordered], ["a", "b", "c"])
        domains = [domain("one"), domain("two"), domain("three")]
        assignments = engine.assign_domains(domains, items, cfg(), utc(), set())
        self.assertEqual(assignments["one"], "a")
        self.assertEqual(assignments["two"], "b")
        self.assertEqual(assignments["three"], "a")


class PlanTests(unittest.TestCase):
    def test_threshold_eviction_switches_and_does_not_stop_by_default(self):
        conf = cfg(switch_mode="load_balance")
        accounts = [account("a", used=199.0), account("b", used=20.0)]
        domains = [domain("d", current="a", ip="1.1.1.1")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        self.assertIn("a", plan["evicted_ids"])
        dns = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS]
        self.assertEqual(len(dns), 1)
        self.assertEqual(dns[0]["target_ip"], "1.1.1.1")
        self.assertFalse([a for a in plan["actions"] if a["kind"] == engine.ACTION_STOP])
        bodies = [n["body"] for n in plan["notifications"] if n["event"] == "traffic_protection"]
        self.assertTrue(bodies and "排除操作=无" in bodies[0])

    def test_threshold_eviction_stop_charging_queues_stop_after_dns(self):
        conf = cfg(switch_mode="load_balance", exclusion_action="stop_charging")
        accounts = [account("a", used=199.0), account("b", used=20.0, ip="2.2.2.2")]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        ordered = engine.execution_order(plan["actions"])
        kinds = [a["kind"] for a in ordered]
        self.assertEqual(kinds[0], engine.ACTION_DNS)
        self.assertEqual(kinds[-1], engine.ACTION_STOP)
        stop = [a for a in ordered if a["kind"] == engine.ACTION_STOP][0]
        self.assertTrue(stop["stop_charging"])

    def test_hysteresis_keeps_evicted_until_two_points_below(self):
        conf = cfg(protection_threshold_pct=95, switch_mode="load_balance")
        accounts = [account("a", used=186.0), account("b", used=10.0)]
        domains = [domain("d", current="a")]
        flags = {"previously_evicted": ["a"]}
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags=flags)
        self.assertIn("a", plan["evicted_ids"])

        accounts[0]["used_gb"] = 185.0  # 92.5% < 93%
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags=flags)
        self.assertNotIn("a", plan["evicted_ids"])

    def test_no_allocatable_falls_back_and_notifies(self):
        conf = cfg(switch_mode="load_balance", fallback_address="9.9.9.9")
        accounts = [account("a", used=199.0)]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        self.assertEqual(plan["fallback_domain_ids"], ["d"])
        action = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS_FALLBACK][0]
        self.assertEqual(action["target_ip"], "9.9.9.9")
        events = [n["event"] for n in plan["notifications"]]
        self.assertIn("fallback", events)

    def test_keepalive_starts_standby_but_respects_manual_stop(self):
        conf = cfg(switch_mode="load_balance")
        accounts = [
            account("a", used=10.0),
            account("b", used=10.0, status="Stopped", ip="2.2.2.2"),
            account("c", used=10.0, status="Stopped", stop_reason="manual", ip="3.3.3.3"),
        ]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        started = {a["account_id"] for a in plan["actions"] if a["kind"] == engine.ACTION_START}
        self.assertIn("b", started)
        self.assertNotIn("c", started)
        skipped = {item["account_id"]: item["reason"] for item in plan["keepalive_skipped"]}
        self.assertEqual(skipped.get("c"), "manual")

    def test_interval_switch_triggers_on_anchor_elapsed(self):
        conf = cfg(switch_mode="time", time_switch_mode="interval",
                   custom_interval_minutes=60, interval_start_time="00:00:00")
        accounts = [account("a", used=60.0), account("b", used=10.0, ip="2.2.2.2")]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(
            accounts, domains, conf, utc(13, 0), groups=None,
            flags={"last_switch_at": utc(11, 30)},
        )
        dns = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS]
        self.assertEqual(len(dns), 1)
        self.assertEqual(dns[0]["reason"], "interval_switch")
        self.assertIn("__legacy__", plan["time_switch_by_group"])

    def test_first_interval_check_only_sets_anchor(self):
        conf = cfg(switch_mode="time", time_switch_mode="interval",
                   custom_interval_minutes=60, interval_start_time="00:00:00")
        accounts = [account("a", used=60.0), account("b", used=10.0, ip="2.2.2.2")]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(13, 7), groups=None, flags={})
        self.assertFalse([a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS])
        self.assertIn("__legacy__", plan["interval_anchor_by_group"])

    def test_fixed_time_runs_once_per_day(self):
        conf = cfg(switch_mode="time", time_switch_mode="fixed_time",
                   fixed_switch_time="12:00")
        accounts = [account("a", used=60.0), account("b", used=10.0, ip="2.2.2.2")]
        domains = [domain("d", current="a")]
        first = engine.plan_reconcile(accounts, domains, conf, utc(12, 5), groups=None, flags={})
        dns = [a for a in first["actions"] if a["kind"] == engine.ACTION_DNS]
        self.assertEqual(dns[0]["reason"], "fixed_time")
        self.assertEqual(first["fixed_done_by_group"]["__legacy__"], "2026-07-16")

        second = engine.plan_reconcile(
            accounts, domains, conf, utc(12, 30), groups=None,
            flags={"fixed_done": ["2026-07-16"]},
        )
        self.assertFalse([a for a in second["actions"] if a["kind"] == engine.ACTION_DNS])

    def test_traffic_diff_gb_mode_and_prestart(self):
        conf = cfg(switch_mode="load_balance", switch_diff_mode="gb",
                   switch_diff_gb=10)
        accounts = [
            account("a", used=60.0),
            account("b", used=51.0, status="Stopped", ip="2.2.2.2", stop_reason=""),
        ]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        started = [a for a in plan["actions"] if a["kind"] == engine.ACTION_START]
        self.assertTrue(started and started[0]["reason"] == "idle_prestart")

        accounts[1]["used_gb"] = 30.0
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        dns = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS]
        self.assertTrue(dns and dns[0]["reason"] == "traffic_diff_gb")

    def test_idle_action_stops_replaced_running_instance(self):
        conf = cfg(switch_mode="load_balance", switch_diff_pct=1, idle_action="stop")
        accounts = [account("a", used=60.0), account("b", used=10.0, ip="2.2.2.2")]
        domains = [domain("d", current="a")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        stops = [a for a in plan["actions"] if a["kind"] == engine.ACTION_STOP]
        self.assertTrue(stops and stops[0]["reason"] == "idle")
        self.assertFalse(stops[0]["stop_charging"])

    def test_group_mode_isolates_pools_and_uses_group_config(self):
        conf = cfg(switch_mode="load_balance")
        groups = [
            {"id": "g1", "name": "g1", "switch_mode": "load_balance"},
            {"id": "g2", "name": "g2", "switch_mode": "load_balance"},
        ]
        accounts = [
            account("a1", used=10.0, ip="1.1.1.1", groups=["g1"]),
            account("a2", used=200.0, ip="2.2.2.2", groups=["g1"]),
            account("b1", used=10.0, ip="3.3.3.3", groups=["g2"]),
            account("b2", used=5.0, ip="4.4.4.4", groups=["g2"]),
        ]
        domains = [
            domain("one", current="a2", group="g1"),
            domain("two", current="b1", group="g2"),
        ]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=groups, flags={})
        self.assertEqual(plan["assignments"]["one"], "a1")
        self.assertEqual(plan["assignments"]["two"], "b2")

    def test_paused_group_points_domain_to_zero(self):
        conf = cfg()
        groups = [{"id": "g1", "name": "g1", "switch_mode": "load_balance", "paused": True}]
        accounts = [account("a1", groups=["g1"])]
        domains = [domain("one", current="a1", ip="1.1.1.1", group="g1")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=groups, flags={})
        self.assertEqual(plan["paused_domain_ids"], ["one"])
        dns = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS]
        self.assertEqual(dns[0]["target_ip"], "0.0.0.0")
        self.assertEqual(dns[0]["reason"], "group_paused")

    def test_ip_change_resyncs_domain(self):
        conf = cfg(switch_mode="load_balance")
        accounts = [account("a", ip="5.5.5.5")]
        domains = [domain("d", current="a", ip="1.1.1.1")]
        plan = engine.plan_reconcile(accounts, domains, conf, utc(), groups=None, flags={})
        dns = [a for a in plan["actions"] if a["kind"] == engine.ACTION_DNS]
        self.assertTrue(dns and dns[0]["reason"] == "ip_changed")
        self.assertEqual(dns[0]["target_ip"], "5.5.5.5")

    def test_threshold_override_month_expires(self):
        item = account("a", used=199.0, threshold_override_action="none",
                       threshold_override_month="2026-07")
        conf = cfg()
        self.assertEqual(engine.eff_exclusion_now(item, conf, utc()), "none")
        self.assertEqual(
            engine.eff_exclusion_now(item, conf, dt.datetime(2026, 8, 1, tzinfo=dt.timezone.utc)),
            conf["exclusion_action"],
        )

    def test_threshold_alarm_window(self):
        conf = cfg(protection_threshold_pct=95)
        self.assertTrue(engine.threshold_alarm(account("a", used=165.0), conf))
        self.assertIsNone(engine.threshold_alarm(account("a", used=100.0), conf))
        self.assertIsNone(engine.threshold_alarm(account("a", used=195.0), conf))
        self.assertIsNone(engine.threshold_alarm(account("a", used=None), conf))


class ExecuteTests(unittest.TestCase):
    def test_dry_run_calls_nothing(self):
        calls = []

        class Cloud:
            def start(self, a):
                calls.append(("start", a["id"]))

            def stop(self, a, charging):
                calls.append(("stop", a["id"], charging))

        class Dns:
            def set_record(self, d, ip, reason):
                calls.append(("dns", d["id"], ip))
                return True, ""

        plan = {"actions": [engine._action(engine.ACTION_START, account_id="a")]}
        report = engine.execute_plan(
            plan, [account("a")], [domain("d")], Cloud(), Dns(), dry_run=True
        )
        self.assertTrue(report["dry_run"])
        self.assertEqual(calls, [])

    def test_execution_order_and_failure_isolation(self):
        calls = []

        class Cloud:
            def start(self, a):
                calls.append(("start", a["id"]))
                if a["id"] == "bad":
                    raise RuntimeError("boom")

            def stop(self, a, charging):
                calls.append(("stop", a["id"], charging))

        class Dns:
            def set_record(self, d, ip, reason):
                calls.append(("dns", d["id"], ip))
                return True, "{} -> {}".format(d["name"], ip)

        actions = [
            engine._action(engine.ACTION_STOP, account_id="a", stop_charging=True),
            engine._action(engine.ACTION_DNS, domain_id="d", target_ip="2.2.2.2"),
            engine._action(engine.ACTION_START, account_id="bad"),
            engine._action(engine.ACTION_START, account_id="b"),
        ]
        report = engine.execute_plan(
            {"actions": actions},
            [account("a"), account("b"), account("bad")],
            [domain("d")],
            Cloud(),
            Dns(),
        )
        self.assertEqual(calls[0], ("start", "bad"))
        self.assertEqual([c[0] for c in calls[1:3]], ["start", "dns"])
        self.assertEqual(calls[-1][0], "stop")
        self.assertEqual(len(report["failed"]), 1)
        self.assertIn("boom", report["failed"][0]["error"])

    def test_notifications_fire_even_when_actions_fail(self):
        sent = []

        class Cloud:
            def start(self, a):
                raise RuntimeError("nope")

            def stop(self, a, charging):
                pass

        class Dns:
            def set_record(self, d, ip, reason):
                return False, ""

        plan = {
            "actions": [engine._action(engine.ACTION_START, account_id="a")],
            "notifications": [engine._notify("keepalive", "保活", "A 已停机，保活拉起")],
        }
        engine.execute_plan(
            plan, [account("a")], [domain("d")], Cloud(), Dns(),
            notify=lambda event, title, body: sent.append((event, title, body)),
        )
        self.assertEqual(sent, [("keepalive", "保活", "A 已停机，保活拉起")])


class StateTests(unittest.TestCase):
    def test_apply_assignments_writes_config(self):
        conf = {"domains": [{"name": "d.example.com", "current_account_id": "a"}]}
        domains = [domain("d")]
        accounts = [account("a", ip="9.9.9.9"), account("b", ip="8.8.8.8")]
        plan = {"assignments": {"d": "b"}, "fallback_domain_ids": [], "paused_domain_ids": []}
        engine.apply_assignments_to_config(conf, plan, accounts, domains, utc())
        self.assertEqual(conf["domains"][0]["current_account_id"], "b")
        self.assertEqual(conf["domains"][0]["current_ip"], "8.8.8.8")
        self.assertFalse(conf["domains"][0]["fallback_active"])
        self.assertIn("cdt_last_planned_at", conf)

    def test_fallback_assignment_clears_ip(self):
        conf = {"domains": [{"name": "d.example.com", "current_account_id": "a",
                            "current_ip": "1.1.1.1"}]}
        plan = {"assignments": {"d": None}, "fallback_domain_ids": ["d"],
                "paused_domain_ids": []}
        engine.apply_assignments_to_config(conf, plan, [], [domain("d")], utc())
        self.assertIsNone(conf["domains"][0]["current_account_id"])
        self.assertTrue(conf["domains"][0]["fallback_active"])
        self.assertEqual(conf["domains"][0]["current_ip"], "")

    def test_persist_and_read_flags_round_trip(self):
        state = {}
        plan = {
            "evicted_ids": ["a"],
            "fixed_done_by_group": {"g": "2026-07-16"},
            "time_switch_by_group": {"g": utc(12, 0)},
            "interval_anchor_by_group": {"g": utc(10, 0)},
            "summary": "ok",
        }
        engine.persist_plan_state(state, plan, utc(12, 30))
        flags = engine.state_flags(state)
        self.assertEqual(flags["previously_evicted"], ["a"])
        self.assertEqual(flags["fixed_done_by_group"]["g"], "2026-07-16")
        # State stores ISO strings, but readers must get real datetimes so
        # interval arithmetic works on the next round.
        self.assertEqual(flags["switch_by_group"]["g"], utc(12, 0))
        self.assertEqual(flags["interval_anchor_by_group"]["g"], utc(10, 0))
        self.assertIsInstance(flags["switch_by_group"]["g"], dt.datetime)

    def test_state_flags_tolerates_garbage(self):
        state = {
            "cdt": {
                "switch_by_group": {"g": "not-a-date"},
                "interval_anchor_by_group": {"g": ""},
                "fixed_done_by_group": {"g": None},
                "evicted_ids": ["a"],
            }
        }
        flags = engine.state_flags(state)
        self.assertEqual(flags["switch_by_group"], {})
        self.assertEqual(flags["interval_anchor_by_group"], {})
        self.assertEqual(flags["fixed_done_by_group"], {})
        self.assertEqual(flags["previously_evicted"], ["a"])


class TemplateTests(unittest.TestCase):
    def test_mask_ip_and_money(self):
        self.assertEqual(notify_templates.mask_ip("45.196.221.102"), "45.196.*.*")
        self.assertEqual(notify_templates.mask_ip(""), "—")
        self.assertEqual(notify_templates.format_money(12.3, "CNY"), "¥12.30")
        self.assertEqual(notify_templates.format_money(12.3, "USD"), "$12.30")
        self.assertEqual(notify_templates.format_money(None, "CNY"), "—")

    def test_daily_report_chunking_and_parts(self):
        rows = [
            {
                "name": "HK{}".format(index),
                "status": "Running",
                "public_ip": "1.2.3.4",
                "traffic_used_gb": 10.0 + index,
                "quota_gb": 200.0,
                "usage_rate": 5.0,
                "billing_cost": 1.5,
                "billing_currency": "CNY",
                "billing_balance": 100.0,
            }
            for index in range(7)
        ]
        chunks = notify_templates.build_daily_report(rows, "2026-07-16", "CDT 面板")
        self.assertEqual(len(chunks), 2)
        self.assertIn("（第 1/2 部分）", chunks[0]["text"])
        self.assertIn("（第 2/2 部分）", chunks[1]["text"])
        self.assertEqual(sum(chunk["accounts"] for chunk in chunks), 7)
        self.assertIn("[CDT 面板每日报告]", chunks[0]["html"])

    def test_daily_report_caps_message_size(self):
        rows = [
            {
                "name": "x" * 1200,
                "status": "Running",
                "public_ip": "",
                "traffic_used_gb": None,
                "billing_cost": None,
            }
            for _ in range(4)
        ]
        chunks = notify_templates.build_daily_report(rows, "2026-07-16")
        self.assertTrue(all(len(chunk["html"]) <= 4200 for chunk in chunks))
        self.assertGreater(len(chunks), 1)

    def test_account_block_warnings(self):
        block = notify_templates.account_block(
            {
                "name": "HK",
                "status": "Stopped",
                "public_ip": "1.2.3.4",
                "traffic_used_gb": None,
                "evicted": True,
                "usage_rate": 99.0,
                "billing_cost": -1,
            }
        )
        verdict = block["text"][-1]
        self.assertIn("超阈值已跳出", verdict)
        self.assertIn("已停机", verdict)
        self.assertIn("流量未知", verdict)
        self.assertIn("费用异常", verdict)

    def test_event_message_shape(self):
        self.assertEqual(
            notify_templates.event_message("x", "标题", "正文"), "标题\n正文"
        )
        self.assertEqual(notify_templates.event_message("x", "标题", ""), "标题")
        self.assertIn(
            "EIP 已更换",
            notify_templates.eip_replace_text("HK", "1.1.1.1", "2.2.2.2", ["a.com"]),
        )


if __name__ == "__main__":
    unittest.main()
