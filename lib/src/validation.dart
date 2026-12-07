import 'dart:convert';
import 'dart:math';

/// Limits from docs/sdk-contract.md (Limits table).
abstract final class PusheeLimits {
  static const maxTagsPerDevice = 100;
  static const tagKeyMaxLength = 64;
  static const tagValueMaxLength = 256;
  static const externalIdMaxLength = 255;
  static const eventActionMaxLength = 64;
  static const notificationIdMaxLength = 64;

  /// Custom events (`POST /sdk/devices/{id}/events`).
  static const customEventsPerRequest = 50;
  static const customEventNameMaxLength = 64;
  static const customEventMaxProperties = 20;
  static const customEventPropertyValueMaxLength = 256;
  static const customEventMaxAbsValue = 1000000000;
  static const liveActivityIdMaxLength = 128;
  static const liveActivityTypeMaxLength = 128;
  static const liveActivityTokenMinLength = 16;
  static const liveActivityTokenMaxLength = 400;
}

final _secretPattern = RegExp(r'^[A-Za-z0-9_-]{32,128}$');
final _tagKeyPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
final _eventNamePattern = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
final _hashPattern = RegExp(r'^[0-9a-fA-F]{64}$');
final _versionPattern = RegExp(r'^[0-9A-Za-z.+_-]{1,32}$');
final _deviceModelPattern = RegExp(r'^[0-9A-Za-z .,+_()-]{1,64}$');
final _controlChars = RegExp(r'[\x00-\x1F\x7F]');
final _liveActivityIdPattern = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
final _liveActivityTypePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_.]{0,127}$');
final _liveActivityTokenPattern = RegExp(r'^[0-9a-f]{16,400}$');

/// 32 random bytes from a CSPRNG, base64url without padding: 43 characters
/// from `[A-Za-z0-9_-]`. Regenerated in the (astronomically unlikely) case it
/// has fewer than 8 distinct characters.
String generateDeviceSecret([Random? random]) {
  final rng = random ?? Random.secure();
  while (true) {
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    final secret = base64Url.encode(bytes).replaceAll('=', '');
    if (isValidDeviceSecret(secret)) return secret;
  }
}

bool isValidDeviceSecret(String? secret) =>
    secret != null &&
    _secretPattern.hasMatch(secret) &&
    secret.split('').toSet().length >= 8;

/// A random (version 4) UUID, lowercase.
String generateDeviceId([Random? random]) {
  final rng = random ?? Random.secure();
  final b = List<int>.generate(16, (_) => rng.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String hex(int from, int to) => b
      .sublist(from, to)
      .map((x) => x.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

bool isValidDeviceId(String? id) =>
    id != null && RegExp(r'^[A-Za-z0-9-]{8,64}$').hasMatch(id);

/// Validates a tag update and returns it in wire form. Values: a string of at
/// most 256 characters, a number, a boolean, or null (removes the tag).
Map<String, Object?> validateTags(Map<String, Object?> tags) {
  if (tags.isEmpty) {
    throw ArgumentError.value(tags, 'tags', 'must not be empty');
  }
  if (tags.length > PusheeLimits.maxTagsPerDevice) {
    throw ArgumentError.value(
      tags.length,
      'tags',
      'at most ${PusheeLimits.maxTagsPerDevice} keys per update',
    );
  }
  final result = <String, Object?>{};
  tags.forEach((key, value) {
    if (!_tagKeyPattern.hasMatch(key)) {
      throw ArgumentError.value(
        key,
        'tags',
        'key must be 1 to 64 characters from [A-Za-z0-9_.:-]',
      );
    }
    if (key.toLowerCase().startsWith('pushee_')) {
      throw ArgumentError.value(
        key,
        'tags',
        'keys starting with pushee_ are reserved',
      );
    }
    if (value == null || value is bool || value is num) {
      if (value is double && !value.isFinite) {
        throw ArgumentError.value(value, 'tags', 'number must be finite');
      }
      result[key] = value;
    } else if (value is String) {
      if (value.length > PusheeLimits.tagValueMaxLength) {
        throw ArgumentError.value(
          key,
          'tags',
          'value must be at most ${PusheeLimits.tagValueMaxLength} characters',
        );
      }
      if (value.contains('\u0000')) {
        throw ArgumentError.value(key, 'tags', 'value must not contain NUL');
      }
      result[key] = value;
    } else {
      throw ArgumentError.value(
        key,
        'tags',
        'value must be a String, num, bool or null (no lists or maps)',
      );
    }
  });
  return result;
}

String validateExternalId(String externalId) {
  final trimmed = externalId.trim();
  if (trimmed.isEmpty) {
    throw ArgumentError.value(
      externalId,
      'externalId',
      'must not be empty (use logout() to clear it)',
    );
  }
  if (trimmed.length > PusheeLimits.externalIdMaxLength) {
    throw ArgumentError.value(
      externalId,
      'externalId',
      'must be at most ${PusheeLimits.externalIdMaxLength} characters',
    );
  }
  if (_controlChars.hasMatch(trimmed)) {
    throw ArgumentError.value(
      externalId,
      'externalId',
      'must not contain control characters',
    );
  }
  return trimmed;
}

String? validateIdentityHash(String? hash) {
  if (hash == null || hash.isEmpty) return null;
  if (!_hashPattern.hasMatch(hash)) {
    throw ArgumentError(
      'identityHash must be 64 hexadecimal characters (HMAC-SHA256)',
    );
  }
  return hash.toLowerCase();
}

/// Validates a custom event and returns it in wire form (`name`, and
/// `properties` / `value` when given). Throws [ArgumentError] for anything
/// the server would refuse with a 422.
Map<String, Object?> validateCustomEvent(
  String name, {
  Map<String, Object?>? properties,
  num? value,
}) {
  if (!_eventNamePattern.hasMatch(name)) {
    throw ArgumentError.value(
      name,
      'name',
      'must be 1 to 64 characters from [A-Za-z0-9_.:-]',
    );
  }
  if (name.toLowerCase().startsWith('pushee_')) {
    throw ArgumentError.value(
      name,
      'name',
      'names starting with pushee_ are reserved',
    );
  }
  final result = <String, Object?>{'name': name};
  if (properties != null && properties.isNotEmpty) {
    if (properties.length > PusheeLimits.customEventMaxProperties) {
      throw ArgumentError.value(
        properties.length,
        'properties',
        'at most ${PusheeLimits.customEventMaxProperties} keys',
      );
    }
    final props = <String, Object?>{};
    properties.forEach((key, v) {
      if (!_tagKeyPattern.hasMatch(key)) {
        throw ArgumentError.value(
          key,
          'properties',
          'key must be 1 to 64 characters from [A-Za-z0-9_.:-]',
        );
      }
      if (v == null || v is bool) {
        props[key] = v;
      } else if (v is num) {
        if (!v.isFinite) {
          throw ArgumentError.value(key, 'properties', 'number must be finite');
        }
        props[key] = v;
      } else if (v is String) {
        if (v.length > PusheeLimits.customEventPropertyValueMaxLength) {
          throw ArgumentError.value(
            key,
            'properties',
            'value must be at most ${PusheeLimits.customEventPropertyValueMaxLength} characters',
          );
        }
        props[key] = v;
      } else {
        throw ArgumentError.value(
          key,
          'properties',
          'value must be a String, num, bool or null (no lists or maps)',
        );
      }
    });
    result['properties'] = props;
  }
  if (value != null) {
    if (!value.isFinite || value.abs() > PusheeLimits.customEventMaxAbsValue) {
      throw ArgumentError.value(
        value,
        'value',
        'must be a finite number between -1e9 and 1e9',
      );
    }
    result['value'] = value;
  }
  return result;
}

/// A Live Activity id: `^[A-Za-z0-9._:-]{1,128}$`.
String validateLiveActivityId(String activityId) {
  if (!_liveActivityIdPattern.hasMatch(activityId)) {
    throw ArgumentError.value(
      activityId,
      'activityId',
      'must be 1 to 128 characters from [A-Za-z0-9._:-]',
    );
  }
  return activityId;
}

/// A Live Activity type, the Swift name of the `ActivityAttributes` struct:
/// `^[A-Za-z_][A-Za-z0-9_.]{0,127}$`.
String validateLiveActivityType(String activityType) {
  if (!_liveActivityTypePattern.hasMatch(activityType)) {
    throw ArgumentError.value(
      activityType,
      'activityType',
      r'must match ^[A-Za-z_][A-Za-z0-9_.]{0,127}$',
    );
  }
  return activityType;
}

/// A Live Activity update or push-to-start token: trimmed, lowercased, 16 to
/// 400 hexadecimal characters. The token itself is never put in the error.
String normalizeLiveActivityToken(String token) {
  final normalized = token.trim().toLowerCase();
  if (!_liveActivityTokenPattern.hasMatch(normalized)) {
    throw ArgumentError('token must be 16 to 400 hexadecimal characters');
  }
  return normalized;
}

/// `app_version` / `os_version` as the server accepts them, or null (the
/// field is then not sent: an invalid value would fail registration with 422).
String? sanitizeVersion(String? value) {
  final v = value?.trim();
  return v != null && _versionPattern.hasMatch(v) ? v : null;
}

/// `device_model` as the server accepts it, or null (not sent).
String? sanitizeDeviceModel(String? value) {
  final v = value?.trim();
  return v != null && _deviceModelPattern.hasMatch(v) ? v : null;
}
