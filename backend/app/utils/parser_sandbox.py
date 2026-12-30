"""Disposable parser launcher with a private workspace and a bounded result channel."""
import json
import os
import shutil
import subprocess
import sys
import stat
import tempfile
import threading
import time
from pathlib import Path

_slots = threading.BoundedSemaphore(2)
_preview_waiters = threading.BoundedSemaphore(8)
_PREVIEW_WAIT_SECONDS = 8
_document_waiters = threading.BoundedSemaphore(8)
_DOCUMENT_WAIT_SECONDS = 20
MAX_OUTPUT = 100 * 1024 * 1024
_word_slot = threading.BoundedSemaphore(1)
_WORD_SECONDS = 60
_WORD_RESTART = 81


class ParserBusyError(ValueError):
    """No parser slot could be acquired within the operation's wait budget."""


def _acquire_slot(operation):
    if _slots.acquire(blocking=False):
        return
    # Several people upload at once and a document list requests several thumbnails.
    # Bound both the wait and the number of waiting requests while keeping two parser
    # workers. Thumbnails have their own places so they never crowd out uploads.
    preview = operation == 'preview'
    waiters = _preview_waiters if preview else _document_waiters
    if not waiters.acquire(blocking=False):
        raise ParserBusyError('Document processors are busy.')
    try:
        if not _slots.acquire(timeout=_PREVIEW_WAIT_SECONDS if preview else _DOCUMENT_WAIT_SECONDS):
            raise ParserBusyError('Document processors are busy.')
    finally:
        waiters.release()


def run_parser(payload, output=None):
    _acquire_slot(payload.get('operation'))
    try:
        with tempfile.TemporaryDirectory(prefix='achuppori-parser-') as folder:
            workspace = Path(folder)
            staged_bytes = 0
            def stage(value):
                nonlocal staged_bytes
                if isinstance(value, Path):
                    staged_bytes += value.stat().st_size
                    if staged_bytes > MAX_OUTPUT:
                        raise ValueError("Combined document inputs exceed the 100 MB processing limit.")
                    target = workspace / ('input_' + str(len(list(workspace.iterdir()))) + value.suffix)
                    shutil.copyfile(value, target)
                    return str(target)
                if isinstance(value, dict):
                    return {k: stage(v) for k, v in value.items()}
                if isinstance(value, list):
                    return [stage(v) for v in value]
                return value
            request = stage(payload)
            request['output'] = str(workspace / 'output.pdf')
            manifest = workspace / 'request.json'
            manifest.write_text(json.dumps(request), encoding='utf-8')
            env = {k: v for k, v in os.environ.items() if k.upper() in {'SYSTEMROOT', 'PATH', 'TEMP', 'TMP', 'LANG'}}
            try:
                result = subprocess.run([sys.executable, '-I', str(Path(__file__).with_name('document_inspector.py')),
                str(manifest)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    timeout=30, env=env)
            except subprocess.TimeoutExpired:
                raise ValueError("Document processing timed out.")
            response = workspace / 'result.json'
            if (result.returncode or not response.exists() or response.is_symlink()
                    or not stat.S_ISREG(response.lstat().st_mode) or response.lstat().st_nlink != 1
                    or response.stat().st_size > 4096):
                raise ValueError('Document processing failed or exceeded its limits.')
            data = json.loads(response.read_text())
            if output is not None:
                produced = workspace / 'output.pdf'
                if (not produced.is_file() or produced.is_symlink()
                        or produced.lstat().st_nlink != 1 or produced.stat().st_size > MAX_OUTPUT):
                    raise ValueError('Document output exceeds its limit.')
                shutil.copyfile(produced, output)
            return data
    finally:
        _slots.release()


def _clear_word_sockets():
    """The converter may create its local socket in /tmp but not delete it."""
    for leftover in Path('/tmp').glob('OSL_PIPE_*'):
        leftover.unlink(missing_ok=True)


def convert_word(source, output):
    """Convert an uploaded .docx to PDF. The caller inspects the result like any uploaded PDF."""
    # One at a time: a conversion uses more memory than the other document work.
    if not _document_waiters.acquire(blocking=False):
        raise ParserBusyError('Document processors are busy.')
    try:
        if not _word_slot.acquire(timeout=_DOCUMENT_WAIT_SECONDS):
            raise ParserBusyError('Document processors are busy.')
    finally:
        _document_waiters.release()
    try:
        with tempfile.TemporaryDirectory(prefix='achuppori-word-') as folder:
            document = Path(folder) / 'output.docx'
            shutil.copyfile(source, document)
            command = [sys.executable, '-I', str(Path(__file__).with_name('word_converter.py')), str(document)]
            env = {k: v for k, v in os.environ.items() if k.upper() in {'SYSTEMROOT', 'PATH'}}
            deadline = time.monotonic() + _WORD_SECONDS
            try:
                # The converter prepares a new profile, then asks to be started again.
                for _ in range(2):
                    result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                            stderr=subprocess.DEVNULL, env=env,
                                            timeout=max(1, deadline - time.monotonic()))
                    _clear_word_sockets()
                    if result.returncode != _WORD_RESTART:
                        break
            except subprocess.TimeoutExpired:
                raise ValueError('Word conversion timed out.')
            produced = Path(folder) / 'output.pdf'
            if (result.returncode or not produced.is_file() or produced.is_symlink()
                    or produced.lstat().st_nlink != 1 or not 0 < produced.stat().st_size <= MAX_OUTPUT):
                raise ValueError('Word conversion failed or exceeded its limits.')
            shutil.copyfile(produced, output)
    finally:
        _clear_word_sockets()
        _word_slot.release()
