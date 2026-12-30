import 'package:flutter/foundation.dart';

import '../models/pricing.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../config/api_config.dart';
import '../models/print_server.dart';
import '../models/document.dart';
import '../models/order.dart';
import '../models/payment.dart';
import 'session_store.dart';
import 'document_bytes_cache.dart';
import 'customer_auth_service.dart';
import 'api_error.dart';

class ApiService {
  static final ApiService _instance = ApiService._internal();
  factory ApiService() => _instance;
  ApiService._internal();
  Future<String>? _pendingSession;
  String get _baseUrl => ApiConfig.backendUrl;
  String get _sessionKey => 'customer-session:$_baseUrl';

  dynamic _decode(http.Response response) {
    dynamic data;
    try {
      data = jsonDecode(response.body);
    } on FormatException {
      throw ApiError.fromResponse(null, statusCode: response.statusCode);
    }
    if (response.statusCode >= 400) {
      if (data is! Map) {
        throw ApiError.fromResponse(null, statusCode: response.statusCode);
      }
      if (data['error'] == 'UNSUPPORTED_OPTIONS') {
        if (data['message'] == 'This printer does not support color.') {
          throw const ApiError('Color printing unavailable at this station.');
        }
        if (data['message'] == 'This printer does not support duplex.') {
          throw const ApiError(
            'Double-sided printing unavailable at this station.',
          );
        }
      }
      throw ApiError.fromResponse(data, statusCode: response.statusCode);
    }
    return data;
  }

  Future<bool> isApkAvailable() async {
    final response = await http
        .get(Uri.parse('$_baseUrl/api/downloads/availability'))
        .timeout(const Duration(seconds: 10));
    return _decode(response)['available'] == true;
  }

  Future<PrintPricing> fetchPricing() async {
    final response = await http
        .get(Uri.parse('$_baseUrl/api/print-servers/pricing'))
        .timeout(const Duration(seconds: 10));
    return PrintPricing.fromJson(Map<String, dynamic>.from(_decode(response)));
  }

  Future<List<Map<String, dynamic>>> getDepartments() async {
    final response = await http
        .get(Uri.parse('$_baseUrl/api/departments/public'))
        .timeout(const Duration(seconds: 10));
    if (response.statusCode >= 400) {
      throw const ApiError('Failed to load departments from database.');
    }
    final List<dynamic> decoded = jsonDecode(response.body);
    return decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }

  /// Set in tests to exercise the browser's move from saved tokens to cookies.
  @visibleForTesting
  static bool usesCookies = kIsWeb;

  /// The saved guest token, or null when there is none that can still be used.
  String? _savedToken() {
    try {
      final value = jsonDecode(readSessionValue(_sessionKey) ?? 'null');
      if (value is! Map) return null;
      final token = value['token'];
      if (token is! String || token.isEmpty) return null;
      final expiry = DateTime.tryParse('${value['expiresAt']}');
      final ended = expiry != null && expiry.isBefore(DateTime.now());
      return ended ? null : token;
    } on FormatException {
      return null;
    }
  }

  Future<String> _token() async {
    final saved = _savedToken();
    final needsCookie =
        usesCookies &&
        saved != null &&
        saved != 'sess_browser_cookie_reference';
    if (saved != null && !needsCookie) return saved;
    final pending = _pendingSession ??= _startSession(saved);
    try {
      return await pending;
    } finally {
      if (identical(_pendingSession, pending)) _pendingSession = null;
    }
  }

  /// Starts a guest session, or moves the [saved] one from an older version into a
  /// cookie. A saved session the server refuses is replaced; one it could not check,
  /// such as while offline, is kept because it may own files and orders.
  Future<String> _startSession(String? saved) async {
    Future<http.Response> request(
      String query, [
      Map<String, String>? headers,
    ]) => http
        .post(Uri.parse('$_baseUrl/api/sessions$query'), headers: headers)
        .timeout(const Duration(seconds: 10));
    var response = saved == null
        ? await request('')
        : await request('?migrate=true', {'X-Customer-Session': saved});
    if (saved != null && const {401, 422}.contains(response.statusCode)) {
      response = await request('');
    }
    final data = _decode(response);
    await writeSessionValue(_sessionKey, jsonEncode(data));
    return data['token'] as String;
  }

  Future<Map<String, String>> _headers() async {
    final session = await _token();
    final customerAuth = CustomerAuthService();
    final token = await customerAuth.getValidAccessToken();
    if (token != null) {
      return {
        'Authorization': 'Bearer $token',
        'X-Customer-Session': session,
        'Content-Type': 'application/json',
      };
    }
    return {
      'Authorization': 'Bearer $session',
      'X-Customer-Session': session,
      'Content-Type': 'application/json',
    };
  }

  /// Sends a customer request, replacing a session the server no longer accepts.
  ///
  /// Browsers hold credentials in cookies this app cannot read, so a session can end
  /// (expiry, sign-out in another tab, cleared cookies) while still looking valid here.
  /// A 401 is raised before any work is done, so the request is safe to repeat.
  /// [guestAllowed] lets it continue as a guest once an account's sign-in has ended.
  Future<http.Response> _send(
    Future<http.Response> Function(Map<String, String> headers) request, {
    bool guestAllowed = false,
  }) async {
    final auth = CustomerAuthService();
    for (var attempt = 1; ; attempt++) {
      final headers = await _headers();
      final account = auth.validCachedAccessToken;
      final guest = readSessionValue(_sessionKey);
      final response = await request(headers);
      if (response.statusCode != 401 || attempt == 3) return response;

      final code = _errorCode(response);
      if (code != 'SESSION_EXPIRED' && auth.isLoggedIn) {
        if (await auth.renewAccess(account)) continue;
        if (auth.isLoggedIn || !guestAllowed) return response;
        continue;
      }
      // Only these codes mean the guest session itself ended. Dropping a live one
      // would strand the files uploaded under it.
      if (code != 'SESSION_EXPIRED' && code != 'SESSION_REVOKED') {
        return response;
      }
      if (readSessionValue(_sessionKey) == guest) {
        await clearSessionValue(_sessionKey);
      }
    }
  }

  static String? _errorCode(http.Response response) {
    try {
      final data = jsonDecode(response.body);
      return data is Map && data['error'] is String ? data['error'] : null;
    } on FormatException {
      return null;
    }
  }

  Future<void> endSession() async {
    DocumentBytesCache.clear();
    try {
      _decode(
        await http
            .delete(
              Uri.parse('$_baseUrl/api/sessions/current'),
              headers: await _headers(),
            )
            .timeout(const Duration(seconds: 10)),
      );
    } finally {
      await clearSessionValue(_sessionKey);
      await clearSessionValue('pending-order:$_baseUrl');
    }
  }

  bool get hasSession => readSessionValue(_sessionKey) != null;

  /// After an account signs out, ends this browser's guest session unless a paid,
  /// uncollected guest order still needs it to show its release code.
  Future<void> endGuestSessionIfIdle() async {
    if (!hasSession) return;
    const unfinished = {
      'PAID',
      'JOB_QUEUED',
      'WAITING_FOR_OTP',
      'RELEASED',
      'PRINTING',
    };
    try {
      // Signed out, so this lists only orders the guest session itself owns.
      final orders = await listOrders();
      if (orders.any((o) => unfinished.contains(o.status.toUpperCase()))) {
        return;
      }
      await endSession();
    } catch (_) {
      // Sign-out already finished; the server still blocks account records.
    }
  }

  /// One page of an uploaded document as an image.
  Future<Uint8List> fetchPagePreview(String id, int page, int dpi) async {
    final response = await _send(
      (headers) => http
          .get(
            Uri.parse(
              '$_baseUrl/api/documents/${Uri.encodeComponent(id)}/preview?page=$page&dpi=$dpi',
            ),
            headers: headers,
          )
          .timeout(const Duration(seconds: 30)),
    );
    if (response.statusCode != 200) _decode(response);
    return response.bodyBytes;
  }

  Future<bool> checkHealth() async {
    try {
      return (await http
                  .get(Uri.parse('$_baseUrl/health'))
                  .timeout(const Duration(seconds: 4)))
              .statusCode ==
          200;
    } catch (_) {
      return false;
    }
  }

  Future<List<Map<String, dynamic>>> fetchDepartments() async {
    final response = await http
        .get(Uri.parse('$_baseUrl/api/departments/public'))
        .timeout(const Duration(seconds: 8));
    final decoded = _decode(response);
    if (decoded is List) {
      return decoded.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    }
    return [];
  }

  Future<List<PrintServer>> fetchPrintServers({int? departmentId}) async {
    final uri = departmentId != null
        ? Uri.parse('$_baseUrl/api/print-servers?department_id=$departmentId')
        : Uri.parse('$_baseUrl/api/print-servers');
    final response = await http.get(uri).timeout(const Duration(seconds: 8));
    return (_decode(response) as List)
        .map((j) => PrintServer.fromJson(j))
        .toList();
  }

  Future<List<Printer>> getOrderPrinters(String orderId) async {
    final uri = Uri.parse('$_baseUrl/api/orders/$orderId/printers');
    final response = await _send(
      (headers) =>
          http.get(uri, headers: headers).timeout(const Duration(seconds: 8)),
    );
    return (_decode(response) as List).map((j) => Printer.fromJson(j)).toList();
  }

  Future<PrintServer> getPrintServer(String id) async => PrintServer.fromJson(
    _decode(
      await http
          .get(Uri.parse('$_baseUrl/api/print-servers/$id'))
          .timeout(const Duration(seconds: 8)),
    ),
  );

  Future<bool> canReuseUpload(String id) async {
    final response = await _send(
      guestAllowed: true,
      (headers) => http
          .get(
            Uri.parse('$_baseUrl/api/documents/${Uri.encodeComponent(id)}'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 10)),
    );
    if (response.statusCode == 404 || response.statusCode == 410) return false;
    return _decode(response)['status'] == 'ACTIVE';
  }

  Future<void> discardUpload(String id) async {
    DocumentBytesCache.remove(id);
    try {
      await http
          .delete(
            Uri.parse('$_baseUrl/api/documents/${Uri.encodeComponent(id)}'),
            headers: await _headers(),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      // The server also expires abandoned uploads if this request cannot reach it.
    }
  }

  Future<UploadedDocument> uploadDocumentBytes({
    required List<int> bytes,
    required String filename,
  }) async {
    final extension = filename.split('.').last.toLowerCase();
    final mime = extension == 'png'
        ? 'image/png'
        : ['jpg', 'jpeg'].contains(extension)
        ? 'image/jpeg'
        : extension == 'docx'
        ? 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
        : 'application/pdf';
    final response = await _send(guestAllowed: true, (headers) async {
      // A multipart request is single-use, and sets its own content type.
      final request =
          http.MultipartRequest(
              'POST',
              Uri.parse('$_baseUrl/api/documents/upload'),
            )
            ..headers.addAll({...headers}..remove('Content-Type'))
            ..files.add(
              http.MultipartFile.fromBytes(
                'file',
                bytes,
                filename: filename,
                contentType: MediaType.parse(mime),
              ),
            );
      return http.Response.fromStream(
        await request.send().timeout(const Duration(minutes: 3)),
      );
    });
    return UploadedDocument.fromJson(_decode(response));
  }

  Future<UploadedDocument> uploadDocument(File file) async =>
      uploadDocumentBytes(
        bytes: await file.readAsBytes(),
        filename: file.path.split(RegExp(r'[\\/]')).last,
      );

  Future<PrintOrder> createOrder({
    required String documentId,
    required String printServerId,
    required PrintSettings printSettings,
    List<Map<String, dynamic>>? items,
    String? rollNumber,
    String? department,
  }) async {
    final user = CustomerAuthService().currentUser;
    final rNum = rollNumber ?? user?.rollNumber;
    final dept = department ?? user?.department;
    final userEmail = user?.email;

    final payload = {
      'documentId': documentId,
      'printServerId': printServerId,
      'settings': printSettings.toJson(),
      if (items != null && items.isNotEmpty) 'items': items,
      if (rNum != null && rNum.isNotEmpty) 'rollNumber': rNum,
      if (dept != null && dept.isNotEmpty) 'department': dept,
      if (userEmail != null && userEmail.isNotEmpty) 'email': userEmail,
    };
    final canonical = jsonEncode(payload);
    final saved = readSessionValue('pending-order:$_baseUrl');
    final previous = saved == null ? null : jsonDecode(saved);
    final key = previous != null && previous['payload'] == canonical
        ? previous['key'] as String
        : List.generate(
            24,
            (_) =>
                Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
          ).join();
    await writeSessionValue(
      'pending-order:$_baseUrl',
      jsonEncode({'key': key, 'payload': canonical}),
    );
    final response = await _send(
      (headers) => http
          .post(
            Uri.parse('$_baseUrl/api/orders'),
            headers: {...headers, 'Idempotency-Key': key},
            body: canonical,
          )
          .timeout(const Duration(seconds: 60)),
    );
    final createdOrder = PrintOrder.fromJson(_decode(response));
    return createdOrder;
  }

  Future<Map<String, dynamic>> checkActiveOrder({String? orderId}) async {
    final query = orderId != null && orderId.trim().isNotEmpty
        ? '?order_id=${Uri.encodeComponent(orderId.trim())}'
        : '';
    final uri = Uri.parse('$_baseUrl/api/orders/active$query');
    final response = await _send(
      (headers) =>
          http.get(uri, headers: headers).timeout(const Duration(seconds: 8)),
    );
    return Map<String, dynamic>.from(_decode(response));
  }

  Future<List<PrintOrder>> listOrders() async => (_decode(
    await _send(
      (headers) => http
          .get(Uri.parse('$_baseUrl/api/orders'), headers: headers)
          .timeout(const Duration(seconds: 10)),
    ),
  ) as List).map((j) => PrintOrder.fromJson(j)).toList();
  Future<void> restoreOrderDocument(String id, String documentId) async {
    _decode(
      await _send(
        (headers) => http
            .post(
              Uri.parse('$_baseUrl/api/orders/$id/restore-document'),
              headers: headers,
              body: jsonEncode({'documentId': documentId}),
            )
            .timeout(const Duration(seconds: 15)),
      ),
    );
  }

  Future<PrintOrder> getOrder(String id) async => PrintOrder.fromJson(
    _decode(
      await _send(
        (headers) => http
            .get(Uri.parse('$_baseUrl/api/orders/$id'), headers: headers)
            .timeout(const Duration(seconds: 10)),
      ),
    ),
  );
  Future<OrderOtp> getOrderOtp(String id) async => OrderOtp.fromJson(
    _decode(
      await _send(
        (headers) => http
            .get(Uri.parse('$_baseUrl/api/orders/$id/otp'), headers: headers)
            .timeout(const Duration(seconds: 10)),
      ),
    ),
  );

  Future<Map<String, dynamic>> cancelOrder(String id, {String? reason}) async {
    final payload = {'reason': reason ?? 'Customer cancelled order'};
    final response = await _send(
      (headers) => http
          .post(
            Uri.parse('$_baseUrl/api/orders/$id/cancel'),
            headers: headers,
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 15)),
    );
    return Map<String, dynamic>.from(_decode(response));
  }

  Future<PaymentInitiateResponse> createPaymentOrder(String id) =>
      createPayment(id);
  Future<Map<String, dynamic>> paymentCapabilities() async =>
      Map<String, dynamic>.from(
        _decode(
          await _send(
            (headers) => http
                .get(
                  Uri.parse('$_baseUrl/api/payments/capabilities'),
                  headers: headers,
                )
                .timeout(const Duration(seconds: 10)),
          ),
        ),
      );

  Future<PaymentInitiateResponse> createPayment(String id) async =>
      PaymentInitiateResponse.fromJson(
        await _post('/api/payments/create', {'orderId': id}),
      );
  Future<bool> verifyPayment({
    required String orderId,
    required String razorpayOrderId,
    required String razorpayPaymentId,
    required String razorpaySignature,
  }) async {
    final result = await _post('/api/payments/verify', {
      'orderId': orderId,
      'razorpayOrderId': razorpayOrderId,
      'razorpayPaymentId': razorpayPaymentId,
      'razorpaySignature': razorpaySignature,
    });
    return result['success'] == true;
  }

  Future<Map<String, dynamic>> reconcilePayment(String id) async {
    return Map<String, dynamic>.from(
      await _post('/api/payments/reconcile', {'orderId': id}),
    );
  }

  Future<void> releaseOrder(String id, String otp) async {
    await _post('/api/orders/$id/release', {'otp': otp});
  }

  Future<void> selectOrderPrinter({
    required String orderId,
    required String cupsPrinterName,
  }) async {
    _decode(
      await _send(
        (headers) => http
            .post(
              Uri.parse('$_baseUrl/api/orders/$orderId/printer'),
              headers: headers,
              body: jsonEncode({'cups_printer_name': cupsPrinterName}),
            )
            .timeout(const Duration(seconds: 15)),
      ),
    );
  }

  Future<dynamic> _post(String path, Map<String, dynamic> data) async =>
      _decode(
        await _send(
          (headers) => http
              .post(
                Uri.parse('$_baseUrl$path'),
                headers: headers,
                body: jsonEncode(data),
              )
              .timeout(const Duration(seconds: 35)),
        ),
      );
}
