#!/usr/bin/env python3
"""Loopback-only HTTP/CONNECT fault injector for opt-in Flayer acceptance.

No request targets, headers, DNS names, payloads or exception text are logged.
Control and aggregate state use a private directory; no system proxy is changed.
Compatible with the Python 3.9 runtime shipped with macOS Command Line Tools.
"""
from __future__ import annotations

import argparse
import asyncio
import ipaddress
import json
import os
from pathlib import Path
import signal
import socket
import struct
import time
from urllib.parse import urlsplit


class MediaOutageProxy:
    def __init__(self, directory: Path, maximum_seconds: float) -> None:
        self.directory = directory
        self.maximum_seconds = maximum_seconds
        self.state_path = directory / "01 代理状态.json"
        self.control_path = directory / "02 代理控制.json"
        self.started = time.monotonic()
        self.stop = asyncio.Event()
        self.server = None
        self.connections = {}
        self.tasks = set()
        self.next_connection = 0
        self.blocked_until = 0.0
        self.outage_started_at = 0.0
        self.phase = "starting"
        self.counts = dict(
            acceptedConnections=0,
            connectedTunnels=0,
            rejectedConnections=0,
            upstreamFailures=0,
            outagesStarted=0,
            outagesCompleted=0,
            closedForOutage=0,
            successfulAfterRestore=0,
            bytesForwarded=0,
            internalErrors=0,
            lastControlID=0,
        )
        self.last_outage_seconds = 0.0
        self.port = 0

    def state(self, stopped: bool = False) -> dict:
        return dict(
            schemaVersion=1,
            pid=os.getpid(),
            proxyPort=self.port,
            phase="stopped" if stopped else self.phase,
            uptime=time.monotonic() - self.started,
            activeConnections=len(self.connections),
            lastOutageSeconds=self.last_outage_seconds,
            shutdownComplete=stopped,
            allConnectionsClosed=not self.connections,
            noRequestLogging=True,
            **self.counts,
        )

    def publish(self, stopped: bool = False) -> None:
        temporary = self.directory / "03 待发布状态.json"
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            json.dump(self.state(stopped), output, sort_keys=True)
            output.write("\n")
        os.replace(temporary, self.state_path)

    @staticmethod
    def close_writer(writer, abrupt: bool = False) -> None:
        if writer is None:
            return
        if abrupt:
            try:
                transport_socket = writer.get_extra_info("socket")
                if transport_socket is not None:
                    transport_socket.setsockopt(
                        socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
                    )
            except (OSError, AttributeError):
                pass
            writer.transport.abort()
        else:
            writer.close()

    def blocked(self) -> bool:
        return time.monotonic() < self.blocked_until

    async def relay(self, reader, writer) -> None:
        while True:
            chunk = await reader.read(64 * 1024)
            if not chunk:
                return
            self.counts["bytesForwarded"] += len(chunk)
            writer.write(chunk)
            await writer.drain()

    async def open_upstream(self, host: str, port: int):
        # Targets originate only from the local mpv test. Still reject literal
        # local/link-local/multicast addresses instead of becoming a local scanner.
        try:
            address = ipaddress.ip_address(host)
        except ValueError:
            address = None
        if host.lower() == "localhost" or (
            address is not None and not address.is_global
        ):
            raise ValueError("non-public target")
        return await asyncio.wait_for(
            asyncio.open_connection(host, port), timeout=12
        )

    async def handle(self, reader, writer) -> None:
        task = asyncio.current_task()
        self.tasks.add(task)
        identifier = self.next_connection
        self.next_connection += 1
        self.connections[identifier] = [writer, None]
        self.counts["acceptedConnections"] += 1
        upstream_writer = None
        pumps = []
        try:
            if self.blocked() or self.stop.is_set():
                self.counts["rejectedConnections"] += 1
                self.close_writer(writer, abrupt=True)
                return
            header = await asyncio.wait_for(
                reader.readuntil(b"\r\n\r\n"), timeout=12
            )
            if len(header) > 64 * 1024:
                raise ValueError("header limit")
            lines = header.split(b"\r\n")
            method, target, version = lines[0].split(b" ", 2)
            if version not in (b"HTTP/1.0", b"HTTP/1.1"):
                raise ValueError("http version")
            if method == b"CONNECT":
                endpoint = urlsplit("//" + target.decode("ascii"))
                if endpoint.username or endpoint.password or endpoint.path:
                    raise ValueError("connect authority")
                host, port = endpoint.hostname, endpoint.port or 443
            elif method in (b"GET", b"HEAD"):
                endpoint = urlsplit(target.decode("ascii"))
                if endpoint.scheme != "http" or endpoint.username or endpoint.password:
                    raise ValueError("absolute http target")
                host, port = endpoint.hostname, endpoint.port or 80
            else:
                raise ValueError("http method")
            if not host or not (1 <= port <= 65535):
                raise ValueError("target")
            upstream_reader, upstream_writer = await self.open_upstream(host, port)
            self.connections[identifier][1] = upstream_writer
            if self.blocked() or self.stop.is_set():
                self.counts["rejectedConnections"] += 1
                self.close_writer(writer, abrupt=True)
                self.close_writer(upstream_writer, abrupt=True)
                return
            self.counts["connectedTunnels"] += 1
            if self.counts["outagesCompleted"] > 0:
                self.counts["successfulAfterRestore"] += 1
            if method == b"CONNECT":
                writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                await writer.drain()
            else:
                path = endpoint.path or "/"
                if endpoint.query:
                    path += "?" + endpoint.query
                # One origin request per plaintext connection avoids forwarding
                # a subsequent proxy absolute-form target to an origin server.
                forwarded = [method + b" " + path.encode("ascii") + b" " + version]
                for line in lines[1:]:
                    if not line:
                        continue
                    key = line.split(b":", 1)[0].strip().lower()
                    if key not in (
                        b"connection", b"proxy-connection", b"proxy-authorization"
                    ):
                        forwarded.append(line)
                forwarded.append(b"Connection: close")
                upstream_writer.write(b"\r\n".join(forwarded) + b"\r\n\r\n")
                await upstream_writer.drain()
            # Neither direction is decoded, saved, printed or added to state.
            pumps = [
                asyncio.create_task(self.relay(reader, upstream_writer)),
                asyncio.create_task(self.relay(upstream_reader, writer)),
            ]
            await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
        except asyncio.CancelledError:
            pass
        except Exception:
            # Do not stringify an exception: native messages can contain a URL.
            self.counts["upstreamFailures"] += 1
        finally:
            for pump in pumps:
                pump.cancel()
            if pumps:
                await asyncio.gather(*pumps, return_exceptions=True)
            self.close_writer(upstream_writer)
            self.close_writer(writer)
            self.connections.pop(identifier, None)
            self.tasks.discard(task)

    def begin_outage(self, seconds: float) -> None:
        self.phase = "outage"
        self.outage_started_at = time.monotonic()
        self.blocked_until = self.outage_started_at + seconds
        self.counts["outagesStarted"] += 1
        self.counts["closedForOutage"] += len(self.connections)
        for writers in list(self.connections.values()):
            for writer in writers:
                self.close_writer(writer, abrupt=True)
        # Cancel header/DNS/connect waits too, so no in-flight connection escapes
        # the blackout after having been accepted just before it began.
        for task in list(self.tasks):
            task.cancel()

    def read_control(self) -> None:
        try:
            if self.control_path.stat().st_size > 2048:
                raise ValueError("control limit")
            with self.control_path.open("r", encoding="utf-8") as source:
                command = json.load(source)
            self.control_path.unlink()
        except FileNotFoundError:
            return
        except Exception:
            self.counts["internalErrors"] += 1
            self.control_path.unlink(missing_ok=True)
            return
        identifier = command.get("id")
        if not isinstance(identifier, int) or identifier <= self.counts["lastControlID"]:
            self.counts["internalErrors"] += 1
            return
        self.counts["lastControlID"] = identifier
        if command.get("command") == "outage":
            seconds = command.get("seconds")
            if isinstance(seconds, (int, float)) and 1 <= seconds <= 15:
                self.begin_outage(float(seconds))
            else:
                self.counts["internalErrors"] += 1
        elif command.get("command") == "shutdown":
            self.stop.set()
        else:
            self.counts["internalErrors"] += 1

    async def run(self) -> None:
        loop = asyncio.get_running_loop()
        loop.set_exception_handler(
            lambda _loop, _context: self.counts.__setitem__(
                "internalErrors", self.counts["internalErrors"] + 1
            )
        )
        for number in (signal.SIGINT, signal.SIGTERM):
            loop.add_signal_handler(number, self.stop.set)
        self.server = await asyncio.start_server(
            self.handle, host="127.0.0.1", port=0, limit=64 * 1024
        )
        self.port = self.server.sockets[0].getsockname()[1]
        self.phase = "ready"
        self.publish()
        try:
            while not self.stop.is_set():
                self.read_control()
                if self.phase == "outage" and not self.blocked():
                    self.last_outage_seconds = (
                        time.monotonic() - self.outage_started_at
                    )
                    self.counts["outagesCompleted"] += 1
                    self.phase = "ready"
                if time.monotonic() - self.started >= self.maximum_seconds:
                    self.stop.set()
                self.publish()
                await asyncio.sleep(0.1)
        finally:
            self.phase = "stopping"
            self.server.close()
            await self.server.wait_closed()
            for writers in list(self.connections.values()):
                for writer in writers:
                    self.close_writer(writer, abrupt=True)
            tasks = list(self.tasks)
            for task in tasks:
                task.cancel()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            self.connections.clear()
            self.publish(stopped=True)


def main() -> int:
    os.umask(0o077)
    parser = argparse.ArgumentParser(description="Private media fault injector")
    parser.add_argument("--private-dir", required=True)
    parser.add_argument("--max-seconds", type=float, default=110)
    arguments = parser.parse_args()
    if not (1 <= arguments.max_seconds <= 115):
        return 2
    directory = Path(arguments.private_dir).resolve(strict=True)
    if not directory.is_dir() or directory.stat().st_uid != os.getuid():
        return 2
    os.chmod(directory, 0o700)
    try:
        asyncio.run(MediaOutageProxy(directory, arguments.max_seconds).run())
        return 0
    except BaseException:
        # Never let asyncio/tracebacks print request-bearing exception text.
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
