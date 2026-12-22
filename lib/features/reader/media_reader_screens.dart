import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player/video_player.dart';
import '../../app/theme/design_tokens.dart';
import '../../core/readers/media_adapters.dart';
import '../player/audio_player_controller.dart';
import '../player/video_support.dart';
import 'reader_kit.dart';

export '../player/audio_player_controller.dart'
    show MediaTrack, formatMediaTime;

/// A video of the playlist: its file and the name shown.
typedef VideoItem = ({String path, String name});

/// Seek bar + elapsed / total time. Dragging previews the time and seeks
/// once released: seeking at every step makes the decoder stutter.
class _ProgressBar extends StatefulWidget {
  const _ProgressBar({required this.controller});
  final VideoPlayerController controller;
  @override
  State<_ProgressBar> createState() => _ProgressBarState();
}

class _ProgressBarState extends State<_ProgressBar> {
  double? dragging;
  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: widget.controller,
    builder: (context, value, _) {
      final total = value.duration.inMilliseconds;
      final position = (dragging ?? value.position.inMilliseconds.toDouble())
          .clamp(0, total == 0 ? 1 : total)
          .toDouble();
      const style = TextStyle(
        color: ReaderColors.text,
        fontSize: 12,
        fontFeatures: [FontFeature.tabularFigures()],
      );
      return Row(
        children: [
          const SizedBox(width: 8),
          Text(
            formatMediaTime(Duration(milliseconds: position.round())),
            style: style,
          ),
          Expanded(
            child: Slider(
              value: total == 0 ? 0 : position,
              max: total == 0 ? 1 : total.toDouble(),
              onChanged: total == 0
                  ? null
                  : (v) => setState(() => dragging = v),
              onChangeEnd: total == 0
                  ? null
                  : (v) {
                      widget.controller.seekTo(
                        Duration(milliseconds: v.round()),
                      );
                      setState(() => dragging = null);
                    },
            ),
          ),
          Text(formatMediaTime(value.duration), style: style),
          const SizedBox(width: 8),
        ],
      );
    },
  );
}

enum _Drag { brightness, volume, seek }

class VideoReaderScreen extends StatefulWidget {
  const VideoReaderScreen({
    super.key,
    required this.session,
    required this.title,
    this.playlist = const [],
    this.initialIndex = 0,
    this.onOpenExternal,
  });
  final MediaReaderSession session;
  final String title;

  /// The videos of the folder it was opened from, for previous / next.
  final List<VideoItem> playlist;
  final int initialIndex;

  /// Hands a file to another app when it cannot be played here.
  final ValueChanged<String>? onOpenExternal;
  @override
  State<VideoReaderScreen> createState() => _VideoReaderScreenState();
}

class _VideoReaderScreenState extends State<VideoReaderScreen> {
  VideoPlayerController? controller;
  late final List<VideoItem> items = widget.playlist.isEmpty
      ? [
          (
            path: Uri.parse(widget.session.source.id).toFilePath(),
            name: widget.title,
          ),
        ]
      : widget.playlist;
  late int index = widget.initialIndex.clamp(0, items.length - 1);
  VideoItem get item => items[index];

  bool controls = true, fullscreen = false, locked = false;
  Object? error;
  Timer? hideTimer, saveTimer, hintTimer;

  // Options, kept between videos and sessions.
  double speed = 1;
  bool looping = false, autoNext = true;
  VideoFit fit = VideoFit.contain;
  double subtitleScale = 1;
  ReaderOrientation orientation = ReaderOrientation.auto;

  List<File> subtitles = const [];
  File? subtitle;

  /// Long press plays at 2× until released.
  bool boosted = false;

  // Swipe gestures: what is being changed and its current value.
  _Drag? drag;
  double dragValue = 0;
  Duration seekFrom = Duration.zero;
  double? brightness;
  int volume = 0, maxVolume = 15;

  /// Short feedback shown in the middle (« + 10 s », « 1,5× »…).
  String? hint;
  bool wasPlaying = false;

  /// Some devices (seen on Huawei) cannot decode into Flutter's texture
  /// surface ("MediaCodecVideoRenderer error") but play fine in a native
  /// SurfaceView: on failure we retry once with a platform view.
  bool _platformView = false;

  @override
  void initState() {
    super.initState();
    _restoreOptions().then((_) => _load(index));
    DisplayControls.brightness().then((v) => brightness = v);
    DisplayControls.volume().then((v) {
      if (v != null) {
        volume = v.$1;
        maxVolume = v.$2;
      }
    });
  }

  Future<void> _restoreOptions() async {
    final prefs = await SharedPreferences.getInstance();
    speed = prefs.getDouble('video.speed') ?? 1;
    looping = prefs.getBool('video.loop') ?? false;
    autoNext = prefs.getBool('video.autoNext') ?? true;
    fit = VideoFit.values.asNameMap()[prefs.getString('video.fit')] ?? fit;
    subtitleScale = prefs.getDouble('video.subtitleScale') ?? 1;
    orientation =
        ReaderOrientation.values.asNameMap()[prefs.getString(
          'video.orientation',
        )] ??
        ReaderOrientation.auto;
    if (orientation != ReaderOrientation.auto) {
      unawaited(applyReaderOrientation(orientation));
    }
  }

  Future<void> _saveOptions() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('video.speed', speed);
    await prefs.setBool('video.loop', looping);
    await prefs.setBool('video.autoNext', autoNext);
    await prefs.setString('video.fit', fit.name);
    await prefs.setDouble('video.subtitleScale', subtitleScale);
    await prefs.setString('video.orientation', orientation.name);
  }

  /// Plays video [i] of the playlist, where it was left last time.
  Future<void> _load(int i) async {
    final old = controller;
    if (old != null) {
      old.removeListener(_changed);
      await _savePosition(old, items[index].path);
      await old.dispose();
    }
    if (!mounted) return;
    setState(() {
      index = i;
      controller = null;
      error = null;
      subtitles = findSubtitles(item.path);
      subtitle = subtitles.firstOrNull;
    });
    final next = VideoPlayerController.file(
      File(item.path),
      viewType: _platformView
          ? VideoViewType.platformView
          : VideoViewType.textureView,
      closedCaptionFile: subtitle == null ? null : loadSubtitles(subtitle!),
    );
    controller = next..addListener(_changed);
    try {
      await next.initialize();
    } catch (e) {
      _failed(e);
      return;
    }
    if (!mounted || controller != next) return;
    await next.setPlaybackSpeed(speed);
    await next.setLooping(looping);
    final saved = await VideoPositions.load(item.path);
    final resume = saved == null
        ? null
        : resumePoint(saved, next.value.duration);
    if (resume != null) {
      await next.seekTo(resume);
      _showHint('Reprise à ${formatMediaTime(resume)}');
    }
    await next.play();
    setState(() {});
    _scheduleHide();
    saveTimer?.cancel();
    saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      final c = controller;
      if (c != null && c.value.isPlaying) _savePosition(c, item.path);
    });
  }

  Future<void> _savePosition(VideoPlayerController c, String path) async {
    if (!c.value.isInitialized) return;
    await VideoPositions.save(path, c.value.position, c.value.duration);
  }

  bool _playing = false, _ended = false;
  void _changed() {
    final value = controller?.value;
    if (value == null) return;
    if (value.hasError && error == null) {
      _failed(value.errorDescription ?? 'Erreur du décodeur vidéo');
      return;
    }
    // The screen stays on while a video plays, and only then.
    if (value.isPlaying != _playing) {
      _playing = value.isPlaying;
      DisplayControls.keepScreenOn(_playing);
    }
    final ended =
        value.isInitialized &&
        !value.isLooping &&
        value.duration > Duration.zero &&
        value.position >= value.duration - const Duration(milliseconds: 300) &&
        !value.isPlaying;
    if (ended && !_ended) {
      _ended = true;
      VideoPositions.save(item.path, value.duration, value.duration);
      if (autoNext && index + 1 < items.length) {
        _showHint('Vidéo suivante');
        _load(index + 1);
      } else if (mounted) {
        setState(() => controls = true);
      }
    } else if (!ended) {
      _ended = false;
    }
  }

  void _failed(Object e) {
    if (!mounted) return;
    if (!_platformView) {
      _platformView = true;
      _load(index);
      return;
    }
    setState(() => error = e);
  }

  void _scheduleHide() {
    hideTimer?.cancel();
    hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && (controller?.value.isPlaying ?? false)) {
        setState(() => controls = false);
      }
    });
  }

  void _showHint(String text) {
    hintTimer?.cancel();
    if (mounted) setState(() => hint = text);
    hintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => hint = null);
    });
  }

  void _toggleControls() {
    setState(() => controls = !controls);
    if (controls) _scheduleHide();
  }

  void _togglePlay() {
    final c = controller;
    if (c == null) return;
    final v = c.value;
    if (v.isPlaying) {
      c.pause();
    } else {
      // The decoder often stops a few frames short of the duration, where
      // play() alone would not start again.
      if (v.duration > Duration.zero &&
          v.position >= v.duration - const Duration(milliseconds: 500)) {
        c.seekTo(Duration.zero);
      }
      c.play();
    }
    _scheduleHide();
  }

  void _seekBy(int seconds) {
    final c = controller;
    if (c == null) return;
    c.seekTo(c.value.position + Duration(seconds: seconds));
    _showHint(seconds < 0 ? '− ${-seconds} s' : '+ $seconds s');
    _scheduleHide();
  }

  Future<void> _toggleFullscreen() async {
    fullscreen = !fullscreen;
    if (fullscreen) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      // Vertical videos stay in portrait; only wide ones rotate.
      final wide = (controller?.value.aspectRatio ?? 1) >= 1;
      if (orientation == ReaderOrientation.auto) {
        await SystemChrome.setPreferredOrientations(
          wide
              ? const [
                  DeviceOrientation.landscapeLeft,
                  DeviceOrientation.landscapeRight,
                ]
              : const [DeviceOrientation.portraitUp],
        );
      }
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await applyReaderOrientation(orientation);
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    hideTimer?.cancel();
    saveTimer?.cancel();
    hintTimer?.cancel();
    final c = controller;
    if (c != null) {
      c.removeListener(_changed);
      _savePosition(c, item.path).whenComplete(c.dispose);
    }
    DisplayControls.keepScreenOn(false);
    DisplayControls.setBrightness(null);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    releaseReaderOrientation();
    widget.session.dispose();
    super.dispose();
  }

  // Gestures: vertical swipes on the left change the brightness, on the
  // right the volume; horizontal swipes seek; long press plays at 2×.

  void _dragStart(DragStartDetails d, bool vertical) {
    final c = controller;
    if (locked || c == null || !c.value.isInitialized) return;
    if (!vertical) {
      drag = _Drag.seek;
      seekFrom = c.value.position;
      dragValue = 0;
      return;
    }
    final left = d.localPosition.dx < MediaQuery.sizeOf(context).width / 2;
    drag = left ? _Drag.brightness : _Drag.volume;
    dragValue = left ? (brightness ?? .5) : volume / maxVolume;
  }

  void _dragUpdate(DragUpdateDetails d) {
    final size = MediaQuery.sizeOf(context);
    switch (drag) {
      case _Drag.brightness:
        dragValue = (dragValue - d.delta.dy / (size.height * .6)).clamp(0, 1);
        brightness = dragValue;
        DisplayControls.setBrightness(dragValue);
        _showHint('Luminosité ${(dragValue * 100).round()} %');
      case _Drag.volume:
        dragValue = (dragValue - d.delta.dy / (size.height * .6)).clamp(0, 1);
        final level = (dragValue * maxVolume).round();
        if (level != volume) {
          volume = level;
          DisplayControls.setVolume(level);
        }
        _showHint('Volume ${(dragValue * 100).round()} %');
      case _Drag.seek:
        // A full swipe across the screen moves about 90 seconds.
        dragValue += d.delta.dx / size.width * 90;
        final target = _seekTarget;
        final delta = dragValue.round();
        _showHint(
          '${formatMediaTime(target)}  (${delta >= 0 ? '+' : '−'}${delta.abs()} s)',
        );
      case null:
        break;
    }
  }

  Duration get _seekTarget {
    final total = controller?.value.duration ?? Duration.zero;
    final ms = (seekFrom.inMilliseconds + dragValue * 1000).round();
    return Duration(milliseconds: ms.clamp(0, total.inMilliseconds));
  }

  void _dragEnd(DragEndDetails _) {
    if (drag == _Drag.seek) controller?.seekTo(_seekTarget);
    drag = null;
  }

  void _boost(bool on) {
    final c = controller;
    if (locked || c == null || !c.value.isPlaying && on) return;
    boosted = on;
    c.setPlaybackSpeed(on ? 2 : speed);
    setState(() => hint = on ? '2× ▸▸' : null);
  }

  /// Double tap on the left / right half seeks 10 s back / forward.
  void _doubleTapSeek(TapDownDetails d) {
    if (locked) return;
    final width = MediaQuery.sizeOf(context).width;
    _seekBy(d.localPosition.dx < width / 2 ? -10 : 10);
  }

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final ready = c != null && c.value.isInitialized;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleControls,
        onDoubleTapDown: ready ? _doubleTapSeek : null,
        onDoubleTap: ready ? () {} : null,
        onLongPressStart: ready ? (_) => _boost(true) : null,
        onLongPressEnd: ready ? (_) => _boost(false) : null,
        onVerticalDragStart: ready ? (d) => _dragStart(d, true) : null,
        onVerticalDragUpdate: ready ? _dragUpdate : null,
        onVerticalDragEnd: ready ? _dragEnd : null,
        onHorizontalDragStart: ready ? (d) => _dragStart(d, false) : null,
        onHorizontalDragUpdate: ready ? _dragUpdate : null,
        onHorizontalDragEnd: ready ? _dragEnd : null,
        child: Stack(
          children: [
            Positioned.fill(
              child: error != null
                  ? Center(child: _errorView())
                  : ready
                  ? _picture(c)
                  : const Center(
                      child: CircularProgressIndicator(color: Colors.white54),
                    ),
            ),
            if (ready && subtitle != null)
              Positioned(
                left: 24,
                right: 24,
                bottom: controls ? 150 : 36,
                child: ValueListenableBuilder(
                  valueListenable: c,
                  builder: (_, value, _) => ClosedCaption(
                    text: value.caption.text,
                    textStyle: TextStyle(
                      fontSize: 17 * subtitleScale,
                      color: Colors.white,
                      height: 1.3,
                    ),
                  ),
                ),
              ),
            // Above the play button, which it would hide.
            if (hint != null)
              Align(
                alignment: const Alignment(0, -.45),
                child: IgnorePointer(
                  child: ReaderGlass(
                    radius: 24,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 10,
                    ),
                    child: Text(
                      hint!,
                      style: const TextStyle(
                        color: ReaderColors.text,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            if (error == null && locked)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: ReaderFade(visible: controls, child: _unlockButton()),
              )
            else if (error == null)
              Positioned.fill(
                child: ReaderFade(visible: controls, child: _overlay(ready)),
              ),
            if (error != null)
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: ReaderTopBar(title: item.name),
              ),
          ],
        ),
      ),
    );
  }

  Widget _picture(VideoPlayerController c) {
    final video = VideoPlayer(c);
    return switch (fit) {
      VideoFit.contain => Center(
        child: AspectRatio(aspectRatio: c.value.aspectRatio, child: video),
      ),
      VideoFit.cover => ClipRect(
        child: FittedBox(
          fit: BoxFit.cover,
          child: SizedBox(
            width: c.value.size.width,
            height: c.value.size.height,
            child: video,
          ),
        ),
      ),
      VideoFit.fill => SizedBox.expand(child: video),
    };
  }

  Widget _unlockButton() => SafeArea(
    minimum: const EdgeInsets.all(24),
    child: Center(
      child: FilledButton.tonalIcon(
        onPressed: () {
          setState(() => locked = false);
          _scheduleHide();
        },
        icon: const Icon(Icons.lock_open_rounded),
        label: const Text('Déverrouiller'),
      ),
    ),
  );

  Widget _errorView() => Padding(
    padding: const EdgeInsets.all(32),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.videocam_off_rounded, color: Colors.white54, size: 56),
        const SizedBox(height: 16),
        const Text(
          'Cette vidéo ne peut pas être lue ici',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _errorText(error!),
          textAlign: TextAlign.center,
          maxLines: 4,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white60, fontSize: 13),
        ),
        if (widget.onOpenExternal != null) ...[
          const SizedBox(height: 24),
          FilledButton.icon(
            onPressed: () => widget.onOpenExternal!(item.path),
            icon: const Icon(Icons.open_in_new_rounded),
            label: const Text('Ouvrir avec une autre app'),
          ),
        ],
        if (index + 1 < items.length) ...[
          const SizedBox(height: 12),
          TextButton.icon(
            onPressed: () {
              _platformView = false;
              _load(index + 1);
            },
            icon: const Icon(Icons.skip_next_rounded),
            label: const Text('Vidéo suivante'),
          ),
        ],
      ],
    ),
  );

  /// Short, readable reason (codec, missing file…) for bug reports.
  String _errorText(Object e) {
    final text = e is PlatformException ? (e.message ?? e.code) : e.toString();
    return text.replaceFirst(RegExp(r'^\w+Exception: '), '');
  }

  Widget _overlay(bool ready) {
    final c = controller;
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x99000000), Colors.transparent, Color(0x99000000)],
          stops: [0, .5, 1],
        ),
      ),
      child: Column(
        children: [
          ReaderTopBar(
            title: item.name,
            subtitle: items.length > 1
                ? 'Vidéo ${index + 1} sur ${items.length}'
                : null,
            actions: [
              if (subtitles.isNotEmpty)
                IconButton(
                  tooltip: 'Sous-titres',
                  onPressed: _subtitleSheet,
                  icon: Icon(
                    subtitle == null
                        ? Icons.closed_caption_off_outlined
                        : Icons.closed_caption_rounded,
                  ),
                ),
              IconButton(
                tooltip: 'Options de lecture',
                onPressed: ready ? _options : null,
                icon: const Icon(Icons.tune_rounded),
              ),
            ],
          ),
          const Spacer(),
          if (ready)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: 'Vidéo précédente',
                  color: Colors.white,
                  iconSize: 32,
                  onPressed: index > 0 ? () => _load(index - 1) : null,
                  icon: const Icon(Icons.skip_previous_rounded),
                ),
                IconButton(
                  tooltip: 'Reculer de 10 s',
                  color: Colors.white,
                  iconSize: 36,
                  onPressed: () => _seekBy(-10),
                  icon: const Icon(Icons.replay_10_rounded),
                ),
                const SizedBox(width: 12),
                ValueListenableBuilder(
                  valueListenable: c!,
                  builder: (context, value, _) => SizedBox.square(
                    dimension: 72,
                    child: Material(
                      color: Colors.white,
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: _togglePlay,
                        child: Icon(
                          value.isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          size: 42,
                          color: Colors.black,
                          semanticLabel: value.isPlaying ? 'Pause' : 'Lecture',
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                IconButton(
                  tooltip: 'Avancer de 10 s',
                  color: Colors.white,
                  iconSize: 36,
                  onPressed: () => _seekBy(10),
                  icon: const Icon(Icons.forward_10_rounded),
                ),
                IconButton(
                  tooltip: 'Vidéo suivante',
                  color: Colors.white,
                  iconSize: 32,
                  onPressed: index + 1 < items.length
                      ? () => _load(index + 1)
                      : null,
                  icon: const Icon(Icons.skip_next_rounded),
                ),
              ],
            ),
          const Spacer(),
          if (ready)
            SafeArea(
              top: false,
              minimum: const EdgeInsets.fromLTRB(12, 0, 12, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ReaderGlass(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: _ProgressBar(controller: c!),
                  ),
                  const SizedBox(height: 8),
                  ReaderGlass(
                    radius: AppRadius.pill,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      children: [
                        IconButton(
                          tooltip: 'Verrouiller l’écran',
                          onPressed: () => setState(() {
                            locked = true;
                            controls = false;
                          }),
                          icon: const Icon(Icons.lock_outline_rounded),
                        ),
                        TextButton(
                          onPressed: _cycleSpeed,
                          style: TextButton.styleFrom(
                            foregroundColor: ReaderColors.text,
                          ),
                          child: Text(speedLabel(speed)),
                        ),
                        IconButton(
                          tooltip: 'Répéter : ${looping ? 'oui' : 'non'}',
                          onPressed: () => _setLooping(!looping),
                          icon: Icon(
                            looping
                                ? Icons.repeat_one_on_rounded
                                : Icons.repeat_one_rounded,
                          ),
                        ),
                        const Spacer(),
                        IconButton(
                          tooltip: 'Affichage : ${videoFitLabel(fit)}',
                          onPressed: _cycleFit,
                          icon: Icon(switch (fit) {
                            VideoFit.contain => Icons.fit_screen_rounded,
                            VideoFit.cover => Icons.crop_free_rounded,
                            VideoFit.fill => Icons.aspect_ratio_rounded,
                          }),
                        ),
                        IconButton(
                          tooltip: fullscreen
                              ? 'Quitter le plein écran'
                              : 'Plein écran',
                          onPressed: _toggleFullscreen,
                          icon: Icon(
                            fullscreen
                                ? Icons.fullscreen_exit_rounded
                                : Icons.fullscreen_rounded,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  void _setSpeed(double value) {
    setState(() => speed = value);
    if (!boosted) controller?.setPlaybackSpeed(value);
    _showHint(speedLabel(value));
    _saveOptions();
  }

  void _cycleSpeed() {
    const quick = [1.0, 1.25, 1.5, 2.0, 0.75];
    final at = quick.indexOf(speed);
    _setSpeed(quick[(at + 1) % quick.length]);
    _scheduleHide();
  }

  void _setLooping(bool value) {
    setState(() => looping = value);
    controller?.setLooping(value);
    _showHint(value ? 'Répétition activée' : 'Répétition désactivée');
    _saveOptions();
  }

  void _cycleFit() {
    final next = VideoFit.values[(fit.index + 1) % VideoFit.values.length];
    setState(() => fit = next);
    _showHint(videoFitLabel(next));
    _saveOptions();
    _scheduleHide();
  }

  Future<void> _selectSubtitle(File? file) async {
    setState(() => subtitle = file);
    await controller?.setClosedCaptionFile(
      file == null ? null : loadSubtitles(file),
    );
  }

  void _subtitleSheet() {
    hideTimer?.cancel();
    showModalBottomSheet<void>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Sous-titres', style: Theme.of(c).textTheme.titleLarge),
                const SizedBox(height: 8),
                RadioGroup<String>(
                  groupValue: subtitle?.path ?? '',
                  onChanged: (v) {
                    final file = subtitles
                        .where((f) => f.path == v)
                        .firstOrNull;
                    _selectSubtitle(file);
                    setSheet(() {});
                  },
                  child: Column(
                    children: [
                      const RadioListTile<String>(
                        value: '',
                        title: Text('Désactivés'),
                        contentPadding: EdgeInsets.zero,
                      ),
                      for (final f in subtitles)
                        RadioListTile<String>(
                          value: f.path,
                          title: Text(subtitleLabel(f, item.path)),
                          subtitle: Text(p.basename(f.path)),
                          contentPadding: EdgeInsets.zero,
                        ),
                    ],
                  ),
                ),
                const SheetLabel('Taille du texte'),
                Slider(
                  value: subtitleScale,
                  min: .7,
                  max: 2,
                  divisions: 13,
                  label: '${(subtitleScale * 100).round()} %',
                  onChanged: (v) {
                    setSheet(() {});
                    setState(() => subtitleScale = v);
                  },
                  onChangeEnd: (_) => _saveOptions(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _options() {
    hideTimer?.cancel();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(
        builder: (c, setSheet) {
          void update(VoidCallback change) {
            change();
            setSheet(() {});
          }

          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Options de lecture',
                    style: Theme.of(c).textTheme.titleLarge,
                  ),
                  const SheetLabel('Vitesse'),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final v in videoSpeeds)
                        ChoiceChip(
                          label: Text(speedLabel(v)),
                          selected: speed == v,
                          onSelected: (_) => update(() => _setSpeed(v)),
                        ),
                    ],
                  ),
                  const SheetLabel('Affichage de l’image'),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<VideoFit>(
                      showSelectedIcon: false,
                      segments: [
                        for (final v in VideoFit.values)
                          ButtonSegment(
                            value: v,
                            label: Text(
                              v == VideoFit.cover
                                  ? 'Remplir'
                                  : videoFitLabel(v),
                            ),
                          ),
                      ],
                      selected: {fit},
                      onSelectionChanged: (v) => update(() {
                        setState(() => fit = v.first);
                        _saveOptions();
                      }),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    value: looping,
                    title: const Text('Répéter la vidéo'),
                    onChanged: (v) => update(() => _setLooping(v)),
                  ),
                  SwitchListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    value: autoNext,
                    title: const Text('Enchaîner la vidéo suivante'),
                    subtitle: const Text('Dans le même dossier'),
                    onChanged: (v) => update(() {
                      setState(() => autoNext = v);
                      _saveOptions();
                    }),
                  ),
                  const SheetLabel('Orientation de l’écran'),
                  OrientationPicker(
                    value: orientation,
                    onChanged: (v) => update(() {
                      setState(() => orientation = v);
                      applyReaderOrientation(v);
                      _saveOptions();
                    }),
                  ),
                  const SheetLabel('Gestes'),
                  const _GestureHelp(),
                  if (widget.onOpenExternal != null) ...[
                    const SizedBox(height: 8),
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      leading: const Icon(Icons.open_in_new_rounded),
                      title: const Text('Ouvrir avec une autre app'),
                      onTap: () {
                        Navigator.pop(c);
                        controller?.pause();
                        widget.onOpenExternal!(item.path);
                      },
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    ).whenComplete(_scheduleHide);
  }
}

/// Reminder of the swipe gestures, shown in the options.
class _GestureHelp extends StatelessWidget {
  const _GestureHelp();
  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium;
    Widget line(IconData icon, String text) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
      child: Row(
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: style)),
        ],
      ),
    );
    return Column(
      children: [
        line(Icons.brightness_6_rounded, 'Glisser à gauche : luminosité'),
        line(Icons.volume_up_rounded, 'Glisser à droite : volume'),
        line(Icons.swap_horiz_rounded, 'Glisser de côté : avancer / reculer'),
        line(Icons.touch_app_rounded, 'Double tap : ± 10 secondes'),
        line(Icons.fast_forward_rounded, 'Appui long : lecture à 2×'),
      ],
    );
  }
}
