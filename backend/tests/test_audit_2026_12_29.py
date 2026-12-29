"""Faults found in the end-to-end audit of 29 December 2026."""
import io
import sys
import threading
from datetime import datetime, timedelta, timezone

import pytest
from PIL import Image
from pypdf import PdfReader, PdfWriter
from pypdf.generic import ArrayObject, DictionaryObject, NameObject, NumberObject, TextStringObject

from app.db.models.audit_log import AuditLog
from app.db.models.document import Document
from app.db.models.order import Order, OrderStatus
from app.db.models.print_job import PrintJob, PrintJobStatus
from app.db.models.print_server import PrintServer
from app.db.models.refund import Refund
from app.services.job_service import JobService
from app.utils import parser_sandbox
from app.utils.document_inspector import inspect, process
from tests.conftest import create_sample_pdf
from tests.test_audit_and_retry import admin_token, admin_user  # noqa: F401
from tests.test_print_rules_2026_12_05 import AGENT, printing_job

PDF = "application/pdf"


@pytest.fixture(autouse=True)
def keep_worker_limits_out_of_pytest(monkeypatch):
    """inspect() caps its own process, which here is pytest itself. The real worker keeps its caps."""
    if sys.platform != "win32":
        import resource
        monkeypatch.setattr(resource, "setrlimit", lambda *args: None)


def tagged_pdf(path, tags, extra=None):
    """A PDF whose accessibility tag tree is larger than the structure limit."""
    writer = PdfWriter()
    writer.add_blank_page(595, 842)
    kids = ArrayObject(DictionaryObject({NameObject("/K"): NumberObject(i)}) for i in range(tags))
    tree = writer._add_object(DictionaryObject({NameObject("/K"): kids}))
    writer._root_object[NameObject("/StructTreeRoot")] = tree
    if extra:
        writer._root_object[NameObject("/Extra")] = writer._add_object(extra)
    writer.write(path)


def test_accessibility_tags_do_not_reject_a_long_document(tmp_path):
    tagged_pdf(tmp_path / "tagged.pdf", 210000)
    assert inspect(tmp_path / "tagged.pdf", PDF) == 1


def test_structure_limit_and_active_content_still_reject(tmp_path):
    many = ArrayObject(ArrayObject(ArrayObject() for _ in range(70000)) for _ in range(3))
    tagged_pdf(tmp_path / "bomb.pdf", 1, many)
    with pytest.raises(ValueError, match="processing limit"):
        inspect(tmp_path / "bomb.pdf", PDF)
    script = DictionaryObject({NameObject("/S"): NameObject("/JavaScript"), NameObject("/JS"): TextStringObject("x")})
    tagged_pdf(tmp_path / "script.pdf", 1, script)
    with pytest.raises(ValueError, match="active content"):
        inspect(tmp_path / "script.pdf", PDF)


@pytest.mark.parametrize("size,fmt,options,accepted", [
    ((8192, 6144), "JPEG", {}, True), ((8400, 6200), "JPEG", {}, False),
    ((5712, 4284), "JPEG", {"progressive": True}, True), ((8192, 6144), "JPEG", {"progressive": True}, False),
    ((4000, 4000), "PNG", {}, True), ((4100, 4000), "PNG", {}, False)])
def test_phone_photo_sizes(tmp_path, size, fmt, options, accepted):
    path = tmp_path / ("photo." + fmt.lower())
    Image.new("L", size, 200).save(path, format=fmt, **options)
    if not accepted:
        with pytest.raises(ValueError, match="megapixel"):
            inspect(path, "image/" + fmt.lower())
        return
    assert inspect(path, "image/" + fmt.lower()) == 1
    if fmt == "JPEG":
        assert process({"operation": "prepare", "path": str(path), "settings": {}, "output": str(tmp_path / "o.pdf")}) == 1


@pytest.mark.parametrize("settings,copied", [
    ({}, True), ({"items": [{}], "orientation": "landscape"}, True), ({"orientation": "landscape"}, False),
    ({"pageRange": "1-2"}, False), ({"pageRange": "1-3"}, True)])
def test_unchanged_pdf_is_not_rewritten(tmp_path, settings, copied):
    source, output = tmp_path / "a.pdf", tmp_path / "b.pdf"
    writer = PdfWriter()
    for _ in range(3):
        writer.add_blank_page(595, 842)
    writer.write(source)
    pages = process({"operation": "prepare", "path": str(source), "settings": settings, "output": str(output)})
    assert pages == len(PdfReader(output).pages) == (2 if settings.get("pageRange") == "1-2" else 3)
    assert (output.read_bytes() == source.read_bytes()) is copied


def test_document_work_waits_for_a_slot_and_thumbnails_cannot_block_it(monkeypatch):
    monkeypatch.setattr(parser_sandbox, "_slots", threading.BoundedSemaphore(1))
    monkeypatch.setattr(parser_sandbox, "_preview_waiters", threading.BoundedSemaphore(1))
    parser_sandbox._preview_waiters.acquire()
    parser_sandbox._acquire_slot("inspect")
    threading.Timer(0.2, parser_sandbox._slots.release).start()
    parser_sandbox._acquire_slot("merge")
    monkeypatch.setattr(parser_sandbox, "_DOCUMENT_WAIT_SECONDS", 0.05)
    with pytest.raises(parser_sandbox.ParserBusyError):
        parser_sandbox._acquire_slot("inspect")
    # A timed-out request gives its waiting place back.
    parser_sandbox._slots.release()
    parser_sandbox._acquire_slot("inspect")


def upload(client, name="a.pdf"):
    return client.post("/api/documents/upload", files={"file": (name, create_sample_pdf(1), PDF)})


def test_busy_server_is_not_reported_as_a_bad_file(client, test_print_server, monkeypatch):
    documents = [upload(client).json()["documentId"] for _ in range(2)]

    def busy(*args, **kwargs):
        raise parser_sandbox.ParserBusyError("busy")

    monkeypatch.setattr(parser_sandbox, "run_parser", busy)
    order = client.post("/api/orders", json={"printServerId": test_print_server.id, "items": [
        {"documentId": d, "settings": {}} for d in documents]})
    for response in (upload(client), order):
        assert (response.status_code, response.json()["error"]) == (429, "UPLOAD_BUSY")


def test_long_file_name_keeps_its_extension(client, db_session):
    name = db_session.get(Document, upload(client, "n" * 400 + ".pdf").json()["documentId"]).original_filename
    assert len(name) == 255 and name.endswith("n.pdf")


def test_station_never_receives_the_customer_email(client, test_print_server, gateway, db_session):
    order_id, job = printing_job(client, gateway, test_print_server, 1)
    assert db_session.get(Order, order_id).print_settings["notification_email"]
    db_session.get(PrintJob, job).status = PrintJobStatus.RELEASED
    db_session.commit()
    body = client.get("/api/agent/jobs", headers=AGENT)
    assert job in body.text and "@" not in body.text


def test_long_printer_error_still_refunds(client, test_print_server, gateway, db_session):
    order_id, job = printing_job(client, gateway, test_print_server, 1)
    response = client.post(f"/api/agent/jobs/{job}/status", headers=AGENT, json={
        "status": "FAILED", "errorCode": "CUPS_SUBMISSION_FAILED", "message": "x" * 600})
    assert response.status_code == 200
    assert len(db_session.query(Refund).filter_by(order_id=order_id).one().reason) == 255


def test_customer_cancel_reason_is_bounded(client, test_print_server, gateway, db_session):
    from tests.test_non_expiring_order_codes import paid_order
    order_id = paid_order(client, test_print_server, gateway)
    assert client.post(f"/api/orders/{order_id}/cancel", json={"reason": ["y" * 900]}).status_code == 200
    assert len(db_session.query(Refund).filter_by(order_id=order_id).one().reason) == 255


def test_two_sided_copies_count_blank_backs():
    order = Order(amount=6, total_pages=3, copies=2, print_settings={"output_pages": 6, "sides": "two-sided-long-edge"})
    # The printer produces 1 2 | 3 blank | 1 2 | 3 blank.
    assert [JobService.billable_progress(order, n)[0] for n in range(9)] == [0, 1, 2, 3, 3, 4, 5, 6, 6]
    order.print_settings = {"output_pages": 6, "sides": "one-sided"}
    assert JobService.billable_progress(order, 6) == (6, 6)


def uncertain(client, gateway, station, code="STATUS_UNKNOWN"):
    order_id, job = printing_job(client, gateway, station, 1)
    client.post(f"/api/agent/jobs/{job}/status", headers=AGENT,
                json={"status": "PRINTING", "cupsJobId": "9", "errorCode": code})
    return order_id, job


@pytest.mark.parametrize("printed", [True, False])
def test_staff_settle_an_unconfirmed_print(client, test_print_server, gateway, db_session, admin_token, printed):  # noqa: F811
    admin = {"Authorization": f"Bearer {admin_token}"}
    order_id, job = uncertain(client, gateway, test_print_server)
    assert client.get(f"/api/reports/jobs/{job}", headers=admin).json()["needs_decision"] is True
    url = f"/api/admin/jobs/{job}/resolve"
    assert client.post(url, json={"printed": printed}).status_code in (401, 403)
    assert client.post(url, headers=admin, json={"printed": "yes"}).status_code == 422
    assert client.post(url, headers=admin, json={"printed": printed}).status_code == 200
    db_session.expire_all()
    order = db_session.get(Order, order_id)
    assert order.status == (OrderStatus.COMPLETED if printed else OrderStatus.FAILED)
    refund = db_session.query(Refund).filter_by(order_id=order_id).first()
    assert (refund is None) if printed else (refund.amount == order.amount)
    assert db_session.query(AuditLog).filter_by(action="UNCONFIRMED_PRINT_RESOLVED", entity_id=job).count() == 1
    # A second click changes nothing, and a late station report cannot reopen the order.
    assert client.post(url, headers=admin, json={"printed": not printed}).status_code == 409
    late = client.post(f"/api/agent/jobs/{job}/status", headers=AGENT,
                       json={"status": "PRINTING", "cupsJobId": "9", "errorCode": "STATUS_UNKNOWN"})
    assert (late.status_code, late.json()["error"]) == (400, "INVALID_STATE")


def test_healthy_print_cannot_be_settled_unless_its_station_is_gone(client, test_print_server, gateway, db_session, admin_token):  # noqa: F811
    admin = {"Authorization": f"Bearer {admin_token}"}
    _, job = printing_job(client, gateway, test_print_server, 1)
    station = db_session.get(PrintServer, test_print_server.id)
    station.last_heartbeat = datetime.now(timezone.utc)
    db_session.commit()
    url = f"/api/admin/jobs/{job}/resolve"
    assert client.post(url, headers=admin, json={"printed": False}).status_code == 409
    station.last_heartbeat = datetime.now(timezone.utc) - timedelta(hours=1)
    db_session.commit()
    assert client.post(url, headers=admin, json={"printed": False}).status_code == 200
