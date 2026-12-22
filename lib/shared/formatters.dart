/// Human readable size, e.g. `12,3 Mo`.
String formatBytes(int? bytes) {
  if (bytes == null || bytes < 0) return 'Taille inconnue';
  if (bytes < 1024) return '$bytes o';
  // French decimal comma: « 7,5 Go ».
  String one(double v) => v.toStringAsFixed(1).replaceAll('.', ',');
  if (bytes < 1048576) return '${one(bytes / 1024)} Ko';
  if (bytes < 1073741824) return '${one(bytes / 1048576)} Mo';
  return '${one(bytes / 1073741824)} Go';
}

/// Title derived from a file name: extension removed, `_`/`-` turned into spaces.
String fallbackTitle(String name) {
  final dot = name.lastIndexOf('.');
  final value = (dot > 0 ? name.substring(0, dot) : name)
      // Telegram channel tags: « [@Manga_ScanVF] Punk Gun ».
      .replaceAll(RegExp(r'^\s*[\[(]@[^\])]*[\])]\s*'), '')
      .replaceAll('_', ' ')
      // « the-long-book » → « the long book », « 12 - Titre » kept.
      .replaceAll(RegExp(r'(?<=\S)-+(?=\S)'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  return value.isEmpty ? name : value;
}

/// « 1 élément », « 3 éléments »: [word] and [plural] (default: word + s).
String countOf(int n, String word, [String? plural]) =>
    '$n ${n > 1 ? (plural ?? '${word}s') : word}';

/// « 22/12/2026 à 12:30 ».
String formatDateTime(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.day)}/${two(d.month)}/${d.year} à ${two(d.hour)}:${two(d.minute)}';
}
