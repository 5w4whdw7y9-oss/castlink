#!/usr/bin/env python3
"""Unit and loopback integration tests for Tools/net/tcp_shaper.py."""

from __future__ import annotations

import asyncio
import os
import socket
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tcp_shaper  # noqa: E402


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class TestHelpers(unittest.TestCase):
    def test_lan_and_loopback_filter(self) -> None:
        self.assertTrue(tcp_shaper.is_lan_or_loopback_ipv4("10.0.0.42"))
        self.assertTrue(tcp_shaper.is_lan_or_loopback_ipv4("192.168.1.50"))
        self.assertTrue(tcp_shaper.is_lan_or_loopback_ipv4("172.20.10.1"))
        self.assertTrue(tcp_shaper.is_lan_or_loopback_ipv4("127.0.0.1"))
        self.assertTrue(tcp_shaper.is_lan_or_loopback_ipv4("127.0.0.2"))
        self.assertFalse(tcp_shaper.is_lan_or_loopback_ipv4("8.8.8.8"))
        self.assertFalse(tcp_shaper.is_lan_or_loopback_ipv4("169.254.1.1"))
        self.assertFalse(tcp_shaper.is_lan_or_loopback_ipv4("not-an-ip"))

    def test_profile_bdp_rcvbuf_and_chunk(self) -> None:
        p = tcp_shaper.LinkProfile(rate_kbps=2000, rtt_ms=80)
        self.assertEqual(p.rcvbuf, 20000)
        self.assertGreaterEqual(p.read_chunk, 1024)
        self.assertLessEqual(p.read_chunk, 8192)
        unshaped = tcp_shaper.LinkProfile(rate_kbps=0, rtt_ms=0)
        self.assertEqual(unshaped.rcvbuf, 0)

    def test_prep_socket_applies_rcvbuf(self) -> None:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            granted = tcp_shaper.prep_socket(s, rcvbuf=16384)
            # Linux doubles SO_RCVBUF internally; verify cap stays well below multi-MB default.
            self.assertGreaterEqual(granted, 16384)
            self.assertLessEqual(granted, 65536)
        finally:
            s.close()

    def test_token_bucket_tiny_burst_never_deadlocks(self) -> None:
        async def run() -> float:
            # 1600 kbps = 200 KB/s, burst smaller than single chunk (4096 B)
            tb = tcp_shaper.TokenBucket(rate_kbps=1600, burst_bytes=256)
            t0 = time.monotonic()
            for _ in range(10):
                await tb.consume(4096)  # 40 KB total -> ~0.18-0.20 s
            return time.monotonic() - t0

        dt = asyncio.run(run())
        self.assertGreaterEqual(dt, 0.14)
        self.assertLess(dt, 1.0)


class TestForwardAndEasyConn(unittest.TestCase):
    def test_forward_rtt_and_in_order_jitter(self) -> None:
        async def run() -> tuple[list[float], bytes, bytes]:
            up_port = free_port()
            listen_port = free_port()

            async def echo(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                try:
                    while True:
                        d = await r.read(4096)
                        if not d:
                            break
                        w.write(d)
                        await w.drain()
                finally:
                    w.close()

            srv = await asyncio.start_server(echo, "127.0.0.1", up_port)
            stop = asyncio.Event()
            args = tcp_shaper.build_parser().parse_args(
                [
                    "forward",
                    "--listen",
                    f"127.0.0.1:{listen_port}",
                    "--target",
                    f"127.0.0.1:{up_port}",
                    "--rtt-ms",
                    "60",
                    "--jitter-ms",
                    "8",
                ]
            )
            profile = tcp_shaper.LinkProfile(rtt_ms=60, jitter_ms=8, seed=7)
            fwd = asyncio.create_task(tcp_shaper.run_forward(args, profile, stop))
            await asyncio.sleep(0.05)

            r, w = await asyncio.open_connection("127.0.0.1", listen_port)
            rtts = []
            for i in range(5):
                t0 = time.monotonic()
                msg = f"P{i:03d}".encode()
                w.write(msg)
                await w.drain()
                got = await r.readexactly(len(msg))
                self.assertEqual(got, msg)
                rtts.append((time.monotonic() - t0) * 1000.0)

            # Burst many small packets under jitter and verify strict byte ordering
            sent = b"".join(f"{i:05d}-".encode() for i in range(200))
            w.write(sent)
            await w.drain()
            received = await r.readexactly(len(sent))

            w.close()
            await w.wait_closed()
            stop.set()
            await fwd
            srv.close()
            await srv.wait_closed()
            return rtts, sent, received

        rtts, sent, received = asyncio.run(run())
        avg_rtt = sum(rtts) / len(rtts)
        self.assertGreaterEqual(avg_rtt, 48.0)
        self.assertLessEqual(avg_rtt, 120.0)
        self.assertEqual(received, sent)

    def test_forward_bandwidth_cap_and_stall(self) -> None:
        async def run() -> tuple[float, int, bytes]:
            up_port = free_port()
            listen_port = free_port()
            payload = bytes(range(256)) * 1200  # 307,200 B (~1.53 s at 1600 kbps)

            async def blast(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                try:
                    w.write(payload)
                    await w.drain()
                finally:
                    w.close()

            srv = await asyncio.start_server(blast, "127.0.0.1", up_port)
            stop = asyncio.Event()
            args = tcp_shaper.build_parser().parse_args(
                [
                    "forward",
                    "--listen",
                    f"127.0.0.1:{listen_port}",
                    "--target",
                    f"127.0.0.1:{up_port}",
                    "--rate-kbps",
                    "1600",
                    "--stall-every-s",
                    "0.4",
                    "--stall-ms",
                    "150",
                ]
            )
            profile = tcp_shaper.LinkProfile(rate_kbps=1600, stall_every_s=0.4, stall_ms=150)
            fwd = asyncio.create_task(tcp_shaper.run_forward(args, profile, stop))
            await asyncio.sleep(0.05)

            t0 = time.monotonic()
            r, w = await asyncio.open_connection("127.0.0.1", listen_port)
            got = bytearray()
            while True:
                chunk = await r.read(16384)
                if not chunk:
                    break
                got.extend(chunk)
            dt = time.monotonic() - t0

            w.close()
            stop.set()
            await fwd
            srv.close()
            await srv.wait_closed()
            return dt, len(payload), bytes(got)

        dt, expected_len, got = asyncio.run(run())
        self.assertEqual(len(got), expected_len)
        self.assertEqual(got, bytes(range(256)) * 1200)
        # 307.2 KB at 1600 kbps (~1.53 s) + periodic stalls (~0.45 s) -> >= 1.5 s
        self.assertGreaterEqual(dt, 1.45)

    def test_release_after_lifts_rate_and_rtt_in_place(self) -> None:
        async def run() -> tuple[float, float, int]:
            up_port = free_port()
            listen_port = free_port()
            payload = b"A" * 1_000_000  # 1 MB: would take 10 s at 800 kbps, finishes fast after 0.35 s release

            async def blast(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                try:
                    w.write(payload)
                    await w.drain()
                finally:
                    w.close()

            srv = await asyncio.start_server(blast, "127.0.0.1", up_port)
            stop = asyncio.Event()
            args = tcp_shaper.build_parser().parse_args(
                [
                    "forward",
                    "--listen",
                    f"127.0.0.1:{listen_port}",
                    "--target",
                    f"127.0.0.1:{up_port}",
                    "--rate-kbps",
                    "800",
                    "--rtt-ms",
                    "60",
                    "--release-after-s",
                    "0.35",
                ]
            )
            profile = tcp_shaper.LinkProfile(rate_kbps=800, rtt_ms=60, release_after_s=0.35)
            fwd = asyncio.create_task(tcp_shaper.run_forward(args, profile, stop))
            await asyncio.sleep(0.05)

            t0 = time.monotonic()
            r, w = await asyncio.open_connection("127.0.0.1", listen_port)
            bytes_at_025 = 0
            got = 0
            while True:
                chunk = await r.read(32768)
                if not chunk:
                    break
                got += len(chunk)
                if bytes_at_025 == 0 and (time.monotonic() - t0) >= 0.25:
                    bytes_at_025 = got
            total_dt = time.monotonic() - t0

            w.close()
            stop.set()
            await fwd
            srv.close()
            await srv.wait_closed()
            return total_dt, float(bytes_at_025), got

        total_dt, bytes_at_025, got = asyncio.run(run())
        self.assertEqual(got, 1_000_000)
        # During the first 0.25 s at 800 kbps (~25 KB + burst), far less than 200 KB should arrive.
        self.assertLess(bytes_at_025, 150_000)
        # After release at 0.35 s, remaining ~960 KB drains at full loopback speed (< 2 s total vs 10 s capped).
        self.assertGreaterEqual(total_dt, 0.32)
        self.assertLess(total_dt, 2.0)

    def test_downstream_disconnect_under_full_queue_unblocks_reader(self) -> None:
        async def run() -> float:
            up_port = free_port()
            listen_port = free_port()
            upstream_closed = asyncio.Event()

            async def endless_flood(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                chunk = b"F" * 8192
                try:
                    # Keep writing until proxy closes our socket (simulates phone streaming while viewer drops)
                    for _ in range(500):
                        w.write(chunk)
                        await w.drain()
                except Exception:
                    pass
                finally:
                    upstream_closed.set()
                    w.close()

            srv = await asyncio.start_server(endless_flood, "127.0.0.1", up_port)
            stop = asyncio.Event()
            args = tcp_shaper.build_parser().parse_args(
                [
                    "forward",
                    "--listen",
                    f"127.0.0.1:{listen_port}",
                    "--target",
                    f"127.0.0.1:{up_port}",
                    "--rtt-ms",
                    "160",
                ]
            )
            profile = tcp_shaper.LinkProfile(rtt_ms=160)
            fwd = asyncio.create_task(tcp_shaper.run_forward(args, profile, stop))
            await asyncio.sleep(0.05)

            # Connect viewer, let queue fill with >64 chunks (rtt=160ms -> 80ms one-way delay), then drop viewer!
            r, w = await asyncio.open_connection("127.0.0.1", listen_port)
            await asyncio.sleep(0.06)
            t0 = time.monotonic()
            # Force immediate RST/close so writer_task hits BrokenPipeError/ConnectionResetError
            sock = w.get_extra_info("socket")
            if sock is not None:
                import struct

                sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            w.close()
            # Proxy must detect downstream death, cancel blocked reader_task, and close upstream quickly!
            await asyncio.wait_for(upstream_closed.wait(), timeout=2.0)
            dt = time.monotonic() - t0

            stop.set()
            await fwd
            srv.close()
            await srv.wait_closed()
            return dt

        dt = asyncio.run(run())
        self.assertLess(dt, 1.5)

    def test_upstream_rst_under_full_queue_still_finishes_writer(self) -> None:
        async def run() -> int:
            up_port = free_port()
            listen_port = free_port()

            async def burst_then_rst(r: asyncio.StreamReader, w: asyncio.StreamWriter) -> None:
                # Flood >64 chunks so delay queue fills, then send RST so reader_task hits ConnectionResetError.
                for _ in range(90):
                    w.write(b"U" * 8192)
                await w.drain()
                sock = w.get_extra_info("socket")
                if sock is not None:
                    import struct

                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                w.close()

            srv = await asyncio.start_server(burst_then_rst, "127.0.0.1", up_port)
            stop = asyncio.Event()
            args = tcp_shaper.build_parser().parse_args(
                [
                    "forward",
                    "--listen",
                    f"127.0.0.1:{listen_port}",
                    "--target",
                    f"127.0.0.1:{up_port}",
                    "--rtt-ms",
                    "120",
                ]
            )
            profile = tcp_shaper.LinkProfile(rtt_ms=120)
            fwd = asyncio.create_task(tcp_shaper.run_forward(args, profile, stop))
            await asyncio.sleep(0.05)

            r, w = await asyncio.open_connection("127.0.0.1", listen_port)
            got = 0

            async def drain_reader() -> None:
                nonlocal got
                while True:
                    d = await r.read(32768)
                    if not d:
                        return
                    got += len(d)

            # Writer must receive the None sentinel and send EOF instead of hanging forever on q.get().
            await asyncio.wait_for(drain_reader(), timeout=2.0)
            w.close()
            stop.set()
            await fwd
            srv.close()
            await srv.wait_closed()
            return got

        got = asyncio.run(run())
        self.assertGreater(got, 0)

    def test_easyconn_rejects_public_peer(self) -> None:
        args = tcp_shaper.build_parser().parse_args(
            ["easyconn", "--peer", "8.8.8.8", "--invite-port", str(free_port())]
        )
        profile = tcp_shaper.LinkProfile()
        with self.assertRaises(ValueError):
            asyncio.run(tcp_shaper.run_easyconn(args, profile, asyncio.Event()))


if __name__ == "__main__":
    unittest.main()
