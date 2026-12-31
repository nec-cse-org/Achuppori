"""Persist one alert per outage, independently of email delivery retries."""
from datetime import timedelta, timezone

from sqlalchemy import update

from app.config.settings import settings
from app.db.models.print_server import PrintServerStatus
from app.db.models.printer import Printer
from app.services.notification_service import queue_printer_incident

RECOVERY = timedelta(seconds=30)
MUTED = (PrintServerStatus.DISABLED, PrintServerStatus.MAINTENANCE)


def _healthy(device, previous_seen, now):
    if device.outage_started_at is None:
        return
    # One good report, or two separated by a timeout, cannot prove recovery.
    cutoff = now - timedelta(seconds=settings.HEARTBEAT_TIMEOUT_SECONDS)
    if (device.recovery_since is None or previous_seen is None
            or previous_seen.replace(tzinfo=timezone.utc) < cutoff):
        device.recovery_since = now
    elif now - device.recovery_since.replace(tzinfo=timezone.utc) >= RECOVERY:
        device.outage_started_at = device.recovery_since = None


def observe_agent(server, now):
    if server.is_enabled and server.status not in MUTED:
        _healthy(server, server.last_heartbeat, now)


def observe_printer(db, printer, server, previous_seen, now):
    if (not server.is_enabled or server.status in MUTED or server.outage_started_at
            or not printer.is_enabled or not printer.is_active):
        printer.recovery_since = None
        return
    if printer.printer_status in ("READY", "BUSY"):
        _healthy(printer, previous_seen, now)
        return
    printer.recovery_since = None
    if printer.printer_status not in ("OFFLINE", "ERROR", "OUT_OF_PAPER", "STOPPED"):
        return
    # Only the transaction that opens the incident may enqueue its email.
    if printer.outage_started_at is None:
        opened = db.execute(update(Printer).where(
            Printer.id == printer.id, Printer.outage_started_at.is_(None)
        ).values(outage_started_at=now))
        if opened.rowcount == 1:
            queue_printer_incident(db, printer, server, now)
