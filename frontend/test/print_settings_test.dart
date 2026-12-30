import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/config/theme.dart';
import 'package:frontend/models/document.dart';
import 'package:frontend/screens/document_editor_screen.dart';
import 'package:frontend/screens/print_options_screen.dart';
import 'package:frontend/widgets/page_picker.dart';
import 'package:frontend/widgets/print_choices.dart';
import 'package:frontend/widgets/real_document_preview.dart';

UploadedDocument _doc(String name, {int pages = 5}) => UploadedDocument(
  documentId: name,
  originalFilename: '$name.pdf',
  pages: pages,
  size: 2048,
  status: 'UPLOADED',
);

Future<void> _open(
  WidgetTester tester,
  Widget home, {
  double width = 390,
  double height = 1800,
}) async {
  tester.view.physicalSize = Size(width, height);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: AppTheme.userTheme, home: home));
  await tester.pumpAndSettle();
}

RealDocumentPreview _preview(WidgetTester tester, [int index = 0]) =>
    tester.widget(find.byType(RealDocumentPreview).at(index));

Future<void> _tapText(WidgetTester tester, String text) async {
  await tester.ensureVisible(find.text(text).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(text).first);
  await tester.pumpAndSettle();
}

Finder _label(String label) => find.bySemanticsLabel(label);

void main() {
  test('Ticked pages are written as ranges', () {
    expect(pageRangeText([5, 1, 2, 3]), '1-3, 5');
    expect(pageRangeText([2, 2, 4]), '2, 4');
    expect(pageRangeText([]), '');
  });

  for (final width in [320.0, 390.0, 768.0, 1280.0]) {
    testWidgets('Settings and editor fit at $width', (tester) async {
      await _open(
        tester,
        PrintOptionsScreen(
          documents: [_doc('A very long file name for a report'), _doc('b')],
        ),
        width: width,
        height: 740,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(_label('Edit A very long file name for a report.pdf'));
      await tester.pumpAndSettle();
      expect(find.byType(DocumentEditorScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('The preview follows colour, copies and orientation', (
    tester,
  ) async {
    await _open(tester, PrintOptionsScreen(documents: [_doc('a')]));
    expect(_preview(tester).isColor, isFalse);
    expect(_preview(tester).copies, 1);

    await _tapText(tester, 'Color');
    expect(_preview(tester).isColor, isTrue);

    for (var i = 0; i < 2; i++) {
      await tester.tap(_label('More copies'));
      await tester.pumpAndSettle();
    }
    expect(_preview(tester).copies, 3);

    await _tapText(tester, 'Landscape');
    expect(_preview(tester).isLandscape, isTrue);
  });

  testWidgets('A page range does not stop later settings from applying', (
    tester,
  ) async {
    await _open(tester, PrintOptionsScreen(documents: [_doc('a')]));
    await tester.tap(_label('Edit a.pdf'));
    await tester.pumpAndSettle();
    await _tapText(tester, 'Odd');
    await tester.tap(_label('More copies'));
    await tester.pumpAndSettle();
    await _tapText(tester, 'Apply Settings');

    CopiesStepper copies() => tester.widget(find.byType(CopiesStepper));
    expect(copies().value, 2);
    expect(_preview(tester).selectedPages, [1, 3, 5]);

    await _tapText(tester, 'Landscape');
    expect(_preview(tester).isLandscape, isTrue);
    expect(_preview(tester).selectedPages, [1, 3, 5]);
  });

  testWidgets('A file keeps its own copies until it is the only one', (
    tester,
  ) async {
    await _open(
      tester,
      PrintOptionsScreen(documents: [_doc('a'), _doc('b')]),
      width: 1280,
    );
    await tester.tap(_label('More copies of a.pdf'));
    await tester.pumpAndSettle();
    expect(_preview(tester).copies, 2);
    expect(_preview(tester, 1).copies, 1);

    for (var i = 0; i < 3; i++) {
      await tester.tap(_label('More copies'));
      await tester.pumpAndSettle();
    }
    expect(_preview(tester).copies, 2);
    expect(_preview(tester, 1).copies, 4);

    await tester.tap(_label('Remove b.pdf'));
    await tester.pumpAndSettle();
    expect(tester.widget<CopiesStepper>(find.byType(CopiesStepper)).value, 2);
  });

  testWidgets('Pages can be chosen by sight', (tester) async {
    await _open(
      tester,
      DocumentEditorScreen(
        initialConfig: DocumentPrintConfig(document: _doc('a')),
      ),
    );
    await _tapText(tester, 'Choose pages');
    await tester.tap(_label('Page 2'));
    await tester.tap(_label('Page 4'));
    await tester.pumpAndSettle();
    expect(find.text('3 of 5 selected'), findsOneWidget);
    await _tapText(tester, 'Use 3 pages');
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '1, 3, 5',
    );
    expect(_preview(tester).selectedPages, [1, 3, 5]);
  });

  testWidgets('An invalid range is refused and still shows the document', (
    tester,
  ) async {
    await _open(
      tester,
      DocumentEditorScreen(
        initialConfig: DocumentPrintConfig(document: _doc('a')),
      ),
    );
    await _tapText(tester, 'Custom');
    await tester.enterText(find.byType(TextField), '9-12');
    await tester.pumpAndSettle();
    expect(_preview(tester).selectedPages, isNull);
    await _tapText(tester, 'Apply Settings');
    expect(find.byType(DocumentEditorScreen), findsOneWidget);
  });

  testWidgets('Quick taps are all counted', (tester) async {
    await _open(tester, PrintOptionsScreen(documents: [_doc('a')]));
    for (var i = 0; i < 4; i++) {
      await tester.tap(_label('More copies'));
    }
    await tester.pumpAndSettle();
    expect(_preview(tester).copies, 5);
  });

  for (final (start, label, end) in [
    (2, 'Fewer copies', 1),
    (99, 'More copies', 100),
  ]) {
    testWidgets('$label stops at $end', (tester) async {
      var value = start;
      await _open(
        tester,
        StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: CopiesStepper(
              value: value,
              onChanged: (v) => setState(() => value = v),
            ),
          ),
        ),
      );
      for (var i = 0; i < 3; i++) {
        await tester.tap(_label(label), warnIfMissed: false);
        await tester.pumpAndSettle();
      }
      expect(value, end);
    });
  }
}
