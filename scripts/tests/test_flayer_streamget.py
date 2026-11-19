import importlib.util
import asyncio
import contextlib
import io
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, patch

SCRIPT = Path(__file__).resolve().parents[1] / "flayer-streamget.py"
spec = importlib.util.spec_from_file_location("flayer_streamget_prototype", SCRIPT)
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)

try:
    import streamget  # noqa: F401  optional third-party module, see requirements-streamget.txt
    HAS_STREAMGET = True
except ImportError:
    HAS_STREAMGET = False
NEEDS_STREAMGET = unittest.skipUnless(
    HAS_STREAMGET, "the optional third-party module 'streamget' cannot be imported on this machine")


class PrivacyTests(unittest.TestCase):
    @NEEDS_STREAMGET
    def test_real_upstream_kwai_wrapping_preserves_only_safe_http_failure_categories(self):
        import httpx
        original_client = httpx.AsyncClient
        scenarios = [(403, {}, "liveLoginRequired"), (500, {}, "network"),
                     (302, {"Location":"http://127.0.0.1/private"}, "permissionDenied")]
        for status, headers, expected in scenarios:
            with self.subTest(status=status):
                def mocked_client(*args, **kwargs):
                    kwargs["transport"] = httpx.MockTransport(lambda request: httpx.Response(status, headers=headers))
                    kwargs["trust_env"] = False
                    return original_client(*args, **kwargs)
                with tempfile.TemporaryDirectory() as directory:
                    path = self.request_file(directory, platform="kuaishou", url="https://live.kuaishou.com/u/example?token=PRIVATE_INPUT")
                    captured = io.StringIO()
                    with patch.object(httpx, "AsyncClient", side_effect=mocked_client), \
                         patch.object(sys, "argv", [str(SCRIPT), "--request-file", str(path)]), \
                         contextlib.redirect_stdout(captured):
                        status_code = helper.main()
                    self.assertEqual(status_code, 1)
                    self.assertEqual(json.loads(captured.getvalue())["error"]["category"], expected)
                    self.assertNotIn("PRIVATE_INPUT", captured.getvalue())
                    self.assertNotIn("Failed to fetch", captured.getvalue())

    def test_exception_chain_recovery_is_cycle_safe_bounded_and_does_not_parse_text(self):
        first, second = Exception("private text"), Exception("liveLoginRequired: token=SECRET")
        first.__cause__, second.__context__ = second, first
        self.assertIsNone(helper.failure_category(first))
        wrapped = Exception("request URL is private")
        wrapped.__context__ = helper.Failure("network")
        self.assertEqual(helper.failure_category(wrapped), "network")
        for _ in range(10):
            next_error = Exception("opaque"); next_error.__cause__ = wrapped; wrapped = next_error
        self.assertIsNone(helper.failure_category(wrapped, maximum_depth=8))
    @NEEDS_STREAMGET
    def test_real_upstream_yy_avp_schema_establishes_live_state_after_url_selection(self):
        from streamget import YYLiveStream
        # Captures the actual upstream fetch_web_stream_data() return schema,
        # before its separate fetch_stream_url() establishes is_live.
        raw = {"anchor_name":"Example", "title":"Public live", "live_url":"https://www.yy.com/123",
               "avp_info_res":{"stream_line_addr":{"line1":{"cdn_info":{"url":"https://cdn.example.com/live.flv?sign=PRIVATE_URL"}}}}}
        self.assertNotIn("is_live", raw)
        request = {"platform":"yy", "url":"https://www.yy.com/123", "quality":"OD"}
        with patch.object(YYLiveStream, "fetch_web_stream_data", new=AsyncMock(return_value=raw)):
            output = asyncio.run(helper.resolve(request))
        self.assertTrue(output["is_live"])
        self.assertEqual(output["formats"][0]["url"], "https://cdn.example.com/live.flv?sign=PRIVATE_URL")
        self.assertEqual(output["title"], "Public live")

    @NEEDS_STREAMGET
    def test_real_upstream_yy_without_avp_streams_is_offline_after_url_selection(self):
        from streamget import YYLiveStream
        raw = {"anchor_name":"Example", "title":"Offline", "live_url":"https://www.yy.com/123"}
        request = {"platform":"yy", "url":"https://www.yy.com/123", "quality":"OD"}
        with patch.object(YYLiveStream, "fetch_web_stream_data", new=AsyncMock(return_value=raw)):
            output = asyncio.run(helper.resolve(request))
        self.assertFalse(output["is_live"])
        self.assertEqual(output["formats"], [])
    @NEEDS_STREAMGET
    def test_real_upstream_weibo_shared_cookie_is_disabled_before_fetch(self):
        from streamget import WeiboLiveStream
        client = WeiboLiveStream(cookies="")
        helper.owned_headers(client, "")
        self.assertFalse(any(key.lower() in ("cookie", "authorization") for key in client.pc_headers))
        helper.owned_headers(client, "SUB=OWNED_SESSION")
        self.assertEqual(client.pc_headers["Cookie"], "SUB=OWNED_SESSION")
    def request_file(self, directory, **overrides):
        value = {"platform":"weibo", "url":"https://weibo.com/l/wblive/p/show/123", "quality":"OD"}
        value.update(overrides)
        path = Path(directory) / "request.json"
        path.write_text(json.dumps(value))
        path.chmod(0o600)
        return path

    def test_shared_cookie_is_never_used(self):
        class Client:
            def __init__(self):
                self.pc_headers = {"cookie":"SUB=UPSTREAM_SHARED", "User-Agent":"test"}
        client = Client()
        helper.owned_headers(client, "")
        self.assertNotIn("cookie", client.pc_headers)
        helper.owned_headers(client, "SUB=OWNED_SESSION")
        self.assertEqual(client.pc_headers["Cookie"], "SUB=OWNED_SESSION")
        self.assertNotIn("UPSTREAM_SHARED", repr(client.pc_headers))

    def test_missing_owned_weibo_cookie_is_classified_without_library_or_network(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.request_file(directory)
            completed = subprocess.run([sys.executable, str(SCRIPT), "--request-file", str(path)], capture_output=True, timeout=3)
            self.assertEqual(completed.returncode, 1)
            self.assertEqual(json.loads(completed.stdout)["error"]["category"], "liveLoginRequired")
            self.assertEqual(completed.stderr, b"")

    def test_output_whitelist_drops_cookies_tokens_and_unknown_fields(self):
        request = {"platform":"yy", "url":"https://www.yy.com/123", "quality":"OD"}
        output = helper.normalize({"is_live":True, "flv_url":"https://cdn.example.com/live.flv?sign=URL_SECRET",
                                   "new_cookies":"COOKIE_SECRET", "new_token":"TOKEN_SECRET", "extra":{"other":"OTHER_SECRET"}}, request)
        encoded = json.dumps(output)
        for secret in ("COOKIE_SECRET", "TOKEN_SECRET", "OTHER_SECRET", "new_cookies", "new_token"):
            self.assertNotIn(secret, encoded)
        self.assertEqual(output["formats"][0]["url"], "https://cdn.example.com/live.flv?sign=URL_SECRET")
        self.assertNotIn("Cookie", output["formats"][0]["http_headers"])

    def test_request_file_must_be_private_and_not_a_symlink(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.request_file(directory, platform="yy", url="https://www.yy.com/123")
            path.chmod(0o644)
            with self.assertRaises(helper.Failure): helper.read_request(path)
            path.chmod(0o600)
            alias = path.with_name("alias.json"); alias.symlink_to(path)
            with self.assertRaises(OSError): helper.read_request(alias)

    def test_unsafe_urls_and_dns_private_answers_rejected(self):
        for value in ("http://127.0.0.1/a", "http://169.254.169.254/a", "http://0x7f000001/a", "https://user:pass@example.com/a", "https://example.com/a%0d%0aCookie:x"):
            with self.assertRaises(helper.Failure): helper.safe_url(value)
        with patch.object(helper.socket, "getaddrinfo", return_value=[(2,1,6,"",("127.0.0.1",443))]):
            with self.assertRaises(helper.Failure): helper.safe_url("https://example.com/a", resolve=True)

    def test_transport_uses_required_system_tls_verification(self):
        import inspect
        safe_request = helper.network_for("yy")
        context = inspect.getclosurevars(safe_request).nonlocals["context"]
        self.assertEqual(context.verify_mode, ssl.CERT_REQUIRED)
        self.assertTrue(context.check_hostname)

    def test_drm_and_missing_video_url_fail_closed(self):
        request = {"platform":"yy", "url":"https://www.yy.com/123", "quality":"OD"}
        for result in ({"is_live":True,"has_drm":True},{"is_live":True,"flv_url":"http://127.0.0.1/a"}):
            with self.assertRaises(helper.Failure): helper.normalize(result,request)

    def test_bad_input_does_not_publish_exception_or_url(self):
        with tempfile.TemporaryDirectory() as directory:
            path = self.request_file(directory, platform="yy", url="http://127.0.0.1/a?token=PRIVATE_SECRET",cookie="PRIVATE_COOKIE")
            completed = subprocess.run([sys.executable, str(SCRIPT), "--request-file", str(path)], capture_output=True, timeout=3)
            self.assertNotIn(b"PRIVATE", completed.stdout + completed.stderr)
            self.assertNotIn(b"Traceback", completed.stdout + completed.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
