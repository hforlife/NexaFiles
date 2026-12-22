import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import '../cache/cache_manager.dart';
import '../comics/comic_reader_adapter.dart';
import '../database/app_database.dart';
import '../formats/detected_format.dart';
import '../formats/format_detector.dart';
import '../readers/document_adapters.dart';
import '../readers/reader_core.dart';
import '../storage/storage_entry.dart';
import '../storage/storage_repository.dart';

class LibraryScanCancellation {
  bool _cancelled = false;
  bool get cancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class LibraryScanProgress {
  const LibraryScanProgress({
    required this.scanned,
    required this.added,
    required this.unchanged,
    required this.failed,
    this.current,
    this.done = false,
    this.cancelled = false,
  });
  final int scanned, added, unchanged, failed;
  final String? current;
  final bool done, cancelled;
}

class LibraryScanner {
  LibraryScanner(
    this.storage,
    this.database, {
    this.readers,
    this.onCoverSaved,
  });
  final StorageRepository storage;
  final AppDatabase database;
  final ReaderRegistry? readers;

  /// Covers are made after the scan, one by one: the library shows each.
  final void Function()? onCoverSaved;
  Future<void> _coverTail = Future.value();
  Stream<LibraryScanProgress> scan(
    LibraryRootRecord root, {
    LibraryScanCancellation? cancellation,
  }) async* {
    final seen = <String>{};
    var scanned = 0, added = 0, unchanged = 0, failed = 0;
    final pending = <Uri>[Uri.parse(root.uri)];
    while (pending.isNotEmpty && cancellation?.cancelled != true) {
      final directory = pending.removeLast();
      List<StorageEntry> entries;
      try {
        entries = await storage.list(directory);
      } catch (_) {
        failed++;
        continue;
      }
      for (final entry in entries) {
        if (cancellation?.cancelled == true) break;
        if (entry.kind == StorageEntryKind.directory) {
          // Hidden folders (trash, thumbnails) and app data are never books.
          if (!entry.displayName.startsWith('.') &&
              entry.displayName != 'Android') {
            pending.add(entry.uri);
          }
          continue;
        }
        final format = indexableKind(entry.displayName);
        if (format == null) continue;
        scanned++;
        seen.add('${entry.uri}');
        yield LibraryScanProgress(
          scanned: scanned,
          added: added,
          unchanged: unchanged,
          failed: failed,
          current: entry.displayName,
        );
        try {
          final old = await database.libraryItem('${entry.uri}');
          if (old != null &&
              old.size == entry.size &&
              old.modifiedAt == entry.modifiedAt) {
            if (old.coverKey == null || !await File(old.coverKey!).exists()) {
              _scheduleCover(entry, format); // e.g. after the cache was cleared
            }
            // Back in the library if its folder had been removed.
            await database.adoptScanned('${entry.uri}', root.uri);
            unchanged++;
            continue;
          }
          String? title, author;
          if (format == ContentKind.epub) {
            // Metadata only: no extraction during a library scan.
            final meta = await EpubReaderAdapter.readMetadata(
              File(entry.uri.toFilePath()),
            );
            title = meta.title;
            author = meta.author;
          }
          await database.upsertScanned(
            uri: '${entry.uri}',
            name: entry.displayName,
            format: format.name,
            mime: entry.mimeType,
            size: entry.size,
            modified: entry.modifiedAt,
            rootUri: root.uri,
            title: title,
            author: author,
          );
          _scheduleCover(entry, format);
          added++;
        } catch (_) {
          failed++;
        }
      }
    }
    if (cancellation?.cancelled != true) {
      await database.markRootItemsUnavailable(root.uri, seen);
      await database.finishRootScan(root.uri);
    }
    yield LibraryScanProgress(
      scanned: scanned,
      added: added,
      unchanged: unchanged,
      failed: failed,
      done: true,
      cancelled: cancellation?.cancelled == true,
    );
  }

  void _scheduleCover(StorageEntry entry, ContentKind kind) {
    if (readers == null ||
        !{
          ContentKind.pdf,
          ContentKind.epub,
          ContentKind.comic,
        }.contains(kind)) {
      return;
    }
    _coverTail = _coverTail
        .then((_) => _generateCover(entry, kind))
        .catchError((_) {});
  }

  Future<void> _generateCover(StorageEntry entry, ContentKind kind) async {
    if (kind == ContentKind.epub) {
      final meta = await EpubReaderAdapter.readMetadata(
        File(entry.uri.toFilePath()),
      );
      if (meta.coverBytes != null) await _saveCover(entry, meta.coverBytes!);
      return;
    }
    // From the first bytes: a ".cbz" may really be a RAR.
    final container = FormatDetector.containerOf(
          await storage.readPrefix(entry.uri),
          entry.displayName,
        ),
        session = await readers!.open(
          storage.sourceFor(entry),
          DetectedFormat(container: container, content: kind, confidence: 1),
        );
    List<int>? bytes;
    if (session is PdfReaderSession) {
      bytes = await session.renderThumbnail(0);
    }
    if (session is ComicReaderSession) {
      final page = await session.pages.getPage(0),
          codec = await ui.instantiateImageCodec(page.bytes, targetWidth: 300),
          frame = await codec.getNextFrame(),
          data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      bytes = data?.buffer.asUint8List();
      frame.image.dispose();
      codec.dispose();
      final info = await session.info();
      if (info != null) {
        await database.setBookMetadata(
          '${entry.uri}',
          title: info.displayTitle,
          author: info.writer,
        );
      }
    }
    if (bytes != null) await _saveCover(entry, bytes);
    await session.dispose();
  }

  Future<void> _saveCover(StorageEntry entry, List<int> bytes) async {
    final dir = await CacheManager().directory(CacheCategory.covers),
        file = File('${dir.path}/${stableHash('${entry.uri}')}.png');
    await file.writeAsBytes(bytes);
    await database.updateCover('${entry.uri}', file.path);
    onCoverSaved?.call();
  }
}

ContentKind? indexableKind(String name) {
  final n = name.toLowerCase();
  if (n.endsWith('.pdf')) return ContentKind.pdf;
  if (n.endsWith('.epub')) return ContentKind.epub;
  if (RegExp(r'\.(cbz|cbr|cb7)$').hasMatch(n)) return ContentKind.comic;
  if (n.endsWith('.txt')) return ContentKind.text;
  if (n.endsWith('.md') || n.endsWith('.markdown')) return ContentKind.markdown;
  return null;
}
