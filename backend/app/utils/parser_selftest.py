"""Verify document inspection, merging and Word conversion inside the actual Linux sandbox."""
import tempfile
import zipfile
from pathlib import Path


def write_word(path, text):
    """Write the smallest ordinary Word document."""
    package = 'http://schemas.openxmlformats.org/package/2006/'
    office = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument'
    main = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml'
    with zipfile.ZipFile(path, 'w') as archive:
        archive.writestr('[Content_Types].xml', f'<Types xmlns="{package}content-types">'
                         '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                         f'<Override PartName="/word/document.xml" ContentType="{main}"/></Types>')
        archive.writestr('_rels/.rels', f'<Relationships xmlns="{package}relationships">'
                         f'<Relationship Id="rId1" Type="{office}" Target="word/document.xml"/></Relationships>')
        archive.writestr('word/document.xml',
                         '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
                         f'<w:body><w:p><w:r><w:t>{text}</w:t></w:r></w:p></w:body></w:document>')


def check_parser():
    from pypdf import PdfReader, PdfWriter
    from app.utils.parser_sandbox import convert_word, run_parser
    with tempfile.TemporaryDirectory(prefix='achuppori-parser-check-') as folder:
        source = Path(folder) / 'input.pdf'
        output = Path(folder) / 'merged.pdf'
        writer = PdfWriter()
        writer.add_blank_page(width=595, height=842)
        writer.write(source)
        assert run_parser({'operation': 'inspect', 'path': source, 'mime': 'application/pdf'})['pages'] == 1
        result = run_parser({'operation': 'merge', 'items': [{
            'path': source, 'is_image': False, 'pages': [1], 'copies': 1,
            'orientation': 'portrait', 'sides': 'one-sided',
        }]}, output)
        if result['pages'] != 1 or len(PdfReader(output).pages) != 1:
            raise RuntimeError('Document parser produced an unexpected result.')
        word = Path(folder) / 'input.docx'
        write_word(word, 'Achuppori')
        convert_word(word, output)
        if 'Achuppori' not in PdfReader(output).pages[0].extract_text():
            raise RuntimeError('Word conversion produced an unexpected result.')


if __name__ == '__main__':
    check_parser()
    print('PDF inspection, merging and Word conversion passed inside the document sandbox. No page printed.')
