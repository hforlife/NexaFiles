import 'dart:async';
import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_file/core/archives/archive_core.dart';
import 'package:nexa_file/core/archives/archive_safety_policy.dart';
import 'package:nexa_file/core/archives/native_archive_adapter.dart';
import 'package:nexa_file/core/database/app_database.dart';
import 'package:nexa_file/core/formats/detected_format.dart';
import 'package:nexa_file/core/storage/content_source.dart';
import 'package:nexa_file/core/storage/local_storage_repository.dart';
import 'package:nexa_file/features/archives/archive_extraction_service.dart';

/// An archive whose single entry arrives in many chunks, optionally failing
/// halfway, like a large video read from a RAR.
class _ChunkedSession implements ArchiveSession {
  _ChunkedSession({required this.chunks, this.failAfter});
  final int chunks;
  final int? failAfter;
  static const chunkSize = 64 * 1024;
  int get total => chunks * chunkSize;
  late final entry = ArchiveEntry(
    path: 'film.mp4',
    compressedSize: total,
    uncompressedSize: total,
    isDirectory: false,
  );
  @override
  ArchiveCapabilities get capabilities => const ArchiveCapabilities();
  @override
  Future<List<ArchiveEntry>> listEntries() async => [entry];
  @override
  Future<ContentSource> openEntry(ArchiveEntry entry) async =>
      _StreamSource(() async* {
        for (var i = 0; i < chunks; i++) {
          if (i == failAfter) throw const FileSystemException('lecture');
          yield Uint8List(chunkSize)..fillRange(0, chunkSize, i % 251);
        }
      });
  @override
  Future<void> close() async {}
}

class _StreamSource implements ContentSource {
  _StreamSource(this.stream);
  final Stream<List<int>> Function() stream;
  @override
  String get id => 'film';
  @override
  String get displayName => 'film.mp4';
  @override
  Future<int?> get length async => null;
  @override
  Future<Stream<List<int>>> openRead() async => stream();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('nexa_fixes_'));
  tearDown(() => root.deleteSync(recursive: true));

  group('archive extraction streams to disk', () {
    test('a large entry is written chunk by chunk, intact', () async {
      final session = _ChunkedSession(chunks: 160); // 10 Mo
      await ArchiveExtractionService(
        LocalStorageRepository(),
      ).extract(session, Uri.directory(root.path)).drain<void>();
      final out = File('${root.path}/film.mp4');
      expect(out.lengthSync(), session.total);
      final bytes = out.readAsBytesSync();
      expect(bytes[0], 0);
      expect(bytes[_ChunkedSession.chunkSize * 159], 159);
    });

    test('a read error midway leaves no partial file behind', () async {
      final session = _ChunkedSession(chunks: 40, failAfter: 20);
      final events = ArchiveExtractionService(
        LocalStorageRepository(),
      ).extract(session, Uri.directory(root.path));
      await expectLater(events.drain<void>(), throwsA(anything));
      expect(root.listSync(), isEmpty);
    });
  });

  group('RAR / 7z entries', () {
    const channel = MethodChannel('nexa_file/archives');
    final calls = <MethodCall>[];
    late Directory cache;

    setUp(() {
      calls.clear();
      cache = Directory('${root.path}/cache')..createSync();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            switch (call.method) {
              case 'open':
                return {
                  'session': 7,
                  'entries': [
                    {'name': 'page.jpg', 'size': 1000, 'compressedSize': 900},
                    {
                      'name': 'film.mp4',
                      'size': 200 * 1024 * 1024,
                      'compressedSize': 199 * 1024 * 1024,
                    },
                  ],
                };
              case 'readEntry':
                return Uint8List.fromList([1, 2, 3]);
              case 'extractEntry':
                // The native side streams the entry straight to this file.
                File(call.arguments['output'] as String)
                  ..createSync(recursive: true)
                  ..writeAsBytesSync([9, 9]);
                return 2;
            }
            return null;
          });
    });
    tearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    test('large entries go to a cache file, never through memory', () async {
      final session =
          await NativeArchiveAdapter(
            ContainerFormat.rar,
            tempDir: () async => cache,
          ).open(
            _StreamSource(() => const Stream.empty()),
            const ArchiveSafetyPolicy(),
          );
      final entries = await session.listEntries();

      final small = await session.openEntry(entries.first);
      expect(calls.last.method, 'readEntry');
      expect(await (await small.openRead()).first, [1, 2, 3]);

      final big = await session.openEntry(entries.last);
      expect(calls.last.method, 'extractEntry');
      expect(big, isA<MaterializedContentSource>());
      final file = await (big as MaterializedContentSource).materialize();
      expect(file.readAsBytesSync(), [9, 9]);
      expect(file.path, endsWith('.mp4'));

      await session.close();
      expect(file.existsSync(), isFalse, reason: 'cache cleaned on close');
    });
  });

  group('deleted items leave Recents and the library', () {
    late AppDatabase db;
    setUp(() => db = AppDatabase(NativeDatabase.memory()));
    tearDown(() => db.close());

    String uri(String path) => '${Uri.file('/storage/emulated/0/$path')}';
    Future<void> open(String path, {double? progress}) async {
      await db.recordRecent(
        id: uri(path),
        uri: uri(path),
        name: path.split('/').last,
        format: 'epub',
      );
      if (progress != null) await db.saveProgress(uri(path), '{}', progress);
    }

    Future<Set<String>> recents() async =>
        (await db.recents()).map((e) => e.name).toSet();
    Future<Set<String>> library() async =>
        (await db.libraryItems()).map((e) => e.name).toSet();

    test('a deleted folder hides everything inside it', () async {
      await open('Livres/a.epub', progress: .4);
      await open('Livres/Saga/b.epub');
      await open('Livres 2/c.epub'); // same prefix, different folder
      await open("L'été/d.epub");

      await db.setAvailableUnder(uri('Livres'), available: false);
      expect(await recents(), {'c.epub', 'd.epub'});
      expect(await library(), {'c.epub', 'd.epub'});
      expect(await db.continueReading(), isEmpty);

      await db.setAvailableUnder(uri("L'été/d.epub"), available: false);
      expect(await recents(), {'c.epub'});

      // Restored from the trash: back with its reading progress.
      await db.setAvailableUnder(uri('Livres'), available: true);
      expect(await recents(), {'a.epub', 'b.epub', 'c.epub'});
      expect((await db.continueReading()).single.name, 'a.epub');
    });

    test('opening a hidden file again shows it again', () async {
      await open('Livres/a.epub');
      await db.setAvailableUnder(uri('Livres'), available: false);
      await open('Livres/a.epub');
      expect(await recents(), {'a.epub'});
    });
  });
}
