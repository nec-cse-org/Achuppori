"""Faults that appear only when many students arrive together (found 2026-12-31)."""
import asyncio
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone

import pytest

from app.config.security import hash_token
from app.db.models.audit_log import AuditLog
from app.db.models.email_notification import EmailNotification
from app.db.models.security_state import SecurityCounter
from app.db.models.user import User, UserRole
from app.services import document_service as uploads
from app.services.admin_service import AdminService
from app.services.notification_service import queue_silent_stations
from app.utils import parser_sandbox
from app.utils.crypto import decrypt_value
from app.utils.errors import AppException
from app.utils.rate_limit import RateLimiter
from tests.conftest import create_sample_pdf


def test_document_processing_holds_no_database_connection(client, db_session, monkeypatch):
    held = []
    real = parser_sandbox.run_parser

    def watch(*args, **kwargs):
        held.append(db_session.in_transaction())
        return real(*args, **kwargs)

    monkeypatch.setattr(parser_sandbox, "run_parser", watch)
    uploaded = client.post("/api/documents/upload",
                           files={"file": ("notes.pdf", create_sample_pdf(2), "application/pdf")})
    assert uploaded.status_code == 201
    assert client.get(f"/api/documents/{uploaded.json()['documentId']}/preview").status_code == 200
    assert held == [False, False]


def test_a_queue_of_uploads_waits_instead_of_failing(monkeypatch):
    running = peak = 0

    def work():
        nonlocal running, peak
        running += 1
        peak = max(peak, running)
        time.sleep(0.02)
        running -= 1
        return True

    async def rush(count):
        turns = asyncio.Semaphore(2)
        return await asyncio.gather(*(uploads._in_turn(turns, work) for _ in range(count)))

    assert all(asyncio.run(rush(30)))
    assert peak <= 2

    async def too_long():
        await uploads._in_turn(asyncio.Semaphore(0), work)

    monkeypatch.setattr(uploads, "_TURN_SECONDS", 0.01)
    with pytest.raises(AppException) as error:
        asyncio.run(too_long())
    assert error.value.error_code == "UPLOAD_BUSY"


def test_expired_counter_is_reused_in_place(db_session):
    limiter, key = RateLimiter(), ("launch", "one")
    limiter.check(key, 1, 60, db=db_session)
    with pytest.raises(AppException):
        limiter.check(key, 1, 60, db=db_session)
    row = db_session.get(SecurityCounter, hash_token(repr(key)))
    row.expires_at = datetime.now(timezone.utc) - timedelta(seconds=1)
    db_session.commit()
    limiter.check(key, 1, 60, db=db_session)
    db_session.expire_all()
    assert row.count == 1
    assert row.expires_at.replace(tzinfo=timezone.utc) > datetime.now(timezone.utc)


def test_mysql_connections_suit_the_request_threads():
    code = ("from app.config.database import engine;"
            "print(engine.pool.size() + engine.pool._max_overflow, engine.dialect._on_connect_isolation_level)")
    env = {**os.environ, "DATABASE_URL": "mysql+pymysql://user@127.0.0.1:1/unused"}
    result = subprocess.run([sys.executable, "-c", code], env=env, capture_output=True, text=True, timeout=60)
    total, isolation = result.stdout.strip().split(" ", 1)
    assert 40 < int(total) <= 100
    assert isolation == "READ COMMITTED"


def test_roster_conflict_fails_only_its_own_row(db_session, monkeypatch):
    from app.services import admin_service
    hashes = []
    monkeypatch.setattr(admin_service, "hash_password", lambda value: hashes.append(value) or "hash")
    admin = User(email="roster@nec.edu.in", role=UserRole.ADMIN, is_active=True)
    db_session.add(admin)
    db_session.commit()
    rows = ["Roll Number,Full Name,Email", "R1,One,ONE@nec.edu.in", "R2,Two,two@nec.edu.in",
            "R1,Two,two@nec.edu.in", "R2,Two Again,two@nec.edu.in"]
    result = AdminService.import_roster("\n".join(rows).encode(), "roster.csv", db_session, admin)
    assert (result.created, result.updated, result.failed) == (2, 1, 1)
    assert result.errors[0].startswith("Row 4")
    assert db_session.query(User).filter_by(email="one@nec.edu.in").one().roll_number == "R1"
    assert len(hashes) == 1


def test_silent_station_is_reported_once_per_outage(db_session, test_print_server):
    noon = datetime(2026, 12, 28, 6, 30, tzinfo=timezone.utc)  # Monday, 12:00 IST

    def silent_for(minutes, now=noon):
        test_print_server.last_heartbeat = (now - timedelta(minutes=minutes)).replace(tzinfo=None)
        db_session.commit()
        queue_silent_stations(db_session, now)
        return db_session.query(EmailNotification).count()

    assert silent_for(5) == 0
    assert silent_for(60, noon + timedelta(hours=9)) == 0  # 21:00, switched off for the night
    assert silent_for(60, noon - timedelta(days=1)) == 0  # Sunday
    assert silent_for(15) == 1
    queue_silent_stations(db_session, noon + timedelta(hours=1))
    assert db_session.query(EmailNotification).count() == 1
    fields = json.loads(decrypt_value(db_session.query(EmailNotification).one().payload))["agent_incident"]
    assert fields["Station"] == test_print_server.name

    # It reconnects, then stops again later: a new outage.
    alert = db_session.query(AuditLog).filter_by(action="STATION_SILENT").one()
    alert.created_at = noon.replace(tzinfo=None)
    from app.services.offline_alerts import observe_agent, RECOVERY
    reconnect = noon + timedelta(hours=2)
    observe_agent(test_print_server, reconnect)
    test_print_server.last_heartbeat = reconnect.replace(tzinfo=None)
    observe_agent(test_print_server, reconnect + RECOVERY)
    assert silent_for(15, noon + timedelta(hours=3)) == 2


def test_an_abandoned_code_delivery_can_be_retried(client, db_session, isolate_email_delivery):
    key = hash_token("otp-delivery:new@nec.edu.in")
    db_session.add(SecurityCounter(key=key, count=1, expires_at=datetime.now(timezone.utc) + timedelta(minutes=1)))
    db_session.commit()
    request = {"email": "new@nec.edu.in", "purpose": "signup"}
    assert client.post("/api/auth/send-otp", json=request).status_code == 429
    db_session.get(SecurityCounter, key).expires_at = datetime.now(timezone.utc) - timedelta(seconds=1)
    db_session.commit()
    assert client.post("/api/auth/send-otp", json=request).status_code == 200
    assert "new@nec.edu.in" in isolate_email_delivery
