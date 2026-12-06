import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/peer_client.dart';
import '../core/protocol.dart';
import '../core/settings.dart';
import '../main.dart';
import 'browser_page.dart';
import 'common.dart';
import 'transfers_view.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final active = app.activeTransfers;
        final destinations = [
          (Icons.devices_outlined, Icons.devices, 'Devices'),
          (Icons.share_outlined, Icons.share, 'Share this device'),
          (Icons.swap_vert_outlined, Icons.swap_vert, 'Transfers'),
        ];
        Widget icon(int i, bool selected) {
          final d = destinations[i];
          final w = Icon(selected ? d.$2 : d.$1);
          if (i == 1 && app.sharing) {
            return Badge(backgroundColor: Colors.green, smallSize: 8, child: w);
          }
          if (i == 2 && active > 0) return Badge(label: Text('$active'), child: w);
          return w;
        }

        final body = switch (_tab) {
          0 => const DevicesView(),
          1 => const ShareView(),
          _ => const TransfersView(),
        };
        final wide = MediaQuery.sizeOf(context).width >= 720;
        if (wide) {
          return Scaffold(
            body: Row(
              children: [
                NavigationRail(
                  selectedIndex: _tab,
                  onDestinationSelected: (i) => setState(() => _tab = i),
                  labelType: NavigationRailLabelType.all,
                  leading: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Icon(Icons.lan_outlined, size: 32),
                  ),
                  destinations: [
                    for (var i = 0; i < destinations.length; i++)
                      NavigationRailDestination(
                        icon: icon(i, false),
                        selectedIcon: icon(i, true),
                        label: Text(destinations[i].$3),
                      ),
                  ],
                ),
                const VerticalDivider(width: 1),
                Expanded(child: body),
              ],
            ),
          );
        }
        return Scaffold(
          body: body,
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (i) => setState(() => _tab = i),
            destinations: [
              for (var i = 0; i < destinations.length; i++)
                NavigationDestination(
                  icon: icon(i, false),
                  selectedIcon: icon(i, true),
                  label: destinations[i].$3,
                ),
            ],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Devices

class DevicesView extends StatelessWidget {
  const DevicesView({super.key});

  Future<void> _addByAddress(BuildContext context) async {
    final ctrl = TextEditingController();
    final address = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Add device by IP address'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '192.168.1.20  or  192.168.1.20:$kDefaultPort',
            helperText: 'Shown on the other device under "Share this device"',
          ),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Add')),
        ],
      ),
    );
    if (address == null || address.trim().isEmpty || !context.mounted) return;
    final info = await app.addManualPeer(address);
    if (!context.mounted) return;
    showSnack(
      context,
      info == null
          ? 'No LocalFiles device answered at $address. Is sharing turned on there?'
          : 'Added ${info.name}',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Devices on this network'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh),
            onPressed: () => app.discovery.refresh(),
          ),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'ip') return _addByAddress(context);
              if (v == 'scan') {
                final n = await app.discovery.scanSubnet();
                if (context.mounted) showSnack(context, 'Scan finished: $n device(s) answered');
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'ip', child: Text('Add by IP address…')),
              PopupMenuItem(value: 'scan', child: Text('Scan network')),
            ],
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: app.discovery,
        builder: (context, _) {
          final peers = app.discovery.peers;
          return ListView(
            padding: const EdgeInsets.all(12),
            children: [
              if (app.discovery.scanning) const LinearProgressIndicator(),
              if (app.discovery.lastError != null)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.warning_amber),
                    title: Text(app.discovery.lastError!),
                    subtitle: const Text('You can still add devices by IP address or scan the network.'),
                  ),
                ),
              if (peers.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 24),
                  child: Column(
                    children: [
                      const Icon(Icons.wifi_find, size: 56),
                      const SizedBox(height: 12),
                      Text('Looking for devices…', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      const Text(
                        'Open LocalFiles on your other devices and turn on "Share this device". '
                        'They need to be on the same Wi-Fi or network.',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        spacing: 8,
                        children: [
                          OutlinedButton.icon(
                            onPressed: () => _addByAddress(context),
                            icon: const Icon(Icons.add),
                            label: const Text('Add by IP'),
                          ),
                          OutlinedButton.icon(
                            onPressed: app.discovery.scanning ? null : () => app.discovery.scanSubnet(),
                            icon: const Icon(Icons.radar),
                            label: const Text('Scan network'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              for (final peer in peers)
                Card(
                  child: ListTile(
                    leading: CircleAvatar(child: Icon(platformIcon(peer.platform))),
                    title: Text(peer.name),
                    subtitle: Text('${platformLabel(peer.platform)} · ${peer.address}'),
                    trailing: peer.manual
                        ? IconButton(
                            tooltip: 'Forget',
                            icon: const Icon(Icons.close),
                            onPressed: () => app.forgetManualPeer(peer),
                          )
                        : const Icon(Icons.chevron_right),
                    onTap: () => openPeer(context, peer),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// Signs in to a peer (asking for its PIN if needed) and opens its files.
Future<void> openPeer(BuildContext context, PeerInfo peer) async {
  final client = PeerClient(peer, clientName: app.settings.deviceName);
  final saved = app.settings.savedPins[peer.id];
  String? error;
  if (saved != null) {
    try {
      await client.login(saved);
    } on PeerException catch (e) {
      if (e.status == 401) app.settings.savePin(peer.id, null);
      error = e.status == 401 ? 'The saved PIN no longer works' : e.message;
    } catch (e) {
      error = 'Could not reach ${peer.name}: $e';
    }
  }
  while (client.token == null) {
    if (!context.mounted) return;
    final result = await showDialog<(String, bool)>(
      context: context,
      builder: (_) => _PinDialog(peer: peer, error: error),
    );
    if (result == null) {
      client.close();
      return;
    }
    try {
      await client.login(result.$1);
      if (result.$2) app.settings.savePin(peer.id, result.$1);
    } on PeerException catch (e) {
      error = e.message;
    } catch (e) {
      error = 'Could not reach ${peer.name}: $e';
    }
  }
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => BrowserPage(client: client)));
  client.close();
}

class _PinDialog extends StatefulWidget {
  const _PinDialog({required this.peer, this.error});
  final PeerInfo peer;
  final String? error;

  @override
  State<_PinDialog> createState() => _PinDialogState();
}

class _PinDialogState extends State<_PinDialog> {
  final _ctrl = TextEditingController();
  bool _remember = true;

  void _submit() => Navigator.pop(context, (_ctrl.text.trim(), _remember));

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Connect to ${widget.peer.name}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Enter the PIN shown on that device under "Share this device".'),
          const SizedBox(height: 12),
          TextField(
            controller: _ctrl,
            autofocus: true,
            obscureText: true,
            keyboardType: TextInputType.visiblePassword,
            decoration: InputDecoration(labelText: 'PIN', errorText: widget.error),
            onSubmitted: (_) => _submit(),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _remember,
            onChanged: (v) => setState(() => _remember = v ?? false),
            title: const Text('Remember on this device'),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _submit, child: const Text('Connect')),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Share this device

class ShareView extends StatelessWidget {
  const ShareView({super.key});

  Future<void> _editText(
    BuildContext context,
    String title,
    String initial,
    void Function(String) onSave, {
    bool pin = false,
  }) async {
    final ctrl = TextEditingController(text: initial);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: pin ? TextInputType.visiblePassword : TextInputType.text,
          decoration: InputDecoration(helperText: pin ? 'At least 4 characters' : null),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('Save')),
        ],
      ),
    );
    if (v == null) return;
    if (pin && v.trim().length < 4) {
      if (context.mounted) showSnack(context, 'PIN must be at least 4 characters');
      return;
    }
    if (v.trim().isNotEmpty) onSave(v.trim());
  }

  Future<void> _addFolder(BuildContext context) async {
    final dir = await FilePicker.getDirectoryPath(
      // ignore: deprecated_member_use
      dialogTitle: 'Choose a folder to share',
    );
    if (dir == null) return;
    if (!app.sharedFolders.contains(dir)) app.setSharedFolders([...app.sharedFolders, dir]);
  }

  Future<void> _importToShared(BuildContext context, FileType type) async {
    final res = await FilePicker.pickFiles(type: type);
    if (res.isEmpty || app.sharedFolders.isEmpty) return;
    final dest = app.sharedFolders.first;
    for (final f in res) {
      if (f.path == null) continue;
      await File(f.path!).copy(AppState.freeLocalPath(dest, f.name));
    }
    if (context.mounted) showSnack(context, 'Added ${res.length} file(s). Other devices can now see them.');
  }

  @override
  Widget build(BuildContext context) {
    final s = app.settings;
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Share this device')),
      body: ListenableBuilder(
        listenable: app,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.all(12),
          children: [
            Card(
              color: app.sharing ? theme.colorScheme.primaryContainer : null,
              child: SwitchListTile(
                secondary: Icon(app.sharing ? Icons.wifi_tethering : Icons.wifi_tethering_off),
                title: Text(
                  app.sharing ? 'Sharing is on' : 'Sharing is off',
                  style: theme.textTheme.titleMedium,
                ),
                subtitle: Text(
                  app.sharing
                      ? 'Devices on this network can see "${s.deviceName}" and open it with the PIN.'
                      : 'Turn on to let your other devices browse and send files to this one.',
                ),
                value: app.sharing,
                onChanged: (v) => v ? app.startSharing() : app.stopSharing(),
              ),
            ),
            if (app.serverError != null)
              Card(
                child: ListTile(leading: const Icon(Icons.error_outline), title: Text(app.serverError!)),
              ),
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const Icon(Icons.badge_outlined),
                    title: const Text('Device name'),
                    subtitle: Text(s.deviceName),
                    trailing: const Icon(Icons.edit_outlined),
                    onTap: () => _editText(context, 'Device name', s.deviceName, app.setDeviceName),
                  ),
                  ListTile(
                    leading: const Icon(Icons.pin_outlined),
                    title: const Text('PIN'),
                    subtitle: SelectableText(s.pin, style: theme.textTheme.headlineSmall),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Copy',
                          icon: const Icon(Icons.copy),
                          onPressed: () => Clipboard.setData(ClipboardData(text: s.pin)),
                        ),
                        IconButton(
                          tooltip: 'Change PIN',
                          icon: const Icon(Icons.edit_outlined),
                          onPressed: () => _editText(context, 'New PIN', s.pin, app.setPin, pin: true),
                        ),
                      ],
                    ),
                  ),
                  if (app.sharing)
                    ListTile(
                      leading: const Icon(Icons.router_outlined),
                      title: const Text('Address'),
                      subtitle: Text(
                        app.localAddresses.isEmpty
                            ? 'Port ${app.port}'
                            : app.localAddresses.map((a) => '$a:${app.port}').join('\n'),
                      ),
                    ),
                  SwitchListTile(
                    secondary: const Icon(Icons.upload_outlined),
                    title: const Text('Let other devices send files here'),
                    value: s.allowUploads,
                    onChanged: app.setAllowUploads,
                  ),
                ],
              ),
            ),
            Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  ListTile(
                    title: Text('Shared folders', style: theme.textTheme.titleMedium),
                    subtitle: Text(
                      Settings.isMobile
                          ? 'On a phone, LocalFiles shares its own folder. '
                                'Add files to it here, or from the Files app (On My iPhone › LocalFiles).'
                          : 'Other devices can browse everything inside these folders.',
                    ),
                  ),
                  for (final f in app.sharedFolders)
                    ListTile(
                      leading: const Icon(Icons.folder_shared_outlined),
                      title: Text(f, overflow: TextOverflow.ellipsis),
                      trailing: Settings.isMobile
                          ? null
                          : IconButton(
                              tooltip: 'Stop sharing this folder',
                              icon: const Icon(Icons.remove_circle_outline),
                              onPressed: () =>
                                  app.setSharedFolders(app.sharedFolders.where((x) => x != f).toList()),
                            ),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        if (!Settings.isMobile)
                          OutlinedButton.icon(
                            onPressed: () => _addFolder(context),
                            icon: const Icon(Icons.create_new_folder_outlined),
                            label: const Text('Add folder'),
                          ),
                        if (Settings.isMobile) ...[
                          OutlinedButton.icon(
                            onPressed: () => _importToShared(context, FileType.media),
                            icon: const Icon(Icons.photo_library_outlined),
                            label: const Text('Add photos/videos'),
                          ),
                          OutlinedButton.icon(
                            onPressed: () => _importToShared(context, FileType.any),
                            icon: const Icon(Icons.note_add_outlined),
                            label: const Text('Add files'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (app.sharing && app.connectedClients.isNotEmpty)
              Card(
                child: Column(
                  children: [
                    ListTile(title: Text('Connected', style: theme.textTheme.titleMedium)),
                    for (final c in app.connectedClients)
                      ListTile(leading: const Icon(Icons.link), title: Text(c), dense: true),
                  ],
                ),
              ),
            if (app.activity.isNotEmpty)
              Card(
                child: Column(
                  children: [
                    ListTile(title: Text('Recent activity', style: theme.textTheme.titleMedium)),
                    for (final a in app.activity.take(20))
                      ListTile(dense: true, title: Text(a.message), trailing: Text(formatDate(a.time))),
                  ],
                ),
              ),
            if (Platform.isIOS)
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  'Keep LocalFiles open while other devices use it: iOS pauses apps in the background.',
                ),
              ),
          ],
        ),
      ),
    );
  }
}
