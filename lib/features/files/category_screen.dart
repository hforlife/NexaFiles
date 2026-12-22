import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../../app/router/app_tabs.dart';
import '../../app/theme/design_tokens.dart';
import '../../core/comics/comic_page_source.dart';
import '../../core/platform/providers.dart';
import '../../core/storage/storage_entry.dart';
import '../../core/storage/storage_repository.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/empty_state.dart';
import '../../shared/widgets/nexa_ui.dart';
import '../reader/file_opener.dart';
import 'file_actions.dart';
import 'file_tiles.dart';
import 'files_controller.dart';
import 'selection_bar.dart';

/// Presentation of a home-screen category (keys from [fileCategoryKeys]).
class CategoryInfo {
  const CategoryInfo(this.key, this.label, this.icon, this.color);
  final String key, label;
  final IconData icon;
  final Color color;
  bool get visual => key == 'images' || key == 'videos';
}

const categories = [
  CategoryInfo('images', 'Images', Icons.image_rounded, AppColors.image),
  CategoryInfo('videos', 'Vidéos', Icons.movie_rounded, AppColors.video),
  CategoryInfo('audio', 'Audio', Icons.music_note_rounded, AppColors.audio),
  CategoryInfo(
    'documents',
    'Documents',
    Icons.description_rounded,
    AppColors.document,
  ),
  CategoryInfo(
    'books',
    'Livres & BD',
    Icons.menu_book_rounded,
    AppColors.reading,
  ),
  CategoryInfo(
    'archives',
    'Archives',
    Icons.folder_zip_rounded,
    AppColors.archive,
  ),
  CategoryInfo('apps', 'Applications', Icons.android_rounded, AppColors.apk),
];

/// Totals for the home screen; refreshed with the volumes.
final categoryStatsProvider = FutureProvider<Map<String, CategoryStats>>(
  (ref) => ref.read(storageRepositoryProvider).categoryStats(),
);

/// The files of a category that sit in one folder.
class CategoryFolder {
  CategoryFolder(this.path, this.files);
  final String path;

  /// Most recent first, as the index returns them.
  final List<StorageEntry> files;
  String get name => p.basename(path);
  int get size => files.fold(0, (sum, e) => sum + (e.size ?? 0));
  DateTime get latest =>
      files.first.modifiedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
}

/// Groups [files] by the folder holding them, keeping each folder's files
/// in their original order; folders come most recently changed first.
List<CategoryFolder> groupByFolder(List<StorageEntry> files) {
  final byPath = <String, List<StorageEntry>>{};
  for (final file in files) {
    byPath.putIfAbsent(p.dirname(file.uri.toFilePath()), () => []).add(file);
  }
  return [for (final e in byPath.entries) CategoryFolder(e.key, e.value)]
    ..sort((a, b) => b.latest.compareTo(a.latest));
}

/// Where [folder] is, for humans: « Stockage interne › DCIM ».
String folderLocation(String folder, List<RootLocation> roots) {
  for (final root in roots) {
    final base = root.uri.toFilePath();
    if (folder == base) return root.name;
    if (p.isWithin(base, folder)) {
      final parent = p.dirname(p.relative(folder, from: base));
      return parent == '.'
          ? root.name
          : '${root.name} › ${p.split(parent).join(' › ')}';
    }
  }
  return p.dirname(folder);
}

/// Opens [folder] in the Files tab, leaving the screens pushed above it.
Future<void> showFolderInFiles(
  BuildContext context,
  WidgetRef ref,
  String folder,
) async {
  final entry = await ref.read(storageRepositoryProvider).get(Uri.file(folder));
  if (entry == null || !context.mounted) return;
  ref.read(currentTabProvider.notifier).state = AppTab.files;
  await ref.read(filesControllerProvider.notifier).openDirectory(entry);
  if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
}

enum _FolderSort { recent, name, count, size }

/// A category as the folders it is spread over, like a gallery's albums.
class CategoryScreen extends ConsumerStatefulWidget {
  const CategoryScreen({super.key, required this.category});
  final CategoryInfo category;
  @override
  ConsumerState<CategoryScreen> createState() => _CategoryScreenState();
}

class _CategoryScreenState extends ConsumerState<CategoryScreen> {
  late Future<List<StorageEntry>> files = _load();
  String query = '';
  bool searching = false;
  _FolderSort sort = _FolderSort.recent;

  Future<List<StorageEntry>> _load() =>
      ref.read(storageRepositoryProvider).categoryFiles(widget.category.key);

  void _reload() => setState(() => files = _load());

  List<CategoryFolder> _visible(List<StorageEntry> all) {
    final q = query.trim().toLowerCase();
    final list = [
      for (final f in groupByFolder(all))
        if (q.isEmpty || f.name.toLowerCase().contains(q)) f,
    ];
    switch (sort) {
      case _FolderSort.recent:
        break;
      case _FolderSort.name:
        list.sort((a, b) => naturalCompare(a.name, b.name));
      case _FolderSort.count:
        list.sort((a, b) => b.files.length.compareTo(a.files.length));
      case _FolderSort.size:
        list.sort((a, b) => b.size.compareTo(a.size));
    }
    return list;
  }

  Future<void> _openFolder(CategoryFolder folder, String location) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => CategoryFilesScreen(
          category: widget.category,
          title: folder.name,
          subtitle: location,
          folder: folder.path,
          load: () async => [
            for (final e in await _load())
              if (p.dirname(e.uri.toFilePath()) == folder.path) e,
          ],
        ),
      ),
    );
    if (mounted) _reload(); // files may have been moved or deleted
  }

  Future<void> _openAll() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => CategoryFilesScreen(
          category: widget.category,
          title: widget.category.label,
          subtitle: 'Tous les dossiers',
          load: _load,
        ),
      ),
    );
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) {
    final category = widget.category;
    final roots = ref.watch(filesControllerProvider).roots;
    return Scaffold(
      appBar: AppBar(
        title: searching
            ? TextField(
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'Rechercher un dossier',
                  prefixIcon: Icon(Icons.search_rounded),
                  isDense: true,
                ),
                onChanged: (v) => setState(() => query = v),
              )
            : Text(category.label),
        actions: [
          IconButton(
            tooltip: searching ? 'Fermer la recherche' : 'Rechercher',
            onPressed: () => setState(() {
              searching = !searching;
              query = '';
            }),
            icon: Icon(searching ? Icons.close_rounded : Icons.search_rounded),
          ),
          PopupMenuButton<_FolderSort>(
            tooltip: 'Trier',
            icon: const Icon(Icons.swap_vert_rounded),
            initialValue: sort,
            onSelected: (v) => setState(() => sort = v),
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: _FolderSort.recent,
                child: Text('Modifiés récemment'),
              ),
              PopupMenuItem(value: _FolderSort.name, child: Text('Nom')),
              PopupMenuItem(
                value: _FolderSort.count,
                child: Text('Nombre de fichiers'),
              ),
              PopupMenuItem(
                value: _FolderSort.size,
                child: Text('Plus volumineux'),
              ),
            ],
          ),
        ],
      ),
      body: FutureBuilder<List<StorageEntry>>(
        future: files,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return EmptyState(
              icon: Icons.error_outline,
              title: 'Catégorie indisponible',
              message: 'L’index des fichiers n’a pas pu être lu.',
              action: FilledButton(
                onPressed: _reload,
                child: const Text('Réessayer'),
              ),
            );
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final all = snapshot.data!;
          if (all.isEmpty) {
            return EmptyState(
              icon: category.icon,
              title: 'Aucun fichier',
              message: 'Rien dans cette catégorie pour l’instant.',
            );
          }
          final folders = _visible(all);
          final total = all.fold<int>(0, (sum, e) => sum + (e.size ?? 0));
          final theme = Theme.of(context);
          return RefreshIndicator(
            onRefresh: () async {
              _reload();
              await files;
            },
            child: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                    child: Card(
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: _openAll,
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Row(
                            children: [
                              IconBubble(
                                icon: category.icon,
                                color: category.color,
                                size: 52,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      _count(all.length),
                                      style: theme.textTheme.titleLarge,
                                    ),
                                    Text(
                                      '${formatBytes(total)} · '
                                      '${_folders(groupByFolder(all).length)}',
                                      style: theme.textTheme.bodySmall,
                                    ),
                                  ],
                                ),
                              ),
                              const Text('Tout afficher'),
                              const Icon(Icons.chevron_right_rounded),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (folders.isEmpty)
                  const SliverFillRemaining(
                    hasScrollBody: false,
                    child: EmptyState(
                      icon: Icons.search_off,
                      title: 'Aucun dossier',
                      message: 'Essayez un autre nom.',
                    ),
                  )
                else if (category.visual)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(12, 4, 12, 32),
                    sliver: SliverGrid.builder(
                      gridDelegate:
                          const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 200,
                            childAspectRatio: .82,
                            crossAxisSpacing: 10,
                            mainAxisSpacing: 10,
                          ),
                      itemCount: folders.length,
                      itemBuilder: (_, i) {
                        final folder = folders[i];
                        final location = folderLocation(folder.path, roots);
                        return _AlbumTile(
                          folder: folder,
                          location: location,
                          video: category.key == 'videos',
                          onTap: () => _openFolder(folder, location),
                        );
                      },
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.only(bottom: 32),
                    sliver: SliverList.builder(
                      itemCount: folders.length,
                      itemBuilder: (_, i) {
                        final folder = folders[i];
                        final location = folderLocation(folder.path, roots);
                        return Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: ListTile(
                            minVerticalPadding: 10,
                            leading: IconBubble(
                              icon: Icons.folder_rounded,
                              color: category.color,
                              size: 48,
                            ),
                            title: Text(
                              folder.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '${_count(folder.files.length)} · '
                              '${formatBytes(folder.size)}\n$location',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            isThreeLine: true,
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: () => _openFolder(folder, location),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

String _count(int n) => '$n fichier${n > 1 ? 's' : ''}';
String _folders(int n) => '$n dossier${n > 1 ? 's' : ''}';

/// Album cover: the folder's most recent photo or video.
class _AlbumTile extends StatelessWidget {
  const _AlbumTile({
    required this.folder,
    required this.location,
    required this.video,
    required this.onTap,
  });
  final CategoryFolder folder;
  final String location;
  final bool video;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      label: '${folder.name}, ${_count(folder.files.length)}, $location',
      excludeSemantics: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.md),
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.md),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    EntryVisual(
                      entry: folder.files.first,
                      item: null,
                      size: 64,
                    ),
                    if (video)
                      const Positioned(left: 8, bottom: 8, child: _PlayBadge()),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              folder.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelLarge,
            ),
            // The folder holding it: tells apart two « Photos » albums.
            Text(
              '${_count(folder.files.length)} · ${location.split(' › ').last}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

enum _FileSort { recent, name, size }

/// The files of a category, in one folder or all of them, with multiple
/// selection: copy, move, share, delete, rename, compress…
class CategoryFilesScreen extends ConsumerStatefulWidget {
  const CategoryFilesScreen({
    super.key,
    required this.category,
    required this.title,
    required this.load,
    this.subtitle,
    this.folder,
  });
  final CategoryInfo category;
  final String title;
  final String? subtitle;

  /// The folder shown, when this lists only one.
  final String? folder;
  final Future<List<StorageEntry>> Function() load;
  @override
  ConsumerState<CategoryFilesScreen> createState() =>
      _CategoryFilesScreenState();
}

class _CategoryFilesScreenState extends ConsumerState<CategoryFilesScreen> {
  late Future<List<StorageEntry>> files = widget.load();
  String query = '';
  bool searching = false;
  _FileSort sort = _FileSort.recent;
  late bool grid = widget.category.visual;
  final selected = <Uri>{};
  List<StorageEntry> shown = const [];

  bool get selecting => selected.isNotEmpty;
  List<StorageEntry> get selectedEntries => [
    for (final e in shown)
      if (selected.contains(e.uri)) e,
  ];

  late final actions = FileActions(
    context,
    ref,
    onChanged: () async {
      // Background operations may finish after this screen is closed.
      if (!mounted) return;
      setState(() {
        selected.clear();
        files = widget.load();
      });
      await files;
    },
  );

  List<StorageEntry> _visible(List<StorageEntry> all) {
    final q = query.trim().toLowerCase();
    final list = [
      for (final e in all)
        if (q.isEmpty || e.displayName.toLowerCase().contains(q)) e,
    ];
    switch (sort) {
      case _FileSort.recent:
        break; // already most recent first
      case _FileSort.name:
        list.sort((a, b) => naturalCompare(a.displayName, b.displayName));
      case _FileSort.size:
        list.sort((a, b) => (b.size ?? 0).compareTo(a.size ?? 0));
    }
    return list;
  }

  void _toggle(StorageEntry entry) {
    HapticFeedback.selectionClick();
    setState(() {
      if (!selected.remove(entry.uri)) selected.add(entry.uri);
    });
  }

  Future<void> _tap(StorageEntry entry) async {
    if (selecting) return _toggle(entry);
    try {
      await openFile(context, ref, entry, siblings: shown);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Impossible d’ouvrir ce fichier.')),
      );
    }
  }

  Future<void> _transfer(bool move) =>
      actions.transfer(selectedEntries, move: move);

  void _moreSheet() {
    final entries = selectedEntries;
    final one = entries.length == 1 ? entries.first : null;
    void run(VoidCallback action) {
      Navigator.pop(context);
      action();
    }

    showModalBottomSheet(
      context: context,
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Renommer'),
              enabled: one != null,
              onTap: () => run(() => actions.rename(one!)),
            ),
            ListTile(
              leading: const Icon(Icons.archive_outlined),
              title: const Text('Compresser…'),
              onTap: () => run(() => actions.compress(entries)),
            ),
            ListTile(
              leading: const Icon(Icons.lock_outline_rounded),
              title: const Text('Mettre au coffre'),
              onTap: () => run(() => actions.toVault(entries)),
            ),
            ListTile(
              leading: const Icon(Icons.folder_open_rounded),
              title: const Text('Afficher dans son dossier'),
              enabled: one != null,
              onTap: () => run(
                () => showFolderInFiles(
                  context,
                  ref,
                  p.dirname(one!.uri.toFilePath()),
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new),
              title: const Text('Ouvrir avec…'),
              enabled: one != null,
              onTap: () => run(
                () => ref
                    .read(storageRepositoryProvider)
                    .openExternal(one!.uri, mimeType: one.mimeType),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('Informations'),
              enabled: one != null,
              onTap: () => run(() => showFileInfo(context, one!)),
            ),
          ],
        ),
      ),
    );
  }

  PreferredSizeWidget _appBar() {
    if (selecting) {
      return AppBar(
        leading: IconButton(
          tooltip: 'Annuler la sélection',
          onPressed: () => setState(selected.clear),
          icon: const Icon(Icons.close_rounded),
        ),
        title: Text(
          '${selected.length} sélectionné${selected.length > 1 ? 's' : ''}',
        ),
        actions: [
          IconButton(
            tooltip: 'Tout sélectionner',
            onPressed: () => setState(() {
              final all = shown.map((e) => e.uri).toSet();
              selected.length == all.length
                  ? selected.clear()
                  : selected.addAll(all);
            }),
            icon: const Icon(Icons.select_all_rounded),
          ),
          IconButton(
            tooltip: 'Plus',
            onPressed: _moreSheet,
            icon: const Icon(Icons.more_vert_rounded),
          ),
        ],
      );
    }
    final theme = Theme.of(context);
    return AppBar(
      title: searching
          ? TextField(
              autofocus: true,
              decoration: InputDecoration(
                hintText: 'Rechercher dans ${widget.title}',
                prefixIcon: const Icon(Icons.search_rounded),
                isDense: true,
              ),
              onChanged: (v) => setState(() => query = v),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (widget.subtitle != null)
                  Text(
                    widget.subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall,
                  ),
              ],
            ),
      actions: [
        IconButton(
          tooltip: searching ? 'Fermer la recherche' : 'Rechercher',
          onPressed: () => setState(() {
            searching = !searching;
            query = '';
          }),
          icon: Icon(searching ? Icons.close_rounded : Icons.search_rounded),
        ),
        if (!searching) ...[
          IconButton(
            tooltip: grid ? 'Afficher en liste' : 'Afficher en grille',
            onPressed: () => setState(() => grid = !grid),
            icon: Icon(
              grid ? Icons.view_agenda_outlined : Icons.grid_view_rounded,
            ),
          ),
          PopupMenuButton<Object>(
            tooltip: 'Plus d’options',
            icon: const Icon(Icons.more_vert_rounded),
            onSelected: (v) {
              if (v is _FileSort) setState(() => sort = v);
              if (v == 'folder') {
                showFolderInFiles(context, ref, widget.folder!);
              }
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                value: _FileSort.recent,
                checked: sort == _FileSort.recent,
                child: const Text('Plus récents'),
              ),
              CheckedPopupMenuItem(
                value: _FileSort.name,
                checked: sort == _FileSort.name,
                child: const Text('Nom'),
              ),
              CheckedPopupMenuItem(
                value: _FileSort.size,
                checked: sort == _FileSort.size,
                child: const Text('Plus volumineux'),
              ),
              if (widget.folder != null) ...[
                const PopupMenuDivider(),
                const PopupMenuItem(
                  value: 'folder',
                  child: Text('Ouvrir le dossier dans Fichiers'),
                ),
              ],
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final category = widget.category;
    return PopScope(
      canPop: !selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(selected.clear);
      },
      child: Scaffold(
        appBar: _appBar(),
        bottomNavigationBar: selecting
            ? SelectionActionBar(
                actions: [
                  SelectionAction(
                    Icons.copy_rounded,
                    'Copier',
                    () => _transfer(false),
                  ),
                  SelectionAction(
                    Icons.drive_file_move_rounded,
                    'Déplacer',
                    () => _transfer(true),
                  ),
                  SelectionAction(
                    Icons.ios_share_rounded,
                    'Partager',
                    () => actions.share(selectedEntries),
                  ),
                  SelectionAction(
                    Icons.delete_outline_rounded,
                    'Supprimer',
                    () => actions.delete(selectedEntries),
                  ),
                ],
              )
            : null,
        body: FutureBuilder<List<StorageEntry>>(
          future: files,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return EmptyState(
                icon: Icons.error_outline,
                title: 'Fichiers indisponibles',
                message: 'L’index des fichiers n’a pas pu être lu.',
                action: FilledButton(
                  onPressed: () => setState(() => files = widget.load()),
                  child: const Text('Réessayer'),
                ),
              );
            }
            if (!snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            shown = _visible(snapshot.data!);
            if (shown.isEmpty) {
              return EmptyState(
                icon: query.isEmpty ? category.icon : Icons.search_off,
                title: query.isEmpty ? 'Aucun fichier' : 'Aucun résultat',
                message: query.isEmpty
                    ? 'Ce dossier ne contient plus de fichiers de ce type.'
                    : 'Essayez un autre nom.',
              );
            }
            final total = shown.fold<int>(0, (sum, e) => sum + (e.size ?? 0));
            return RefreshIndicator(
              onRefresh: () async {
                setState(() => files = widget.load());
                await files;
              },
              child: CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(18, 4, 18, 10),
                      child: Text(
                        '${_count(shown.length)} · ${formatBytes(total)} · '
                        '${_sortLabel(sort)}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ),
                  if (grid && category.visual)
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 32),
                      sliver: SliverGrid.builder(
                        gridDelegate:
                            const SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: 130,
                              crossAxisSpacing: 6,
                              mainAxisSpacing: 6,
                            ),
                        itemCount: shown.length,
                        itemBuilder: (_, i) => _VisualTile(
                          entry: shown[i],
                          video: category.key == 'videos',
                          selected: selected.contains(shown[i].uri),
                          onTap: () => _tap(shown[i]),
                          onLongPress: () => _toggle(shown[i]),
                        ),
                      ),
                    )
                  else if (grid)
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 32),
                      sliver: SliverGrid.builder(
                        gridDelegate:
                            const SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: 180,
                              childAspectRatio: .78,
                              crossAxisSpacing: 8,
                              mainAxisSpacing: 8,
                            ),
                        itemCount: shown.length,
                        itemBuilder: (_, i) => FileGridTile(
                          entry: shown[i],
                          item: null,
                          selected: selected.contains(shown[i].uri),
                          onTap: () => _tap(shown[i]),
                          onLongPress: () => _toggle(shown[i]),
                        ),
                      ),
                    )
                  else
                    SliverPadding(
                      padding: const EdgeInsets.only(bottom: 32),
                      sliver: SliverList.builder(
                        itemCount: shown.length,
                        itemBuilder: (_, i) => FileTile(
                          entry: shown[i],
                          item: null,
                          selected: selected.contains(shown[i].uri),
                          onTap: () => _tap(shown[i]),
                          onLongPress: () => _toggle(shown[i]),
                          onMenu: selecting
                              ? null
                              : (action) => actions.handle(action, shown[i]),
                        ),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

String _sortLabel(_FileSort value) => switch (value) {
  _FileSort.recent => 'plus récents d’abord',
  _FileSort.name => 'par nom',
  _FileSort.size => 'plus volumineux d’abord',
};

class _PlayBadge extends StatelessWidget {
  const _PlayBadge();
  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(color: Color(0x99000000), shape: BoxShape.circle),
    child: Padding(
      padding: EdgeInsets.all(3),
      child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 18),
    ),
  );
}

/// Square thumbnail; videos get a play badge, selected ones a check.
class _VisualTile extends StatelessWidget {
  const _VisualTile({
    required this.entry,
    required this.video,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
  });
  final StorageEntry entry;
  final bool video, selected;
  final VoidCallback onTap, onLongPress;
  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return Semantics(
      button: true,
      selected: selected,
      label: entry.displayName,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        onLongPress: onLongPress,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: Stack(
            fit: StackFit.expand,
            children: [
              AnimatedPadding(
                duration: const Duration(milliseconds: 120),
                padding: EdgeInsets.all(selected ? 8 : 0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: EntryVisual(entry: entry, item: null, size: 48),
                ),
              ),
              // Videos look alike as frames: their name is shown on them.
              if (video)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: AnimatedPadding(
                    duration: const Duration(milliseconds: 120),
                    padding: EdgeInsets.all(selected ? 8 : 0),
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Color(0xb3000000)],
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(6, 14, 6, 6),
                        child: Row(
                          children: [
                            const _PlayBadge(),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                entry.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              if (selected)
                Positioned(
                  right: 4,
                  top: 4,
                  child: CircleAvatar(
                    radius: 12,
                    backgroundColor: accent,
                    child: const Icon(
                      Icons.check_rounded,
                      size: 16,
                      color: Colors.white,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
