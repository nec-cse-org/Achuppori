import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/config/api_config.dart';
import 'package:frontend/config/theme.dart';
import 'package:frontend/models/order.dart';
import 'package:frontend/screens/admin/job_detail_dialog.dart';
import 'package:frontend/screens/otp_release_screen.dart';
import 'package:frontend/services/api_service.dart';
import 'package:frontend/services/order_recovery_service.dart';
import 'package:frontend/services/session_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  setUpAll(() async {
    await SessionStore.write('admin_access_token', 'audit-test');
    await SessionStore.write(
      'customer-session:${ApiConfig.backendUrl}',
      '{"token":"guest-session"}',
    );
  });

  Map<String, dynamic> orderJson(bool locked) => {
    'id': 'order-1',
    'documentId': 'doc',
    'printServerId': 'station',
    'printSettings': {
      if (locked) 'cups_printer_name': 'queue',
      if (locked) 'printer_selection_locked': true,
    },
    'totalPages': 1,
    'copies': 1,
    'amount': 2,
    'currency': 'INR',
    'status': 'WAITING_FOR_OTP',
    'createdAt': '2026-12-29T10:00:00Z',
  };

  // Stored credentials are read outside the test clock.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> selectPrinter(
    WidgetTester tester, {
    required String error,
    required String message,
    required bool lockedElsewhere,
    required void Function() verify,
  }) async {
    var locked = false;
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: OtpReleaseScreen(
              orderId: 'order-1',
              loadOrder: () async => PrintOrder.fromJson(orderJson(locked)),
              loadOtp: () async => OrderOtp.fromJson({
                'orderId': 'order-1',
                'otp': locked ? '123456' : '',
                'printerSelectionLocked': locked,
                if (locked) 'selectedPrinter': 'queue',
              }),
            ),
          ),
        );
        await settle(tester);
        final button = find.byWidgetPredicate(
          (w) => w is FilledButton && w.onPressed != null,
        );
        await tester.tap(button.first);
        await settle(tester);
        verify();
        await tester.pumpWidget(const SizedBox());
        OrderRecoveryService().clearAll();
        await settle(tester);
      },
      () => MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/printers')) {
          return http.Response(
            jsonEncode([
              {
                'id': 'p',
                'cups_printer_name': 'queue',
                'display_name': 'Library printer',
                'printer_status': 'READY',
              },
            ]),
            200,
          );
        }
        if (path.endsWith('/orders/order-1/printer')) {
          locked = lockedElsewhere;
          return http.Response(
            jsonEncode({'error': error, 'message': message}),
            409,
          );
        }
        return http.Response(jsonEncode({'token': 'guest-session'}), 200);
      }),
    );
  }

  test('Upload sends the session headers and its own content type', () async {
    late http.BaseRequest sent;
    await http.runWithClient(
      () => ApiService().uploadDocumentBytes(
        bytes: '%PDF-1.4'.codeUnits,
        filename: 'a.pdf',
      ),
      () => MockClient((request) async {
        if (request.url.path.endsWith('/documents/upload')) {
          sent = request;
          return http.Response(
            jsonEncode({
              'documentId': 'd',
              'filename': 'a.pdf',
              'pageCount': 1,
              'fileSize': 8,
              'mimeType': 'application/pdf',
            }),
            201,
          );
        }
        return http.Response(jsonEncode({'token': 'guest-session'}), 201);
      }),
    );
    expect(sent.headers['Authorization'], startsWith('Bearer '));
    expect(sent.headers['X-Customer-Session'], isNotEmpty);
    expect(
      sent.headers['content-type'],
      startsWith('multipart/form-data; boundary='),
    );
  });

  testWidgets('Staff can settle an unconfirmed print', (tester) async {
    var status = 'PRINTING';
    final decisions = <Object?>[];
    await http.runWithClient(
      () async {
        await tester.pumpWidget(
          const MaterialApp(home: Scaffold(body: JobDetailDialog(jobId: 'x'))),
        );
        await settle(tester);
        expect(
          find.text('Print not confirmed. Check the printer.'),
          findsOneWidget,
        );
        expect(find.text('Mark printed'), findsOneWidget);
        await tester.tap(find.text('Refund'));
        await settle(tester);
        expect(find.text('Refund this order?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await settle(tester);
        expect(decisions, isEmpty);
        await tester.tap(find.text('Refund'));
        await settle(tester);
        await tester.tap(find.text('Refund').last);
        await settle(tester);
        expect(decisions, [
          {'printed': false},
        ]);
        expect(find.text('Mark printed'), findsNothing);
        expect(tester.takeException(), isNull);
      },
      () => MockClient((request) async {
        if (request.url.path.endsWith('/admin/jobs/x/resolve')) {
          decisions.add(jsonDecode(request.body));
          status = 'FINAL_FAILED';
          return http.Response('{}', 200);
        }
        return http.Response(
          jsonEncode({
            'id': 'x',
            'order_id': 'order',
            'document_name': 'Notes.pdf',
            'status': status,
            'needs_decision': status == 'PRINTING',
          }),
          200,
        );
      }),
    );
  });

  // One test: stored credentials share a queue that cannot cross test clocks.
  testWidgets('A refused printer is explained and never shown as locked', (
    tester,
  ) async {
    await selectPrinter(
      tester,
      error: 'PRINTER_UNAVAILABLE',
      message: 'This printer is not ready.',
      lockedElsewhere: false,
      verify: () {
        expect(find.textContaining('This printer is not ready.'), findsWidgets);
        expect(find.textContaining('locked. OTP ready'), findsNothing);
      },
    );
    // Chosen in another tab: the code appears without a reload.
    await selectPrinter(
      tester,
      error: 'PRINTER_LOCKED',
      message: 'Already confirmed.',
      lockedElsewhere: true,
      verify: () => expect(find.text('123456'), findsOneWidget),
    );
  });
}
