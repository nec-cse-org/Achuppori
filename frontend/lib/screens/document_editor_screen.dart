import '../widgets/print_action_bar.dart';
import '../widgets/app_scaffold.dart';
import '../widgets/help_action.dart';

import 'package:flutter/material.dart';

import '../config/messages.dart';
import '../config/theme.dart';
import '../widgets/document_preview_dialog.dart';
import '../widgets/page_picker.dart';
import '../widgets/print_choices.dart';
import '../models/document.dart';
import '../widgets/real_document_preview.dart';

class DocumentEditorScreen extends StatefulWidget {
  final DocumentPrintConfig initialConfig;
  final DocumentPrintConfig? defaultConfig;

  const DocumentEditorScreen({
    super.key,
    required this.initialConfig,
    this.defaultConfig,
  });

  @override
  State<DocumentEditorScreen> createState() => _DocumentEditorScreenState();
}

class _DocumentEditorScreenState extends State<DocumentEditorScreen> {
  late int _copies;
  // Colour is chosen once for the whole order on the print options page.
  late final bool _isColor;
  late String _rangeOption;
  late String _customRange;
  late String _sides;
  late String _orientation;
  late String _paperSize;
  late TextEditingController _rangeController;

  @override
  void initState() {
    super.initState();
    final c = widget.initialConfig;
    _copies = c.copies;
    _isColor = c.isColor;
    _rangeOption = c.rangeOption;
    _customRange = c.customRange;
    _sides = c.sides;
    _orientation = c.orientation;
    _paperSize = c.paperSize;
    _rangeController = TextEditingController(text: _customRange);
  }

  @override
  void dispose() {
    _rangeController.dispose();
    super.dispose();
  }

  DocumentPrintConfig get _currentConfig => widget.initialConfig.copyWith(
    copies: _copies,
    isColor: _isColor,
    rangeOption: _rangeOption,
    customRange: _customRange,
    sides: _sides,
    orientation: _orientation,
    paperSize: _paperSize,
  );
  int get _calculatedPages => _currentConfig.calculatedPages;
  double get _estimatedCost => _currentConfig.estimatedCost;

  void _saveSettings() {
    if (_calculatedPages == 0) return;
    final updated = widget.initialConfig.copyWith(
      copies: _copies,
      isColor: _isColor,
      rangeOption: _rangeOption,
      customRange: _customRange.trim(),
      sides: _sides,
      orientation: _orientation,
      paperSize: _paperSize,
      hasCustomSettings:
          widget.defaultConfig == null ||
          _sides != widget.defaultConfig!.sides ||
          _orientation != widget.defaultConfig!.orientation,
      hasCustomCopies: _copies != (widget.defaultConfig?.copies ?? 1),
    );
    Navigator.pop(context, updated);
  }

  void _resetToDefault() {
    final reset =
        widget.defaultConfig ??
        DocumentPrintConfig(
          document: widget.initialConfig.document,
          pricing: widget.initialConfig.pricing,
        );
    setState(() {
      _copies = reset.copies;
      _rangeOption = reset.rangeOption;
      _customRange = reset.customRange;
      _sides = reset.sides;
      _orientation = reset.orientation;
      _paperSize = reset.paperSize;
      _rangeController.text = _customRange;
    });
  }

  @override
  Widget build(BuildContext context) {
    final doc = widget.initialConfig.document;

    return AppScaffold(
      appBar: AppBar(
        backgroundColor: AppTheme.surfaceWhite,
        elevation: 0,
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, color: AppTheme.border),
        ),
        title: Text(
          doc.filename,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: AppTheme.textPrimary,
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          const HelpAction(),
          TextButton(
            onPressed: _resetToDefault,
            child: const Text(
              'Reset',
              style: TextStyle(
                color: AppTheme.textSecondary,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.maxWidth >= 760) {
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1180),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      flex: 6,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(24, 24, 12, 24),
                        child: _buildPreview(),
                      ),
                    ),
                    Expanded(
                      flex: 5,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(12, 24, 24, 24),
                        child: _buildControlsCard(),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }
          return SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: (constraints.maxHeight * 0.52).clamp(260.0, 420.0),
                  child: _buildPreview(),
                ),
                const SizedBox(height: 16),
                _buildControlsCard(),
              ],
            ),
          );
        },
      ),
      bottomNavigationBar: _buildBottomBar(),
    );
  }

  int _previewPageCount(List<int> selected) =>
      selected.isEmpty ? widget.initialConfig.document.pages : selected.length;

  Widget _buildPreview() {
    final config = _currentConfig;
    final pages = config.previewPages;
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFFEAF1FD),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppTheme.primaryBorder),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: Padding(
              // Page controls, or the enlarge button alone, sit below the page.
              padding: EdgeInsets.fromLTRB(
                16,
                20,
                16,
                _previewPageCount(pages) == 1 ? 60 : 8,
              ),
              child: RealDocumentPreview(
                document: config.document,
                // An unfinished page range still shows the document.
                selectedPages: pages.isEmpty ? null : pages,
                isColor: _isColor,
                isLandscape: _orientation == 'landscape',
                copies: _copies,
                paperSize: _paperSize,
              ),
            ),
          ),
          Positioned(
            bottom: 8,
            right: 8,
            child: IconButton.filled(
              tooltip: 'Enlarge preview',
              style: IconButton.styleFrom(
                backgroundColor: AppTheme.surfaceWhite,
                foregroundColor: AppTheme.primary,
              ),
              icon: const Icon(Icons.open_in_full_rounded, size: 18),
              onPressed: pages.isEmpty
                  ? null
                  : () => showDocumentPreview(context, config),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControlsCard() {
    const gap = SizedBox(height: 20);
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
      decoration: BoxDecoration(
        color: AppTheme.surfaceWhite,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppTheme.border),
        boxShadow: AppTheme.cardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(child: SettingTitle('Copies')),
              CopiesStepper(
                value: _copies,
                onChanged: (v) => setState(() => _copies = v),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Divider(height: 1, color: AppTheme.border),
          const SizedBox(height: 18),
          if (widget.initialConfig.document.pages > 1) ...[
            ..._buildPageChoice(),
            gap,
          ],
          OrientationChoice(
            orientation: _orientation,
            onChanged: (v) => setState(() => _orientation = v),
          ),
          gap,
          SidesChoice(
            sides: _sides,
            onChanged: (v) => setState(() => _sides = v),
          ),
        ],
      ),
    );
  }

  Future<void> _choosePages() async {
    final picked = await pickPages(context, _currentConfig);
    if (picked == null || !mounted) return;
    setState(() {
      final all = picked.length == widget.initialConfig.document.pages;
      _rangeOption = all ? 'all' : 'custom';
      _customRange = all ? '' : pageRangeText(picked);
      _rangeController.text = _customRange;
    });
  }

  List<Widget> _buildPageChoice() => [
    Row(
      children: [
        const Expanded(child: SettingTitle('Pages')),
        OutlinedButton.icon(
          onPressed: _choosePages,
          icon: const Icon(Icons.grid_view_rounded, size: 17),
          label: const Text('Choose pages'),
          style: OutlinedButton.styleFrom(
            foregroundColor: AppTheme.primary,
            backgroundColor: AppTheme.primarySurface,
            minimumSize: const Size(0, 42),
            padding: const EdgeInsets.symmetric(horizontal: 14),
            side: const BorderSide(color: AppTheme.primaryBorder),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),
      ],
    ),
    const SizedBox(height: 10),
    Row(
      children: [
        for (final (index, option) in const [
          ('all', 'All'),
          ('odd', 'Odd'),
          ('even', 'Even'),
          ('custom', 'Custom'),
        ].indexed) ...[
          if (index > 0) const SizedBox(width: 8),
          Expanded(
            child: ChoiceTile(
              label: option.$2,
              selected: _rangeOption == option.$1,
              onTap: () => setState(() => _rangeOption = option.$1),
            ),
          ),
        ],
      ],
    ),
    if (_rangeOption == 'custom') ...[
      const SizedBox(height: 10),
      TextField(
        controller: _rangeController,
        maxLength: 2048,
        decoration: InputDecoration(
          hintText: 'e.g. 1-3, 5, 7-${widget.initialConfig.document.pages}',
          counterText: '',
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 14,
          ),
          border: _rangeBorder(AppTheme.border),
          enabledBorder: _rangeBorder(AppTheme.border),
          focusedBorder: _rangeBorder(AppTheme.primary, 1.75),
          filled: true,
          fillColor: AppTheme.surfaceWhite,
        ),
        onChanged: (val) => setState(() => _customRange = val),
        style: const TextStyle(fontSize: 14),
      ),
    ],
    if (_calculatedPages == 0)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          _rangeOption == 'even'
              ? AppMessages.noEvenPages
              : _rangeOption == 'odd'
              ? AppMessages.noOddPages
              : AppMessages.invalidPages,
          style: const TextStyle(fontSize: 13, color: AppTheme.danger),
        ),
      ),
  ];

  OutlineInputBorder _rangeBorder(Color color, [double width = 1]) =>
      OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: color, width: width),
      );

  Widget _buildBottomBar() => PrintActionBar(
    details:
        '$_calculatedPages ${_calculatedPages == 1 ? 'page' : 'pages'} \u00d7 $_copies',
    amount: '\u20b9${_estimatedCost.toStringAsFixed(2)}',
    action: 'Apply Settings',
    onPressed: _calculatedPages == 0 ? null : _saveSettings,
  );
}
