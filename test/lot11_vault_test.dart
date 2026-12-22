import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nexa_file/core/storage/storage_entry.dart';
import 'package:nexa_file/core/vault/vault_service.dart';
import 'package:nexa_file/features/files/files_controller.dart';
import 'package:nexa_file/features/vault/vault_actions.dart';
import 'package:nexa_file/features/vault/vault_screen.dart';
import 'package:nexa_file/shared/formatters.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('nexa_vault_');
  });
  tearDown(() => root.deleteSync(recursive: true));

  group('vault code rules', () {
    test('PIN codes', () {
      const pin = VaultSecretKind.pin;
      expect(validateVaultSecret('482', pin), isNotNull, reason: 'too short');
      expect(validateVaultSecret('12a4', pin), isNotNull);
      expect(validateVaultSecret('0000', pin), isNotNull, reason: 'repeated');
      expect(validateVaultSecret('123456', pin), isNotNull, reason: 'run');
      expect(validateVaultSecret('987654', pin), isNotNull, reason: 'run');
      expect(validateVaultSecret('2580', pin), isNull);
      expect(validateVaultSecret('904173', pin), isNull);
    });

    test('passwords', () {
      const pw = VaultSecretKind.password;
      expect(validateVaultSecret('abc', pw), isNotNull);
      expect(validateVaultSecret('rivière bleue', pw), isNull);
    });
  });

  group('wrong codes', () {
    test('five free tries, then a doubling wait capped at an hour', () {
      expect(VaultAttempts.penalty(4), Duration.zero);
      expect(VaultAttempts.penalty(5), const Duration(seconds: 30));
      expect(VaultAttempts.penalty(6), const Duration(minutes: 1));
      expect(VaultAttempts.penalty(7), const Duration(minutes: 2));
      expect(VaultAttempts.penalty(40), const Duration(hours: 1));
    });

    test('failures are counted and cleared', () async {
      for (var i = 0; i < 4; i++) {
        expect(await VaultAttempts.fail(), Duration.zero);
      }
      expect(await VaultAttempts.lockedUntil(), isNull);
      expect(await VaultAttempts.fail(), const Duration(seconds: 30));
      expect(await VaultAttempts.lockedUntil(), isNotNull);
      await VaultAttempts.clear();
      expect(await VaultAttempts.failures(), 0);
      expect(await VaultAttempts.lockedUntil(), isNull);
    });
  });

  test('status and items come from the Android side', () {
    final status = VaultStatus.fromMap({
      'exists': true,
      'unlocked': false,
      'kind': 'password',
      'biometric': true,
      'exportDir': '/storage/emulated/0/Documents',
      'deviceSecure': true,
      'biometricState': 'available',
    });
    expect(status.kind, VaultSecretKind.password);
    expect(status.canUseBiometric, isTrue);
    final none = VaultStatus.fromMap({'exportDir': '', 'biometric': true});
    expect(none.exists, isFalse);
    expect(none.exportDir, isNull);
    expect(none.canUseBiometric, isFalse, reason: 'no sensor');

    final item = VaultItem.fromMap({
      'id': 'ab12',
      'name': 'plage.mp4',
      'size': 1234,
      'mime': 'video/mp4',
      'origin': '/storage/emulated/0/DCIM',
      'added': 0,
      'thumb': true,
    });
    expect(item.video, isTrue);
    expect(item.image, isFalse);
    expect(item.hasThumb, isTrue);
  });

  test('errors of the Android side read as messages', () async {
    const channel = MethodChannel('nexa_file/vault');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'unlock') {
        return call.arguments['secret'] == '2580';
      }
      throw PlatformException(code: 'SPACE', message: 'Espace insuffisant');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final vault = VaultService.instance;
    final before = vault.changes.value;
    expect(await vault.unlock('1111'), isFalse);
    expect(vault.changes.value, before);
    expect(await vault.unlock('2580'), isTrue);
    expect(vault.changes.value, before + 1);
    expect(
      () => vault.add('/x.jpg'),
      throwsA(
        isA<VaultError>()
            .having((e) => e.code, 'code', 'SPACE')
            .having((e) => e.message, 'message', 'Espace insuffisant'),
      ),
    );
  });

  group('putting folders in the vault', () {
    StorageEntry dirEntry(String path) => StorageEntry(
      uri: Uri.file(path),
      displayName: path.split('/').last,
      kind: StorageEntryKind.directory,
    );

    test('a folder gives all its files, at any depth', () async {
      File('${root.path}/Secret/a.jpg')
        ..createSync(recursive: true)
        ..writeAsStringSync('aa');
      File('${root.path}/Secret/Sous/b.pdf')
        ..createSync(recursive: true)
        ..writeAsStringSync('bbb');
      Directory('${root.path}/Secret/Vide').createSync();
      final single = File('${root.path}/note.txt')..writeAsStringSync('n');
      final files = await vaultFilesFor([
        dirEntry('${root.path}/Secret'),
        StorageEntry(
          uri: Uri.file(single.path),
          displayName: 'note.txt',
          kind: StorageEntryKind.file,
        ),
      ]);
      expect(files.map((e) => e.displayName).toSet(), {
        'a.jpg',
        'b.pdf',
        'note.txt',
      });
      final pdf = files.firstWhere((e) => e.displayName == 'b.pdf');
      expect(pdf.size, 3);
      expect(pdf.mimeType, 'application/pdf');
    });

    test('emptied folders go, folders still holding files stay', () {
      final secret = Directory('${root.path}/Secret/Sous/Plus')
        ..createSync(recursive: true);
      final other = Directory('${root.path}/Garde/Vide')
        ..createSync(recursive: true);
      File('${root.path}/Garde/reste.txt').writeAsStringSync('r');
      removeEmptiedFolders([
        dirEntry('${root.path}/Secret'),
        dirEntry('${root.path}/Garde'),
      ]);
      expect(secret.existsSync(), isFalse);
      expect(Directory('${root.path}/Secret').existsSync(), isFalse);
      expect(other.existsSync(), isFalse);
      expect(File('${root.path}/Garde/reste.txt').existsSync(), isTrue);
    });
  });

  test('folders are described from their volume', () {
    const base = '/storage/emulated/0';
    final roots = [
      RootLocation(
        entry: StorageEntry(
          uri: Uri.file(base),
          displayName: '0',
          kind: StorageEntryKind.directory,
        ),
        name: 'Stockage interne',
      ),
    ];
    expect(describeFolder(base, roots), 'Stockage interne');
    expect(
      describeFolder('$base/Download/Secours', roots),
      'Stockage interne › Download › Secours',
    );
    expect(describeFolder('/mnt/usb', roots), '/mnt/usb');
  });

  test('counts agree with their number', () {
    expect(countOf(1, 'fichier'), '1 fichier');
    expect(countOf(3, 'fichier'), '3 fichiers');
    expect(formatDateTime(DateTime(2026, 12, 2, 9, 5)), '02/12/2026 à 09:05');
  });
}
