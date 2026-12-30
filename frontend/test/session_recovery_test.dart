// A session can end on the server while it still looks valid in the browser.
// The next request must replace it, never strand the customer or their files.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:frontend/config/api_config.dart';
import 'package:frontend/services/api_error.dart';
import 'package:frontend/services/api_service.dart';
import 'package:frontend/services/customer_auth_service.dart';
import 'package:frontend/services/document_bytes_cache.dart';
import 'package:frontend/services/session_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _access(String id) {
  String part(Object value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
  return '${part({})}.${part({'exp': exp, 'id': id})}.x';
}

const _cookie = 'sess_browser_cookie_reference';

/// Fake server that accepts only the credentials it currently knows.
class _Server {
  final Set<String> guests = {};
  final Set<String> accounts = {};
  bool refreshWorks = true;
  int sessionsStarted = 0;
  int uploads = 0;
  int refreshes = 0;
  int migrations = 0;
  bool outage = false;

  http.Response _error(int status, String code) =>
      http.Response(jsonEncode({'error': code, 'message': code}), status);

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    if (request.method == 'POST' && path.endsWith('/api/sessions')) {
      if (outage) return _error(503, 'UNAVAILABLE');
      if (request.url.queryParameters['migrate'] == 'true') {
        migrations++;
        if (!guests.contains(request.headers['X-Customer-Session'])) {
          return _error(401, 'SESSION_EXPIRED');
        }
        guests.add(_cookie);
        return http.Response(jsonEncode({'token': _cookie}), 201);
      }
      final token = 'sess_synthetic_guest_000${++sessionsStarted}';
      guests.add(token);
      return http.Response(jsonEncode({'token': token}), 201);
    }
    if (path.endsWith('/api/auth/refresh')) {
      refreshes++;
      if (!refreshWorks) return _error(401, 'INVALID_TOKEN');
      final token = _access('renewed$refreshes');
      accounts.add(token);
      return http.Response(
        jsonEncode({'access_token': token, 'refresh_token': 'refresh-2'}),
        200,
      );
    }
    final bearer = request.headers['Authorization']!.substring(7);
    final account = accounts.contains(bearer);
    if (!bearer.startsWith('sess_') && !account) {
      return _error(401, 'UNAUTHENTICATED');
    }
    if (!account && !guests.contains(bearer)) {
      return _error(401, 'SESSION_EXPIRED');
    }
    if (path.endsWith('/api/documents/upload')) {
      uploads++;
      return http.Response(
        jsonEncode({
          'documentId': 'doc-$uploads',
          'originalFilename': 'a.pdf',
          'pages': 1,
          'size': 4,
          'status': 'ACTIVE',
        }),
        201,
      );
    }
    if (path.endsWith('/api/payments/capabilities')) {
      if (!account) return _error(401, 'UNAUTHENTICATED');
      return http.Response('{"online":true}', 200);
    }
    return http.Response('[]', 200);
  }

  Future<T> run<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => MockClient(handle));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Server server;
  // The sign-in service keeps the client it was created with.
  http.runWithClient(
    CustomerAuthService.new,
    () => MockClient((request) => server.handle(request)),
  );
  final api = ApiService();
  final guestKey = 'customer-session:${ApiConfig.backendUrl}';

  Future<void> upload() async =>
      api.uploadDocumentBytes(bytes: [37, 80, 68, 70], filename: 'a.pdf');

  /// Opens a signed-in browser, then makes the server forget its access token.
  Future<void> signInThenForget() async {
    final token = _access('first');
    server.accounts.add(token);
    await writeSessionValue('student_auth_access_token', token);
    await writeSessionValue('student_auth_refresh_token', 'refresh-1');
    await writeSessionValue(
      'student_auth_user_profile',
      jsonEncode({
        'id': 1,
        'email': 'student@nec.edu.in',
        'full_name': 'Student',
        'role': 'USER',
        'is_active': true,
        'created_at': '2026-10-06T00:00:00Z',
      }),
    );
    await CustomerAuthService().init();
    await pumpEventQueue();
    expect(CustomerAuthService().isLoggedIn, isTrue);
    server.accounts.clear();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = _Server();
    await SessionStore.init();
    for (final key in [
      guestKey,
      'student_auth_access_token',
      'student_auth_refresh_token',
      'student_auth_user_profile',
    ]) {
      await clearSessionValue(key);
    }
    await CustomerAuthService().init();
  });

  test('A guest session the server forgot is replaced during upload', () async {
    await server.run(upload);
    server.guests.clear();
    await server.run(upload);
    expect(server.uploads, 2);
    expect(server.sessionsStarted, 2);
  });

  test(
    'Several requests on a forgotten session share one new session',
    () async {
      await server.run(upload);
      server.guests.clear();
      await server.run(() => Future.wait([upload(), upload(), upload()]));
      expect(server.uploads, 4);
      expect(server.sessionsStarted, 2);
    },
  );

  test('Needing an account keeps the guest session and its files', () async {
    await server.run(upload);
    final before = readSessionValue(guestKey);
    await expectLater(
      server.run(api.paymentCapabilities),
      throwsA(
        isA<ApiError>().having(
          (e) => e.message,
          'message',
          'Sign in to continue.',
        ),
      ),
    );
    expect(readSessionValue(guestKey), before);
    expect(server.sessionsStarted, 1);
  });

  test('A server that keeps refusing is not retried forever', () async {
    var calls = 0;
    await expectLater(
      http.runWithClient(
        upload,
        () => MockClient((request) async {
          if (request.url.path.endsWith('/api/sessions')) {
            return http.Response('{"token":"sess_synthetic_guest_0001"}', 201);
          }
          calls++;
          return http.Response('{"error":"SESSION_EXPIRED"}', 401);
        }),
      ),
      throwsA(isA<ApiError>()),
    );
    expect(calls, 3);
  });

  test(
    'A sign-in rejected early is renewed and the request completes',
    () async {
      await signInThenForget();
      await server.run(api.paymentCapabilities);
      expect(server.refreshes, 1);
      expect(CustomerAuthService().isLoggedIn, isTrue);
    },
  );

  test('An ended sign-in still uploads as a guest', () async {
    await signInThenForget();
    server.refreshWorks = false;
    await server.run(upload);
    expect(server.uploads, 1);
    expect(CustomerAuthService().isLoggedIn, isFalse);
  });

  test('An ended sign-in asks to sign in again before account work', () async {
    await signInThenForget();
    server.refreshWorks = false;
    await expectLater(
      server.run(api.paymentCapabilities),
      throwsA(
        isA<ApiError>().having(
          (e) => e.message,
          'message',
          'Sign in to continue.',
        ),
      ),
    );
  });

  group('A browser holding a session from an older version', () {
    const old = 'sess_saved_by_an_older_version_1';
    setUp(() async {
      ApiService.usesCookies = true;
      addTearDown(() => ApiService.usesCookies = false);
      await writeSessionValue(guestKey, jsonEncode({'token': old}));
    });

    test('replaces it when the server no longer knows it', () async {
      await server.run(() => Future.wait([upload(), upload()]));
      expect(server.uploads, 2);
      expect(server.migrations, 1);
      expect(server.sessionsStarted, 1);
      expect(readSessionValue(guestKey), isNot(contains(old)));
    });

    test('moves it to a cookie while it is still valid', () async {
      server.guests.add(old);
      await server.run(upload);
      await server.run(upload);
      expect((server.migrations, server.sessionsStarted), (1, 0));
      expect(jsonDecode(readSessionValue(guestKey)!)['token'], _cookie);
    });

    test('keeps it when the server could not check it', () async {
      server.outage = true;
      await expectLater(server.run(upload), throwsA(isA<ApiError>()));
      expect(readSessionValue(guestKey), contains(old));
    });
  });

  for (final damaged in ['{broken', 'null', '[]', '{"token":null}', '""']) {
    test('An unreadable saved session is replaced: $damaged', () async {
      await writeSessionValue(guestKey, damaged);
      await server.run(upload);
      expect(server.uploads, 1);
    });
  }

  test('A saved name without a sign-in is not shown as signed in', () async {
    await writeSessionValue(
      'student_auth_user_profile',
      jsonEncode({
        'id': 1,
        'email': 'student@nec.edu.in',
        'full_name': 'Student',
        'role': 'USER',
        'is_active': true,
        'created_at': '2026-10-06T00:00:00Z',
      }),
    );
    await CustomerAuthService().init();
    expect(CustomerAuthService().currentUser, isNull);
    expect(CustomerAuthService().userNotifier.value, isNull);
    expect(readSessionValue('student_auth_user_profile'), isNull);
  });

  test('A guest keeps earlier files in memory while uploading more', () async {
    await server.run(() async {
      await upload();
      DocumentBytesCache.put('doc-1', Uint8List.fromList([37, 80, 68, 70]));
      await upload();
      expect(DocumentBytesCache.has('doc-1'), isTrue);
    });
  });
}
