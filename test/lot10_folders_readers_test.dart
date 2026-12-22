import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nexa_file/core/storage/local_storage_repository.dart';
import 'package:nexa_file/core/storage/storage_entry.dart';
import 'package:nexa_file/core/trash/trash_service.dart';
import 'package:nexa_file/features/files/category_screen.dart';
import 'package:nexa_file/features/files/files_controller.dart';
import 'package:nexa_file/features/player/video_support.dart';
import 'package:nexa_file/features/reader/comic_reader_screen.dart';
import 'package:nexa_file/features/reader/document_reader_screens.dart';
import 'package:nexa_file/shared/formatters.dart';

StorageEntry _file(String path, {int size = 10, int minute = 0}) =>
    StorageEntry(
      uri: Uri.file(path),
      displayName: path.split('/').last,
      kind: StorageEntryKind.file,
      size: size,
      modifiedAt: DateTime(2026, 12, 1, 10, minute),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('nexa_lot10_');
  });
  tearDown(() => root.deleteSync(recursive: true));

  group('categories by folder', () {
    const base = '/storage/emulated/0';
    test('files are grouped by their folder, most recent folder first', () {
      final folders = groupByFolder([
        _file('$base/DCIM/Camera/b.mp4', minute: 50, size: 300),
        _file('$base/Download/clip.mp4', minute: 40),
        _file('$base/DCIM/Camera/a.mp4', minute: 30, size: 200),
        _file('$base/WhatsApp/Media/Video/w.mp4', minute: 10),
      ]);
      expect(folders.map((f) => f.name), ['Camera', 'Download', 'Video']);
      final camera = folders.first;
      expect(camera.files.map((e) => e.displayName), ['b.mp4', 'a.mp4']);
      expect(camera.size, 500);
      expect(camera.path, '$base/DCIM/Camera');
    });

    test('a folder is located from its storage volume', () {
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
      expect(
        folderLocation('$base/WhatsApp/Media/Video', roots),
        'Stockage interne › WhatsApp › Media',
      );
      expect(folderLocation('$base/Download', roots), 'Stockage interne');
      expect(folderLocation(base, roots), 'Stockage interne');
      expect(folderLocation('/mnt/usb/Films', roots), '/mnt/usb');
    });
  });

  test('sizes use the French decimal comma', () {
    expect(formatBytes(512), '512 o');
    expect(formatBytes(1536), '1,5 Ko');
    expect(formatBytes(7.5 * 1024 * 1024 * 1024 ~/ 1), '7,5 Go');
  });

  group('trash', () {
    test('a trashed folder keeps its real size and file count', () async {
      final storage = LocalStorageRepository();
      File('${root.path}/Livres/a.epub')
        ..createSync(recursive: true)
        ..writeAsStringSync('x' * 1000);
      File('${root.path}/Livres/Saga/b.pdf')
        ..createSync(recursive: true)
        ..writeAsStringSync('y' * 500);
      final folder = (await storage.get(Uri.file('${root.path}/Livres')))!;
      final trash = TrashService(storage);
      await trash.moveToTrash(folder, Uri.file(root.path), Uri.file(root.path));
      final item = (await trash.list()).single;
      expect(item.directory, isTrue);
      expect(item.size, 1500);
      expect(item.count, 2);
      expect(item.originalFolder, root.path.split('/').last);
    });

    test('folders trashed by older versions are measured once', () async {
      final inTrash = Directory('${root.path}/.NexaTrash/1_Photos')
        ..createSync(recursive: true);
      File('${inTrash.path}/p.jpg').writeAsStringSync('z' * 300);
      SharedPreferences.setMockInitialValues({
        TrashService.key: [
          jsonEncode({
            'id': '1',
            'name': 'Photos',
            'originalParent': '${Uri.file(root.path)}',
            'trashUri': '${Uri.file(inTrash.path)}',
            'deletedAt': 0,
            'size': null,
          }),
        ],
      });
      final item = (await TrashService(LocalStorageRepository()).list()).single;
      expect(item.directory, isTrue);
      expect(item.size, 300);
      expect(item.count, 1);
      final saved = (await SharedPreferences.getInstance()).getStringList(
        TrashService.key,
      )!;
      expect(saved.single, contains('"directory":true'));
    });
  });

  group('comic page fitting', () {
    const screen = Size(400, 800);
    test('width fit fills the width; tall pages scroll down', () {
      final normal = comicPageLayout(
        const Size(1000, 1400),
        screen,
        ComicFitMode.width,
      );
      expect(normal.size, const Size(400, 560));
      expect(normal.scroll, isNull);
      final tall = comicPageLayout(
        const Size(1000, 3000),
        screen,
        ComicFitMode.width,
      );
      expect(tall.size, const Size(400, 1200));
      expect(tall.scroll, Axis.vertical);
    });

    test('height fit fills the height; wide pages scroll sideways', () {
      final layout = comicPageLayout(
        const Size(1000, 1400),
        screen,
        ComicFitMode.height,
      );
      expect(layout.size.height, 800);
      expect(layout.size.width, closeTo(571.4, .1));
      expect(layout.scroll, Axis.horizontal);
    });

    test('free fit shows the whole page', () {
      final layout = comicPageLayout(
        const Size(2000, 1000),
        screen,
        ComicFitMode.free,
      );
      expect(layout.size, const Size(400, 200));
      expect(layout.scroll, isNull);
    });
  });

  test('text is cut into paragraph blocks that give it back whole', () {
    final paragraphs = [for (var i = 0; i < 300; i++) 'Paragraphe $i. ' * 20];
    final text = paragraphs.join('\n\n');
    final blocks = textBlocks(text);
    expect(blocks.length, greaterThan(10));
    expect(blocks.join('\n\n'), text);
    for (final b in blocks) {
      expect(b.length, lessThan(2000 + 400));
    }
    // One huge paragraph is cut at its line ends.
    final huge = List.filled(2000, 'ligne').join('\n');
    expect(textBlocks(huge).length, greaterThan(1));
    expect(textBlocks(''), ['']);
  });

  group('video', () {
    test('resume point skips barely started and finished videos', () {
      const hour = Duration(hours: 1);
      expect(resumePoint(const Duration(seconds: 5), hour), isNull);
      expect(
        resumePoint(const Duration(minutes: 12), hour),
        const Duration(minutes: 12),
      );
      expect(resumePoint(hour - const Duration(seconds: 5), hour), isNull);
    });

    test(
      'positions are remembered per video and forgotten when done',
      () async {
        const hour = Duration(hours: 1);
        await VideoPositions.save('/v/a.mp4', const Duration(minutes: 3), hour);
        await VideoPositions.save('/v/b.mp4', const Duration(minutes: 9), hour);
        expect(
          await VideoPositions.load('/v/a.mp4'),
          const Duration(minutes: 3),
        );
        await VideoPositions.save('/v/a.mp4', hour, hour); // watched to the end
        expect(await VideoPositions.load('/v/a.mp4'), isNull);
        expect(
          await VideoPositions.load('/v/b.mp4'),
          const Duration(minutes: 9),
        );
        for (var i = 0; i < 120; i++) {
          await VideoPositions.save(
            '/v/$i.mp4',
            const Duration(minutes: 1),
            hour,
          );
        }
        expect(await VideoPositions.load('/v/b.mp4'), isNull, reason: 'oldest');
        expect(await VideoPositions.load('/v/119.mp4'), isNotNull);
      },
    );

    test('subtitles next to the video are found, exact name first', () {
      final video = '${root.path}/Film.mp4';
      File(video).writeAsStringSync('');
      for (final name in [
        'Film.en.srt',
        'Film.srt',
        'Film.fr.vtt',
        'Autre.srt',
      ]) {
        File('${root.path}/$name').writeAsStringSync('');
      }
      final found = findSubtitles(video);
      expect(found.map((f) => f.path.split('/').last), [
        'Film.srt',
        'Film.en.srt',
        'Film.fr.vtt',
      ]);
      expect(subtitleLabel(found[0], video), 'Sous-titres (SRT)');
      expect(subtitleLabel(found[2], video), 'fr (VTT)');
    });

    test('Latin-1 subtitles are read with their accents', () async {
      final file = File('${root.path}/old.srt')
        ..writeAsBytesSync(
          latin1.encode('1\n00:00:01,000 --> 00:00:02,000\nÇa été\n'),
        );
      final captions = (await loadSubtitles(file)).captions;
      expect(captions.single.text, 'Ça été');
      expect(captions.single.start, const Duration(seconds: 1));
    });

    test('speeds read the French way', () {
      expect(speedLabel(1), '1×');
      expect(speedLabel(1.5), '1,5×');
      expect(speedLabel(.25), '0,25×');
    });
  });
}
