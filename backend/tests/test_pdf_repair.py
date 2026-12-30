"""PDF viewers repair a damaged file index, so customers do not know their file has one."""
import io

import pytest
from pypdf import PdfReader, PdfWriter
from pypdf.generic import DictionaryObject, NameObject, TextStringObject

from app.db.models.document import Document
from app.db.models.security_state import StorageBudget
from app.services.storage_service import storage_service
from app.utils.crypto import compute_file_sha256
from tests.conftest import create_sample_pdf


def damaged(data):
    """Point the end marker at the wrong place, as some PDF export tools do."""
    start = data.rindex(b"startxref") + len(b"startxref")
    return data[:start] + b"\n7\n%%EOF\n"


def written(writer):
    out = io.BytesIO()
    writer.write(out)
    return out.getvalue()


def upload(client, data):
    return client.post("/api/documents/upload", files={"file": ("events.pdf", data, "application/pdf")})


def test_damaged_index_is_rebuilt_and_stored_clean(client, db_session):
    data = damaged(create_sample_pdf(3))
    with pytest.raises(Exception):
        PdfReader(io.BytesIO(data), strict=True)
    response = upload(client, data)
    assert response.status_code == 201, response.text
    document = db_session.query(Document).one()
    stored = storage_service.resolve_storage_key(document.storage_key)
    # The station reads this copy, so it must need no repair there.
    assert len(PdfReader(stored, strict=True).pages) == document.page_count == 3
    assert document.file_size == stored.stat().st_size
    assert document.sha256 == compute_file_sha256(str(stored))
    assert {b.bytes_used for b in db_session.query(StorageBudget)} == {document.file_size}


def test_healthy_pdf_is_stored_unchanged(client, db_session):
    data = create_sample_pdf(2)
    assert upload(client, data).status_code == 201
    stored = storage_service.resolve_storage_key(db_session.query(Document).one().storage_key)
    assert stored.read_bytes() == data


@pytest.mark.parametrize("kind", ["owner password", "open password", "script", "truncated"])
def test_repair_does_not_admit_refused_files(client, db_session, kind):
    writer = PdfWriter(clone_from=PdfReader(io.BytesIO(create_sample_pdf(3))))
    if kind == "script":
        writer.root_object[NameObject("/OpenAction")] = DictionaryObject({
            NameObject("/S"): NameObject("/JavaScript"), NameObject("/JS"): TextStringObject("app.alert(1)")})
    elif kind != "truncated":
        writer.encrypt("" if kind == "owner password" else "open", "owner")
    data = written(writer)
    data = data[:len(data) * 2 // 3] if kind == "truncated" else damaged(data)
    response = upload(client, data)
    assert response.status_code == 400 and "INVALID_FILE" in response.text, response.text
    assert db_session.query(Document).count() == 0
    assert {b.bytes_used for b in db_session.query(StorageBudget)} == {0}
