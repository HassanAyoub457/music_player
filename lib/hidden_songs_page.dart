import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import 'player_controller.dart';
import 'track_artwork.dart';
import 'track_menu.dart' show confirm;
import 'widgets.dart' show MiniPlayer;

/// Songs hidden from the library, with a way to bring them back.
class HiddenSongsPage extends StatelessWidget {
  const HiddenSongsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<PlayerController>();
    final byPath = {for (final t in c.library) t.path: t};
    String titleOf(String path) => byPath[path]?.title ?? p.basenameWithoutExtension(path);
    final paths = c.hiddenTracks.toList()..sort((a, b) => titleOf(a).toLowerCase().compareTo(titleOf(b).toLowerCase()));

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hidden songs'),
        actions: [
          if (paths.isNotEmpty)
            TextButton(
              onPressed: () async {
                final ok = await confirm(context, 'Unhide all songs?', '${paths.length} songs will show up in your library again.', 'Unhide all');
                if (ok) await c.unhideTracks(paths);
              },
              child: const Text('Unhide all'),
            ),
        ],
      ),
      body: paths.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text('No hidden songs.\nSelect songs in the library and tap the eye icon to hide them.', textAlign: TextAlign.center),
              ),
            )
          : ListView.builder(
              itemCount: paths.length,
              itemBuilder: (_, i) {
                final path = paths[i];
                final t = byPath[path];
                return ListTile(
                  leading: t != null ? TrackArtwork(bytes: t.artwork, artUri: t.artUri) : const Icon(Icons.music_off),
                  title: Text(titleOf(path), maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(t == null ? 'File not found' : (t.artist ?? ''), maxLines: 1, overflow: TextOverflow.ellipsis),
                  // Tapping plays it, so you can check what a hidden song is.
                  onTap: t == null ? null : () => c.playQueue([t], 0),
                  trailing: IconButton(tooltip: 'Unhide', icon: const Icon(Icons.visibility_outlined), onPressed: () => c.unhideTracks([path])),
                );
              },
            ),
      bottomNavigationBar: c.current == null ? null : const MiniPlayer(),
    );
  }
}
