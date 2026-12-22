import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';

/// How the picture fills the screen.
enum VideoFit { contain, cover, fill }

String videoFitLabel(VideoFit fit) => switch (fit) {
  VideoFit.contain => 'Ajuster',
  VideoFit.cover => 'Remplir (rogner)',
  VideoFit.fill => 'Étirer',
};

/// Playback speeds offered, slow motion to double speed.
const videoSpeeds = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0];

String speedLabel(double speed) =>
    '${speed.toString().replaceAll(RegExp(r'\.0$'), '').replaceAll('.', ',')}×';

/// Where to start again a video stopped at [position] of [duration]: null
/// to start from the beginning (barely started, or as good as finished).
Duration? resumePoint(Duration position, Duration duration) {
  if (position < const Duration(seconds: 10)) return null;
  if (duration > Duration.zero &&
      duration - position < const Duration(seconds: 15)) {
    return null;
  }
  return position;
}

/// Last positions of the videos watched, by path (the 100 most recent).
abstract final class VideoPositions {
  static const _key = 'video.positions';
  static const _limit = 100;

  static Future<Map<String, int>> _read(SharedPreferences prefs) async {
    try {
      final raw = prefs.getString(_key);
      if (raw == null) return {};
      return (jsonDecode(raw) as Map).map(
        (k, v) => MapEntry(k as String, (v as num).toInt()),
      );
    } catch (_) {
      return {};
    }
  }

  static Future<Duration?> load(String path) async {
    final ms = (await _read(await SharedPreferences.getInstance()))[path];
    return ms == null ? null : Duration(milliseconds: ms);
  }

  /// Remembers [position], or forgets the video when it was finished.
  static Future<void> save(
    String path,
    Duration position,
    Duration duration,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final all = await _read(prefs)
      ..remove(path);
    final keep = resumePoint(position, duration);
    if (keep != null) all[path] = keep.inMilliseconds;
    // Insertion order is age: drop the oldest beyond the limit.
    final kept = Map.fromEntries(
      all.entries.skip((all.length - _limit).clamp(0, all.length)),
    );
    await prefs.setString(_key, jsonEncode(kept));
  }
}

/// Subtitle files next to [videoPath] whose name starts like the video's:
/// « film.srt », « film.fr.srt », « film.en.vtt »… best match first.
List<File> findSubtitles(String videoPath) {
  final dir = Directory(p.dirname(videoPath));
  final base = p.basenameWithoutExtension(videoPath).toLowerCase();
  final found = <File>[];
  try {
    for (final e in dir.listSync(followLinks: false)) {
      if (e is! File) continue;
      final name = p.basename(e.path).toLowerCase();
      final ext = p.extension(name);
      if ((ext == '.srt' || ext == '.vtt') && name.startsWith(base)) {
        found.add(e);
      }
    }
  } catch (_) {}
  int exact(File f) =>
      p.basenameWithoutExtension(f.path).toLowerCase() == base ? 0 : 1;
  found.sort((a, b) {
    final c = exact(a).compareTo(exact(b));
    return c != 0 ? c : a.path.compareTo(b.path);
  });
  return found;
}

/// Subtitle language or variant from its file name: « film.fr.srt » → fr.
String subtitleLabel(File file, String videoPath) {
  final base = p.basenameWithoutExtension(videoPath);
  final name = p.basenameWithoutExtension(file.path);
  final rest = name.length > base.length
      ? name.substring(base.length).replaceAll(RegExp(r'^[ ._-]+'), '')
      : '';
  final kind = p.extension(file.path).substring(1).toUpperCase();
  return rest.isEmpty ? 'Sous-titres ($kind)' : '$rest ($kind)';
}

/// Parses an SRT or WebVTT file; text in UTF-8, or Latin-1 as many old
/// subtitle files are.
Future<ClosedCaptionFile> loadSubtitles(File file) async {
  final bytes = await file.readAsBytes();
  String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    text = latin1.decode(bytes);
  }
  text = text.replaceAll('\r\n', '\n').replaceFirst('\uFEFF', '');
  return p.extension(file.path).toLowerCase() == '.vtt'
      ? WebVTTCaptionFile(text)
      : SubRipCaptionFile(text);
}

/// Window brightness, media volume and keep-screen-on (Android).
abstract final class DisplayControls {
  static const _channel = MethodChannel('nexa_file/display');

  static Future<void> keepScreenOn(bool on) =>
      _channel.invokeMethod('keepScreenOn', on).catchError((_) => null);

  /// 0–1, or null when the window follows the system setting.
  static Future<double?> brightness() async {
    try {
      final v = await _channel.invokeMethod<double>('brightness');
      return v == null || v < 0 ? null : v;
    } catch (_) {
      return null;
    }
  }

  /// [value] 0–1, or null to follow the system setting again.
  static Future<void> setBrightness(double? value) => _channel
      .invokeMethod('setBrightness', value ?? -1.0)
      .catchError((_) => null);

  static Future<(int, int)?> volume() async {
    try {
      final m = await _channel.invokeMapMethod<String, int>('volume');
      if (m == null) return null;
      return (m['current'] ?? 0, m['max'] ?? 15);
    } catch (_) {
      return null;
    }
  }

  static Future<void> setVolume(int value) =>
      _channel.invokeMethod('setVolume', value).catchError((_) => null);
}
