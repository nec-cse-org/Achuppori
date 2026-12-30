import 'dart:typed_data';

/// Native clients have no local PDF renderer; the server draws their pages.
Future<Uint8List?> renderPdfPage(
  String documentId,
  Uint8List pdf,
  int page,
  int longestSide,
) async => null;

void releasePdf(String? documentId) {}
