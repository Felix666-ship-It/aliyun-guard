import datetime as dt
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

import aliyun_guard as guard
import cdt_actions
import cdt_bot
import cdt_engine
import cdt_panel
import ddns


def make_account(ident="a", used=10.0, status="Running", ip="1.2.3.4", **extra):
    data = {
        "id": ident,
        "name": ident.upper(),
        "access_key_id": "ak-" + ident,
        "access_key_secret": "sk-" + ident,
        "region": "cn-hongkong",
        "instance_id": "i-" + ident,
        "quota_gb": 200.0,
        "traffic_gb": used,
        "status": status,
        "public_ip": ip,
        "ddns_enabled": True,
        "billing_enabled": False,
        "group_ids": [],
        "site": "global",
    }
    data.update(extra)
    return data


def make_domain(name="a.example.com", **extra):
    data = {
        "name": name,
        "zone": "example.com",
        "priority": 0,
        "record_type": "A",
        "ttl": 1,
        "proxied": False,
        "enabled": True,
        "group": "",
        "current_account_id": "a",
        "current_ip": "1.2.3.4",
        "fallback_active": False,
    }
    data.update(extra)
    return data


class ConfigSandbox:
    """Runs guard functions against a temp config/state pair."""

    def __init__(self, config, state=None):
        self.dir = tempfile.TemporaryDirectory()
        base = Path(self.dir.name)
        self.config_file = base / "config.json"
        self.state_file = base / "state.json"
        self.config_file.write_text(json.dumps(config), encoding="utf-8")
        self.state_file.write_text(json.dumps(state or {}), encoding="utf-8")
        self.patches = [
            mock.patch.object(guard, "CONFIG_FILE", self.config_file),
            mock.patch.object(guard, "STATE_FILE", self.state_file),
        ]

    def __enter__(self):
        for patch in self.patches:
            patch.start()
        return self

    def __exit__(self, *args):
        for patch in reversed(self.patches):
            patch.stop()
        self.dir.cleanup()

    def load(self):
        return guard.load_config()

    def state(self):
        return json.loads(self.state_file.read_text(encoding="utf-8"))


def base_config(accounts=None, domains=None, groups=None, cdt=None):
    config = json.loads(json.dumps(guard.DEFAULT_CONFIG))
    config["telegram"] = {"bot_token": "t", "chat_id": "1", "timeout_seconds": 5}
    config["accounts"] = accounts if accounts is not None else [make_account()]
    config["domains"] = domains if domains is not None else []
    config["groups"] = groups or []
    config["cdt"] = dict(cdt_engine.DEFAULT_CDT_CONFIG)
    config["cdt"]["enabled"] = True
    if cdt:
        config["cdt"].update(cdt)
    return config


class ConfigValidationTests(unittest.TestCase):
    def test_accounts_block_is_validated(self):
        config = base_config()
        guard.validate_config(config)
        broken = base_config()
        broken["accounts"][0]["instance_id"] = ""
        with self.assertRaises(guard.GuardError):
            guard.validate_config(broken)

    def test_duplicate_accounts_rejected(self):
        config = base_config(accounts=[make_account("a"), make_account("a")])
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_cdt_enabled_requires_sane_settings(self):
        config = base_config(cdt={"fallback_address": "bad host!"})
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_groups_and_domains_validated(self):
        config = base_config(
            groups=[{"name": "g1"}, {"name": "g2"}],
            domains=[make_domain("a.example.com"), make_domain("b.example.com")],
        )
        guard.validate_config(config)
        config["domains"] = [make_domain("a.example.com"), make_domain("A.example.com")]
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_users_only_config_still_validates(self):
        config = json.loads(json.dumps(guard.DEFAULT_CONFIG))
        config["users"] = [
            {
                "name": "HK",
                "ak": "ak",
                "sk": "sk",
                "region": "cn-hongkong",
                "instance_id": "i-1",
                "traffic_limit_gb": 180,
            }
        ]
        guard.validate_config(config)


class ActionsTests(unittest.TestCase):
    def test_save_account_roundtrip_and_masking(self):
        with ConfigSandbox(base_config(accounts=[])) as box:
            result = cdt_actions.save_account(
                guard,
                {
                    "name": "HK1",
                    "region": "cn-hongkong",
                    "instance_id": "i-hk1",
                    "access_key_id": "ak1",
                    "access_key_secret": "sk1",
                    "quota_gb": 180,
                    "priority": 2,
                    "daily_on_time": "08:00",
                    "daily_off_time": "23:00",
                    "ddns_enabled": True,
                },
            )
            self.assertEqual(result["index"], 0)
            payload = cdt_actions.payload(guard)
            self.assertEqual(len(payload["accounts"]), 1)
            self.assertTrue(payload["accounts"][0]["secret_key_configured"])
            self.assertNotIn("sk1", json.dumps(payload))
            self.assertNotIn("access_key_secret", json.dumps(payload))

            cdt_actions.save_account(
                guard,
                {
                    "name": "HK1",
                    "region": "cn-hongkong",
                    "instance_id": "i-hk1",
                    "access_key_id": "ak1",
                    "access_key_secret": "",
                    "quota_gb": 200,
                    "priority": 0,
                    "daily_on_time": "09:00",
                    "daily_off_time": "22:00",
                    "ddns_enabled": False,
                },
                index=0,
            )
            stored = box.load()["accounts"][0]
            self.assertEqual(stored["access_key_secret"], "sk1")
            self.assertEqual(stored["daily_on_time"], "09:00")
            self.assertFalse(stored["ddns_enabled"])

    def test_save_group_and_rename_propagates(self):
        with ConfigSandbox(base_config(groups=[{"name": "pool"}], accounts=[make_account("a", group_ids=["pool"])])) as box:
            cdt_actions.save_group(
                guard,
                {"name": "pool2", "switch_mode": "dynamic", "dynamic_interval_minutes": 45},
                index=0,
            )
            config = box.load()
            self.assertEqual(config["groups"][0]["name"], "pool2")
            self.assertEqual(config["accounts"][0]["group_ids"], ["pool2"])

    def test_group_rejects_duplicate_name(self):
        with ConfigSandbox(base_config(groups=[{"name": "a"}, {"name": "b"}])):
            with self.assertRaises(cdt_actions.CdtActionError):
                cdt_actions.save_group(guard, {"name": "b"})

    def test_delete_group_detaches_members_and_domains(self):
        with ConfigSandbox(
            base_config(
                groups=[{"name": "g1"}],
                domains=[make_domain(group="g1")],
            )
        ) as box:
            cdt_actions.delete_group(guard, 0)
            config = box.load()
            self.assertEqual(config["groups"], [])
            self.assertEqual(config["domains"][0]["group"], "")

    def test_domain_validation(self):
        with ConfigSandbox(base_config()):
            cdt_actions.save_domain(guard, {"name": "New.Example.com", "record_type": "A", "ttl": 60})
            with self.assertRaises(cdt_actions.CdtActionError):
                cdt_actions.save_domain(guard, {"name": "new.example.com"})
            with self.assertRaises(cdt_actions.CdtActionError):
                cdt_actions.save_domain(guard, {"name": "x.example.com", "record_type": "MX"})
            with self.assertRaises(cdt_actions.CdtActionError):
                cdt_actions.save_domain(guard, {"name": "y.example.com", "group": "missing"})

    def test_settings_update_clamps_and_masks(self):
        with ConfigSandbox(base_config()):
            cdt_actions.update_settings(
                guard,
                {
                    "enabled": True,
                    "switch_mode": "dynamic",
                    "quota_gb": 300,
                    "protection_threshold_pct": 90,
                    "dynamic_interval_minutes": 31,
                    "cloudflare_token": "cf-token",
                    "cloudflare_zone": "example.com",
                },
            )
            payload = cdt_actions.payload(guard)
            self.assertEqual(payload["settings"]["switch_mode"], "dynamic")
            self.assertEqual(payload["settings"]["dynamic_interval_minutes"], 31)
            self.assertTrue(payload["settings"]["cloudflare_configured"])
            self.assertNotIn("cf-token", json.dumps(payload))
            with self.assertRaises(cdt_actions.CdtActionError):
                cdt_actions.update_settings(guard, {"switch_mode": "nope"})

    def test_payload_reports_state(self):
        state = {"cdt": {"evicted_ids": ["a", "ghost"], "last_summary": "done"}}
        with ConfigSandbox(base_config(), state=state):
            payload = cdt_actions.payload(guard)
            self.assertEqual(payload["state"]["evicted_ids"], ["a"])
            self.assertEqual(payload["state"]["last_summary"], "done")


class PanelRoundTests(unittest.TestCase):
    def test_refresh_and_round_use_fake_client(self):
        config = base_config(
            accounts=[make_account("a", used=10.0), make_account("b", used=150.0, ip="2.2.2.2")],
            domains=[make_domain()],
            cdt={"switch_mode": "load_balance", "switch_diff_pct": 5},
        )
        calls = []

        class FakeClient:
            def __init__(self, account):
                self.account = account

            def cdt_traffic_gb(self):
                return self.account["traffic_gb"]

            def describe_instances(self, ids, region=None):
                return {
                    ids[0]: {"status": self.account["status"], "public_ip": self.account["public_ip"]}
                }

            def start_instance(self, instance_id, region=None):
                calls.append(("start", instance_id))

            def stop_instance(self, instance_id, stop_charging=False, region=None):
                calls.append(("stop", instance_id, stop_charging))

            def billing(self, currency="USD"):
                return {"cost": 1.0, "currency": currency, "balance": None}

        with ConfigSandbox(config) as box:
            state = box.state()
            with mock.patch.object(cdt_panel, "client_for", lambda account, **kw: FakeClient(account)), \
                 mock.patch.object(cdt_panel, "ddns_client", side_effect=cdt_panel.CdtPanelError("no token")):
                result = cdt_panel.run_round(box.load(), state, dry_run=False)
            self.assertTrue(result["enabled"])
            self.assertIn("动作", result["summary"])
            execution = result["execution"]
            self.assertEqual(execution["failed"], [])  # no DNS action was queued
            stored = box.load()
            self.assertEqual(stored["domains"][0]["current_account_id"], "a")
            self.assertIn("last_planned_at", state["cdt"])

    def test_dry_run_does_not_mutate(self):
        config = base_config(
            accounts=[make_account("a", used=199.0), make_account("b", used=10.0, ip="2.2.2.2")],
            domains=[make_domain()],
        )
        class FakeClient:
            def __init__(self, account):
                self.account = account

            def cdt_traffic_gb(self):
                return self.account["traffic_gb"]

            def describe_instances(self, ids, region=None):
                return {ids[0]: {"status": self.account["status"], "public_ip": self.account["public_ip"]}}

            def billing(self, currency="USD"):
                return {"cost": 0}

        with ConfigSandbox(config) as box:
            state = box.state()
            with mock.patch.object(cdt_panel, "client_for", lambda account, **kw: FakeClient(account)):
                result = cdt_panel.run_round(box.load(), state, dry_run=True)
            self.assertTrue(result["dry_run"])
            self.assertTrue(result["plan"]["actions"])
            self.assertEqual(box.load()["domains"][0]["current_account_id"], "a")

    def test_report_chunks_from_config(self):
        with ConfigSandbox(base_config(accounts=[make_account("a", billing_enabled=True)])):
            config = guard.load_config()
            chunks = cdt_panel.daily_report_chunks(config, now=dt.datetime(2026, 7, 16, 1, 0))
            self.assertEqual(len(chunks), 1)
            self.assertIn("HK" if False else "A", chunks[0]["text"])


class DailyReportTests(unittest.TestCase):
    def test_send_daily_report_once_per_day(self):
        config = base_config(accounts=[make_account("a")])
        config["telegram"] = {"bot_token": "t", "chat_id": "1", "timeout_seconds": 5}
        sent = []
        with ConfigSandbox(config) as box:
            with mock.patch.object(guard, "send_telegram_message", lambda telegram, text: sent.append(text)):
                first = guard.send_daily_report_if_due(guard.load_config(), now=dt.datetime(2026, 7, 16, 1, 0))
                second = guard.send_daily_report_if_due(guard.load_config(), now=dt.datetime(2026, 7, 16, 2, 0))
            self.assertEqual(first, 1)
            self.assertIsNone(second)
            self.assertTrue(sent)
            self.assertEqual(box.state()["cdt"]["daily_report_date"], "2026-07-16")

    def test_skips_report_when_telegram_missing(self):
        config = base_config(accounts=[make_account("a")])
        config["telegram"] = {"bot_token": "", "chat_id": ""}
        with ConfigSandbox(config) as box:
            with mock.patch.object(guard, "send_telegram_message") as send:
                result = guard.send_daily_report_if_due(
                    guard.load_config(), now=dt.datetime(2026, 7, 16, 12, 0)
                )
            self.assertIsNone(result)
            send.assert_not_called()
            self.assertNotIn("daily_report_date", (box.state().get("cdt") or {}))

    def test_daily_report_respects_time_and_switch(self):
        config = base_config(accounts=[make_account("a")], cdt={"daily_report_time": "09:00"})
        config["telegram"] = {"bot_token": "t", "chat_id": "1", "timeout_seconds": 5}
        with ConfigSandbox(config):
            self.assertIsNone(
                guard.send_daily_report_if_due(guard.load_config(), now=dt.datetime(2026, 7, 16, 8, 0))
            )
        config = base_config(accounts=[make_account("a")], cdt={"daily_report_enabled": False})
        config["telegram"] = {"bot_token": "t", "chat_id": "1", "timeout_seconds": 5}
        with ConfigSandbox(config):
            self.assertIsNone(
                guard.send_daily_report_if_due(guard.load_config(), now=dt.datetime(2026, 7, 16, 23, 0))
            )


class EipTests(unittest.TestCase):
    def test_replace_eip_happy_path_and_rollback(self):
        account = make_account("a")
        config = base_config(accounts=[account], domains=[make_domain()])
        events = []

        class FakeClient:
            def __init__(self):
                self.calls = []

            def describe_eip_for_instance(self, instance_id):
                return {"allocation_id": "eip-old", "ip": "1.2.3.4", "bandwidth": 100,
                        "bandwidth_package_id": "bwp-1"}

            def allocate_eip(self):
                self.calls.append("allocate")
                return {"allocation_id": "eip-new", "ip": "9.9.9.9"}

            def unassociate_eip(self, allocation, instance):
                self.calls.append(("unassociate", allocation))

            def wait_eip_unassociated(self, instance, timeout=0):
                self.calls.append("wait")

            def associate_eip(self, allocation, instance):
                self.calls.append(("associate", allocation))

            def set_eip_bandwidth(self, allocation, bandwidth):
                self.calls.append(("bandwidth", bandwidth))

            def describe_instances(self, ids, region=None):
                return {ids[0]: {"status": "Running", "public_ip": "9.9.9.9"}}

            def remove_eip_from_package(self, package, allocation):
                self.calls.append(("remove-package", package, allocation))

            def add_eip_to_package(self, package, allocation):
                self.calls.append(("add-package", package, allocation))

            def release_eip(self, allocation):
                self.calls.append(("release", allocation))

        client = FakeClient()
        with ConfigSandbox(config):
            with mock.patch.object(cdt_panel, "client_for", lambda account, **kw: client), \
                 mock.patch.object(cdt_panel, "sync_domain", lambda cfg, entry, ip, client=None: {"status": "synced"}):
                result = cdt_panel.replace_eip(account, guard.load_config(), notify=lambda e, t, b: events.append((e, t, b)))
        self.assertEqual(result["old_ip"], "1.2.3.4")
        self.assertEqual(result["new_ip"], "9.9.9.9")
        self.assertIn(("bandwidth", 100), client.calls)
        self.assertIn(("release", "eip-old"), client.calls)
        self.assertTrue(any(event[0] == "eip_replace" and "已更换" in event[1] for event in events))

    def test_replace_eip_rolls_back_when_bind_fails(self):
        account = make_account("a")
        config = base_config(accounts=[account], domains=[])
        events = []

        class FakeClient:
            def __init__(self):
                self.calls = []

            def describe_eip_for_instance(self, instance_id):
                return {"allocation_id": "eip-old", "ip": "1.2.3.4", "bandwidth": 0,
                        "bandwidth_package_id": None}

            def allocate_eip(self):
                return {"allocation_id": "eip-new", "ip": "9.9.9.9"}

            def unassociate_eip(self, allocation, instance):
                self.calls.append(("unassociate", allocation))

            def wait_eip_unassociated(self, instance, timeout=0):
                pass

            def associate_eip(self, allocation, instance):
                raise RuntimeError("bind failed")

            def release_eip(self, allocation):
                self.calls.append(("release", allocation))

            def describe_instances(self, ids, region=None):
                return {}

        client = FakeClient()
        with ConfigSandbox(config):
            with mock.patch.object(cdt_panel, "client_for", lambda account, **kw: client), \
                 mock.patch.object(cdt_panel, "sync_domain", lambda *a, **k: {"status": "synced"}):
                with self.assertRaises(cdt_panel.CdtPanelError) as ctx:
                    cdt_panel.replace_eip(account, guard.load_config(), notify=lambda e, t, b: events.append((e, t, b)))
        self.assertIn("绑定新 EIP 失败", str(ctx.exception))
        self.assertIn(("release", "eip-new"), client.calls)
        self.assertTrue(any("失败" in event[1] for event in events))

    def test_swas_instance_is_rejected(self):
        account = make_account("a", instance_id="uuid-shaped")
        with ConfigSandbox(base_config(accounts=[])):
            with self.assertRaises(cdt_panel.CdtPanelError):
                cdt_panel.replace_eip(account, guard.load_config())


class SyncDomainTests(unittest.TestCase):
    def test_sync_domain_updates_cache_and_ip(self):
        config = base_config(domains=[make_domain(current_ip="1.1.1.1")],
                             cdt={"cloudflare_token": "cf"})
        entry = config["domains"][0]

        class FakeCf:
            def sync(self, domain, ip, **kwargs):
                return {"status": "synced", "zone_id": "z1", "record_id": "r1", "ip": ip}

        with ConfigSandbox(config):
            result = cdt_panel.sync_domain(guard.load_config(), entry, "2.2.2.2", client=FakeCf())
        self.assertEqual(result["status"], "synced")
        self.assertEqual(entry["current_ip"], "2.2.2.2")
        self.assertEqual(entry["ddns_cache"]["record_id"], "r1")

    def test_sync_domain_requires_token(self):
        config = base_config(domains=[make_domain()])
        with ConfigSandbox(config):
            with self.assertRaises(cdt_panel.CdtPanelError):
                cdt_panel.sync_domain(guard.load_config(), config["domains"][0], "2.2.2.2")


class BotTests(unittest.TestCase):
    def test_overview_and_domains_render(self):
        config = base_config(
            accounts=[make_account("a"), make_account("b", used=10)],
            groups=[{"name": "g1", "switch_mode": "dynamic"}],
            domains=[make_domain(group="g1")],
        )
        config["accounts"][0]["group_ids"] = ["g1"]
        with ConfigSandbox(config):
            text = cdt_bot.build_overview(guard)
            self.assertIn("CDT 流量调度", text)
            self.assertIn("动态切换", text)
            self.assertIn("g1", text)
            domains = cdt_bot.build_domains(guard)
            self.assertIn("a.example.com", domains)
            self.assertIn("未配置 Token", domains)

    def test_eip_choices_skip_non_ecs(self):
        config = base_config(accounts=[make_account("a"), make_account("swas", instance_id="uuid-1")])
        with ConfigSandbox(config):
            text, markup = cdt_bot.build_eip_choices(guard)
            self.assertIn("A", text)
            self.assertNotIn("SWAS", text)
            self.assertTrue(markup["inline_keyboard"])

    def test_account_detail(self):
        config = base_config(accounts=[make_account("a", used=50.0)])
        with ConfigSandbox(config):
            text = cdt_bot.build_account_detail(guard, "a")
            self.assertIn("i-a", text)
            self.assertIn("25.00%", text)

    def test_handle_command_returns_false_for_other_commands(self):
        config = base_config()
        with ConfigSandbox(config):
            service = mock.Mock()
            self.assertFalse(
                cdt_bot.handle_command(service, config, {"bot_token": "t"}, "1", "/status", "", None)
            )


class TelegramMenuTests(unittest.TestCase):
    def test_menu_contains_cdt_entries(self):
        import telegram_control

        text = telegram_control.TelegramControlService._main_text()
        self.assertIn("/cdt", text)
        self.assertIn("/eip", text)
        markup = telegram_control.TelegramControlService._menu_markup()
        callbacks = [button["callback_data"] for row in markup["inline_keyboard"] for button in row]
        self.assertIn("ag:cdt", callbacks)
        self.assertIn("ag:eip", callbacks)
        commands = [item["command"] for item in telegram_control.BOT_COMMANDS]
        for name in ("cdt", "domains", "groups", "eip"):
            self.assertIn(name, commands)


if __name__ == "__main__":
    unittest.main()
