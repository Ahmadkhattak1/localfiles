import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:open_filex/open_filex.dart';

import '../core/app_state.dart';
import '../core/protocol.dart';
import '../main.dart';

class TransfersView extends StatelessWidget {
  const TransfersView({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Transfers'),
        actions: [TextButton(onPressed: app.clearFinishedTransfers, child: const Text('Clear finished'))],
      ),
      body: ListenableBuilder(
        listenable: app,
        builder: (context, _) {
          if (app.transfers.isEmpty) {
            return const Center(child: Text('Nothing transferred yet.'));
          }
          return ListView.separated(
            padding: const EdgeInsets.all(12),
            itemCount: app.transfers.length,
            separatorBuilder: (_, _) => const SizedBox(height: 4),
            itemBuilder: (_, i) => TransferTile(transfer: app.transfers[i]),
          );
        },
      ),
    );
  }
}

class TransferTile extends StatelessWidget {
  const TransferTile({super.key, required this.transfer});
  final Transfer transfer;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: transfer,
      builder: (context, _) {
        final t = transfer;
        final down = t.direction == TransferDirection.download;
        final sizeText = t.total > 0
            ? '${formatBytes(t.done)} of ${formatBytes(t.total)}'
            : formatBytes(t.done);
        final status = switch (t.status) {
          TransferStatus.running => sizeText,
          TransferStatus.done => down ? 'Saved to ${t.localPath}' : 'Sent · ${formatBytes(t.done)}',
          TransferStatus.failed => 'Failed: ${t.error}',
          TransferStatus.cancelled => 'Cancelled',
        };
        return Card(
          child: ListTile(
            leading: Icon(
              down ? Icons.download : Icons.upload,
              color: t.status == TransferStatus.failed ? Theme.of(context).colorScheme.error : null,
            ),
            title: Text('${down ? 'From' : 'To'} ${t.peerName}: ${t.name}', overflow: TextOverflow.ellipsis),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (t.status == TransferStatus.running) ...[
                  const SizedBox(height: 4),
                  LinearProgressIndicator(value: t.fraction),
                  const SizedBox(height: 4),
                ],
                Text(status, maxLines: 2, overflow: TextOverflow.ellipsis),
              ],
            ),
            trailing: switch (t.status) {
              TransferStatus.running => IconButton(
                tooltip: 'Cancel',
                icon: const Icon(Icons.close),
                onPressed: () => t.cancelRequested = true,
              ),
              TransferStatus.done when down && t.localPath != null => IconButton(
                tooltip: 'Open',
                icon: const Icon(Icons.open_in_new),
                onPressed: () => openLocal(t.localPath!),
              ),
              _ => null,
            },
          ),
        );
      },
    );
  }
}

Future<void> openLocal(String path) async {
  if (Platform.isMacOS && FileSystemEntity.isDirectorySync(path)) {
    await Process.run('open', [path]);
    return;
  }
  await OpenFilex.open(path);
}

/// Opens the folder that contains [path] in Finder / Explorer.
Future<void> revealLocal(String path) async {
  if (Platform.isMacOS) {
    await Process.run('open', ['-R', path]);
  } else if (Platform.isWindows) {
    await Process.run('explorer.exe', ['/select,', path]);
  } else {
    await OpenFilex.open(File(path).parent.path);
  }
}
