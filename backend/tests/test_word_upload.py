"""Word files are converted to PDF on the server. parser_selftest runs the real converter in the release image."""
import hashlib
import shutil
import zipfile

import pytest

from app.db.models.document import Document
from app.utils import parser_sandbox
from app.utils.file_security import WORD_MIME_TYPE
from app.utils.parser_selftest import write_word
from app.utils.word_converter import check
from tests.conftest import create_sample_pdf


def upload(client, path, name="notes.docx"):
    return client.post("/api/documents/upload", files={"file": (name, path.read_bytes(), WORD_MIME_TYPE)})


@pytest.fixture
def word(tmp_path):
    path = tmp_path / "notes.docx"
    write_word(path, "Hello")
    return path


def test_word_upload_is_stored_as_its_pdf(client, db_session, word, monkeypatch, tmp_path):
    pdf = tmp_path / "converted.pdf"
    pdf.write_bytes(create_sample_pdf(3))
    monkeypatch.setattr(parser_sandbox, "convert_word", lambda source, output: shutil.copyfile(pdf, output))
    response = upload(client, word, "Lab.Notes.DOCX")
    assert response.status_code == 201, response.text
    assert response.json()["originalFilename"] == "Lab.Notes.pdf" and response.json()["pages"] == 3
    stored = db_session.get(Document, response.json()["documentId"])
    assert stored.mime_type == "application/pdf" and stored.file_size == pdf.stat().st_size
    # Order recovery asks for the same file again, and two conversions of it are never byte-identical.
    assert stored.sha256 == hashlib.sha256(word.read_bytes()).hexdigest()


@pytest.mark.parametrize("error,status,code", [
    (ValueError("failed"), 400, "WORD_FAILED"), (parser_sandbox.ParserBusyError("busy"), 429, "UPLOAD_BUSY")])
def test_failed_conversion_stores_nothing(client, db_session, word, monkeypatch, error, status, code):
    def fail(source, output):
        raise error
    monkeypatch.setattr(parser_sandbox, "convert_word", fail)
    response = upload(client, word)
    assert response.status_code == status and response.json()["error"] == code
    assert db_session.query(Document).count() == 0


def test_other_zip_files_are_still_refused(client, word):
    assert upload(client, word, "notes.zip").status_code == 400
    assert upload(client, word, "notes.pdf").status_code == 400


def test_worker_refuses_macros_other_archives_and_bombs(word, tmp_path):
    check(word)
    with zipfile.ZipFile(word, "a") as archive:
        archive.writestr("word/vbaProject.bin", b"x")
    with pytest.raises(ValueError, match="macros"):
        check(word)
    other = tmp_path / "other.docx"
    with zipfile.ZipFile(other, "w") as archive:
        archive.writestr("a.txt", b"x")
    with pytest.raises(ValueError, match="Not a Word"):
        check(other)
    write_word(other, "Hello")
    with zipfile.ZipFile(other, "a", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("word/big.xml", bytes(201 * 1024 * 1024))
    with pytest.raises(ValueError, match="limit"):
        check(other)
