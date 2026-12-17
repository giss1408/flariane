import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// Runs [action] while holding a browser-wide lock, so two tabs never rotate the same refresh
/// token at once (the server treats a reused token as theft and revokes the whole session).
Future<T> runExclusive<T>(String name, Future<T> Function() action) async {
  final result = Completer<T>();
  final held = web.window.navigator.locks.request(
    name,
    (JSAny? _) {
      action().then(result.complete, onError: result.completeError);
      return result.future.then((_) => null, onError: (_) => null).toJS;
    }.toJS,
  );
  try {
    return await result.future;
  } finally {
    await held.toDart.catchError((_) => null);
  }
}
