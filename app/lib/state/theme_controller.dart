import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// User-selectable appearance preference for Peel Studio.
enum AppThemePreference {
  system,
  light,
  dark,
}

/// Persistence contract for storing the non-sensitive appearance preference.
abstract class ThemePreferenceStore {
  Future<String?> readPreference();
  Future<void> writePreference(String value);
}

/// SharedPreferences-backed store for appearance preference.
///
/// Stores ONLY the single non-sensitive string `'system' | 'light' | 'dark'`
/// under [defaultStorageKey]. Never stores auth tokens or user data.
class SharedPreferencesThemeStore implements ThemePreferenceStore {
  SharedPreferencesThemeStore({this.storageKey = defaultStorageKey});

  static const String defaultStorageKey = 'peel_studio_theme_mode_v1';

  final String storageKey;

  @override
  Future<String?> readPreference() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      return prefs.getString(storageKey);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> writePreference(String value) async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString(storageKey, value);
    } on MissingPluginException {
      // No-op when running in VM unit tests without platform channels.
    } on PlatformException {
      // No-op on platform storage errors; in-memory theme state still works.
    }
  }
}

/// Deterministic in-memory store for widget/unit tests.
class InMemoryThemeStore implements ThemePreferenceStore {
  InMemoryThemeStore({
    String? initialValue,
    this.onRead,
  }) : value = initialValue;

  String? value;
  int writeCount = 0;

  /// Optional async read hook (e.g. Completer-backed) for testing late read
  /// non-clobbering against interactive user toggles.
  Future<String?> Function()? onRead;

  @override
  Future<String?> readPreference() async {
    final Future<String?> Function()? hook = onRead;
    if (hook != null) {
      return hook();
    }
    return value;
  }

  @override
  Future<void> writePreference(String value) async {
    this.value = value;
    writeCount++;
  }
}

/// Manages Peel Studio's global appearance preference (`System` / `Light` / `Dark`).
///
/// - Defaults to [AppThemePreference.system] ([ThemeMode.system]).
/// - Uses a monotonic write epoch so a late async [load] never clobbers an
///   interactive [setPreference] toggle.
/// - Serializes persistence writes so rapid toggles never lose the final choice.
/// - Persists independently of authentication and is never reset on sign-out.
class ThemeController extends ChangeNotifier {
  ThemeController({
    ThemePreferenceStore? store,
    AppThemePreference initialPreference = AppThemePreference.system,
  })  : _store = store ?? SharedPreferencesThemeStore(),
        _preference = initialPreference;

  final ThemePreferenceStore _store;
  AppThemePreference _preference;
  bool _isLoaded = false;
  bool _disposed = false;
  int _writeEpoch = 0;
  Future<void>? _loadFuture;
  Future<void> _pendingWrite = Future<void>.value();

  AppThemePreference get preference => _preference;

  ThemeMode get themeMode {
    switch (_preference) {
      case AppThemePreference.system:
        return ThemeMode.system;
      case AppThemePreference.light:
        return ThemeMode.light;
      case AppThemePreference.dark:
        return ThemeMode.dark;
    }
  }

  bool get isLoaded => _isLoaded;

  static AppThemePreference parse(String? raw) {
    switch (raw?.trim().toLowerCase()) {
      case 'light':
        return AppThemePreference.light;
      case 'dark':
        return AppThemePreference.dark;
      case 'system':
      default:
        return AppThemePreference.system;
    }
  }

  static String serialize(AppThemePreference pref) {
    switch (pref) {
      case AppThemePreference.system:
        return 'system';
      case AppThemePreference.light:
        return 'light';
      case AppThemePreference.dark:
        return 'dark';
    }
  }

  /// Loads persisted preference once; monotonic write epoch guarantees a late
  /// async read NEVER clobbers a user's interactive toggle.
  Future<void> load() {
    if (_isLoaded) {
      return Future<void>.value();
    }
    final Future<void>? existing = _loadFuture;
    if (existing != null) {
      return existing;
    }
    final Future<void> future = _performLoad();
    _loadFuture = future;
    return future;
  }

  Future<void> _performLoad() async {
    final int epochBeforeRead = _writeEpoch;
    String? raw;
    try {
      raw = await _store.readPreference();
    } catch (_) {
      raw = null;
    }
    _isLoaded = true;
    if (_writeEpoch != epochBeforeRead) {
      return;
    }
    if (raw != null) {
      final AppThemePreference parsed = parse(raw);
      if (parsed != _preference) {
        _preference = parsed;
        if (!_disposed) {
          notifyListeners();
        }
      }
    }
  }

  /// Updates preference immediately, notifies listeners synchronously, and
  /// persists safely in order (rapid toggles never lose the final choice).
  Future<void> setPreference(AppThemePreference next) {
    _writeEpoch++;
    if (_preference != next) {
      _preference = next;
      if (!_disposed) {
        notifyListeners();
      }
    }
    final String serialized = serialize(next);
    _pendingWrite = _pendingWrite.catchError((_) {}).then((_) async {
      try {
        await _store.writePreference(serialized);
      } catch (_) {
        // Ignore storage write failures so UI theme switching never breaks.
      }
    });
    return _pendingWrite;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
