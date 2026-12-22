import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_file/core/database/app_database.dart';

const _download = 'file:///sdcard/Download';
const _telegram = 'file:///sdcard/Download/Telegram';
const _scans = 'file:///sdcard/Scans';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> scanned(String uri, String root) => db.upsertScanned(
    uri: uri,
    name: uri.split('/').last,
    format: 'comic',
    rootUri: root,
  );
  Future<List<String>> shown() async =>
      [for (final i in await db.libraryItems()) i.uri]..sort();

  test('removing a folder takes its books out of the library', () async {
    await db.upsertScanRoot(_scans, 'Scans');
    await scanned('$_scans/a.cbz', _scans);
    await scanned('$_scans/b.cbz', _scans);
    await db.saveProgress('$_scans/a.cbz', '{}', .4);
    expect(await db.countRootItems(_scans), 2);

    expect(await db.removeScanRoot(_scans), 2);
    expect(await shown(), isEmpty);
    expect(await db.scanRoots(), isEmpty);
    // Hidden, not deleted: the progress is still there.
    expect((await db.progress('$_scans/a.cbz'))?.fraction, .4);
    expect(await db.continueReading(), isEmpty);
  });

  test('books still inside another library folder stay', () async {
    await db.upsertScanRoot(_download, 'Download');
    await db.upsertScanRoot(_telegram, 'Telegram');
    await scanned('$_telegram/a.cbz', _telegram);
    await scanned('$_download/b.cbz', _download);

    expect(await db.removeScanRoot(_telegram), 0);
    expect(await shown(), ['$_telegram/a.cbz', '$_download/b.cbz']);
    // Now counted under the folder that still holds it.
    expect(await db.countRootItems(_download), 2);
  });

  test('re-adding the folder or reopening a book brings it back', () async {
    await db.upsertScanRoot(_scans, 'Scans');
    await scanned('$_scans/a.cbz', _scans);
    await scanned('$_scans/b.cbz', _scans);
    await db.removeScanRoot(_scans);

    // Opened again from Files.
    await db.recordRecent(
      id: '$_scans/a.cbz',
      uri: '$_scans/a.cbz',
      name: 'a.cbz',
      format: 'comic',
    );
    expect(await shown(), ['$_scans/a.cbz']);

    // Folder added back: an unchanged book is adopted again by the scan.
    await db.upsertScanRoot(_scans, 'Scans');
    await db.adoptScanned('$_scans/b.cbz', _scans);
    expect(await shown(), ['$_scans/a.cbz', '$_scans/b.cbz']);
    expect(await db.countRootItems(_scans), 1);
  });
}
