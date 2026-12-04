import json
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))
sys.path.insert(0, str(ROOT / "tests"))

import aliyun_guard as guard
import cdt_actions
import cdt_engine
import web_panel

from test_cdt_panel import ConfigSandbox, base_config, make_account, make_domain


class FakeServer:
    def __init__(self, guard_module):
        self.guard = guard_module
        self.job = {"running": False}
        self.job_lock = mock.MagicMock()
        self.mutation_lock = mock.MagicMock()
        self.sessions = {}


class HandlerHarness(web_panel.PanelHandler):
    """PanelHandler with the HTTP plumbing stubbed out."""

    def __init__(self, parts, body=None):
        self.parts = parts
        self.body = body or {}
        self.responses = []
        self.server = FakeServer(guard)

    def _route_parts(self):
        return self.parts

    def _read_json(self):
        return dict(self.body)

    def _json(self, value, status=200, extra=None):
        self.responses.append((status, value))

    def _authenticated(self, require_csrf=False):
        return "session", {"csrf": "x"}

    @property
    def response(self):
        return self.responses[-1] if self.responses else None


class CdtRouteTests(unittest.TestCase):
    def test_get_cdt_payload(self):
        with ConfigSandbox(base_config()):
            handler = HandlerHarness(["api", "cdt"])
            handler.do_GET()
            status, payload = handler.response
            self.assertEqual(status, 200)
            self.assertTrue(payload["ok"])
            self.assertIn("settings", payload["cdt"])

    def test_get_report_preview(self):
        with ConfigSandbox(base_config(accounts=[make_account("a")])):
            handler = HandlerHarness(["api", "cdt", "report", "preview"])
            handler.do_GET()
            status, payload = handler.response
            self.assertEqual(status, 200)
            self.assertEqual(len(payload["chunks"]), 1)

    def test_post_settings(self):
        with ConfigSandbox(base_config()):
            handler = HandlerHarness(
                ["api", "cdt", "settings"],
                {"enabled": True, "switch_mode": "dynamic", "protection_threshold_pct": 90},
            )
            handler.do_POST()
            status, payload = handler.response
            self.assertEqual(status, 200)
            self.assertEqual(payload["cdt"]["settings"]["switch_mode"], "dynamic")

    def test_post_invalid_settings_returns_400(self):
        with ConfigSandbox(base_config()):
            handler = HandlerHarness(["api", "cdt", "settings"], {"switch_mode": "bogus"})
            handler.do_POST()
            status, payload = handler.response
            self.assertEqual(status, 400)
            self.assertFalse(payload["ok"])

    def test_account_crud_routes(self):
        with ConfigSandbox(base_config(accounts=[])):
            create = HandlerHarness(
                ["api", "cdt", "accounts"],
                {
                    "name": "HK",
                    "region": "cn-hongkong",
                    "instance_id": "i-hk",
                    "access_key_id": "ak",
                    "access_key_secret": "sk",
                    "quota_gb": 200,
                    "daily_on_time": "08:00",
                    "daily_off_time": "23:00",
                },
            )
            create.do_POST()
            self.assertEqual(create.response[0], 200)

            index_update = HandlerHarness(
                ["api", "cdt", "accounts", "0", "save"],
                {"name": "HK2", "quota_gb": 150},
            )
            index_update.do_POST()
            self.assertEqual(index_update.response[0], 200)
            self.assertEqual(
                index_update.response[1]["result"]["account"]["name"], "HK2"
            )

            probe = HandlerHarness(["api", "cdt", "accounts", "0", "probe"], {})
            with mock.patch.object(
                cdt_actions, "probe_account", return_value={"instance": {"status": "Running"}}
            ):
                probe.do_POST()
            self.assertEqual(probe.response[0], 200)

            delete = HandlerHarness(["api", "cdt", "accounts", "0", "delete"], {})
            delete.do_POST()
            self.assertEqual(delete.response[0], 200)

    def test_group_and_domain_routes(self):
        with ConfigSandbox(base_config(groups=[], domains=[])):
            group = HandlerHarness(["api", "cdt", "groups"], {"name": "g1", "switch_mode": "time"})
            group.do_POST()
            self.assertEqual(group.response[0], 200)

            pause = HandlerHarness(["api", "cdt", "groups", "0", "pause"], {"paused": True})
            pause.do_POST()
            self.assertEqual(pause.response[0], 200)
            self.assertTrue(pause.response[1]["result"]["paused"])

            domain = HandlerHarness(
                ["api", "cdt", "domains"],
                {"name": "a.example.com", "group": "g1", "record_type": "A"},
            )
            domain.do_POST()
            self.assertEqual(domain.response[0], 200)

            assign = HandlerHarness(
                ["api", "cdt", "domains", "0", "assign"], {"account_id": ""}
            )
            assign.do_POST()
            self.assertEqual(assign.response[0], 200)

            delete_domain = HandlerHarness(["api", "cdt", "domains", "0", "delete"], {})
            delete_domain.do_POST()
            self.assertEqual(delete_domain.response[0], 200)

            delete_group = HandlerHarness(["api", "cdt", "groups", "0", "delete"], {})
            delete_group.do_POST()
            self.assertEqual(delete_group.response[0], 200)

    def test_eip_route_propagates_failure(self):
        with ConfigSandbox(base_config(accounts=[make_account("a")])):
            handler = HandlerHarness(
                ["api", "cdt", "accounts", "0", "eip"], {"account_id": "a"}
            )
            with mock.patch.object(
                cdt_actions, "replace_eip", side_effect=cdt_actions.CdtActionError("boom", 502)
            ):
                handler.do_POST()
            self.assertEqual(handler.response[0], 502)
            self.assertIn("boom", handler.response[1]["error"])

    def test_unknown_cdt_route_falls_through_to_404(self):
        with ConfigSandbox(base_config()):
            handler = HandlerHarness(["api", "cdt", "nope"], {})
            handler.do_POST()
            self.assertEqual(handler.response[0], 404)

    def test_non_cdt_post_untouched(self):
        handler = HandlerHarness(["api", "unknown"], {})
        self.assertFalse(HandlerHarness._handle_cdt_post(handler, handler.parts))


class HtmlSanityTests(unittest.TestCase):
    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")

    def test_cdt_tab_and_ids_present(self):
        for needle in (
            'id="cdtTab"',
            'data-tab="cdt"',
            'id="cdtSettingsForm"',
            'id="cdtAccounts"',
            'id="cdtGroups"',
            'id="cdtDomains"',
            'id="cdtAccountDialog"',
            'id="cdtGroupDialog"',
            'id="cdtDomainDialog"',
        ):
            self.assertIn(needle, self.html)

    def test_every_referenced_id_exists(self):
        import re

        referenced = set(re.findall(r'\$\("([A-Za-z0-9_]+)"\)', self.html))
        declared = set(re.findall(r'id="([A-Za-z0-9_]+)"', self.html))
        missing = sorted(item for item in referenced - declared)
        self.assertEqual(missing, [], "missing ids: {}".format(missing))

    def test_balanced_script_and_dialog_tags(self):
        self.assertEqual(self.html.count("<script>"), self.html.count("</script>"))
        self.assertEqual(self.html.count("<dialog"), self.html.count("</dialog>"))
        self.assertEqual(self.html.count('<form id="cdtAccountForm">'), 1)


class JsonSafetyTests(unittest.TestCase):
    def test_datetime_in_payload_is_serializable(self):
        """The scheduling reply carries datetimes; json.dumps used to raise
        and the web layer answered 500."""
        import datetime as _dt

        now = _dt.datetime(2026, 7, 16, 12, 0, tzinfo=_dt.timezone.utc)
        payload = {
            "plan": {
                "interval_anchor_by_group": {"__legacy__": now},
                "actions": [{"kind": "dns", "detail": "x"}],
            },
            "nested": [now, {"at": now}],
        }
        encoded = web_panel._json_safe(payload)
        text = json.dumps(encoded, ensure_ascii=False)
        self.assertIn("2026-07-16T12:00:00+00:00", text)
        self.assertEqual(encoded["nested"][0], "2026-07-16T12:00:00+00:00")

    def test_scalars_pass_through(self):
        self.assertEqual(web_panel._json_safe({"a": None, "b": 1, "c": 1.5, "d": True}),
                         {"a": None, "b": 1, "c": 1.5, "d": True})

    def test_run_endpoint_returns_datetime_plan(self):
        with ConfigSandbox(base_config(
            accounts=[make_account("a", used=199.0), make_account("b", used=10.0, ip="2.2.2.2")],
            domains=[make_domain()],
        )) as box:
            config = box.load()
            config["cdt"]["enabled"] = True
            config["cdt"]["switch_mode"] = "time"
            config["cdt"]["time_switch_mode"] = "interval"
            config["cdt"]["custom_interval_minutes"] = 60
            box.config_file.write_text(json.dumps(config), encoding="utf-8")

            class Fake:
                def __init__(self, row):
                    self.row = row

                def cdt_traffic_gb(self):
                    return self.row.get("traffic_gb") or 0

                def describe_instances(self, ids, region=None):
                    return {ids[0]: {"status": "Running",
                                     "public_ip": self.row.get("public_ip") or ""}}

                def billing(self, currency="USD"):
                    return {"cost": 0}

            handler = HandlerHarness(["api", "cdt", "run"], {"dry_run": True})
            with mock.patch("cdt_panel.client_for", lambda row, **kw: Fake(row)):
                handler.do_POST()
            status, payload = handler.response
            self.assertEqual(status, 200, payload)
            self.assertTrue(payload["ok"])


if __name__ == "__main__":
    unittest.main()
