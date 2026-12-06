import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/peer_client.dart';
import '../core/protocol.dart';
import '../core/settings.dart';
import '../main.dart';
import 'common.dart';
import 'transfers_view.dart';

/// Browses, searches, downloads from and uploads to one peer.
class BrowserPage extends StatefulWidget {
  const BrowserPage({super.key, required this.client});
  final PeerClient client;

  @override
  State<BrowserPage> createState() => _BrowserPageState();
}

class _BrowserPageState extends State<BrowserPage> {
  PeerClient get c => widget.client;

  List<RemoteRoot> _roots = [];
  bool _allowUploads = false;
  RemoteRoot? _root;
  String _path = '';
  List<RemoteEntry> _entries = [];
  bool _loading = true;
  String? _error;

  final _searchCtrl = TextEditingController();
  bool _searching = false;
  List<RemoteEntry>? _results;
  bool _truncated = false;

  final Set<String> _selected = {};
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _loadRoots();
  }

  Future<void> _loadRoots() async {
    try {
      final r = await c.roots();
      setState(() {
        _roots = r.roots;
        _allowUploads = r.allowUploads;
        _root = r.roots.isEmpty ? null : r.roots.first;
      });
      if (_root != null) {
        await _open('');
      } else {
        setState(() {
          _loading = false;
          _error = '${c.peer.name} is not sharing any folders.';
        });
      }
    } catch (e) {
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  Future<void> _open(String path) async {
    setState(() {
      _loading = true;
      _error = null;
      _results = null;
      _searchCtrl.clear();
      _selected.clear();
    });
    try {
      final entries = await c.list(_root!.id, path);
      entries.sort((a, b) {
        if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      setState(() {
        _path = path;
        _entries = entries;
        _loading = false;
      });
    } catch (e) {
      setState(() {
        _loading = false;
        _error = e is PeerException && e.status == 403 ? 'No permission to open this folder.' : '$e';
      });
    }
  }

  Future<void> _search() async {
    final q = _searchCtrl.text.trim();
    if (q.isEmpty) {
      setState(() => _results = null);
      return;
    }
    setState(() {
      _searching = true;
      _selected.clear();
    });
    try {
      final r = await c.search(_root!.id, _path, q);
      setState(() {
        _results = r.results;
        _truncated = r.truncated;
      });
    } catch (e) {
      if (mounted) showSnack(context, 'Search failed: $e');
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _download(List<RemoteEntry> entries) async {
    if (entries.isEmpty) return;
    setState(_selected.clear);
    showSnack(
      context,
      entries.length == 1 ? 'Downloading ${entries.first.name}…' : 'Downloading ${entries.length} items…',
    );
    final transfers = await Future.wait(entries.map((e) => app.download(c, _root!.id, e)));
    if (!mounted) return;
    final ok = transfers.where((t) => t.status == TransferStatus.done).toList();
    final failed = transfers.where((t) => t.status == TransferStatus.failed).toList();
    if (failed.isNotEmpty) {
      showSnack(context, 'Failed: ${failed.first.error}');
    } else if (ok.length == 1) {
      showSnack(
        context,
        'Saved ${ok.first.name}',
        action: SnackBarAction(label: 'Open', onPressed: () => openLocal(ok.first.localPath!)),
      );
    } else if (ok.isNotEmpty) {
      final dir = (await Settings.downloadsDir()).path;
      if (mounted) {
        showSnack(
          context,
          'Saved ${ok.length} items to $dir',
          action: Settings.isMobile ? null : SnackBarAction(label: 'Show', onPressed: () => openLocal(dir)),
        );
      }
    }
  }

  Future<void> _upload(List<String> paths) async {
    if (paths.isEmpty) return;
    if (!_allowUploads) {
      showSnack(context, '${c.peer.name} does not accept files. Turn it on there under "Share this device".');
      return;
    }
    final target = _path;
    showSnack(context, 'Sending ${paths.length} item(s) to ${c.peer.name}…');
    await app.uploadFiles(c, _root!.id, target, paths);
    if (!mounted) return;
    final failed = app.transfers.take(paths.length).where((t) => t.status == TransferStatus.failed);
    showSnack(
      context,
      failed.isEmpty ? 'Sent to ${c.peer.name}' : 'Some files failed: ${failed.first.error}',
    );
    if (_path == target && _results == null) _open(_path);
  }

  Future<void> _pickAndUpload(String kind) async {
    if (kind == 'folder') {
      final dir = await FilePicker.getDirectoryPath(
        // ignore: deprecated_member_use
        dialogTitle: 'Choose a folder to send',
      );
      if (dir != null) await _upload([dir]);
      return;
    }
    final res = await FilePicker.pickFiles(type: kind == 'media' ? FileType.media : FileType.any);
    await _upload([
      for (final f in res)
        if (f.path != null) f.path!,
    ]);
  }

  void _showSendMenu() {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) {
        void pick(String kind) {
          Navigator.pop(ctx);
          _pickAndUpload(kind);
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text('Send to ${c.peer.name}', style: Theme.of(ctx).textTheme.titleMedium),
                subtitle: Text('Into ${_path.isEmpty ? _root!.name : _path}'),
              ),
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: const Text('Files'),
                onTap: () => pick('files'),
              ),
              if (Settings.isMobile)
                ListTile(
                  leading: const Icon(Icons.photo_library_outlined),
                  title: const Text('Photos & videos'),
                  onTap: () => pick('media'),
                ),
              if (!Settings.isMobile)
                ListTile(
                  leading: const Icon(Icons.folder_outlined),
                  title: const Text('A whole folder'),
                  onTap: () => pick('folder'),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _newFolder() async {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New folder'),
        content: TextField(controller: ctrl, autofocus: true, onSubmitted: (v) => Navigator.pop(ctx, v)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Create')),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    try {
      await c.mkdir(_root!.id, _path, name.trim());
      _open(_path);
    } catch (e) {
      if (mounted) showSnack(context, 'Could not create folder: $e');
    }
  }

  // ---- UI -----------------------------------------------------------------

  Widget _breadcrumbs() {
    final parts = _path.isEmpty ? <String>[] : _path.split('/');
    final crumbs = <Widget>[
      TextButton.icon(
        onPressed: () => _open(''),
        icon: const Icon(Icons.home_outlined, size: 18),
        label: Text(_root?.name ?? ''),
      ),
    ];
    for (var i = 0; i < parts.length; i++) {
      final target = parts.take(i + 1).join('/');
      crumbs.add(const Icon(Icons.chevron_right, size: 18));
      crumbs.add(TextButton(onPressed: () => _open(target), child: Text(parts[i])));
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(children: crumbs),
      ),
    );
  }

  Widget _entryTile(RemoteEntry e, {bool showPath = false}) {
    final selected = _selected.contains(e.path);
    final details = [
      if (!e.isDir) formatBytes(e.size),
      formatDate(e.modified),
      if (showPath) parentRel(e.path).isEmpty ? '/' : parentRel(e.path),
    ].where((s) => s.isNotEmpty).join(' · ');
    return ListTile(
      selected: selected,
      leading: _selected.isNotEmpty
          ? Checkbox(value: selected, onChanged: (_) => _toggle(e))
          : Icon(fileIcon(e.name, e.isDir)),
      title: Text(e.name, overflow: TextOverflow.ellipsis),
      subtitle: Text(details, overflow: TextOverflow.ellipsis),
      onTap: () {
        if (_selected.isNotEmpty) return _toggle(e);
        if (e.isDir) {
          _open(e.path);
        } else {
          _download([e]);
        }
      },
      onLongPress: () => _toggle(e),
      trailing: PopupMenuButton<String>(
        onSelected: (v) {
          if (v == 'download') _download([e]);
          if (v == 'select') _toggle(e);
          if (v == 'reveal') _open(parentRel(e.path));
        },
        itemBuilder: (_) => [
          PopupMenuItem(value: 'download', child: Text(e.isDir ? 'Download folder' : 'Download')),
          const PopupMenuItem(value: 'select', child: Text('Select')),
          if (showPath) const PopupMenuItem(value: 'reveal', child: Text('Show in folder')),
        ],
      ),
    );
  }

  void _toggle(RemoteEntry e) => setState(() {
    if (!_selected.remove(e.path)) _selected.add(e.path);
  });

  @override
  Widget build(BuildContext context) {
    final showHidden = app.settings.showHidden;
    final source = _results ?? _entries;
    final visible = showHidden ? source : source.where((e) => !e.hidden).toList();
    final selectedEntries = source.where((e) => _selected.contains(e.path)).toList();
    final desktop = !Settings.isMobile;

    final list = _loading
        ? const Center(child: CircularProgressIndicator())
        : _error != null
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.error_outline, size: 48),
                  const SizedBox(height: 8),
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  OutlinedButton(
                    onPressed: () => _root == null ? _loadRoots() : _open(_path),
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          )
        : RefreshIndicator(
            onRefresh: () => _open(_path),
            child: visible.isEmpty
                ? ListView(
                    children: [
                      Padding(
                        padding: const EdgeInsets.all(32),
                        child: Center(
                          child: Text(_results != null ? 'No matches.' : 'This folder is empty.'),
                        ),
                      ),
                    ],
                  )
                : ListView.builder(
                    itemCount: visible.length + (_truncated && _results != null ? 1 : 0),
                    itemBuilder: (_, i) => i == visible.length
                        ? const ListTile(title: Text('Showing the first results only. Refine your search.'))
                        : _entryTile(visible[i], showPath: _results != null),
                  ),
          );

    Widget body = Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Row(
            children: [
              if (_roots.length > 1)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: DropdownButton<RemoteRoot>(
                    value: _root,
                    onChanged: (r) {
                      setState(() => _root = r);
                      _open('');
                    },
                    items: [for (final r in _roots) DropdownMenuItem(value: r, child: Text(r.name))],
                  ),
                ),
              Expanded(
                child: TextField(
                  controller: _searchCtrl,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search),
                    hintText: _path.isEmpty
                        ? 'Search ${_root?.name ?? ''}'
                        : 'Search in ${_path.split('/').last}',
                    border: const OutlineInputBorder(),
                    suffixIcon: _searching
                        ? const Padding(
                            padding: EdgeInsets.all(12),
                            child: SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          )
                        : _results != null
                        ? IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => setState(() {
                              _results = null;
                              _searchCtrl.clear();
                            }),
                          )
                        : null,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (_results == null) _breadcrumbs() else const SizedBox(height: 8),
        const Divider(height: 1),
        Expanded(child: list),
      ],
    );

    if (desktop) {
      body = DropTarget(
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (d) {
          setState(() => _dragging = false);
          _upload([for (final f in d.files) f.path]);
        },
        child: Stack(
          children: [
            body,
            if (_dragging)
              Positioned.fill(
                child: Container(
                  color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.12),
                  alignment: Alignment.center,
                  child: Text(
                    'Drop to send to ${c.peer.name}',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: _selected.isEmpty ? Text(c.peer.name) : Text('${_selected.length} selected'),
        leading: _selected.isEmpty
            ? null
            : IconButton(icon: const Icon(Icons.close), onPressed: () => setState(_selected.clear)),
        actions: [
          if (_selected.isNotEmpty)
            IconButton(
              tooltip: 'Download selected',
              icon: const Icon(Icons.download),
              onPressed: () => _download(selectedEntries),
            ),
          if (_selected.isEmpty && _allowUploads && _results == null)
            IconButton(
              tooltip: 'New folder',
              icon: const Icon(Icons.create_new_folder_outlined),
              onPressed: _newFolder,
            ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'hidden') {
                app.settings.showHidden = !showHidden;
                setState(() {});
              }
              if (v == 'all') setState(() => _selected.addAll(visible.map((e) => e.path)));
              if (v == 'downloads') openLocal((await Settings.downloadsDir()).path);
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                value: 'hidden',
                checked: showHidden,
                child: const Text('Show hidden files'),
              ),
              const PopupMenuItem(value: 'all', child: Text('Select all')),
              if (desktop) const PopupMenuItem(value: 'downloads', child: Text('Open my Downloads folder')),
            ],
          ),
        ],
      ),
      body: body,
      floatingActionButton: _root == null || !_allowUploads || _results != null
          ? null
          : FloatingActionButton.extended(
              onPressed: _showSendMenu,
              icon: const Icon(Icons.upload),
              label: Text('Send here${desktop ? ' (or drop files)' : ''}'),
            ),
    );
  }
}
