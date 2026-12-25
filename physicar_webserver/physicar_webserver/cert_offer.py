#!/usr/bin/env python3
#
# SPDX-License-Identifier: LicenseRef-PhysiCar-Community-1.0
# Copyright (c) 2026 AI Castle Inc.
# Licensed under the PhysiCar Community License 1.0 (see LICENSE).

"""
Certificate carried by a browser (POST /network/cert-offer).

All robots share one certificate for https://real.physicar.ai, and a robot
downloads the current one by itself whenever it has internet (physicar.sh,
fetch_cert_once). A robot that stays offline ends up with an expired one.

A browser that visited https://physicar.ai while online keeps the current
certificate and its key in cookies that travel on one address only:

    Domain=physicar.ai; Path=/network/cert-offer   (not Secure: the robot
    with an expired certificate is reached over plain HTTP)

    physicar_cert_bundle_<i> = 1.<i>.<N>.<digest>.<chunk>     i = 0 … N-1

Joined in order, the chunks are the payload: the PEM blocks of fullchain.pem
followed by the key, each written as one type letter (c certificate, e EC key,
p PKCS#8 key, r RSA key) and the base64url of its DER, separated by dots.
<digest> is the first 16 hex digits of the payload's SHA-256, so pieces of two
different bundles cannot be mixed.

This module only rebuilds the two PEM files and hands them to the certificate
watcher in physicar.sh (install_offered_cert). The watcher judges them with
openssl (chain to a root of the system trust store, the name, the key, newer
than what the robot has) and installs an accepted certificate exactly like a
downloaded one. Nothing here needs root, and nothing is trusted because of
where it came from: the same public files are offered to every browser.
"""

import base64
import binascii
import hashlib
import json
import os
import re
import signal
import threading
import time

COOKIE_PREFIX = "physicar_cert_bundle_"
MAX_COOKIES = 8          # pieces; today's bundle needs 2
MAX_PAYLOAD = 12000      # characters; today's bundle is about 4,750
MAX_CERTS = 6

SPOOL_DIR = "/run/physicar/cert-offer"
WATCHER_PID_FILE = "/run/physicar/cert-fetcher.pid"
CERT_INFO_FILE = "/etc/nginx/html/cert_info"

WAIT_S = 8.0             # how long one request waits for the watcher's verdict
GAP_S = 2.0              # pause between two offers that reach the watcher

_LABELS = {
    "c": "CERTIFICATE",
    "e": "EC PRIVATE KEY",
    "p": "PRIVATE KEY",
    "r": "RSA PRIVATE KEY",
}
_B64URL = re.compile(r"[A-Za-z0-9_-]+")
_HEX16 = re.compile(r"[0-9a-f]{16}")
# Refusals that stay true for as long as the offer is the same: such an offer
# is answered from memory and does not reach the watcher again.
_FINAL = ("untrusted", "expired", "not_newer", "key_mismatch")
_REMEMBER = 16

_lock = threading.Lock()
_refused = {}            # offer id -> reason, the last few
_last_at = [0.0]         # when the watcher was last asked (monotonic)


class OfferError(ValueError):
    """The cookies do not hold one complete, well-formed bundle."""


def _pem(label: str, der: bytes) -> str:
    b64 = base64.b64encode(der).decode("ascii")
    lines = [b64[i:i + 64] for i in range(0, len(b64), 64)]
    return "-----BEGIN %s-----\n%s\n-----END %s-----\n" % (label, "\n".join(lines), label)


def unpack(cookies):
    """Rebuild the PEM files from the request's cookies.

    Returns None when the request carries no offer, otherwise
    (fullchain_pem, privkey_pem, offer_id, leaf_sha256_hex). Raises OfferError
    when pieces are missing, cut short, mixed or not what the format allows.
    """
    if cookies.get(COOKIE_PREFIX + "0") is None:
        return None
    chunks, count, digest, size = [], None, None, 0
    index = 0
    while count is None or index < count:
        value = cookies.get(COOKIE_PREFIX + str(index))
        if value is None:
            raise OfferError("piece %d is missing" % index)
        fields = value.split(".", 4)
        if len(fields) != 5 or fields[0] != "1" or fields[1] != str(index):
            raise OfferError("piece %d is not readable" % index)
        if not fields[2].isdigit() or not 1 <= int(fields[2]) <= MAX_COOKIES:
            raise OfferError("piece count")
        if not _HEX16.fullmatch(fields[3]):
            raise OfferError("digest")
        if count is None:
            count, digest = int(fields[2]), fields[3]
        elif int(fields[2]) != count or fields[3] != digest:
            raise OfferError("pieces of different bundles")
        size += len(fields[4])
        if not fields[4] or size > MAX_PAYLOAD:
            raise OfferError("size")
        chunks.append(fields[4])
        index += 1
    payload = "".join(chunks)
    full = hashlib.sha256(payload.encode("ascii", "replace")).hexdigest()
    if full[:16] != digest:
        raise OfferError("digest does not match")

    certs, keys = [], []
    for item in payload.split("."):
        label = _LABELS.get(item[:1])
        body = item[1:]
        # Unknown type, bad characters, or something after the key.
        if label is None or not _B64URL.fullmatch(body) or keys:
            raise OfferError("block")
        try:
            der = base64.b64decode(body + "=" * (-len(body) % 4), altchars=b"-_", validate=True)
        except (binascii.Error, ValueError):
            raise OfferError("base64")
        if len(der) < 32 or der[0] != 0x30:   # every block is a DER SEQUENCE
            raise OfferError("der")
        (certs if label == "CERTIFICATE" else keys).append((label, der))
    if not 1 <= len(certs) <= MAX_CERTS or len(keys) != 1:
        raise OfferError("blocks")
    fullchain = "".join(_pem(label, der) for label, der in certs)
    privkey = _pem(*keys[0])
    return fullchain, privkey, full, hashlib.sha256(certs[0][1]).hexdigest()


def current_cert_id() -> str:
    """Id of the certificate the robot serves (what /auth/cert shows), '' when none."""
    try:
        with open(CERT_INFO_FILE, "r") as f:
            return str(json.load(f).get("id") or "")
    except (OSError, ValueError, AttributeError):
        return ""


def _write(path: str, text: str) -> None:
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


def _verdict(offer_id: str) -> str:
    try:
        with open(os.path.join(SPOOL_DIR, "result"), "r") as f:
            fields = f.read(200).split()
    except OSError:
        return ""
    return fields[1] if len(fields) == 2 and fields[0] == offer_id else ""


def _hand_over(fullchain: str, privkey: str, offer_id: str) -> dict:
    """Give the files to the watcher and wait for its verdict."""
    try:
        with open(WATCHER_PID_FILE, "r") as f:
            pid = int(f.read().strip())
        os.kill(pid, 0)
    except (OSError, ValueError):
        return {"installed": False, "reason": "watcher"}
    try:
        os.makedirs(SPOOL_DIR, mode=0o700, exist_ok=True)
        try:
            os.remove(os.path.join(SPOOL_DIR, "result"))
        except FileNotFoundError:
            pass
        _write(os.path.join(SPOOL_DIR, "fullchain.pem"), fullchain)
        _write(os.path.join(SPOOL_DIR, "privkey.pem"), privkey)
        # Last: the watcher starts from this file.
        _write(os.path.join(SPOOL_DIR, "request"), offer_id + "\n")
    except OSError:
        return {"installed": False, "reason": "spool"}
    deadline = time.monotonic() + WAIT_S
    while time.monotonic() < deadline:
        try:
            # Again every second: a signal can land just before the watcher sleeps.
            os.kill(pid, signal.SIGUSR1)
        except OSError:
            break
        for _ in range(10):
            time.sleep(0.1)
            verdict = _verdict(offer_id)
            if verdict:
                return {"installed": verdict == "installed", "reason": verdict}
    return {"installed": False, "reason": "pending"}


def handle(cookies) -> dict:
    """Answer POST /network/cert-offer: {"installed": bool, "reason": str}.

    reason: installed | no_offer | malformed | same (the robot already serves
    it) | busy | pending (handed over, no verdict yet) | watcher | spool, or
    the watcher's refusal: untrusted | expired | not_newer | key_mismatch |
    nginx | missing.
    """
    try:
        offer = unpack(cookies)
    except OfferError:
        return {"installed": False, "reason": "malformed"}
    if offer is None:
        return {"installed": False, "reason": "no_offer"}
    fullchain, privkey, offer_id, leaf = offer
    if leaf[:32] == current_cert_id():
        return {"installed": False, "reason": "same"}
    reason = _refused.get(offer_id)
    if reason:
        return {"installed": False, "reason": reason}
    # One offer at a time, and no waiting in line: the page that asks keeps
    # reading /auth/cert and continues by itself once a certificate is in.
    if not _lock.acquire(blocking=False):
        return {"installed": False, "reason": "busy"}
    try:
        if _last_at[0] and time.monotonic() - _last_at[0] < GAP_S:
            return {"installed": False, "reason": "busy"}
        answer = _hand_over(fullchain, privkey, offer_id)
        _last_at[0] = time.monotonic()
        if answer["reason"] in _FINAL:
            while len(_refused) >= _REMEMBER:
                del _refused[next(iter(_refused))]
            _refused[offer_id] = answer["reason"]
        return answer
    finally:
        _lock.release()
