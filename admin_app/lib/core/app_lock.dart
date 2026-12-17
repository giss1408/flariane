import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'config.dart';
import 'session.dart';

/// Locks the session when the app comes back after [AppConfig.lockAfter] in the background.
///
/// In the browser there is no device lock to fall back on, so the session ends instead, and
/// "in the background" is judged from an activity time shared by every tab (see
/// [SessionController.touch]): an idle tab must not end a session the admin is using in another.
class AppLockObserver extends WidgetsBindingObserver {
  AppLockObserver(this.ref, {DateTime Function()? clock}) : _clock = clock ?? DateTime.now {
    if (ref.read(webModeProvider)) {
      _keepAlive = Timer.periodic(keepAliveEvery, (_) => _touchIfVisible());
    }
  }

  /// How often a visible tab records that the admin is still here. Well under [AppConfig.lockAfter].
  static const keepAliveEvery = Duration(seconds: 30);

  final WidgetRef ref;
  final DateTime Function() _clock;
  DateTime? _backgroundedAt;
  Timer? _keepAlive;

  void dispose() => _keepAlive?.cancel();

  void _touchIfVisible() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) {
      unawaited(ref.read(sessionProvider.notifier).touch());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final web = ref.read(webModeProvider);
    final session = ref.read(sessionProvider.notifier);
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      if (web) {
        unawaited(session.touch()); // the last moment the admin was here
      } else {
        _backgroundedAt ??= _clock();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (web) {
        unawaited(_resumeOnWeb(session));
        return;
      }
      final since = _backgroundedAt;
      _backgroundedAt = null;
      if (since != null && _clock().difference(since) >= AppConfig.lockAfter) {
        unawaited(session.lock());
      }
    }
  }

  Future<void> _resumeOnWeb(SessionController session) async {
    final idle = await session.idleFor();
    if (idle != null && idle >= AppConfig.lockAfter) {
      await session.lock();
    } else {
      await session.touch();
    }
  }
}
