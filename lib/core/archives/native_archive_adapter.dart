import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../errors/app_failure.dart';
import '../formats/detected_format.dart';
import '../storage/content_source.dart';
import '../storage/memory_content_source.dart';
import 'archive_core.dart';
import 'archive_safety_policy.dart';

/// RAR / 7z through the Android bridge. The native side keeps the archive open
/// and indexed for the whole session, so each page is a direct lookup.
class NativeArchiveAdapter implements ArchiveAdapter {
  NativeArchiveAdapter(this.container, {Future<Directory> Function()? tempDir})
    : _tempDir = tempDir ?? getTemporaryDirectory;
  final ContainerFormat container;
  final Future<Directory> Function() _tempDir;

  /// Larger entries are streamed to a cache file by the native side instead
  /// of crossing the channel as one byte array (the Java heap is small).
  static const maxInMemoryEntry = 32 * 1024 * 1024;
  static const _channel = MethodChannel('nexa_file/archives');
  @override
  ArchiveCapabilities get capabilities =>
      const ArchiveCapabilities(canRandomAccess: true);
  @override
  bool supports(DetectedFormat format) => format.container == container;
  @override
  Future<ArchiveSession> open(
    ContentSource source,
    ArchiveSafetyPolicy safetyPolicy, {
    String? password,
  }) async {
    final format = container == ContainerFormat.rar ? 'rar' : 'sevenZip';
    final opened = await _call(
      () => _channel.invokeMapMethod<String, Object?>('open', {
        'uri': source.id,
        'format': format,
        'password': ?password,
      }),
    );
    if (opened == null) throw StateError('Archive illisible');
    final session =
        _NativeSession(source, opened['session']! as int, _tempDir, [
          for (final m
              in (opened['entries']! as List).cast<Map<Object?, Object?>>())
            ArchiveEntry(
              path: m['name']! as String,
              compressedSize: (m['compressedSize'] as int?) ?? 0,
              uncompressedSize: (m['size'] as int?) ?? 0,
              isDirectory: m['directory'] == true,
              encrypted: m['encrypted'] == true,
            ),
        ]);
    try {
      safetyPolicy.validate(
        session.entries.map(
          (e) => (
            path: e.path,
            compressedSize: e.compressedSize,
            uncompressedSize: e.uncompressedSize,
          ),
        ),
      );
    } catch (_) {
      await session.close();
      rethrow;
    }
    return session;
  }
}

class _NativeSession implements ArchiveSession {
  _NativeSession(this.source, this.id, this._tempDir, this.entries);
  final ContentSource source;
  final int id;
  final Future<Directory> Function() _tempDir;
  final List<ArchiveEntry> entries;
  final _extracted = <File>[];
  bool _closed = false;
  @override
  ArchiveCapabilities get capabilities =>
      const ArchiveCapabilities(canRandomAccess: true);
  @override
  Future<List<ArchiveEntry>> listEntries() async => entries;
  @override
  Future<ContentSource> openEntry(ArchiveEntry entry) async {
    if (entry.uncompressedSize > NativeArchiveAdapter.maxInMemoryEntry) {
      return _extractToCache(entry);
    }
    final bytes = await _call(
      () => NativeArchiveAdapter._channel.invokeMethod<Uint8List>('readEntry', {
        'session': id,
        'name': entry.path,
      }),
    );
    if (bytes == null) throw StateError('Entrée illisible');
    return MemoryContentSource(
      id: '${source.id}#${entry.path}',
      displayName: entry.name,
      bytes: bytes,
    );
  }

  Future<ContentSource> _extractToCache(ArchiveEntry entry) async {
    final dir = Directory(
      p.join((await _tempDir()).path, 'nexa_cache', 'archive_entries'),
    );
    await dir.create(recursive: true);
    final file = File(
      // Our own short name: entry names can be long or unusual.
      p.join(dir.path, '${id}_${_extracted.length}${p.extension(entry.name)}'),
    );
    _extracted.add(file);
    await _call(
      () => NativeArchiveAdapter._channel.invokeMethod<int>('extractEntry', {
        'session': id,
        'name': entry.path,
        'output': file.path,
      }),
    );
    return _CachedEntrySource(
      file,
      id: '${source.id}#${entry.path}',
      displayName: entry.name,
    );
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final file in _extracted) {
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
    await NativeArchiveAdapter._channel.invokeMethod<void>('close', {
      'session': id,
    });
  }
}

/// An entry the native side wrote to the cache; deleted when the session closes.
class _CachedEntrySource implements MaterializedContentSource {
  _CachedEntrySource(this.file, {required this.id, required this.displayName});
  final File file;
  @override
  final String id;
  @override
  final String displayName;
  @override
  Future<int?> get length => file.length();
  @override
  Future<Stream<List<int>>> openRead() async => file.openRead();
  @override
  Future<File> materialize() async => file;
}

/// Maps the bridge's password errors to typed failures.
Future<T> _call<T>(Future<T> Function() call) async {
  try {
    return await call();
  } on PlatformException catch (e) {
    throw switch (e.code) {
      'PASSWORD_REQUIRED' => const PasswordRequiredFailure(),
      'WRONG_PASSWORD' => const WrongPasswordFailure(),
      _ => ArchiveFailure(e.message ?? 'Archive illisible', e),
    };
  }
}
