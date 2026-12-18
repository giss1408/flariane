import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';

import '../data/admin_api.dart';
import '../data/models.dart';
import 'api_client.dart';
import 'config.dart';
import 'secure_store.dart';
import 'web/tab_lock.dart';

/// passwordChange = signed in at auth with a temporary password: a new one must be chosen before anything else.
enum SessionStatus { loading, loggedOut, devicePending, passwordChange, locked, loggedIn }

@immutable
class SessionState {
  const SessionState(this.status, {this.me, this.deviceId, this.message, this.email});

  final SessionStatus status;
  final AdminMe? me;
  final int? deviceId;
  final String? message; // shown on the login screen (e.g. "session expired")
  final String? email;
}

/// Biometric / device-PIN check. Abstracted for tests.
abstract class DeviceUnlocker {
  Future<bool> unlock();
}

class LocalAuthUnlocker implements DeviceUnlocker {
  final _auth = LocalAuthentication();

  @override
  Future<bool> unlock() async {
    // The browser has no device lock to ask. Reached on the web only to retry after a network failure,
    // and init() has already refused any session idle for longer than AppConfig.lockAfter.
    if (kIsWeb) return true;
    try {
      if (!await _auth.isDeviceSupported()) return true; // no lock screen configured: nothing to check against
      return await _auth.authenticate(
        localizedReason: 'Déverrouiller Flariane Admin',
        options: const AuthenticationOptions(stickyAuth: true),
      );
    } catch (_) {
      return false;
    }
  }
}

final secureStoreProvider = Provider<SecureStore>((_) => PlatformSecureStore());
final unlockerProvider = Provider<DeviceUnlocker>((_) => LocalAuthUnlocker());
final apiClientProvider = Provider<ApiClient>((_) => ApiClient(baseUrl: AppConfig.apiBaseUrl));
final adminApiProvider = Provider<AdminApi>((ref) => AdminApi(ref.watch(apiClientProvider), authBaseUrl: AppConfig.authBaseUrl));

/// True in the browser. A provider so the web rules can be tested on the VM.
final webModeProvider = Provider<bool>((_) => kIsWeb);

final sessionProvider = NotifierProvider<SessionController, SessionState>(SessionController.new);

class SessionController extends Notifier<SessionState> {
  SecureStore get _store => ref.read(secureStoreProvider);
  AdminApi get _api => ref.read(adminApiProvider);
  ApiClient get _client => ref.read(apiClientProvider);
  bool get _web => ref.read(webModeProvider);

  @override
  SessionState build() {
    final client = ref.read(apiClientProvider);
    client.refresher = _refresh;
    client.onSessionExpired = () => _expire('Session expirée. Reconnectez-vous.');
    Future.microtask(init);
    return const SessionState(SessionStatus.loading);
  }

  Future<void> init() async {
    final email = await _store.read(Keys.email);
    final refreshToken = await _store.read(Keys.refreshToken);
    if (refreshToken == null) {
      state = SessionState(SessionStatus.loggedOut, email: email);
      return;
    }
    // The browser keeps the refresh token across reloads and tabs, and cannot ask for biometrics:
    // a session idle for too long needs a full login instead.
    if (_web && (await idleFor() ?? AppConfig.lockAfter) >= AppConfig.lockAfter) {
      await logout();
      return;
    }
    // Remembered session: reopen directly (biometrics only after time in the background).
    switch (await _refresh()) {
      case RefreshOutcome.ok:
        try {
          await _loadMe();
        } on ApiException {
          state = SessionState(SessionStatus.locked, email: email, message: 'Pas de connexion. Réessayez.');
        }
      case RefreshOutcome.offline:
        state = SessionState(SessionStatus.locked, email: email, message: 'Pas de connexion. Réessayez.');
      case RefreshOutcome.expired:
        await _expire('Session expirée. Reconnectez-vous.');
    }
  }

  static String get _platform {
    if (kIsWeb) return 'web';
    return Platform.isIOS ? 'ios' : 'android';
  }

  static String get _deviceName {
    if (kIsWeb) return 'Navigateur web';
    return Platform.isIOS ? 'iPhone' : 'Téléphone Android';
  }

  /// auth only: the auth session of a login waiting for a new password (memory only).
  ({String access, String refresh, String email, int? deviceId, String? deviceSecret})? _pendingPassword;

  Future<void> login({required String email, required String password, required String totp}) async {
    final deviceIdRaw = await _store.read(Keys.deviceId);
    final deviceSecret = await _store.read(Keys.deviceSecret);
    final cleanEmail = email.trim().toLowerCase();
    final result = await _api.login(
      email: cleanEmail,
      password: password,
      totp: totp,
      deviceName: _deviceName,
      platform: _platform,
      deviceId: deviceSecret == null ? null : int.tryParse(deviceIdRaw ?? ''),
      deviceSecret: deviceSecret,
    );
    if (result.status == 'password_change') {
      _pendingPassword = (
        access: result.authAccessToken!,
        refresh: result.authRefreshToken!,
        email: cleanEmail,
        deviceId: deviceSecret == null ? null : int.tryParse(deviceIdRaw ?? ''),
        deviceSecret: deviceSecret,
      );
      state = SessionState(SessionStatus.passwordChange, email: cleanEmail);
      return;
    }
    await _finishLogin(result, cleanEmail);
  }

  /// auth only: the temporary password is replaced, then the login goes on with a clean auth session.
  Future<void> setNewPassword({required String current, required String next}) async {
    final p = _pendingPassword;
    if (p == null) return;
    final fresh = await _api.changeAuthPassword(authAccessToken: p.access, authRefreshToken: p.refresh, current: current, next: next);
    final result = await _api.completeAuthLogin(
      authAccessToken: fresh.access,
      authRefreshToken: fresh.refresh,
      deviceName: _deviceName,
      platform: _platform,
      deviceId: p.deviceId,
      deviceSecret: p.deviceSecret,
    );
    _pendingPassword = null;
    await _finishLogin(result, p.email);
  }

  void cancelPasswordChange() {
    final p = _pendingPassword;
    _pendingPassword = null;
    if (p != null) _api.authLogout(p.refresh);
    state = SessionState(SessionStatus.loggedOut, email: p?.email);
  }

  Future<void> _finishLogin(LoginResult result, String email) async {
    await _store.write(Keys.email, email);
    if (result.deviceSecret != null) {
      await _store.write(Keys.deviceId, '${result.deviceId}');
      await _store.write(Keys.deviceSecret, result.deviceSecret);
    }
    if (result.status == 'device_pending') {
      state = SessionState(SessionStatus.devicePending, deviceId: result.deviceId, email: email);
      return;
    }
    _client.accessToken = result.accessToken;
    await _store.write(Keys.refreshToken, result.refreshToken);
    await touch();
    if (result.authRefreshToken != null) await _store.write(Keys.authRefreshToken, result.authRefreshToken);
    await _loadMe();
  }

  /// Called on cold start and after the background timeout.
  Future<bool> unlock() async {
    if (!await ref.read(unlockerProvider).unlock()) return false;
    if (_client.accessToken == null) {
      final outcome = await _refresh();
      if (outcome == RefreshOutcome.expired) {
        await _expire('Session expirée. Reconnectez-vous.');
        return false;
      }
      if (outcome == RefreshOutcome.offline) {
        state = SessionState(SessionStatus.locked, me: state.me, email: state.email, message: 'Pas de connexion. Réessayez.');
        return false;
      }
    }
    try {
      await _loadMe();
      return true;
    } on ApiException catch (e) {
      if (e.status == null && state.me != null) {
        state = SessionState(SessionStatus.loggedIn, me: state.me); // offline: keep working with cached data
        return true;
      }
      await _expire('Session expirée. Reconnectez-vous.');
      return false;
    }
  }

  Future<void> lock() async {
    if (state.status == SessionStatus.loggedIn) {
      if (_web) {
        await logout();
        return;
      }
      state = SessionState(SessionStatus.locked, me: state.me, email: state.email);
    }
  }

  Future<void> logout() async {
    final refreshToken = await _store.read(Keys.refreshToken);
    final deviceId = int.tryParse(await _store.read(Keys.deviceId) ?? '');
    final secret = await _store.read(Keys.deviceSecret);
    final authRefresh = await _store.read(Keys.authRefreshToken); // read before _expire clears it
    // Close the session on screen first: revoking it on the server can take a while, or fail offline.
    await _expire(null);
    if (refreshToken != null && deviceId != null && secret != null) {
      try {
        await _api.logout(refreshToken: refreshToken, deviceId: deviceId, deviceSecret: secret);
      } on ApiException {
        // Already signed out locally; the server session expires on its own.
      }
    }
    if (authRefresh != null) await _api.authLogout(authRefresh); // end the auth session too (never throws)
  }

  /// Records that the admin is here. Browser tabs share the store, so this is how one tab knows
  /// another was in use and the session is not idle.
  Future<void> touch() async {
    if (_web && state.status != SessionStatus.devicePending) {
      await _store.write(Keys.lastActive, '${DateTime.now().millisecondsSinceEpoch}');
    }
  }

  /// Time since the last [touch], or null if there was none.
  Future<Duration?> idleFor() async {
    final at = int.tryParse(await _store.read(Keys.lastActive) ?? '');
    if (at == null) return null;
    return DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(at));
  }

  Future<void> _loadMe() async {
    final me = await _api.me();
    state = SessionState(SessionStatus.loggedIn, me: me, email: me.email);
  }

  // One refresh at a time across browser tabs: they share one rotating token.
  Future<RefreshOutcome> _refresh() => runExclusive('flariane-refresh', _refreshNow);

  Future<RefreshOutcome> _refreshNow() async {
    final refreshToken = await _store.read(Keys.refreshToken);
    final deviceId = int.tryParse(await _store.read(Keys.deviceId) ?? '');
    final secret = await _store.read(Keys.deviceSecret);
    if (refreshToken == null || deviceId == null || secret == null) return RefreshOutcome.expired;
    try {
      final tokens = await _api.refresh(refreshToken: refreshToken, deviceId: deviceId, deviceSecret: secret);
      _client.accessToken = tokens.accessToken;
      await _store.write(Keys.refreshToken, tokens.refreshToken);
      await touch();
      return RefreshOutcome.ok;
    } on ApiException catch (e) {
      if (e.status == null) return RefreshOutcome.offline;
      if (e.code == 'device_invalid') {
        // Revoked or unknown device: forget it so the next login registers a new one.
        await _store.write(Keys.deviceId, null);
        await _store.write(Keys.deviceSecret, null);
      }
      return RefreshOutcome.expired;
    }
  }

  Future<void> _expire(String? message) async {
    _client.accessToken = null;
    await _store.clearSession();
    state = SessionState(SessionStatus.loggedOut, message: message, email: await _store.read(Keys.email));
  }
}
