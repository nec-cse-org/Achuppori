import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/services/print_file.dart';

void main() {
  final zip = Uint8List.fromList([0x50, 0x4B, 3, 4, 0, 0, 0, 0]);

  test('Word files are sent to the server unchanged', () {
    final file = preparePrintFile('Lab notes.docx', zip);
    expect(file.name, 'Lab notes.docx');
    expect(file.bytes, zip);
  });

  test('a file that is not Word is refused', () {
    expect(
      () => preparePrintFile('notes.docx', Uint8List(20)),
      throwsA(isA<PrintFileError>()),
    );
  });

  test('older Word formats ask for .docx or PDF', () {
    expect(validatePrintFile('notes.doc', zip), contains('.docx or PDF'));
  });
}
