#!/usr/bin/env python3
#
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""
PhysiCar Web Server - FastAPI Application
REST API for robot control and monitoring
"""

import asyncio
import math
import socket
import struct
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Optional
from urllib.parse import urlsplit
from fastapi import FastAPI
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
# GZipMiddleware removed — causes buffering of SSE/MJPEG streams
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles

# Authentication is handled by nginx (see deploy/).
# FastAPI listens on 127.0.0.1:8000 and trusts every request that reaches it.
from physicar_webserver.routers import health, kiosk, info, auth
from physicar_webserver.routers import hw, calibration, network, bluetooth
from physicar_webserver.routers import pages
from physicar_webserver.routers import audio as audio_router
from physicar_webserver.routers import joy
from physicar_webserver import calibration_fill
from physicar_webserver.ros_bridge import get_ros_bridge
from physicar_webserver.state_manager import state_manager


def _get_static_dir() -> Path:
    """Get static directory path - works with both dev and installed package."""
    # Try ament_index first (installed package)
    try:
        from ament_index_python.packages import get_package_share_directory
        share_dir = get_package_share_directory('physicar_webserver')
        static_dir = Path(share_dir) / "static"
        if static_dir.exists():
            return static_dir
    except Exception:
        pass
    
    # Fallback: relative to source (dev mode)
    # __file__ = .../physicar_webserver/main.py -> parent.parent = package root
    return Path(__file__).resolve().parent.parent / "static"


# Static files directory
_STATIC_DIR = _get_static_dir()


_MYAPP_PORT = 5000


def _netlink_listen_inodes(port: int) -> set:
    """Inodes of the sockets LISTENing on `port`, via netlink sock_diag — the
    same kernel API `ss` uses.

    Never touches the app process (no connect, no HTTP). The kernel filters
    for LISTEN sockets and returns only those few rows; parsing the full
    /proc/net/tcp text costs ~13ms per read on a connection-heavy box.
    """
    NETLINK_SOCK_DIAG = 4
    SOCK_DIAG_BY_FAMILY = 20
    NLMSG_DONE, NLMSG_ERROR = 3, 2
    TCPF_LISTEN = 1 << 10  # TCP_LISTEN state bit
    inodes = set()
    for family in (socket.AF_INET, socket.AF_INET6):
        s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_SOCK_DIAG)
        try:
            s.settimeout(0.5)
            req = struct.pack("=BBBxI", family, socket.IPPROTO_TCP, 0, TCPF_LISTEN) + bytes(48)
            s.send(struct.pack("=IHHII", 16 + len(req), SOCK_DIAG_BY_FAMILY, 0x301, 1, 0) + req)
            done = False
            while not done:
                data = s.recv(65536)
                if not data:
                    break
                off = 0
                while off + 16 <= len(data):
                    ln, typ = struct.unpack_from("=IH", data, off)
                    if ln < 16 or typ in (NLMSG_DONE, NLMSG_ERROR):
                        done = True
                        break
                    # inet_diag_msg: sport is big-endian u16 at offset 4,
                    # idiag_inode a native u32 at offset 68
                    if struct.unpack_from(">H", data, off + 16 + 4)[0] == port:
                        inodes.add(struct.unpack_from("=I", data, off + 16 + 68)[0])
                    off += (ln + 3) & ~3
        finally:
            s.close()
    return inodes


def _proc_listen_inodes(port: int) -> set:
    """Fallback for kernels without sock_diag (inode = 10th column)."""
    target = "%04X" % port
    inodes = set()
    for path in ("/proc/net/tcp", "/proc/net/tcp6"):
        try:
            with open(path) as f:
                next(f)  # header line
                for line in f:
                    parts = line.split()
                    if len(parts) > 9 and parts[3] == "0A" \
                            and parts[1].rsplit(":", 1)[-1] == target:
                        inodes.add(int(parts[9]))
        except OSError:
            pass
    return inodes


def _myapp_listener() -> Optional[int]:
    """Which listener holds :5000 — None while nothing listens.

    Up/down alone misses a program that ends the one on the port and binds
    it within one look (measured: 0.06 s). A socket's inode is never handed
    to the next socket, so the new program shows as a new number. The
    smallest inode names the listener: workers forked from one server share
    its socket (one inode), and a program with an IPv4 and an IPv6 socket
    keeps the same pair — neither looks like a new program.
    """
    try:
        inodes = _netlink_listen_inodes(_MYAPP_PORT)
    except OSError:
        inodes = _proc_listen_inodes(_MYAPP_PORT)
    return min(inodes) if inodes else None


async def _watch_myapp_port():
    loop = asyncio.get_running_loop()
    while True:
        listener = await loop.run_in_executor(None, _myapp_listener)
        state_manager.update_myapp_state(listener)
        # A /proc read costs microseconds — 4Hz makes death detection feel
        # instant (<0.3s to the browser) at zero practical cost.
        await asyncio.sleep(0.25)


async def _center_simulated_car():
    """The robot's driver turns wheels and camera to the middle when it starts. The simulator is
    no part of this software and keeps them as they were before a Restart, while the app says 0:
    once it listens, it is told what the app says."""
    bridge = get_ros_bridge()
    while not bridge.steering_and_camera_connected():
        await asyncio.sleep(0.1)
    now = state_manager.get_cmd_state()
    bridge.publish_steering(now["steering"])
    bridge.publish_pan(now["pan"])
    bridge.publish_tilt(now["tilt"])


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Application lifespan - initialize state manager with ROS bridge."""
    # Startup - Initialize StateManager with ROS node (if bridge is ready)
    bridge = get_ros_bridge()
    if bridge.is_ready:
        # Bridge already initialized by webserver_node.py
        state_manager.init(bridge._node)
        print("[PhysiCar API] State Manager initialized")
    else:
        # Standalone mode (not launched via ros2 launch)
        if bridge.init():
            print("[PhysiCar API] ROS Bridge initialized")
            state_manager.init(bridge._node)
            print("[PhysiCar API] State Manager initialized")
        else:
            print("[PhysiCar API] WARNING: ROS Bridge failed to initialize")

    tasks = [asyncio.create_task(_watch_myapp_port())]
    if _is_sim_mode() and bridge.is_ready:
        tasks.append(asyncio.create_task(_center_simulated_car()))
    elif bridge.is_ready:
        calibration_fill.start()

    yield

    for task in tasks:
        task.cancel()
    
    # Shutdown - Cleanup ROS bridge (only if we created it)
    if not getattr(bridge, '_external_node', False):
        bridge.shutdown()
        print("[PhysiCar API] ROS Bridge shutdown")


# Create FastAPI application
app = FastAPI(
    title="PhysiCar API",
    description="REST API for PhysiCar Robot Control",
    version="2.0.0",
    docs_url="/docs",
    redoc_url="/redoc",
    lifespan=lifespan,
)

# ── Middleware (order: last added = outermost = runs first) ──────────────

# Browser requests from another site are refused. Hotspot and loopback clients
# need no password (nginx), so a page of another site open in such a client's
# browser must not be able to use this API. A browser names the page's site in
# `Origin` on every WebSocket handshake and every non-GET request; when its
# host differs from the host the request was sent to, the answer is 403 (a
# refused handshake for WebSockets). Requests without Origin — curl, Python,
# the extension host (Node), the simulator — are not affected. Host names are
# compared without the port (nginx forwards `Host $host`, which has none);
# behind the simulator's gateway the browser's host also arrives as
# X-Forwarded-Host (code-server's own origin check reads it the same way). A
# browser cannot send X-Forwarded-Host to another site without a preflight,
# and the preflight is refused here first. /health is open to every site
# (physicar.ai checks whether a robot is reachable) and is the only path with
# CORS.
_CORS_OPEN_PATHS = ("/health",)


def _scope_header(scope, name: bytes) -> Optional[str]:
    for key, value in scope.get("headers") or ():
        if key == name:
            return value.decode("latin-1")
    return None


def _host_name(value: str) -> Optional[str]:
    """`name`, `name:port` or `[v6]:port` → the lower-case host name."""
    try:
        return urlsplit("//" + value.split(",")[0].strip()).hostname
    except ValueError:
        return None


def _origin_allowed(scope) -> bool:
    origin = _scope_header(scope, b"origin")
    if origin is None:
        return True
    try:
        parts = urlsplit(origin.strip())
        web = parts.scheme in ("http", "https")
        origin_host = parts.hostname if web else None
    except ValueError:
        origin_host = None
    if not origin_host:
        return False   # "null" (file://, sandboxed frames) or not a web origin
    for header in (b"host", b"x-forwarded-host"):
        value = _scope_header(scope, header)
        if value and _host_name(value) == origin_host:
            return True
    return False


class SameOriginMiddleware:
    """Pure ASGI (sees WebSocket handshakes too; no buffering of SSE/MJPEG)."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket"):
            await self.app(scope, receive, send)
            return
        if scope.get("path") in _CORS_OPEN_PATHS:
            if scope["type"] == "http":
                await self._open(scope, receive, send)
            else:
                await self.app(scope, receive, send)
            return
        if not _origin_allowed(scope):
            if scope["type"] == "websocket":
                # closing before accept = the server answers HTTP 403
                await send({"type": "websocket.close", "code": 1008})
            else:
                from starlette.responses import JSONResponse
                await JSONResponse({"detail": "Cross-origin request refused."},
                                   status_code=403)(scope, receive, send)
            return
        await self.app(scope, receive, send)

    async def _open(self, scope, receive, send):
        cors = [(b"access-control-allow-origin", b"*"),
                (b"access-control-allow-private-network", b"true")]
        if scope.get("method") == "OPTIONS":
            # preflight (also the old Private Network Access one)
            from starlette.responses import Response as StarletteResponse
            await StarletteResponse(status_code=204, headers={
                "Access-Control-Allow-Methods": "GET, OPTIONS",
                "Access-Control-Max-Age": "86400",
                **{k.decode(): v.decode() for k, v in cors},
            })(scope, receive, send)
            return

        async def send_with_cors(message):
            if message["type"] == "http.response.start":
                headers = list(message.get("headers", [])) + cors
                message = {**message, "headers": headers}
            await send(message)

        await self.app(scope, receive, send_with_cors)


app.add_middleware(SameOriginMiddleware)


# Python's JSON parser accepts NaN / Infinity, and the models refuse them as
# commands. FastAPI's own 422 answer repeats the input, which JSON cannot carry
# (a 500 instead of the 422): the same answer, with such numbers as text.
@app.exception_handler(RequestValidationError)
async def _validation_error(request, exc: RequestValidationError):
    def plain(v):
        if isinstance(v, float) and not math.isfinite(v):
            return str(v)
        if isinstance(v, dict):
            return {k: plain(x) for k, x in v.items()}
        if isinstance(v, (list, tuple)):
            return [plain(x) for x in v]
        return v
    return JSONResponse(status_code=422,
                        content={"detail": plain(jsonable_encoder(exc.errors()))})

# Block mutating Network/Settings endpoints in SIM mode (no real hardware/wifi).
# Read-only endpoints still work and return placeholder data.
_SIM_BLOCKED_PREFIXES = (
    "/network/wifi/connect",
    "/network/wifi/saved",  # DELETE on saved connections
    "/network/bluetooth/",  # All bluetooth mutating endpoints
    "/auth/password",       # POST: change console password (reboots host)
    "/kiosk/calibration",   # POST endpoints (center/reverse)
)


class SimBlockMiddleware:
    """Block mutating requests in SIM mode.

    Implemented as a pure ASGI middleware instead of BaseHTTPMiddleware to
    avoid 'No response returned' errors on long-lived StreamingResponse
    connections (SSE, MJPEG).
    """

    _MUTATING = {b"POST", b"DELETE", b"PUT", b"PATCH"}

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http" and scope.get("method", "").encode() in self._MUTATING:
            path = scope.get("path", "")
            if any(path.startswith(p) for p in _SIM_BLOCKED_PREFIXES):
                try:
                    from physicar_webserver.routers.info import _get_mode
                    if _get_mode() == "sim":
                        from starlette.responses import JSONResponse
                        resp = JSONResponse(
                            status_code=403,
                            content={"detail": "Not supported in simulation mode."},
                        )
                        await resp(scope, receive, send)
                        return
                except Exception:
                    pass
        await self.app(scope, receive, send)

app.add_middleware(SimBlockMiddleware)

# GZipMiddleware REMOVED — it buffers StreamingResponse chunks internally,
# causing massive latency for real-time SSE and MJPEG streams.
# On a robot nothing here is compressed; for a simulator its gateway does it.

# Include routers
app.include_router(health.router, tags=["Health"])
app.include_router(auth.router, tags=["Auth"])
app.include_router(info.router, tags=["Info"])

# Kiosk router (HTML page + calibration endpoints) is hardware-specific.
# In SIM mode there is no touchscreen, no servo calibration, and no host to
# manage, so we skip mounting it entirely → /kiosk and /kiosk/calibration/*
# return 404. The /info endpoint exposes "mode": "sim" so the / page can hide
# Settings → Calibration accordingly.
from physicar_webserver.sim import is_sim_mode as _is_sim_mode
if not _is_sim_mode():
    app.include_router(kiosk.router, tags=["Kiosk"])

# New API structure
app.include_router(hw.router)          # GET /states, /speed, /camera, ... + POST /speed, /audio, ...
if not _is_sim_mode():
    app.include_router(calibration.router) # /calibration (no servo in SIM)
app.include_router(network.router)     # /network
app.include_router(bluetooth.router)   # /network/bluetooth
if not _is_sim_mode():
    app.include_router(joy.router)     # /teleop/joy — gamepad (sim has no joy node and no kiosk UI)
app.include_router(pages.router)       # /app (standalone UI page)
app.include_router(audio_router.router)  # /audio (command-based playback + WS PCM16 stream)
if _is_sim_mode():
    # Loopback runner for evaluation runs: the simulator's evaluation session (in its
    # own container) starts the student's code here so it always executes in the workspace.
    # nginx exposes /evaluation/ only to the simulator container — never the browser.
    from physicar_webserver.routers import evaluation as _evaluation
    app.include_router(_evaluation.router)

# Mount static files (for kiosk assets like JS/CSS libraries)
app.mount("/static", StaticFiles(directory=str(_STATIC_DIR), follow_symlink=True), name="static")


@app.get("/favicon.ico", include_in_schema=False)
async def favicon():
    return FileResponse(str(_STATIC_DIR / "favicon.ico"), media_type="image/x-icon")


# NOTE: `/` is no longer served here. nginx routes `/` to code-server on
# real and sim; only the explicit page/API locations are proxied to this app.
