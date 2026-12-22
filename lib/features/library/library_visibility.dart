import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/database/database_provider.dart';
import '../../core/storage/storage_entry.dart';
import '../files/files_controller.dart';
import '../recents/recents_screen.dart';
import 'library_screen.dart';

/// Keeps the library, Recents and "Continue reading" in step with what was
/// deleted or restored in Files. Entries are hidden rather than forgotten,
/// so a restore from the trash brings back progress, bookmarks and
/// collections.
abstract final class LibraryVisibility {
  /// Hides every entry that no longer exists among [entries], including all
  /// files that were inside a deleted folder.
  static Future<void> hideRemoved(
    WidgetRef ref,
    Iterable<StorageEntry> entries,
  ) async {
    final db = ref.read(databaseProvider);
    var changed = false;
    for (final entry in entries) {
      if (entry.uri.scheme == 'file' &&
          FileSystemEntity.typeSync(entry.uri.toFilePath()) !=
              FileSystemEntityType.notFound) {
        continue; // Still there: the deletion failed or was skipped.
      }
      await db.setAvailableUnder('${entry.uri}', available: false);
      changed = true;
    }
    if (changed) refresh(ref);
  }

  /// Shows again what lies at [uri] (a file or a whole folder), in the
  /// reading lists and in the folder open in Files.
  static Future<void> showRestored(WidgetRef ref, Uri uri) async {
    await ref.read(databaseProvider).setAvailableUnder('$uri', available: true);
    refresh(ref);
    await ref.read(filesControllerProvider.notifier).refresh();
  }

  static void refresh(WidgetRef ref) {
    ref.read(recentOpenEpochProvider.notifier).state++;
    ref.invalidate(libraryItemsProvider);
  }
}
