import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import '../models/document.dart';
import 'api_service.dart';
import 'document_bytes_cache.dart';
import 'page_renderer_stub.dart'
    if (dart.library.js_interop) 'page_renderer_web.dart';

enum PageDetail {
  thumbnail(longestSide: 420, dpi: 48),
  full(longestSide: 1600, dpi: 150);

  const PageDetail({required this.longestSide, required this.dpi});

  /// Pixels, when the browser draws the page.
  final int longestSide;

  /// Resolution, when the server draws the page.
  final int dpi;
}

/// Pictures of document pages, drawn in the browser where the file is still in
/// memory and by the server everywhere else.
class PageImages {
  static const _maxCached = 60;
  static const _maxDrawing = 2;

  static final LinkedHashMap<(String, int, PageDetail), Uint8List> _cache =
      LinkedHashMap();
  static final Queue<Completer<void>> _waiting = Queue();
  static int _drawing = 0;

  static Uint8List? cached(UploadedDocument document, int page, PageDetail d) =>
      document.isPdf
      ? _cache[(document.id, page, d)]
      : DocumentBytesCache.get(document.id) ?? _cache[(document.id, page, d)];

  /// Null when the page cannot be drawn. [stillNeeded] is checked once a drawing
  /// slot frees up, so pages scrolled past are skipped.
  static Future<Uint8List?> load(
    UploadedDocument document,
    int page,
    PageDetail detail, {
    bool Function()? stillNeeded,
  }) async {
    final ready = cached(document, page, detail);
    if (ready != null) return ready;
    if (_drawing >= _maxDrawing) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    } else {
      _drawing++;
    }
    try {
      if (stillNeeded?.call() == false) return null;
      final again = cached(document, page, detail);
      if (again != null) return again;
      final bytes = await _draw(document, page, detail);
      if (bytes == null || bytes.isEmpty) return null;
      _cache[(document.id, page, detail)] = bytes;
      if (_cache.length > _maxCached) _cache.remove(_cache.keys.first);
      return bytes;
    } catch (_) {
      return null;
    } finally {
      // The slot passes straight to the next page in line.
      if (_waiting.isEmpty) {
        _drawing--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  static Future<Uint8List?> _draw(
    UploadedDocument document,
    int page,
    PageDetail detail,
  ) async {
    final file = DocumentBytesCache.get(document.id);
    if (document.isPdf && file != null) {
      final drawn = await renderPdfPage(
        document.id,
        file,
        page,
        detail.longestSide,
      ).timeout(const Duration(seconds: 30));
      if (drawn != null) return drawn;
    }
    return ApiService().fetchPagePreview(document.id, page, detail.dpi);
  }

  /// Forgets one document, or every document when [documentId] is null.
  static void forget(String? documentId) {
    _cache.removeWhere((key, _) => documentId == null || key.$1 == documentId);
    releasePdf(documentId);
  }
}
