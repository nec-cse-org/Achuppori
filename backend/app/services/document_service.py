import asyncio
import os
import uuid
import tempfile
from pathlib import Path
from typing import Optional
from datetime import datetime, timezone
from fastapi import UploadFile, status
from sqlalchemy.orm import Session
from pypdf import PdfReader
from PIL import Image
from starlette.concurrency import run_in_threadpool

from app.config.settings import settings
from app.config.security import guest_owner
from app.db.models.document import Document, DocumentStatus
from app.utils.errors import AppException
from app.utils.crypto import compute_file_sha256
from app.utils.file_security import WORD_MIME_TYPE, validate_file_content, generate_safe_filename
from app.services.storage_budget import resize
from app.services.storage_service import storage_service


# Uploads wait for their turn here, on the event loop, so a queue holds no request
# threads or database connections. Cloudflare ends a request after 100 seconds.
_pdf_turns = asyncio.Semaphore(2)
_word_turns = asyncio.Semaphore(1)
_TURN_SECONDS = 45


async def _in_turn(turns, function, *args):
    try:
        await asyncio.wait_for(turns.acquire(), _TURN_SECONDS)
    except TimeoutError:
        raise AppException(429, "UPLOAD_BUSY", "Document processing is busy. Please try again shortly.")
    try:
        return await run_in_threadpool(function, *args)
    finally:
        turns.release()


class DocumentService:
    @staticmethod
    def inspect_and_count_pages(file_path: Path, mime_type: str) -> int:
        """Count the pages. A PDF with a damaged index is replaced by a rebuilt copy that passes."""
        from app.utils.parser_sandbox import ParserBusyError, run_parser
        path = Path(file_path)
        request = {'operation': 'inspect', 'path': path, 'mime': mime_type}
        try:
            try:
                return run_parser(request)['pages']
            except ParserBusyError:
                raise
            except ValueError:
                if mime_type != 'application/pdf':
                    raise
                run_parser({'operation': 'repair', 'path': path}, output=path)
                return run_parser(request)['pages']
        except ParserBusyError:
            raise AppException(429, "UPLOAD_BUSY", "Document processing is busy. Please try again shortly.")
        except (ValueError, TimeoutError):
            from app.utils.security_events import emit
            emit("parser_failed")
            raise AppException(400, 'INVALID_FILE', 'Document is invalid, contains active content, or exceeds processing limits.')

    @staticmethod
    def convert_word(file_path: Path) -> None:
        """Replace an uploaded Word document with its PDF."""
        from app.utils.parser_sandbox import ParserBusyError, convert_word
        try:
            convert_word(file_path, file_path)
        except ParserBusyError:
            raise AppException(429, "UPLOAD_BUSY", "Document processing is busy. Please try again shortly.")
        except ValueError:
            from app.utils.security_events import emit
            emit("parser_failed")
            raise AppException(400, "WORD_FAILED", "The Word file could not be converted.")

    @classmethod
    async def process_and_save_upload(cls, db, file, user_id=None, session_token=""):
        from app.services.storage_budget import reserve, release
        reservation = reserve(db, file.size, user_id, session_token)
        reservation_id = reservation.id
        try:
            return await cls._save_reserved_upload(db, file, user_id, session_token, reservation)
        except BaseException:
            db.rollback()
            from app.db.models.security_state import StorageReservation
            reservation = db.get(StorageReservation, reservation_id)
            if reservation and not db.get(Document, reservation.document_id):
                for key in (reservation.temp_key, reservation.storage_key):
                    if key:
                        storage_service.delete_file(key)
                release(db, reservation)
                db.commit()
            raise

    @classmethod
    async def _save_reserved_upload(
        cls,
        db: Session,
        file: UploadFile,
        user_id: Optional[int] = None,
        session_token: str = "",
        reservation=None
    ) -> Document:
        max_bytes = settings.MAX_UPLOAD_MB * 1024 * 1024
        temp_dir = storage_service.get_temp_dir()
        import shutil
        if shutil.disk_usage(temp_dir).free < max_bytes + 1024 * 1024 * 1024:
            raise AppException(503, 'STORAGE_FULL', 'Document storage is temporarily unavailable.')
        temp_file_path = storage_service.resolve_storage_key(reservation.temp_key)
        db.commit()  # Hold no database connection while the file is processed.

        original_filename = file.filename or "unknown_document"
        total_size = 0
        header_bytes = b""

        try:
            with open(temp_file_path, "wb") as f_out:
                # Read first chunk to inspect magic bytes
                first_chunk = await file.read(4096)
                if not first_chunk:
                    raise AppException(
                        status_code=status.HTTP_400_BAD_REQUEST,
                        error_code="INVALID_FILE",
                        message="Uploaded file is empty."
                    )
                header_bytes = first_chunk
                total_size += len(first_chunk)
                f_out.write(first_chunk)

                # Read remaining chunks while enforcing file size limit
                while chunk := await file.read(65536):
                    total_size += len(chunk)
                    if total_size > max_bytes:
                        raise AppException(
                            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                            error_code="FILE_TOO_LARGE",
                            message=f"File exceeds maximum upload size of {settings.MAX_UPLOAD_MB}MB."
                        )
                    f_out.write(chunk)
        except Exception as e:
            if temp_file_path.exists():
                temp_file_path.unlink()
            raise e

        # Uploads arrive in the container's small in-memory /tmp. Free that copy before waiting.
        await file.close()

        # Validation and parsing share cleanup so rejected files never remain on disk.
        try:
            validated_mime, extension = validate_file_content(
                header_bytes=header_bytes, filename=original_filename, content_type=file.content_type)
            converted = validated_mime == WORD_MIME_TYPE
            if converted:
                # Conversions differ slightly each time; the original identifies the file for order recovery.
                sha256_hash = compute_file_sha256(str(temp_file_path))
                await _in_turn(_word_turns, cls.convert_word, temp_file_path)
                original_filename = os.path.splitext(original_filename)[0] + ".pdf"
                validated_mime, extension = "application/pdf", ".pdf"
            pages = await _in_turn(_pdf_turns, cls.inspect_and_count_pages, temp_file_path, validated_mime)
        except Exception as e:
            if temp_file_path.exists():
                temp_file_path.unlink()
            raise e

        # The database keeps 255 characters. Shorten the name, not the extension.
        if len(original_filename) > 255:
            original_filename = os.path.splitext(original_filename)[0][:255 - len(extension)] + extension

        # A rebuilt PDF can differ slightly in size from the upload; one made from Word can differ freely.
        stored_size = temp_file_path.stat().st_size
        if stored_size > (max_bytes if converted else min(max_bytes, total_size + 1024 * 1024)):
            temp_file_path.unlink()
            raise AppException(400, 'INVALID_FILE', 'Document is invalid, contains active content, or exceeds processing limits.')

        if not converted:
            sha256_hash = compute_file_sha256(str(temp_file_path))

        # Generate unique storage details
        doc_id = reservation.document_id
        stored_filename = generate_safe_filename(extension)
        sub_folder = str(user_id) if user_id is not None else "public"
        storage_key = f"documents/{sub_folder}/{stored_filename}"

        reservation.storage_key = storage_key
        db.commit()

        # Atomically move temp file to user storage
        try:
            storage_service.save_file_atomically(temp_file_path, storage_key)
        except Exception as e:
            if temp_file_path.exists():
                temp_file_path.unlink()
            raise AppException(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                error_code="STORAGE_ERROR",
                message="Failed to persist file in storage."
            )

        # Save metadata to DB
        document = Document(
            id=doc_id,
            user_id=user_id,
            session_token=guest_owner(session_token) if user_id is None and session_token else None,
            original_filename=original_filename,
            stored_filename=stored_filename,
            storage_key=storage_key,
            mime_type=validated_mime,
            file_size=stored_size,
            sha256=sha256_hash,
            page_count=pages,
            status=DocumentStatus.ACTIVE,
            created_at=datetime.now(timezone.utc)
        )
        if total_size != reservation.amount:
            raise AppException(400, "UPLOAD_SIZE_CHANGED", "Upload size changed during processing.")
        if stored_size != total_size:
            resize(db, reservation, stored_size)
        db.add(document)
        reservation.state = "stored"
        db.commit()
        db.refresh(document)

        return document

document_service = DocumentService()
