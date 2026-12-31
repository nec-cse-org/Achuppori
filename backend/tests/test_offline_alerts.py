from datetime import datetime, timedelta, timezone
from unittest.mock import Mock

import pytest

from app.config.settings import settings
from app.db.models.email_notification import EmailNotification
from app.db.models.print_server import PrintServerStatus
from app.db.models.printer import Printer
from app.services.email_service import EmailService
from app.services.notification_service import deliver_notifications, queue_silent_stations
from app.services.offline_alerts import observe_printer, RECOVERY
from tests.test_department_print_flow import AGENT


NOON = datetime(2026, 12, 28, 6, 30, tzinfo=timezone.utc)  # Monday, 12:00 IST


@pytest.fixture
def report(client, test_print_server, db_session):
    queues = [p.cups_printer_name for p in db_session.query(Printer).order_by(Printer.id)]

    def heartbeat(status):
        printers = [{"cups_printer_name": queues[0], "status": status},
                    {"cups_printer_name": queues[1], "status": "READY"}]
        assert client.post("/api/agent/heartbeat", headers=AGENT, json={"printers": printers}).status_code == 200
    return heartbeat


def test_printer_outage_survives_delivery_and_reload(report, db_session, monkeypatch):
    send = Mock(return_value=True)
    monkeypatch.setattr(settings, "REPORT_SYSADMIN_EMAIL", "staff@example.invalid")
    monkeypatch.setattr(EmailService, "_dispatch_smtp", send)
    report("OFFLINE")
    assert deliver_notifications(db_session)
    assert send.call_count == 1
    db_session.expunge_all()
    for state in ("OFFLINE", "UNKNOWN", "ERROR", "READY", "STOPPED", "OFFLINE"):
        report(state)
    assert db_session.query(EmailNotification).count() == 0
    report("READY")
    printer = db_session.query(Printer).order_by(Printer.id).first()
    printer.recovery_since -= RECOVERY
    db_session.commit()
    report("BUSY")
    report("OFFLINE")
    assert db_session.query(EmailNotification).count() == 1


def test_stale_heartbeat_cannot_queue_second_alert(report, db_session, test_print_server):
    # Both callers read the healthy row before the first transaction commits.
    stale = db_session.query(Printer).order_by(Printer.id).first()
    db_session.expunge(stale)
    report("OFFLINE")
    stale.printer_status = "ERROR"
    observe_printer(db_session, stale, test_print_server, stale.last_seen, datetime.now(timezone.utc))
    db_session.commit()
    assert db_session.query(EmailNotification).count() == 1


def test_agent_timeout_retry_and_recovery(report, db_session, test_print_server, monkeypatch):
    send = Mock(side_effect=[False, True])
    monkeypatch.setattr(settings, "REPORT_SYSADMIN_EMAIL", "staff@example.invalid")
    monkeypatch.setattr(EmailService, "_dispatch_smtp", send)
    server = test_print_server

    now = datetime.now(timezone.utc)
    monday = (now + timedelta(days=14 - now.weekday())).replace(hour=6, minute=30)
    server.status = PrintServerStatus.OFFLINE
    db_session.commit()
    queue_silent_stations(db_session, monday)
    # Simulated station time can be later than the test machine clock.
    db_session.query(EmailNotification).one().available_at = datetime.now(timezone.utc).replace(tzinfo=None)
    db_session.commit()
    assert not deliver_notifications(db_session)
    queue_silent_stations(db_session, monday)
    item = db_session.query(EmailNotification).one()
    assert item.attempts == 1
    item.available_at -= timedelta(minutes=2)
    db_session.commit()
    assert deliver_notifications(db_session)
    assert send.call_args.args[1] == "Achuppori agent alert: OFFLINE"
    report("OFFLINE")
    queue_silent_stations(db_session, monday)
    assert db_session.query(EmailNotification).count() == 0
    report("READY")
    server.recovery_since -= RECOVERY
    db_session.commit()
    report("READY")
    queue_silent_stations(db_session, monday)
    assert db_session.query(EmailNotification).count() == 1


def test_ignore_unpaired_and_muted_stations(db_session, test_print_server):
    server = test_print_server
    server.last_heartbeat = None
    db_session.commit()
    queue_silent_stations(db_session, NOON)
    server.last_heartbeat = NOON - timedelta(hours=1)
    for status in (PrintServerStatus.MAINTENANCE, PrintServerStatus.DISABLED):
        server.status = status
        db_session.commit()
        queue_silent_stations(db_session, NOON)
    assert db_session.query(EmailNotification).count() == 0
