"""Disposable Word to PDF worker. Confines itself, checks the file, then becomes the converter."""
import importlib.util
import os
import sys
import zipfile
from pathlib import Path

PROGRAM = '/usr/lib/libreoffice/program/soffice.bin'


def check(path):
    """Accept an ordinary .docx: no macros and no oversized contents."""
    with zipfile.ZipFile(path) as archive:
        parts = archive.infolist()
        names = {part.filename for part in parts}
        if not {'[Content_Types].xml', 'word/document.xml'} <= names or len(names) != len(parts):
            raise ValueError('Not a Word document.')
        if len(parts) > 2000 or sum(part.file_size for part in parts) > 200 * 1024 * 1024:
            raise ValueError('Word document exceeds the processing limit.')
        if any(name.lower().endswith('vbaproject.bin') for name in names):
            raise ValueError('Word document contains macros.')


def convert(path):
    """Replace this process with the converter, which writes output.pdf beside output.docx."""
    folder = path.parent
    os.chdir(folder)
    os.execve(PROGRAM, [
        PROGRAM, f'-env:UserInstallation=file://{folder}/profile', '--headless', '--nologo', '--norestore',
        '--nolockcheck', '--infilter=MS Word 2007 XML', '--convert-to',
        'pdf:writer_pdf_Export:{"ExportFormFields":{"type":"boolean","value":"false"}}',
        '--outdir', str(folder), str(path),
    ], {'HOME': str(folder), 'TMPDIR': str(folder), 'LANG': 'C.UTF-8', 'PATH': '/usr/bin',
        'SAL_USE_VCLPLUGIN': 'svp'})


if __name__ == '__main__':
    document = Path(sys.argv[1]).resolve()
    try:
        # Isolated mode leaves this folder off the import path.
        spec = importlib.util.spec_from_file_location('inspector', Path(__file__).with_name('document_inspector.py'))
        inspector = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(inspector)
        inspector.restrict(document.parent, word=True)
        check(document)
        convert(document)
    except Exception:
        sys.exit(1)
