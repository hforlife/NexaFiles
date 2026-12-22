import 'dart:convert';
import 'package:xml/xml.dart';

/// The ComicInfo.xml that comic tools (ComicRack, Mihon, Kavita…) put in
/// an archive: the series and issue, rather than the file name.
class ComicInfo {
  const ComicInfo({this.title, this.series, this.number, this.writer});
  final String? title, series, number, writer;

  /// « Akane-banashi #206 », else the issue title.
  String? get displayTitle {
    if (series != null) return number == null ? series : '$series #$number';
    return title;
  }

  /// Null when the XML is unreadable or says nothing useful.
  static ComicInfo? parse(List<int> bytes) {
    try {
      final root = XmlDocument.parse(
        utf8.decode(bytes, allowMalformed: true),
      ).rootElement;
      String? field(String name) {
        final value = root.getElement(name)?.innerText.trim();
        return value == null || value.isEmpty ? null : value;
      }

      final info = ComicInfo(
        title: field('Title'),
        series: field('Series'),
        number: field('Number'),
        writer: field('Writer'),
      );
      return info.displayTitle == null ? null : info;
    } catch (_) {
      return null;
    }
  }
}
