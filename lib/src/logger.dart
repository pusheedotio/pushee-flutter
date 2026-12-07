import 'dart:developer' as developer;

import 'models.dart';

/// Logger that never lets a registered sensitive value (device secret, push
/// token, app key, identity hash) through, even if a message contains it by
/// mistake.
class PusheeLogger {
  PusheeLogger({this.level = PusheeLogLevel.warning, PusheeLogHandler? handler})
      : _handler = handler ?? _defaultHandler;

  final PusheeLogLevel level;
  final PusheeLogHandler _handler;
  final Set<String> _sensitive = {};

  /// Registers [value] for redaction.
  void sensitive(String? value) {
    if (value != null && value.length >= 6) _sensitive.add(value);
  }

  void debug(String message) => _log(PusheeLogLevel.debug, message);
  void info(String message) => _log(PusheeLogLevel.info, message);
  void warning(String message) => _log(PusheeLogLevel.warning, message);
  void error(String message) => _log(PusheeLogLevel.error, message);

  void _log(PusheeLogLevel messageLevel, String message) {
    if (level == PusheeLogLevel.none ||
        messageLevel.index < level.index) {
      return;
    }
    var safe = message;
    for (final value in _sensitive) {
      safe = safe.replaceAll(value, '[redacted]');
    }
    _handler(messageLevel, safe);
  }

  static void _defaultHandler(PusheeLogLevel level, String message) {
    developer.log(
      message,
      name: 'pushee',
      level: switch (level) {
        PusheeLogLevel.debug => 500,
        PusheeLogLevel.info => 800,
        PusheeLogLevel.warning => 900,
        PusheeLogLevel.error => 1000,
        PusheeLogLevel.none => 0,
      },
    );
  }
}
