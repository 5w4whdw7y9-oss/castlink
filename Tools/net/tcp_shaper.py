#!/usr/bin/env python3
"""Zero-sudo user-space TCP weak-network shaper for CastLink (Browser & EasyConn).

Provides realistic TCP throughput backpressure and RTT/jitter without root/sudo/tc by:
  1. Setting SO_RCVBUF *before* connect() to disable Linux receive-window autotuning and cap
     rwnd near ~1 BDP.
  2. Calling loop.sock_recv() directly (bypassing asyncio.StreamReader's hidden 128 KB prefetch
     buffer) paced by a shared token bucket so the kernel SO_RCVBUF fills and advertises rwnd=0
     back into the sender (real iPhone NWConnection or virtual phone).
  3. Splitting --rtt-ms evenly across both directions via in-order FIFO delay queues (+ jitter).
  4. Optional periodic micro-stalls (--stall-every-s / --stall-ms) to emulate Wi-Fi interference.

Fidelity boundaries (vs kernel `tc netem` with sudo):
  - Accurately models steady-state bandwidth cap, TCP rwnd backpressure, bidirectional
    application-layer RTT/jitter, shared multi-channel link contention, and periodic stalls.
  - Does NOT model L3 packet loss or TCP congestion-window (cwnd) sawtooth on the phone<->host
    hop (the Wi-Fi hop stays lossless; congestion is delivered via rwnd flow control). The
    first ~1-2 s also drains into the sender's own SO_SNDBUF, so measure steady state over >=60 s.

Modes:
  forward  : Single-port TCP forwarder (e.g. Browser viewer -> shaper:18080 -> iPhone:8080)
  easyconn : EasyConn 4-port reverse relay (invite:10930 + callbacks 10922/10711/10710 sharing
             one physical-link token bucket, LAN/loopback peers only)
"""

from __future__ import annotations

import argparse
import asyncio
import ipaddress
import random
import signal
import socket
import time
from typing import Optional


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def parse_host_port(spec: str) -> tuple[str, int]:
    host, port_s = spec.rsplit(":", 1)
    return host, int(port_s)


def is_lan_or_loopback_ipv4(addr: str) -> bool:
    try:
        ip = ipaddress.IPv4Address(addr)
    except ValueError:
        return False
    return (ip.is_private or ip.is_loopback) and not ip.is_link_local


class TokenBucket:
    """Shared byte-level token bucket with optional periodic stall windows."""

    def __init__(
        self,
        rate_kbps: float,
        burst_bytes: Optional[int] = None,
        stall_every_s: float = 0.0,
        stall_ms: float = 0.0,
        release_remaining_fn=None,
    ) -> None:
        self.rate_Bps = (rate_kbps * 1000.0 / 8.0) if rate_kbps > 0 else 0.0
        if burst_bytes is not None:
            self.capacity = float(max(0, burst_bytes))
        elif self.rate_Bps > 0:
            self.capacity = max(4096.0, self.rate_Bps * 0.04)  # 40 ms burst
        else:
            self.capacity = 0.0
        self.tokens = self.capacity
        self.last = time.monotonic()
        self.stall_every_s = stall_every_s
        self.stall_s = stall_ms / 1000.0
        self.epoch = time.monotonic()
        self._release_remaining_fn = release_remaining_fn
        self._lock = asyncio.Lock()

    def _stall_remaining(self, now: float) -> float:
        if self.stall_every_s <= 0 or self.stall_s <= 0:
            return 0.0
        elapsed = now - self.epoch
        if elapsed < self.stall_every_s:
            return 0.0
        phase = elapsed % self.stall_every_s
        if phase < self.stall_s:
            return self.stall_s - phase
        return 0.0

    async def consume(self, nbytes: int) -> None:
        if self.rate_Bps <= 0 and (self.stall_every_s <= 0 or self.stall_s <= 0):
            return
        async with self._lock:
            while True:
                now = time.monotonic()
                rel_rem = self._release_remaining_fn(now) if self._release_remaining_fn else None
                if rel_rem is not None and rel_rem <= 0.0:
                    return
                stall_rem = self._stall_remaining(now)
                if stall_rem > 0:
                    sleep_s = min(stall_rem, rel_rem) if rel_rem is not None else stall_rem
                    await asyncio.sleep(sleep_s)
                    self.last = time.monotonic()
                    self.tokens = 0.0
                    continue
                if self.rate_Bps <= 0:
                    return
                dt = max(0.0, now - self.last)
                self.last = now
                self.tokens = min(self.capacity, self.tokens + dt * self.rate_Bps)
                # Debt-based debit never deadlocks even if nbytes > capacity.
                if self.tokens >= 0.0:
                    self.tokens -= nbytes
                    return
                wait_s = (-self.tokens) / self.rate_Bps
                sleep_s = min(wait_s, rel_rem) if rel_rem is not None else wait_s
                await asyncio.sleep(sleep_s)


class LinkProfile:
    def __init__(
        self,
        rate_kbps: float = 0.0,
        up_rate_kbps: float = 0.0,
        rtt_ms: float = 0.0,
        jitter_ms: float = 0.0,
        rcvbuf: Optional[int] = None,
        burst_bytes: Optional[int] = None,
        stall_every_s: float = 0.0,
        stall_ms: float = 0.0,
        release_after_s: float = 0.0,
        seed: int = 42,
    ) -> None:
        self.rate_kbps = rate_kbps
        self.up_rate_kbps = up_rate_kbps
        self.one_way_s = max(0.0, rtt_ms) / 2000.0
        self.jitter_s = max(0.0, jitter_ms) / 1000.0
        self.stall_every_s = stall_every_s
        self.stall_ms = stall_ms
        self.release_after_s = max(0.0, release_after_s)
        self.release_at: Optional[float] = None
        self._released_logged = False
        self.rng = random.Random(seed)
        self.down_bucket = TokenBucket(
            rate_kbps, burst_bytes, stall_every_s, stall_ms, release_remaining_fn=self.release_remaining
        )
        self.up_bucket = TokenBucket(
            up_rate_kbps, burst_bytes, stall_every_s, stall_ms, release_remaining_fn=self.release_remaining
        )
        if rcvbuf is not None:
            self.rcvbuf = rcvbuf
        elif rate_kbps > 0:
            rate_Bps = rate_kbps * 1000.0 / 8.0
            bdp = int(rate_Bps * max(0.04, rtt_ms / 1000.0))
            self.rcvbuf = max(8192, min(65536, bdp))
        else:
            self.rcvbuf = 0
        if rate_kbps > 0:
            rate_Bps = rate_kbps * 1000.0 / 8.0
            self.read_chunk = max(1024, min(8192, int(rate_Bps * 0.015)))
        else:
            self.read_chunk = 32768

    def arm_release_if_needed(self) -> None:
        if self.release_after_s <= 0 or self.release_at is not None:
            return
        now = time.monotonic()
        self.release_at = now + self.release_after_s
        self.down_bucket.epoch = now
        self.up_bucket.epoch = now
        log(f"RELEASE timer armed: shaping will lift in {self.release_after_s:.1f}s")

    def release_remaining(self, now: Optional[float] = None) -> Optional[float]:
        if self.release_at is None:
            return None
        cur = time.monotonic() if now is None else now
        rem = self.release_at - cur
        if rem <= 0.0:
            if not self._released_logged:
                self._released_logged = True
                log("RELEASE: shaping lifted (rate/rtt/jitter/stall disabled)")
            return 0.0
        return rem

    def is_released(self) -> bool:
        rem = self.release_remaining()
        return rem is not None and rem <= 0.0

    def next_delay_s(self) -> float:
        if self.is_released():
            return 0.0
        if self.one_way_s <= 0 and self.jitter_s <= 0:
            return 0.0
        j = self.rng.uniform(-self.jitter_s, self.jitter_s) if self.jitter_s > 0 else 0.0
        return max(0.0, self.one_way_s + j)


def prep_socket(sock: socket.socket, rcvbuf: int = 0) -> int:
    sock.setblocking(False)
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    if rcvbuf > 0:
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
        except OSError:
            pass
    try:
        return sock.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)
    except OSError:
        return -1


async def connect_socket(
    host: str,
    port: int,
    rcvbuf: int = 0,
    local_bind: Optional[str] = None,
    timeout: float = 5.0,
) -> tuple[socket.socket, int]:
    loop = asyncio.get_running_loop()
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    granted = prep_socket(sock, rcvbuf=rcvbuf)
    if local_bind:
        sock.bind((local_bind, 0))
    try:
        await asyncio.wait_for(loop.sock_connect(sock, (host, port)), timeout=timeout)
    except Exception:
        sock.close()
        raise
    return sock, granted


async def pump_direction(
    src: socket.socket,
    dst: socket.socket,
    bucket: TokenBucket,
    profile: LinkProfile,
    read_chunk: int,
    byte_counter: list[int],
    interval_counter: list[int],
    apply_delay: bool = True,
) -> None:
    """Read from src paced by token bucket, delay in-order, write to dst."""
    loop = asyncio.get_running_loop()
    use_queue = apply_delay and (profile.one_way_s > 0 or profile.jitter_s > 0)

    if not use_queue:
        try:
            while True:
                chunk_size = 32768 if profile.is_released() else read_chunk
                data = await loop.sock_recv(src, chunk_size)
                if not data:
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                    return
                await bucket.consume(len(data))
                byte_counter[0] += len(data)
                interval_counter[0] += len(data)
                await loop.sock_sendall(dst, data)
        except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError, OSError):
            return

    q: asyncio.Queue[Optional[tuple[float, bytes]]] = asyncio.Queue(maxsize=64)

    async def reader_task() -> None:
        prev_release = 0.0
        try:
            while True:
                chunk_size = 32768 if profile.is_released() else read_chunk
                data = await loop.sock_recv(src, chunk_size)
                if not data:
                    await q.put(None)
                    return
                await bucket.consume(len(data))
                now = time.monotonic()
                rel = max(prev_release, now + profile.next_delay_s())
                prev_release = rel
                byte_counter[0] += len(data)
                interval_counter[0] += len(data)
                await q.put((rel, data))
        except asyncio.CancelledError:
            return
        except (ConnectionResetError, BrokenPipeError, OSError):
            try:
                await q.put(None)
            except asyncio.CancelledError:
                return

    async def writer_task() -> None:
        try:
            while True:
                item = await q.get()
                if item is None:
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                    return
                rel, data = item
                wait_s = rel - time.monotonic()
                if wait_s > 0:
                    await asyncio.sleep(wait_s)
                await loop.sock_sendall(dst, data)
        except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError, OSError):
            return

    rt = asyncio.create_task(reader_task())
    wt = asyncio.create_task(writer_task())
    try:
        done, _ = await asyncio.wait({rt, wt}, return_when=asyncio.FIRST_COMPLETED)
        if wt in done and not rt.done():
            rt.cancel()
            await asyncio.gather(rt, return_exceptions=True)
        elif not wt.done():
            await wt
    finally:
        for t in (rt, wt):
            if not t.done():
                t.cancel()
        await asyncio.gather(rt, wt, return_exceptions=True)


async def bridge_sockets(
    label: str,
    client_sock: socket.socket,
    upstream_sock: socket.socket,
    profile: LinkProfile,
    stats_rx: list[int],
    stats_tx: list[int],
    shape: bool = True,
) -> None:
    rx_total = [0]  # upstream (phone) -> client (viewer/car)
    tx_total = [0]  # client -> upstream
    t0 = time.monotonic()
    if shape:
        profile.arm_release_if_needed()
    down_bucket = profile.down_bucket if shape else TokenBucket(0)
    up_bucket = profile.up_bucket if shape else TokenBucket(0)
    down_chunk = profile.read_chunk if shape else 32768
    try:
        t_down = asyncio.create_task(
            pump_direction(
                upstream_sock,
                client_sock,
                down_bucket,
                profile,
                down_chunk,
                rx_total,
                stats_rx,
                apply_delay=shape,
            )
        )
        t_up = asyncio.create_task(
            pump_direction(
                client_sock,
                upstream_sock,
                up_bucket,
                profile,
                16384,
                tx_total,
                stats_tx,
                apply_delay=shape,
            )
        )
        await asyncio.gather(t_down, t_up)
    finally:
        dt_ms = (time.monotonic() - t0) * 1000.0
        for s in (client_sock, upstream_sock):
            try:
                s.close()
            except OSError:
                pass
        avg_kbps = (rx_total[0] * 8.0 / dt_ms) if dt_ms > 0 else 0.0
        log(
            f"{label} closed ({dt_ms:.0f} ms, phone->peer={rx_total[0]} B "
            f"[{avg_kbps:.0f} kbps], peer->phone={tx_total[0]} B)"
        )


async def run_accept_loop(
    listen_host: str,
    listen_port: int,
    on_client,
    rcvbuf: int = 0,
    stop_event: Optional[asyncio.Event] = None,
    ready_port: Optional[list[int]] = None,
) -> None:
    loop = asyncio.get_running_loop()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if rcvbuf > 0:
        try:
            srv.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
        except OSError:
            pass
    srv.bind((listen_host, listen_port))
    if ready_port is not None:
        ready_port.append(srv.getsockname()[1])
    srv.listen(64)
    srv.setblocking(False)
    tasks: set[asyncio.Task] = set()
    try:
        while not (stop_event and stop_event.is_set()):
            accept_task = asyncio.create_task(loop.sock_accept(srv))
            stop_task = asyncio.create_task(stop_event.wait()) if stop_event else None
            waiters = [accept_task] + ([stop_task] if stop_task else [])
            done, pending = await asyncio.wait(waiters, return_when=asyncio.FIRST_COMPLETED)
            for p in pending:
                p.cancel()
            if stop_task and stop_task in done:
                break
            client_sock, addr = accept_task.result()
            prep_socket(client_sock)
            t = asyncio.create_task(on_client(client_sock, addr))
            tasks.add(t)
            t.add_done_callback(tasks.discard)
    finally:
        srv.close()
        for t in list(tasks):
            t.cancel()
        if tasks:
            await asyncio.gather(*tasks, return_exceptions=True)


async def run_telemetry(stats_rx: list[int], stats_tx: list[int], stop_event: asyncio.Event) -> None:
    while not stop_event.is_set():
        try:
            await asyncio.wait_for(stop_event.wait(), timeout=1.0)
            break
        except asyncio.TimeoutError:
            rx_b = stats_rx[0]
            tx_b = stats_tx[0]
            stats_rx[0] = 0
            stats_tx[0] = 0
            if rx_b or tx_b:
                log(
                    f"TELEMETRY 1s: phone->peer={rx_b * 8 / 1000:.0f} kbps ({rx_b} B), "
                    f"peer->phone={tx_b * 8 / 1000:.0f} kbps ({tx_b} B)"
                )


async def run_forward(args: argparse.Namespace, profile: LinkProfile, stop_event: asyncio.Event) -> None:
    lhost, lport = parse_host_port(args.listen)
    thost, tport = parse_host_port(args.target)
    stats_rx = [0]
    stats_tx = [0]
    seq = [0]

    async def on_client(client_sock: socket.socket, addr) -> None:
        seq[0] += 1
        cid = seq[0]
        try:
            up_sock, granted = await connect_socket(thost, tport, rcvbuf=profile.rcvbuf)
        except Exception as exc:
            log(f"fwd#{cid} FAIL connect {thost}:{tport}: {exc}")
            client_sock.close()
            return
        log(
            f"fwd#{cid} OPEN {addr[0]}:{addr[1]} -> {thost}:{tport} "
            f"(SO_RCVBUF={granted} B, read_chunk={profile.read_chunk} B)"
        )
        await bridge_sockets(f"fwd#{cid}", client_sock, up_sock, profile, stats_rx, stats_tx, shape=True)

    log(
        f"FORWARD shaper ready: {lhost}:{lport} -> {thost}:{tport} | "
        f"rate={args.rate_kbps} kbps, rtt={args.rtt_ms} ms, jitter={args.jitter_ms} ms, "
        f"req_rcvbuf={profile.rcvbuf} B, stall={args.stall_ms}ms/{args.stall_every_s}s"
    )
    telem = asyncio.create_task(run_telemetry(stats_rx, stats_tx, stop_event))
    try:
        await run_accept_loop(lhost, lport, on_client, stop_event=stop_event)
    finally:
        telem.cancel()


async def run_easyconn(args: argparse.Namespace, profile: LinkProfile, stop_event: asyncio.Event) -> None:
    bind_ip = args.bind
    car_host, car_port = parse_host_port(args.car)
    cb_ports = tuple(int(p) for p in args.callback_ports.split(","))
    shape_ports = set(int(p) for p in args.shape_ports.split(",")) if args.shape_ports else set(cb_ports)
    if args.peer != "auto" and not is_lan_or_loopback_ipv4(args.peer):
        raise ValueError(f"--peer must be RFC1918 or loopback IPv4, got {args.peer!r}")
    active_peer: list[Optional[str]] = [None if args.peer == "auto" else args.peer]
    stats_rx = [0]
    stats_tx = [0]
    seq = [0]

    async def on_invite(client_sock: socket.socket, addr) -> None:
        seq[0] += 1
        cid = seq[0]
        peer_ip = addr[0]
        if not is_lan_or_loopback_ipv4(peer_ip):
            log(f"invite#{cid} REJECTED non-LAN source {peer_ip}:{addr[1]}")
            client_sock.close()
            return
        if args.peer == "auto":
            if active_peer[0] != peer_ip:
                log(f"active peer updated: {active_peer[0]} -> {peer_ip}")
            active_peer[0] = peer_ip
        elif peer_ip != args.peer:
            log(f"invite#{cid} REJECTED unexpected source {peer_ip}:{addr[1]} (expected {args.peer})")
            client_sock.close()
            return
        try:
            up_sock, _ = await connect_socket(car_host, car_port)
        except Exception as exc:
            log(f"invite#{cid} FAIL -> {car_host}:{car_port}: {exc}")
            client_sock.close()
            return
        log(f"invite#{cid} OPEN {peer_ip}:{addr[1]} -> {car_host}:{car_port}")
        await bridge_sockets(f"invite#{cid}", client_sock, up_sock, profile, [0], [0], shape=False)

    def make_cb_handler(port: int):
        async def on_cb(emu_sock: socket.socket, addr) -> None:
            seq[0] += 1
            cid = seq[0]
            peer = active_peer[0]
            if not peer:
                log(f"cb:{port}#{cid} DROP no active peer")
                emu_sock.close()
                return
            do_shape = port in shape_ports
            local_bind = None if ipaddress.IPv4Address(peer).is_loopback else bind_ip
            try:
                phone_sock, granted = await connect_socket(
                    peer,
                    port,
                    rcvbuf=(profile.rcvbuf if do_shape else 0),
                    local_bind=local_bind,
                )
            except Exception as exc:
                log(f"cb:{port}#{cid} FAIL -> {peer}:{port}: {exc}")
                emu_sock.close()
                return
            log(
                f"cb:{port}#{cid} OPEN receiver -> {peer}:{port} "
                f"(shape={do_shape}, SO_RCVBUF={granted} B)"
            )
            await bridge_sockets(
                f"cb:{port}#{cid}", emu_sock, phone_sock, profile, stats_rx, stats_tx, shape=do_shape
            )

        return on_cb

    log(
        f"EASYCONN shaper ready: invite {bind_ip}:{args.invite_port}->{car_host}:{car_port}, "
        f"cb 127.0.0.1:{cb_ports} -> peer={args.peer} | "
        f"rate={args.rate_kbps} kbps, rtt={args.rtt_ms} ms, jitter={args.jitter_ms} ms, "
        f"req_rcvbuf={profile.rcvbuf} B, shape_ports={sorted(shape_ports)}"
    )
    telem = asyncio.create_task(run_telemetry(stats_rx, stats_tx, stop_event))
    loops = [
        asyncio.create_task(run_accept_loop(bind_ip, args.invite_port, on_invite, stop_event=stop_event)),
    ] + [
        asyncio.create_task(run_accept_loop("127.0.0.1", p, make_cb_handler(p), stop_event=stop_event))
        for p in cb_ports
    ]
    try:
        await asyncio.gather(*loops)
    finally:
        telem.cancel()


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Zero-sudo TCP weak-network shaper")
    sub = p.add_subparsers(dest="mode", required=True)

    def add_common(sp: argparse.ArgumentParser) -> None:
        sp.add_argument("--rate-kbps", type=float, default=0.0, help="Phone->peer bandwidth cap in kbps (0=unlimited)")
        sp.add_argument("--up-rate-kbps", type=float, default=0.0, help="Peer->phone bandwidth cap in kbps (0=unlimited)")
        sp.add_argument("--rtt-ms", type=float, default=0.0, help="Added round-trip latency in ms (split half each way)")
        sp.add_argument("--jitter-ms", type=float, default=0.0, help="One-way uniform +/- jitter in ms")
        sp.add_argument("--rcvbuf", type=int, default=None, help="Explicit SO_RCVBUF bytes on phone-facing socket")
        sp.add_argument("--burst-bytes", type=int, default=None, help="Token bucket burst size in bytes")
        sp.add_argument("--stall-every-s", type=float, default=0.0, help="Periodic blackout interval in seconds")
        sp.add_argument("--stall-ms", type=float, default=0.0, help="Periodic blackout duration in ms")
        sp.add_argument(
            "--release-after-s",
            type=float,
            default=0.0,
            help="Automatically lift shaping after N seconds from first shaped connection (0=never)",
        )

    f = sub.add_parser("forward", help="Single-port forwarder (e.g. Browser viewer -> iPhone:8080)")
    f.add_argument("--listen", required=True, help="Local listen host:port (e.g. 127.0.0.1:18080)")
    f.add_argument("--target", required=True, help="Upstream phone host:port (e.g. 192.0.2.132:8080)")
    add_common(f)

    e = sub.add_parser("easyconn", help="EasyConn 4-port reverse shaper (invite + callbacks)")
    e.add_argument("--bind", default="127.0.0.1", help="Invite listener & LAN source bind IP")
    e.add_argument("--invite-port", type=int, default=10930)
    e.add_argument("--car", default="127.0.0.1:10930", help="Reachable EasyConn receiver invite host:port")
    e.add_argument("--peer", default="auto", help="Phone IP (RFC1918/loopback) or 'auto'")
    e.add_argument("--callback-ports", default="10922,10711,10710")
    e.add_argument("--shape-ports", default="", help="Comma-separated callback ports to shape (default: all)")
    add_common(e)
    return p


async def main_async() -> None:
    args = build_parser().parse_args()
    profile = LinkProfile(
        rate_kbps=args.rate_kbps,
        up_rate_kbps=args.up_rate_kbps,
        rtt_ms=args.rtt_ms,
        jitter_ms=args.jitter_ms,
        rcvbuf=args.rcvbuf,
        burst_bytes=args.burst_bytes,
        stall_every_s=args.stall_every_s,
        stall_ms=args.stall_ms,
        release_after_s=args.release_after_s,
    )
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop_event.set)
    if args.mode == "forward":
        await run_forward(args, profile, stop_event)
    else:
        await run_easyconn(args, profile, stop_event)


if __name__ == "__main__":
    asyncio.run(main_async())
