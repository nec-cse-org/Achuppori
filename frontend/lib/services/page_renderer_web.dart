import 'dart:js_interop';
import 'dart:typed_data';

@JS('achupporiRenderPdfPage')
external JSPromise<JSUint8Array?> _render(
  JSString key,
  JSUint8Array bytes,
  JSNumber page,
  JSNumber longestSide,
);

@JS('achupporiReleasePdf')
external void _release(JSString? key);

Future<Uint8List?> renderPdfPage(
  String documentId,
  Uint8List pdf,
  int page,
  int longestSide,
) async => (await _render(
  documentId.toJS,
  pdf.toJS,
  page.toJS,
  longestSide.toJS,
).toDart)?.toDart;

void releasePdf(String? documentId) => _release(documentId?.toJS);
