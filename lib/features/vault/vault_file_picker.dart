import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/platform/providers.dart';
import '../../core/storage/storage_entry.dart';
import '../../shared/formatters.dart';
import '../files/file_rules.dart';
import '../files/file_tiles.dart';
import '../files/files_controller.dart';

/// Browses the storage to choose files and folders for the vault; pops with
/// the chosen entries.
class VaultFilePicker extends ConsumerStatefulWidget {
  const VaultFilePicker({super.key});
  @override
  ConsumerState<VaultFilePicker> createState() => _VaultFilePickerState();
}

class _VaultFilePickerState extends ConsumerState<VaultFilePicker> {
  final path = <StorageEntry>[];
  List<StorageEntry> entries = [];
  final chosen = <Uri, StorageEntry>{};
  bool loading = false;
  Object? error;

  Future<void> _open(StorageEntry dir) async {
    setState(() {
      path.add(dir);
      loading = true;
      error = null;
    });
    await _list();
  }

  Future<void> _list() async {
    try {
      final values = await ref
          .read(storageRepositoryProvider)
          .list(path.last.uri);
      if (!mounted) return;
      setState(() {
        entries = sortEntries(
          values.where((e) => !isHiddenFileName(e.displayName)),
          FileSort.name,
          SortDirection.ascending,
        );
        loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          error = e;
          loading = false;
        });
      }
    }
  }

  void _up() {
    setState(() {
      path.removeLast();
      entries = [];
    });
    if (path.isNotEmpty) {
      setState(() => loading = true);
      _list();
    }
  }

  void _toggle(StorageEntry e) => setState(
    () => chosen.containsKey(e.uri) ? chosen.remove(e.uri) : chosen[e.uri] = e,
  );

  @override
  Widget build(BuildContext context) {
    final roots = ref.watch(filesControllerProvider).roots;
    final files = chosen.values.where((e) => e.kind == StorageEntryKind.file);
    final size = files.fold<int>(0, (s, e) => s + (e.size ?? 0));
    final folders = chosen.length - files.length;
    return PopScope(
      canPop: path.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _up();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            path.isEmpty ? 'Ajouter au coffre' : path.last.displayName,
          ),
        ),
        body: path.isEmpty
            ? ListView(
                children: [
                  for (final root in roots)
                    ListTile(
                      leading: Icon(
                        root.removable
                            ? Icons.sd_card_rounded
                            : Icons.smartphone_rounded,
                      ),
                      title: Text(root.name),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => _open(root.entry),
                    ),
                ],
              )
            : loading
            ? const Center(child: CircularProgressIndicator())
            : error != null
            ? Center(child: Text('$error'))
            : entries.isEmpty
            ? const Center(child: Text('Dossier vide'))
            : ListView.builder(
                padding: const EdgeInsets.only(bottom: 96),
                itemCount: entries.length,
                itemBuilder: (_, i) {
                  final e = entries[i];
                  final folder = e.kind == StorageEntryKind.directory;
                  final isChosen = chosen.containsKey(e.uri);
                  return ListTile(
                    leading: SizedBox.square(
                      dimension: 44,
                      child: EntryVisual(entry: e, item: null, size: 44),
                    ),
                    title: Text(
                      e.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      folder
                          ? 'Dossier · tout son contenu'
                          : formatBytes(e.size),
                    ),
                    trailing: Checkbox(
                      value: isChosen,
                      onChanged: (_) => _toggle(e),
                    ),
                    selected: isChosen,
                    onTap: folder ? () => _open(e) : () => _toggle(e),
                    onLongPress: () => _toggle(e),
                  );
                },
              ),
        bottomNavigationBar: chosen.isEmpty
            ? null
            : SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                    ),
                    onPressed: () =>
                        Navigator.pop(context, chosen.values.toList()),
                    icon: const Icon(Icons.lock_outline_rounded),
                    label: Text(
                      'Mettre au coffre : ${[if (files.isNotEmpty) '${countOf(files.length, 'fichier')} (${formatBytes(size)})', if (folders > 0) countOf(folders, 'dossier')].join(' + ')}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
