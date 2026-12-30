import 'package:flutter/material.dart';

import '../config/theme.dart';
import '../models/document.dart';
import 'real_document_preview.dart';

/// Opens [config] large enough to read. Pinch or scroll to zoom.
Future<void> showDocumentPreview(
  BuildContext context,
  DocumentPrintConfig config,
) {
  final compact = MediaQuery.sizeOf(context).width < 600;
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      insetPadding: compact ? EdgeInsets.zero : const EdgeInsets.all(24),
      backgroundColor: const Color(0xFFEAF1FD),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(compact ? 0 : 20),
      ),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: compact ? double.infinity : 780,
        height: compact
            ? double.infinity
            : MediaQuery.sizeOf(context).height * 0.88,
        child: SafeArea(
          child: Column(
            children: [
              Material(
                color: AppTheme.surfaceWhite,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 6, 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          config.document.filename,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close preview',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
                  child: RealDocumentPreview.of(config, zoomable: true),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
