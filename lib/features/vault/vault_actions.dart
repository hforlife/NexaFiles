import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../../core/storage/mime_types.dart';
import '../../core/storage/storage_entry.dart';
import '../../core/vault/vault_service.dart';
import '../../shared/formatters.dart';
import '../library/library_visibility.dart';
import 'vault_screen.dart';

/// The files to encrypt for [entries]: folders give every file inside
/// them, at any depth.
Future<List<StorageEntry>> vaultFilesFor(List<StorageEntry> entries) async {
  final files = <StorageEntry>[];
  for (final entry in entries) {
    if (entry.uri.scheme != 'file') continue;
    if (entry.kind == StorageEntryKind.file) {
      files.add(entry);
      continue;
    }
    final dir = Directory(entry.uri.toFilePath());
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is! File) continue;
        final stat = await e.stat();
        files.add(
          StorageEntry(
            uri: Uri.file(e.path),
            displayName: p.basename(e.path),
            kind: StorageEntryKind.file,
            size: stat.size,
            modifiedAt: stat.modified,
            mimeType: mimeTypeFor(e.path),
          ),
        );
      }
    } on FileSystemException {
      // Unreadable folder: its files are skipped.
    }
  }
  return files;
}

/// Folders left empty by the move are removed, deepest first; a folder that
/// still holds something is kept.
void removeEmptiedFolders(List<StorageEntry> entries) {
  for (final entry in entries) {
    if (entry.kind != StorageEntryKind.directory) continue;
    final root = Directory(entry.uri.toFilePath());
    if (!root.existsSync()) continue;
    final dirs =
        root
            .listSync(recursive: true, followLinks: false)
            .whereType<Directory>()
            .toList()
          ..sort((a, b) => b.path.length.compareTo(a.path.length));
    for (final dir in [...dirs, root]) {
      try {
        if (dir.listSync().isEmpty) dir.deleteSync();
      } on FileSystemException {
        // Not empty or not ours to remove: kept.
      }
    }
  }
}

/// Encrypts [entries] into the vault and removes them from their folders.
/// Asks for the vault code first if it is locked (or creates the vault).
Future<void> moveToVault(
  BuildContext context,
  WidgetRef ref,
  List<StorageEntry> entries, {
  bool confirm = true,
  Future<void> Function()? onChanged,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  void say(String text) =>
      messenger.showSnackBar(SnackBar(content: Text(text)));

  final files = await vaultFilesFor(entries);
  if (files.isEmpty) {
    say('Aucun fichier à mettre au coffre.');
    return;
  }
  if (!context.mounted) return;
  final total = files.fold<int>(0, (s, e) => s + (e.size ?? 0));
  if (confirm) {
    final ok =
        await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            icon: const Icon(Icons.lock_outline_rounded),
            title: Text(
              files.length == 1
                  ? 'Mettre « ${files.first.displayName} » au coffre ?'
                  : 'Mettre ${files.length} fichiers au coffre ?',
            ),
            content: Text(
              '${countOf(files.length, 'fichier')} (${formatBytes(total)}) '
              '${files.length > 1 ? 'seront chiffrés et retirés' : 'sera chiffré et retiré'} '
              'de ${files.length > 1 ? 'leur dossier' : 'son dossier'}. Seuls le code du '
              'coffre, votre empreinte ou votre visage permettront de '
              '${files.length > 1 ? 'les' : 'le'} revoir.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Annuler'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Mettre au coffre'),
              ),
            ],
          ),
        ) ??
        false;
    if (!ok || !context.mounted) return;
  }
  final vault = VaultService.instance;
  // Locked again at the end if it was opened only for this.
  final wasOpen = (await vault.status()).unlocked;
  if (!context.mounted || !await ensureVaultUnlocked(context)) return;
  if (!context.mounted) {
    if (!wasOpen) await vault.lock();
    return;
  }

  final step = ValueNotifier<(int, int)?>((0, files.length));
  final name = ValueNotifier<String?>(null);
  var done = 0, kept = 0;
  String? failure;
  await runWithProgress(
    context,
    title: 'Mise au coffre…',
    progress: step,
    detail: name,
    task: () async {
      for (final file in files) {
        name.value = file.displayName;
        try {
          final (_, notDeleted) = await vault.add(file.uri.toFilePath());
          done++;
          if (notDeleted) kept++;
        } on VaultError catch (e) {
          failure = e.message;
          if (e.code == 'SPACE' || e.code == 'LOCKED') break;
        }
        step.value = (done, files.length);
      }
    },
  );
  removeEmptiedFolders(entries);
  await LibraryVisibility.hideRemoved(ref, [...entries, ...files]);
  if (!wasOpen) await vault.lock();
  await onChanged?.call();
  say(
    failure != null
        ? '${countOf(done, 'fichier')} sur ${files.length} au coffre. $failure'
        : kept > 0
        ? '${countOf(done, 'fichier')} au coffre ; $kept original${kept > 1 ? 'aux' : ''} '
              'n’${kept > 1 ? 'ont' : 'a'} pas pu être supprimé${kept > 1 ? 's' : ''}.'
        : done == 1
        ? '« ${files.first.displayName} » est au coffre'
        : '${countOf(done, 'fichier')} mis au coffre',
  );
}
