import '../models/pricing.dart';
import '../widgets/print_action_bar.dart';
import '../widgets/app_scaffold.dart';
import '../widgets/help_action.dart';
import '../widgets/user_action.dart';

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';

import '../config/messages.dart';
import '../config/theme.dart';
import '../config/order_limits.dart';
import '../services/print_file.dart';
import '../models/document.dart';
import '../services/api_error.dart';
import '../services/api_service.dart';
import '../services/document_bytes_cache.dart';
import '../widgets/document_preview_dialog.dart';
import '../widgets/print_choices.dart';
import '../widgets/real_document_preview.dart';
import 'document_editor_screen.dart';
import 'order_summary_screen.dart';
import '../widgets/ui_state.dart';
import '../widgets/pressable.dart';
import '../services/web_drag_drop_service.dart';

class PrintOptionsScreen extends StatefulWidget {
  final List<UploadedDocument> documents;
  final ValueChanged<String>? onRemoved;

  PrintOptionsScreen({
    super.key,
    this.onRemoved,
    List<UploadedDocument>? documents,
    UploadedDocument? document,
  }) : documents = documents ?? (document != null ? [document] : []);

  UploadedDocument get primaryDocument => documents.isNotEmpty
      ? documents.first
      : UploadedDocument(
          documentId: 'doc-default',
          originalFilename: 'document.pdf',
          pages: 1,
          size: 0,
          status: 'UPLOADED',
        );

  @override
  State<PrintOptionsScreen> createState() => _PrintOptionsScreenState();
}

class _PrintOptionsScreenState extends State<PrintOptionsScreen> {
  final ApiService _apiService = ApiService();

  late List<DocumentPrintConfig> _configs;
  PrintPricing? _pricing;

  // Global Print Settings (applied by default to all non-customized documents)
  String _globalPaperSize = 'A4';
  bool _globalIsColor = false;
  int _globalCopies = 1;
  String _globalOrientation = 'portrait';
  String _globalSides = 'one-sided';

  bool _isUploadingMore = false;
  bool _pricingFailed = false;
  bool _isDragging = false;
  String? _errorMessage;

  late final VoidCallback _unregisterDrop;

  @override
  void initState() {
    super.initState();
    final docs = widget.documents.isNotEmpty
        ? widget.documents
        : [widget.primaryDocument];
    _configs = docs
        .map(
          (d) => DocumentPrintConfig(
            document: d,
            copies: _globalCopies,
            isColor: _globalIsColor,
            paperSize: _globalPaperSize,
            orientation: _globalOrientation,
            sides: _globalSides,
            hasCustomSettings: false,
          ),
        )
        .toList();

    _loadPricing();

    _unregisterDrop = WebDragDropService.register(
      onDragStateChange: (dragging) {
        if (mounted &&
            ModalRoute.of(context)?.isCurrent == true &&
            _isDragging != dragging) {
          setState(() => _isDragging = dragging);
        }
      },
      onFileDropped: (name, bytes) async {
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          await _handleDroppedFile(name, bytes);
        }
      },
    );
  }

  Future<void> _loadPricing() async {
    if (_pricingFailed) {
      setState(() {
        _pricingFailed = false;
        _errorMessage = null;
      });
    }
    try {
      final pricing = await _apiService.fetchPricing();
      if (!mounted) return;
      setState(() {
        _pricing = pricing;
        _configs = _configs.map((c) => c.copyWith(pricing: pricing)).toList();
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _pricingFailed = true;
          _errorMessage = 'Prices could not be loaded.';
        });
      }
    }
  }

  @override
  void dispose() {
    for (final config in _configs) {
      if (!widget.documents.contains(config.document)) {
        DocumentBytesCache.remove(config.document.id);
      }
    }
    _unregisterDrop();
    super.dispose();
  }

  /// With one file, the settings beside it are that file's settings.
  bool get _single => _configs.length == 1;

  void _adoptSingleSettings() {
    if (!_single) return;
    final only = _configs.first;
    _globalCopies = only.copies;
    _globalOrientation = only.orientation;
    _globalSides = only.sides;
    _configs.first = only.copyWith(
      hasCustomSettings: false,
      hasCustomCopies: false,
    );
  }

  void _applyGlobalSettingsToDefaults() {
    for (int i = 0; i < _configs.length; i++) {
      final c = _configs[i];
      final ownLayout = !_single && c.hasCustomSettings;
      final ownCopies = !_single && c.hasCustomCopies;
      _configs[i] = c.copyWith(
        // Colour and paper size apply to the whole order: one printer prints it.
        isColor: _globalIsColor,
        paperSize: _globalPaperSize,
        copies: ownCopies ? c.copies : _globalCopies,
        orientation: ownLayout ? c.orientation : _globalOrientation,
        sides: ownLayout ? c.sides : _globalSides,
      );
    }
  }

  void _updateGlobalSetting(VoidCallback update) {
    setState(() {
      update();
      _applyGlobalSettingsToDefaults();
    });
  }

  void _setDocumentCopies(int index, int copies) => setState(
    () => _configs[index] = _configs[index].copyWith(
      copies: copies,
      hasCustomCopies: copies != _globalCopies,
    ),
  );

  double get _totalEstimatedTotal {
    return _configs.fold(0.0, (sum, c) => sum + c.estimatedCost) +
        (_pricing?.baseFee ?? 0);
  }

  int get _totalCalculatedPages {
    return _configs.fold(0, (sum, c) => sum + (c.calculatedPages * c.copies));
  }

  Future<void> _openDocumentEditor(int index) async {
    final result = await Navigator.push<DocumentPrintConfig>(
      context,
      MaterialPageRoute(
        builder: (_) => DocumentEditorScreen(
          initialConfig: _configs[index],
          defaultConfig: _configs[index].copyWith(
            copies: _globalCopies,
            isColor: _globalIsColor,
            paperSize: _globalPaperSize,
            orientation: _globalOrientation,
            sides: _globalSides,
            rangeOption: 'all',
            customRange: '',
            hasCustomSettings: false,
            hasCustomCopies: false,
          ),
        ),
      ),
    );

    if (result != null && mounted) {
      setState(() {
        _configs[index] = result.copyWith(
          isColor: _globalIsColor,
          paperSize: _globalPaperSize,
        );
        _adoptSingleSettings();
      });
    }
  }

  void _removeDocument(int index) {
    if (_configs.length <= 1) return;

    setState(() {
      final id = _configs.removeAt(index).document.id;
      _adoptSingleSettings();
      _apiService.discardUpload(id);
      widget.onRemoved?.call(id);
    });
  }

  Future<void> _appendFile(String name, Uint8List bytes) async {
    final file = preparePrintFile(name, bytes);
    final doc = await _apiService.uploadDocumentBytes(
      bytes: file.bytes,
      filename: file.name,
    );
    if (!mounted) return;
    // The server turned a Word file into the PDF it previews.
    if (!file.name.toLowerCase().endsWith('.docx')) {
      DocumentBytesCache.put(doc.id, file.bytes);
    }
    setState(
      () => _configs.add(
        DocumentPrintConfig(
          document: doc,
          pricing: _pricing,
          copies: _globalCopies,
          isColor: _globalIsColor,
          paperSize: _globalPaperSize,
          orientation: _globalOrientation,
          sides: _globalSides,
          hasCustomSettings: false,
        ),
      ),
    );
  }

  Future<void> _addDocuments(Future<void> Function() operation) async {
    if (_isUploadingMore) return;
    if (_configs.length >= maxOrderFiles) {
      setState(() => _errorMessage = orderFileLimitMessage);
      return;
    }
    setState(() {
      _isUploadingMore = true;
      _errorMessage = null;
    });
    try {
      await operation();
    } on PrintFileError catch (error) {
      if (mounted) setState(() => _errorMessage = error.message);
    } catch (error) {
      if (mounted) {
        setState(
          () => _errorMessage = userError(
            error,
            fallback: 'Unable to add the file.',
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isUploadingMore = false);
    }
  }

  Future<void> _pickMoreFiles() => _addDocuments(() async {
    final files = await pickPrintFiles();
    if (!mounted) return;
    if (_configs.length + files.length > maxOrderFiles) {
      throw const PrintFileError(orderFileLimitMessage);
    }
    for (final file in files) {
      final bytes = await file.readAsBytes();
      if (!mounted) return;
      await _appendFile(file.name, bytes);
    }
  });

  Future<void> _handleDroppedFile(String filename, Uint8List bytes) =>
      _addDocuments(() => _appendFile(filename, bytes));

  void _continueToSummary() {
    if (_pricing == null) return;
    final empty = _configs.where((c) => c.calculatedPages == 0).firstOrNull;
    if (empty != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppMessages.noPagesIn(empty.document.filename))),
      );
      return;
    }
    if (_configs.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please upload at least one document.')),
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => OrderSummaryScreen(
          configs: _configs,
          primaryDocument: _configs.first.document,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      appBar: AppBar(
        actions: const [HelpAction(), UserAction()],
        title: const Text('Print Settings'),
        backgroundColor: AppTheme.surfaceWhite,
        elevation: 0,
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, color: AppTheme.border),
        ),
      ),
      body: UiProcessingOverlay(
        isProcessing: _isUploadingMore,
        title: 'Uploading Document',
        message: 'Adding file to print job...',
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 900;
            final gutter = constraints.maxWidth < 600 ? 16.0 : 24.0;
            final notices = [
              if (_isDragging) _buildDropNotice(),
              if (_errorMessage != null) _buildErrorBanner(),
            ];
            Widget inset(Widget child) => Padding(
              padding: EdgeInsets.symmetric(horizontal: gutter),
              child: child,
            );
            return SingleChildScrollView(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: wide ? 1080 : 680),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final notice in notices) ...[
                        inset(notice),
                        const SizedBox(height: 14),
                      ],
                      if (wide)
                        inset(
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                flex: 6,
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    _buildDocumentsHeader(),
                                    const SizedBox(height: 12),
                                    for (final (index, c)
                                        in _configs.indexed) ...[
                                      if (index > 0) const SizedBox(height: 12),
                                      _buildDocumentCard(c, index),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 24),
                              Expanded(flex: 5, child: _buildSettingsCard()),
                            ],
                          ),
                        )
                      else ...[
                        inset(_buildDocumentsHeader()),
                        const SizedBox(height: 12),
                        if (_single)
                          inset(_buildDocumentCard(_configs.first, 0))
                        else
                          _buildDocumentStrip(constraints.maxWidth, gutter),
                        const SizedBox(height: 16),
                        inset(_buildSettingsCard()),
                      ],
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
      // Bottom bar
      bottomNavigationBar: _buildBottomBar(),
    );
  }

  Widget _buildDropNotice() => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: AppTheme.primarySurface,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: AppTheme.primary, width: 1.75),
    ),
    child: const Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.file_download_rounded, color: AppTheme.primary, size: 20),
        SizedBox(width: 8),
        Text(
          'Drop files to add',
          style: TextStyle(
            color: AppTheme.primary,
            fontWeight: FontWeight.w600,
            fontSize: 13,
          ),
        ),
      ],
    ),
  );

  Widget _buildErrorBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.dangerSurface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.dangerBorder),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.error_outline_rounded,
            size: 15,
            color: AppTheme.danger,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _errorMessage!,
              style: const TextStyle(fontSize: 12, color: AppTheme.danger),
            ),
          ),
          Pressable(
            label: 'Dismiss',
            minSize: 32,
            onTap: () => setState(() => _errorMessage = null),
            child: const Icon(
              Icons.close_rounded,
              size: 15,
              color: AppTheme.danger,
            ),
          ),
        ],
      ),
    );
  }

  static final _cardDecoration = BoxDecoration(
    color: AppTheme.surfaceWhite,
    borderRadius: BorderRadius.circular(20),
    border: Border.all(color: AppTheme.border),
    boxShadow: AppTheme.cardShadow,
  );

  Widget _buildSettingsCard() {
    const gap = SizedBox(height: 20);
    return Container(
      decoration: _cardDecoration,
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: SettingTitle(_single ? 'Copies' : 'Copies of each file'),
              ),
              CopiesStepper(
                value: _globalCopies,
                onChanged: (v) => _updateGlobalSetting(() => _globalCopies = v),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Divider(height: 1, color: AppTheme.border),
          const SizedBox(height: 18),
          ColorChoice(
            isColor: _globalIsColor,
            monoRate: _pricing?.monochromeRate,
            colorRate: _pricing?.colorRate,
            onChanged: (v) => _updateGlobalSetting(() => _globalIsColor = v),
          ),
          gap,
          SidesChoice(
            sides: _globalSides,
            onChanged: (v) => _updateGlobalSetting(() => _globalSides = v),
          ),
          gap,
          OrientationChoice(
            orientation: _globalOrientation,
            onChanged: (v) =>
                _updateGlobalSetting(() => _globalOrientation = v),
          ),
          gap,
          PaperChoice(
            paper: _globalPaperSize,
            onChanged: (v) => _updateGlobalSetting(() => _globalPaperSize = v),
          ),
        ],
      ),
    );
  }

  Widget _buildDocumentsHeader() => Row(
    children: [
      Expanded(
        child: Text(
          '${_configs.length} ${_single ? 'document' : 'documents'}',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
      ),
      OutlinedButton.icon(
        onPressed: _isUploadingMore ? null : _pickMoreFiles,
        icon: const Icon(Icons.add_rounded, size: 18),
        label: const Text('Add file'),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppTheme.primary,
          backgroundColor: AppTheme.surfaceWhite,
          minimumSize: const Size(0, 42),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          side: const BorderSide(color: AppTheme.border),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
      ),
    ],
  );

  /// Several files side by side, so the settings below stay in reach.
  Widget _buildDocumentStrip(double maxWidth, double gutter) =>
      ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: PointerDeviceKind.values.toSet(),
          scrollbars: false,
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          padding: EdgeInsets.symmetric(horizontal: gutter),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, c) in _configs.indexed) ...[
                  if (index > 0) const SizedBox(width: 12),
                  SizedBox(
                    // Leaves the next card showing at the edge.
                    width: math.min(340, maxWidth - gutter * 2 - 28),
                    child: _buildDocumentCard(c, index),
                  ),
                ],
              ],
            ),
          ),
        ),
      );

  /// How this file differs from the settings shared by the order.
  String _differences(DocumentPrintConfig c) => [
    if (c.rangeOption != 'all')
      c.isCustomRange ? 'Pages ${c.customRange}' : c.pageRangeDescription,
    if (c.orientation != _globalOrientation)
      c.orientation == 'landscape' ? 'Landscape' : 'Portrait',
    if (c.sides != _globalSides) c.sides == 'one-sided' ? '1-Sided' : '2-Sided',
  ].join(' \u00b7 ');

  Widget _buildDocumentCard(DocumentPrintConfig c, int index) {
    final doc = c.document;
    final differences = _differences(c);
    return Container(
      key: ValueKey(doc.id),
      decoration: _cardDecoration,
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Pressable(
            label: 'Preview ${doc.filename}',
            radius: 10,
            onTap: () => showDocumentPreview(context, c),
            child: Container(
              width: 96,
              height: 122,
              padding: const EdgeInsets.fromLTRB(8, 8, 4, 4),
              decoration: BoxDecoration(
                color: const Color(0xFFEAF1FD),
                borderRadius: BorderRadius.circular(10),
              ),
              child: RealDocumentPreview.of(c, isThumbnail: true),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            doc.filename,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              height: 1.4,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${doc.pages} ${doc.pages == 1 ? 'page' : 'pages'} \u00b7 ${doc.formattedSize}',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!_single)
                      Pressable(
                        label: 'Remove ${doc.filename}',
                        minSize: 36,
                        onTap: () => _removeDocument(index),
                        child: const Icon(
                          Icons.close_rounded,
                          size: 18,
                          color: AppTheme.textMuted,
                        ),
                      ),
                  ],
                ),
                if (differences.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      differences,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.primary,
                      ),
                    ),
                  ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _cardAction(
                      icon: Icons.tune_rounded,
                      text: 'Edit',
                      label: 'Edit ${doc.filename}',
                      onTap: () => _openDocumentEditor(index),
                    ),
                    _cardAction(
                      icon: Icons.visibility_outlined,
                      text: 'Preview',
                      label: 'Open preview of ${doc.filename}',
                      onTap: () => showDocumentPreview(context, c),
                    ),
                  ],
                ),
                if (!_single) ...[
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        CopiesStepper(
                          compact: true,
                          of: doc.filename,
                          value: c.copies,
                          onChanged: (v) => _setDocumentCopies(index, v),
                        ),
                        if (_pricing != null)
                          Text(
                            '\u20b9${c.estimatedCost.toStringAsFixed(2)}',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _cardAction({
    required IconData icon,
    required String text,
    required String label,
    required VoidCallback onTap,
  }) => Pressable(
    label: label,
    radius: 11,
    onTap: onTap,
    child: Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: AppTheme.primarySurface,
        borderRadius: BorderRadius.circular(11),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 17, color: AppTheme.primary),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: AppTheme.primaryDark,
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _buildBottomBar() => PrintActionBar(
    details:
        '${_configs.length} ${_configs.length == 1 ? 'file' : 'files'} \u00b7 '
        '$_totalCalculatedPages ${_totalCalculatedPages == 1 ? 'page' : 'pages'}',
    amount: _pricing != null
        ? '\u20b9${_totalEstimatedTotal.toStringAsFixed(2)}'
        : _pricingFailed
        ? 'Prices unavailable'
        : 'Loading prices',
    action: _pricingFailed ? 'Retry' : 'Continue',
    onPressed: _pricingFailed
        ? _loadPricing
        : _pricing == null || _isUploadingMore
        ? null
        : _continueToSummary,
  );
}
