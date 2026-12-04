import datetime as dt
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

import aliyun_guard as guard
import manager


def make_user(**overrides):
    user = {
        "name": "HK",
        "ak": "test-ak",
        "sk": "test-sk",
        "region": "cn-hongkong",
        "instance_id": "i-test123",
        "traffic_limit_gb": 180,
        "actions_enabled": True,
        "paused": False,
        "billing": {
            "enabled": False,
            "site": "china",
            "endpoint": "business.aliyuncs.com",
            "region": "cn-hangzhou",
            "currency_code": "CNY",
            "currency_symbol": "¥",
        },
    }
    user.update(overrides)
    return user


def make_config(user=None):
    config = json.loads(json.dumps(guard.DEFAULT_CONFIG))
    config["users"] = [user or make_user()]
    config["telegram"] = {"bot_token": "test-token", "chat_id": "123", "timeout_seconds": 5}
    return config


class GuardDecisionTests(unittest.TestCase):
    def test_safe_running_needs_no_action(self):
        with mock.patch.object(guard, "query_cdt_traffic_gb", return_value=46.22), mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ):
            result = guard.check_one(make_user(), make_config())
        self.assertEqual(result["level"], "ok")
        self.assertEqual(result["action"], "none")
        self.assertIn("运行正常", result["message"])

    def test_safe_stopped_starts_and_confirms(self):
        with mock.patch.object(guard, "query_cdt_traffic_gb", return_value=10.0), mock.patch.object(
            guard, "query_instance_status", return_value="Stopped"
        ), mock.patch.object(guard, "start_instance") as start, mock.patch.object(
            guard, "wait_for_status", return_value=("Running", None)
        ):
            result = guard.check_one(make_user(), make_config())
        start.assert_called_once()
        self.assertEqual(result["action"], "start")
        self.assertEqual(result["status_after"], "Running")
        self.assertEqual(result["level"], "action")

    def test_over_limit_running_stops(self):
        with mock.patch.object(guard, "query_cdt_traffic_gb", return_value=180.0), mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ), mock.patch.object(guard, "stop_instance") as stop, mock.patch.object(
            guard, "wait_for_status", return_value=("Stopped", None)
        ):
            result = guard.check_one(make_user(), make_config())
        stop.assert_called_once()
        self.assertEqual(result["action"], "stop")
        self.assertEqual(result["level"], "action")
        self.assertEqual(result["status_after"], "Stopped")

    def test_dry_run_never_calls_stop(self):
        with mock.patch.object(guard, "query_cdt_traffic_gb", return_value=200.0), mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ), mock.patch.object(guard, "stop_instance") as stop:
            result = guard.check_one(make_user(), make_config(), dry_run=True)
        stop.assert_not_called()
        self.assertIn("演练", result["message"])

    def test_cdt_error_is_attributed(self):
        with mock.patch.object(guard, "query_cdt_traffic_gb", side_effect=RuntimeError("bad key")), mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ):
            result = guard.check_one(make_user(), make_config())
        self.assertEqual(result["level"], "error")
        self.assertTrue(any("CDT 流量查询失败" in error for error in result["errors"]))
        self.assertEqual(result["status_before"], "Running")

    def test_bill_error_does_not_block_keepalive_action(self):
        billing = dict(guard.DEFAULT_BILLING)
        with mock.patch.object(guard, "query_cdt_traffic_gb", return_value=10.0), mock.patch.object(
            guard, "query_instance_status", return_value="Stopped"
        ), mock.patch.object(
            guard, "query_instance_bill", side_effect=RuntimeError("NoPermission")
        ), mock.patch.object(guard, "start_instance") as start, mock.patch.object(
            guard, "wait_for_status", return_value=("Running", None)
        ):
            result = guard.check_one(make_user(billing=billing), make_config())
        start.assert_called_once()
        self.assertTrue(result["action_performed"])
        self.assertEqual(result["status_after"], "Running")
        self.assertEqual(result["level"], "error")
        self.assertIn("BSS 账单查询失败", result["bill_error"])

    def test_bill_success_is_recorded(self):
        billing = dict(guard.DEFAULT_BILLING)
        with mock.patch.object(guard, "query_cdt_traffic_gb", return_value=10.0), mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ), mock.patch.object(guard, "query_instance_bill", return_value=(12.34, "CNY")):
            result = guard.check_one(make_user(billing=billing), make_config())
        self.assertEqual(result["bill_amount"], 12.34)
        self.assertEqual(result["bill_currency"], "CNY")
        self.assertEqual(result["level"], "ok")

    def test_paused_user_makes_no_api_calls(self):
        with mock.patch.object(guard, "query_cdt_traffic_gb") as traffic, mock.patch.object(
            guard, "query_instance_status"
        ) as status:
            result = guard.check_one(make_user(paused=True), make_config())
        traffic.assert_not_called()
        status.assert_not_called()
        self.assertEqual(result["level"], "paused")


class InstanceLogTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.original_log_file = guard.LOG_FILE
        guard.LOG_FILE = Path(self.temp.name) / "logs" / "guard.log"

    def tearDown(self):
        guard.LOG_FILE = self.original_log_file
        self.temp.cleanup()

    @staticmethod
    def result(name="HK", instance_id="i-test123", message="运行正常"):
        return {
            "name": name,
            "instance_id": instance_id,
            "traffic_gb": 46.22,
            "limit_gb": 180.0,
            "status_before": "Running",
            "status_after": "Running",
            "billing_enabled": True,
            "bill_amount": 12.34,
            "bill_currency": "CNY",
            "bill_symbol": "¥",
            "bill_error": None,
            "action": "none",
            "action_performed": False,
            "level": "ok",
            "message": message,
            "errors": [],
        }

    def test_disabled_instance_log_does_not_create_file(self):
        user = make_user(instance_log_enabled=False)
        self.assertFalse(guard.write_instance_log(user, self.result()))
        self.assertFalse(guard.instance_log_path(user).exists())

    def test_enabled_instance_log_is_private_and_redacted(self):
        token = "123456789:" + "A" * 30
        node = "vless://uuid@node.example:443?security=tls"
        proxy = "socks5://user:password@proxy.example:1080"
        user = make_user(
            instance_log_enabled=True,
            ak="private-access-key",
            sk="private-secret-key",
        )
        result = self.result(
            message="{} {} {} {} {}".format(
                user["ak"], user["sk"], token, node, proxy
            )
        )
        self.assertTrue(guard.write_instance_log(user, result))
        path = guard.instance_log_path(user)
        content = path.read_text(encoding="utf-8")
        self.assertIn("事件=周期检测", content)
        self.assertIn("流量=46.22/180.00 GB", content)
        for secret in (user["ak"], user["sk"], token, node, proxy):
            self.assertNotIn(secret, content)
        if os.name != "nt":
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)

    def test_instance_paths_are_safe_and_separate(self):
        first = make_user(
            name="Unsafe",
            instance_id="../../etc/passwd",
            instance_log_enabled=True,
        )
        second = make_user(
            name="SG",
            region="ap-southeast-1",
            instance_id="i-second",
            instance_log_enabled=True,
        )
        first_path = guard.instance_log_path(first)
        second_path = guard.instance_log_path(second)
        self.assertEqual(first_path.parent, guard.LOG_FILE.parent / "instances")
        self.assertNotIn("..", first_path.name)
        self.assertNotEqual(first_path, second_path)
        guard.write_instance_log(first, self.result("Unsafe", first["instance_id"]))
        guard.write_instance_log(second, self.result("SG", second["instance_id"]))
        self.assertNotIn("SG", first_path.read_text(encoding="utf-8"))
        self.assertNotIn("Unsafe", second_path.read_text(encoding="utf-8"))

    def test_instance_log_switch_must_be_boolean(self):
        config = make_config(make_user(instance_log_enabled="yes"))
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)


class ScheduleTests(unittest.TestCase):
    @staticmethod
    def scheduled_user(start_time="08:00", stop_time="23:00", **overrides):
        user = make_user(
            schedule={
                "enabled": True,
                "start_time": start_time,
                "stop_time": stop_time,
            }
        )
        user.update(overrides)
        return user

    def test_regular_schedule_boundaries(self):
        user = self.scheduled_user()
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 16, 7, 59)), "stopped"
        )
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 16, 8, 0)), "running"
        )
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 16, 22, 59)), "running"
        )
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 16, 23, 0)), "stopped"
        )

    def test_overnight_schedule_boundaries(self):
        user = self.scheduled_user("22:30", "06:15")
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 16, 23, 0)), "running"
        )
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 17, 6, 14)), "running"
        )
        self.assertEqual(
            guard.schedule_target(user, dt.datetime(2026, 7, 17, 6, 15)), "stopped"
        )

    def test_rejects_equal_or_invalid_schedule_times(self):
        config = make_config(self.scheduled_user("08:00", "08:00"))
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)
        config["users"][0]["schedule"] = {
            "enabled": "false",
            "start_time": "08:00",
            "stop_time": "23:00",
        }
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)
        config["users"][0]["schedule"]["stop_time"] = "24:00"
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_schedule_stop_runs_even_when_cdt_query_fails(self):
        user = self.scheduled_user()
        now = dt.datetime(2026, 7, 16, 23, 0)
        with mock.patch.object(
            guard, "query_cdt_traffic_gb", side_effect=RuntimeError("temporary")
        ), mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ), mock.patch.object(guard, "stop_instance") as stop, mock.patch.object(
            guard, "wait_for_status", return_value=("Stopped", None)
        ):
            result = guard.check_one(
                user, make_config(user), now=now, scheduled_action="stop"
            )
        stop.assert_called_once_with(user, guard.get_stop_mode(user, make_config(user)))
        self.assertTrue(result["action_performed"])
        self.assertEqual(result["action"], "schedule_stop")
        self.assertEqual(result["status_after"], "Stopped")
        self.assertEqual(result["level"], "error")
        self.assertTrue(any("CDT 流量查询失败" in item for item in result["errors"]))

    def test_schedule_start_requires_safe_traffic(self):
        user = self.scheduled_user()
        now = dt.datetime(2026, 7, 16, 8, 0)
        with mock.patch.object(
            guard, "query_cdt_traffic_gb", return_value=10.0
        ), mock.patch.object(
            guard, "query_instance_status", return_value="Stopped"
        ), mock.patch.object(guard, "start_instance") as start, mock.patch.object(
            guard, "wait_for_status", return_value=("Running", None)
        ):
            result = guard.check_one(
                user, make_config(user), now=now, scheduled_action="start"
            )
        start.assert_called_once_with(user)
        self.assertEqual(result["action"], "schedule_start")
        self.assertIn("定时开机", result["message"])

    def test_schedule_start_is_blocked_at_traffic_limit(self):
        user = self.scheduled_user()
        now = dt.datetime(2026, 7, 16, 8, 0)
        with mock.patch.object(
            guard, "query_cdt_traffic_gb", return_value=180.0
        ), mock.patch.object(
            guard, "query_instance_status", return_value="Stopped"
        ), mock.patch.object(guard, "start_instance") as start:
            result = guard.check_one(
                user, make_config(user), now=now, scheduled_action="start"
            )
        start.assert_not_called()
        self.assertEqual(result["action"], "none")
        self.assertIn("流量达到阈值", result["message"])

    def test_schedule_transition_forces_boundary_and_recovery_checks(self):
        user = self.scheduled_user()
        config = make_config(user)
        state = {
            "instances": {
                user["instance_id"]: {
                    "schedule_signature": "08:00|23:00",
                    "schedule_target": "stopped",
                }
            }
        }
        now = dt.datetime(2026, 7, 16, 8, 2)
        self.assertTrue(guard.has_due_schedule(config, state, now))
        state["instances"][user["instance_id"]]["schedule_target"] = "running"
        self.assertFalse(guard.has_due_schedule(config, state, now))

    def test_dry_run_does_not_consume_schedule_transition(self):
        user = self.scheduled_user()
        old = {
            "instances": {
                user["instance_id"]: {
                    "schedule_signature": "08:00|23:00",
                    "schedule_target": "stopped",
                }
            }
        }
        result = {
            "name": "HK",
            "instance_id": user["instance_id"],
            "traffic_gb": 10.0,
            "limit_gb": 180.0,
            "status_after": "Stopped",
            "bill_amount": None,
            "bill_currency": None,
            "bill_error": None,
            "level": "action",
            "message": "演练",
            "schedule_enabled": True,
            "schedule_start_time": "08:00",
            "schedule_stop_time": "23:00",
            "schedule_target": "running",
        }
        guard.update_state(
            old,
            [result],
            dt.datetime(2026, 7, 16, 8, 0),
            0.1,
            "演练",
            0,
            dry_run=True,
        )
        saved = old["instances"][user["instance_id"]]
        self.assertEqual(saved["schedule_target"], "stopped")
        self.assertNotIn("last_cycle_epoch", old)

    def test_paused_cycle_does_not_consume_schedule_transition(self):
        old = {
            "instances": {
                "i-test123": {
                    "schedule_signature": "08:00|23:00",
                    "schedule_target": "stopped",
                }
            }
        }
        result = {
            "name": "HK",
            "instance_id": "i-test123",
            "traffic_gb": None,
            "limit_gb": 180.0,
            "status_after": None,
            "bill_amount": None,
            "bill_currency": None,
            "bill_error": None,
            "level": "paused",
            "message": "监控已暂停",
            "paused": True,
            "schedule_enabled": True,
            "schedule_start_time": "08:00",
            "schedule_stop_time": "23:00",
            "schedule_target": "running",
        }
        guard.update_state(
            old,
            [result],
            dt.datetime(2026, 7, 16, 8, 0),
            0.1,
            "暂停",
            0,
        )
        saved = old["instances"]["i-test123"]
        self.assertEqual(saved["schedule_target"], "stopped")

    def test_cdt_reset_due_only_after_beijing_month_changes(self):
        before_reset = dt.datetime(
            2026, 7, 31, 23, 59, tzinfo=guard.CDT_TIMEZONE
        )
        after_reset = dt.datetime(
            2026, 8, 1, 0, 0, tzinfo=guard.CDT_TIMEZONE
        )
        state = {"cdt_month_checked": "2026-07"}
        self.assertFalse(guard.cdt_monthly_reset_due(state, before_reset))
        self.assertTrue(guard.cdt_monthly_reset_due(state, after_reset))

    def test_cdt_reset_due_uses_previous_cycle_for_legacy_state(self):
        state = {"last_cycle_started_at": "2026-07-31T23:59:00+08:00"}
        now = dt.datetime(2026, 8, 1, 0, 0, tzinfo=guard.CDT_TIMEZONE)
        self.assertTrue(guard.cdt_monthly_reset_due(state, now))

    def test_cdt_reset_due_does_not_trigger_without_previous_cycle(self):
        now = dt.datetime(2026, 8, 15, 12, 0, tzinfo=guard.CDT_TIMEZONE)
        self.assertFalse(guard.cdt_monthly_reset_due({}, now))

    def test_update_state_marks_current_cdt_month_once(self):
        state = {}
        guard.update_state(
            state,
            [],
            dt.datetime(2026, 8, 1, 0, 0, tzinfo=guard.CDT_TIMEZONE),
            0.1,
            "完成",
            0,
        )
        self.assertEqual(state["cdt_month_checked"], "2026-08")
        self.assertFalse(
            guard.cdt_monthly_reset_due(
                state,
                dt.datetime(2026, 8, 1, 0, 1, tzinfo=guard.CDT_TIMEZONE),
            )
        )

    def test_scheduled_runner_bypasses_interval_for_cdt_month_reset(self):
        user = self.scheduled_user()
        config = make_config(user)
        state = {"cdt_month_checked": "2026-07", "instances": {}}
        lock = mock.MagicMock()
        lock.__enter__.return_value = True
        lock.__exit__.return_value = False
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
            guard, "APP_DIR", Path(directory)
        ), mock.patch.object(
            guard, "cycle_lock", return_value=lock
        ), mock.patch.object(
            guard, "load_config", return_value=config
        ), mock.patch.object(
            guard, "load_state", return_value=state
        ), mock.patch.object(
            guard, "is_due", return_value=False
        ), mock.patch.object(
            guard, "has_due_schedule", return_value=False
        ), mock.patch.object(
            guard, "cdt_monthly_reset_due", return_value=True
        ), mock.patch.object(
            guard, "run_cycle", return_value=0
        ) as run:
            code = guard.run_scheduled()
        self.assertEqual(code, 0)
        run.assert_called_once()
        self.assertIn("started_at", run.call_args.kwargs)

    def test_scheduled_runner_bypasses_interval_for_schedule_transition(self):
        user = self.scheduled_user()
        config = make_config(user)
        state = {"last_cycle_epoch": 1000.0, "instances": {}}
        lock = mock.MagicMock()
        lock.__enter__.return_value = True
        lock.__exit__.return_value = False
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
            guard, "APP_DIR", Path(directory)
        ), mock.patch.object(
            guard, "cycle_lock", return_value=lock
        ), mock.patch.object(
            guard, "load_config", return_value=config
        ), mock.patch.object(
            guard, "load_state", return_value=state
        ), mock.patch.object(
            guard, "is_due", return_value=False
        ), mock.patch.object(
            guard, "has_due_schedule", return_value=True
        ), mock.patch.object(
            guard, "run_cycle", return_value=0
        ) as run:
            code = guard.run_scheduled()
        self.assertEqual(code, 0)
        run.assert_called_once()
        self.assertIn("started_at", run.call_args.kwargs)


class GuardNotificationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.old_state = guard.STATE_FILE
        self.old_lock = guard.LOCK_FILE
        guard.STATE_FILE = Path(self.temp.name) / "state.json"
        guard.LOCK_FILE = Path(self.temp.name) / "cycle.lock"

    def tearDown(self):
        guard.STATE_FILE = self.old_state
        guard.LOCK_FILE = self.old_lock
        self.temp.cleanup()

    def test_always_mode_sends_each_cycle_summary(self):
        config = make_config()
        result = {
            "name": "HK",
            "instance_id": "i-test123",
            "traffic_gb": 46.22,
            "limit_gb": 180.0,
            "status_before": "Running",
            "status_after": "Running",
            "action": "none",
            "level": "ok",
            "message": "流量安全，实例运行正常",
            "errors": [],
            "paused": False,
        }
        with mock.patch.object(guard, "load_config", return_value=config), mock.patch.object(
            guard, "check_one", return_value=result
        ), mock.patch.object(guard, "send_telegram_message") as send:
            code = guard.run_cycle()
        self.assertEqual(code, 0)
        send.assert_called_once()
        message = send.call_args.args[1]
        self.assertIn("阿里云保活检测完成", message)
        self.assertIn("46.22 / 180.00 GB", message)
        state = json.loads(guard.STATE_FILE.read_text(encoding="utf-8"))
        self.assertTrue(state["last_cycle_ok"])
        self.assertEqual(state["cycle_count"], 1)

    def test_errors_mode_skips_healthy_cycle(self):
        config = make_config()
        config["notification_mode"] = "errors"
        healthy = {
            "name": "HK",
            "instance_id": "i-test123",
            "traffic_gb": 1.0,
            "limit_gb": 180.0,
            "status_before": "Running",
            "status_after": "Running",
            "action": "none",
            "level": "ok",
            "message": "正常",
            "errors": [],
            "paused": False,
        }
        with mock.patch.object(guard, "load_config", return_value=config), mock.patch.object(
            guard, "check_one", return_value=healthy
        ), mock.patch.object(guard, "send_telegram_message") as send:
            guard.run_cycle()
        send.assert_not_called()


    def test_telegram_retries_transient_network_error(self):
        response = mock.MagicMock()
        response.status_code = 200
        response.text = '{"ok": true, "result": {"id": 1}}'
        with mock.patch.object(
            guard, "_telegram_post", side_effect=[OSError("temporary"), response]
        ) as post, mock.patch.object(guard.time, "sleep"):
            result = guard.telegram_api(
                {"bot_token": "token", "timeout_seconds": 3, "retries": 3}, "getMe"
            )
        self.assertEqual(result["id"], 1)
        self.assertEqual(post.call_count, 2)

    def test_telegram_api_accepts_long_poll_request_timeout(self):
        response = mock.MagicMock(status_code=200)
        response.text = '{"ok": true, "result": []}'
        with mock.patch.object(guard, "_telegram_post", return_value=response) as post:
            guard.telegram_api(
                {"bot_token": "token", "timeout_seconds": 5, "retries": 1},
                "getUpdates",
                {"timeout": 20},
                request_timeout=30,
            )
        self.assertEqual(post.call_args.args[2], 30)

    def test_telegram_reuses_session_and_rebuilds_after_proxy_change(self):
        response = mock.MagicMock(status_code=200, text='{"ok": true, "result": {}}')
        first = mock.MagicMock()
        second = mock.MagicMock()
        first.post.return_value = response
        second.post.return_value = response
        requests_module = mock.MagicMock()
        requests_module.Session.side_effect = [first, second]
        guard.close_telegram_session()
        with mock.patch.object(guard, "requests", requests_module), mock.patch.object(
            guard, "REQUESTS_IMPORT_ERROR", None
        ):
            guard._telegram_post("https://api.telegram.org/botx/getMe", {}, 5, None)
            guard._telegram_post("https://api.telegram.org/botx/getMe", {}, 5, None)
            guard._telegram_post(
                "https://api.telegram.org/botx/getMe",
                {},
                5,
                {"https": "http://127.0.0.1:8080"},
            )
        guard.close_telegram_session()
        self.assertEqual(requests_module.Session.call_count, 2)
        self.assertEqual(first.post.call_count, 2)
        first.close.assert_called_once()
        second.close.assert_called_once()

    def test_telegram_uses_socks5_proxy(self):
        response = mock.MagicMock(status_code=200)
        response.text = '{"ok": true, "result": {"id": 1}}'
        telegram = {
            "bot_token": "token",
            "timeout_seconds": 5,
            "retries": 1,
            "connection_mode": "socks5",
            "proxy_url": "socks5h://user:secret@127.0.0.1:1080",
        }
        with mock.patch.object(guard, "_telegram_post", return_value=response) as post:
            guard.telegram_api(telegram, "getMe")
        self.assertEqual(
            post.call_args.args[3],
            {
                "http": "socks5h://user:secret@127.0.0.1:1080",
                "https": "socks5h://user:secret@127.0.0.1:1080",
            },
        )

    def test_telegram_uses_http_proxy(self):
        response = mock.MagicMock(status_code=200)
        response.text = '{"ok": true, "result": {"id": 1}}'
        telegram = {
            "bot_token": "token",
            "timeout_seconds": 5,
            "retries": 1,
            "connection_mode": "http",
            "proxy_url": "http://127.0.0.1:8080",
        }
        with mock.patch.object(guard, "_telegram_post", return_value=response) as post:
            guard.telegram_api(telegram, "getMe")
        self.assertEqual(post.call_args.args[3]["https"], "http://127.0.0.1:8080")

    def test_non_node_connection_stops_existing_node_proxy(self):
        with mock.patch.object(guard.telegram_proxy, "stop_node_proxy") as stop:
            base_url, proxies = guard.telegram_connection(
                {"connection_mode": "direct"}
            )
        stop.assert_called_once_with()
        self.assertEqual(base_url, "https://api.telegram.org")
        self.assertIsNone(proxies)

    def test_telegram_uses_api_reverse_proxy(self):
        response = mock.MagicMock(status_code=200)
        response.text = '{"ok": true, "result": {"id": 1}}'
        telegram = {
            "bot_token": "token",
            "timeout_seconds": 5,
            "retries": 1,
            "connection_mode": "api_proxy",
            "api_base_url": "https://telegram.example.com",
        }
        with mock.patch.object(guard, "_telegram_post", return_value=response) as post:
            guard.telegram_api(telegram, "getMe")
        self.assertEqual(post.call_args.args[0], "https://telegram.example.com/bottoken/getMe")
        self.assertIsNone(post.call_args.args[3])

    def test_telegram_uses_node_proxy(self):
        response = mock.MagicMock(status_code=200)
        response.text = '{"ok": true, "result": {"id": 1}}'
        telegram = {
            "bot_token": "token",
            "timeout_seconds": 5,
            "retries": 1,
            "connection_mode": "node",
            "node_url": "vless://test-uuid@example.com:443?security=tls",
        }
        with mock.patch.object(
            guard.telegram_proxy,
            "ensure_node_proxy",
            return_value="socks5h://127.0.0.1:19001",
        ) as ensure, mock.patch.object(guard, "_telegram_post", return_value=response) as post:
            guard.telegram_api(telegram, "getMe")
        ensure.assert_called_once_with(telegram["node_url"])
        self.assertEqual(post.call_args.args[3]["https"], "socks5h://127.0.0.1:19001")

    def test_telegram_latency_samples_and_message_use_node_proxy(self):
        response = mock.MagicMock(status_code=200)
        response.text = '{"ok": true, "result": {"username": "test_bot"}}'
        telegram = {
            "bot_token": "token",
            "chat_id": "123",
            "timeout_seconds": 5,
            "retries": 1,
            "connection_mode": "node",
            "node_url": (
                "vless://11111111-1111-1111-1111-111111111111@example.com:443"
                "?security=tls#Hong%20Kong%2001"
            ),
        }
        with mock.patch.object(
            guard.telegram_proxy,
            "ensure_node_proxy",
            return_value="socks5h://127.0.0.1:19001",
        ) as ensure, mock.patch.object(
            guard, "_telegram_post", return_value=response
        ) as post, mock.patch.object(
            guard.time,
            "perf_counter",
            side_effect=[1.0, 1.020, 2.0, 2.030, 3.0, 3.040],
        ):
            guard.test_telegram(telegram, latency_attempts=3)
        self.assertEqual(ensure.call_count, 5)
        self.assertEqual(post.call_count, 5)
        self.assertTrue(all(call.args[3]["https"] == "socks5h://127.0.0.1:19001" for call in post.call_args_list))
        self.assertTrue(all(call.args[0].endswith("/getMe") for call in post.call_args_list[:4]))
        self.assertTrue(post.call_args_list[4].args[0].endswith("/sendMessage"))

    def test_proxy_notification_identifies_endpoint_without_credentials(self):
        telegram = {
            "chat_id": "123",
            "connection_mode": "socks5",
            "proxy_url": "socks5h://user:secret@proxy.example.com:1080",
        }
        with mock.patch.object(guard, "telegram_api", return_value={}) as api:
            guard.send_telegram_message(telegram, "保活检测完成")
        message = api.call_args.args[2]["text"]
        self.assertIn("Telegram 连接：SOCKS5 代理（proxy.example.com:1080）", message)
        self.assertNotIn("user", message)
        self.assertNotIn("secret", message)

    def test_node_notification_identifies_remark_without_node_secret(self):
        node_uuid = "11111111-1111-1111-1111-111111111111"
        telegram = {
            "chat_id": "123",
            "connection_mode": "node",
            "node_url": (
                "vless://{}@example.com:443?security=tls#Hong%20Kong%2001".format(
                    node_uuid
                )
            ),
        }
        with mock.patch.object(guard, "telegram_api", return_value={}) as api:
            guard.send_telegram_message(telegram, "保活检测完成")
        message = api.call_args.args[2]["text"]
        self.assertIn("Telegram 连接：VLESS 节点（Hong Kong 01）", message)
        self.assertNotIn(node_uuid, message)
        self.assertNotIn("vless://", message)

    def test_direct_notification_has_no_connection_suffix(self):
        telegram = {"chat_id": "123", "connection_mode": "direct"}
        with mock.patch.object(guard, "telegram_api", return_value={}) as api:
            guard.send_telegram_message(telegram, "保活检测完成")
        self.assertEqual(api.call_args.args[2]["text"], "保活检测完成")

    def test_telegram_test_message_includes_average_api_latency(self):
        telegram = {"chat_id": "123", "connection_mode": "node"}
        details = {}
        with mock.patch.object(
            guard, "telegram_api", return_value={"username": "test_bot"}
        ) as api, mock.patch.object(
            guard.time,
            "perf_counter",
            side_effect=[1.0, 1.042, 2.0, 2.042, 3.0, 3.042],
        ), mock.patch.object(guard, "send_telegram_message") as send:
            username = guard.test_telegram(
                telegram,
                latency_attempts=3,
                result_details=details,
            )
        self.assertEqual(username, "test_bot")
        self.assertEqual(api.call_count, 4)
        self.assertAlmostEqual(details["latency_ms"], 42.0)
        self.assertEqual(details["latency_attempts"], 3)
        self.assertIn("Telegram 往返延迟: 42 ms（3 次平均）", send.call_args.args[1])

    def test_node_proxy_start_error_redacts_node_credentials(self):
        node_uuid = "11111111-1111-1111-1111-111111111111"
        node_url = "vless://{}@example.com:443?security=tls".format(node_uuid)
        telegram = {
            "connection_mode": "node",
            "node_url": node_url,
        }
        with mock.patch.object(
            guard.telegram_proxy,
            "ensure_node_proxy",
            side_effect=guard.telegram_proxy.ProxyError(
                "sing-box failed for {} using {}".format(node_uuid, node_url)
            ),
        ):
            with self.assertRaises(guard.GuardError) as raised:
                guard.telegram_connection(telegram)
        message = str(raised.exception)
        self.assertNotIn(node_uuid, message)
        self.assertNotIn(node_url, message)
        self.assertIn("***", message)

    def test_api_reverse_proxy_error_redacts_base_url(self):
        base_url = "https://user:secret@telegram.example.com/private"
        text = guard.compact_error(
            RuntimeError("request failed for {}".format(base_url)),
            secrets=guard.telegram_secrets({"api_base_url": base_url}),
        )
        self.assertNotIn(base_url, text)
        self.assertNotIn("secret", text)

    def test_signed_aliyun_request_error_is_short_and_redacted(self):
        raw = (
            "SDK.HttpError HTTPSConnectionPool(host='cdt.aliyuncs.com', port=443): "
            "Max retries exceeded with url: /?Version=2021-08-13&Action="
            "ListCdtInternetTraffic&Timestamp=2026-08-28T02%3A12%3A53Z&"
            "SignatureNonce=nonce&AccessKeyId=ak&Signature=signature "
            "(Caused by SSLError(8, '[SSL: UNEXPECTED_EOF_WHILE_READING] EOF'))"
        )
        text = guard.compact_error(RuntimeError(raw), secrets=("ak", "signature"))
        self.assertEqual(
            text,
            "cdt.aliyuncs.com:443：TLS/SSL 连接被对端提前关闭（可能与出口网络、代理或 IPv4/IPv6 路径有关）",
        )
        self.assertNotIn("Timestamp", text)
        self.assertNotIn("SignatureNonce", text)
        self.assertNotIn("signature", text)

    def test_long_duration_is_human_readable(self):
        self.assertEqual(guard.format_duration(4666.5), "1 小时 17 分 46.5 秒")

    def test_dormant_saved_node_is_redacted_from_errors(self):
        node_uuid = "11111111-1111-1111-1111-111111111111"
        node_url = "vless://{}@example.com:443?security=tls#Saved".format(node_uuid)
        text = guard.compact_error(
            RuntimeError("request failed for {}".format(node_url)),
            secrets=guard.telegram_secrets({"node_urls": [node_url]}),
        )
        self.assertNotIn(node_url, text)
        self.assertNotIn(node_uuid, text)


class GuardCdtAccountCacheTests(unittest.TestCase):
    def run_cycle_with_users(self, users, traffic_side_effect):
        config = make_config(users[0])
        config["users"] = users
        with mock.patch.object(guard, "load_config", return_value=config), mock.patch.object(
            guard, "load_state", return_value={}
        ), mock.patch.object(guard, "save_state"), mock.patch.object(
            guard, "query_cdt_traffic_gb", side_effect=traffic_side_effect
        ) as traffic, mock.patch.object(
            guard, "query_instance_status", return_value="Running"
        ):
            code = guard.run_cycle(no_notify=True)
        return code, traffic

    def test_same_credentials_query_cdt_once_per_cycle(self):
        users = [
            make_user(name="HK-1", instance_id="i-test-1"),
            make_user(name="HK-2", instance_id="i-test-2"),
        ]
        code, traffic = self.run_cycle_with_users(users, [46.22])
        self.assertEqual(code, 0)
        traffic.assert_called_once_with(users[0])

    def test_different_credentials_are_not_merged(self):
        users = [
            make_user(name="HK", instance_id="i-test-1"),
            make_user(
                name="SG",
                ak="other-ak",
                sk="other-sk",
                region="ap-southeast-1",
                instance_id="i-test-2",
            ),
        ]
        code, traffic = self.run_cycle_with_users(users, [46.22, 12.5])
        self.assertEqual(code, 0)
        self.assertEqual(traffic.call_count, 2)

    def test_same_credentials_reuse_cdt_failure(self):
        users = [
            make_user(name="HK-1", instance_id="i-test-1"),
            make_user(name="HK-2", instance_id="i-test-2"),
        ]
        code, traffic = self.run_cycle_with_users(users, RuntimeError("temporary"))
        self.assertEqual(code, 1)
        traffic.assert_called_once_with(users[0])


class GuardPerformanceCacheTests(unittest.TestCase):
    def test_billing_cache_reuses_success_and_keeps_value_on_refresh_error(self):
        user = make_user(billing=dict(guard.DEFAULT_BILLING))
        state = {}
        now = dt.datetime(2026, 7, 21, 1, 0, tzinfo=dt.timezone.utc)
        with mock.patch.object(
            guard, "query_instance_bill", return_value=(12.34, "CNY")
        ) as query:
            first = guard.query_instance_bill_cached(user, state, 3600, now=now)
            cached = guard.query_instance_bill_cached(
                user, state, 3600, now=now + dt.timedelta(minutes=30)
            )
        self.assertFalse(first[3])
        self.assertTrue(cached[3])
        query.assert_called_once_with(user)
        with mock.patch.object(
            guard, "query_instance_bill", side_effect=RuntimeError("temporary")
        ):
            failed = guard.query_instance_bill_cached(
                user,
                state,
                3600,
                now=now + dt.timedelta(hours=2),
                force_refresh=True,
            )
        self.assertEqual(failed[:2], (12.34, "CNY"))
        self.assertTrue(failed[3])
        self.assertIsInstance(failed[4], RuntimeError)

    def test_ecs_status_prefetch_groups_by_credentials_and_region(self):
        users = [
            make_user(instance_id="i-one"),
            make_user(name="HK-2", instance_id="i-two"),
            make_user(name="SG", region="ap-southeast-1", instance_id="i-three"),
        ]

        def batch(group):
            return {
                str(user["instance_id"]): "Running"
                for user in group
            }

        with mock.patch.object(guard, "SDK_IMPORT_ERROR", None), mock.patch.object(
            guard, "query_instance_statuses", side_effect=batch
        ) as query:
            result = guard.prefetch_instance_statuses(users)
        self.assertEqual(query.call_count, 2)
        self.assertEqual(result[guard.ecs_status_cache_key(users[1])][0], "Running")

    def test_ecs_status_prefetch_isolates_failed_instance(self):
        users = [
            make_user(name="HK-1", instance_id="i-one"),
            make_user(name="HK-bad", instance_id="i-invalid"),
            make_user(name="HK-2", instance_id="i-two"),
            make_user(name="HK-3", instance_id="i-three"),
        ]

        def batch(group):
            if any(user["instance_id"] == "i-invalid" for user in group):
                raise RuntimeError("invalid instance id")
            return {user["instance_id"]: "Running" for user in group}

        with mock.patch.object(guard, "SDK_IMPORT_ERROR", None), mock.patch.object(
            guard, "query_instance_statuses", side_effect=batch
        ) as query:
            result = guard.prefetch_instance_statuses(users)
        self.assertEqual(query.call_count, 5)
        self.assertEqual(result[guard.ecs_status_cache_key(users[0])], ("Running", None))
        self.assertIsInstance(result[guard.ecs_status_cache_key(users[1])][1], RuntimeError)
        self.assertEqual(result[guard.ecs_status_cache_key(users[2])], ("Running", None))
        self.assertEqual(result[guard.ecs_status_cache_key(users[3])], ("Running", None))

    def test_ecs_status_prefetch_caps_global_failure_retries(self):
        users = [
            make_user(name="HK-{}".format(index), instance_id="i-{}".format(index))
            for index in range(100)
        ]
        with mock.patch.object(guard, "SDK_IMPORT_ERROR", None), mock.patch.object(
            guard, "query_instance_statuses", side_effect=RuntimeError("region outage")
        ) as query:
            result = guard.prefetch_instance_statuses(users)
        self.assertEqual(query.call_count, guard.MAX_ECS_STATUS_BATCH_CALLS)
        self.assertEqual(len(result), len(users))
        self.assertTrue(all(error is not None for _status, error in result.values()))

    def test_telegram_429_honors_retry_after(self):
        limited = mock.MagicMock(status_code=429)
        limited.text = '{"ok": false, "parameters": {"retry_after": 30}}'
        limited.headers = {"Retry-After": "30"}
        success = mock.MagicMock(status_code=200)
        success.text = '{"ok": true, "result": {"id": 1}}'
        telegram = {
            "bot_token": "token",
            "chat_id": "123",
            "timeout_seconds": 5,
            "retries": 2,
            "connection_mode": "direct",
        }
        with mock.patch.object(
            guard, "_telegram_post", side_effect=[limited, success]
        ), mock.patch.object(guard.time, "sleep") as sleep:
            result = guard.telegram_api(telegram, "getMe")
        self.assertEqual(result["id"], 1)
        sleep.assert_called_once_with(30)

    def test_heartbeat_uses_nondurable_atomic_write(self):
        with mock.patch.object(guard, "atomic_write_json") as write:
            guard.write_heartbeat("running")
        self.assertFalse(write.call_args.kwargs["durable"])

    def test_s3_protocol_import_does_not_eagerly_load_heavy_dependencies(self):
        guard_source = (ROOT / "src" / "aliyun_guard.py").read_text(encoding="utf-8")
        s3_source = (ROOT / "src" / "s3_backup.py").read_text(encoding="utf-8")
        self.assertIn("\nimport s3_backup\n", guard_source)
        self.assertNotIn("\nimport boto3\n", s3_source)
        self.assertNotIn("\nimport backup_manager\n", s3_source)
        self.assertIn('importlib.import_module("boto3")', s3_source)
        self.assertIn('importlib.import_module("backup_manager")', s3_source)


class ConfigTests(unittest.TestCase):
    def test_durable_atomic_json_write_syncs_parent_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            with mock.patch.object(guard, "fsync_directory") as sync_directory:
                guard.atomic_write_json(path, {"version": 1})
            sync_directory.assert_called_once_with(path.parent)

    def test_non_durable_atomic_json_write_skips_parent_directory_sync(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "heartbeat.json"
            with mock.patch.object(guard, "fsync_directory") as sync_directory:
                guard.atomic_write_json(path, {"status": "running"}, durable=False)
            sync_directory.assert_not_called()

    def test_ipv4_dns_wrapper_preserves_getaddrinfo_keyword_signature(self):
        ipv6 = (
            guard.socket.AF_INET6,
            guard.socket.SOCK_STREAM,
            6,
            "",
            ("2001:4860:4860::8888", 443, 0, 0),
        )
        ipv4 = (
            guard.socket.AF_INET,
            guard.socket.SOCK_STREAM,
            6,
            "",
            ("8.8.8.8", 443),
        )
        original_lookup = guard.socket.getaddrinfo
        original_patched = guard._IPV4_PATCHED
        lookup = mock.Mock(return_value=[ipv6, ipv4])
        try:
            guard.socket.getaddrinfo = lookup
            guard._IPV4_PATCHED = False
            guard.enable_ipv4_only()
            result = guard.socket.getaddrinfo(
                "subscription.example", 443, type=guard.socket.SOCK_STREAM
            )
        finally:
            guard.socket.getaddrinfo = original_lookup
            guard._IPV4_PATCHED = original_patched

        self.assertEqual(result, [ipv4])
        lookup.assert_called_once_with(
            "subscription.example", 443, 0, guard.socket.SOCK_STREAM, 0, 0
        )

    def test_atomic_json_writes_are_safe_under_thread_contention(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "config.json"
            barrier = threading.Barrier(24)

            def write(index):
                barrier.wait()
                guard.atomic_write_json(path, {"index": index, "value": "x" * 1024})

            with ThreadPoolExecutor(max_workers=24) as pool:
                futures = [pool.submit(write, index) for index in range(24)]
                for future in futures:
                    future.result()
            self.assertIsInstance(json.loads(path.read_text(encoding="utf-8")), dict)
            self.assertEqual(list(Path(directory).glob("*.tmp")), [])

    def test_bot_control_defaults_to_enabled_and_uses_private_chat_id(self):
        config = make_config()
        config["telegram"].update({"chat_id": "5902850250"})
        loaded = guard.deep_merge(guard.DEFAULT_CONFIG, config)
        self.assertTrue(loaded["telegram"]["control_enabled"])
        self.assertEqual(
            guard.telegram_control_admin_ids(loaded["telegram"]),
            [5902850250],
        )

    def test_explicit_bot_admins_override_notification_chat(self):
        telegram = {
            "chat_id": "5902850250",
            "control_admin_ids": [1001, "1002", 1001],
        }
        self.assertEqual(guard.telegram_control_admin_ids(telegram), [1001, 1002])

    def test_rejects_invalid_bot_admin_id(self):
        config = make_config()
        config["telegram"]["control_admin_ids"] = ["not-a-user-id"]
        with self.assertRaisesRegex(guard.GuardError, "管理员用户 ID"):
            guard.validate_config(config)

    def test_load_config_migrates_legacy_node_url_to_saved_nodes(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Legacy"
        )
        config = make_config()
        config["telegram"].update({"connection_mode": "direct", "node_url": node_url})
        config["telegram"].pop("node_urls", None)
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config_path.write_text(json.dumps(config), encoding="utf-8")
            with mock.patch.object(guard, "CONFIG_FILE", config_path):
                loaded = guard.load_config()
        self.assertEqual(loaded["telegram"]["node_url"], node_url)
        self.assertEqual(loaded["telegram"]["node_urls"], [node_url])

    def test_subscription_merge_replaces_source_nodes_and_preserves_manual_nodes(self):
        manual = "anytls://manual-password@manual.example:443#Manual"
        old = "anytls://old-password@old.example:443#Old"
        new = "anytls://new-password@new.example:443#New"
        telegram = json.loads(json.dumps(guard.DEFAULT_CONFIG["telegram"]))
        telegram.update(
            {
                "connection_mode": "node",
                "node_url": old,
                "node_urls": [manual, old],
                "subscription_url": "https://old.example/list",
                "subscription_node_urls": [old],
            }
        )

        merged = guard.set_telegram_subscription_nodes(
            telegram, "https://new.example/list", [new]
        )

        self.assertEqual(merged, [manual, new])
        self.assertEqual(telegram["subscription_node_urls"], [new])
        self.assertEqual(telegram["subscription_url"], "https://new.example/list")
        self.assertEqual(telegram["node_url"], "")
        self.assertEqual(telegram["connection_mode"], "direct")

    def test_subscription_refresh_is_due_after_seven_days_with_hourly_retry(self):
        telegram = json.loads(json.dumps(guard.DEFAULT_CONFIG["telegram"]))
        telegram["subscription_url"] = "https://subscription.example/list"
        telegram["subscription_last_refresh_epoch"] = 100.0
        telegram["subscription_last_attempt_epoch"] = 100.0
        due_at = 100.0 + guard.SUBSCRIPTION_REFRESH_SECONDS

        self.assertFalse(
            guard.telegram_subscription_refresh_due(telegram, due_at - 1)
        )
        self.assertTrue(guard.telegram_subscription_refresh_due(telegram, due_at))
        telegram["subscription_last_attempt_epoch"] = due_at
        self.assertFalse(
            guard.telegram_subscription_refresh_due(
                telegram, due_at + guard.SUBSCRIPTION_RETRY_SECONDS - 1
            )
        )
        self.assertTrue(
            guard.telegram_subscription_refresh_due(
                telegram, due_at + guard.SUBSCRIPTION_RETRY_SECONDS
            )
        )

    def test_automatic_subscription_refresh_replaces_nodes_and_selects_available(self):
        manual = "anytls://manual-password@manual.example:443#Manual"
        old = "anytls://old-password@old.example:443#Old"
        first = "anytls://first-password@first.example:443#First"
        second = "anytls://second-password@second.example:443#Second"
        now = 100.0 + guard.SUBSCRIPTION_REFRESH_SECONDS
        config = json.loads(json.dumps(guard.DEFAULT_CONFIG))
        config["telegram"].update(
            {
                "bot_token": "test-token",
                "chat_id": "123",
                "connection_mode": "node",
                "node_url": old,
                "node_urls": [manual, old],
                "subscription_url": "https://subscription.example/list",
                "subscription_node_urls": [old],
                "subscription_last_refresh_epoch": 100.0,
                "subscription_last_attempt_epoch": 100.0,
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            guard.atomic_write_json(config_path, config)
            with mock.patch.object(
                guard, "CONFIG_FILE", config_path
            ), mock.patch.object(
                guard.telegram_proxy,
                "fetch_subscription_nodes",
                return_value=[first, second],
            ), mock.patch.object(
                guard,
                "_subscription_node_reachable",
                side_effect=[False, True],
            ) as reachable:
                result = guard.refresh_telegram_subscription_if_due(now)
                saved = guard.load_config()["telegram"]

        self.assertTrue(result["updated"])
        self.assertTrue(result["selected"])
        self.assertEqual(saved["node_urls"], [manual, first, second])
        self.assertEqual(saved["subscription_node_urls"], [first, second])
        self.assertEqual(saved["node_url"], second)
        self.assertEqual(saved["connection_mode"], "node")
        self.assertEqual(saved["subscription_last_refresh_epoch"], now)
        self.assertEqual(reachable.call_count, 2)

    def test_automatic_subscription_refresh_saves_all_before_direct_fallback(self):
        manual = "anytls://manual-password@manual.example:443#Manual"
        old = "anytls://old-password@old.example:443#Old"
        first = "anytls://first-password@first.example:443#First"
        second = "anytls://second-password@second.example:443#Second"
        now = 100.0 + guard.SUBSCRIPTION_REFRESH_SECONDS
        config = json.loads(json.dumps(guard.DEFAULT_CONFIG))
        config["telegram"].update(
            {
                "bot_token": "test-token",
                "chat_id": "123",
                "connection_mode": "node",
                "node_url": old,
                "node_urls": [manual, old],
                "subscription_url": "https://subscription.example/list",
                "subscription_node_urls": [old],
                "subscription_last_refresh_epoch": 100.0,
                "subscription_last_attempt_epoch": 100.0,
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            guard.atomic_write_json(config_path, config)
            with mock.patch.object(
                guard, "CONFIG_FILE", config_path
            ), mock.patch.object(
                guard.telegram_proxy,
                "fetch_subscription_nodes",
                return_value=[first, second],
            ), mock.patch.object(
                guard, "_subscription_node_reachable", return_value=False
            ), mock.patch.object(
                guard.telegram_proxy, "stop_node_proxy"
            ), mock.patch.object(guard, "send_telegram_message") as send:
                result = guard.refresh_telegram_subscription_if_due(now)
                saved = guard.load_config()["telegram"]

        self.assertTrue(result["updated"])
        self.assertFalse(result["selected"])
        self.assertTrue(result["fallback_notification_sent"])
        self.assertEqual(saved["node_urls"], [manual, first, second])
        self.assertEqual(saved["subscription_node_urls"], [first, second])
        self.assertEqual(saved["node_url"], "")
        self.assertEqual(saved["connection_mode"], "direct")
        self.assertEqual(send.call_args.args[0]["connection_mode"], "direct")
        self.assertIn("已自动切换为直连", send.call_args.args[1])

    def test_automatic_subscription_refresh_bounds_individual_failure_logs(self):
        nodes = [
            "anytls://password@node{}.example:443#Node{}".format(index, index)
            for index in range(25)
        ]
        now = 100.0 + guard.SUBSCRIPTION_REFRESH_SECONDS
        config = json.loads(json.dumps(guard.DEFAULT_CONFIG))
        config["telegram"].update(
            {
                "bot_token": "test-token",
                "chat_id": "123",
                "subscription_url": "https://subscription.example/list",
                "subscription_last_refresh_epoch": 100.0,
                "subscription_last_attempt_epoch": 100.0,
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            guard.atomic_write_json(config_path, config)
            with mock.patch.object(
                guard, "CONFIG_FILE", config_path
            ), mock.patch.object(
                guard.telegram_proxy,
                "fetch_subscription_nodes",
                return_value=nodes,
            ), mock.patch.object(
                guard, "_subscription_node_reachable", return_value=False
            ) as reachable, mock.patch.object(
                guard, "send_telegram_message"
            ), self.assertLogs(guard.LOGGER, level="INFO") as logs:
                result = guard.refresh_telegram_subscription_if_due(now)

        self.assertTrue(result["updated"])
        self.assertEqual(reachable.call_count, len(nodes))
        self.assertTrue(all(
            call.kwargs["log_failure"] is (index < 20)
            for index, call in enumerate(reachable.call_args_list)
        ))
        self.assertTrue(any("5 additional nodes" in line for line in logs.output))

    def test_rejects_invalid_telegram_proxy(self):
        config = make_config()
        config["telegram"].update(
            {"connection_mode": "socks5", "proxy_url": "socks5h://127.0.0.1"}
        )
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_rejects_insecure_remote_api_proxy(self):
        config = make_config()
        config["telegram"].update(
            {"connection_mode": "api_proxy", "api_base_url": "http://proxy.example.com"}
        )
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_rejects_api_proxy_query_string(self):
        config = make_config()
        config["telegram"].update(
            {
                "connection_mode": "api_proxy",
                "api_base_url": "https://proxy.example.com/?token=secret",
            }
        )
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_bss_query_uses_selected_endpoint_and_parses_amount(self):
        class FakeRequest:
            def __init__(self):
                self.domain = None
                self.params = {}

            def set_protocol_type(self, value):
                pass

            def set_accept_format(self, value):
                pass

            def set_method(self, value):
                pass

            def set_domain(self, value):
                self.domain = value

            def set_version(self, value):
                pass

            def set_action_name(self, value):
                self.action = value

            def set_connect_timeout(self, value):
                self.connect_timeout = value

            def set_read_timeout(self, value):
                self.read_timeout = value

            def add_query_param(self, key, value):
                self.params[key] = value

        request_holder = {}

        class FakeClient:
            def do_action_with_exception(self, request):
                request_holder["request"] = request
                return json.dumps(
                    {
                        "Success": True,
                        "Data": {
                            "Items": {
                                "Item": [
                                    {"PretaxAmount": "1.20", "Currency": "USD"},
                                    {"PretaxAmount": "2.30", "Currency": "USD"},
                                ]
                            }
                        },
                    }
                ).encode("utf-8")

        billing = {
            "enabled": True,
            "site": "international",
            "endpoint": "business.ap-southeast-1.aliyuncs.com",
            "region": "ap-southeast-1",
            "currency_code": "USD",
            "currency_symbol": "$",
        }
        with mock.patch.object(guard, "SDK_IMPORT_ERROR", None), mock.patch.object(
            guard, "CommonRequest", FakeRequest
        ), mock.patch.object(guard, "make_client", return_value=FakeClient()):
            amount, currency = guard.query_instance_bill(make_user(billing=billing))
        self.assertAlmostEqual(amount, 3.50)
        self.assertEqual(currency, "USD")
        request = request_holder["request"]
        self.assertEqual(request.domain, "business.ap-southeast-1.aliyuncs.com")
        self.assertEqual(request.action, "DescribeInstanceBill")
        self.assertEqual(request.params["InstanceID"], "i-test123")
        self.assertEqual(request.connect_timeout, 5)
        self.assertEqual(request.read_timeout, 15)

    def test_cdt_query_retries_transient_connection_reset(self):
        class FakeRequest:
            def set_protocol_type(self, value):
                pass

            def set_accept_format(self, value):
                pass

            def set_method(self, value):
                pass

            def set_domain(self, value):
                pass

            def set_version(self, value):
                pass

            def set_action_name(self, value):
                pass

            def set_connect_timeout(self, value):
                pass

            def set_read_timeout(self, value):
                pass

        class FakeClient:
            def __init__(self):
                self.calls = 0

            def do_action_with_exception(self, request):
                self.calls += 1
                if self.calls == 1:
                    raise RuntimeError(
                        "SDK.HttpError ('Connection aborted.', "
                        "ConnectionResetError(104, 'Connection reset by peer'))"
                    )
                return json.dumps(
                    {"TrafficDetails": [{"Traffic": 2 ** 30}]}
                ).encode("utf-8")

        client = FakeClient()
        with mock.patch.object(guard, "SDK_IMPORT_ERROR", None), mock.patch.object(
            guard, "CommonRequest", FakeRequest
        ), mock.patch.object(guard, "make_client", return_value=client) as make_client, mock.patch.object(
            guard.time, "sleep"
        ) as sleep:
            traffic = guard.query_cdt_traffic_gb(make_user())

        self.assertEqual(traffic, 1.0)
        self.assertEqual(client.calls, 2)
        self.assertEqual(make_client.call_count, 2)
        sleep.assert_called_once_with(1)

    def test_cdt_query_does_not_retry_business_error(self):
        class FakeRequest:
            def set_protocol_type(self, value):
                pass

            def set_accept_format(self, value):
                pass

            def set_method(self, value):
                pass

            def set_domain(self, value):
                pass

            def set_version(self, value):
                pass

            def set_action_name(self, value):
                pass

            def set_connect_timeout(self, value):
                pass

            def set_read_timeout(self, value):
                pass

        client = mock.Mock()
        client.do_action_with_exception.side_effect = RuntimeError(
            "InvalidAccessKeyId.NotFound"
        )
        with mock.patch.object(guard, "SDK_IMPORT_ERROR", None), mock.patch.object(
            guard, "CommonRequest", FakeRequest
        ), mock.patch.object(guard, "make_client", return_value=client), mock.patch.object(
            guard.time, "sleep"
        ) as sleep:
            with self.assertRaisesRegex(RuntimeError, "InvalidAccessKeyId"):
                guard.query_cdt_traffic_gb(make_user())

        client.do_action_with_exception.assert_called_once()
        sleep.assert_not_called()

    def test_normalizes_bss_item_shapes(self):
        wrapped = {"Data": {"Items": {"Item": [{"PretaxAmount": "1.20"}]}}}
        direct = {"Data": {"Items": [{"PretaxAmount": "2.30"}]}}
        self.assertEqual(len(guard.normalize_bill_items(wrapped)), 1)
        self.assertEqual(len(guard.normalize_bill_items(direct)), 1)

    def test_error_text_redacts_credentials(self):
        text = guard.compact_error(
            RuntimeError("request failed for test-ak with test-sk"),
            secrets=("test-ak", "test-sk"),
        )
        self.assertNotIn("test-ak", text)
        self.assertNotIn("test-sk", text)
        self.assertIn("***", text)

    def test_rejects_duplicate_instance(self):
        config = make_config()
        config["users"].append(dict(config["users"][0]))
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_rejects_interval_below_one_minute(self):
        config = make_config()
        config["interval_seconds"] = 30
        with self.assertRaises(guard.GuardError):
            guard.validate_config(config)

    def test_summary_has_source_specific_error(self):
        result = {
            "name": "HK",
            "instance_id": "i-test123",
            "traffic_gb": None,
            "limit_gb": 180,
            "status_before": "Running",
            "status_after": "Running",
            "action": "none",
            "level": "error",
            "message": "CDT 流量查询失败: InvalidAccessKeyId.NotFound",
            "errors": ["CDT 流量查询失败: InvalidAccessKeyId.NotFound"],
            "paused": False,
        }
        summary, errors, _actions, _warnings = guard.build_summary(
            [result], dt.datetime.now().astimezone(), 0.5
        )
        self.assertEqual(errors, 1)
        self.assertIn("CDT 流量查询失败", summary)
        self.assertIn("流量: 查询失败（阈值 180.00 GB）", summary)

    def test_summary_warns_when_cycle_is_unusually_long(self):
        result = {
            "name": "HK",
            "instance_id": "i-test123",
            "traffic_gb": 10.0,
            "limit_gb": 180.0,
            "status_before": "Running",
            "status_after": "Running",
            "action": "none",
            "action_performed": False,
            "level": "ok",
            "message": "流量安全，实例运行正常",
            "errors": [],
            "paused": False,
            "billing_enabled": False,
        }
        summary, errors, _actions, _warnings = guard.build_summary(
            [result], dt.datetime.now().astimezone(), 4666.5
        )
        self.assertEqual(errors, 0)
        self.assertIn("耗时: 1 小时 17 分 46.5 秒", summary)
        self.assertIn("本轮耗时较长", summary)

    def test_summary_includes_bill_amount_and_bss_error(self):
        base = {
            "name": "HK",
            "instance_id": "i-test123",
            "traffic_gb": 10.0,
            "limit_gb": 180.0,
            "status_before": "Running",
            "status_after": "Running",
            "action": "none",
            "action_performed": False,
            "level": "ok",
            "message": "流量安全，实例运行正常",
            "errors": [],
            "paused": False,
            "billing_enabled": True,
            "bill_amount": 12.34,
            "bill_currency": "CNY",
            "bill_symbol": "¥",
            "bill_error": None,
        }
        summary, errors, _actions, _warnings = guard.build_summary(
            [base], dt.datetime.now().astimezone(), 0.5
        )
        self.assertEqual(errors, 0)
        self.assertIn("账单: ¥12.34 (CNY)", summary)
        failed = dict(base)
        failed["level"] = "error"
        failed["bill_amount"] = None
        failed["bill_error"] = "BSS 账单查询失败: NoPermission"
        failed["errors"] = [failed["bill_error"]]
        summary, errors, _actions, _warnings = guard.build_summary(
            [failed], dt.datetime.now().astimezone(), 0.5
        )
        self.assertEqual(errors, 1)
        self.assertIn("账单: 查询失败", summary)
        self.assertIn("错误: BSS 账单查询失败: NoPermission", summary)


class UpdateTests(unittest.TestCase):
    def test_current_release_returns_without_downloading(self):
        release_info = {
            "available": False,
            "version": manager.APP_VERSION,
            "release_id": "a" * 64,
        }
        output = io.StringIO()
        with mock.patch.object(manager, "download_update_file") as download, mock.patch.object(
            manager, "yes_no"
        ) as confirm, mock.patch("sys.stdout", output):
            result = manager.update_from_github(release_info=release_info)
        self.assertIsNone(result)
        self.assertIn("当前版本: v{}".format(manager.APP_VERSION), output.getvalue())
        self.assertIn("当前版本已经是最新版本了。", output.getvalue())
        download.assert_not_called()
        confirm.assert_not_called()

    def test_update_confirmation_names_target_version(self):
        release_info = {"available": True, "version": "1.3.0", "release_id": "b" * 64}
        with mock.patch.object(manager, "yes_no", return_value=False) as confirm:
            result = manager.update_from_github(release_info=release_info)
        self.assertIsNone(result)
        confirm.assert_called_once_with("下载并安装 GitHub v1.3.0", True)

    def test_startup_check_reports_remote_version(self):
        local_release = "a" * 64
        remote_release = "b" * 64
        manifest = json.dumps(
            {"version": "1.3.0", "release_id": remote_release}
        ).encode("utf-8")
        with mock.patch.object(manager, "LOCAL_RELEASE_ID", local_release), mock.patch.object(
            manager, "download_update_file", return_value=manifest
        ) as download:
            result = manager.check_for_github_update()
        self.assertTrue(result["available"])
        self.assertEqual(result["version"], "1.3.0")
        download.assert_called_once_with(
            manager.UPDATE_BASE_URL + "/version.json",
            timeout=manager.UPDATE_CHECK_TIMEOUT_SECONDS,
            retries=1,
        )

    def test_startup_check_recognizes_current_release(self):
        release_id = "a" * 64
        manifest = json.dumps(
            {"version": manager.APP_VERSION, "release_id": release_id}
        ).encode("utf-8")
        with mock.patch.object(manager, "LOCAL_RELEASE_ID", release_id), mock.patch.object(
            manager, "download_update_file", return_value=manifest
        ):
            result = manager.check_for_github_update()
        self.assertFalse(result["available"])

    def test_source_build_reads_local_version_manifest(self):
        release_id = "c" * 64
        remote = json.dumps(
            {"version": manager.APP_VERSION, "release_id": release_id}
        ).encode("utf-8")
        with tempfile.TemporaryDirectory() as directory:
            manifest = Path(directory) / "version.json"
            manifest.write_text(
                json.dumps(
                    {"version": manager.APP_VERSION, "release_id": release_id}
                ),
                encoding="utf-8",
            )
            with mock.patch.object(manager, "LOCAL_RELEASE_ID", "__AG_RELEASE_ID__"), mock.patch.object(
                manager, "APP_DIR", Path(directory)
            ), mock.patch.object(
                manager, "download_update_file", return_value=remote
            ):
                result = manager.check_for_github_update()
        self.assertFalse(result["available"])

    def test_startup_check_failure_does_not_block_menu(self):
        with mock.patch.object(manager, "LOCAL_RELEASE_ID", "a" * 64), mock.patch.object(
            manager, "download_update_file", side_effect=OSError("offline")
        ):
            self.assertIsNone(manager.check_for_github_update())

    def test_github_update_verifies_checksum_and_runs_update_mode(self):
        installer = b"#!/bin/sh\nexit 0\n"
        checksum = hashlib.sha256(installer).hexdigest().encode("ascii") + b"  install.sh\n"
        release_info = {"available": True, "version": "1.3.0", "release_id": "b" * 64}
        output = io.StringIO()
        with mock.patch.object(
            manager, "download_update_file", side_effect=[installer, checksum]
        ) as download, mock.patch.object(
            manager.backup_manager, "create_program_snapshot", return_value=Path("snapshot.tar.gz")
        ), mock.patch.object(manager.subprocess, "call", return_value=0) as run:
            with mock.patch("sys.stdout", output):
                result = manager.update_from_github(
                    confirm_update=False,
                    release_info=release_info,
                )
        self.assertTrue(result)
        self.assertIn("当前版本: v{}".format(manager.APP_VERSION), output.getvalue())
        self.assertIn("最新版本: v1.3.0", output.getvalue())
        command = run.call_args.args[0]
        self.assertEqual(command[0], "/bin/sh")
        self.assertEqual(command[-1], "--update")
        self.assertIs(run.call_args.kwargs["stdin"], manager.subprocess.DEVNULL)
        release_base = manager.UPDATE_RELEASES_URL + "/download/v1.3.0"
        self.assertEqual(
            [call.args[0] for call in download.call_args_list],
            [release_base + "/install.sh", release_base + "/install.sh.sha256"],
        )

    def test_github_update_rejects_checksum_mismatch(self):
        installer = b"#!/bin/sh\nexit 0\n"
        bad_checksum = ("0" * 64 + "  install.sh\n").encode("ascii")
        with mock.patch.object(
            manager, "download_update_file", side_effect=[installer, bad_checksum]
        ), mock.patch.object(manager.subprocess, "call") as run:
            result = manager.update_from_github(confirm_update=False)
        self.assertFalse(result)
        run.assert_not_called()


class InstallerTemplateTests(unittest.TestCase):
    def test_noninteractive_update_never_opens_tty(self):
        template = (ROOT / "packaging" / "install.template.sh").read_text(
            encoding="utf-8"
        )
        update_branch = template[template.index('if [ "$INSTALL_ACTION" = update ]'):]
        update_branch = update_branch[:update_branch.index("elif { : </dev/tty;")]
        self.assertIn("exec 3</dev/null", update_branch)
        self.assertNotIn("/dev/tty", update_branch)

    def test_update_preserves_telegram_node_configuration(self):
        template = (ROOT / "packaging" / "install.template.sh").read_text(
            encoding="utf-8"
        )
        main = template[template.rfind("\ndetect_os\n"):]
        self.assertLess(main.index("preserve_local_data"), main.index("write_payload"))
        self.assertLess(main.index("write_payload"), main.index("restore_local_data"))
        self.assertIn('cp "$APP_DIR/config.json" "$PRESERVE_DIR/config.json"', template)
        self.assertIn('"$APP_DIR/bin/sing-box"', template)
        self.assertIn("Telegram 代理、节点和网页面板设置保持不变", template)

    def test_installer_embeds_and_supervises_web_panel(self):
        builder = (ROOT / "packaging" / "build_installer.py").read_text(
            encoding="utf-8"
        )
        template = (ROOT / "packaging" / "install.template.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn('"web_panel.py", "web_panel.py"', builder)
        self.assertIn('"web_panel.html", "web_panel.html"', builder)
        self.assertIn("web_panel.py ensure", template)
        self.assertIn('"$APP_DIR/web_panel.py" ensure', template)
        self.assertIn("网页面板设置保持不变", template)

    def test_installer_embeds_telegram_control_worker(self):
        builder = (ROOT / "packaging" / "build_installer.py").read_text(
            encoding="utf-8"
        )
        template = (ROOT / "packaging" / "install.template.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn('"telegram_control.py", "telegram_control.py"', builder)
        self.assertIn('"$APP_DIR/telegram_control.py"', template)

    def test_installer_embeds_backup_watchdog_and_supervision(self):
        builder = (ROOT / "packaging" / "build_installer.py").read_text(
            encoding="utf-8"
        )
        template = (ROOT / "packaging" / "install.template.sh").read_text(
            encoding="utf-8"
        )
        self.assertIn('"backup_manager.py", "backup_manager.py"', builder)
        self.assertIn('"s3_backup.py", "s3_backup.py"', builder)
        self.assertIn('"watchdog.py", "watchdog.py"', builder)
        self.assertIn("$SERVICE_NAME-watchdog.timer", template)
        self.assertIn("# aliyun-guard-watchdog", template)
        self.assertIn("cryptography>=42,<46", template)
        self.assertIn("boto3>=1.34,<2", template)
        self.assertIn('"$APP_DIR/s3_backup.py"', template)
        self.assertIn('if [ "$START_BACKEND" = yes ]; then', template)
        control = (ROOT / "src" / "control.sh").read_text(encoding="utf-8")
        self.assertIn('systemctl disable --now "$SERVICE_NAME-watchdog.timer"', control)
        self.assertIn('systemctl disable --now "$SERVICE_NAME.service"', control)
        self.assertIn('rc-update del "$SERVICE_NAME" default', control)
        self.assertIn("disable_watchdog_cron", control)


class FirstSetupFlowTests(unittest.TestCase):
    def test_reset_web_password_persists_and_restarts_native_service(self):
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config = make_config()
            config["web_panel"].update(
                {
                    "enabled": True,
                    "username": "operator",
                    "password_hash": manager.web_panel.hash_password(
                        "previous-password", iterations=1000
                    ),
                }
            )
            with mock.patch.object(manager, "CONFIG_FILE", config_path), mock.patch.object(
                guard, "CONFIG_FILE", config_path
            ), mock.patch.object(
                manager, "prompt_secret", side_effect=["replacement-password", "replacement-password"]
            ), mock.patch.object(manager, "run_control", return_value=0) as restart:
                guard.atomic_write_json(config_path, config)
                result = manager.reset_web_password()
                persisted = guard.load_config()["web_panel"]
        self.assertTrue(result)
        self.assertTrue(
            manager.web_panel.verify_password(
                "replacement-password", persisted["password_hash"]
            )
        )
        self.assertFalse(
            manager.web_panel.verify_password(
                "previous-password", persisted["password_hash"]
            )
        )
        restart.assert_called_once_with("restart")

    def test_reset_web_password_rejects_failed_persistence_verification(self):
        config = make_config()
        with mock.patch.object(
            manager, "_set_web_password", return_value="replacement-password"
        ) as set_password, mock.patch.object(manager, "save_config"), mock.patch.object(
            manager, "load_config", return_value=config
        ), mock.patch.object(
            manager.web_panel, "verify_password", return_value=False
        ), mock.patch.object(manager, "run_control") as restart:
            config["web_panel"]["password_hash"] = "old-hash"
            with self.assertRaises(guard.GuardError):
                manager.reset_web_password(config)
        set_password.assert_called_once()
        restart.assert_not_called()

    def test_reset_web_password_in_container_defers_restart_to_host(self):
        config = make_config()
        with mock.patch.object(
            manager, "_set_web_password", return_value="replacement-password"
        ) as set_password, mock.patch.object(manager, "save_config"), mock.patch.object(
            manager, "load_config", return_value=config
        ), mock.patch.object(
            manager.web_panel, "verify_password", return_value=True
        ), mock.patch.object(manager, "run_control") as restart, mock.patch.dict(
            manager.os.environ, {"ALIYUN_GUARD_CONTAINER": "1"}, clear=False
        ):
            set_password.side_effect = lambda web: web.update(
                {"password_hash": "new-hash"}
            ) or "replacement-password"
            self.assertTrue(manager.reset_web_password(config))
        restart.assert_not_called()

    def test_terminal_bot_control_defaults_on_and_accepts_multiple_admins(self):
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram["chat_id"] = "123"
        with mock.patch.object(manager, "yes_no", return_value=True), mock.patch.object(
            manager, "prompt", return_value="9001,9002"
        ):
            result = manager.configure_telegram_control(telegram)
        self.assertTrue(result["control_enabled"])
        self.assertEqual(result["control_admin_ids"], [9001, 9002])

    def test_docker_web_setup_uses_fixed_internal_listener(self):
        config = make_config()
        config["web_panel"] = {
            "enabled": True,
            "host": "127.0.0.1",
            "port": 9000,
            "username": "admin",
            "password_hash": "pbkdf2_sha256$1000$00$00",
            "cookie_secure": False,
        }
        output = io.StringIO()
        with mock.patch.dict(
            manager.os.environ,
            {
                "ALIYUN_GUARD_CONTAINER": "1",
                "ALIYUN_GUARD_CONTAINER_WEB_PORT": "8765",
                "ALIYUN_GUARD_HOST_BIND_IP": "0.0.0.0",
                "ALIYUN_GUARD_PUBLIC_IP": "8.8.4.4",
                "ALIYUN_GUARD_PUBLIC_WEB_PORT": "9876",
            },
        ), mock.patch.object(
            manager, "yes_no", side_effect=[True, False]
        ), mock.patch.object(
            manager, "prompt", return_value="admin"
        ), mock.patch.object(
            manager, "prompt_int"
        ) as prompt_int, mock.patch.object(
            manager, "save_config"
        ) as save, mock.patch(
            "sys.stdout", output
        ):
            result = manager.configure_web_panel(
                config, initial=True, restart=False
            )
        self.assertTrue(result)
        self.assertEqual(config["web_panel"]["host"], "0.0.0.0")
        self.assertEqual(config["web_panel"]["port"], 8765)
        self.assertIn("浏览器访问: http://8.8.4.4:9876", output.getvalue())
        prompt_int.assert_not_called()
        save.assert_called_once_with(config)

    def test_new_node_is_tested_and_saved_without_switching(self):
        candidate = dict(guard.DEFAULT_CONFIG["telegram"])
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls&type=ws&path=%2Ftelegram"
        )
        tested = {}

        def test_node(telegram, latency_attempts, result_details):
            tested.update(json.loads(json.dumps(telegram)))
            result_details.update({"latency_ms": 42.4, "latency_attempts": 3})
            return "test_bot"

        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", return_value=4), mock.patch.object(
            manager, "prompt_secret", return_value=node_url
        ), mock.patch.object(
            manager.telegram_proxy, "find_sing_box", return_value="/usr/bin/sing-box"
        ), mock.patch.object(
            manager.guard,
            "test_telegram",
            side_effect=test_node,
        ) as test, mock.patch("sys.stdout", output):
            result, test_ok = manager.configure_telegram_connection(candidate, force_ipv4=False)
        self.assertTrue(test_ok)
        self.assertEqual(tested["connection_mode"], "node")
        self.assertEqual(tested["node_url"], node_url)
        self.assertEqual(result["connection_mode"], "direct")
        self.assertEqual(result["node_url"], "")
        self.assertEqual(result["node_urls"], [node_url])
        test.assert_called_once_with(mock.ANY, latency_attempts=3, result_details=mock.ANY)
        self.assertIn("已保存到节点列表，当前连接方式保持不变", output.getvalue())

    def test_new_node_does_not_replace_existing_active_node(self):
        first = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#First"
        )
        second = "ss://YWVzLTEyOC1nY206cGFzc3dvcmQ@ss.example.com:8388#Second"
        candidate = dict(guard.DEFAULT_CONFIG["telegram"])
        candidate.update(
            {"connection_mode": "node", "node_url": first, "node_urls": [first]}
        )
        with mock.patch.object(manager, "prompt_int", side_effect=[4, 2]), mock.patch.object(
            manager, "prompt_secret", return_value=second
        ), mock.patch.object(
            manager, "test_telegram_connection", return_value=True
        ) as detect:
            result, test_ok = manager.configure_telegram_connection(
                candidate,
                force_ipv4=False,
            )
        self.assertTrue(test_ok)
        self.assertEqual(result["connection_mode"], "node")
        self.assertEqual(result["node_url"], first)
        self.assertEqual(result["node_urls"], [first, second])
        detect.assert_called_once()

    def test_connection_menu_cancel_returns_without_save(self):
        candidate = dict(guard.DEFAULT_CONFIG["telegram"])
        with mock.patch.object(manager, "prompt_int", return_value=7):
            self.assertIsNone(
                manager.configure_telegram_connection(candidate, force_ipv4=False)
            )

    def test_connection_menu_shows_current_node(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Hong%20Kong%2001"
        )
        candidate = dict(guard.DEFAULT_CONFIG["telegram"])
        candidate.update({"connection_mode": "node", "node_url": node_url})
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", return_value=7), mock.patch(
            "sys.stdout", output
        ):
            manager.configure_telegram_connection(candidate, force_ipv4=False)
        self.assertIn(
            "当前方式: 节点链接（VLESS / VMess / Shadowsocks / Trojan / Hysteria2 / TUIC / AnyTLS）",
            output.getvalue(),
        )
        self.assertIn("当前节点: VLESS 节点（Hong Kong 01）", output.getvalue())

    def test_connection_menu_shows_legacy_saved_node_count_while_direct(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Hong%20Kong%2001"
        )
        candidate = dict(guard.DEFAULT_CONFIG["telegram"])
        candidate.update(
            {"connection_mode": "direct", "node_url": node_url, "node_urls": []}
        )
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", return_value=7), mock.patch(
            "sys.stdout", output
        ):
            manager.configure_telegram_connection(candidate, force_ipv4=False)
        self.assertIn("[已保存 1 个]", output.getvalue())
        self.assertIn("8) 单独检测当前选择（不保存）", output.getvalue())
        self.assertIn("9) 测试并保存", output.getvalue())

    def test_saved_node_menu_recovers_and_selects_legacy_node(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Hong%20Kong%2001"
        )
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {"connection_mode": "direct", "node_url": node_url, "node_urls": []}
        )
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", return_value=1), mock.patch(
            "sys.stdout", output
        ):
            selected = manager.configure_telegram_nodes(telegram)
        self.assertEqual(selected, "selected")
        self.assertEqual(telegram["connection_mode"], "node")
        self.assertEqual(telegram["node_url"], node_url)
        self.assertEqual(telegram["node_urls"], [node_url])
        self.assertIn("VLESS 节点（Hong Kong 01）", output.getvalue())
        self.assertIn("（上次使用）", output.getvalue())

    def test_saved_node_menu_adds_a_second_node(self):
        first = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#First"
        )
        second = "ss://YWVzLTEyOC1nY206cGFzc3dvcmQ@ss.example.com:8388#Second"
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {"connection_mode": "direct", "node_url": first, "node_urls": [first]}
        )
        with mock.patch.object(manager, "prompt_int", return_value=2), mock.patch.object(
            manager, "prompt_secret", return_value=second
        ):
            selected = manager.configure_telegram_nodes(telegram)
        self.assertEqual(selected, "added")
        self.assertEqual(telegram["connection_mode"], "node")
        self.assertEqual(telegram["node_url"], second)
        self.assertEqual(telegram["node_urls"], [first, second])

    def test_adding_duplicate_node_does_not_increase_count(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Existing"
        )
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {"connection_mode": "direct", "node_url": node_url, "node_urls": [node_url]}
        )
        with mock.patch.object(manager, "prompt_secret", return_value=node_url):
            selected = manager.add_telegram_node(telegram)
        self.assertEqual(selected, "selected")
        self.assertEqual(telegram["node_urls"], [node_url])
        self.assertEqual(telegram["node_url"], node_url)

    def test_subscription_selects_second_reachable_node(self):
        first = "anytls://first-password@first.example:443#First"
        second = "anytls://second-password@second.example:443#Second"
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update({"connection_mode": "direct", "node_urls": []})
        with mock.patch.object(
            manager, "prompt_secret", return_value="https://subscription.example/list"
        ), mock.patch.object(
            manager.telegram_proxy,
            "fetch_subscription_nodes",
            return_value=[first, second],
        ), mock.patch.object(
            manager, "test_telegram_connection", side_effect=[False, True]
        ) as test_connection, mock.patch.object(
            manager.telegram_proxy, "stop_node_proxy"
        ):
            selected = manager.add_telegram_node(telegram, force_ipv4=False)
        self.assertEqual(selected, "subscription")
        self.assertEqual(telegram["node_urls"], [first, second])
        self.assertEqual(telegram["subscription_node_urls"], [first, second])
        self.assertEqual(
            telegram["subscription_url"], "https://subscription.example/list"
        )
        self.assertEqual(telegram["node_url"], second)
        self.assertEqual(telegram["connection_mode"], "node")
        self.assertEqual(test_connection.call_count, 2)
        self.assertEqual(test_connection.call_args.kwargs["latency_attempts"], 1)

    def test_subscription_probes_nodes_beyond_former_probe_limit(self):
        nodes = [
            "anytls://password@node{}.example:443#Node{}".format(index, index)
            for index in range(33)
        ]
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update({"connection_mode": "direct", "node_urls": []})
        with mock.patch.object(
            manager, "prompt_secret", return_value="https://subscription.example/list"
        ), mock.patch.object(
            manager.telegram_proxy, "fetch_subscription_nodes", return_value=nodes
        ), mock.patch.object(
            manager,
            "test_telegram_connection",
            side_effect=[False] * 32 + [True],
        ) as test_connection, mock.patch.object(
            manager.telegram_proxy, "stop_node_proxy"
        ):
            selected = manager.add_telegram_node(telegram, force_ipv4=False)
        self.assertEqual(selected, "subscription")
        self.assertEqual(telegram["node_urls"], nodes)
        self.assertEqual(telegram["node_url"], nodes[-1])
        self.assertEqual(test_connection.call_count, 33)

    def test_failed_subscription_switches_cli_to_direct_and_notifies(self):
        saved_node = "anytls://saved-password@saved.example:443#Saved"
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {
                "connection_mode": "node",
                "node_url": saved_node,
                "node_urls": [saved_node],
            }
        )
        node = "anytls://unreachable-password@unreachable.example:443#Unreachable"
        with mock.patch.object(
            manager, "prompt_secret", return_value="https://subscription.example/list"
        ), mock.patch.object(
            manager.telegram_proxy,
            "fetch_subscription_nodes",
            return_value=[node],
        ), mock.patch.object(
            manager, "test_telegram_connection", return_value=False
        ), mock.patch.object(
            manager.telegram_proxy, "stop_node_proxy"
        ), mock.patch.object(guard, "send_telegram_message") as send:
            selected = manager.add_telegram_node(telegram, force_ipv4=False)
        self.assertEqual(selected, "fallback_direct")
        self.assertEqual(telegram["connection_mode"], "direct")
        self.assertEqual(telegram["node_url"], saved_node)
        self.assertEqual(telegram["node_urls"], [saved_node, node])
        self.assertEqual(telegram["subscription_node_urls"], [node])
        self.assertEqual(send.call_args.args[0]["connection_mode"], "direct")
        self.assertIn("已自动切换为直连", send.call_args.args[1])

    def test_multi_node_menu_selects_requested_node(self):
        first = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#First"
        )
        second = "ss://YWVzLTEyOC1nY206cGFzc3dvcmQ@ss.example.com:8388#Second"
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {"connection_mode": "node", "node_url": first, "node_urls": [first, second]}
        )
        with mock.patch.object(manager, "prompt_int", return_value=2):
            selected = manager.configure_telegram_nodes(telegram)
        self.assertEqual(selected, "selected")
        self.assertEqual(telegram["node_url"], second)
        self.assertEqual(telegram["node_urls"], [first, second])

    def test_standalone_detection_does_not_save_candidate(self):
        active = dict(guard.DEFAULT_CONFIG["telegram"])
        candidate = dict(active)
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", side_effect=[8, 7]), mock.patch.object(
            manager, "test_telegram_connection", return_value=True
        ) as detect, mock.patch.object(
            manager, "prompt", return_value=""
        ) as wait, mock.patch("sys.stdout", output):
            result = manager.configure_telegram_connection(
                candidate,
                force_ipv4=False,
                active=active,
            )
        self.assertIsNone(result)
        self.assertEqual(active["connection_mode"], "direct")
        detect.assert_called_once_with(candidate, force_ipv4=False)
        wait.assert_called_once_with("按回车返回连接方式菜单")
        self.assertIn("单独检测完成，本次配置未保存", output.getvalue())

    def test_failed_new_node_detection_restores_original_configuration(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Failed"
        )
        active = dict(guard.DEFAULT_CONFIG["telegram"])
        candidate = dict(active)
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", side_effect=[4, 7]), mock.patch.object(
            manager, "prompt_secret", return_value=node_url
        ), mock.patch.object(
            manager, "test_telegram_connection", return_value=False
        ) as detect, mock.patch.object(
            manager.telegram_proxy, "stop_node_proxy"
        ) as stop, mock.patch("sys.stdout", output):
            result = manager.configure_telegram_connection(
                candidate,
                force_ipv4=False,
                active=active,
            )
        self.assertIsNone(result)
        self.assertEqual(candidate["connection_mode"], "direct")
        self.assertEqual(candidate["node_url"], "")
        self.assertEqual(candidate["node_urls"], [])
        detect.assert_called_once()
        stop.assert_called_once_with()
        self.assertIn("新节点检测失败，未保存", output.getvalue())

    def test_deleting_active_node_selects_remaining_node(self):
        first = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#First"
        )
        second = "ss://YWVzLTEyOC1nY206cGFzc3dvcmQ@ss.example.com:8388#Second"
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {"connection_mode": "node", "node_url": first, "node_urls": [first, second]}
        )
        with mock.patch.object(manager, "prompt_int", return_value=1), mock.patch.object(
            manager, "yes_no", return_value=True
        ):
            deleted = manager.delete_telegram_node(telegram, [first, second])
        self.assertTrue(deleted)
        self.assertEqual(telegram["connection_mode"], "node")
        self.assertEqual(telegram["node_url"], second)
        self.assertEqual(telegram["node_urls"], [second])

    def test_standalone_connection_cancel_keeps_config(self):
        config = make_config()
        original = json.loads(json.dumps(config["telegram"]))
        with mock.patch.object(
            manager, "configure_telegram_connection", return_value=None
        ):
            result = manager.configure_telegram_connection_settings(config)
        self.assertIsNone(result)
        self.assertEqual(config["telegram"], original)

    def test_current_node_connection_reports_telegram_api_latency(self):
        telegram = dict(guard.DEFAULT_CONFIG["telegram"])
        telegram.update(
            {
                "connection_mode": "node",
                "node_url": (
                    "vless://11111111-1111-1111-1111-111111111111@example.com:443"
                    "?security=tls"
                ),
            }
        )
        output = io.StringIO()
        with mock.patch.object(
            manager.guard,
            "test_telegram",
            side_effect=lambda selected, latency_attempts, result_details: (
                result_details.update({"latency_ms": 88.6, "latency_attempts": 3})
                or "test_bot"
            ),
        ) as test, mock.patch("sys.stdout", output):
            result = manager.test_current_telegram(
                {"telegram": telegram, "force_ipv4": False}
            )
        self.assertTrue(result)
        test.assert_called_once_with(telegram, latency_attempts=3, result_details=mock.ANY)
        self.assertIn("本次测试方式: 节点链接", output.getvalue())
        self.assertIn("Telegram 往返延迟: 89 ms（3 次平均）", output.getvalue())

    def test_switching_node_to_direct_tests_and_auto_saves(self):
        node_url = (
            "vless://11111111-1111-1111-1111-111111111111@example.com:443"
            "?security=tls#Hong%20Kong%2001"
        )
        active = dict(guard.DEFAULT_CONFIG["telegram"])
        active.update({"connection_mode": "node", "node_url": node_url})
        candidate = dict(active)
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", return_value=1), mock.patch.object(
            manager, "test_telegram_connection", return_value=True
        ) as detect, mock.patch("sys.stdout", output):
            result, test_ok = manager.configure_telegram_connection(
                candidate,
                force_ipv4=False,
                active=active,
            )
        self.assertTrue(test_ok)
        self.assertEqual(result["connection_mode"], "direct")
        self.assertEqual(result["node_url"], node_url)
        self.assertEqual(result["node_urls"], [node_url])
        detect.assert_called_once_with(candidate, force_ipv4=False)
        self.assertIn("直连检测通过，已直接切换并保存", output.getvalue())

    def test_failed_direct_detection_restores_active_node(self):
        node_url = "ss://YWVzLTEyOC1nY206cGFzc3dvcmQ@example.com:8388#saved"
        active = dict(guard.DEFAULT_CONFIG["telegram"])
        active.update({"connection_mode": "node", "node_url": node_url})
        candidate = dict(active)
        output = io.StringIO()
        with mock.patch.object(manager, "prompt_int", side_effect=[1, 7]), mock.patch.object(
            manager, "test_telegram_connection", return_value=False
        ) as detect, mock.patch("sys.stdout", output):
            result = manager.configure_telegram_connection(
                candidate,
                force_ipv4=False,
                active=active,
            )
        self.assertIsNone(result)
        self.assertEqual(active["connection_mode"], "node")
        self.assertEqual(active["node_url"], node_url)
        self.assertEqual(candidate["connection_mode"], "node")
        self.assertEqual(candidate["node_url"], node_url)
        detect.assert_called_once()
        self.assertIn("直连检测失败，未切换", output.getvalue())

    def test_update_notice_is_yellow_in_terminal(self):
        class TtyOutput(io.StringIO):
            def isatty(self):
                return True

        with mock.patch.object(manager.sys, "stdout", TtyOutput()), mock.patch.dict(
            manager.os.environ, {"TERM": "xterm"}, clear=True
        ):
            result = manager.yellow_text("发现新版本")
        self.assertEqual(result, "\033[33m发现新版本\033[0m")

    def test_schedule_menu_saves_selected_daily_times(self):
        config = make_config()
        with mock.patch.object(manager, "choose_user", return_value=0), mock.patch.object(
            manager, "prompt_int", return_value=1
        ), mock.patch.object(
            manager, "prompt_schedule_time", side_effect=["22:30", "06:15"]
        ), mock.patch.object(
            manager, "yes_no", return_value=True
        ), mock.patch.object(manager, "save_config") as save:
            manager.edit_user_schedule(config)
        self.assertEqual(
            config["users"][0]["schedule"],
            {"enabled": True, "start_time": "22:30", "stop_time": "06:15"},
        )
        save.assert_called_once_with(config)

    def test_menu_marks_available_version(self):
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config_path.write_text("{}", encoding="utf-8")
            config = make_config()
            config["force_ipv4"] = False
            output = io.StringIO()
            with mock.patch.object(manager, "CONFIG_FILE", config_path), mock.patch.object(
                manager, "load_config", return_value=config
            ), mock.patch.object(
                manager,
                "check_for_github_update",
                return_value={"available": True, "version": "1.3.0", "release_id": "b" * 64},
            ) as check, mock.patch.object(manager, "prompt_int", return_value=19), mock.patch(
                "sys.stdout", output
            ):
                result = manager.menu()
        self.assertEqual(result, 0)
        self.assertIn(
            "阿里云保活与通知 v{} - 管理面板".format(manager.APP_VERSION),
            output.getvalue(),
        )
        self.assertIn("发现新版本: v1.3.0（请选择 16 更新）", output.getvalue())
        self.assertIn(" 5) Telegram 连接与 Bot 控制", output.getvalue())
        self.assertIn(" 9) 定时开关机设置", output.getvalue())
        self.assertIn("10) 网页控制面板", output.getvalue())
        self.assertIn("16) 更新 GitHub 版本  [有新版本 v1.3.0]", output.getvalue())
        self.assertIn("21) 重置网页登录密码", output.getvalue())
        check.assert_called_once_with()

    def test_menu_dispatches_web_password_reset(self):
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config_path.write_text("{}", encoding="utf-8")
            config = make_config()
            config["force_ipv4"] = False
            with mock.patch.object(manager, "CONFIG_FILE", config_path), mock.patch.object(
                manager, "load_config", return_value=config
            ), mock.patch.object(
                manager, "check_for_github_update", return_value=None
            ), mock.patch.object(
                manager, "prompt_int", side_effect=[21, 19]
            ), mock.patch.object(manager, "prompt", return_value=""), mock.patch.object(
                manager, "reset_web_password", return_value=True
            ) as reset:
                result = manager.menu()
        self.assertEqual(result, 0)
        reset.assert_called_once_with(config)

    def test_reset_web_password_command_dispatches_directly(self):
        with mock.patch.object(
            manager, "reset_web_password", return_value=True
        ) as reset:
            result = manager.main(["reset-web-password"])
        self.assertEqual(result, 0)
        reset.assert_called_once_with()

    def test_menu_test_action_does_not_open_connection_settings(self):
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config_path.write_text("{}", encoding="utf-8")
            config = make_config()
            config["force_ipv4"] = False
            with mock.patch.object(manager, "CONFIG_FILE", config_path), mock.patch.object(
                manager, "load_config", return_value=config
            ), mock.patch.object(
                manager, "check_for_github_update", return_value=None
            ), mock.patch.object(
                manager, "prompt_int", side_effect=[4, 19]
            ), mock.patch.object(
                manager, "prompt", return_value=""
            ), mock.patch.object(
                manager, "test_current_telegram", return_value=True
            ) as test, mock.patch.object(
                manager, "configure_telegram_connection_settings"
            ) as connection:
                result = manager.menu()
        self.assertEqual(result, 0)
        test.assert_called_once_with(config)
        connection.assert_not_called()

    def test_first_manual_open_runs_setup_then_starts_backend(self):
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config = make_config()
            with mock.patch.object(manager, "CONFIG_FILE", config_path), mock.patch.object(
                manager, "initial_setup", return_value=0
            ) as setup, mock.patch.object(manager, "run_control", return_value=0) as control, mock.patch.object(
                manager, "load_config", return_value=config
            ), mock.patch.object(manager, "prompt_int", return_value=19):
                result = manager.menu()
        self.assertEqual(result, 0)
        setup.assert_called_once_with(force=False)
        control.assert_called_once_with("start")

    def test_opening_existing_panel_does_not_force_start_service(self):
        with tempfile.TemporaryDirectory() as directory:
            config_path = Path(directory) / "config.json"
            config_path.write_text("{}", encoding="utf-8")
            config = make_config()
            with mock.patch.object(manager, "CONFIG_FILE", config_path), mock.patch.object(
                manager, "initial_setup"
            ) as setup, mock.patch.object(manager, "run_control") as control, mock.patch.object(
                manager, "load_config", return_value=config
            ), mock.patch.object(manager, "prompt_int", return_value=19):
                result = manager.menu()
        self.assertEqual(result, 0)
        setup.assert_not_called()
        control.assert_not_called()


if __name__ == "__main__":
    unittest.main()
