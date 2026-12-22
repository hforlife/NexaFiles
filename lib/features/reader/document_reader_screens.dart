import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../shared/widgets/text_prompt.dart';
import 'reader_kit.dart';
import 'package:flutter/services.dart';
import '../../core/database/app_database.dart';
import '../../core/readers/document_adapters.dart';
import '../../core/storage/storage_entry.dart';
import '../../core/storage/storage_repository.dart';

export 'epub_reader_screen.dart';
export 'pdf_reader_screen.dart';

/// Splits [text] at blank lines into blocks of about [target] characters,
/// keeping paragraphs whole (a single huge paragraph is cut at line ends).
/// Joining the blocks with a blank line gives the text back.
List<String> textBlocks(String text, {int target = 2000}) {
  final blocks = <String>[];
  final current = StringBuffer();
  void flush() {
    if (current.isEmpty) return;
    blocks.add(current.toString());
    current.clear();
  }

  for (final paragraph in text.split(RegExp(r'\n[ \t]*\n'))) {
    if (paragraph.length > target * 2) {
      flush();
      final lines = paragraph.split('\n');
      for (final line in lines) {
        if (current.isNotEmpty) current.write('\n');
        current.write(line);
        if (current.length >= target) flush();
      }
      flush();
      continue;
    }
    if (current.isNotEmpty) current.write('\n\n');
    current.write(paragraph);
    if (current.length >= target) flush();
  }
  flush();
  return blocks.isEmpty ? [''] : blocks;
}

class TextReaderScreen extends StatefulWidget {
  const TextReaderScreen({
    super.key,
    required this.session,
    required this.database,
    required this.itemId,
    required this.title,
    this.file,
  });
  final TextReaderSession session;
  final AppDatabase database;
  final String itemId, title;

  /// Local file behind the text; editing is offered when it is set.
  final File? file;
  @override
  State<TextReaderScreen> createState() => _TextReaderScreenState();
}

class _TextReaderScreenState extends State<TextReaderScreen> {
  /// Above this size the editor would be sluggish: reading only.
  static const _editLimit = 2 * 1024 * 1024;
  final scroll = ScrollController();
  late final editor = TextEditingController(text: widget.session.text);
  late String text = widget.session.text;
  double size = 17;
  bool dark = false, editing = false, saving = false;
  Timer? saveTimer;
  static const _sizeKey = 'text.fontSize', _darkKey = 'text.dark';

  /// The text cut into blocks of paragraphs: a list builds only what is on
  /// screen, where one huge paragraph laid out the whole file at once (very
  /// slow on long books, and again at each size change).
  late List<String> blocks = textBlocks(_render(text));

  bool get dirty => editing && editor.text != text;
  bool get canEdit => widget.file != null && text.length <= _editLimit;

  @override
  void initState() {
    super.initState();
    SharedPreferences.getInstance().then((p) {
      if (!mounted) return;
      setState(() {
        size = p.getDouble(_sizeKey) ?? size;
        dark = p.getBool(_darkKey) ?? dark;
      });
    });
    scroll.addListener(_progress);
    editor.addListener(() {
      if (editing) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final p = await widget.database.progress(widget.itemId);
      if (p != null) _jumpToFraction(p.fraction);
    });
  }

  /// The list's length is estimated from the blocks built so far: jump,
  /// then once more when the estimate has been refined around the target.
  void _jumpToFraction(double fraction, [int pass = 0]) {
    if (!mounted || !scroll.hasClients) return;
    scroll.jumpTo(fraction.clamp(0, 1) * scroll.position.maxScrollExtent);
    if (pass < 2) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _jumpToFraction(fraction, pass + 1),
      );
    }
  }

  double get _fraction =>
      !scroll.hasClients || scroll.position.maxScrollExtent <= 0
      ? 0
      : (scroll.offset / scroll.position.maxScrollExtent).clamp(0, 1);

  /// Written once scrolling pauses, not at every frame of it.
  void _progress() {
    if (!scroll.hasClients || editing) return;
    saveTimer?.cancel();
    saveTimer = Timer(const Duration(milliseconds: 600), _saveProgress);
  }

  void _saveProgress() => widget.database.saveProgress(
    widget.itemId,
    jsonEncode({'type': 'text', 'offset': scroll.offset}),
    _fraction,
  );

  void _setStyle({double? size, bool? dark}) {
    setState(() {
      this.size = size ?? this.size;
      this.dark = dark ?? this.dark;
    });
    SharedPreferences.getInstance().then((p) async {
      await p.setDouble(_sizeKey, this.size);
      await p.setBool(_darkKey, this.dark);
    });
  }

  @override
  void dispose() {
    if (saveTimer?.isActive ?? false) {
      saveTimer!.cancel();
      if (scroll.hasClients) _saveProgress();
    }
    scroll.dispose();
    editor.dispose();
    widget.session.dispose();
    super.dispose();
  }

  /// Writes to a temporary file first, then replaces the original: a crash
  /// mid-save never leaves a half-written file.
  Future<bool> _save() async {
    final file = widget.file;
    if (file == null) return false;
    setState(() => saving = true);
    try {
      final temp = File('${file.path}.nexa-tmp');
      await temp.writeAsString(editor.text, flush: true);
      await temp.rename(file.path);
      if (!mounted) return true;
      setState(() {
        text = editor.text;
        blocks = textBlocks(_render(text));
        saving = false;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Fichier enregistré')));
      return true;
    } catch (e) {
      if (mounted) {
        setState(() => saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Enregistrement impossible : $e')),
        );
      }
      return false;
    }
  }

  /// Leaving with unsaved changes: save, discard or stay.
  Future<bool> _confirmLeave() async {
    if (!dirty) return true;
    final choice = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Modifications non enregistrées'),
        content: const Text('Voulez-vous enregistrer vos modifications ?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, 'discard'),
            child: const Text('Ignorer'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, 'save'),
            child: const Text('Enregistrer'),
          ),
        ],
      ),
    );
    if (choice == 'save') return _save();
    return choice == 'discard';
  }

  @override
  Widget build(BuildContext context) {
    final foreground = dark ? Colors.white : Colors.black87;
    return PopScope(
      canPop: !dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmLeave() && context.mounted) Navigator.pop(context);
      },
      child: Scaffold(
        backgroundColor: dark ? const Color(0xff181818) : Colors.white,
        appBar: AppBar(
          backgroundColor: dark ? const Color(0xff181818) : Colors.white,
          foregroundColor: foreground,
          // The app theme gives titles their own colour: follow the page.
          title: Text(
            editing ? 'Modifier' : widget.title,
            maxLines: 1,
            style: TextStyle(color: foreground),
          ),
          actions: editing
              ? [
                  IconButton(
                    tooltip: 'Annuler les modifications',
                    onPressed: () => setState(() {
                      editor.text = text;
                      editing = false;
                    }),
                    icon: const Icon(Icons.close_rounded),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: FilledButton.icon(
                      onPressed: saving || !dirty ? null : _save,
                      icon: saving
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save_rounded),
                      label: const Text('Enregistrer'),
                    ),
                  ),
                ]
              : [
                  IconButton(
                    tooltip: 'Rechercher',
                    onPressed: _search,
                    icon: const Icon(Icons.search_rounded),
                  ),
                  if (canEdit)
                    IconButton(
                      tooltip: 'Modifier',
                      onPressed: () => setState(() => editing = true),
                      icon: const Icon(Icons.edit_outlined),
                    ),
                  IconButton(
                    tooltip: dark ? 'Fond clair' : 'Fond sombre',
                    onPressed: () => _setStyle(dark: !dark),
                    icon: Icon(
                      dark ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
                    ),
                  ),
                  PopupMenuButton<double>(
                    tooltip: 'Taille du texte',
                    icon: const Icon(Icons.format_size_rounded),
                    onSelected: (v) => _setStyle(size: v),
                    itemBuilder: (_) => [
                      for (final (value, label) in const [
                        (14.0, 'Petit'),
                        (17.0, 'Normal'),
                        (20.0, 'Grand'),
                        (24.0, 'Très grand'),
                        (28.0, 'Énorme'),
                      ])
                        CheckedPopupMenuItem(
                          value: value,
                          checked: size == value,
                          child: Text(label),
                        ),
                    ],
                  ),
                ],
        ),
        body: editing
            ? TextField(
                controller: editor,
                maxLines: null,
                expands: true,
                autofocus: true,
                keyboardType: TextInputType.multiline,
                textAlignVertical: TextAlignVertical.top,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: size - 2,
                  height: 1.5,
                  color: foreground,
                ),
                decoration: const InputDecoration(
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: EdgeInsets.all(16),
                ),
              )
            : SelectionArea(
                child: ListView.builder(
                  controller: scroll,
                  padding: const EdgeInsets.all(20),
                  itemCount: blocks.length,
                  // Blocks end on a paragraph: the gap is the blank line
                  // they were split at.
                  itemBuilder: (_, i) => Padding(
                    padding: EdgeInsets.only(bottom: size * 1.55),
                    child: Text(
                      blocks[i],
                      style: TextStyle(
                        fontSize: size,
                        height: 1.55,
                        color: foreground,
                        fontFamily: widget.session.markdown ? 'serif' : null,
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
  }

  String _render(String s) => widget.session.markdown
      ? s
            .replaceAll(RegExp(r'<[^>]*>'), '')
            .replaceAll(RegExp(r'^#{1,6}\s*', multiLine: true), '')
            .replaceAll(RegExp(r'\*\*|__|`'), '')
      : s;

  Future<void> _search() async {
    final query = await showTextPrompt(
      context,
      title: 'Rechercher',
      confirm: 'Rechercher',
    );
    if (query == null || query.isEmpty || !mounted) return;
    final shown = _render(text);
    final i = shown.toLowerCase().indexOf(query.toLowerCase());
    if (i < 0) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Aucun résultat')));
    } else {
      _jumpToFraction(shown.isEmpty ? 0 : i / shown.length);
    }
  }
}

class ImageReaderScreen extends StatefulWidget {
  const ImageReaderScreen({
    super.key,
    required this.session,
    required this.title,
    this.images = const [],
    this.storage,
    this.initialIndex = 0,
  });
  final ImageReaderSession session;
  final String title;
  final List<StorageEntry> images;
  final StorageRepository? storage;
  final int initialIndex;
  @override
  State<ImageReaderScreen> createState() => _ImageReaderScreenState();
}

class _ImageReaderScreenState extends State<ImageReaderScreen> {
  late final PageController pages;
  bool controls = true, zoomed = false;
  late int index;
  final cache = <int, Future<Uint8List>>{};
  @override
  void initState() {
    super.initState();
    index = widget.initialIndex;
    pages = PageController(initialPage: index);
    cache[index] = Future.value(widget.session.bytes);
  }

  @override
  void dispose() {
    pages.dispose();
    widget.session.dispose();
    super.dispose();
  }

  Future<Uint8List> _load(int i) => cache.putIfAbsent(i, () async {
    final source = widget.storage!.sourceFor(widget.images[i]),
        out = BytesBuilder(copy: false);
    await for (final chunk in await source.openRead()) {
      out.add(chunk);
    }
    return out.takeBytes();
  });
  @override
  Widget build(BuildContext context) {
    final count = widget.images.isEmpty ? 1 : widget.images.length,
        title = widget.images.isEmpty
            ? widget.title
            : widget.images[index].displayName;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              onTap: () => setState(() => controls = !controls),
              child: PageView.builder(
                controller: pages,
                itemCount: count,
                allowImplicitScrolling: true,
                // While zoomed, horizontal drags pan the photo instead.
                physics: zoomed ? const NeverScrollableScrollPhysics() : null,
                onPageChanged: (v) {
                  setState(() {
                    index = v;
                    zoomed = false;
                  });
                  for (final key
                      in cache.keys.where((k) => (k - v).abs() > 1).toList()) {
                    cache.remove(key);
                  }
                },
                itemBuilder: (_, i) => FutureBuilder<Uint8List>(
                  future: widget.images.isEmpty
                      ? Future.value(widget.session.bytes)
                      : _load(i),
                  builder: (_, snap) {
                    if (snap.hasError) {
                      return const Center(
                        child: Text(
                          'Image impossible à ouvrir',
                          style: TextStyle(color: Colors.white),
                        ),
                      );
                    }
                    if (!snap.hasData) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    return _ZoomImage(
                      bytes: snap.data!,
                      onZoomChanged: (v) {
                        if (v != zoomed) setState(() => zoomed = v);
                      },
                    );
                  },
                ),
              ),
            ),
          ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: ReaderFade(
              visible: controls,
              child: ReaderTopBar(
                title: title,
                subtitle: count > 1 ? '${index + 1} / $count' : null,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ZoomImage extends StatefulWidget {
  const _ZoomImage({required this.bytes, required this.onZoomChanged});
  final Uint8List bytes;
  final ValueChanged<bool> onZoomChanged;
  @override
  State<_ZoomImage> createState() => _ZoomImageState();
}

class _ZoomImageState extends State<_ZoomImage> {
  final transform = TransformationController();
  bool _zoomed = false;

  @override
  void initState() {
    super.initState();
    transform.addListener(_report);
  }

  /// Panning is only needed (and only enabled) once the photo is zoomed;
  /// otherwise the swipe belongs to the gallery.
  void _report() {
    final zoomed = transform.value.getMaxScaleOnAxis() > 1.01;
    if (zoomed == _zoomed) return;
    setState(() => _zoomed = zoomed);
    widget.onZoomChanged(zoomed);
  }

  @override
  void dispose() {
    transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    onDoubleTap: () => transform.value = transform.value == Matrix4.identity()
        ? Matrix4.diagonal3Values(2, 2, 1)
        : Matrix4.identity(),
    child: InteractiveViewer(
      transformationController: transform,
      minScale: 1,
      maxScale: 6,
      panEnabled: _zoomed,
      // Decoded near screen resolution (2x for zoom): full-size camera
      // photos would otherwise stall each swipe.
      child: Center(
        child: Image.memory(
          widget.bytes,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          cacheWidth:
              (MediaQuery.sizeOf(context).width *
                      MediaQuery.devicePixelRatioOf(context) *
                      2)
                  .round(),
        ),
      ),
    ),
  );
}
