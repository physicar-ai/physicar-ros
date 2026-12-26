# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""Evaluation run executor — starts/stops the student process on behalf of the
simulator's evaluation session.

The simulator runs in its own container. Its evaluation session owns the
evaluation (scoring script, sim-time verdict, result) and starts the student's
code through this router (PHYSICAR_RUNNER_URL: POST /evaluation/run,
POST /evaluation/stop). Student code must still execute here, in the workspace:
this is where the ROS environment, ~/physicar_ws and the loopback web APIs live.
The simulator relays the NDJSON stream below into its own SSE (event: run), so
every viewer sees the output.

Reachability: uvicorn binds 127.0.0.1:8000; the workspace nginx proxies
/evaluation/ only from the simulator container (172.30.0.3 —
deploy/sim/etc/nginx/sites-available/physicar). Never from the browser: a
request that carries a browser's Origin or Sec-Fetch-Site header is refused
(403) even when it arrives another way (e.g. code-server's port proxy, which
nginx also blocks for this port).

Stream frames (one JSON object per line):
  {"phase": "log", "stream": "stdout"|"stderr", "line": "...", ["truncated": true]}
  {"phase": "exit", "exit_code": <int>}
"""

import asyncio
import json
import os
import signal
import time
from typing import Optional

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import StreamingResponse
from pydantic import BaseModel


def _not_from_a_browser(request: Request) -> None:
    if "origin" in request.headers or "sec-fetch-site" in request.headers:
        raise HTTPException(status_code=403,
                            detail="not available to the browser")


router = APIRouter(prefix="/evaluation", tags=["Evaluation"],
                   dependencies=[Depends(_not_from_a_browser)])

_LINE_MAX = 300     # max length of a single log line
_RATE_MAX = 30      # max log lines per second per stream (excess dropped + 1 summary line)

_lock = asyncio.Lock()
_run: Optional["_Run"] = None
_exit_code: Optional[int] = None


class RunRequest(BaseModel):
    command: str
    wall_limit_s: float = 390.0   # backstop only — the simulator's evaluation session owns the sim-time verdict


class _Run:
    """One student run. The command may leave processes behind that keep its
    output open (`python3 a.py & python3 b.py`, a helper of a program that
    crashed): the run lasts until the output stream closes, not only until the
    leader exits. start_new_session=True makes the leader the head of its own
    process group (pgid = its pid), so /stop and the backstop reach everything
    it started, also after the leader is gone. Linux does not reuse a pgid
    number while a member of the group lives."""

    def __init__(self, proc: asyncio.subprocess.Process):
        self.proc = proc
        self.pgid = proc.pid
        self.streaming = True            # the output stream is still open
        # stopped: the stream may end even if a pipe stays open
        self.abandon = asyncio.Event()

    def alive(self) -> bool:
        return self.proc.returncode is None or self.streaming

    def gone(self) -> bool:
        """Leader reaped and no process of the group left."""
        if self.proc.returncode is None:
            return False
        try:
            os.killpg(self.pgid, 0)
            return False
        except ProcessLookupError:
            return True
        except OSError:
            return False


def _alive() -> bool:
    return _run is not None and _run.alive()


async def _kill(run: _Run, grace: float = 3.0) -> None:
    """SIGTERM the whole process group → 3 s grace → SIGKILL → 1 s, until the
    leader is reaped and nothing of the group is left. Then the stream may end
    even if a process that left the group (setsid) still holds the output."""
    loop = asyncio.get_running_loop()
    for sig, grace in ((signal.SIGTERM, grace), (signal.SIGKILL, 1.0)):
        if run.gone():
            break
        try:
            os.killpg(run.pgid, sig)
        except OSError:
            pass
        end = loop.time() + grace
        while not run.gone() and loop.time() < end:
            await asyncio.sleep(0.05)
    run.abandon.set()


async def end_run() -> None:
    """This server ends (Restart): the run with it. Nobody could stop the program any more, it would drive the
    car on after the evaluation, and beside the program of the next one."""
    if _run is not None and not _run.gone():
        await _kill(_run, 1.0)


@router.post("/run")
async def run(req: RunRequest):
    """Start the student process and stream its output until it exits."""
    global _run, _exit_code
    command = req.command.strip()
    if not command or len(command) > 200:
        raise HTTPException(status_code=400, detail="invalid command")
    wall_limit = max(10.0, min(float(req.wall_limit_s), 7230.0))
    async with _lock:
        if _alive():
            raise HTTPException(status_code=409, detail="already running")
        # bash -lc — a login shell (~ expands) in the SAME cwd as the student's terminal:
        # the workspace root (so `python3 run.py` means ~/physicar_ws/run.py). The environment
        # is the web server's own (env= below): ~/.bashrc stops at its interactive check here.
        # Own session → the whole tree can be killed as a group.
        # What the student runs, as in the terminal (deploy/sim/supervisord.conf, code-server): this
        # process is a child of the robot's web server and would otherwise inherit the robot's
        # priority — nice 10 and oom_score_adj 1000 instead (nice and choom exec into bash: same pid).
        proc = await asyncio.create_subprocess_exec(
            "nice", "-n", "10", "choom", "-n", "1000", "--", "bash", "-lc", command,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            start_new_session=True, cwd=os.path.expanduser("~/physicar_ws"),
            env={**os.environ, "PYTHONUNBUFFERED": "1"})   # prints reach the run log at once — no -u in the student's command
        this = _Run(proc)
        _run = this
        _exit_code = None

    queue: asyncio.Queue = asyncio.Queue()

    async def pump(stream, name):
        win_start, win_count, dropped, last, timer = time.monotonic(), 0, 0, "", None

        def flush():
            # the last dropped line is sent after all: what a program prints at the end (its result) is not lost
            # because it printed a lot just before
            nonlocal dropped, timer
            if timer:
                timer.cancel()
                timer = None
            if dropped > 1:
                queue.put_nowait({"phase": "log", "stream": name,
                                  "line": f"... ({dropped - 1} lines dropped)", "truncated": True})
            if dropped:
                queue.put_nowait({"phase": "log", "stream": name, "line": last})
            dropped = 0

        while True:
            try:
                raw = await stream.readline()
            except ValueError:
                # 64 KB without a newline (a program that redraws one line with "\r"): not a log line — read on.
                # Without a reader every later line would be lost and the program would block at a print.
                continue
            now = time.monotonic()
            if not raw or now - win_start >= 1.0:
                flush()
            if not raw:
                break
            if now - win_start >= 1.0:
                win_start, win_count = now, 0
            line = raw.decode("utf-8", errors="replace").rstrip("\n")[:_LINE_MAX]
            if win_count >= _RATE_MAX:
                if not dropped:     # one timer per second: when nothing more comes, the last line goes out then
                    timer = asyncio.get_running_loop().call_later(max(0.0, win_start + 1.0 - now), flush)
                dropped, last = dropped + 1, line
                continue
            win_count += 1
            await queue.put({"phase": "log", "stream": name, "line": line})

    async def backstop():
        # bounds the whole run: the leader and whatever keeps its output open
        loop = asyncio.get_running_loop()
        end = loop.time() + wall_limit
        while this.alive() and loop.time() < end:
            await asyncio.sleep(1.0)
        if this.alive():
            await _kill(this)

    async def activity():
        # A running evaluation is student activity — the host's idle-stop heartbeat
        # only watches terminals and startup.log, so mark it here every 30 s.
        marker = "/opt/physicar/userdata/.eval-active"
        while this.alive():
            try:
                with open(marker, "a"):
                    os.utime(marker, None)
            except OSError:
                pass
            await asyncio.sleep(30)

    async def gen():
        global _exit_code
        pumps = [asyncio.create_task(pump(proc.stdout, "stdout")),
                 asyncio.create_task(pump(proc.stderr, "stderr"))]
        guard = asyncio.create_task(backstop())
        beat = asyncio.create_task(activity())
        waiter = asyncio.create_task(proc.wait())
        try:
            while True:
                if waiter.done() and queue.empty() and (
                        all(p.done() for p in pumps) or this.abandon.is_set()):
                    break
                try:
                    item = await asyncio.wait_for(queue.get(), timeout=0.5)
                except asyncio.TimeoutError:
                    continue
                yield json.dumps(item, ensure_ascii=False) + "\n"
            rc = proc.returncode
            _exit_code = rc
            yield json.dumps({"phase": "exit", "exit_code": rc}) + "\n"
        finally:
            # The relay (sim_api) went away: keep the student process running — it is
            # not this side's decision to stop it; the backstop still bounds it.
            this.streaming = False
            for p in pumps:
                p.cancel()
            beat.cancel()
            if not waiter.done():
                asyncio.create_task(_finish(proc, guard))
            else:
                guard.cancel()

    return StreamingResponse(gen(), media_type="application/x-ndjson",
                             headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"})


async def _finish(proc, guard):
    global _exit_code
    await proc.wait()
    _exit_code = proc.returncode
    guard.cancel()


@router.post("/stop")
async def stop():
    """Idempotent stop — succeeds quietly even if nothing is running. Stops
    the whole process group (also what the command left running in the
    background) and returns once it is gone and the stream has sent its exit
    frame, so an immediate re-run cannot race the running check."""
    this = _run
    if this is not None and this.alive():
        await _kill(this)
        loop = asyncio.get_running_loop()
        end = loop.time() + 2.0   # the stream notices within its 0.5 s poll
        while this.streaming and loop.time() < end:
            await asyncio.sleep(0.05)
    return {"ok": True}


@router.get("/status")
async def status():
    alive = _alive()
    return {"running": alive, "exit_code": None if alive else _exit_code}
