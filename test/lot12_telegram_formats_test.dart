import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_file/core/comics/comic_info.dart';
import 'package:nexa_file/core/formats/detected_format.dart';
import 'package:nexa_file/core/formats/format_detector.dart';
import 'package:nexa_file/shared/formatters.dart';

const _rar5 = [0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00];
const _zip = [0x50, 0x4b, 0x03, 0x04];
final _pages = [for (var i = 1; i <= 19; i++) '${'$i'.padLeft(3, '0')}.png'];

void main() {
  group('comics named after the wrong container', () {
    test('a RAR named .cbz is a RAR comic', () {
      final f = FormatDetector().detect(
        prefix: _rar5,
        fileName: '[@Manga_ScanVF] Punk Gun Chapitre 12.cbz',
      );
      expect(f.container, ContainerFormat.rar);
      expect(f.content, ContentKind.comic);
    });

    test('a ZIP named .cbr is a ZIP comic', () {
      final f = FormatDetector().detect(prefix: _zip, fileName: 'tome.cbr');
      expect(f.container, ContainerFormat.zip);
      expect(f.content, ContentKind.comic);
    });

    test('a plain .rar full of pages is a comic once listed', () {
      final f = FormatDetector().detect(
        prefix: _rar5,
        fileName: 'scan.rar',
        archiveEntries: [..._pages, 'ComicInfo.xml'],
      );
      expect(f.content, ContentKind.comic);
      expect(
        FormatDetector().detect(prefix: _rar5, fileName: 'backup.rar').content,
        ContentKind.archive,
      );
    });

    test('containerOf trusts the bytes, then the extension', () {
      expect(FormatDetector.containerOf(_rar5, 'x.cbz'), ContainerFormat.rar);
      expect(FormatDetector.containerOf(_zip, 'x.cbr'), ContainerFormat.zip);
      expect(
        FormatDetector.containerOf(const [], 'x.cb7'),
        ContainerFormat.sevenZip,
      );
      expect(
        FormatDetector.containerOf(const [], 'x.cbz'),
        ContainerFormat.zip,
      );
      expect(
        FormatDetector.containerOf(const [], 'x.txt'),
        ContainerFormat.none,
      );
    });
  });

  group('ComicInfo.xml', () {
    List<int> xml(String body) => utf8.encode(
      '<?xml version="1.0" encoding="UTF-8"?><ComicInfo>$body</ComicInfo>',
    );

    test('series and issue make the title', () {
      final info = ComicInfo.parse(
        xml(
          '<Title>#206 - Histoire 206: “Shinigami”</Title>'
          '<Series>Akane-banashi</Series><Number>206</Number>'
          '<Writer>Yuki Suenaga, Takamasa Moue</Writer>',
        ),
      )!;
      expect(info.displayTitle, 'Akane-banashi #206');
      expect(info.writer, 'Yuki Suenaga, Takamasa Moue');
    });

    test('the issue title without a series, nothing when empty or broken', () {
      expect(
        ComicInfo.parse(xml('<Title>One shot</Title>'))!.displayTitle,
        'One shot',
      );
      expect(
        ComicInfo.parse(xml('<Series>Naruto</Series>'))!.displayTitle,
        'Naruto',
      );
      expect(ComicInfo.parse(xml('<Writer>X</Writer>')), isNull);
      expect(ComicInfo.parse(utf8.encode('<ComicInfo><Series>')), isNull);
    });
  });

  test('titles from file names drop channel tags and keep « - »', () {
    expect(
      fallbackTitle(
        '[@Manga_ScanVF] Punk Gun Chapitre 12 - Coucher de soleil.cbz',
      ),
      'Punk Gun Chapitre 12 - Coucher de soleil',
    );
    expect(fallbackTitle('the_long-book.epub'), 'the long book');
    expect(fallbackTitle('(@channel) Mon livre.epub'), 'Mon livre');
    expect(fallbackTitle('[Tome 1] Mon livre.epub'), '[Tome 1] Mon livre');
    expect(fallbackTitle('[@x].cbz'), '[@x].cbz');
  });
}
