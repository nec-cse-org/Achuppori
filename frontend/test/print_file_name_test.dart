import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/services/print_file.dart';

void main() {
  final pdf = '%PDF-1.4'.codeUnits;
  const jpg = [0xFF, 0xD8, 0xFF, 0xE0];
  const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

  test('Extension follows the file content', () {
    for (final (name, bytes, expected) in [
      ('photo.png', jpg, 'photo.jpg'),
      ('photo.jpg', png, 'photo.png'),
      ('document', pdf, 'document.pdf'),
      ('Report v1.2', pdf, 'Report v1.2.pdf'),
      ('Photo.JPEG', jpg, 'Photo.JPEG'),
      ('Notes.PDF', pdf, 'Notes.PDF'),
    ]) {
      final fixed = printFileName(name, bytes);
      expect(fixed, expected);
      expect(validatePrintFile(fixed, bytes), isNull);
    }
  });

  test('Unsafe and unrecognised files stay rejected', () {
    expect(printFileName('run.exe', pdf), 'run.exe');
    expect(validatePrintFile('run.exe', pdf), isNotNull);
    const heic = [0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70];
    expect(printFileName('photo.jpg', heic), 'photo.jpg');
    expect(validatePrintFile('photo.jpg', heic), isNotNull);
  });
}
