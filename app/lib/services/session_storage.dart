import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Exception thrown when secure session storage is unavailable or fails.
/// Never includes secret values or tokens in its message or [toString].
class SessionStorageException implements Exception {
  const SessionStorageException(this.message, {this.isTransient = true});

  final String message;
  final bool isTransient;

  @override
  String toString() => 'SessionStorageException(isTransient: $isTransient)';
}

/// Minimal key-value storage abstraction for persisted studio sessions.
abstract class SessionKeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Platform-backed secure key-value store using `flutter_secure_storage`.
///
/// Security invariants:
/// - iOS Keychain uses `KeychainAccessibility.unlocked_this_device` with
///   `synchronizable: false` and no custom `groupId` (app-only, device-local,
///   survives app updates with the same bundle ID & signing team).
/// - Web uses `const WebOptions()` (`flutter_secure_storage_web` Web Crypto
///   protection; no plaintext `localStorage` and no hand-rolled crypto).
/// - Degrades gracefully on `MissingPluginException` in unit tests without
///   platform channels.
/// - Converts `PlatformException` into a transient [SessionStorageException]
///   without leaking any token or secret.
class SecureSessionKeyValueStore implements SessionKeyValueStore {
  SecureSessionKeyValueStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              iOptions: _iosOptions,
              webOptions: _webOptions,
            );

  static const IOSOptions _iosOptions = IOSOptions(
    accessibility: KeychainAccessibility.unlocked_this_device,
    synchronizable: false,
  );

  static const WebOptions _webOptions = WebOptions();

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) async {
    try {
      return await _storage.read(key: key);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      throw const SessionStorageException(
        'Secure storage temporarily unavailable',
        isTransient: true,
      );
    }
  }

  @override
  Future<void> write(String key, String value) async {
    try {
      await _storage.write(key: key, value: value);
    } on MissingPluginException {
      return;
    } on PlatformException {
      throw const SessionStorageException(
        'Secure storage temporarily unavailable',
        isTransient: true,
      );
    }
  }

  @override
  Future<void> delete(String key) async {
    try {
      await _storage.delete(key: key);
    } on MissingPluginException {
      return;
    } on PlatformException {
      throw const SessionStorageException(
        'Secure storage temporarily unavailable',
        isTransient: true,
      );
    }
  }
}

/// Deterministic in-memory [SessionKeyValueStore] for unit and widget tests.
class InMemorySessionKeyValueStore implements SessionKeyValueStore {
  InMemorySessionKeyValueStore({this.simulateTransientError = false});

  bool simulateTransientError;
  final Map<String, String> _entries = <String, String>{};

  Map<String, String> get debugSnapshot =>
      Map<String, String>.unmodifiable(_entries);

  @override
  Future<String?> read(String key) async {
    if (simulateTransientError) {
      throw const SessionStorageException(
        'Secure storage temporarily unavailable',
        isTransient: true,
      );
    }
    return _entries[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (simulateTransientError) {
      throw const SessionStorageException(
        'Secure storage temporarily unavailable',
        isTransient: true,
      );
    }
    _entries[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (simulateTransientError) {
      throw const SessionStorageException(
        'Secure storage temporarily unavailable',
        isTransient: true,
      );
    }
    _entries.remove(key);
  }
}
