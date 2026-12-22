import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How the vault code is typed: digits on a keypad, or a free password.
enum VaultSecretKind { pin, password }

/// Rules for a new vault code; null when [secret] is acceptable.
String? validateVaultSecret(String secret, VaultSecretKind kind) {
  switch (kind) {
    case VaultSecretKind.pin:
      if (!RegExp(r'^\d+$').hasMatch(secret)) {
        return 'Le code ne doit contenir que des chiffres.';
      }
      if (secret.length < 4) return 'Au moins 4 chiffres.';
      if (secret.length > 16) return '16 chiffres au plus.';
      if (RegExp(r'^(\d)\1+$').hasMatch(secret)) {
        return 'Évitez un seul chiffre répété.';
      }
      if ('01234567890'.contains(secret) || '09876543210'.contains(secret)) {
        return 'Évitez une suite de chiffres.';
      }
    case VaultSecretKind.password:
      if (secret.length < 6) return 'Au moins 6 caractères.';
  }
  return null;
}

class VaultStatus {
  const VaultStatus({
    required this.exists,
    required this.unlocked,
    required this.kind,
    required this.biometric,
    required this.exportDir,
    required this.deviceSecure,
    required this.biometricState,
  });

  factory VaultStatus.fromMap(Map<Object?, Object?> m) => VaultStatus(
    exists: m['exists'] == true,
    unlocked: m['unlocked'] == true,
    kind: m['kind'] == 'password'
        ? VaultSecretKind.password
        : VaultSecretKind.pin,
    biometric: m['biometric'] == true,
    exportDir: (m['exportDir'] as String?)?.ifEmptyNull,
    deviceSecure: m['deviceSecure'] == true,
    biometricState: switch (m['biometricState']) {
      'available' => BiometricState.available,
      'notEnrolled' => BiometricState.notEnrolled,
      _ => BiometricState.none,
    },
  );

  final bool exists, unlocked, biometric, deviceSecure;
  final VaultSecretKind kind;

  /// Folder of the zip written by a reset.
  final String? exportDir;
  final BiometricState biometricState;

  /// The fingerprint / face button is offered.
  bool get canUseBiometric =>
      biometric && biometricState == BiometricState.available;
}

enum BiometricState { available, notEnrolled, none }

extension on String {
  String? get ifEmptyNull => isEmpty ? null : this;
}

/// A file kept in the vault.
class VaultItem {
  const VaultItem({
    required this.id,
    required this.name,
    required this.size,
    required this.mime,
    required this.origin,
    required this.added,
    required this.hasThumb,
  });

  factory VaultItem.fromMap(Map<Object?, Object?> m) => VaultItem(
    id: m['id']! as String,
    name: m['name']! as String,
    size: (m['size']! as num).toInt(),
    mime: m['mime'] as String?,
    origin: (m['origin'] as String?) ?? '',
    added: DateTime.fromMillisecondsSinceEpoch((m['added']! as num).toInt()),
    hasThumb: m['thumb'] == true,
  );

  final String id, name, origin;
  final String? mime;
  final int size;
  final DateTime added;
  final bool hasThumb;

  bool get image => mime?.startsWith('image/') ?? false;
  bool get video => mime?.startsWith('video/') ?? false;
}

/// A refusal the user should read (wrong state, no space, no lock…).
class VaultError implements Exception {
  VaultError(this.code, this.message);
  final String code, message;
  @override
  String toString() => message;
}

/// The vault itself lives on the Android side (VaultBridge.kt): the key
/// never reaches Dart. This is a thin, typed front for it.
class VaultService {
  VaultService._() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'progress') {
        final m = call.arguments as Map;
        progress.value = (
          (m['done'] as num).toInt(),
          (m['total'] as num).toInt(),
        );
      }
    });
  }
  static final instance = VaultService._();
  static const _channel = MethodChannel('nexa_file/vault');

  /// Files done / total, during a reset.
  final progress = ValueNotifier<(int, int)?>(null);

  /// Bumped when the vault is opened, locked or changed.
  final changes = ValueNotifier<int>(0);

  Future<T?> _call<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (e) {
      throw VaultError(e.code, e.message ?? 'Erreur du coffre');
    }
  }

  void _changed() => changes.value++;

  Future<VaultStatus> status() async =>
      VaultStatus.fromMap((await _call<Map>('status'))!);

  Future<void> create({
    required String secret,
    required VaultSecretKind kind,
    required bool biometric,
    required String exportDir,
  }) async {
    await _call('create', {
      'secret': secret,
      'kind': kind.name,
      'biometric': biometric,
      'exportDir': exportDir,
    });
    await VaultAttempts.clear();
    _changed();
  }

  /// False for a wrong code.
  Future<bool> unlock(String secret) async {
    final ok = await _call<bool>('unlock', {'secret': secret}) ?? false;
    if (ok) _changed();
    return ok;
  }

  /// System prompt: fingerprint or face ("unlock"), or the phone's lock
  /// screen ("reset"). False when cancelled.
  Future<bool> authenticate({required bool reset}) async {
    final ok =
        await _call<bool>('authenticate', {
          'purpose': reset ? 'reset' : 'unlock',
        }) ??
        false;
    if (ok && !reset) _changed();
    return ok;
  }

  Future<void> lock() async {
    await _call('lock');
    _changed();
  }

  Future<List<VaultItem>> list() async => [
    for (final m in (await _call<List>('list')) ?? const [])
      VaultItem.fromMap(m as Map),
  ];

  Future<Uint8List?> thumb(String id) => _call<Uint8List>('thumb', {'id': id});

  /// Encrypts the file at [path] into the vault and deletes the original.
  /// Returns the item and whether the original could not be removed.
  Future<(VaultItem, bool)> add(String path, {bool delete = true}) async {
    final m = (await _call<Map>('add', {'path': path, 'delete': delete}))!;
    _changed();
    return (VaultItem.fromMap(m), m['kept'] == true);
  }

  /// Decrypted copy for reading, private to the app; removed on lock.
  Future<String> open(String id) async =>
      (await _call<String>('open', {'id': id}))!;

  /// Writes the original file into [dir]; returns its path.
  Future<String> export(String id, String dir) async =>
      (await _call<String>('export', {'id': id, 'dir': dir}))!;

  Future<void> remove(String id) async {
    await _call('remove', {'id': id});
    _changed();
  }

  Future<void> rename(String id, String name) async {
    await _call('rename', {'id': id, 'name': name});
    _changed();
  }

  /// False when [old] is wrong.
  Future<bool> changeSecret(
    String old,
    String secret,
    VaultSecretKind kind,
  ) async =>
      await _call<bool>('changeSecret', {
        'old': old,
        'secret': secret,
        'kind': kind.name,
      }) ??
      false;

  Future<void> setBiometric(bool enabled) => _call('setBiometric', enabled);

  Future<void> setExportDir(String dir) => _call('setExportDir', dir);

  /// After [authenticate] with reset: every file into a plain zip in
  /// [dir], then the vault is deleted. Returns the zip's path.
  Future<String> reset(String dir) async {
    progress.value = null;
    try {
      final path = (await _call<String>('reset', {'dir': dir}))!;
      await VaultAttempts.clear();
      _changed();
      return path;
    } finally {
      progress.value = null;
    }
  }

  /// Hides the window from screenshots and the recent apps screen.
  /// Test builds can keep screenshots with
  /// --dart-define=NEXA_ALLOW_SCREENSHOTS=true (never in releases).
  Future<void> secure(bool on) async {
    if (on && kDebugMode && _allowScreenshots) return;
    await _call('secure', on).catchError((Object _) => null);
  }

  static const _allowScreenshots = bool.fromEnvironment(
    'NEXA_ALLOW_SCREENSHOTS',
  );

  Future<void> openLockSettings() => _call('lockSettings');
}

/// Wrong codes in a row, and the wait they impose: 30 s after 5, then
/// doubling (1 min, 2 min…), up to an hour.
abstract final class VaultAttempts {
  static const _failures = 'vault.failures', _until = 'vault.lockedUntil';
  static const free = 5;

  static Duration penalty(int failures) {
    if (failures < free) return Duration.zero;
    final seconds = 30 * (1 << (failures - free).clamp(0, 7));
    return Duration(seconds: seconds.clamp(30, 3600));
  }

  static Future<DateTime?> lockedUntil() async {
    final ms = (await SharedPreferences.getInstance()).getInt(_until);
    if (ms == null) return null;
    final until = DateTime.fromMillisecondsSinceEpoch(ms);
    return until.isAfter(DateTime.now()) ? until : null;
  }

  static Future<int> failures() async =>
      (await SharedPreferences.getInstance()).getInt(_failures) ?? 0;

  /// Counts a wrong code; returns the wait now imposed (zero if none).
  static Future<Duration> fail() async {
    final prefs = await SharedPreferences.getInstance();
    final n = (prefs.getInt(_failures) ?? 0) + 1;
    await prefs.setInt(_failures, n);
    final wait = penalty(n);
    if (wait > Duration.zero) {
      await prefs.setInt(
        _until,
        DateTime.now().add(wait).millisecondsSinceEpoch,
      );
    }
    return wait;
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_failures);
    await prefs.remove(_until);
  }
}
