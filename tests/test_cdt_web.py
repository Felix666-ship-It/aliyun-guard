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


class FrontendContractTests(unittest.TestCase):
    """Pin the wire format the CDT page depends on.

    GET /api/cdt answers {ok, cdt}; the renderer used to receive that envelope
    and crash on `data.state.evicted_ids` because state lives one level down.
    """

    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")

    def test_render_unwraps_cdt_envelope(self):
        self.assertIn('payload.cdt ? payload.cdt :', self.html)
        self.assertIn("const state = data.state || {}", self.html)
        self.assertIn("const settings = data.settings || {}", self.html)

    def test_render_does_not_read_state_off_envelope(self):
        # `data.state.` is only safe after unwrapping; the unwrapped binding is
        # `state`, so the raw access must be gone.
        self.assertNotIn("data.state.evicted_ids", self.html)
        self.assertNotIn("data.state.last_planned_at", self.html)
        self.assertNotIn("data.state.refresh_errors", self.html)

    def test_get_cdt_returns_envelope(self):
        with ConfigSandbox(base_config()):
            handler = HandlerHarness(["api", "cdt"])
            handler.do_GET()
            status, payload = handler.response
            self.assertEqual(status, 200)
            self.assertIn("cdt", payload)
            self.assertIn("state", payload["cdt"])
            self.assertIn("evicted_ids", payload["cdt"]["state"])

    def test_settings_post_returns_same_envelope(self):
        with ConfigSandbox(base_config()):
            handler = HandlerHarness(
                ["api", "cdt", "settings"], {"enabled": True, "switch_mode": "dynamic"}
            )
            handler.do_POST()
            status, payload = handler.response
            self.assertEqual(status, 200)
            self.assertIn("cdt", payload)
            self.assertIn("settings", payload["cdt"])


class RenderContractExecutionTests(unittest.TestCase):
    """Run the real CDT renderer against the real API envelope.

    String assertions cannot catch a shape mismatch; this executes the page's
    own JavaScript in Node so `data.state.evicted_ids` style breakage fails
    here. Skipped when node is unavailable.
    """

    def test_renderer_accepts_api_envelope(self):
        import shutil
        import subprocess

        node = shutil.which("node")
        if not node:
            self.skipTest("node not installed")
        script = ROOT / "tests" / "js" / "cdt_render_contract.js"
        result = subprocess.run(
            [node, str(script)],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("RENDER OK", result.stdout)
        # evicted_ids must reach the counter, not be swallowed by the envelope.
        self.assertIn("pool/evict: 0 / 1", result.stdout)
        self.assertIn("quota    : 250", result.stdout)


class AppearanceTests(unittest.TestCase):
    """The panel exposes style × theme × accent as独立 axes."""

    def setUp(self):
        self.html = (ROOT / "src" / "web_panel.html").read_text(encoding="utf-8")

    def test_all_style_and_accent_blocks_present(self):
        css = self.html[self.html.index("<style>"):self.html.index("</style>")]
        for needed in (
            'html[data-style="glass"][data-theme="dark"]',
            'html[data-style="glass"][data-theme="light"]',
        ):
            self.assertIn(needed, css)
        for accent in ("teal", "emerald", "deepblue", "warmsun", "nebula", "crimson"):
            self.assertIn('html[data-accent="{}"]'.format(accent), css)
        self.assertIn("--brand: var(--accent)", css)

    def test_palette_ui_present(self):
        for needle in (
            'id="paletteToggle"',
            'id="palettePanel"',
            'id="styleOptions"',
            'id="themeOptions"',
            'id="accentOptions"',
        ):
            self.assertIn(needle, self.html)

    def test_persistence_keys(self):
        for key in ("ag-style", "ag-theme", "ag-accent"):
            self.assertIn('localStorage.setItem("{}"'.format(key), self.html)

    def test_theme_toggle_no_longer_writes_theme_directly(self):
        # applyTheme must route through applyAppearance so all three axes stay
        # in sync when the toggle flips light/dark. The anti-flash inline
        # script legitimately sets dataset.theme before the app boots, so only
        # the main application script is inspected here.
        self.assertIn("function applyTheme(theme) { applyAppearance({ theme }); }", self.html)
        main_script = self.html[self.html.rindex("<script>")::]
        self.assertNotIn("document.documentElement.dataset.theme = theme;", main_script)

    def test_hardcoded_colors_moved_to_variables(self):
        # The log view and sparkline gradient follow the active accent.
        self.assertIn("var(--log-bg, #0b1220)", self.html)
        self.assertIn("stop-color: var(--chart)", self.html)

    def test_topbar_brand_hidden_on_desktop(self):
        self.assertIn(".topbar .brand { display: none; }", self.html)

    def test_js_appearance_contract_runs(self):
        import shutil
        import subprocess

        node = shutil.which("node")
        if not node:
            self.skipTest("node not installed")
        script = ROOT / "tests" / "js" / "appearance_contract.js"
        result = subprocess.run(
            [node, str(script)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=120
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        if "SKIP:" in result.stdout:
            self.skipTest("jsdom not installed")
        self.assertIn("ALL PASS", result.stdout)


class ReplicaUiTests(unittest.TestCase):
    """The CDTPanel replica UI ships as its own page + assets."""

    def setUp(self):
        self.root = ROOT / "src"
        self.html = (self.root / "web_panel_cdt.html").read_text(encoding="utf-8")
        self.css = (self.root / "web_panel_cdt.css").read_text(encoding="utf-8")
        self.js = (self.root / "web_panel_cdt.js").read_text(encoding="utf-8")

    def test_five_tabs_and_subtabs(self):
        for tab in ("dash", "accounts", "groups", "domains", "config"):
            self.assertIn('["' + tab + '"', self.js)
        for sub in ("settings", "account", "other", "notify", "logs"):
            self.assertIn('["' + sub + '"', self.js)

    def test_assets_served(self):
        html = (ROOT / "src" / "web_panel.py").read_text(encoding="utf-8")
        self.assertIn('parts == ["cdt-panel"]', html)
        self.assertIn("web_panel_cdt.css", html)
        self.assertIn("web_panel_cdt.js", html)

    def test_css_has_theme_and_accent_axes(self):
        self.assertIn('html[data-theme="dark"]', self.css)
        self.assertIn('html[data-theme="light"]', self.css)
        for accent in ("teal", "emerald", "deepblue", "warmsun", "nebula", "crimson"):
            self.assertIn('html[data-accent="{}"]'.format(accent), self.css)

    def test_hidden_attribute_wins_over_flex(self):
        # .modal-overlay uses display:flex, which would otherwise defeat the
        # hidden attribute and cover the whole page.
        self.assertIn("[hidden] { display: none !important; }", self.css)

    def test_js_syntax(self):
        import shutil
        import subprocess

        node = shutil.which("node")
        if not node:
            self.skipTest("node not installed")
        script = ROOT / "tests" / "js" / "replica_syntax_check.js"
        result = subprocess.run(
            [node, str(script)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("SYNTAX OK", result.stdout)

    def test_form_builders_are_complete(self):
        """The account form must include its save button and all checkboxes."""
        import shutil
        import subprocess

        node = shutil.which("node")
        if not node:
            self.skipTest("node not installed")
        script = ROOT / "tests" / "js" / "replica_form_check.js"
        result = subprocess.run(
            [node, str(script)], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=60
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FORMS OK", result.stdout)


if __name__ == "__main__":
    unittest.main()
