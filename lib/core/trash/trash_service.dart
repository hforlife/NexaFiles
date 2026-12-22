import 'dart:convert';
import 'dart:io';
import 'package:shared_preferences/shared_preferences.dart';
import '../storage/storage_entry.dart';
import '../storage/storage_repository.dart';

class TrashItem {
  const TrashItem({
    required this.id,
    required this.name,
    required this.originalParent,
    required this.trashUri,
    required this.deletedAt,
    this.size,
    this.directory = false,
    this.count,
  });
  final String id, name, originalParent, trashUri;
  final DateTime deletedAt;

  /// Bytes; for a folder, everything inside it.
  final int? size;
  final bool directory;

  /// Files inside a folder.
  final int? count;

  /// Name of the folder it came from, e.g. « Download ».
  String get originalFolder {
    final segments = Uri.parse(
      originalParent,
    ).pathSegments.where((s) => s.isNotEmpty);
    return segments.isEmpty ? '' : segments.last;
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'originalParent': originalParent,
    'trashUri': trashUri,
    'deletedAt': deletedAt.millisecondsSinceEpoch,
    'size': size,
    'directory': directory,
    'count': count,
  };
  factory TrashItem.fromJson(Map<String, dynamic> j) => TrashItem(
    id: j['id'],
    name: j['name'],
    originalParent: j['originalParent'],
    trashUri: j['trashUri'],
    deletedAt: DateTime.fromMillisecondsSinceEpoch(j['deletedAt']),
    size: j['size'],
    directory: j['directory'] ?? false,
    count: j['count'],
  );
}

class TrashService {
  TrashService(this.storage);
  final StorageRepository storage;
  // v2: entries are file:// paths (v1 held SAF URIs, no longer reachable).
  static const key = 'nexa.trash.v2';
  Future<List<TrashItem>> list() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getStringList(key) ?? const [];
    final items = [for (final e in raw) TrashItem.fromJson(jsonDecode(e))];
    // Folders trashed before sizes were recorded showed « 0 o »: measure
    // them once and remember it.
    var upgraded = false;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final legacy = !raw[i].contains('"directory"');
      if (!legacy && (!item.directory || item.count != null)) continue;
      final path = Uri.parse(item.trashUri).toFilePath();
      if (FileSystemEntity.typeSync(path) == FileSystemEntityType.directory) {
        final (size, count) = await measureFolder(path);
        items[i] = TrashItem(
          id: item.id,
          name: item.name,
          originalParent: item.originalParent,
          trashUri: item.trashUri,
          deletedAt: item.deletedAt,
          size: size,
          directory: true,
          count: count,
        );
        upgraded = true;
      }
    }
    if (upgraded) await _save(items);
    return items;
  }

  /// Total bytes and number of files under the folder at [path].
  static Future<(int, int)> measureFolder(String path) async {
    var size = 0, count = 0;
    try {
      await for (final e in Directory(
        path,
      ).list(recursive: true, followLinks: false)) {
        if (e is File) {
          count++;
          try {
            size += await e.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return (size, count);
  }

  Future<void> _save(List<TrashItem> items) async =>
      (await SharedPreferences.getInstance()).setStringList(
        key,
        items.map((e) => jsonEncode(e.toJson())).toList(),
      );
  Future<bool> moveToTrash(
    StorageEntry entry,
    Uri originalParent,
    Uri root,
  ) async {
    try {
      final directory = entry.kind == StorageEntryKind.directory;
      final measured = directory && entry.uri.scheme == 'file'
          ? await measureFolder(entry.uri.toFilePath())
          : null;
      final children = await storage.list(root);
      var trash = children
          .where(
            (e) =>
                e.kind == StorageEntryKind.directory &&
                e.displayName == '.NexaTrash',
          )
          .firstOrNull;
      trash ??= await storage.createDirectory(root, '.NexaTrash');
      final moved = await storage.move(
        entry.uri,
        trash.uri,
        targetName:
            '${DateTime.now().microsecondsSinceEpoch}_${entry.displayName}',
      );
      final items = await list();
      items.add(
        TrashItem(
          id: '${DateTime.now().microsecondsSinceEpoch}',
          name: entry.displayName,
          originalParent: '$originalParent',
          trashUri: '${moved.uri}',
          deletedAt: DateTime.now(),
          size: measured?.$1 ?? entry.size,
          directory: directory,
          count: measured?.$2,
        ),
      );
      await _save(items);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Puts [item] back where it was and returns its new location.
  Future<Uri> restore(TrashItem item) async {
    final target = Uri.parse(item.originalParent),
        names = (await storage.list(
          target,
        )).map((e) => e.displayName.toLowerCase()).toSet();
    var name = item.name, index = 2;
    while (names.contains(name.toLowerCase())) {
      final dot = item.name.lastIndexOf('.');
      name = dot > 0
          ? '${item.name.substring(0, dot)} ($index)${item.name.substring(dot)}'
          : '${item.name} ($index)';
      index++;
    }
    final restored = await storage.move(
      Uri.parse(item.trashUri),
      target,
      targetName: name,
    );
    final items = await list()
      ..removeWhere((e) => e.id == item.id);
    await _save(items);
    return restored.uri;
  }

  Future<void> deletePermanently(TrashItem item) async {
    await storage.delete(Uri.parse(item.trashUri));
    final items = await list()
      ..removeWhere((e) => e.id == item.id);
    await _save(items);
  }

  /// Deletes for good what has been in the trash longer than [age].
  Future<int> purgeOlderThan(Duration age) async {
    final limit = DateTime.now().subtract(age);
    var purged = 0;
    for (final item in await list()) {
      if (!item.deletedAt.isBefore(limit)) continue;
      try {
        await deletePermanently(item);
        purged++;
      } catch (_) {}
    }
    return purged;
  }

  Future<void> empty() async {
    for (final item in await list()) {
      try {
        await storage.delete(Uri.parse(item.trashUri));
      } catch (_) {}
    }
    await _save([]);
  }
}
