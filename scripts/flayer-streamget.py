#!/usr/bin/env python3
"""Private one-request adapter, not the upstream StreamGet command-line client.

Protocol: --request-file /absolute/mode600.json; stdin is unused. Only the
whitelisted result is written to stdout. Native parent must not persist stdout.
"""
import argparse
import asyncio
import contextlib
import importlib
import ipaddress
import json
import os
from pathlib import Path
import socket
import ssl
import stat
import sys
from urllib.parse import unquote, urljoin, urlsplit

PLATFORMS = {
    "kuaishou": ("KwaiLiveStream", "kuaishou", ("kuaishou.com",)),
    "acfun": ("AcfunLiveStream", "acfun", ("acfun.cn", "acfun.com")),
    "yy": ("YYLiveStream", "yy", ("yy.com",)),
    "weibo": ("WeiboLiveStream", "weibo", ("weibo.com", "weibo.cn")),
}
QUALITY = {"OD", "UHD", "HD", "SD", "LD"}
MAXIMUM_INPUT = 32 * 1024
MAXIMUM_BODY = 4 * 1024 * 1024


class Failure(Exception):
    def __init__(self, category):
        self.category = category


def failure_category(error, maximum_depth=8):
    """Recover only our typed category through upstream exception wrapping.

    Do not inspect exception text: upstream may embed the request URL/cookie.
    Both cause and context are bounded, deduplicated and cycle-safe.
    """
    categories = {"liveUnsupportedSite", "permissionDenied", "network", "liveLoginRequired", "liveRegionBlocked",
                  "liveOffline", "livePlatformChanged", "timeout", "drmProtected", "liveNoPlayableStream", "liveDependencyMissing"}
    pending, visited = [(error, 0)], set()
    while pending and len(visited) < 32:
        current, depth = pending.pop(0)
        if id(current) in visited or depth > maximum_depth:
            continue
        visited.add(id(current))
        if isinstance(current, Failure) and isinstance(current.category, str) and current.category in categories:
            return current.category
        for following in (current.__cause__, current.__context__):
            if isinstance(following, BaseException):
                pending.append((following, depth + 1))
    return None


def safe_url(value, resolve=False):
    if not isinstance(value, str) or len(value) > 16384 or "\\" in value:
        raise Failure("liveUnsupportedSite")
    if any(ord(c) < 32 or ord(c) == 127 for c in unquote(value)):
        raise Failure("liveUnsupportedSite")
    try:
        p = urlsplit(value)
        host, port = p.hostname, p.port
    except ValueError:
        raise Failure("liveUnsupportedSite") from None
    if p.scheme not in ("https", "http") or not host or p.username or p.password:
        raise Failure("liveUnsupportedSite")
    if port is not None and not 1 <= port <= 65535:
        raise Failure("liveUnsupportedSite")
    if ":" in host or "." not in host or host.lower().endswith((".local", ".internal", ".localhost", ".lan")):
        raise Failure("permissionDenied")
    try:
        ip = ipaddress.ip_address(host)
        if not ip.is_global:
            raise Failure("permissionDenied")
    except ValueError:
        if all(c in "0123456789." for c in host) or host.lower().startswith("0x"):
            raise Failure("permissionDenied")
    if resolve:
        try:
            addresses = socket.getaddrinfo(host, port or (443 if p.scheme == "https" else 80), type=socket.SOCK_STREAM)
        except OSError:
            raise Failure("network") from None
        if any(not ipaddress.ip_address(row[4][0]).is_global for row in addresses):
            raise Failure("permissionDenied")
    return value


def same_domain(host, domain):
    return host == domain or host.endswith("." + domain)


def text(value):
    return "".join(c for c in str(value or "") if ord(c) >= 32 and ord(c) != 127)[:500]


def owned_headers(client, cookie):
    """Strip upstream shared defaults before any request; never use a shared SUB."""
    for name, value in vars(client).items():
        if isinstance(value, dict) and name.endswith("headers"):
            for key in list(value):
                if key.lower() in ("cookie", "authorization"):
                    del value[key]
            if cookie:
                value["Cookie"] = cookie


def normalize(result, request):
    """Do not call StreamData.to_json: it includes new_cookies/new_token."""
    if not isinstance(result, dict):
        result = vars(result)
    if any(result.get(key) is True or result.get(key) == 1 for key in ("has_drm", "is_drm", "drm_protected")):
        raise Failure("drmProtected")
    live = result.get("is_live")
    if not isinstance(live, bool):
        raise Failure("livePlatformChanged")
    formats, seen = [], set()
    if live:
        for key in ("flv_url", "m3u8_url", "record_url"):
            value = result.get(key)
            if not value or value in seen:
                continue
            try:
                safe_url(value)
            except Failure:
                continue
            seen.add(value)
            path = urlsplit(value).path.lower()
            hls = path.endswith(".m3u8") or (key == "m3u8_url" and not path.endswith(".flv"))
            formats.append({"format_id": request["platform"] + "." + request["quality"] + "." + key,
                            "format_note": request["quality"] + " request (unconfirmed)", "url": value,
                            "protocol": "m3u8_native" if hls else "https", "vcodec": "unknown", "acodec": "unknown",
                            "http_headers": {"User-Agent": "Flayer/0.2", "Referer": request["url"]}})
        if not formats:
            raise Failure("liveNoPlayableStream")
    return {"schemaVersion": 1, "ok": True, "provider": "streamget", "platform": request["platform"],
            "title": text(result.get("title")), "uploader": text(result.get("anchor_name")),
            "is_live": live, "formats": formats}


def read_request(path):
    if not Path(path).is_absolute():
        raise Failure("permissionDenied")
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) & 0o077 or info.st_uid != os.getuid():
            raise Failure("permissionDenied")
        data = os.read(fd, MAXIMUM_INPUT + 1)
        if len(data) > MAXIMUM_INPUT:
            raise Failure("permissionDenied")
    finally:
        os.close(fd)
    request = json.loads(data)
    if not isinstance(request, dict) or request.get("platform") not in PLATFORMS:
        raise Failure("liveUnsupportedSite")
    safe_url(request.get("url"))
    domain = urlsplit(request["url"]).hostname
    if not any(same_domain(domain, allowed) for allowed in PLATFORMS[request["platform"]][2]):
        raise Failure("liveUnsupportedSite")
    request["quality"] = request.get("quality", "OD")
    if request["quality"] not in QUALITY:
        raise Failure("liveNoPlayableStream")
    cookie = request.get("cookie", "")
    if not isinstance(cookie, str) or len(cookie) > 8192 or any(ord(c) < 32 or ord(c) == 127 for c in cookie):
        raise Failure("permissionDenied")
    if cookie and urlsplit(request["url"]).scheme != "https":
        raise Failure("permissionDenied")
    if request["platform"] == "weibo" and not cookie:
        raise Failure("liveLoginRequired")
    request["timeout"] = max(0.2, min(float(request.get("timeout", 20)), 20))
    return request


def network_for(platform):
    import httpx
    import truststore
    context = truststore.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    domains = PLATFORMS[platform][2]
    metadata_domains = domains + (("kuaishouzt.com",) if platform == "acfun" else ())

    def metadata_url(value):
        safe_url(value)
        host = urlsplit(value).hostname
        if not any(same_domain(host, domain) for domain in metadata_domains):
            raise Failure("permissionDenied")
        # These are audited upstream metadata domains, not caller-selected
        # arbitrary destinations. TLS verifies the hostname. Do not bypass or
        # rewrite system proxy DNS mappings by opening separately resolved IPs.
        return value

    async def request(url, proxy_addr=None, headers=None, data=None, json_data=None, timeout=20,
                      redirect_url=False, return_cookies=False, include_cookies=False, verify=True, http2=True):
        if proxy_addr:
            raise Failure("permissionDenied")  # No caller-controlled proxy/egress override.
        current = metadata_url(url)
        attached = {str(k): str(v) for k, v in (headers or {}).items()
                    if str(k).lower() not in ("host", "content-length", "transfer-encoding", "connection")}
        method = "POST" if data or json_data else "GET"
        for _ in range(6):
            host = urlsplit(current).hostname
            if not any(same_domain(host, domain) for domain in domains):
                attached = {k: v for k, v in attached.items() if k.lower() not in ("cookie", "authorization")}
            async with httpx.AsyncClient(verify=context, follow_redirects=False, timeout=min(10, max(0.2, timeout)), http2=http2) as client:
                async with client.stream(method, current, headers=attached, data=data, json=json_data) as response:
                    if response.status_code in (301, 302, 303, 307, 308):
                        next_url = metadata_url(urljoin(current, response.headers.get("location", "")))
                        if urlsplit(next_url)[:2] != urlsplit(current)[:2]:
                            attached = {k: v for k, v in attached.items() if k.lower() not in ("cookie", "authorization", "origin")}
                        if response.status_code == 303 or (response.status_code in (301, 302) and method == "POST"):
                            method, data, json_data = "GET", None, None
                        current = next_url
                        continue
                    if response.status_code in (401, 403):
                        raise Failure("liveLoginRequired")
                    if response.status_code == 404:
                        raise Failure("liveOffline")
                    if response.status_code == 429:
                        raise Failure("network")
                    if not 200 <= response.status_code < 300:
                        raise Failure("network")
                    body = bytearray()
                    async for chunk in response.aiter_bytes():
                        body.extend(chunk)
                        if len(body) > MAXIMUM_BODY:
                            raise Failure("livePlatformChanged")
                    if redirect_url:
                        return current
                    if return_cookies:
                        cookies = dict(response.cookies.items())
                        return (body.decode("utf-8", "replace"), cookies) if include_cookies else cookies
                    return body.decode("utf-8", "replace")
        raise Failure("network")
    return request


async def resolve(request):
    platform = request["platform"]
    import streamget
    from loguru import logger
    logger.remove()
    module = importlib.import_module("streamget.platforms." + PLATFORMS[platform][1] + ".live_stream")
    safe_request = network_for(platform)
    module.async_req = safe_request
    importlib.import_module("streamget.platforms.base").async_req = safe_request
    client = getattr(streamget, PLATFORMS[platform][0])(cookies=request.get("cookie", ""))
    owned_headers(client, request.get("cookie", ""))
    if platform == "weibo":
        # Upstream includes a shared SUB and generates guessed alternate URLs.
        # We require the user's session and preserve only server-returned URLs.
        root = await client.fetch_web_stream_data(request["url"], process_data=False)
        item = root.get("data", {}).get("item", {})
        for key in ("watch_limit", "pay_live_status", "pay_type", "is_pay"):
            if item.get(key) not in (None, 0, False, "0"):
                raise Failure("liveLoginRequired")
        if item.get("has_drm") or item.get("drm_protected"):
            raise Failure("drmProtected")
        pull = item.get("stream_info", {}).get("pull", {})
        result = {"is_live": item.get("status") == 1, "title": item.get("desc"),
                  "anchor_name": root.get("data", {}).get("user_info", {}).get("name"),
                  "flv_url": pull.get("live_origin_flv_url"), "m3u8_url": pull.get("live_origin_hls_url")}
    else:
        raw = await client.fetch_web_stream_data(request["url"], process_data=True)
        if not isinstance(raw, dict):
            raise Failure("livePlatformChanged")
        # YY's real upstream metadata is avp_info_res + title/live_url. Its
        # fetch_stream_url() establishes is_live; it is absent at this stage.
        # Other enabled adapters return the processed boolean in web metadata.
        if platform != "yy":
            if not isinstance(raw.get("is_live"), bool):
                raise Failure("livePlatformChanged")
            if not raw["is_live"]:
                return normalize(raw, request)
        result = await client.fetch_stream_url(raw, request["quality"])
    return normalize(result, request)


@contextlib.contextmanager
def silent_library():
    # Captures Python, native-library and subprocess writes, not only sys.stdout.
    saved = [os.dup(1), os.dup(2)]
    with open(os.devnull, "wb") as sink:
        try:
            os.dup2(sink.fileno(), 1); os.dup2(sink.fileno(), 2)
            yield
        finally:
            sys.stdout.flush(); sys.stderr.flush()
            os.dup2(saved[0], 1); os.dup2(saved[1], 2)
            for descriptor in saved:
                os.close(descriptor)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--request-file")
    parser.add_argument("--version", action="store_true")
    parser.add_argument("--capabilities", action="store_true")
    args = parser.parse_args()
    if args.version:
        print("flayer-streamget prototype1 / streamget4.0.10")
        return 0
    if args.capabilities:
        try:
            with silent_library():
                import streamget
                import httpx
                import truststore
                enabled = [key for key, value in PLATFORMS.items() if hasattr(streamget, value[0])]
            print(json.dumps({"schemaVersion":1,"protocol":"flayer-streamget-v1","streamget":streamget.__version__,
                              "platforms":enabled,"hardenedNetwork":True,"sharedCookiesDisabled":True}))
            return 0
        except BaseException:
            print(json.dumps({"schemaVersion":1,"ok":False,"error":{"category":"liveDependencyMissing"}}))
            return 1
    result = {"schemaVersion": 1, "ok": False, "error": {"category": "livePlatformChanged"}}
    try:
        with silent_library():
            request = read_request(args.request_file or "")
            result = asyncio.run(asyncio.wait_for(resolve(request), timeout=request["timeout"]))
    except Failure as failure:
        result["error"]["category"] = failure.category
    except (asyncio.TimeoutError, TimeoutError):
        result["error"]["category"] = "timeout"
    except BaseException as error:
        category = failure_category(error)
        if category:
            result["error"]["category"] = category
        # Never publish exception text/tracebacks containing URLs or cookies.
    print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    return 0 if result.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
