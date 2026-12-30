import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import 'file_picker_options_stub.dart'
    if (dart.library.js_interop) 'file_picker_options_web.dart';

const printFileExtensions = ['pdf', 'docx', 'jpg', 'jpeg', 'png'];

Future<List<PlatformFile>> pickPrintFiles() => FilePicker.pickFiles(
  type: FileType.custom,
  allowedExtensions: printFileExtensions,
  webOptions: filePickerWebOptions,
);

class PrintFileError implements Exception {
  final String message;
  const PrintFileError(this.message);
}

/// Checks a chosen file and corrects its extension. The server converts Word files.
({String name, Uint8List bytes}) preparePrintFile(
  String name,
  Uint8List bytes,
) {
  name = printFileName(name, bytes);
  final problem = validatePrintFile(name, bytes);
  if (problem != null) throw PrintFileError(problem);
  return (name: name, bytes: bytes);
}

// ---------------------------------------------------------------------------
// Security: dangerous extensions that must never be uploaded
// ---------------------------------------------------------------------------
const _kDangerousExtensions = [
  'exe',
  'bat',
  'sh',
  'js',
  'vbs',
  'ps1',
  'psm1',
  'psd1',
  'jar',
  'html',
  'htm',
  'php',
  'py',
  'rb',
  'pl',
  'cmd',
  'com',
  'msi',
  'dll',
  'scr',
  'hta',
  'wsf',
  'wsh',
];

/// Matches the extension to the file's content. Phone galleries and chat apps often
/// share files with a missing or wrong extension, which the server rejects.
String printFileName(String name, List<int> bytes) {
  bool startsWith(List<int> magic) =>
      bytes.length >= magic.length &&
      listEquals(bytes.sublist(0, magic.length), magic);
  final actual = startsWith(const [0x25, 0x50, 0x44, 0x46, 0x2D])
      ? 'pdf'
      : startsWith(const [0xFF, 0xD8, 0xFF])
      ? 'jpg'
      : startsWith(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      ? 'png'
      : null;
  if (actual == null) return name;
  final dot = name.lastIndexOf('.');
  final ext = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  if (ext == actual || (ext == 'jpeg' && actual == 'jpg')) return name;
  if (_kDangerousExtensions.contains(ext)) return name;
  return printFileExtensions.contains(ext)
      ? '${name.substring(0, dot)}.$actual'
      : '$name.$actual';
}

/// Returns a non-null error string if the file fails security checks.
String? validatePrintFile(String filename, List<int> bytes) {
  final ext = filename.contains('.')
      ? filename.split('.').last.toLowerCase()
      : '';

  if (!printFileExtensions.contains(ext)) {
    if (ext == 'doc' || ext == 'docm') {
      return 'Save this Word document as .docx or PDF, then choose it again.';
    }
    if (_kDangerousExtensions.contains(ext)) {
      return '"$filename" is not allowed: potentially dangerous file type.';
    }
    return '"$filename" must be a PDF, DOCX, JPG, or PNG file.';
  }

  if (bytes.length < 4) {
    return '"$filename" appears to be empty or corrupted.';
  }

  if (ext == 'docx') {
    if (!listEquals(bytes.sublist(0, 4), const [0x50, 0x4B, 0x03, 0x04])) {
      return '"$filename" does not appear to be a valid Word document.';
    }
  } else if (ext == 'pdf') {
    if (bytes[0] != 0x25 ||
        bytes[1] != 0x50 ||
        bytes[2] != 0x44 ||
        bytes[3] != 0x46) {
      return '"$filename" does not appear to be a valid PDF : content mismatch.';
    }
  } else if (ext == 'jpg' || ext == 'jpeg') {
    if (bytes[0] != 0xFF || bytes[1] != 0xD8 || bytes[2] != 0xFF) {
      return '"$filename" does not appear to be a valid JPEG image.';
    }
  } else if (ext == 'png') {
    if (bytes[0] != 0x89 ||
        bytes[1] != 0x50 ||
        bytes[2] != 0x4E ||
        bytes[3] != 0x47) {
      return '"$filename" does not appear to be a valid PNG image.';
    }
  }

  return null;
}
