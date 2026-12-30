from unittest.mock import MagicMock, Mock
import subprocess

import pytest

from app.config import config
from app.services import printer_health as health, jam_recovery as recovery
from app.services.backend_client import BackendClient
from app.services.cups_service import cups_service
from app.services.printer_problems import printer_problems, heartbeat_diagnostic


@pytest.fixture
def socket_queue(monkeypatch):
    monkeypatch.setattr(health, "_media_observations", {})
    monkeypatch.setattr(health, "reachable", lambda *args: True)
    monkeypatch.setattr(health, "resolve_target", lambda host, port: (None, None, None, None, (host, port)))
    monkeypatch.delenv("PRINTER_SNMP_ENABLED", raising=False)
    monkeypatch.delenv("RECOVERY_SMTP_HOST", raising=False)
    return {"device-uri": "socket://192.168.1.10:9100", "printer-state": 3,
            "printer-state-reasons": ["media-jam-error"], "printer-state-message": "Paper jam"}


@pytest.mark.parametrize("scheme", ["socket", "ipp", "ipps"])
def test_stale_jam_during_disconnect_and_reconnect(monkeypatch, socket_queue, scheme):
    from app.services.backend_client import job_journal
    from app.services.printer_problems import PrinterProblemService

    if scheme != "socket":
        socket_queue["device-uri"] = f"{scheme}://192.168.1.10/ipp/print"
    socket_queue["printer-state-reasons"] = ["media-jam-warning"]
    monkeypatch.setattr(config, "MOCK_CUPS", False)
    monkeypatch.setattr(cups_service, "mock_mode", False)
    monkeypatch.setattr(cups_service, "has_pycups", True)
    monkeypatch.setattr(cups_service, "cups", Mock())
    conn = cups_service.cups.Connection.return_value
    conn.getPrinters.return_value = {"Laser": socket_queue}
    conn.getPrinterAttributes.return_value = {}
    monkeypatch.setattr("app.services.printer_discovery.printer_discovery.scan", Mock(return_value=[]))
    online = Mock(return_value=True)
    probe = Mock(return_value=None)
    monkeypatch.setattr(health, "reachable", online)
    monkeypatch.setattr(health, "device_media_status", probe)
    monkeypatch.setattr("app.services.printer_problems.OFFLINE_AFTER_SECONDS", 0)  # A confirmed outage.
    tracker = recovery.JamRecovery(job_journal)

    def poll():
        row, = cups_service.get_detected_printers(force=True)
        tracker.annotate([row])
        return row["status"], row["diagnostic"]

    assert poll() == ("ERROR", "paper-jam; Paper jam")
    online.return_value = False
    probe.reset_mock()
    assert poll() == ("OFFLINE", "offline")
    assert PrinterProblemService().current()[0]["problems"][0]["key"] == "offline"
    probe.assert_not_called()
    # The pending jam survives an offline heartbeat and a service restart.
    tracker = recovery.JamRecovery(job_journal)
    with job_journal.connect() as db:
        assert db.execute("SELECT jammed FROM jam_state WHERE jammed=1").fetchone()
    online.return_value = True
    assert poll()[0] == "ERROR"
    probe.return_value = "ready"
    assert poll() == ("READY", "Paper path cleared")


def test_kiosk_and_heartbeat_recover_without_restart(monkeypatch, socket_queue):
    clock = Mock(return_value=1)
    monkeypatch.setattr(health, "time", Mock(monotonic=clock))
    monkeypatch.setattr(recovery, "time", Mock(monotonic=clock, time=clock))
    probe = Mock(side_effect=subprocess.TimeoutExpired("ipptool", 3))
    monkeypatch.setattr(health.subprocess, "run", probe)
    monkeypatch.setattr(config, "MOCK_CUPS", False)
    # Keep ippfind out of the shared subprocess mock when PyCUPS is installed.
    monkeypatch.setattr("app.services.printer_discovery.printer_discovery", Mock())
    def rows():
        return [dict(cups_printer_name="Laser", device_uri=socket_queue["device-uri"],
                     status=health.observe(socket_queue)[0], diagnostic=heartbeat_diagnostic(socket_queue))]
    monkeypatch.setattr(type(cups_service), "get_detected_printers", lambda self: rows())
    client = BackendClient()
    client.session = Mock()
    client.session.post.return_value.status_code = 200
    client.session.post.return_value.json.return_value = {"status": "OK"}
    def heartbeat():
        assert client.send_heartbeat()
        return client.session.post.call_args.kwargs["json"]["printers"][0]
    assert printer_problems(socket_queue)[0]["key"] == "paper_jam"
    assert heartbeat()["status"] == "ERROR"
    assert probe.call_count == 1
    clock.return_value = 6
    probe.side_effect = None
    probe.return_value.stdout = ("status-code = successful-ok\nprinter-state (enum) = idle\n"
                                 "printer-is-accepting-jobs (boolean) = true\n"
                                 "printer-state-reasons (keyword) = none\n")
    assert printer_problems(socket_queue) == []
    row = heartbeat()
    assert row["status"] == "READY" and row["diagnostic"] == "Paper path cleared"
    assert probe.call_count == 2
    clock.return_value = 310
    assert heartbeat()["diagnostic"] == ""
    socket_queue["printer-state"] = 5
    assert heartbeat()["status"] == "STOPPED"


@pytest.mark.parametrize("index,mask,state", [("2", "00 00", "READY"), ("3", "00", "ERROR"),
                                              ("2", "04 00", "ERROR"), ("2", "", "ERROR")])
def test_snmp_fallback(monkeypatch, socket_queue, index, mask, state):
    monkeypatch.setenv("PRINTER_SNMP_ENABLED", "true")
    table = ".1.3.6.1.2.1.25.3.5.1"
    result = f"{table}.1.2 = INTEGER: 3\n{table}.2.{index} = Hex-STRING: {mask}\n"
    run = Mock(side_effect=[FileNotFoundError(), Mock(returncode=0, stdout=result)])
    monkeypatch.setattr(health.subprocess, "run", run)
    assert health.observe(socket_queue)[0] == state
    assert "udp:192.168.1.10" in run.call_args.args[0]


def test_only_one_notification_per_device_recovery(monkeypatch):
    monkeypatch.setenv("RECOVERY_SMTP_HOST", "mail.invalid")
    worker = Mock()
    monkeypatch.setattr(recovery.threading, "Thread", worker)
    from app.services.backend_client import job_journal
    tracker = recovery.JamRecovery(job_journal)
    queue = dict(cups_printer_name="Laser", device_uri="socket://192.168.1.10:9100")
    fault = dict(queue, status="ERROR", diagnostic="paper-jam")
    ready = dict(queue, status="READY")
    tracker.annotate([ready])
    tracker.annotate([fault])
    tracker.annotate([fault])
    tracker.annotate([dict(ready, device_uri="socket://192.168.1.11:9100")])
    tracker = recovery.JamRecovery(job_journal)  # Simulate a Pi restart.
    tracker.annotate([dict(queue, status="STOPPED")])
    worker.assert_not_called()
    tracker.annotate([ready.copy()])
    tracker.annotate([ready.copy()])
    worker.return_value.start.assert_called_once()


def test_mail_uses_tls_without_agent_token(monkeypatch):
    smtp = MagicMock()
    monkeypatch.setattr(recovery.smtplib, "SMTP", smtp)
    monkeypatch.setenv("RECOVERY_SMTP_HOST", "mail.invalid")
    monkeypatch.setenv("RECOVERY_MAIL_FROM", "station@example.invalid")
    monkeypatch.setenv("RECOVERY_MAIL_TO", "admin@example.invalid")
    monkeypatch.delenv("RECOVERY_SMTP_USER", raising=False)
    recovery._send_notice("Laser")
    relay = smtp.return_value.__enter__.return_value
    relay.starttls.assert_called_once()
    relay.login.assert_not_called()
    assert "Laser" in relay.send_message.call_args.args[0].get_content()


def test_forced_check_detects_second_jam_inside_cache(monkeypatch, socket_queue):
    probe = Mock(side_effect=["ready", None, "ready"])
    monkeypatch.setattr(health, "_probe_media", probe)
    assert health.observe(socket_queue)[0] == "READY"
    assert health.observe(socket_queue, force=True)[0] == "ERROR"
    assert health.observe(socket_queue, force=True)[0] == "READY"
    assert probe.call_count == 3


def test_restart_retries_failed_notice_once(monkeypatch):
    from app.services.backend_client import job_journal
    monkeypatch.setenv("RECOVERY_SMTP_HOST", "mail.invalid")
    send = Mock(side_effect=[False, True])
    monkeypatch.setattr(recovery, "_send_notice", send)
    clock = Mock(return_value=100)
    monkeypatch.setattr(recovery, "time", Mock(time=clock, monotonic=clock))
    row = dict(cups_printer_name="Desk", device_uri="usb://device")
    tracker = recovery.JamRecovery(job_journal)
    tracker.annotate([dict(row, status="ERROR", diagnostic="paper-jam")])
    tracker.annotate([dict(row, status="READY")])
    tracker._worker.join(2)
    tracker = recovery.JamRecovery(job_journal)
    tracker.annotate([dict(row, status="READY")])
    assert send.call_count == 1
    clock.return_value = 161
    tracker.annotate([dict(row, status="READY")])
    tracker._worker.join(2)
    tracker.annotate([dict(row, status="READY")])
    assert send.call_count == 2
    with job_journal.connect() as db:
        assert not db.execute("SELECT * FROM jam_state").fetchall()


def test_background_heartbeat_cannot_overtake_forced_refresh(monkeypatch):
    client = BackendClient()
    scan = Mock()
    monkeypatch.setattr(type(cups_service), "get_detected_printers", scan)
    with client._heartbeat_lock:
        assert not client.send_heartbeat()
    scan.assert_not_called()
