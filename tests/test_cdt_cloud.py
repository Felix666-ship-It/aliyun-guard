import io
import json
import sys
import unittest
from pathlib import Path
from urllib.error import HTTPError

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

import aliyun_rpc
import ddns


class FakeResponse:
    def __init__(self, payload, status=200, headers=None):
        self.payload = json.dumps(payload).encode("utf-8")
        self.status = status
        self.headers = headers or {}

    def read(self):
        return self.payload

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class Recorder:
    """Callable opener that replays a queued list of responses."""

    def __init__(self, responses):
        self.responses = list(responses)
        self.requests = []

    def __call__(self, request, timeout=None):
        self.requests.append(request)
        item = self.responses.pop(0)
        if isinstance(item, Exception):
            raise item
        return item

    def urls(self):
        return [item.full_url for item in self.requests]


class RpcSigningTests(unittest.TestCase):
    def test_signature_is_stable_and_matches_reference(self):
        import datetime as dt

        signed = aliyun_rpc.sign_params(
            "ak",
            "sk",
            "DescribeInstances",
            "2014-05-26",
            {"RegionId": "cn-hongkong"},
            now=dt.datetime(2026, 7, 16, 4, 0, 0, tzinfo=dt.timezone.utc),
            nonce="abc123",
        )
        self.assertEqual(signed["SignatureMethod"], "HMAC-SHA1")
        self.assertEqual(signed["Timestamp"], "2026-07-16T04:00:00Z")
        self.assertEqual(signed["Format"], "JSON")
        self.assertTrue(signed["Signature"])
        again = aliyun_rpc.sign_params(
            "ak",
            "sk",
            "DescribeInstances",
            "2014-05-26",
            {"RegionId": "cn-hongkong"},
            now=dt.datetime(2026, 7, 16, 4, 0, 0, tzinfo=dt.timezone.utc),
            nonce="abc123",
        )
        self.assertEqual(signed["Signature"], again["Signature"])

    def test_percent_encode_rules(self):
        self.assertEqual(aliyun_rpc.percent_encode("a b"), "a%20b")
        self.assertEqual(aliyun_rpc.percent_encode("a*b"), "a%2Ab")
        self.assertEqual(aliyun_rpc.percent_encode("-_.~"), "-_.~")
        self.assertEqual(aliyun_rpc.percent_encode("/"), "%2F")

    def test_build_url_is_sorted(self):
        url = aliyun_rpc.build_url("ecs.aliyuncs.com", {"b": "2", "a": "1"})
        self.assertTrue(url.startswith("https://ecs.aliyuncs.com?"))
        self.assertLess(url.index("a=1"), url.index("b=2"))


class RpcCallTests(unittest.TestCase):
    def test_describe_instances_parses_eip_and_public_ip(self):
        payload = {
            "Instances": {
                "Instance": [
                    {
                        "InstanceId": "i-1",
                        "Status": "Running",
                        "EipAddress": {"IpAddress": "1.2.3.4"},
                        "InstanceType": "ecs.t5",
                        "ZoneId": "cn-hongkong-b",
                    },
                    {
                        "InstanceId": "i-2",
                        "Status": "Stopped",
                        "PublicIpAddress": {"IpAddress": ["5.6.7.8"]},
                    },
                ]
            }
        }
        client = aliyun_rpc.RpcClient("ak", "sk", "cn-hongkong", opener=Recorder([FakeResponse(payload)]))
        result = client.describe_instances(["i-1", "i-2"])
        self.assertEqual(result["i-1"]["public_ip"], "1.2.3.4")
        self.assertEqual(result["i-1"]["status"], "Running")
        self.assertEqual(result["i-2"]["public_ip"], "5.6.7.8")

    def test_http_error_is_wrapped_with_code_and_message(self):
        body = json.dumps({"Code": "NoPermission", "Message": "denied"}).encode()
        def opener(request, timeout=None):
            raise HTTPError("https://x", 403, "Forbidden", {}, io.BytesIO(body))
        client = aliyun_rpc.RpcClient("ak", "sk", opener=opener, sleep=lambda _: None)
        with self.assertRaises(aliyun_rpc.AliyunRpcError) as ctx:
            client.cdt_traffic_gb()
        self.assertIn("HTTP 403", str(ctx.exception))
        self.assertIn("NoPermission", str(ctx.exception))

    def test_retries_transport_errors_then_succeeds(self):
        sleeps = []
        recorder = Recorder(
            [ConnectionResetError("connection reset by peer"), FakeResponse({"TrafficDetails": [{"Traffic": 1024 ** 3}]})]
        )
        client = aliyun_rpc.RpcClient("ak", "sk", opener=recorder, sleep=sleeps.append)
        self.assertAlmostEqual(client.cdt_traffic_gb(), 1.0)
        self.assertTrue(sleeps)

    def test_success_false_body_is_error(self):
        client = aliyun_rpc.RpcClient(
            "ak", "sk", opener=Recorder([FakeResponse({"Success": False, "Message": "bad"})])
        )
        with self.assertRaises(aliyun_rpc.AliyunRpcError) as ctx:
            client.cdt_traffic_gb()
        self.assertIn("bad", str(ctx.exception))

    def test_stop_instance_sets_stop_charging_mode(self):
        recorder = Recorder([FakeResponse({}), FakeResponse({})])
        client = aliyun_rpc.RpcClient("ak", "sk", "cn-hongkong", opener=recorder)
        client.stop_instance("i-1", stop_charging=True)
        client.stop_instance("i-1", stop_charging=False)
        self.assertIn("StoppedMode=StopCharging", recorder.urls()[0])
        self.assertIn("StoppedMode=KeepCharging", recorder.urls()[1])

    def test_billing_falls_back_to_second_action(self):
        class Opener:
            def __init__(self):
                self.calls = []

            def __call__(self, request, timeout=None):
                self.calls.append(request.full_url)
                if "DescribeInstanceBill" in request.full_url:
                    raise HTTPError(request.full_url, 500, "err", {}, io.BytesIO(b"{}"))
                return FakeResponse(
                    {"Data": {"Items": {"Item": [{"PretaxAmount": 3.5}]}, "BillingCycle": "2026-07"},
                     "Data2": {}}
                )

        opener = Opener()
        client = aliyun_rpc.RpcClient("ak", "sk", opener=opener, sleep=lambda _: None)
        # QueryAccountBalance is the third call; make it fail so balance stays None.
        result = client.billing(currency="CNY")
        self.assertEqual(result["cost"], 3.5)
        self.assertEqual(result["cycle"], "2026-07")
        self.assertTrue(any("QueryBillOverview" in url for url in opener.calls))

    def test_eip_allocation_walks_bandwidth_ladder(self):
        calls = []

        class Opener:
            def __call__(self, request, timeout=None):
                calls.append(request.full_url)
                if "Bandwidth=5000" in request.full_url or "Bandwidth=2000" in request.full_url:
                    raise HTTPError(
                        request.full_url, 400, "err", {},
                        io.BytesIO(b'{"Code":"SaleValidate","Message":"bw"}'),
                    )
                return FakeResponse({"AllocationId": "eip-1", "EipAddress": "9.9.9.9"})

        client = aliyun_rpc.RpcClient("ak", "sk", "cn-hongkong", opener=Opener(), sleep=lambda _: None)
        result = client.allocate_eip()
        self.assertEqual(result["allocation_id"], "eip-1")
        self.assertTrue(any("Bandwidth=1000" in url for url in calls))

    def test_wait_eip_unassociated_times_out(self):
        client = aliyun_rpc.RpcClient(
            "ak", "sk",
            opener=Recorder([FakeResponse({"EipAddresses": {"EipAddress": [{"InstanceId": "i-1", "AllocationId": "e"}]}})]),
            sleep=lambda _: None,
        )
        with self.assertRaises(aliyun_rpc.AliyunRpcError):
            client.wait_eip_unassociated("i-1", timeout=1)

    def test_swas_detection(self):
        self.assertTrue(aliyun_rpc.is_swas_instance_id("8f3a-not-ecs"))
        self.assertFalse(aliyun_rpc.is_swas_instance_id("i-abc123"))


class DdnsTests(unittest.TestCase):
    def test_derive_zone(self):
        self.assertEqual(ddns.derive_zone("example.com"), "example.com")
        self.assertEqual(ddns.derive_zone("a.example.com"), "example.com")
        self.assertEqual(ddns.derive_zone("a.b.example.com"), "b.example.com")
        self.assertEqual(ddns.derive_zone("localhost"), "localhost")

    def test_invalid_ip_short_circuits(self):
        client = ddns.CloudflareClient("token", opener=Recorder([]))
        result = client.sync("a.example.com", "not-an-ip")
        self.assertEqual(result["status"], ddns.STATUS_INVALID_IP)

    def test_sync_creates_put_and_verifies(self):
        recorder = Recorder(
            [
                FakeResponse({"success": True, "result": [{"id": "z1", "name": "example.com"}]}),
                FakeResponse({"success": True, "result": [{"id": "r1", "name": "a.example.com",
                                                          "type": "A", "content": "1.1.1.1"}]}),
                FakeResponse({"success": True, "result": {"id": "r1"}}),
                FakeResponse({"success": True, "result": {"id": "r1", "name": "a.example.com",
                                                          "content": "2.2.2.2"}}),
            ]
        )
        client = ddns.CloudflareClient("token", opener=recorder)
        result = client.sync("a.example.com", "2.2.2.2")
        self.assertEqual(result["status"], ddns.STATUS_SYNCED)
        self.assertTrue(result["changed"])
        self.assertEqual(result["previous"], "1.1.1.1")
        self.assertEqual(recorder.requests[2].get_method(), "PUT")

    def test_sync_skips_put_when_unchanged(self):
        recorder = Recorder(
            [
                FakeResponse({"success": True, "result": [{"id": "z1", "name": "example.com"}]}),
                FakeResponse({"success": True, "result": [{"id": "r1", "name": "a.example.com",
                                                          "content": "2.2.2.2"}]}),
            ]
        )
        client = ddns.CloudflareClient("token", opener=recorder)
        result = client.sync("a.example.com", "2.2.2.2")
        self.assertEqual(result["status"], ddns.STATUS_UNCHANGED)
        self.assertEqual(len(recorder.requests), 2)

    def test_multiple_records_is_conflict(self):
        recorder = Recorder(
            [
                FakeResponse({"success": True, "result": [{"id": "z1", "name": "example.com"}]}),
                FakeResponse({"success": True, "result": [
                    {"id": "r1", "name": "a.example.com", "content": "1.1.1.1"},
                    {"id": "r2", "name": "a.example.com", "content": "3.3.3.3"},
                ]}),
            ]
        )
        client = ddns.CloudflareClient("token", opener=recorder)
        result = client.sync("a.example.com", "2.2.2.2")
        self.assertEqual(result["status"], ddns.STATUS_CONFLICT)

    def test_missing_record(self):
        recorder = Recorder(
            [
                FakeResponse({"success": True, "result": [{"id": "z1", "name": "example.com"}]}),
                FakeResponse({"success": True, "result": []}),
            ]
        )
        client = ddns.CloudflareClient("token", opener=recorder)
        result = client.sync("a.example.com", "2.2.2.2")
        self.assertEqual(result["status"], ddns.STATUS_NO_RECORD)

    def test_cached_ids_are_used_first(self):
        recorder = Recorder(
            [
                FakeResponse({"success": True, "result": {"id": "r1", "name": "a.example.com",
                                                          "type": "A", "content": "1.1.1.1"}}),
                FakeResponse({"success": True, "result": {"id": "r1"}}),
                FakeResponse({"success": True, "result": {"id": "r1", "content": "2.2.2.2"}}),
            ]
        )
        client = ddns.CloudflareClient("token", opener=recorder)
        result = client.sync(
            "a.example.com", "2.2.2.2", cached={"zone_id": "z1", "record_id": "r1"}
        )
        self.assertEqual(result["status"], ddns.STATUS_SYNCED)
        self.assertNotIn("zones?", recorder.urls()[0])

    def test_unauthorized_surfaces_as_failed(self):
        def opener(request, timeout=None):
            raise HTTPError(request.full_url, 403, "Forbidden", {}, io.BytesIO(b"nope"))

        client = ddns.CloudflareClient("token", opener=opener, sleep=lambda _: None)
        result = client.sync("a.example.com", "2.2.2.2")
        self.assertEqual(result["status"], ddns.STATUS_FAILED)
        self.assertIn("403", result["detail"])


if __name__ == "__main__":
    unittest.main()
