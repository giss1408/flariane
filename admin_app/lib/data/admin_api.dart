import 'package:dio/dio.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:intl/intl.dart';

import '../core/api_client.dart';
import 'models.dart';

class LoginResult {
  LoginResult({required this.status, required this.deviceId, this.deviceSecret, this.accessToken, this.refreshToken, this.authAccessToken, this.authRefreshToken});

  /// ok | device_pending | password_change (auth only: a temporary password must be replaced before anything else)
  final String status;
  final int deviceId;
  final String? deviceSecret;
  final String? accessToken;
  final String? refreshToken;

  /// auth only: the auth session this login came from (the refresh token is kept to END it at logout; the access token
  /// is only needed for the forced password change).
  final String? authAccessToken;
  final String? authRefreshToken;
}

class Tokens {
  Tokens(this.accessToken, this.refreshToken);

  final String accessToken;
  final String refreshToken;
}

/// One method per backend route used by the app. Throws [ApiException].
/// Reads the picked image into memory: `XFile.path` is a blob: URL on the web, so the file cannot be opened by path.
Future<MultipartFile> _imagePart(XFile file) async =>
    MultipartFile.fromBytes(await file.readAsBytes(), filename: file.name.isEmpty ? 'image.jpg' : file.name);

class AdminApi {
  AdminApi(this.client, {Dio? authDio, this.authBaseUrl = '', Dio? authSvcDio})
      // Refresh goes through a bare Dio: refreshing inside the main client's queued error
      // interceptor would deadlock if the refresh itself failed.
      : _authDio = authDio ??
            Dio(BaseOptions(
              baseUrl: client.dio.options.baseUrl,
              contentType: 'application/json',
              connectTimeout: const Duration(seconds: 60),
              receiveTimeout: const Duration(seconds: 60),
            )),
        _authSvc = authSvcDio ??
            (authBaseUrl.isEmpty
                ? null
                : Dio(BaseOptions(
                    baseUrl: authBaseUrl,
                    contentType: 'application/json',
                    connectTimeout: const Duration(seconds: 60),
                    receiveTimeout: const Duration(seconds: 60),
                  )));

  final ApiClient client;
  final Dio _authDio;
  final String authBaseUrl;
  final Dio? _authSvc;
  bool get authMode => _authSvc != null;

  /// With auth: sign in at auth first (password + authenticator code), then flariane exchanges the auth token for its own
  /// device-bound session ([completeAuthLogin]). Without: the legacy flariane login.
  Future<LoginResult> login({
    required String email,
    required String password,
    required String totp,
    required String deviceName,
    required String platform,
    int? deviceId,
    String? deviceSecret,
  }) async {
    if (authMode) {
      try {
        final res = await _authSvc!.post('/v1/login', data: {
          'email': email,
          'password': password,
          'product': 'flariane',
          'app': 'admin',
          if (totp.isNotEmpty) 'totp': totp,
        });
        final j = res.data as Map<String, dynamic>;
        if (j['must_change_password'] == true) {
          return LoginResult(status: 'password_change', deviceId: 0, authAccessToken: j['access_token'] as String, authRefreshToken: j['refresh_token'] as String);
        }
        return completeAuthLogin(
            authAccessToken: j['access_token'] as String,
            authRefreshToken: j['refresh_token'] as String,
            deviceName: deviceName,
            platform: platform,
            deviceId: deviceId,
            deviceSecret: deviceSecret);
      } catch (e) {
        throw toApiException(e);
      }
    }
    try {
      final res = await _authDio.post('/admin/auth/login', data: {
        'email': email,
        'password': password,
        'totp': totp,
        'device': {
          'device_id': deviceId,
          'device_secret': deviceSecret,
          'name': deviceName,
          'platform': platform,
        },
      });
      final j = res.data as Map<String, dynamic>;
      final tokens = j['tokens'] as Map<String, dynamic>?;
      return LoginResult(
        status: j['status'] as String,
        deviceId: j['device_id'] as int,
        deviceSecret: j['device_secret'] as String?,
        accessToken: tokens?['access_token'] as String?,
        refreshToken: tokens?['refresh_token'] as String?,
      );
    } catch (e) {
      throw toApiException(e);
    }
  }

  /// Exchanges an auth token for a flariane back-office session on this device. An unknown device is NOT approved by signing in
  /// at auth: the answer is `device_pending` until a super admin approves it. A pending device leaves no auth session behind.
  Future<LoginResult> completeAuthLogin({
    required String authAccessToken,
    required String authRefreshToken,
    required String deviceName,
    required String platform,
    int? deviceId,
    String? deviceSecret,
  }) async {
    try {
      final res = await _authDio.post('/admin/auth/sso-login',
          data: {
            'device': {'device_id': deviceId, 'device_secret': deviceSecret, 'name': deviceName, 'platform': platform},
          },
          options: Options(headers: {'Authorization': 'Bearer $authAccessToken'}));
      final j = res.data as Map<String, dynamic>;
      final tokens = j['tokens'] as Map<String, dynamic>?;
      final status = j['status'] as String;
      if (status != 'ok') await authLogout(authRefreshToken);
      return LoginResult(
        status: status,
        deviceId: j['device_id'] as int,
        deviceSecret: j['device_secret'] as String?,
        accessToken: tokens?['access_token'] as String?,
        refreshToken: tokens?['refresh_token'] as String?,
        authRefreshToken: status == 'ok' ? authRefreshToken : null,
      );
    } catch (e) {
      throw toApiException(e);
    }
  }

  /// Forced change of a temporary password at auth; returns a fresh auth session without the "must change" mark.
  Future<({String access, String refresh})> changeAuthPassword({required String authAccessToken, required String authRefreshToken, required String current, required String next}) async {
    try {
      await _authSvc!.post('/v1/password/change',
          data: {'current_password': current, 'new_password': next}, options: Options(headers: {'Authorization': 'Bearer $authAccessToken'}));
      final res = await _authSvc.post('/v1/refresh', data: {'refresh_token': authRefreshToken});
      return (access: res.data['access_token'] as String, refresh: res.data['refresh_token'] as String);
    } catch (e) {
      throw toApiException(e);
    }
  }

  /// Ends the auth session (best effort): flariane then ends its own back-office session at the next refresh.
  Future<void> authLogout(String authRefreshToken) async {
    if (!authMode) return;
    try {
      await _authSvc!.post('/v1/logout', data: {'refresh_token': authRefreshToken});
    } catch (_) {}
  }

  Future<Tokens> refresh({required String refreshToken, required int deviceId, required String deviceSecret}) async {
    try {
      final res = await _authDio.post('/admin/auth/refresh', data: {
        'refresh_token': refreshToken,
        'device_id': deviceId,
        'device_secret': deviceSecret,
      });
      final j = res.data as Map<String, dynamic>;
      return Tokens(j['access_token'] as String, j['refresh_token'] as String);
    } catch (e) {
      throw toApiException(e);
    }
  }

  Future<void> logout({required String refreshToken, required int deviceId, required String deviceSecret}) async {
    try {
      await _authDio.post('/admin/auth/logout',
          data: {'refresh_token': refreshToken, 'device_id': deviceId, 'device_secret': deviceSecret});
    } catch (_) {
      // Best effort: the local session is cleared regardless.
    }
  }

  Future<AdminMe> me() => client.call((d) => d.get('/admin/auth/me'), (j) => AdminMe.fromJson(j as Map<String, dynamic>));

  Future<void> setPushToken(String token) =>
      client.call((d) => d.post('/admin/auth/push-token', data: {'push_token': token}), (_) {});

  Future<List<OrderSummary>> inbox(String tab, {String? search, String? store}) => client.call(
        (d) => d.get('/admin/orders', queryParameters: {'tab': tab, if (search != null && search.isNotEmpty) 'q': search, if (store != null) 'store': store}),
        (j) => (j as List).cast<Map<String, dynamic>>().map(OrderSummary.fromJson).toList(),
      );

  Future<OrderDetail> order(int id) =>
      client.call((d) => d.get('/admin/orders/$id'), (j) => OrderDetail.fromJson(j as Map<String, dynamic>));

  Future<String> resetCustomerPassword(int customerId) => client.call(
      (d) => d.post('/admin/customers/$customerId/reset-password'), (j) => (j as Map)['temporary_password'] as String);

  /// Same reset, with the wa.me link to send the temporary password from this phone.
  Future<({String temporaryPassword, String? url})> resetCustomerPasswordLink(int customerId) => client.call(
      (d) => d.post('/admin/customers/$customerId/reset-password'),
      (j) => (temporaryPassword: (j as Map)['temporary_password'] as String, url: j['url'] as String?));

  Future<List<Map<String, dynamic>>> passwordResetRequests() => client.call(
        (d) => d.get('/admin/customers/password-resets'),
        (j) => (j as List).cast<Map<String, dynamic>>(),
      );

  Future<List<PickupDeskOrder>> pickupDesk({String? query}) => client.call(
        (d) => d.get('/admin/orders/pickup-desk', queryParameters: {if (query != null && query.isNotEmpty) 'q': query}),
        (j) => (j as List).cast<Map<String, dynamic>>().map(PickupDeskOrder.fromJson).toList(),
      );

  Future<List<Map<String, dynamic>>> unverifiedCustomers() => client.call(
        (d) => d.get('/admin/customers/unverified'),
        (j) => (j as List).cast<Map<String, dynamic>>(),
      );

  /// New 6-digit code for the customer, as a wa.me link to send from this phone.
  Future<String> verificationCodeLink(int customerId) =>
      client.call((d) => d.post('/admin/customers/$customerId/verification-code'), (j) => (j as Map)['url'] as String);

  Future<void> rejectRegistration(int customerId) => client.call((d) => d.post('/admin/customers/$customerId/reject'), (_) {});

  Future<String> revealPhone(int orderId) =>
      client.call((d) => d.post('/admin/orders/$orderId/reveal-phone'), (j) => (j as Map)['phone'] as String);

  Future<Quote> saveDraft(int orderId, Map<String, dynamic> body) => client.call(
        (d) => d.put('/admin/orders/$orderId/quote-draft', data: body),
        (j) => Quote.fromJson(j as Map<String, dynamic>),
      );

  Future<Quote> uploadQuoteScreenshot(int orderId, XFile file) => client.call(
        (d) async => d.post('/admin/orders/$orderId/quote-screenshot', data: FormData.fromMap({'file': await _imagePart(file)})),
        (j) => Quote.fromJson(j as Map<String, dynamic>),
      );

  Future<Quote> sendQuote(int orderId, int version, {bool confirmLowFee = false}) => client.call(
        (d) => d.post('/admin/orders/$orderId/quotes/$version/send', data: {'confirm_low_fee': confirmLowFee}),
        (j) => Quote.fromJson(j as Map<String, dynamic>),
      );

  Future<Map<String, dynamic>> purchase(int orderId, Map<String, dynamic> body) => client.call(
        (d) => d.post('/admin/orders/$orderId/purchase', data: body),
        (j) => j as Map<String, dynamic>,
      );

  Future<void> cancelItemByStore(int orderId, int itemId) =>
      client.call((d) => d.post('/admin/orders/$orderId/items/$itemId/cancel-by-store', data: {}), (_) {});

  /// Returns the new 6-digit pickup code (only the hash is kept server-side).
  Future<String> readyForPickup(int orderId, {int? pickupPointId}) => client.call(
        (d) => d.post('/admin/orders/$orderId/ready-for-pickup', data: {'pickup_point_id': pickupPointId}),
        (j) => (j as Map)['code'] as String,
      );

  /// wa.me link with a pre-written message, sent from the admin's own WhatsApp.
  Future<String> whatsappLink(int orderId, String kind, {String? code}) => client.call(
        (d) => d.post('/admin/orders/$orderId/whatsapp', data: {'kind': kind, 'code': code}),
        (j) => (j as Map)['url'] as String,
      );

  /// Permanent deletion. [reason]: `wrong_link` | `unpaid` | `payment_problem` | `force` (super admin). Returns the wa.me link for a wrong link.
  Future<String?> deleteOrder(int orderId, String reason) => client.call(
        (d) => d.delete('/admin/orders/$orderId', queryParameters: {'reason': reason}),
        (j) => (j as Map)['url'] as String?,
      );

  Future<void> confirmPickup(int orderId, String code) =>
      client.call((d) => d.post('/admin/orders/$orderId/pickup', data: {'code': code}), (_) {});

  Future<Map<String, dynamic>> settings() =>
      client.call((d) => d.get('/admin/settings'), (j) => j as Map<String, dynamic>);

  Future<List<PickupPoint>> pickupPoints() => client.call(
        (d) => d.get('/admin/pickup-points'),
        (j) => (j as List).cast<Map<String, dynamic>>().map(PickupPoint.fromJson).toList(),
      );

  Future<List<DispatchGroup>> dispatch() => client.call(
        (d) => d.get('/admin/dispatch'),
        (j) => (j as List).cast<Map<String, dynamic>>().map(DispatchGroup.fromJson).toList(),
      );

  Future<List<Shipment>> shipments() => client.call(
        (d) => d.get('/admin/shipments'),
        (j) => (j as List).cast<Map<String, dynamic>>().map(Shipment.fromJson).toList(),
      );

  Future<Shipment> addToShipment(int shipmentId, List<int> orderIds) => client.call(
        (d) => d.post('/admin/shipments/$shipmentId/orders', data: {'order_ids': orderIds}),
        (j) => Shipment.fromJson(j as Map<String, dynamic>),
      );

  Future<Shipment> removeFromShipment(int shipmentId, int orderId) => client.call(
        (d) => d.delete('/admin/shipments/$shipmentId/orders/$orderId'),
        (j) => Shipment.fromJson(j as Map<String, dynamic>),
      );

  Future<Shipment> departShipment(int shipmentId, {String? trackingRef, String? weightKg, int? costXof}) => client.call(
        (d) => d.post('/admin/shipments/$shipmentId/depart',
            data: {'tracking_ref': trackingRef, 'weight_kg': weightKg, 'cost_xof': costXof}),
        (j) => Shipment.fromJson(j as Map<String, dynamic>),
      );

  Future<Shipment> createShipment(DateTime departure) => client.call(
        (d) => d.post('/admin/shipments', data: {'departure_date': DateFormat('yyyy-MM-dd').format(departure)}),
        (j) => Shipment.fromJson(j as Map<String, dynamic>),
      );

  /// Every ARRIVED order of the shipment becomes ready for pickup; one row per order: {order_id, ref, ok, error}.
  Future<List<Map<String, dynamic>>> readyShipmentForPickup(int shipmentId, {int? pickupPointId}) => client.call(
        (d) => d.post('/admin/shipments/$shipmentId/ready-for-pickup', data: {'pickup_point_id': pickupPointId}),
        (j) => (j as List).cast<Map<String, dynamic>>(),
      );

  Future<Shipment> arriveShipment(int shipmentId) => client.call(
        (d) => d.post('/admin/shipments/$shipmentId/arrive'),
        (j) => Shipment.fromJson(j as Map<String, dynamic>),
      );

  // ---- back office (SUPER_ADMIN unless noted)

  Future<List<Map<String, dynamic>>> _list(String path, [Map<String, dynamic>? q]) =>
      client.call((d) => d.get(path, queryParameters: q), (j) => (j as List).cast<Map<String, dynamic>>());

  Future<List<Map<String, dynamic>>> devices() => _list('/admin/devices');
  Future<Map<String, dynamic>> pushStatus() => client.call((d) => d.get('/admin/notifications/push'), (j) => j as Map<String, dynamic>);
  Future<Map<String, dynamic>> pushTest() => client.call((d) => d.post('/admin/notifications/push-test'), (j) => j as Map<String, dynamic>);
  Future<void> approveDevice(int id) => client.call((d) => d.post('/admin/devices/$id/approve'), (_) {});
  Future<void> revokeDevice(int id) => client.call((d) => d.post('/admin/devices/$id/revoke'), (_) {});

  /// VIEWER+
  Future<List<Map<String, dynamic>>> refunds({String? status}) => _list('/admin/refunds', {if (status != null) 'status': status});
  Future<void> completeRefund(int id, String externalRef) =>
      client.call((d) => d.post('/admin/refunds/$id/complete', data: {'external_ref': externalRef}), (_) {});

  /// SUPER_ADMIN: send money back for a paid order. No amount = everything not refunded yet.
  Future<void> startRefund(int orderId, {int? amountXof, required String reason}) => client.call(
        (d) => d.post('/admin/orders/$orderId/refund', data: {if (amountXof != null) 'amount_xof': amountXof, 'reason': reason}),
        (_) {},
      );

  /// VIEWER+
  Future<List<Map<String, dynamic>>> heldPayments() => _list('/admin/payments/held');
  Future<void> refundHeldPayment(int paymentId) => client.call((d) => d.post('/admin/payments/$paymentId/refund'), (_) {});

  Future<Map<String, dynamic>> updateSettings(Map<String, dynamic> body) =>
      client.call((d) => d.put('/admin/settings', data: body), (j) => j as Map<String, dynamic>);

  /// Offers shown on the customers' home screen.
  Future<List<Map<String, dynamic>>> offers() => _list('/admin/offers');
  Future<void> createOffer(Map<String, dynamic> body) => client.call((d) => d.post('/admin/offers', data: body), (_) {});
  Future<void> updateOffer(int id, Map<String, dynamic> body) => client.call((d) => d.patch('/admin/offers/$id', data: body), (_) {});
  Future<List<Map<String, dynamic>>> customers({String q = '', int offset = 0}) => client.call(
        (d) => d.get('/admin/customers', queryParameters: {if (q.isNotEmpty) 'q': q, 'offset': offset}),
        (j) => (j as List).cast<Map<String, dynamic>>(),
      );

  Future<Map<String, dynamic>> customerDetail(int id) =>
      client.call((d) => d.get('/admin/customers/$id'), (j) => j as Map<String, dynamic>);

  Future<void> blockCustomer(int id, {required bool block}) =>
      client.call((d) => d.post('/admin/customers/$id/${block ? 'block' : 'unblock'}'), (_) {});

  Future<void> deleteCustomer(int id) => client.call((d) => d.delete('/admin/customers/$id'), (_) {});

  Future<void> deleteOffer(int id) => client.call((d) => d.delete('/admin/offers/$id'), (_) {});

  Future<void> savePickupPoint(Map<String, dynamic> body, {int? id}) => client.call(
      (d) => id == null ? d.post('/admin/pickup-points', data: body) : d.put('/admin/pickup-points/$id', data: body), (_) {});

  Future<List<Map<String, dynamic>>> adminUsers() => _list('/admin/users');
  /// Returns the authenticator URI, or null when this admin signs in without a code.
  Future<String?> createAdminUser(Map<String, dynamic> body) =>
      client.call((d) => d.post('/admin/users', data: body), (j) => (j as Map)['totp_uri'] as String?);

  Future<void> setTotpRequired(int id, bool required) =>
      client.call((d) => d.post('/admin/users/$id/totp', data: {'required': required}), (_) {});
  Future<Map<String, dynamic>> resetAdminCredentials(int id) =>
      client.call((d) => d.post('/admin/users/$id/reset-credentials'), (j) => j as Map<String, dynamic>);
  Future<void> deactivateAdminUser(int id) => client.call((d) => d.post('/admin/users/$id/deactivate'), (_) {});

  /// VIEWER+
  /// Wave QR payments: the admin saw the money arrive in their Wave app.
  Future<void> confirmPayment(int orderId, {String? transactionRef}) => client.call(
        (d) => d.post('/admin/orders/$orderId/confirm-payment', data: {'transaction_ref': transactionRef}),
        (_) {},
      );

  /// The customer's payment screenshot (private: fetched with the admin token).
  Future<List<int>> paymentProof(int orderId) => client.call(
        (d) => d.get('/admin/orders/$orderId/payment-proof', options: Options(responseType: ResponseType.bytes)),
        (j) => j as List<int>,
      );

  Future<Map<String, dynamic>> uploadWaveQr(XFile file) => client.call(
        (d) async => d.post('/admin/settings/wave-qr', data: FormData.fromMap({'file': await _imagePart(file)})),
        (j) => j as Map<String, dynamic>,
      );

  Future<Map<String, dynamic>> reportSummary() =>
      client.call((d) => d.get('/admin/reports/summary'), (j) => j as Map<String, dynamic>);
}
