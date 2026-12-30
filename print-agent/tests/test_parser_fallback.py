"""Exercise the Pi fallback and ensure it never runs a parser unconfined."""
import json
import os
import sys
import subprocess
from pathlib import Path
from unittest.mock import Mock
import pytest
from app.services import parser_sandbox as sandbox


@pytest.mark.parametrize("paper,orientation,points", [
    ("A4", "portrait", (595, 842)),
    ("Letter", "landscape", (792, 612)),
    ("Legal", "portrait", (612, 1008)),
])
def test_camera_photo_is_bounded_and_fitted(tmp_path, paper, orientation, points):
    from PIL import Image
    from pypdf import PdfReader
    from app.services.document_inspector import process

    source = tmp_path / "camera.jpg"
    Image.new("RGB", (4000, 3000), "blue").save(source)
    output = tmp_path / "prepared.pdf"
    process({"operation": "prepare", "path": source, "output": output,
             "settings": {"orientation": orientation, "paperSize": paper}})
    page, = PdfReader(output).pages
    assert (round(page.mediabox.width), round(page.mediabox.height)) == points
    width, height = page.images[0].image.size
    assert max(width, height) < 4000
    assert max(width, height) / min(width, height) == pytest.approx(4 / 3, abs=0.001)
    assert (width > height) == (orientation == "landscape")


def test_prepare_preserves_mixed_orientation_in_merged_order(tmp_path):
    from pypdf import PdfReader, PdfWriter
    from app.services.document_inspector import process

    source = tmp_path / "combined.pdf"
    output = tmp_path / "prepared.pdf"
    writer = PdfWriter()
    writer.add_blank_page(400, 600)
    writer.add_blank_page(600, 400)
    writer.add_blank_page(400, 600).rotate(90)
    writer.write(source)
    process({"operation": "prepare", "path": source, "output": output,
             "settings": {"orientation": "portrait", "items": [{"pages": 1}, {"pages": 2}]}})
    assert [page.rotation for page in PdfReader(output).pages] == [0, 0, 90]


def test_missing_both_sandboxes_fails_closed(monkeypatch, tmp_path):
    monkeypatch.setattr(sandbox, 'landlock_available', lambda: False)
    monkeypatch.setattr(sandbox.shutil, 'which', lambda _: None)
    with pytest.raises(ValueError, match='install bubblewrap'):
        sandbox.parser_command(tmp_path, tmp_path / 'request.json')


def test_fallback_mounts_only_runtime_and_workspace(monkeypatch, tmp_path):
    monkeypatch.setattr(sandbox, 'landlock_available', lambda: False)
    monkeypatch.setattr(sandbox.shutil, 'which', lambda _: '/usr/bin/bwrap')
    monkeypatch.setattr(os, 'getuid', lambda: 1000, raising=False)
    monkeypatch.setattr(os, 'getgid', lambda: 1000, raising=False)
    command = sandbox.parser_command(tmp_path, tmp_path / 'request.json')
    assert command[0] == '/usr/bin/bwrap'
    assert '--unshare-all' in command and '--clearenv' in command
    assert '--cap-drop' in command
    assert command[-1] == '--filesystem-isolated'
    writable = [command[i + 1] for i, arg in enumerate(command) if arg == '--bind']
    assert writable == [str(tmp_path)]
    assert '--ro-bind' in command
    assert str(Path(sandbox.__file__).parent.parent.parent / '.env') not in command


def test_supported_kernel_keeps_landlock_path(monkeypatch, tmp_path):
    monkeypatch.setattr(sandbox, 'landlock_available', lambda: True)
    command = sandbox.parser_command(tmp_path, tmp_path / 'request.json')
    assert command[0] == sys.executable
    assert '--filesystem-isolated' not in command


@pytest.mark.skipif(sys.platform != 'linux', reason='Linux namespace integration')
def test_bubblewrap_prepares_pdf_and_enforces_boundaries(monkeypatch, tmp_path):
    from pypdf import PdfWriter, PdfReader
    monkeypatch.setattr(sandbox, 'landlock_available', lambda: False)
    source = tmp_path / 'input.pdf'
    writer = PdfWriter()
    for _ in range(3):
        writer.add_blank_page(width=595, height=842)
    writer.write(source)
    out = tmp_path / 'prepared.pdf'
    result = sandbox.run_parser({'operation': 'prepare', 'path': source,
                                 'settings': {'pageRange': '1-2', 'orientation': 'portrait'}}, out)
    assert result['pages'] == 2
    assert len(PdfReader(out).pages) == 2
    # Probe the same command and restrictions in a disposable worker.
    probe = tmp_path / 'probe.py'
    inspector = Path(sandbox.__file__).with_name('document_inspector.py')
    probe.write_text(inspector.read_text().split("if __name__ == '__main__':")[0] + """
from pathlib import Path
import socket
restrict(Path(sys.argv[1]).parent, filesystem_isolated=True)
assert not Path('/etc/passwd').exists()
try:
    socket.socket()
except PermissionError:
    pass
else:
    raise AssertionError('network syscall allowed')
try:
    Path(sys.prefix, 'outside-write-test').write_text('forbidden')
except OSError:
    pass
else:
    raise AssertionError('runtime writable')
""")
    command = sandbox.parser_command(tmp_path, tmp_path / 'request.json')
    command[command.index('/document_inspector.py') - 1] = str(probe)
    completed = subprocess.run(command, capture_output=True, text=True, timeout=30)
    assert completed.returncode == 0, completed.stderr


@pytest.mark.parametrize('flags,isolated', [([], False), (['--filesystem-isolated'], True)])
def test_worker_obeys_the_launcher_isolation_flag(monkeypatch, tmp_path, flags, isolated):
    from pypdf import PdfWriter
    from app.services import document_inspector as inspector
    writer = PdfWriter()
    writer.add_blank_page(width=595, height=842)
    writer.write(tmp_path / 'input.pdf')
    manifest = tmp_path / 'request.json'
    manifest.write_text(json.dumps({'operation': 'prepare', 'path': str(tmp_path / 'input.pdf'),
                                    'output': str(tmp_path / 'output.pdf'), 'settings': {}}))
    restrict = Mock()
    monkeypatch.setattr(inspector, 'restrict', restrict)
    assert inspector.main([str(manifest), *flags]) == 0
    restrict.assert_called_once_with(tmp_path.resolve(), filesystem_isolated=isolated)
    assert json.loads((tmp_path / 'result.json').read_text()) == {'pages': 1}


@pytest.mark.parametrize('failing,diagnostic', [('restrict', 'SANDBOX_UNAVAILABLE'),
                                                ('process', 'DOCUMENT_INVALID')])
def test_worker_reports_which_stage_failed(monkeypatch, tmp_path, failing, diagnostic):
    from app.services import document_inspector as inspector
    monkeypatch.setattr(inspector, 'restrict', Mock())
    monkeypatch.setattr(inspector, failing, Mock(side_effect=RuntimeError))
    manifest = tmp_path / 'request.json'
    manifest.write_text('{}')
    assert inspector.main([str(manifest)]) == 1
    assert json.loads((tmp_path / 'result.json').read_text()) == {'error': diagnostic}


# Ordinary Linux machines have Landlock even inside Bubblewrap, which hid a fault that
# stopped the station. This answers the three Landlock calls as the station's kernel does.
WITHOUT_LANDLOCK = """
import ctypes, os, sys
lib = ctypes.CDLL('libseccomp.so.2')
lib.seccomp_init.restype = ctypes.c_void_p
lib.seccomp_rule_add.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int, ctypes.c_uint]
lib.seccomp_load.argtypes = [ctypes.c_void_p]
context = lib.seccomp_init(0x7fff0000)
for number in (444, 445, 446):
    assert lib.seccomp_rule_add(context, 0x50000 | 38, number, 0) == 0
assert lib.seccomp_load(context) == 0
os.execv(sys.executable, [sys.executable, '-m', 'app.services.parser_selftest'])
"""


@pytest.mark.skipif(sys.platform != 'linux', reason='Linux namespace integration')
def test_startup_check_passes_on_a_kernel_without_landlock():
    completed = subprocess.run([sys.executable, '-c', WITHOUT_LANDLOCK], text=True, capture_output=True,
                               cwd=Path(sandbox.__file__).resolve().parents[2], timeout=60)
    assert completed.returncode == 0, completed.stderr
    assert 'Bubblewrap' in completed.stdout
