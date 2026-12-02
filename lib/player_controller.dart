import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

class Track {
  String path;
  String title;
  String? artist;
  String? album;
  String? albumArtist;
  String? genre;
  Duration? duration;
  int? bitrate;
  Uint8List? artwork;
  Uri? artUri; // cover saved as a file, handed to the media notification and read by the cover widgets
  int? fileSize; // size and modified time when the tags were read, to spot changed files
  int? modifiedMs;
  Track(this.path) : title = p.basenameWithoutExtension(path);

  Track clone() => Track(path)
    ..title = title
    ..artist = artist
    ..album = album
    ..albumArtist = albumArtist
    ..genre = genre
    ..duration = duration
    ..bitrate = bitrate
    ..artwork = artwork
    ..artUri = artUri
    ..fileSize = fileSize
    ..modifiedMs = modifiedMs;
}

class PlayerController extends ChangeNotifier {
  final player = AudioPlayer();
  List<Track> library = [];
  List<Track> queue = [];
  Set<String> favorites = {};
  Set<String> hiddenTracks = {};
  Map<String, List<String>> playlists = {}; // name -> file paths
  Map<String, Track> _index = {};
  ConcatenatingAudioSource? _source;
  bool scanning = false;
  bool _rescanQueued = false;
  bool _askedStorage = false;
  final Map<String, Track> _cache = {}; // path -> track with tags read
  static const _libraryCacheKey = 'scannedLibraryV1';
  // Small list thumbnails, shared between tracks with the same cover.
  final Map<String, Future<Uint8List?>> _thumbs = {};
  // Full-size cover, only kept for the few tracks that were shown big.
  final Map<String, Future<Uint8List?>> _fullArt = {};
  static const _thumbPx = 160; // list/mini-player covers are <= 52 dp
  // Thumbnails need a GPU read-back per cover, which stalled the raster thread
  // in the profile trace, so they are off unless built with --dart-define=ART_THUMBS=true
  static const useThumbs = bool.fromEnvironment('ART_THUMBS');
  int? sleepMinutes;
  Timer? _sleep;

  /// Shuffle physically reorders [queue] (and the audio source) so the list
  /// shows exactly the order that will play. just_audio's own shuffle mode is
  /// never used, otherwise the list and the real playback order would differ.
  bool shuffled = false;
  List<Track>? _originalOrder; // queue order from before shuffle was turned on
  bool _reordering = false;
  Track? _pinned; // shown as the current song while the queue is being rebuilt

  static const _exts = {'.mp3', '.m4a', '.aac', '.flac', '.wav', '.ogg', '.opus', '.webm', '.mkv', '.mp4', '.m4v'};

  static bool _isWhatsAppAudioPath(String path) {
    final parts = p.split(p.normalize(path)).map((part) => part.toLowerCase());
    return parts.any((part) => part.contains('whatsapp'));
  }

  /// Where new downloads go: a normal shared folder (Music/Seal Player) that
  /// any file manager can open. Falls back to the app's private folder if the
  /// app isn't allowed to write there (e.g. all-files access not granted).
  static Future<Directory> downloadDir() async {
    if (Platform.isAndroid) {
      final shared = Directory('/storage/emulated/0/Music/Seal Player');
      try {
        await shared.create(recursive: true);
        final probe = File(p.join(shared.path, '.write_test'));
        await probe.writeAsString('');
        await probe.delete();
        return shared;
      } catch (e) {
        debugPrint('downloadDir: shared folder not writable, using private: $e');
      }
    }
    return _privateMusicDir();
  }

  /// App-private folder used by earlier versions (hidden inside Android/data).
  static Future<Directory> _privateMusicDir() async {
    final base = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
    final d = Directory(p.join(base.path, 'Music'));
    await d.create(recursive: true);
    return d;
  }

  Track? get current {
    if (_pinned != null) return _pinned;
    final i = player.currentIndex;
    return (i != null && i < queue.length) ? queue[i] : null;
  }

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    favorites = (prefs.getStringList('fav') ?? []).toSet();
    hiddenTracks = (prefs.getStringList('hiddenTracks') ?? []).toSet();
    final raw = prefs.getString('playlists');
    if (raw != null) {
      try {
        playlists = (jsonDecode(raw) as Map<String, dynamic>).map((k, v) => MapEntry(k, List<String>.from(v as List)));
      } catch (_) {}
    }
    // Make the last known library available before touching external storage.
    // This keeps the app usable while a slow or permission-blocked scan runs.
    final cached = prefs.getString(_libraryCacheKey);
    if (cached != null) {
      try {
        final entries = (jsonDecode(cached) as List).cast<Map<String, dynamic>>();
        library = entries.map(_trackFromJson).toList();
        _cache.addEntries(library.map((track) => MapEntry(track.path, track)));
        _index = {for (final track in library) track.path: track};
      } catch (e) {
        debugPrint('scan cache could not be loaded: $e');
      }
    }
    player.currentIndexStream.listen((_) {
      if (_pinned == null) notifyListeners(); // ignore index churn while reordering
    });
    player.shuffleModeEnabledStream.listen((_) => notifyListeners());
    player.loopModeStream.listen((_) => notifyListeners());
    player.speedStream.listen((_) => notifyListeners());
    await scan();
  }

  /// Requests whichever storage permission applies to this Android version.
  /// Requests that don't apply just return a harmless status.
  Future<void> _requestStorage() async {
    if (!Platform.isAndroid || _askedStorage) return;
    _askedStorage = true;
    await Permission.notification.request();
    await Permission.storage.request(); // Android 12 and below
    await Permission.audio.request(); // Android 13+
    if (!await Permission.manageExternalStorage.isGranted) {
      await Permission.manageExternalStorage.request(); // Android 11+ only
    }
    debugPrint(
      'storage=${await Permission.storage.status} '
      'audio=${await Permission.audio.status} '
      'manage=${await Permission.manageExternalStorage.status}',
    );
  }

  /// True if any storage permission that lets us read music is granted.
  Future<bool> _hasStorageAccess() async {
    if (!Platform.isAndroid) return true;
    return await Permission.manageExternalStorage.isGranted || await Permission.audio.isGranted || await Permission.storage.isGranted;
  }

  Directory? _artDir;

  /// Saves a cover to a persistent app folder (once per distinct image) so the
  /// notification and the cover widgets can load it by file URI. Returns null
  /// if it can't be saved.
  Future<Uri?> _artUriFor(Uint8List bytes) async {
    try {
      _artDir ??= await Directory(p.join((await getApplicationSupportDirectory()).path, 'notif_art')).create(recursive: true);
      final file = File(p.join(_artDir!.path, '${bytes.length}_${Object.hashAll(bytes)}.img'));
      if (!await file.exists()) await file.writeAsBytes(bytes, flush: true);
      return Uri.file(file.path);
    } catch (e) {
      debugPrint('notification art not saved: $e');
      return null;
    }
  }

  String _artKey(Uint8List b) {
    var h = b.length;
    final step = max(1, b.length ~/ 64);
    for (var i = 0; i < b.length; i += step) {
      h = (h * 31 + b[i]) & 0x3fffffff;
    }
    return '${b.length}:$h';
  }

  /// Downscaled copy of an embedded cover. Decoding happens on the engine's
  /// worker thread, and tracks sharing one album cover share one thumbnail.
  Future<Uint8List?> _thumbFor(Uint8List full) => _thumbs.putIfAbsent(_artKey(full), () async {
    try {
      final codec = await ui.instantiateImageCodec(full, targetWidth: _thumbPx);
      try {
        final frame = await codec.getNextFrame();
        final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
        frame.image.dispose();
        return data?.buffer.asUint8List();
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  });

  /// Full-size cover for the big Now Playing image, read lazily.
  Future<Uint8List?> fullArtwork(Track t) {
    if (_fullArt.length > 3) _fullArt.remove(_fullArt.keys.first);
    return _fullArt.putIfAbsent(t.path, () async {
      await Future<void>.delayed(Duration.zero); // never block a build
      try {
        final md = readMetadata(File(t.path), getImage: true);
        return md.pictures.isEmpty ? null : md.pictures.first.bytes;
      } catch (_) {
        return null;
      }
    });
  }

  /// Uses the embedded title/artist/album tags when present,
  /// otherwise keeps the filename as the title.
  Future<Track> _load(String path) async {
    final t = Track(path);
    try {
      final stat = await File(path).stat();
      t.fileSize = stat.size;
      t.modifiedMs = stat.modified.millisecondsSinceEpoch;
    } catch (_) {}
    try {
      final md = await Future.value(readMetadata(File(path), getImage: true));
      final title = md.title?.trim();
      final artist = md.artist?.trim();
      final album = md.album?.trim();
      final albumArtist = md.albumArtist?.trim();
      if (title != null && title.isNotEmpty) t.title = title;
      if (artist != null && artist.isNotEmpty) t.artist = artist;
      if (album != null && album.isNotEmpty) t.album = album;
      if (albumArtist != null && albumArtist.isNotEmpty) {
        t.albumArtist = albumArtist;
      }
      t.genre = md.genres.isEmpty ? null : md.genres.join(', ');
      t.duration = md.duration;
      t.bitrate = md.bitrate;
      // The cover lives in a file (artUri) and the widgets read it from there,
      // so full-size bytes are only kept in memory if that file couldn't be saved.
      if (md.pictures.isNotEmpty) {
        final full = md.pictures.first.bytes;
        t.artUri = await _artUriFor(full);
        if (useThumbs) {
          t.artwork = await _thumbFor(full);
        } else if (t.artUri == null) {
          t.artwork = full;
        }
      }
    } catch (_) {
      // unsupported format or no tags: filename fallback
    }
    return t;
  }

  Track _trackFromJson(Map<String, dynamic> json) {
    final track = Track(json['path'] as String)
      ..title = json['title'] as String? ?? p.basenameWithoutExtension(json['path'] as String)
      ..artist = json['artist'] as String?
      ..album = json['album'] as String?
      ..albumArtist = json['albumArtist'] as String?
      ..genre = json['genre'] as String?
      ..duration = json['durationMs'] == null ? null : Duration(milliseconds: json['durationMs'] as int)
      ..bitrate = json['bitrate'] as int?
      ..fileSize = json['size'] as int?
      ..modifiedMs = json['modifiedMs'] as int?;
    final artPath = json['artPath'] as String?;
    if (artPath != null) track.artUri = Uri.file(artPath);
    return track;
  }

  Map<String, dynamic> _trackToJson(Track track) {
    return {
      'path': track.path,
      'title': track.title,
      'artist': track.artist,
      'album': track.album,
      'albumArtist': track.albumArtist,
      'genre': track.genre,
      'durationMs': track.duration?.inMilliseconds,
      'bitrate': track.bitrate,
      'artPath': track.artUri?.toFilePath(),
      'size': track.fileSize,
      'modifiedMs': track.modifiedMs,
    };
  }

  Future<void> _saveLibraryCache() async {
    try {
      final entries = library.map(_trackToJson).toList();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_libraryCacheKey, jsonEncode(entries));
    } catch (e) {
      debugPrint('scan cache could not be saved: $e');
    }
  }

  Future<void> scan() async {
    if (scanning) {
      _rescanQueued = true; // run again once the current scan finishes
      return;
    }
    scanning = true;
    notifyListeners();
    try {
      await _scanOnce();
    } catch (e, st) {
      debugPrint('scan failed: $e\n$st');
    } finally {
      // Always reset, otherwise one failed scan would block every later one.
      scanning = false;
      notifyListeners();
    }
    if (_rescanQueued) {
      _rescanQueued = false;
      await scan();
    }
  }

  Future<void> _scanOnce() async {
    // A permission request that never returns must not freeze the scan.
    await _requestStorage().timeout(
      const Duration(seconds: 20),
      onTimeout: () => debugPrint('scan: permission request is slow, scanning anyway'),
    );

    final roots = [
      await downloadDir(),
      await _privateMusicDir(), // older downloads
      Directory('/storage/emulated/0/Music'),
      Directory('/storage/emulated/0/Download'),
      Directory('/storage/emulated/0/Download/Seal/Audio'),
      Directory('/storage/emulated/0/Download/Seal/fav songs'),
    ];
    final found = <String>{};
    for (final dir in roots) {
      try {
        if (!await dir.exists()) {
          debugPrint('scan: missing or not accessible: ${dir.path}');
          continue;
        }
        await for (final e in dir.list(recursive: true, followLinks: false)) {
          if (e is File && !_isWhatsAppAudioPath(e.path) && _exts.contains(p.extension(e.path).toLowerCase())) {
            found.add(e.path);
          }
        }
      } catch (e) {
        debugPrint('scan: error in ${dir.path}: $e');
      }
    }
    // Without storage access the folders look empty; keep the cached library
    // instead of replacing it with nothing.
    if (found.isEmpty && library.isNotEmpty && !await _hasStorageAccess()) {
      debugPrint('scan: no storage access, keeping the cached library');
      return;
    }
    final cachedEntries = <String, Map<String, dynamic>>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_libraryCacheKey);
      if (raw != null) {
        for (final item in (jsonDecode(raw) as List).cast<Map<String, dynamic>>()) {
          cachedEntries[item['path'] as String] = item;
        }
      }
    } catch (_) {}
    final tracks = <Track>[];
    var n = 0;
    for (final path in found) {
      final cachedTrack = _cache[path];
      final cachedEntry = cachedEntries[path];
      var unchanged = false;
      if (cachedEntry != null) {
        try {
          final stat = await File(path).stat();
          unchanged = stat.size == cachedEntry['size'] && stat.modified.millisecondsSinceEpoch == cachedEntry['modifiedMs'];
        } catch (_) {}
      }
      Track? track;
      if (cachedEntry != null && !unchanged) {
        track = null; // file changed on disk since it was cached: read its tags again
      } else if (cachedTrack != null) {
        track = cachedTrack;
      } else if (cachedEntry != null) {
        track = _trackFromJson(cachedEntry);
      }
      // The saved cover file is gone (cleared by the system, say): reload to rebuild it.
      final art = track?.artUri;
      if (art != null && !await File(art.toFilePath()).exists()) track = null;
      track ??= await _load(path);
      _cache[path] = track;
      tracks.add(track);
      if (++n % 20 == 0) await Future.delayed(Duration.zero); // keep UI smooth
    }
    library = tracks..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    _index = {for (final t in library) t.path: t};
    await _saveLibraryCache();
  }

  AudioSource _src(Track t) => AudioSource.uri(
    Uri.file(t.path),
    tag: MediaItem(id: t.path, title: t.title, artist: t.artist, album: t.album, artUri: t.artUri),
  );

  Future<void> playQueue(List<Track> tracks, int index) async {
    if (tracks.isEmpty) return;
    var nextQueue = List<Track>.of(tracks);
    var startIndex = index;
    List<Track>? original;
    if (shuffled && nextQueue.length > 1 && index >= 0 && index < nextQueue.length) {
      // Shuffle before building the source so the list never shows an
      // in-between order: chosen song first, everything else random.
      original = List<Track>.of(nextQueue);
      final first = nextQueue.removeAt(index);
      nextQueue.shuffle();
      nextQueue.insert(0, first);
      startIndex = 0;
    }
    final src = ConcatenatingAudioSource(children: [for (final t in nextQueue) _src(t)]);
    try {
      await player.setAudioSource(src, initialIndex: startIndex);
    } on PlayerException catch (e) {
      debugPrint('Unable to load track: ${e.message}');
      return;
    } catch (e) {
      debugPrint('Unable to load queue: $e');
      return;
    }
    queue = nextQueue;
    _source = src;
    _originalOrder = original;
    notifyListeners();
    unawaited(player.play());
  }

  Future<void> playShuffled(List<Track> tracks) async {
    if (tracks.isEmpty) return;
    shuffled = true; // playQueue shuffles the new queue, chosen song first
    notifyListeners();
    await playQueue(tracks, Random().nextInt(tracks.length));
  }

  void togglePlay() => player.playing ? player.pause() : player.play();

  Future<void> toggleShuffle() async {
    if (_reordering) return;
    _reordering = true;
    try {
      shuffled = !shuffled;
      notifyListeners();
      if (shuffled) {
        await _shuffleQueue();
      } else {
        await _restoreOrder();
      }
    } finally {
      _reordering = false;
    }
  }

  /// Keeps the playing song (so playback is never interrupted) and puts it
  /// first, followed by every other song in random order.
  Future<void> _shuffleQueue() async {
    final cur = player.currentIndex;
    if (_source == null || cur == null || cur < 0 || cur >= queue.length) {
      return;
    }
    _originalOrder = List<Track>.of(queue);
    final rest = [...queue.sublist(0, cur), ...queue.sublist(cur + 1)]..shuffle();
    await _rebuildAround(const [], rest);
  }

  /// Puts the queue back in the order it had before shuffle was turned on.
  /// Songs removed meanwhile are dropped; songs added meanwhile go at the end.
  Future<void> _restoreOrder() async {
    final orig = _originalOrder;
    _originalOrder = null;
    final cur = player.currentIndex;
    if (orig == null || _source == null || cur == null || cur < 0 || cur >= queue.length) {
      return;
    }
    final now = queue[cur];
    final inQueue = Set<Track>.identity()..addAll(queue);
    final ordered = [
      for (final t in orig)
        if (inQueue.contains(t)) t,
    ];
    final known = Set<Track>.identity()..addAll(ordered);
    ordered.addAll(queue.where((t) => !known.contains(t)));
    final k = ordered.indexWhere((t) => identical(t, now));
    if (k < 0) return;
    await _rebuildAround(ordered.sublist(0, k), ordered.sublist(k + 1));
  }

  /// Replaces everything except the playing song with [before] and [after].
  Future<void> _rebuildAround(List<Track> before, List<Track> after) async {
    final src = _source;
    final cur = player.currentIndex;
    if (src == null || cur == null || cur < 0 || cur >= queue.length) return;
    final now = queue[cur];
    _pinned = now; // keep the UI on this song while the source is rewritten
    try {
      if (cur + 1 < queue.length) await src.removeRange(cur + 1, queue.length);
      if (cur > 0) await src.removeRange(0, cur);
      if (before.isNotEmpty) await src.insertAll(0, [for (final t in before) _src(t)]);
      if (after.isNotEmpty) await src.addAll([for (final t in after) _src(t)]);
      queue = [...before, now, ...after];
    } finally {
      _pinned = null;
    }
    notifyListeners();
  }

  void cycleLoop() {
    const order = [LoopMode.off, LoopMode.all, LoopMode.one];
    player.setLoopMode(order[(order.indexOf(player.loopMode) + 1) % 3]);
  }

  void setSleep(int? minutes) {
    _sleep?.cancel();
    sleepMinutes = minutes;
    if (minutes != null) {
      _sleep = Timer(Duration(minutes: minutes), () {
        player.pause();
        sleepMinutes = null;
        notifyListeners();
      });
    }
    notifyListeners();
  }

  Future<void> toggleFavorite(Track t) async {
    favorites.contains(t.path) ? favorites.remove(t.path) : favorites.add(t.path);
    (await SharedPreferences.getInstance()).setStringList('fav', favorites.toList());
    notifyListeners();
  }

  Future<void> hideTracks(Iterable<Track> tracks) async {
    final paths = tracks.map((track) => track.path).toSet();
    if (paths.isEmpty) return;
    hiddenTracks.addAll(paths);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('hiddenTracks', hiddenTracks.toList());
    notifyListeners();
  }

  Future<void> unhideTrack(String path) async {
    if (!hiddenTracks.remove(path)) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('hiddenTracks', hiddenTracks.toList());
    await scan();
  }

  /// Unhides several songs at once. Hidden songs stay in [library] (the pages
  /// just filter them out), so no rescan is needed.
  Future<void> unhideTracks(Iterable<String> paths) async {
    final toRemove = paths.toList(); // copy: [paths] may be a view of hiddenTracks
    final before = hiddenTracks.length;
    hiddenTracks.removeAll(toRemove);
    if (hiddenTracks.length == before) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('hiddenTracks', hiddenTracks.toList());
    notifyListeners();
  }

  Future<void> delete(Track t) async {
    try {
      await File(t.path).delete();
    } catch (_) {}
    for (final l in playlists.values) {
      l.remove(t.path);
    }
    await _savePlaylists();
    await scan();
  }

  // ---------------- queue ----------------

  /// Inserts right after the current song.
  Future<void> playNext(Track t) async {
    final src = _source;
    if (src == null || queue.isEmpty) return playQueue([t], 0);
    final at = (player.currentIndex ?? -1) + 1;
    queue.insert(at, t.clone());
    await src.insert(at, _src(t));
    await _resumeIfFinished();
    notifyListeners();
  }

  Future<void> addToQueue(Track t) async {
    final src = _source;
    if (src == null || queue.isEmpty) return playQueue([t], 0);
    queue.add(t.clone());
    await src.add(_src(t));
    await _resumeIfFinished();
    notifyListeners();
  }

  Future<void> _resumeIfFinished() async {
    if (player.processingState == ProcessingState.completed) {
      await player.seekToNext();
      unawaited(player.play());
    }
  }

  Future<void> moveInQueue(int from, int to) async {
    final src = _source;
    if (src == null) return;
    queue.insert(to, queue.removeAt(from));
    await src.move(from, to);
    notifyListeners();
  }

  Future<void> removeFromQueue(int i) async {
    final src = _source;
    if (src == null || i < 0 || i >= queue.length) return;
    queue.removeAt(i);
    await src.removeAt(i);
    notifyListeners();
  }

  Future<void> clearQueue() async {
    final src = _source;
    if (src == null || queue.isEmpty) return;
    await player.stop();
    await src.clear();
    queue.clear();
    _source = null;
    _originalOrder = null;
    notifyListeners();
  }

  Future<void> jumpTo(int i) async {
    await player.seek(Duration.zero, index: i);
    unawaited(player.play());
  }

  // ---------------- playlists ----------------

  Future<void> _savePlaylists() async => (await SharedPreferences.getInstance()).setString('playlists', jsonEncode(playlists));

  List<Track> tracksOf(String name) => [
    for (final path in playlists[name] ?? const <String>[])
      if (_index[path] != null) _index[path]!,
  ];

  Future<bool> createPlaylist(String name, {Track? add}) async {
    name = name.trim();
    if (name.isEmpty || playlists.containsKey(name)) return false;
    playlists[name] = [if (add != null) add.path];
    await _savePlaylists();
    notifyListeners();
    return true;
  }

  Future<bool> renamePlaylist(String old, String name) async {
    name = name.trim();
    if (name.isEmpty || playlists.containsKey(name)) return false;
    playlists = {for (final e in playlists.entries) (e.key == old ? name : e.key): e.value};
    await _savePlaylists();
    notifyListeners();
    return true;
  }

  Future<void> deletePlaylist(String name) async {
    playlists.remove(name);
    await _savePlaylists();
    notifyListeners();
  }

  /// Returns false if the song was already in the playlist.
  Future<bool> addToPlaylist(String name, Track t) async {
    final l = playlists[name];
    if (l == null || l.contains(t.path)) return false;
    l.add(t.path);
    await _savePlaylists();
    notifyListeners();
    return true;
  }

  Future<void> addManyToPlaylist(String name, Iterable<String> paths) async {
    final l = playlists[name];
    if (l == null) return;
    for (final p in paths) {
      if (!l.contains(p)) l.add(p);
    }
    await _savePlaylists();
    notifyListeners();
  }

  Future<void> removeFromPlaylist(String name, Track t) async {
    playlists[name]?.remove(t.path);
    await _savePlaylists();
    notifyListeners();
  }

  Future<void> editTrackTags(Track track, {required String title, required String artist, required String album, required String genre}) async {
    final oldPath = track.path;
    final oldFile = File(oldPath);
    final cleanTitle = title.trim();
    final newTitle = cleanTitle.isEmpty ? p.basenameWithoutExtension(oldPath) : cleanTitle.replaceAll(RegExp(r'[/\\]'), '_');
    final newPath = p.join(p.dirname(oldPath), '$newTitle${p.extension(oldPath)}');
    final pathChanged = p.normalize(newPath) != p.normalize(oldPath);

    if (pathChanged && await File(newPath).exists()) {
      throw FileSystemException('A file with that name already exists.', newPath);
    }

    // Write tags first so a tag-writing failure leaves the original filename intact.
    await Future<void>(() {
      updateMetadata(oldFile, (metadata) {
        metadata
          ..setTitle(cleanTitle)
          ..setArtist(artist.trim())
          ..setAlbum(album.trim())
          ..setGenres(genre.trim().isEmpty ? [] : [genre.trim()]);
      });
    });

    if (pathChanged) {
      await oldFile.rename(newPath);
      for (final playlistTracks in playlists.values) {
        for (var i = 0; i < playlistTracks.length; i++) {
          if (playlistTracks[i] == oldPath) playlistTracks[i] = newPath;
        }
      }
      if (favorites.remove(oldPath)) favorites.add(newPath);
      if (hiddenTracks.remove(oldPath)) hiddenTracks.add(newPath);
      _cache.remove(oldPath);
      _fullArt.remove(oldPath);
      track.path = newPath;
    }

    track
      ..title = newTitle
      ..artist = artist.trim().isEmpty ? null : artist.trim()
      ..album = album.trim().isEmpty ? null : album.trim()
      ..genre = genre.trim().isEmpty ? null : genre.trim();
    await _restat(track);
    _cache[track.path] = track;
    _index.remove(oldPath);
    _index[track.path] = track;
    for (final item in [...library, ...queue]) {
      if (item.path == oldPath && !identical(item, track)) {
        item
          ..path = track.path
          ..title = track.title
          ..artist = track.artist
          ..album = track.album
          ..albumArtist = track.albumArtist
          ..genre = track.genre
          ..fileSize = track.fileSize
          ..modifiedMs = track.modifiedMs;
      }
    }
    if (pathChanged) {
      await _savePlaylists();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('fav', favorites.toList());
      await prefs.setStringList('hiddenTracks', hiddenTracks.toList());
    }
    notifyListeners();
  }

  Future<void> editTrackCover(Track track, String imagePath) async {
    final imageFile = File(imagePath);
    final ext = p.extension(imagePath).toLowerCase();
    final mime = switch (ext) {
      '.jpg' || '.jpeg' => 'image/jpeg',
      '.png' => 'image/png',
      _ => null,
    };
    if (mime == null) throw const FormatException('Choose a JPG or PNG image.');
    final bytes = await imageFile.readAsBytes();
    await Future<void>(() {
      updateMetadata(File(track.path), (metadata) {
        metadata.setPictures([Picture(bytes, mime, PictureType.coverFront)]);
      });
    });
    final thumb = useThumbs ? (await _thumbFor(bytes) ?? bytes) : bytes;
    final artUri = await _artUriFor(bytes);
    // Widgets read the cover from its file; keep bytes only if that failed.
    final inMemory = (useThumbs || artUri == null) ? thumb : null;
    track.artwork = inMemory;
    track.artUri = artUri;
    await _restat(track); // tags were just rewritten, so size/time changed
    _fullArt[track.path] = Future.value(bytes);
    _cache[track.path] = track;
    for (final item in [...library, ...queue]) {
      if (item.path == track.path) {
        item.artwork = inMemory;
        item.artUri = artUri;
        item.fileSize = track.fileSize;
        item.modifiedMs = track.modifiedMs;
      }
    }
    notifyListeners();
  }

  /// Re-reads a file's size and modified time after the app itself changed it,
  /// so the next scan doesn't mistake our own edit for an outside change.
  Future<void> _restat(Track t) async {
    try {
      final stat = await File(t.path).stat();
      t.fileSize = stat.size;
      t.modifiedMs = stat.modified.millisecondsSinceEpoch;
    } catch (_) {}
  }

  Future<void> refreshTrack(Track track) async {
    final refreshed = await _load(track.path);
    track
      ..title = refreshed.title
      ..artist = refreshed.artist
      ..album = refreshed.album
      ..albumArtist = refreshed.albumArtist
      ..genre = refreshed.genre
      ..duration = refreshed.duration
      ..bitrate = refreshed.bitrate
      ..artwork = refreshed.artwork
      ..artUri = refreshed.artUri
      ..fileSize = refreshed.fileSize
      ..modifiedMs = refreshed.modifiedMs;
    _cache[track.path] = track;
    notifyListeners();
  }

  Future<void> reorderPlaylist(String name, int oldIndex, int newIndex) async {
    final tracks = playlists[name];
    if (tracks == null || oldIndex < 0 || oldIndex >= tracks.length) return;
    if (newIndex > oldIndex) newIndex--;
    if (newIndex < 0 || newIndex >= tracks.length) return;
    final path = tracks.removeAt(oldIndex);
    tracks.insert(newIndex, path);
    await _savePlaylists();
    notifyListeners();
  }

  @override
  void dispose() {
    _sleep?.cancel();
    player.dispose();
    super.dispose();
  }
}
