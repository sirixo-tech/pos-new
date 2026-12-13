import 'dart:async';
import 'dart:convert';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';

import '../config/platform_config.dart';
import '../config/pos_app_info.dart';
import '../l10n/pos_translation_store.dart';
import '../models/admin_models.dart';
import '../models/billing_models.dart';
import '../models/kitchen_models.dart';
import '../models/pos_models.dart';
import '../utils/json_parse.dart';
import '../utils/weighed_barcode.dart';
import '../utils/menu_import_file_types.dart';
import '../utils/kitchen_board.dart';
import '../utils/platform_info.dart';

class PosApiException implements Exception {
  PosApiException(
    this.message, {
    this.statusCode,
    this.retryAfter,
    this.trialExpired = false,
    this.subscriptionInactive = false,
    this.canManageBilling = false,
    this.billingSelfServe = false,
    this.coveredByOrganization = false,
    this.fieldErrors = const {},
  });

  final String message;
  final int? statusCode;
  final Duration? retryAfter;
  final bool trialExpired;
  final bool subscriptionInactive;
  final bool canManageBilling;
  final bool billingSelfServe;
  final bool coveredByOrganization;

  /// First validation message per field (`errors.email[0]`, and so on).
  final Map<String, String> fieldErrors;

  bool get isSubscriptionBlocked => trialExpired || subscriptionInactive;

  bool get isPrintingDisabled {
    if (statusCode == 401 || statusCode == 403) return false;
    if (statusCode != null &&
        (statusCode! < 400 || statusCode! >= 500) &&
        statusCode != 404) {
      return false;
    }
    final text = message.toLowerCase();
    if (text.contains('no print object') ||
        text.contains('no printable content') ||
        text.contains('no kot slips') ||
        text.contains('no printable') ||
        text.contains('no items') ||
        text.contains('cart is empty') ||
        text.contains('customer and counter receipts are disabled')) {
      return true;
    }
    if (text.contains('nothing to print')) {
      return true;
    }
    if ((text.contains('enable kot') || text.contains('kot disabled')) &&
        (text.contains('receipt') ||
            text.contains('kitchen') ||
            text.contains('settings') ||
            text.contains('items'))) {
      return true;
    }
    return text.contains('disabled') &&
        (text.contains('receipt') ||
            text.contains('kot') ||
            text.contains('kitchen'));
  }

  @override
  String toString() => message;
}

class StaffLoginResult {
  StaffLoginResult({
    required this.session,
    required this.profile,
    this.pendingApproval = false,
  });

  final PosSession session;
  final StaffProfile profile;

  /// Platform is waiting on super-admin approval before the restaurant can trade.
  final bool pendingApproval;
}

class PhoneCodeSent {
  const PhoneCodeSent({
    required this.message,
    this.debugOtp,
    this.authProvider = 'server',
    this.firebaseConfig,
  });

  final String message;

  /// Present only when the server is using the log SMS driver.
  final String? debugOtp;

  /// `server` (ServeAI/Twilio texts the code) or `firebase` (the app does).
  final String authProvider;
  final FirebasePublicConfig? firebaseConfig;

  bool get usesFirebase => authProvider == 'firebase';
}

/// Public Firebase web config from auth options or phone/send. No secrets.
class FirebasePublicConfig {
  const FirebasePublicConfig({
    required this.apiKey,
    required this.projectId,
    required this.appId,
    required this.messagingSenderId,
    this.authDomain,
    this.androidAppId = '',
    this.iosAppId = '',
  });

  final String apiKey;
  final String projectId;
  final String appId;
  final String messagingSenderId;
  final String? authDomain;
  final String androidAppId;
  final String iosAppId;

  /// POS native app id for this platform, or the web [appId] when that field is blank.
  String appIdFor(String platform) {
    final native = switch (platform) {
      'android' => androidAppId.trim(),
      'ios' => iosAppId.trim(),
      _ => '',
    };
    if (native.isNotEmpty) return native;
    return appId;
  }

  factory FirebasePublicConfig.fromJson(Map<String, dynamic> json) {
    final native = json['nativeAppIds'];
    final pos = native is Map ? native['pos'] : null;
    final posMap = pos is Map ? Map<String, dynamic>.from(pos) : const {};
    return FirebasePublicConfig(
      apiKey: json['apiKey'] as String? ?? '',
      authDomain: json['authDomain'] as String?,
      projectId: json['projectId'] as String? ?? '',
      appId: json['appId'] as String? ?? '',
      messagingSenderId: json['messagingSenderId'] as String? ?? '',
      androidAppId: posMap['android'] as String? ?? '',
      iosAppId: posMap['ios'] as String? ?? '',
    );
  }
}

class PhoneVerifyResult {
  const PhoneVerifyResult({
    this.phone,
    this.phoneToken,
    this.session,
    this.twoFactor,
  });

  final String? phone;
  final String? phoneToken;
  final StaffLoginResult? session;
  final TwoFactorChallenge? twoFactor;
}

/// Sign-in stopped before a token because the account uses an authenticator.
class TwoFactorChallenge {
  const TwoFactorChallenge({required this.token, this.expiresIn = 600});

  final String token;
  final int expiresIn;

  static TwoFactorChallenge? tryParse(Map<String, dynamic> data) {
    if (data['two_factor_required'] != true) return null;
    final token = data['two_factor_token']?.toString().trim() ?? '';
    if (token.isEmpty) return null;
    final raw = data['expires_in'];
    final expires = raw is int ? raw : int.tryParse('$raw') ?? 600;
    return TwoFactorChallenge(token: token, expiresIn: expires);
  }
}

class SignInResult {
  const SignInResult.session(this.session) : challenge = null;
  const SignInResult.challenge(this.challenge) : session = null;

  final StaffLoginResult? session;
  final TwoFactorChallenge? challenge;
}

enum AuthLoginMethod { both, phone, email }

class AuthOptions {
  const AuthOptions({
    required this.loginMethod,
    required this.registrationEnabled,
    required this.phoneDefaultCountry,
    this.phoneAuthProvider = 'server',
    this.firebaseConfig,
  });

  final AuthLoginMethod loginMethod;
  final bool registrationEnabled;
  final String phoneDefaultCountry;
  final String phoneAuthProvider;
  final FirebasePublicConfig? firebaseConfig;

  bool get phoneSignIn => loginMethod != AuthLoginMethod.email;
  bool get emailSignIn => true;
  bool get phoneSignUp => loginMethod != AuthLoginMethod.email;
  bool get emailSignUp => loginMethod != AuthLoginMethod.phone;

  factory AuthOptions.fromJson(Map<String, dynamic> json) {
    final raw = (json['login_method'] as String? ?? 'both').toLowerCase();
    final method = switch (raw) {
      'phone' => AuthLoginMethod.phone,
      'email' => AuthLoginMethod.email,
      _ => AuthLoginMethod.both,
    };
    final firebase = json['firebase_config'];
    return AuthOptions(
      loginMethod: method,
      registrationEnabled: json['registration_enabled'] == true,
      phoneDefaultCountry:
          (json['phone_default_country'] as String? ?? 'IN').toUpperCase(),
      phoneAuthProvider:
          (json['phone_auth_provider'] as String? ?? 'server').toLowerCase(),
      firebaseConfig: firebase is Map
          ? FirebasePublicConfig.fromJson(Map<String, dynamic>.from(firebase))
          : null,
    );
  }
}

/// Wraps the default [http.Client] with a safe per-request timeout so dead
/// keep-alive TCP sockets after Windows/Android sleep never hang indefinitely.
class _PosTimeoutClient extends http.BaseClient {
  _PosTimeoutClient(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final path = request.url.path.toLowerCase();
    final isLongOp = path.contains('/ai/') || path.contains('/menu-import');
    final limit = isLongOp
        ? const Duration(seconds: 185)
        : const Duration(seconds: 30);
    return _inner.send(request).timeout(limit);
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}

class PosApi {
  PosApi({http.Client? client})
      : _client = client ?? _PosTimeoutClient(http.Client());

  static String get appVersion => PosAppInfo.version;

  static DateTime? _rateLimitedUntil;
  static int? _rateRemaining;
  static DateTime? _rateRemainingAt;
  static final Map<String, String> _scopedTokens = {};

  /// True while the server has asked us to wait after HTTP 429.
  /// Tests pin or clear the checkout wait. Production uses the server header.
  @visibleForTesting
  static void debugSetRateLimitedUntil(DateTime? until) {
    _rateLimitedUntil = until;
  }

  static bool get isRateLimited {
    final until = _rateLimitedUntil;
    if (until == null) return false;
    if (DateTime.now().isBefore(until)) return true;
    _rateLimitedUntil = null;
    return false;
  }

  static void noteIfRateLimited(PosApiException error) {
    if (error.statusCode != 429) return;
    final wait = error.retryAfter ?? const Duration(seconds: 20);
    final until = DateTime.now().add(wait);
    final current = _rateLimitedUntil;
    if (current == null || until.isAfter(current)) {
      _rateLimitedUntil = until;
    }
  }

  /// Laravel sends these on limited and successful responses.
  static void noteRateHeaders(http.Response response) {
    final remaining = int.tryParse(response.headers['x-ratelimit-remaining'] ?? '');
    if (remaining != null) {
      _rateRemaining = remaining;
      _rateRemainingAt = DateTime.now();
    }
    if (response.statusCode >= 200 &&
        response.statusCode < 300 &&
        (remaining == null || remaining > 8)) {
      _rateLimitedUntil = null;
    }
    if (response.statusCode != 429) return;
    final retry = int.tryParse(response.headers['retry-after'] ?? '');
    noteIfRateLimited(
      PosApiException(
        'Too many attempts.',
        statusCode: 429,
        retryAfter: retry == null ? null : Duration(seconds: retry),
      ),
    );
  }

  /// Background reads wait. Placing an order does not.
  static bool get shouldDeferBackgroundReads {
    if (isRateLimited) return true;
    final remaining = _rateRemaining;
    final seenAt = _rateRemainingAt;
    if (remaining == null || seenAt == null) return false;
    if (DateTime.now().difference(seenAt) > const Duration(seconds: 60)) {
      return false;
    }
    return remaining <= 8;
  }

  /// How long background reads should wait. Checkout does not use this.
  static Duration? get rateLimitRemaining {
    if (!isRateLimited) return null;
    final until = _rateLimitedUntil;
    if (until == null) return null;
    final remaining = until.difference(DateTime.now());
    if (remaining.isNegative) return null;
    return remaining;
  }

  /// A burst of sales can share the server limit with list refreshes.
  /// Wait briefly and send the same checkout again. The idempotency key
  /// keeps a repeated create from opening a second ticket.
  Future<http.Response> _sendThroughRateLimit(
    Future<http.Response> Function() send,
  ) async {
    var response = await send();
    noteRateHeaders(response);
    if (response.statusCode != 429) return response;
    // One wait inside the server window, then the same idempotent sale.
    // More immediate retries only spend the remaining allowance.
    final header = int.tryParse(response.headers['retry-after'] ?? '');
    final waitMs = header == null ? 800 : (header * 1000).clamp(400, 2000);
    await Future<void>.delayed(Duration(milliseconds: waitMs));
    response = await send();
    noteRateHeaders(response);
    return response;
  }

  final http.Client _client;

  String _normalizeServerUrl(String url) => PlatformConfig.normalizeServerUrl(url);

  String get _defaultBase => _normalizeServerUrl(PlatformConfig.platformUrl);

  Map<String, String> _jsonHeaders({
    String? token,
    int? restaurantId,
    int? branchId,
  }) =>
      {
        'Accept': 'application/json',
        'Content-Type': 'application/json',
        'X-Pos-Platform': posPlatformLabel(),
        'X-Pos-App-Version': appVersion,
        if (token != null) 'Authorization': 'Bearer $token',
        if (restaurantId != null) 'X-Restaurant-Id': '$restaurantId',
        if (branchId != null) 'X-Branch-Id': '$branchId',
      };

  Future<SignInResult> login({
    required String serverUrl,
    required String email,
    required String password,
    int? restaurantId,
    int? branchId,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse('$base/api/v1/auth/login'),
        headers: _jsonHeaders(),
        body: jsonEncode({
          'email': email,
          'password': password,
          'token_ability': 'pos',
          'device_name': '${PosAppInfo.displayName} (${posPlatformLabel()})',
          'supports_two_factor': true,
          if (restaurantId != null) 'restaurant_id': restaurantId,
          if (branchId != null) 'branch_id': branchId,
        }),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }

    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return _signInFromAuthData(base, data);
  }

  Future<StaffLoginResult> confirmTwoFactor({
    required String serverUrl,
    required String twoFactorToken,
    String? code,
    String? recoveryCode,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse('$base/api/v1/auth/two-factor'),
        headers: _jsonHeaders(),
        body: jsonEncode({
          'two_factor_token': twoFactorToken,
          if (code != null && code.isNotEmpty) 'code': code,
          if (recoveryCode != null && recoveryCode.isNotEmpty)
            'recovery_code': recoveryCode,
        }),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return _sessionFromAuthData(base, data);
  }

  String _deviceName() => '${PosAppInfo.displayName} (${posPlatformLabel()})';

  Future<AuthOptions> fetchAuthOptions(String serverUrl) async {
    final base = _normalizeServerUrl(serverUrl);
    final http.Response response;
    try {
      response = await _client.get(
        Uri.parse('$base/api/v1/auth/options'),
        headers: _jsonHeaders(),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return AuthOptions.fromJson(data);
  }

  Future<PhoneCodeSent> sendPhoneCode({
    required String serverUrl,
    required String phone,
    required String purpose,
    bool supportsFirebase = false,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse('$base/api/v1/auth/phone/send'),
        headers: _jsonHeaders(),
        body: jsonEncode({
          'phone': phone,
          'purpose': purpose,
          // Desktop and web cannot run Firebase phone auth. Sending false
          // lets the server fall back to Twilio when that is configured.
          'supports_firebase': supportsFirebase,
        }),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final debug = data['debug_otp']?.toString();
    final firebase = data['firebase_config'];
    return PhoneCodeSent(
      message: data['message'] as String? ??
          'We sent a 6-digit code to your mobile number.',
      debugOtp: debug == null || debug.isEmpty ? null : debug,
      authProvider: (data['auth_provider'] as String? ?? 'server').toLowerCase(),
      firebaseConfig: firebase is Map
          ? FirebasePublicConfig.fromJson(Map<String, dynamic>.from(firebase))
          : null,
    );
  }

  Future<PhoneVerifyResult> verifyPhoneCode({
    required String serverUrl,
    required String purpose,
    String? phone,
    String? code,
    String? idToken,
    int? restaurantId,
    int? branchId,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse('$base/api/v1/auth/phone/verify'),
        headers: _jsonHeaders(),
        body: jsonEncode({
          if (idToken != null && idToken.isNotEmpty) 'id_token': idToken,
          if (idToken == null || idToken.isEmpty) 'phone': phone,
          if (idToken == null || idToken.isEmpty) 'code': code,
          'purpose': purpose,
          'token_ability': 'pos',
          'device_name': _deviceName(),
          if (purpose == 'sign_in') 'supports_two_factor': true,
          if (restaurantId != null) 'restaurant_id': restaurantId,
          if (branchId != null) 'branch_id': branchId,
        }),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final challenge = TwoFactorChallenge.tryParse(data);
    if (challenge != null) {
      return PhoneVerifyResult(twoFactor: challenge);
    }
    final phoneToken = data['phone_token'] as String?;
    if (phoneToken != null && phoneToken.isNotEmpty) {
      return PhoneVerifyResult(
        phone: data['phone'] as String? ?? phone,
        phoneToken: phoneToken,
      );
    }
    return PhoneVerifyResult(
      session: _sessionFromAuthData(base, data),
    );
  }

  Future<StaffLoginResult> register({
    required String serverUrl,
    required String name,
    required String restaurantName,
    String? email,
    String? password,
    String? phoneToken,
    String? restaurantCity,
    String? restaurantCuisine,
    int? restaurantId,
    int? branchId,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final http.Response response;
    try {
      response = await _client.post(
        Uri.parse('$base/api/v1/auth/register'),
        headers: _jsonHeaders(),
        body: jsonEncode({
          'name': name,
          'restaurant_name': restaurantName,
          if (email != null && email.isNotEmpty) 'email': email,
          if (password != null && password.isNotEmpty) 'password': password,
          if (phoneToken != null && phoneToken.isNotEmpty)
            'phone_token': phoneToken,
          if (restaurantCity != null && restaurantCity.isNotEmpty)
            'restaurant_city': restaurantCity,
          if (restaurantCuisine != null && restaurantCuisine.isNotEmpty)
            'restaurant_cuisine': restaurantCuisine,
          'token_ability': 'pos',
          'device_name': _deviceName(),
          if (restaurantId != null) 'restaurant_id': restaurantId,
          if (branchId != null) 'branch_id': branchId,
        }),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return _sessionFromAuthData(base, data);
  }

  SignInResult _signInFromAuthData(String base, Map<String, dynamic> data) {
    final challenge = TwoFactorChallenge.tryParse(data);
    if (challenge != null) return SignInResult.challenge(challenge);
    return SignInResult.session(_sessionFromAuthData(base, data));
  }

  StaffLoginResult _sessionFromAuthData(
    String base,
    Map<String, dynamic> data,
  ) {
    final token = data['token'] as String?;
    if (token == null || token.isEmpty) {
      throw PosApiException(
        PosTranslationStore.instance.text(
          'authLoginNoToken',
          'Login did not return a token.',
        ),
      );
    }
    final profile = StaffProfile.fromJson(data);
    final restaurantIdResolved = profile.currentRestaurantId;
    final branchIdResolved = profile.currentBranchId;
    if (restaurantIdResolved == null || branchIdResolved == null) {
      throw PosApiException(
        PosTranslationStore.instance.text(
          'authNoRestaurantBranch',
          'No restaurant or branch assigned to this account.',
        ),
      );
    }
    return StaffLoginResult(
      session: PosSession(
        serverUrl: base,
        token: token,
        restaurantId: restaurantIdResolved,
        branchId: branchIdResolved,
        userId: profile.user.id,
        userName: profile.user.name,
        userEmail: profile.user.email.isEmpty ? null : profile.user.email,
        hasPosPin: profile.user.hasPosPin,
      ),
      profile: profile,
      pendingApproval:
          data['pending_approval'] == true || profile.pendingApproval,
    );
  }

  Future<StaffProfile> fetchMe(PosSession session) async {
    final http.Response response;
    try {
      response = await _client.get(
        Uri.parse('${session.authBaseUrl}/me'),
        headers: _jsonHeaders(
          token: session.token,
          restaurantId: session.restaurantId,
          branchId: session.branchId,
        ),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    Map<String, dynamic> json;
    try {
      json = await _decode(response);
    } on PosApiException catch (e) {
      final isModelNotFound = e.statusCode == 404 ||
          e.message.contains('App\\Models\\Branch') ||
          e.message.contains('App\\Models\\Restaurant') ||
          e.message.toLowerCase().contains('no query results for model');
      if (isModelNotFound) {
        // Stale branch or restaurant ID sent in headers — retry /me without them.
        final retryResponse = await _client.get(
          Uri.parse('${session.authBaseUrl}/me'),
          headers: _jsonHeaders(token: session.token),
        );
        json = await _decode(retryResponse);
      } else {
        rethrow;
      }
    }
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return StaffProfile.fromJson(data);
  }

  Future<StaffProfile> switchRestaurant(PosSession session, int restaurantId) async {
    final response = await _client.post(
      Uri.parse('${session.authBaseUrl}/switch-restaurant'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({'restaurant_id': restaurantId}),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return StaffProfile.fromJson(data);
  }

  Future<StaffProfile> switchBranch(PosSession session, int branchId) async {
    final response = await _client.post(
      Uri.parse('${session.authBaseUrl}/switch-branch'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({'branch_id': branchId}),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return StaffProfile.fromJson(data);
  }

  Future<void> verifyPosPin(PosSession session, String pin) async {
    final http.Response response;
    try {
      response = await _client
          .post(
            Uri.parse('${session.authBaseUrl}/verify-pos-pin'),
            headers: _jsonHeaders(
              token: session.token,
              restaurantId: session.restaurantId,
              branchId: session.branchId,
            ),
            body: jsonEncode({'pin': pin}),
          )
          .timeout(const Duration(seconds: 5));
    } on TimeoutException {
      throw PosApiException(
        _networkErrorMessage(Exception('timeout')),
      );
    } catch (e) {
      throw PosApiException(_networkErrorMessage(e));
    }
    await _decode(response);
  }

  Future<void> setPosPin(
    PosSession session, {
    required String pin,
    String? currentPassword,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.authBaseUrl}/set-pos-pin'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'pin': pin,
        if (currentPassword != null && currentPassword.isNotEmpty)
          'current_password': currentPassword,
      }),
    );
    await _decode(response);
  }

  Future<PosPairingStartResult> startPairing(String serverUrl) async {
    final base = _normalizeServerUrl(serverUrl);
    final response = await _client.post(
      Uri.parse('$base/api/v1/pos/pairing/start'),
      headers: _jsonHeaders(),
      body: jsonEncode({
        'platform': posPlatformLabel(),
        'app_version': appVersion,
      }),
    );
    final json = await _decode(response);
    return PosPairingStartResult.fromJson(json);
  }

  Future<Map<String, dynamic>> pollPairing(
    String serverUrl,
    String deviceUuid,
  ) async {
    final base = _normalizeServerUrl(serverUrl);
    final uri = Uri.parse('$base/api/v1/pos/pairing/status').replace(
      queryParameters: {'device_uuid': deviceUuid},
    );
    final response = await _client.get(uri, headers: _jsonHeaders());
    return _decode(response);
  }

  Future<void> logout(PosSession session) async {
    await _client.post(
      Uri.parse('${session.authBaseUrl}/logout'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
  }

  Map<String, String> get _clientVersionQuery => {
        'platform': posPlatformLabel(),
        'app_version': PosAppInfo.version,
        'build_number': PosAppInfo.buildNumber,
      };

  Future<PosBootstrap> bootstrap(PosSession session) async {
    final uri = Uri.parse('${session.apiBaseUrl}/bootstrap').replace(
      queryParameters: _clientVersionQuery,
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return PosBootstrap.fromJson(data);
  }

  Future<PosBillingCatalog> fetchBilling(PosSession session) async {
    final response = await _client.get(
      Uri.parse('${session.v1BaseUrl}/billing'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    return PosBillingCatalog.fromJson(_unwrapData(await _decode(response)));
  }

  Future<PosBillingCheckoutResult> checkoutBilling(
    PosSession session, {
    required int planId,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.v1BaseUrl}/billing/checkout'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({'plan_id': planId}),
    );
    final data = _unwrapData(await _decode(response));
    return PosBillingCheckoutResult(
      activated: data['activated'] == true,
      checkoutUrl: data['checkout_url']?.toString(),
    );
  }

  Future<PosSyncStatus> fetchSync(PosSession session) async {
    final uri = Uri.parse('${session.apiBaseUrl}/sync').replace(
      queryParameters: _clientVersionQuery,
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return PosSyncStatus.fromJson(data);
  }

  Future<List<MenuItem>> fetchCheckoutUpsells(
    PosSession session, {
    required List<int> menuItemIds,
  }) async {
    if (menuItemIds.isEmpty) {
      return [];
    }
    final query = menuItemIds.map((id) => 'menu_item_ids[]=$id').join('&');
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/checkout-upsells?$query'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return (data['items'] as List<dynamic>? ?? [])
        .map((e) => MenuItem.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<PosShift> openShift(
    PosSession session, {
    required double openingFloat,
    String? notes,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/shift/open'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'opening_float': openingFloat,
        if (notes != null && notes.isNotEmpty) 'notes_opening': notes,
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final shift = data['shift'] as Map<String, dynamic>?;
    if (shift == null) {
      throw PosApiException('Shift open did not return shift data.');
    }
    return PosShift.fromJson(shift);
  }

  Future<PosShiftCloseSummary> fetchShiftCloseSummary(PosSession session) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/shift/summary'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final summary = data['summary'] as Map<String, dynamic>?;
    if (summary == null) {
      throw PosApiException('Could not load shift close summary.');
    }
    return PosShiftCloseSummary.fromJson(summary);
  }

  Future<void> closeShift(
    PosSession session, {
    required double closingCash,
    String? notes,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/shift/close'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'closing_cash': closingCash,
        if (notes != null && notes.isNotEmpty) 'notes_closing': notes,
      }),
    );
    await _decode(response);
  }

  Future<Map<String, dynamic>> fetchTables(PosSession session) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/tables'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> updateTableStatus(
    PosSession session, {
    required int tableId,
    required String status,
  }) async {
    final response = await _client.patch(
      Uri.parse('${session.apiBaseUrl}/tables/$tableId/status'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({'status': status}),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<List<Map<String, dynamic>>> searchCustomers(
    PosSession session, {
    String query = '',
  }) async {
    final uri = Uri.parse('${session.apiBaseUrl}/customers/search').replace(
      queryParameters: {
        if (query.trim().isNotEmpty) 'q': query.trim(),
      },
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return (data['customers'] as List?)
            ?.whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList() ??
        const [];
  }

  Future<Map<String, dynamic>> createCustomer(
    PosSession session, {
    required String name,
    String? phone,
    String? email,
    String? address,
    String? notes,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/customers'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'name': name.trim(),
        if (phone != null && phone.trim().isNotEmpty) 'phone': phone.trim(),
        if (email != null && email.trim().isNotEmpty) 'email': email.trim(),
        if (address != null && address.trim().isNotEmpty)
          'address': address.trim(),
        if (notes != null && notes.trim().isNotEmpty) 'notes': notes.trim(),
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final customer = data['customer'];
    if (customer is Map) {
      return Map<String, dynamic>.from(customer);
    }
    throw PosApiException('Customer was created but the response was empty.');
  }

  Future<PlacedPosOrder> createOrder(
    PosSession session, {
    required List<Map<String, dynamic>> items,
    required String type,
    required Map<String, dynamic> payment,
    int? posTerminalId,
    int? tableId,
    int? customerId,
    String? customerName,
    String? notes,
    Map<String, dynamic>? discount,
    String? idempotencyKey,
  }) async {
    final payload = jsonEncode({
      'items': items,
      'type': type,
      if (posTerminalId != null) 'pos_terminal_id': posTerminalId,
      if (tableId != null) 'table_id': tableId,
      if (customerId != null) 'customer_id': customerId,
      if (customerName != null && customerName.isNotEmpty)
        'customer_name': customerName,
      if (notes != null && notes.isNotEmpty) 'notes': notes,
      if (discount != null) 'discount': discount,
      'pos_register_payment': payment,
      if (idempotencyKey != null) 'idempotency_key': idempotencyKey,
    });
    final headers = {
      ..._jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      if (idempotencyKey != null && idempotencyKey.isNotEmpty)
        'Idempotency-Key': idempotencyKey,
    };
    final response = await _sendThroughRateLimit(
      () => _client
          .post(
            Uri.parse('${session.apiBaseUrl}/orders'),
            headers: headers,
            body: payload,
          )
          .timeout(const Duration(seconds: 20)),
    );
    final json = _decodeJsonBody(response);
    final placed = _placedOrderFromBody(json);
    final status = response.statusCode;
    if (status >= 200 && status < 300 && placed != null) {
      return placed;
    }
    if (placed != null &&
        placed.id > 0 &&
        idempotencyKey != null &&
        _isExistingOrderReplay(status, json)) {
      return placed;
    }
    if (status >= 200 && status < 300) {
      throw PosApiException(
        'Order response missing order payload.',
        statusCode: status,
      );
    }
    throw _apiException(
      response,
      json,
      recordBackoff: response.statusCode != 429,
    );
  }

  Map<String, dynamic> _decodeJsonBody(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    throw PosApiException(
      'Invalid server response (${response.statusCode}).',
      statusCode: response.statusCode,
    );
  }

  /// A 2xx body, or an idempotent replay, that identifies the saved order.
  PlacedPosOrder? _placedOrderFromBody(Map<String, dynamic> json) {
    final data = json['data'];
    final root = data is Map ? Map<String, dynamic>.from(data) : json;
    final candidates = <Object?>[
      root['order'],
      root['pos_order'],
      root['posOrder'],
      root['ticket'],
      json['order'],
      if (root['id'] != null || root['order_number'] != null) root,
    ];
    for (final candidate in candidates) {
      if (candidate is! Map) continue;
      final map = Map<String, dynamic>.from(candidate);
      final id = parseJsonInt(map['id']);
      final number = map['order_number'] ?? map['order_no'] ?? map['number'];
      final numberText = number?.toString().trim() ?? '';
      if (id <= 0 && numberText.isEmpty) continue;
      final paymentPayload = root['payment'] ?? map['payment'];
      return PlacedPosOrder.fromJson({
        ...map,
        if (numberText.isNotEmpty) 'order_number': numberText,
        if (paymentPayload is Map) 'payment': Map<String, dynamic>.from(paymentPayload),
      });
    }
    return null;
  }

  bool _isExistingOrderReplay(int status, Map<String, dynamic> json) {
    if (status == 409) return true;
    final message = '${json['message'] ?? ''}'.toLowerCase();
    return message.contains('idempoten') ||
        message.contains('already exists') ||
        message.contains('already been') ||
        message.contains('duplicate');
  }

  PosApiException _apiException(
    http.Response response,
    Map<String, dynamic> body, {
    bool recordBackoff = true,
  }) {
    final message = body['message'] as String? ??
        body['error'] as String? ??
        (body['errors'] is Map
            ? (body['errors'] as Map).values.first?.first?.toString()
            : null) ??
        'Request failed (${response.statusCode}).';
    final error = PosApiException(
      message,
      statusCode: response.statusCode,
      retryAfter: _retryAfter(response, body),
      trialExpired: body['trial_expired'] == true,
      subscriptionInactive: body['subscription_inactive'] == true,
      canManageBilling: body['can_manage_billing'] == true,
      billingSelfServe: body['billing_self_serve'] == true,
      coveredByOrganization: body['covered_by_organization'] == true,
    );
    if (recordBackoff) noteIfRateLimited(error);
    return error;
  }

  /// Recent branch orders for the in-POS orders list.
  Future<Map<String, dynamic>> fetchRecentOrders(
    PosSession session, {
    String filter = 'today',
    String? query,
    String? status,
    String? source,
    int page = 1,
    int perPage = 10,
  }) async {
    final uri = Uri.parse('${session.apiBaseUrl}/recent-orders').replace(
      queryParameters: {
        'filter': filter,
        'page': '$page',
        'per_page': '$perPage',
        if (query != null && query.trim().isNotEmpty) 'q': query.trim(),
        if (status != null && status.isNotEmpty) 'status': status,
        if (source != null && source.isNotEmpty) 'source': source,
      },
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  /// Held / parked POS draft tickets waiting to be resumed.
  Future<List<Map<String, dynamic>>> fetchOpenOrders(PosSession session) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/open-orders'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return (data['orders'] as List?)
            ?.whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList() ??
        const [];
  }

  /// Unpaid floor / captain tickets (separate from register Held).
  Future<List<Map<String, dynamic>>> fetchFloorOrders(PosSession session) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/floor-orders'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return (data['orders'] as List?)
            ?.whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .toList() ??
        const [];
  }

  /// New-order poll (baseline or since_id), same idea as admin web POS alerts.
  Future<Map<String, dynamic>> fetchNewOrders(
    PosSession session, {
    int? sinceId,
    bool baseline = false,
  }) async {
    final params = <String, String>{};
    if (baseline) {
      params['baseline'] = '1';
    } else if (sinceId != null) {
      params['since_id'] = '$sinceId';
    }
    final uri = Uri.parse('${session.apiBaseUrl}/new-orders').replace(
      queryParameters: params.isEmpty ? null : params,
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  /// Full held-ticket payload for resume (cart + form).
  Future<Map<String, dynamic>> fetchOrderForResume(
    PosSession session, {
    required int orderId,
    bool forAppend = false,
  }) async {
    final uri = Uri.parse('${session.apiBaseUrl}/orders/$orderId').replace(
      queryParameters: forAppend ? const {'purpose': 'append'} : null,
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  /// Read-only order detail for the POS order detail modal (admin-shaped).
  Future<Map<String, dynamic>> fetchOrderForView(
    PosSession session, {
    required int orderId,
  }) async {
    final uri = Uri.parse('${session.apiBaseUrl}/orders/$orderId').replace(
      queryParameters: const {'purpose': 'view'},
    );
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final order = data['order'];
    if (order is Map) {
      return Map<String, dynamic>.from(order);
    }
    return Map<String, dynamic>.from(data);
  }

  Future<Map<String, dynamic>> updateOrderStatus(
    PosSession session, {
    required int orderId,
    required String status,
    bool refund = false,
    String? cancelReason,
    String? cancelNote,
  }) async {
    final body = <String, dynamic>{'status': status};
    if (status == 'cancelled' && refund) {
      body['refund'] = true;
    }
    if (status == 'cancelled' && cancelReason != null && cancelReason.isNotEmpty) {
      body['cancel_reason'] = cancelReason;
    }
    if (status == 'cancelled' && cancelNote != null && cancelNote.isNotEmpty) {
      body['cancel_note'] = cancelNote;
    }
    final response = await _client.patch(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/status'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode(body),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> fetchOrderPayments(
    PosSession session, {
    required int orderId,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/payments'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> addOrderPayment(
    PosSession session, {
    required int orderId,
    required double amount,
    required String method,
    String? note,
    double? cashTendered,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/payments'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'amount': amount,
        'method': method,
        if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
        if (cashTendered != null) 'cash_tendered': cashTendered,
      }),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> payOrder(
    PosSession session, {
    required int orderId,
    required Map<String, dynamic> payment,
    List<Map<String, dynamic>>? items,
    String? type,
    int? tableId,
    int? customerId,
    String? customerName,
    String? notes,
    Map<String, dynamic>? discount,
  }) async {
    final payload = jsonEncode({
      'pos_register_payment': payment,
      if (items != null) 'items': items,
      if (type != null && type.isNotEmpty) 'type': type,
      if (tableId != null) 'table_id': tableId,
      if (customerId != null) 'customer_id': customerId,
      if (customerName != null && customerName.isNotEmpty)
        'customer_name': customerName,
      if (notes != null && notes.isNotEmpty) 'notes': notes,
      if (discount != null) 'discount': discount,
    });
    final headers = _jsonHeaders(
      token: session.token,
      restaurantId: session.restaurantId,
      branchId: session.branchId,
    );
    final response = await _sendThroughRateLimit(
      () => _client.post(
        Uri.parse('${session.apiBaseUrl}/orders/$orderId/pay'),
        headers: headers,
        body: payload,
      ),
    );
    final json = await _decode(
      response,
      recordBackoff: response.statusCode != 429,
    );
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<PosOrderPaymentInfo> fetchPaymentQr(
    PosSession session, {
    required int orderId,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/payment/qr'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return PosOrderPaymentInfo.fromJson({
      'type': 'dynamic_qr',
      'gateway': data['gateway'],
      'timeout_seconds': data['timeout_seconds'],
      'amount': data['amount'] ?? data['amount_due'],
      'qr': data['qr'],
    });
  }

  Future<Map<String, dynamic>> fetchPaymentStatus(
    PosSession session, {
    required int orderId,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/payment/status'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> fetchPaymentQrPrintObject(
    PosSession session, {
    required int orderId,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/payment/qr/print'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> fetchReceipt(
    PosSession session, {
    required int orderId,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/receipt'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return data;
  }

  /// Receipt by order number (scan-to-print) — same endpoint as [fetchReceipt].
  Future<Map<String, dynamic>> fetchReceiptByOrderNumber(
    PosSession session, {
    required String orderNumber,
    bool handoff = false,
  }) async {
    var uri = Uri.parse('${session.apiBaseUrl}/orders/$orderNumber/receipt');
    if (handoff) {
      uri = uri.replace(queryParameters: const {'handoff': '1'});
    }
    final response = await _client.get(
      uri,
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return data;
  }

  /// KOT slips by order number — print_object per kitchen for local thermal.
  Future<Map<String, dynamic>> fetchKotByOrderNumber(
    PosSession session, {
    required String orderNumber,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.apiBaseUrl}/orders/$orderNumber/kot'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return data;
  }

  /// Logs a scale label and returns the barcode plus print fields.
  Future<Map<String, dynamic>> createWeightLabel(
    PosSession session, {
    required int menuItemId,
    required double weight,
    String? posTerminalCode,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/weight-labels'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'menu_item_id': menuItemId,
        'weight': weight,
        if (posTerminalCode != null && posTerminalCode.isNotEmpty)
          'pos_terminal_code': posTerminalCode,
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final label = data['label'];
    if (label is Map) return Map<String, dynamic>.from(label);
    return data;
  }

  Future<PlacedPosOrder> parkOrder(
    PosSession session, {
    required List<Map<String, dynamic>> items,
    required String type,
    int? posTerminalId,
    int? tableId,
    int? customerId,
    String? customerName,
    String? notes,
    Map<String, dynamic>? discount,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/park'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'items': items,
        'type': type,
        if (posTerminalId != null) 'pos_terminal_id': posTerminalId,
        if (tableId != null) 'table_id': tableId,
        if (customerId != null) 'customer_id': customerId,
        if (customerName != null && customerName.isNotEmpty)
          'customer_name': customerName,
        if (notes != null && notes.isNotEmpty) 'notes': notes,
        if (discount != null) 'discount': discount,
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final order = data['order'] as Map<String, dynamic>?;
    if (order == null) {
      throw PosApiException('Park response missing order payload.');
    }
    return PlacedPosOrder.fromJson(order);
  }

  Future<PlacedPosOrder> sendToKitchen(
    PosSession session, {
    required List<Map<String, dynamic>> items,
    required String type,
    int? tableId,
    int? customerId,
    String? customerName,
    String? notes,
    Map<String, dynamic>? discount,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/send-to-kitchen'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'items': items,
        'type': type,
        if (tableId != null) 'table_id': tableId,
        if (customerId != null) 'customer_id': customerId,
        if (customerName != null && customerName.isNotEmpty)
          'customer_name': customerName,
        if (notes != null && notes.isNotEmpty) 'notes': notes,
        if (discount != null) 'discount': discount,
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final order = data['order'] as Map<String, dynamic>?;
    if (order == null) {
      throw PosApiException('Send to kitchen response missing order payload.');
    }
    return PlacedPosOrder.fromJson(order);
  }

  Future<PlacedPosOrder> appendToKitchen(
    PosSession session, {
    required int orderId,
    required List<Map<String, dynamic>> items,
    required String type,
    int? tableId,
    int? customerId,
    String? customerName,
    String? notes,
    Map<String, dynamic>? discount,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/send-to-kitchen'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'items': items,
        'type': type,
        if (tableId != null) 'table_id': tableId,
        if (customerId != null) 'customer_id': customerId,
        if (customerName != null && customerName.isNotEmpty)
          'customer_name': customerName,
        if (notes != null && notes.isNotEmpty) 'notes': notes,
        if (discount != null) 'discount': discount,
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final order = data['order'] as Map<String, dynamic>?;
    if (order == null) {
      throw PosApiException('Append to kitchen response missing order payload.');
    }
    return PlacedPosOrder.fromJson(order);
  }

  Future<Map<String, dynamic>> requestBill(
    PosSession session, {
    required int orderId,
    String mode = 'full',
    List<int>? orderItemIds,
    int? parts,
    String? note,
  }) async {
    final body = <String, dynamic>{
      'mode': mode,
      if (orderItemIds != null && orderItemIds.isNotEmpty)
        'order_item_ids': orderItemIds,
      if (parts != null) 'parts': parts,
      if (note != null && note.trim().isNotEmpty) 'note': note.trim(),
    };
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/request-bill'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode(body),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  Future<Map<String, dynamic>> clearBillRequest(
    PosSession session, {
    required int orderId,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/clear-bill-request'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode(const {}),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  /// Captain run-food: mark ready kitchen ticket(s) as served/delivered.
  Future<Map<String, dynamic>> markServed(
    PosSession session, {
    required int orderId,
    int? kitchenTicketId,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId/mark-served'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        if (kitchenTicketId != null) 'kitchen_ticket_id': kitchenTicketId,
      }),
    );
    final json = await _decode(response);
    return json['data'] as Map<String, dynamic>? ?? json;
  }

  /// Update an existing held / open POS ticket (append items to same table session).
  Future<PlacedPosOrder> syncOpenOrder(
    PosSession session, {
    required int orderId,
    required List<Map<String, dynamic>> items,
    required String type,
    int? tableId,
    int? customerId,
    String? customerName,
    String? notes,
    Map<String, dynamic>? discount,
  }) async {
    final response = await _client.put(
      Uri.parse('${session.apiBaseUrl}/orders/$orderId'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'items': items,
        'type': type,
        if (tableId != null) 'table_id': tableId,
        if (customerId != null) 'customer_id': customerId,
        if (customerName != null && customerName.isNotEmpty)
          'customer_name': customerName,
        if (notes != null && notes.isNotEmpty) 'notes': notes,
        if (discount != null) 'discount': discount,
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final order = data['order'] as Map<String, dynamic>?;
    if (order == null) {
      throw PosApiException('Sync response missing order payload.');
    }
    return PlacedPosOrder.fromJson(order);
  }

  // —— POS Admin (privilege-gated manage UI) ——

  Map<String, String> _adminHeaders(PosSession session) => _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      );

  /// Multipart must not set Content-Type (boundary is set by the client).
  Map<String, String> _adminAuthHeaders(PosSession session) => {
        'Accept': 'application/json',
        'X-Pos-Platform': posPlatformLabel(),
        'X-Pos-App-Version': appVersion,
        'Authorization': 'Bearer ${session.token}',
        'X-Restaurant-Id': '${session.restaurantId}',
        'X-Branch-Id': '${session.branchId}',
      };

  String _adminUrl(PosSession session, String path) =>
      '${session.apiBaseUrl}/admin$path';

  Map<String, dynamic> _unwrapData(Map<String, dynamic> json) =>
      json['data'] as Map<String, dynamic>? ?? json;

  String _multipartFieldValue(dynamic value) {
    if (value is bool) return value ? '1' : '0';
    if (value is List || value is Map) return jsonEncode(value);
    return '$value';
  }

  Future<Map<String, dynamic>> _sendAdminJson(
    PosSession session, {
    required String method,
    required String path,
    required Map<String, dynamic> body,
  }) async {
    final uri = Uri.parse(_adminUrl(session, path));
    final headers = _adminHeaders(session);
    final encoded = jsonEncode(body);
    final http.Response response;
    switch (method) {
      case 'POST':
        response = await _client.post(uri, headers: headers, body: encoded);
      case 'PATCH':
        response = await _client.patch(uri, headers: headers, body: encoded);
      case 'PUT':
        response = await _client.put(uri, headers: headers, body: encoded);
      default:
        throw ArgumentError('Unsupported method $method');
    }
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> _sendAdminMenuWrite(
    PosSession session, {
    required String method,
    required String path,
    required Map<String, dynamic> body,
    XFile? imageFile,
  }) async {
    if (imageFile == null) {
      return _sendAdminJson(session, method: method, path: path, body: body);
    }

    // Multipart has no representation for an empty array. Clear existing
    // associations through JSON before uploading the image; new records
    // already start with no associations when these fields are omitted.
    if (method != 'POST' &&
        body.values.any((value) => value is List && value.isEmpty)) {
      await _sendAdminJson(session, method: method, path: path, body: body);
    }

    final request = http.MultipartRequest(
      method,
      Uri.parse(_adminUrl(session, path)),
    );
    request.headers.addAll(_adminAuthHeaders(session));
    body.forEach((key, value) {
      if (value == null) return;
      if (value is List) {
        for (var index = 0; index < value.length; index++) {
          request.fields['$key[$index]'] = _multipartFieldValue(value[index]);
        }
        return;
      }
      request.fields[key] = _multipartFieldValue(value);
    });
    final bytes = await imageFile.readAsBytes();
    final filename = imageFile.name.isNotEmpty
        ? imageFile.name
        : 'menu-image.jpg';
    request.files.add(
      http.MultipartFile.fromBytes('image', bytes, filename: filename),
    );
    final streamed = await _client.send(request);
    final response = await http.Response.fromStream(streamed);
    return _unwrapData(await _decode(response));
  }

  Future<PosSession> createMenuImportSession(
    PosSession session, {
    bool refresh = false,
  }) async {
    final key =
        '${session.token}|${session.restaurantId}|${session.branchId}|admin';
    if (!refresh) {
      final cached = _scopedTokens[key];
      if (cached != null && cached.isNotEmpty) {
        return PosSession.fromJson({...session.toJson(), 'token': cached});
      }
    }
    final token = await issueScopedToken(session, ability: 'admin');
    _scopedTokens[key] = token;
    return PosSession.fromJson({...session.toJson(), 'token': token});
  }

  Future<Map<String, dynamic>> menuImportGet(
    PosSession session, [
    int? id,
  ]) async {
    final response = await _client
        .get(
          Uri.parse(
            '${session.v1BaseUrl}/admin/menu-import/${id ?? 'capabilities'}',
          ),
          headers: _adminHeaders(session),
        )
        .timeout(const Duration(seconds: 30));
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> menuImportAction(
    PosSession session,
    int id,
    String action, {
    List<Map<String, dynamic>>? rows,
  }) async {
    final uri = Uri.parse('${session.v1BaseUrl}/admin/menu-import/$id/$action');
    final body = jsonEncode(rows == null ? {} : {'rows': rows});
    final response =
        await (action == 'draft'
                ? _client.put(uri, headers: _adminHeaders(session), body: body)
                : _client.post(
                    uri,
                    headers: _adminHeaders(session),
                    body: body,
                  ))
            .timeout(const Duration(seconds: 30));
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> menuImportUpload(
    PosSession session, {
    required XFile file,
    int? id,
    int? rowIndex,
    bool aiAssist = true,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse(
        '${session.v1BaseUrl}/admin/menu-import${id == null ? '' : '/$id/draft-image'}',
      ),
    );
    request.headers.addAll(_adminAuthHeaders(session));
    request.fields.addAll(
      id == null
          ? {'ai_assist': aiAssist ? '1' : '0'}
          : {'row_index': '$rowIndex', 'remove': '0'},
    );
    final mime =
        menuImportMimeTypes[file.name.split('.').last.toLowerCase()] ?? file.mimeType;
    request.files.add(
      http.MultipartFile.fromBytes(
        id == null ? 'file' : 'image',
        await file.readAsBytes(),
        filename: file.name,
        contentType: mime == null ? null : MediaType.parse(mime),
      ),
    );
    final response = await (() async {
      return http.Response.fromStream(await _client.send(request));
    })().timeout(const Duration(minutes: 2));
    return _unwrapData(await _decode(response));
  }

  /// Product photo from the same AI image route the web menu editor uses.
  ///
  /// That route is cookie-protected. A POS token is accepted after the CSRF
  /// cookie from `/sanctum/csrf-cookie` is sent back.
  Future<XFile> generateMenuItemImage(
    PosSession session, {
    required String name,
    String description = '',
    String style = 'catalog',
    String keywords = '',
    String? itemType,
    String? categoryName,
  }) async {
    final origin = _origin(session);
    final csrf = await _client
        .get(
          Uri.parse('$origin/sanctum/csrf-cookie'),
          headers: const {'Accept': 'application/json'},
        )
        .timeout(const Duration(seconds: 20));
    if (csrf.statusCode < 200 || csrf.statusCode >= 300) {
      throw PosApiException(
        'Image generation could not start.',
        statusCode: csrf.statusCode,
      );
    }
    final xsrf = _cookieValue(csrf, 'XSRF-TOKEN');
    if (xsrf == null || xsrf.isEmpty) {
      throw PosApiException('Image generation could not start.');
    }
    final response = await _client
        .post(
          Uri.parse('$origin/ai/menu/generate-image'),
          headers: {
            'Accept': 'application/json',
            'Content-Type': 'application/json',
            'Authorization': 'Bearer ${session.token}',
            'X-XSRF-TOKEN': xsrf,
            'X-Requested-With': 'XMLHttpRequest',
            'Origin': origin,
            'Referer': '$origin/',
            'Cookie': _cookieHeader(csrf),
          },
          body: jsonEncode({
            'name': name,
            'description': description,
            'restaurant_id': session.restaurantId,
            'style': style,
            'keywords': keywords,
            if (itemType != null && itemType.isNotEmpty) 'item_type': itemType,
            if (categoryName != null && categoryName.isNotEmpty)
              'category_name': categoryName,
          }),
        )
        .timeout(const Duration(seconds: 180));
    final body = await _decode(response, recordBackoff: false);
    final data = body['data'] is Map
        ? Map<String, dynamic>.from(body['data'] as Map)
        : body;
    final imageUrl = '${data['image_url'] ?? ''}'.trim();
    if (imageUrl.isEmpty) {
      throw PosApiException('The server did not return an image.');
    }
    return _imageFileFromUrl(origin, imageUrl);
  }

  /// Sales and feedback summary from the web reports route
  /// `POST /ai/insights/generate`.
  ///
  /// Same cookie session as the menu image route: CSRF from
  /// `/sanctum/csrf-cookie`, then the POS bearer token.
  Future<Map<String, dynamic>> generateSalesInsights(
    PosSession session, {
    required String timeframe,
  }) async {
    final origin = _origin(session);
    final headers = await _webJsonHeaders(session, origin);
    final response = await _client
        .post(
          Uri.parse('$origin/ai/insights/generate'),
          headers: headers,
          body: jsonEncode({
            'restaurant_id': session.restaurantId,
            'timeframe': timeframe,
          }),
        )
        .timeout(const Duration(seconds: 120));
    final body = await _decode(response, recordBackoff: false);
    final report = body['report'] ??
        (body['data'] is Map ? (body['data'] as Map)['report'] : null);
    if (report is! Map) {
      throw PosApiException('The server did not return insights.');
    }
    return Map<String, dynamic>.from(report);
  }

  Future<Map<String, String>> _webJsonHeaders(
    PosSession session,
    String origin,
  ) async {
    final csrf = await _client
        .get(
          Uri.parse('$origin/sanctum/csrf-cookie'),
          headers: const {'Accept': 'application/json'},
        )
        .timeout(const Duration(seconds: 20));
    if (csrf.statusCode < 200 || csrf.statusCode >= 300) {
      throw PosApiException(
        'Insights could not start.',
        statusCode: csrf.statusCode,
      );
    }
    final xsrf = _cookieValue(csrf, 'XSRF-TOKEN');
    if (xsrf == null || xsrf.isEmpty) {
      throw PosApiException('Insights could not start.');
    }
    return {
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      'Authorization': 'Bearer ${session.token}',
      'X-XSRF-TOKEN': xsrf,
      'X-Requested-With': 'XMLHttpRequest',
      'Origin': origin,
      'Referer': '$origin/',
      'Cookie': _cookieHeader(csrf),
    };
  }

  String _origin(PosSession session) {
    var base = session.serverUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  String? _cookieValue(http.Response response, String name) {
    for (final raw in response.headersSplitValues['set-cookie'] ?? const []) {
      final pair = raw.split(';').first.trim();
      final eq = pair.indexOf('=');
      if (eq <= 0) continue;
      if (pair.substring(0, eq).trim() != name) continue;
      return Uri.decodeComponent(pair.substring(eq + 1).trim());
    }
    return null;
  }

  String _cookieHeader(http.Response response) {
    final parts = <String>[];
    for (final raw in response.headersSplitValues['set-cookie'] ?? const []) {
      final pair = raw.split(';').first.trim();
      if (pair.contains('=')) parts.add(pair);
    }
    return parts.join('; ');
  }

  Future<XFile> _imageFileFromUrl(String origin, String imageUrl) async {
    if (imageUrl.startsWith('data:')) {
      final comma = imageUrl.indexOf(',');
      if (comma <= 0) {
        throw PosApiException('The generated image could not be read.');
      }
      final meta = imageUrl.substring(0, comma);
      final bytes = base64Decode(imageUrl.substring(comma + 1));
      final png = meta.contains('png');
      return XFile.fromData(
        bytes,
        name: png ? 'ai-item.png' : 'ai-item.jpg',
        mimeType: png ? 'image/png' : 'image/jpeg',
      );
    }
    final uri = imageUrl.startsWith('http')
        ? Uri.parse(imageUrl)
        : Uri.parse('$origin${imageUrl.startsWith('/') ? '' : '/'}$imageUrl');
    final downloaded = await _client.get(uri).timeout(const Duration(seconds: 60));
    if (downloaded.statusCode < 200 || downloaded.statusCode >= 300) {
      throw PosApiException(
        'The generated image could not be downloaded.',
        statusCode: downloaded.statusCode,
      );
    }
    final type = downloaded.headers['content-type'] ?? '';
    final png = type.contains('png') || imageUrl.toLowerCase().contains('.png');
    return XFile.fromData(
      downloaded.bodyBytes,
      name: png ? 'ai-item.png' : 'ai-item.jpg',
      mimeType: png ? 'image/png' : 'image/jpeg',
    );
  }

  Future<String> menuImportErrors(PosSession session, int id) async {
    final response = await _client
        .get(
          Uri.parse('${session.v1BaseUrl}/admin/menu-import/$id/errors'),
          headers: {
            ..._adminHeaders(session),
            'Accept': 'text/csv, application/json',
          },
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await _decode(response);
    }
    return response.body;
  }

  Future<AdminMenuPayload> fetchAdminMenu(PosSession session) async {
    final response = await _client.get(
      Uri.parse(_adminUrl(session, '/menu')),
      headers: _adminHeaders(session),
    );
    final json = await _decode(response);
    return AdminMenuPayload.fromJson(_unwrapData(json));
  }

  Future<Map<String, dynamic>> fetchMenuExportData(PosSession session) async {
    final response = await _client.get(
      Uri.parse('${session.v1BaseUrl}/admin/menu'),
      headers: _adminHeaders(session),
    ).timeout(const Duration(seconds: 30));
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> fetchAdminSettings(PosSession session) async {
    try {
      return await _fetchAdminSettingsOnce(session);
    } on PosApiException catch (error) {
      if (error.statusCode != 401 && error.statusCode != 403) rethrow;
    }
    final scoped = await createMenuImportSession(session);
    return _fetchAdminSettingsOnce(scoped);
  }

  Future<Map<String, dynamic>> _fetchAdminSettingsOnce(
    PosSession session,
  ) async {
    final response = await _client.get(
      Uri.parse('${session.v1BaseUrl}/admin/settings'),
      headers: _adminHeaders(session),
    );
    final json = await _decode(response);
    final data = _unwrapData(json);
    final settings = data['settings'];
    if (settings is Map) return Map<String, dynamic>.from(settings);
    return data;
  }

  /// Saves weighing inside the ordering settings tab. [current] is the
  /// settings document from [fetchAdminSettings]; other ordering fields are kept.
  Future<void> updateWeighingSettings(
    PosSession session, {
    required Map<String, dynamic> current,
    required WeighingSettings weighing,
  }) async {
    await _patchAdminSettings(
      session,
      orderingSettingsUpdate(current: current, weighing: weighing),
    );
  }

  /// Saves `require_shift_for_pos` inside the ordering settings tab, keeping
  /// all other ordering and weighing fields intact so it stays in sync with web.
  Future<void> updateRequireShiftForPos(
    PosSession session, {
    required Map<String, dynamic> current,
    required bool requireShiftForPos,
  }) async {
    await _patchAdminSettings(
      session,
      orderingRequireShiftUpdate(
        current: current,
        requireShiftForPos: requireShiftForPos,
      ),
    );
  }

  Future<void> _patchAdminSettings(
    PosSession session,
    Map<String, dynamic> body,
  ) async {
    try {
      await _client
          .patch(
            Uri.parse('${session.v1BaseUrl}/admin/settings'),
            headers: _adminHeaders(session),
            body: jsonEncode(body),
          )
          .then(_decode);
      return;
    } on PosApiException catch (error) {
      if (error.statusCode != 401 && error.statusCode != 403) rethrow;
    }
    final scoped = await createMenuImportSession(session);
    await _client
        .patch(
          Uri.parse('${scoped.v1BaseUrl}/admin/settings'),
          headers: _adminHeaders(scoped),
          body: jsonEncode(body),
        )
        .then(_decode);
  }

  Future<PosOpeningHoursPayload> fetchOpeningHours(PosSession session) async {
    final response = await _client.get(
      Uri.parse(_adminUrl(session, '/opening-hours')),
      headers: _adminHeaders(session),
    );
    final json = await _decode(response);
    return PosOpeningHoursPayload.fromJson(_unwrapData(json));
  }

  Future<PosOpeningHoursPayload> setGuestOrderingOpen(
    PosSession session, {
    required bool acceptOnlineOrders,
  }) async {
    final data = await _sendAdminJson(
      session,
      method: 'PATCH',
      path: '/guest-ordering',
      body: {'accept_online_orders': acceptOnlineOrders},
    );
    return PosOpeningHoursPayload.fromJson(data);
  }

  Future<PosOpeningHoursPayload> updateOpeningHours(
    PosSession session, {
    required bool acceptOnlineOrders,
    required bool openingHoursEnabled,
    required String timezone,
    required Map<String, dynamic> schedule,
    required String closedMessage,
  }) async {
    final data = await _sendAdminJson(
      session,
      method: 'PUT',
      path: '/opening-hours',
      body: {
        'accept_online_orders': acceptOnlineOrders,
        'opening_hours_enabled': openingHoursEnabled,
        'opening_hours_timezone': timezone,
        'opening_hours_schedule': schedule,
        'opening_hours_closed_message': closedMessage,
      },
    );
    return PosOpeningHoursPayload.fromJson(data);
  }

  Future<Map<String, dynamic>> createAdminMenuItem(
    PosSession session, {
    required Map<String, dynamic> body,
    XFile? imageFile,
  }) {
    return _sendAdminMenuWrite(
      session,
      method: 'POST',
      path: '/menu-items',
      body: body,
      imageFile: imageFile,
    );
  }

  Future<Map<String, dynamic>> updateAdminMenuItem(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
    XFile? imageFile,
  }) {
    return _sendAdminMenuWrite(
      session,
      method: 'PATCH',
      path: '/menu-items/$id',
      body: body,
      imageFile: imageFile,
    );
  }

  /// Writes sold-by / PLU through the admin menu resource the web editor uses.
  ///
  /// First tries the REST endpoint `/api/v1/admin/menu/items/{id}`. If that
  /// route is missing or ignores weighing fields, falls back to the web
  /// editor's CSRF-protected route `POST /admin/menu-items/{id}` (`_method=PUT`).
  /// A validation failure is thrown.
  Future<bool> syncAdminMenuItemWeighing(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    if (body['sold_by'] == null) return false;
    final apiAccepted = await _tryApiAdminMenuWeighing(session, id: id, body: body);
    if (apiAccepted) return true;
    return _tryWebAdminMenuWeighing(session, id: id, body: body);
  }

  Future<bool> _tryApiAdminMenuWeighing(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    try {
      final attempt = await _writeAdminMenuItem(session, id: id, body: body);
      if (attempt == null) return false;
      return _weighingWriteAccepted(attempt, body);
    } on PosApiException catch (error) {
      if (error.statusCode != 401 && error.statusCode != 403) rethrow;
    }
    try {
      final scoped = await createMenuImportSession(session);
      final retry = await _writeAdminMenuItem(scoped, id: id, body: body);
      if (retry == null) return false;
      return _weighingWriteAccepted(retry, body);
    } on PosApiException catch (error) {
      if (error.statusCode == 401 || error.statusCode == 403) {
        return false;
      }
      rethrow;
    }
  }

  Future<bool> _tryWebAdminMenuWeighing(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    try {
      return await _writeWebAdminMenuItem(session, id: id, body: body);
    } on PosApiException catch (error) {
      if (error.statusCode != 401 && error.statusCode != 403) rethrow;
    }
    final scoped = await createMenuImportSession(session);
    return _writeWebAdminMenuItem(scoped, id: id, body: body);
  }

  Future<bool> _writeWebAdminMenuItem(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final origin = _origin(session);
    // Browsers block cross-origin requests to Laravel web routes (/admin/*)
    // unless CORS headers are explicitly configured on them.
    if (kIsWeb && Uri.base.origin != origin) {
      return false;
    }
    try {
      final csrf = await _client
          .get(
            Uri.parse('$origin/sanctum/csrf-cookie'),
            headers: const {'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 20));
      if (csrf.statusCode < 200 || csrf.statusCode >= 300) {
        return false;
      }
      final xsrf = _cookieValue(csrf, 'XSRF-TOKEN');
      final cookie = _cookieHeader(csrf);

      final request = http.MultipartRequest(
        'POST',
        Uri.parse('$origin/admin/menu-items/$id'),
      )..followRedirects = false;
      request.headers.addAll({
        'Accept': 'application/json',
        'Authorization': 'Bearer ${session.token}',
        if (xsrf != null && xsrf.isNotEmpty) 'X-XSRF-TOKEN': xsrf,
        'X-Requested-With': 'XMLHttpRequest',
        'Origin': origin,
        'Referer': '$origin/admin/menu-items',
        if (cookie.isNotEmpty) 'Cookie': cookie,
        'X-Restaurant-Id': '${session.restaurantId}',
        'X-Branch-Id': '${session.branchId}',
        'X-Pos-App-Version': appVersion,
      });

      request.fields['_method'] = 'PUT';
      request.fields['remove_image'] = '0';
      body.forEach((key, value) {
        if (value == null) {
          if (key == 'description' ||
              key == 'plu_code' ||
              key == 'min_weight' ||
              key == 'max_weight') {
            request.fields[key] = '';
          }
          return;
        }
        if (value is List) {
          for (var index = 0; index < value.length; index++) {
            request.fields['$key[$index]'] = _multipartFieldValue(value[index]);
          }
          return;
        }
        request.fields[key] = _multipartFieldValue(value);
      });
      if (body['sold_by'] != 'weight') {
        request.fields.putIfAbsent('plu_code', () => '');
        request.fields.putIfAbsent('min_weight', () => '');
        request.fields.putIfAbsent('max_weight', () => '');
      }

      final streamed = await _client.send(request);
      final response = await http.Response.fromStream(streamed);
      final status = response.statusCode;

      if (status == 404 || status == 405 || status == 419) return false;
      if (status == 401 || status == 403) {
        throw PosApiException('Unauthorized', statusCode: status);
      }
      if (status >= 300 && status < 400) {
        final location = (response.headers['location'] ?? '').toLowerCase();
        if (location.contains('/login')) {
          throw PosApiException('Unauthorized', statusCode: 401);
        }
        return true;
      }
      if (status >= 200 && status < 300) {
        try {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic>) {
            final component = '${decoded['component'] ?? ''}'.toLowerCase();
            if (component.contains('login')) {
              throw PosApiException('Unauthorized', statusCode: 401);
            }
            return _weighingWriteAccepted(_unwrapData(decoded), body);
          }
        } catch (e) {
          if (e is PosApiException) rethrow;
          // Web redirect followed by BrowserClient returns HTML of /admin/menu-items.
          final lower = response.body.toLowerCase();
          if (lower.contains('name="password"') && lower.contains('/login')) {
            throw PosApiException('Unauthorized', statusCode: 401);
          }
        }
        return true;
      }

      await _decode(response);
      return false;
    } on http.ClientException {
      return false;
    }
  }

  Future<Map<String, dynamic>?> _writeAdminMenuItem(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final uri = Uri.parse('${session.v1BaseUrl}/admin/menu/items/$id');
    final headers = _adminHeaders(session);
    final encoded = jsonEncode(body);
    final patched = await _client.patch(uri, headers: headers, body: encoded);
    if (patched.statusCode == 404 || patched.statusCode == 405) {
      final replaced = await _client.put(uri, headers: headers, body: encoded);
      if (replaced.statusCode == 404 || replaced.statusCode == 405) {
        return null;
      }
      return _unwrapData(await _decode(replaced));
    }
    if (patched.statusCode == 415) {
      return _writeAdminMenuItemForm(session, id: id, body: body);
    }
    return _unwrapData(await _decode(patched));
  }

  Future<Map<String, dynamic>> _writeAdminMenuItemForm(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('${session.v1BaseUrl}/admin/menu/items/$id'),
    );
    request.headers.addAll(_adminAuthHeaders(session));
    request.fields['_method'] = 'PUT';
    body.forEach((key, value) {
      if (value == null) return;
      if (value is List) {
        for (final entry in value) {
          request.fields['$key[]'] = _multipartFieldValue(entry);
        }
        return;
      }
      request.fields[key] = _multipartFieldValue(value);
    });
    final streamed = await _client.send(request);
    final response = await http.Response.fromStream(streamed);
    return _unwrapData(await _decode(response));
  }

  bool _weighingWriteAccepted(
    Map<String, dynamic> data,
    Map<String, dynamic> body,
  ) {
    final item = _menuItemMap(data);
    if (item == null || !item.containsKey('sold_by')) return true;
    final sent = body['sold_by']?.toString();
    if (item['sold_by']?.toString() != sent) return false;
    if (sent != 'weight' || !body.containsKey('plu_code')) return true;
    final sentPlu = body['plu_code']?.toString().trim() ?? '';
    final savedPlu = item['plu_code']?.toString().trim() ?? '';
    return sentPlu.isEmpty || savedPlu == sentPlu;
  }

  Map<String, dynamic>? _menuItemMap(Map<String, dynamic> data) {
    for (final key in ['item', 'menu_item', 'menuItem']) {
      final value = data[key];
      if (value is Map) return Map<String, dynamic>.from(value);
    }
    if (data.containsKey('sold_by') || data.containsKey('id')) return data;
    return null;
  }

  int? menuItemIdFromResponse(Map<String, dynamic> data) {
    final item = _menuItemMap(data);
    final raw = item?['id'];
    if (raw is num && raw > 0) return raw.toInt();
    return null;
  }

  Future<bool> toggleAdminMenuItemAvailable(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/menu-items/$id/toggle-available')),
      headers: _adminHeaders(session),
    );
    final data = _unwrapData(await _decode(response));
    return data['is_available'] == true;
  }

  Future<void> deleteAdminMenuItem(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.delete(
      Uri.parse(_adminUrl(session, '/menu-items/$id')),
      headers: _adminHeaders(session),
    );
    await _decode(response);
  }

  Future<Map<String, dynamic>> createAdminMenuCategory(
    PosSession session, {
    required Map<String, dynamic> body,
    XFile? imageFile,
  }) {
    return _sendAdminMenuWrite(
      session,
      method: 'POST',
      path: '/menu-categories',
      body: body,
      imageFile: imageFile,
    );
  }

  Future<Map<String, dynamic>> updateAdminMenuCategory(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
    XFile? imageFile,
  }) {
    return _sendAdminMenuWrite(
      session,
      method: 'PATCH',
      path: '/menu-categories/$id',
      body: body,
      imageFile: imageFile,
    );
  }

  Future<bool> toggleAdminMenuCategoryActive(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/menu-categories/$id/toggle-active')),
      headers: _adminHeaders(session),
    );
    final data = _unwrapData(await _decode(response));
    return data['is_active'] == true;
  }

  Future<void> deleteAdminMenuCategory(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.delete(
      Uri.parse(_adminUrl(session, '/menu-categories/$id')),
      headers: _adminHeaders(session),
    );
    await _decode(response);
  }

  Future<void> reorderAdminMenuCategories(
    PosSession session, {
    required List<int> order,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/menu-categories/reorder')),
      headers: _adminHeaders(session),
      body: jsonEncode({'order': order}),
    );
    await _decode(response);
  }

  Future<void> reorderAdminMenuItems(
    PosSession session, {
    required int categoryId,
    required List<int> order,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/menu-items/reorder')),
      headers: _adminHeaders(session),
      body: jsonEncode({
        'menu_category_id': categoryId,
        'order': order,
      }),
    );
    await _decode(response);
  }

  Future<List<AdminMenuModifier>> fetchAdminModifiers(PosSession session) async {
    final response = await _client.get(
      Uri.parse(_adminUrl(session, '/menu-modifiers')),
      headers: _adminHeaders(session),
    );
    final data = _unwrapData(await _decode(response));
    return (data['modifiers'] as List<dynamic>? ?? [])
        .whereType<Map>()
        .map((e) => AdminMenuModifier.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<Map<String, dynamic>> createAdminModifier(
    PosSession session, {
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/menu-modifiers')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> updateAdminModifier(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/menu-modifiers/$id')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<void> deleteAdminModifier(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.delete(
      Uri.parse(_adminUrl(session, '/menu-modifiers/$id')),
      headers: _adminHeaders(session),
    );
    await _decode(response);
  }

  Future<List<AdminMenuTimeSlot>> fetchAdminTimeSlots(
    PosSession session,
  ) async {
    final response = await _client.get(
      Uri.parse(_adminUrl(session, '/menu-time-slots')),
      headers: _adminHeaders(session),
    );
    final data = _unwrapData(await _decode(response));
    return (data['time_slots'] as List<dynamic>? ?? [])
        .whereType<Map>()
        .map((e) => AdminMenuTimeSlot.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  }

  Future<Map<String, dynamic>> createAdminTimeSlot(
    PosSession session, {
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/menu-time-slots')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> updateAdminTimeSlot(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/menu-time-slots/$id')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<void> deleteAdminTimeSlot(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.delete(
      Uri.parse(_adminUrl(session, '/menu-time-slots/$id')),
      headers: _adminHeaders(session),
    );
    await _decode(response);
  }

  Future<AdminTablesPayload> fetchAdminTables(PosSession session) async {
    final response = await _client.get(
      Uri.parse(_adminUrl(session, '/tables')),
      headers: _adminHeaders(session),
    );
    return AdminTablesPayload.fromJson(_unwrapData(await _decode(response)));
  }

  Future<Map<String, dynamic>> createAdminTable(
    PosSession session, {
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/tables')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> updateAdminTable(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/tables/$id')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<void> deleteAdminTable(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.delete(
      Uri.parse(_adminUrl(session, '/tables/$id')),
      headers: _adminHeaders(session),
    );
    await _decode(response);
  }

  Future<Map<String, dynamic>> updateAdminTableStatus(
    PosSession session, {
    required int id,
    required String status,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/tables/$id/status')),
      headers: _adminHeaders(session),
      body: jsonEncode({'status': status}),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> createAdminTableArea(
    PosSession session, {
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/table-areas')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> updateAdminTableArea(
    PosSession session, {
    required int id,
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/table-areas/$id')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    return _unwrapData(await _decode(response));
  }

  Future<void> deleteAdminTableArea(
    PosSession session, {
    required int id,
  }) async {
    final response = await _client.delete(
      Uri.parse(_adminUrl(session, '/table-areas/$id')),
      headers: _adminHeaders(session),
    );
    await _decode(response);
  }

  Future<void> updateAdminFloorPlan(
    PosSession session, {
    required Map<String, dynamic> body,
  }) async {
    final response = await _client.put(
      Uri.parse(_adminUrl(session, '/floor-plan')),
      headers: _adminHeaders(session),
      body: jsonEncode(body),
    );
    await _decode(response);
  }

  Future<AdminOrdersPage> fetchAdminOrders(
    PosSession session, {
    String? q,
    String? status,
    String? source,
    String period = 'today',
    String payment = 'all',
    int page = 1,
  }) async {
    if (status == 'draft') {
      return _fetchDraftAdminOrders(
        session,
        q: q,
        source: source,
        period: period,
        payment: payment,
        page: page,
      );
    }

    final uri = Uri.parse(_adminUrl(session, '/orders')).replace(
      queryParameters: {
        if (q != null && q.trim().isNotEmpty) 'q': q.trim(),
        if (status != null && status.isNotEmpty) 'status': status,
        if (source != null && source.isNotEmpty) 'source': source,
        'period': period,
        'payment': payment,
        'page': '$page',
      },
    );
    final response = await _client.get(uri, headers: _adminHeaders(session));
    return _adminOrdersPage(await _decode(response));
  }

  /// Draft orders use the same date range as the web admin list.
  /// The POS status filter rejects `draft`, so this tries the admin orders
  /// API and then keeps only draft rows from the normal list.
  Future<AdminOrdersPage> _fetchDraftAdminOrders(
    PosSession session, {
    String? q,
    String? source,
    required String period,
    required String payment,
    required int page,
  }) async {
    final range = _adminOrderDateRange(period);
    final query = <String, String>{
      'status': 'draft',
      'branch': '${session.branchId}',
      if (q != null && q.trim().isNotEmpty) 'q': q.trim(),
      if (source != null && source.isNotEmpty) 'source': source,
      if (range.from != null) 'date_from': range.from!,
      if (range.to != null) 'date_to': range.to!,
      if (payment != 'all') 'payment': payment,
      'page': '$page',
    };
    final headers = _adminHeaders(session);
    final uris = [
      Uri.parse('${session.v1BaseUrl}/admin/orders').replace(queryParameters: query),
      Uri.parse(_adminUrl(session, '/orders')).replace(queryParameters: query),
    ];
    for (final uri in uris) {
      try {
        final response = await _client.get(uri, headers: headers);
        final loaded = _adminOrdersPage(await _decode(response));
        final drafts = _onlyDraftOrders(loaded);
        if (drafts.orders.isNotEmpty || loaded.orders.isEmpty) {
          return drafts;
        }
      } on Object {
        // This route does not accept draft, or it is not available.
      }
    }

    try {
      final recent = await fetchRecentOrders(
        session,
        filter: period == 'all' ? 'all' : 'today',
        query: q,
        page: page,
        perPage: 50,
      );
      final rows = (recent['orders'] as List?)
              ?.whereType<Map>()
              .map((row) => AdminOrderSummary.fromJson(Map<String, dynamic>.from(row)))
              .where((order) => order.status.toLowerCase() == 'draft')
              .toList() ??
          const <AdminOrderSummary>[];
      if (rows.isNotEmpty) {
        final meta = recent['meta'] is Map
            ? Map<String, dynamic>.from(recent['meta'] as Map)
            : const <String, dynamic>{};
        return AdminOrdersPage(
          orders: rows,
          currentPage: meta['current_page'] as int? ?? page,
          lastPage: meta['last_page'] as int? ?? 1,
          total: rows.length,
        );
      }
    } on Object {
      // Recent orders can omit drafts. The period list is the last source.
    }

    final fallback = await _client.get(
      Uri.parse(_adminUrl(session, '/orders')).replace(
        queryParameters: {
          if (q != null && q.trim().isNotEmpty) 'q': q.trim(),
          if (source != null && source.isNotEmpty) 'source': source,
          'period': period,
          'payment': payment,
          'page': '$page',
        },
      ),
      headers: headers,
    );
    return _onlyDraftOrders(_adminOrdersPage(await _decode(fallback)));
  }

  AdminOrdersPage _onlyDraftOrders(AdminOrdersPage page) {
    final drafts = page.orders
        .where((order) => order.status.toLowerCase() == 'draft')
        .toList();
    return AdminOrdersPage(
      orders: drafts,
      currentPage: page.currentPage,
      lastPage: page.lastPage,
      total: drafts.length,
    );
  }

  ({String? from, String? to}) _adminOrderDateRange(String period) {
    final now = DateTime.now();
    String day(DateTime date) {
      final month = date.month.toString().padLeft(2, '0');
      final value = date.day.toString().padLeft(2, '0');
      return '${date.year}-$month-$value';
    }

    return switch (period) {
      'yesterday' => () {
          final date = day(now.subtract(const Duration(days: 1)));
          return (from: date, to: date);
        }(),
      'last_7_days' => (
          from: day(now.subtract(const Duration(days: 6))),
          to: day(now),
        ),
      'all' => (from: null, to: null),
      _ => () {
          final date = day(now);
          return (from: date, to: date);
        }(),
    };
  }

  AdminOrdersPage _adminOrdersPage(Map<String, dynamic> json) {
    final data = json['data'];
    if (data is Map) {
      return AdminOrdersPage.fromJson(Map<String, dynamic>.from(data));
    }
    if (data is List) {
      final meta = json['meta'] is Map
          ? Map<String, dynamic>.from(json['meta'] as Map)
          : <String, dynamic>{};
      return AdminOrdersPage.fromJson({
        'data': data,
        'meta': meta,
      });
    }
    final orders = json['orders'];
    if (orders is List) {
      final meta = json['meta'] is Map
          ? Map<String, dynamic>.from(json['meta'] as Map)
          : <String, dynamic>{};
      return AdminOrdersPage.fromJson({
        'data': orders,
        'meta': meta,
      });
    }
    return AdminOrdersPage.fromJson(json);
  }

  Future<Map<String, dynamic>> fetchAdminOrder(
    PosSession session, {
    required String orderKey,
  }) async {
    final response = await _client.get(
      Uri.parse(_adminUrl(session, '/orders/$orderKey')),
      headers: _adminHeaders(session),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> updateAdminOrderStatus(
    PosSession session, {
    required String orderKey,
    required String status,
    bool refund = false,
    String? cancelReason,
    String? cancelNote,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/orders/$orderKey/status')),
      headers: _adminHeaders(session),
      body: jsonEncode({
        'status': status,
        if (refund) 'refund': true,
        if (cancelReason != null && cancelReason.isNotEmpty)
          'cancel_reason': cancelReason,
        if (cancelNote != null && cancelNote.isNotEmpty) 'cancel_note': cancelNote,
      }),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> reopenAdminOrder(
    PosSession session, {
    required String orderKey,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/orders/$orderKey/reopen')),
      headers: _adminHeaders(session),
      body: jsonEncode(const <String, dynamic>{}),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> markAdminOrderPaid(
    PosSession session, {
    required String orderKey,
    String? method,
    bool complete = false,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/orders/$orderKey/mark-paid')),
      headers: _adminHeaders(session),
      body: jsonEncode({
        if (method != null && method.isNotEmpty) 'method': method,
        if (complete) 'complete': true,
      }),
    );
    return _unwrapData(await _decode(response));
  }

  Future<Map<String, dynamic>> updateAdminOrderPaymentStatus(
    PosSession session, {
    required String orderKey,
    required String paymentStatus,
    String? paymentMethod,
    String? transactionId,
  }) async {
    final response = await _client.patch(
      Uri.parse(_adminUrl(session, '/orders/$orderKey/payment-status')),
      headers: _adminHeaders(session),
      body: jsonEncode({
        'payment_status': paymentStatus,
        if (paymentMethod != null) 'payment_method': paymentMethod,
        if (transactionId != null) 'transaction_id': transactionId,
      }),
    );
    return _unwrapData(await _decode(response));
  }

  Future<AdminPaymentCheckResult> checkAdminOrderPayment(
    PosSession session, {
    required String orderKey,
  }) async {
    final response = await _client.post(
      Uri.parse(_adminUrl(session, '/orders/$orderKey/check-payment')),
      headers: _adminHeaders(session),
    );
    return AdminPaymentCheckResult.fromJson(
      _unwrapData(await _decode(response)),
    );
  }

  /// Mint a narrowly-scoped token (e.g. kitchen KDS) without re-login.
  Future<String> issueScopedToken(
    PosSession session, {
    required String ability,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.authBaseUrl}/scoped-token'),
      headers: _jsonHeaders(
        token: session.token,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({
        'token_ability': ability,
        'device_name': '${PosAppInfo.displayName} ($ability)',
      }),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final token = data['token'] as String?;
    if (token == null || token.isEmpty) {
      throw PosApiException('Scoped token was not returned.');
    }
    return token;
  }

  Future<KitchenBootstrap> fetchKitchenBootstrap({
    required PosSession session,
    required String kitchenToken,
  }) async {
    final response = await _client.get(
      Uri.parse('${session.v1BaseUrl}/kitchen/bootstrap'),
      headers: _jsonHeaders(
        token: kitchenToken,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    return KitchenBootstrap.fromJson(data);
  }

  Future<({KitchenBoard board, int? selectedKitchenId})> fetchKitchenOrders({
    required PosSession session,
    required String kitchenToken,
    int? kitchenId,
  }) async {
    final query = kitchenId == null ? '' : '?kitchen=$kitchenId';
    final response = await _client.get(
      Uri.parse('${session.v1BaseUrl}/kitchen/orders$query'),
      headers: _jsonHeaders(
        token: kitchenToken,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    final json = await _decode(response);
    final data = json['data'] as Map<String, dynamic>? ?? json;
    final boardRaw = data['orders_by_status'] as Map<String, dynamic>?;
    return (
      board: parseKitchenBoard(boardRaw),
      selectedKitchenId: parseJsonIntOrNull(data['selected_kitchen_id']),
    );
  }

  Future<void> updateKitchenTicketStatus({
    required PosSession session,
    required String kitchenToken,
    required int ticketId,
    required String status,
  }) async {
    final response = await _client.patch(
      Uri.parse('${session.v1BaseUrl}/kitchen/tickets/$ticketId/status'),
      headers: _jsonHeaders(
        token: kitchenToken,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({'status': status}),
    );
    await _decode(response);
  }

  Future<void> updateKitchenItemStatus({
    required PosSession session,
    required String kitchenToken,
    required int itemId,
    required String status,
  }) async {
    final response = await _client.patch(
      Uri.parse('${session.v1BaseUrl}/kitchen/items/$itemId/status'),
      headers: _jsonHeaders(
        token: kitchenToken,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
      body: jsonEncode({'status': status}),
    );
    await _decode(response);
  }

  Future<void> bumpKitchenPriority({
    required PosSession session,
    required String kitchenToken,
    required int orderId,
  }) async {
    final response = await _client.post(
      Uri.parse('${session.v1BaseUrl}/kitchen/orders/$orderId/priority'),
      headers: _jsonHeaders(
        token: kitchenToken,
        restaurantId: session.restaurantId,
        branchId: session.branchId,
      ),
    );
    await _decode(response);
  }

  Future<Map<String, dynamic>> _decode(
    http.Response response, {
    bool recordBackoff = true,
  }) async {
    noteRateHeaders(response);
    Map<String, dynamic> body;
    try {
      body = jsonDecode(response.body) as Map<String, dynamic>;
    } catch (_) {
      throw PosApiException(
        'Invalid server response (${response.statusCode}).',
        statusCode: response.statusCode,
      );
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      return body;
    }

    final fieldErrors = _fieldErrors(body['errors']);
    final message = body['message'] as String? ??
        body['error'] as String? ??
        (fieldErrors.isEmpty ? null : fieldErrors.values.first) ??
        'Request failed (${response.statusCode}).';

    final error = PosApiException(
      message,
      statusCode: response.statusCode,
      retryAfter: _retryAfter(response, body),
      trialExpired: body['trial_expired'] == true,
      subscriptionInactive: body['subscription_inactive'] == true,
      canManageBilling: body['can_manage_billing'] == true,
      billingSelfServe: body['billing_self_serve'] == true,
      coveredByOrganization: body['covered_by_organization'] == true,
      fieldErrors: fieldErrors,
    );
    if (recordBackoff) noteIfRateLimited(error);
    throw error;
  }

  Map<String, String> _fieldErrors(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, String>{};
    raw.forEach((key, value) {
      if (value is List && value.isNotEmpty) {
        final first = value.first?.toString() ?? '';
        if (first.isNotEmpty) out['$key'] = first;
      } else if (value is String && value.isNotEmpty) {
        out['$key'] = value;
      }
    });
    return out;
  }

  Duration? _retryAfter(http.Response response, Map<String, dynamic> body) {
    final header = response.headers['retry-after'];
    final fromHeader = int.tryParse(header ?? '');
    final fromBody = parseJsonIntOrNull(body['retry_after']) ??
        parseJsonIntOrNull(body['retryAfter']);
    final seconds = fromHeader ?? fromBody;
    if (seconds == null || seconds <= 0) return null;
    return Duration(seconds: seconds);
  }

  String _networkErrorMessage(Object error) {
    final store = PosTranslationStore.instance;
    final detail = error.toString();
    if (detail.contains('Operation not permitted')) {
      return store.text(
        'netBlocked',
        'Network access blocked. Check permissions and try again.',
      );
    }
    return store.text(
      'errorNetwork',
      'Could not reach the server. Check your connection and try again.',
    );
  }

  String get defaultServerUrl => _defaultBase;
}
