/// Runs [action] alone across browser tabs. Mobile has one process: nothing to serialize.
Future<T> runExclusive<T>(String name, Future<T> Function() action) => action();
