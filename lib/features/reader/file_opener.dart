import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../../core/cache/cache_manager.dart';
import '../../core/comics/comic_page_source.dart';
import '../../core/comics/comic_reader_adapter.dart';
import '../../core/database/database_provider.dart';
import '../../core/formats/detected_format.dart';
import '../../core/formats/format_detector.dart';
import '../../core/platform/providers.dart';
import '../../core/readers/document_adapters.dart';
import '../../core/readers/media_adapters.dart';
import '../../core/storage/mime_types.dart';
import '../../core/storage/storage_entry.dart';
import '../archives/archive_browser_screen.dart';
import '../files/files_controller.dart';
import '../player/audio_player_controller.dart';
import '../player/audio_player_screen.dart';
import '../recents/recents_screen.dart' show recentOpenEpochProvider;
import 'comic_cover_service.dart';
import 'comic_reader_screen.dart';
import 'document_cover_service.dart';
import 'document_reader_screens.dart';
import 'docx_reader_screen.dart';
import 'media_reader_screens.dart';

/// The single way to open a file, shared by Files, categories, Recents and
/// the Library: detects the real format, then shows the matching reader, the
/// archive browser, or hands the file to another app.
///
/// [siblings] are the other entries of the list the file was opened from;
/// they become the image gallery or the audio queue. [formatHint] is a
/// previously detected format, used when the bytes alone are ambiguous.
/// Throws when the file cannot be read; callers report the error.
///
/// Preparing a book (extraction, indexing) can take a moment: an
/// « Ouverture… » indicator appears if it does, and taps meanwhile are
/// ignored instead of opening the file twice.
Future<void> openFile(
  BuildContext context,
  WidgetRef ref,
  StorageEntry entry, {
  List<StorageEntry> siblings = const [],
  String? title,
  String? formatHint,
  bool private = false,
}) async {
  if (_Opening.active) return;
  final busy = _Opening(context, entry.displayName);
  try {
    await _openFile(
      context,
      ref,
      entry,
      busy,
      siblings: siblings,
      title: title,
      formatHint: formatHint,
      private: private,
    );
  } finally {
    busy.close();
  }
}

/// Blocks taps and, past a short delay, shows what is being opened.
class _Opening {
  _Opening(BuildContext context, String name) {
    active = true;
    _entry = OverlayEntry(builder: (_) => _OpeningOverlay(name: name));
    Overlay.of(context, rootOverlay: true).insert(_entry!);
  }
  static bool active = false;
  OverlayEntry? _entry;

  /// Before showing the reader (or another app): idempotent.
  void close() {
    _entry?.remove();
    _entry = null;
    active = false;
  }
}

class _OpeningOverlay extends StatefulWidget {
  const _OpeningOverlay({required this.name});
  final String name;
  @override
  State<_OpeningOverlay> createState() => _OpeningOverlayState();
}

class _OpeningOverlayState extends State<_OpeningOverlay> {
  bool visible = false;
  Timer? timer;

  /// Quick opens show nothing at all: no flash.
  @override
  void initState() {
    super.initState();
    timer = Timer(
      const Duration(milliseconds: 150),
      () => setState(() => visible = true),
    );
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Stack(
      children: [
        const ModalBarrier(dismissible: false, color: Colors.transparent),
        Center(
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 150),
            child: Material(
              elevation: 6,
              borderRadius: BorderRadius.circular(18),
              color: theme.colorScheme.surface,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 24, 16),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 280),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox.square(
                        dimension: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      ),
                      const SizedBox(width: 16),
                      Flexible(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Ouverture…',
                              style: theme.textTheme.titleSmall,
                            ),
                            Text(
                              widget.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

Future<void> _openFile(
  BuildContext context,
  WidgetRef ref,
  StorageEntry entry,
  _Opening busy, {
  List<StorageEntry> siblings = const [],
  String? title,
  String? formatHint,
  bool private = false,
}) async {
  final storage = ref.read(storageRepositoryProvider);
  final source = storage.sourceFor(entry);
  final prefix = await storage.readPrefix(entry.uri);
  var detected = FormatDetector().detect(
    prefix: prefix,
    mimeType: entry.mimeType,
    fileName: entry.displayName,
  );

  // A plain ZIP/RAR may really be a comic: look inside before deciding.
  if (detected.container != ContainerFormat.none &&
      detected.content == ContentKind.archive) {
    final archive = await ref
        .read(archiveRegistryProvider)
        .open(source, detected);
    final names = (await archive.listEntries()).map((e) => e.path);
    detected = FormatDetector().detect(
      prefix: prefix,
      mimeType: entry.mimeType,
      fileName: entry.displayName,
      archiveEntries: names,
    );
    if (detected.content == ContentKind.archive) {
      if (!context.mounted) return archive.close();
      busy.close();
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ArchiveBrowserScreen(
            name: entry.displayName,
            session: archive,
            storage: storage,
            roots: ref.read(filesControllerProvider).roots,
            defaultDestination: Uri.file(p.dirname(entry.uri.toFilePath())),
          ),
        ),
      );
      return;
    }
    await archive.close();
  }

  final hint = ContentKind.values.asNameMap()[formatHint];
  if (detected.content == ContentKind.unknown && hint != null) {
    detected = DetectedFormat(
      container: FormatDetector.containerOf(prefix, entry.displayName),
      content: hint,
      confidence: .8,
      evidence: const ['hint:recorded'],
    );
  }

  final adapter = ref.read(readerRegistryProvider).find(detected);
  if (adapter == null || _externalKinds.contains(detected.content)) {
    busy.close();
    await storage.openExternal(
      entry.uri,
      mimeType: _externalMime(detected) ?? entry.mimeType,
    );
    return;
  }

  final session = await adapter.open(source, detected);
  final db = ref.read(databaseProvider), id = '${entry.uri}';
  // The book's own title and author rather than its file name, which is
  // often a channel tag followed by underscores.
  String? bookTitle, author;
  switch (session) {
    case EpubReaderSession s:
      if (s.title != p.basenameWithoutExtension(entry.displayName)) {
        bookTitle = s.title;
      }
      author = s.author;
    case ComicReaderSession s:
      final info = await s.info();
      bookTitle = info?.displayTitle;
      author = info?.writer;
  }
  final name = title ?? bookTitle ?? entry.displayName;
  // Vault files leave no trace: no recents, no covers, no notification.
  if (!private) {
    await db.recordRecent(
      id: id,
      uri: id,
      name: entry.displayName,
      format: detected.content.name,
      mime: entry.mimeType,
      size: entry.size,
    );
    if (bookTitle != null || author != null) {
      await db.setBookMetadata(id, title: bookTitle, author: author);
    }
    ref.read(recentOpenEpochProvider.notifier).state++;
  }
  if (!context.mounted) {
    await session.dispose();
    return;
  }

  final covers = DocumentCoverService(CacheManager(), db);
  List<StorageEntry> siblingsWhere(bool Function(StorageEntry) test) {
    final list = [
      for (final e in siblings)
        if (e.kind == StorageEntryKind.file && test(e)) e,
    ]..sort((a, b) => naturalCompare(a.displayName, b.displayName));
    return list.any((e) => e.uri == entry.uri) ? list : [entry];
  }

  final Widget screen;
  switch (session) {
    case DocxReaderSession s:
      screen = DocxReaderScreen(session: s, storage: storage);
    case ComicReaderSession s:
      if (!private) {
        unawaited(
          ComicCoverService(CacheManager(), db).ensureCover(id, s.pages),
        );
      }
      screen = ComicReaderScreen(
        session: s,
        database: db,
        itemId: id,
        title: name,
      );
    case PdfReaderSession s:
      if (!private) unawaited(covers.ensurePdf(id, s));
      screen = PdfReaderScreen(
        session: s,
        database: db,
        itemId: id,
        title: name,
      );
    case EpubReaderSession s:
      if (!private) unawaited(covers.ensureEpub(id, s));
      screen = EpubReaderScreen(session: s, database: db, itemId: id);
    case TextReaderSession s:
      screen = TextReaderScreen(
        session: s,
        database: db,
        itemId: id,
        title: name,
        // A vault copy is read-only: edits would not reach the vault.
        file: entry.uri.scheme == 'file' && !private
            ? File(entry.uri.toFilePath())
            : null,
      );
    case ImageReaderSession s:
      final images = siblingsWhere(
        (e) => (e.mimeType ?? '').startsWith('image/'),
      );
      screen = ImageReaderScreen(
        session: s,
        title: name,
        images: images,
        storage: storage,
        initialIndex: images.indexWhere((e) => e.uri == entry.uri),
      );
    // The app-wide player would show the title in a notification and
    // outlive the vault: vault audio plays in the screen below instead.
    case MediaReaderSession s when s.kind == ContentKind.audio && !private:
      // Audio goes to the app-wide player: it keeps playing when the
      // screen is minimised to the mini player.
      await s.dispose();
      final songs = siblingsWhere(
        (e) => (e.mimeType ?? '').startsWith('audio/'),
      );
      unawaited(
        ref.read(audioPlayerProvider).play([
          for (final e in songs) MediaTrack('${e.uri}', e.displayName),
        ], songs.indexWhere((e) => e.uri == entry.uri).clamp(0, songs.length)),
      );
      busy.close();
      if (context.mounted) await openAudioPlayer(context);
      return;
    case MediaReaderSession s:
      unawaited(ref.read(audioPlayerProvider).pause());
      final videos = siblingsWhere(
        (e) => (e.mimeType ?? '').startsWith('video/'),
      );
      screen = VideoReaderScreen(
        session: s,
        title: name,
        playlist: [
          for (final e in videos)
            (path: e.uri.toFilePath(), name: e.displayName),
        ],
        initialIndex: videos.indexWhere((e) => e.uri == entry.uri),
        onOpenExternal: private
            ? null
            : (path) => storage.openExternal(
                Uri.file(path),
                mimeType: mimeTypeFor(path) ?? 'video/*',
              ),
      );
    default:
      await session.dispose();
      throw StateError('Lecteur indisponible');
  }
  if (!context.mounted) {
    await session.dispose();
    return;
  }
  busy.close();
  await Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
  // Progress saved while reading: the library and the home card catch up.
  if (!private && context.mounted) {
    ref.read(recentOpenEpochProvider.notifier).state++;
  }
}

/// Formats NexaFiles does not render itself (Word is read in-app).
const _externalKinds = {
  ContentKind.officeSpreadsheet,
  ContentKind.officePresentation,
  ContentKind.apk,
};

String? _externalMime(DetectedFormat format) => switch (format.content) {
  ContentKind.apk => 'application/vnd.android.package-archive',
  ContentKind.officeSpreadsheet =>
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  ContentKind.officePresentation =>
    'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  _ => null,
};
