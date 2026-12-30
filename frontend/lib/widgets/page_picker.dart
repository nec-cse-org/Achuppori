import 'package:flutter/material.dart';

import '../config/theme.dart';
import '../models/document.dart';
import '../services/page_images.dart';
import 'pressable.dart';
import 'real_document_preview.dart';

/// Writes pages the way the page range field reads them: 1-3, 5.
String pageRangeText(Iterable<int> pages) {
  final sorted = pages.toSet().toList()..sort();
  final parts = <String>[];
  for (var i = 0; i < sorted.length;) {
    var end = i;
    while (end + 1 < sorted.length && sorted[end + 1] == sorted[end] + 1) {
      end++;
    }
    parts.add(i == end ? '${sorted[i]}' : '${sorted[i]}-${sorted[end]}');
    i = end + 1;
  }
  return parts.join(', ');
}

/// Lets the customer tick pages by sight. Null when dismissed.
Future<List<int>?> pickPages(BuildContext context, DocumentPrintConfig config) {
  final picker = _PagePicker(config: config);
  if (MediaQuery.sizeOf(context).width < 600) {
    return showModalBottomSheet<List<int>>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: AppTheme.surfaceWhite,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => FractionallySizedBox(heightFactor: 0.88, child: picker),
    );
  }
  return showDialog<List<int>>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: AppTheme.surfaceWhite,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 720,
        height: MediaQuery.sizeOf(context).height * 0.82,
        child: Padding(padding: const EdgeInsets.only(top: 20), child: picker),
      ),
    ),
  );
}

class _PagePicker extends StatefulWidget {
  const _PagePicker({required this.config});
  final DocumentPrintConfig config;

  @override
  State<_PagePicker> createState() => _PagePickerState();
}

class _PagePickerState extends State<_PagePicker> {
  late final Set<int> _picked = widget.config.previewPages.toSet();

  int get _total => widget.config.document.pages;

  @override
  Widget build(BuildContext context) {
    final all = _picked.length == _total;
    final landscape = widget.config.orientation == 'landscape';
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 8, 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Choose pages',
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      '${_picked.length} of $_total selected',
                      style: const TextStyle(
                        fontSize: 13,
                        color: AppTheme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: () => setState(() {
                  _picked.clear();
                  if (!all) {
                    _picked.addAll([for (var p = 1; p <= _total; p++) p]);
                  }
                }),
                child: Text(all ? 'Clear' : 'Select all'),
              ),
              IconButton(
                tooltip: 'Close',
                icon: const Icon(Icons.close_rounded),
                onPressed: () => Navigator.pop(context),
              ),
            ],
          ),
        ),
        const Divider(height: 1, color: AppTheme.border),
        Expanded(
          child: GridView.builder(
            padding: const EdgeInsets.all(16),
            gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: landscape ? 220 : 170,
              mainAxisSpacing: 12,
              crossAxisSpacing: 12,
              childAspectRatio: landscape ? 1.12 : 0.66,
            ),
            itemCount: _total,
            itemBuilder: (context, index) => _tile(index + 1, landscape),
          ),
        ),
        const Divider(height: 1, color: AppTheme.border),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 50),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                onPressed: _picked.isEmpty
                    ? null
                    : () => Navigator.pop(context, _picked.toList()..sort()),
                child: Text(
                  _picked.isEmpty
                      ? 'Select a page'
                      : 'Use ${_picked.length} ${_picked.length == 1 ? 'page' : 'pages'}',
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _tile(int page, bool landscape) {
    final picked = _picked.contains(page);
    return Pressable(
      label: 'Page $page',
      selected: picked,
      radius: 14,
      onTap: () =>
          setState(() => picked ? _picked.remove(page) : _picked.add(page)),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.fromLTRB(12, 12, 4, 8),
        decoration: BoxDecoration(
          color: picked ? AppTheme.primarySurface : AppTheme.surfaceSubtle,
          borderRadius: BorderRadius.circular(14),
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: picked ? AppTheme.primary : AppTheme.border,
            width: picked ? 1.75 : 1,
          ),
        ),
        child: Stack(
          children: [
            Column(
              children: [
                Expanded(
                  child: PrintedSheet(
                    document: widget.config.document,
                    page: page,
                    isColor: widget.config.isColor,
                    isLandscape: landscape,
                    paperSize: widget.config.paperSize,
                    detail: PageDetail.thumbnail,
                  ),
                ),
                Text(
                  '$page',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: picked
                        ? AppTheme.primaryDark
                        : AppTheme.textSecondary,
                  ),
                ),
              ],
            ),
            Positioned(
              top: 0,
              right: 8,
              child: AnimatedScale(
                scale: picked ? 1 : 0,
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOutCubic,
                child: const CircleAvatar(
                  radius: 11,
                  backgroundColor: AppTheme.primary,
                  child: Icon(
                    Icons.check_rounded,
                    size: 15,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
