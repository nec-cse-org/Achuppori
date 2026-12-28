"""Physical device observations, bounded separately from CUPS queue state."""
import os
import re
import socket
import subprocess
import threading
import time
from urllib.parse import urlsplit, urlunsplit

from app.services.printer_security import validate_uri, resolve_target

_cache = {}
_lock = threading.Lock()


def reachable(uri, force=False):
    parts = urlsplit(str(uri or ''))
    if parts.scheme not in ('ipp', 'ipps', 'socket', 'lpd'):
        return None
    try:
        host, port = validate_uri(uri)
        if not host:
            return False
    except ValueError:
        return False
    now = time.monotonic()
    with _lock:
        previous = _cache.get(uri)
        if not force and previous and now - previous[0] < 5:
            return previous[1]
    try:
        family, kind, protocol, _, address = resolve_target(host, port)
        with socket.socket(family, kind, protocol) as connection:
            connection.settimeout(1.5)
            connection.connect(address)
            result = True
    except (OSError, ValueError):
        result = False
    with _lock:
        if len(_cache) >= 128:
            _cache.clear()
        _cache[uri] = (now, result)
        if not result:
            # Reconnecting must not reuse a pre-disconnect ready reading.
            _media_observations.pop(uri, None)
    return result


_media_observations = {}


# Serialize only probes for the same device. The kiosk and heartbeat poll concurrently.
_probe_locks = [threading.Lock() for _ in range(16)]


def _snmp_ready(address):
    """Optional Net-SNMP fallback. Credentials belong in the service user's snmp.conf."""
    if os.getenv("PRINTER_SNMP_ENABLED", "").lower() != "true":
        return False
    # RFC 2790 hrPrinterStatus and hrPrinterDetectedErrorState. Indices vary by model.
    table = ".1.3.6.1.2.1.25.3.5.1"
    target = f"udp6:[{address}]" if ":" in address else f"udp:{address}"
    reply = subprocess.run(
        ["snmpgetnext", "-t", "1", "-r", "0", "-Onex", target, table + ".1", table + ".2"],
        capture_output=True, text=True, errors="replace", timeout=2,
    )
    if reply.returncode:
        return False
    # Require a matching device index, idle/printing state and an explicit zero fault mask.
    return bool(re.fullmatch(
        re.escape(table) + r"\.1\.(\d+) = INTEGER: [34]\s+" +
        re.escape(table) + r"\.2\.\1 = Hex-STRING: 00(?: 00)*", reply.stdout.strip()))


def _probe_media(uri):
    host, port = validate_uri(uri)
    parts = urlsplit(uri)
    scheme, path = parts.scheme, parts.path
    if scheme == "socket":
        # Printing remains on 9100. Never send IPP requests to the raw print port.
        scheme, port, path = "ipp", 631, "/ipp/print"
    address = resolve_target(host, port)[4][0]
    literal = f"[{address}]" if ":" in address else address
    probe_uri = urlunsplit((scheme, f"{literal}:{port}", path, "", ""))
    try:
        probe = subprocess.run(
            ["ipptool", "-V", "1.0", "-T", "2", "-tv", probe_uri,
             "/usr/share/cups/ipptool/get-printer-attributes.test"],
            capture_output=True, text=True, errors="replace", timeout=3,
        )
        output = probe.stdout
    except (OSError, subprocess.TimeoutExpired):
        output = ""
    # Older firmware can fail optional assertions while returning valid IPP attributes.
    attrs = dict(re.findall(r"^\s*(printer-state(?:-reasons|-message)?|printer-is-accepting-jobs)"
                            r"\s+\([^)]*\) = ([^\r\n]+)", output, re.MULTILINE))
    if attrs:
        if (re.search(r"status-code = successful-ok(?:\s|$)", output)
                and attrs.get("printer-state-reasons") == "none"
                and attrs.get("printer-state") in ("idle", "processing")
                and attrs.get("printer-is-accepting-jobs") == "true"
                and "jam" not in attrs.get("printer-state-message", "").lower()):
            return "ready"
        # A contradictory or incomplete device report never clears a fault.
        return None
    if parts.scheme == "socket" and _snmp_ready(address):
        return "ready"
    return None


def device_media_status(uri, force=False):
    """Recheck a stale CUPS fault without restarting CUPS or reprinting jobs."""
    if not isinstance(uri, str) or not uri.startswith(("ipp://", "ipps://", "socket://")):
        return None
    with _probe_locks[hash(uri) % len(_probe_locks)]:
        with _lock:
            cached = _media_observations.get(uri)
            if not force and cached and time.monotonic() - cached[0] < 4:
                return cached[1]
        try:
            result = _probe_media(uri)
        except (OSError, ValueError, subprocess.TimeoutExpired):
            result = None
        with _lock:
            if len(_media_observations) >= 128:
                _media_observations.clear()
            _media_observations[uri] = (time.monotonic(), result)
        return result


def observe(info, force=False, problems=None):
    from app.services.printer_problems import printer_problems
    if problems is None:
        problems = printer_problems(info, force=force)
    for problem in problems:
        if problem["severity"] == "error":
            if problem["key"] == "offline":
                return 'OFFLINE', 'Printer offline. Reconnect or turn on the printer.'
            state = {"out_of_paper": "OUT_OF_PAPER", "paused": "STOPPED"}.get(problem["key"], "ERROR")
            return state, problem["label"]
    return ("BUSY" if info.get("printer-state") == 4 else "READY"), None


def queue_attributes(connection, name, summary):
    """CUPS may expose supply levels only through the per-queue request."""
    try:
        details = connection.getPrinterAttributes(name)
    except Exception:
        details = None
    return {**summary, **details} if isinstance(details, dict) else summary
