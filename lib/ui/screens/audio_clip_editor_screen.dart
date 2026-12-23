import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../audio/audio_clip_service.dart';
import '../../audio/audio_duration.dart';
import '../../audio/recording_highlights.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../recording_navigation.dart';
import '../widgets/widgets.dart';
import 'recording_detail_screen.dart';

enum _Audition { none, selection, full }

enum _DragMode { none, start, end, move, scrub }

/// Full-screen clip editor for one local recording.
///
/// Gestures mirror common mobile editors: drag either handle to trim, tap the
/// waveform to move the playhead, drag inside the selection to move the whole
/// range. Stepper buttons and "set to playhead" actions provide a precise,
/// non-gesture path that is easier to discover and to use with switch access.
class AudioClipEditorScreen extends StatefulWidget {
  const AudioClipEditorScreen({
    super.key,
    required this.path,
    this.fileId,
    required this.title,
  });

  final String path;
  final int? fileId;
  final String title;

  @override
  State<AudioClipEditorScreen> createState() => _AudioClipEditorScreenState();
}

class _AudioClipEditorScreenState extends State<AudioClipEditorScreen> {
  late final RecorderController _c;

  Duration? _total;
  List<double>? _peaks;
  bool _peaksLoading = true;
  bool _loadFailed = false;
  bool _selectionReady = false;

  Duration _start = Duration.zero;
  Duration _end = Duration.zero;
  Duration _playhead = Duration.zero;

  bool _loop = true;
  _Audition _audition = _Audition.none;
  bool _saving = false;
  bool _sharing = false;
  String? _justSavedPath;
  final Map<String, String> _savedByRange = {};
  List<SavedAudioClip> _clips = const [];
  List<int> _highlights = const [];

  _DragMode _dragMode = _DragMode.none;
  Duration _dragAnchor = Duration.zero;
  Duration _dragStart = Duration.zero;
  DateTime _lastScrubSeek = DateTime(0);
  bool _loopSeekInFlight = false;
  bool _wasPlaying = false;
  bool _wasLoaded = false;
  Duration _lastPosition = Duration.zero;

  static const _minimum = Duration(seconds: 1);
  static const _snap = Duration(milliseconds: 100);

  Duration get _totalOrZero => _total ?? Duration.zero;
  Duration get _selectionLength => _end - _start;
  bool get _isFullRange =>
      _selectionReady &&
      _total != null &&
      _start == Duration.zero &&
      _end == _total;
  bool get _canExport =>
      _selectionReady &&
      !_isFullRange &&
      _selectionLength >= _minimum &&
      !_saving &&
      !_sharing;
  bool get _selectionPlaying => _audition == _Audition.selection && _wasPlaying;
  bool get _fullPlaying => _audition == _Audition.full && _wasPlaying;

  @override
  void initState() {
    super.initState();
    _c = context.read<RecorderController>();
    _c.addListener(_onControllerChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _c.removeListener(_onControllerChanged);
    if (_audition == _Audition.selection) {
      unawaited(_c.pause());
    }
    super.dispose();
  }

  Future<void> _load() async {
    final duration = await AudioDuration.read(widget.path);
    await _c.prepareExported(widget.path, fileId: widget.fileId);
    var total = duration;
    if ((total == null || total <= Duration.zero) &&
        _c.isTrackLoaded(widget.path, widget.fileId) &&
        _c.duration > Duration.zero) {
      total = _c.duration;
    }
    List<double>? peaks;
    try {
      peaks = await AudioClipService.readPeaks(widget.path);
    } catch (_) {
      peaks = null;
    }
    var clips = const <SavedAudioClip>[];
    try {
      clips = await _c.clipsForPath(widget.path);
    } catch (_) {}
    var highlights = const <int>[];
    final fileId = widget.fileId;
    if (fileId != null) {
      try {
        highlights = await readRecordingHighlights(widget.path, fileId);
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _peaksLoading = false;
      _peaks = peaks;
      _clips = clips;
      _highlights = highlights;
      _exportedPathsKey = _c.exportedPaths.join('\u0001');
      if (total != null && total > Duration.zero) {
        _total = total;
        if (!_selectionReady) {
          _start = Duration.zero;
          _end = total;
        } else {
          // The user may already have trimmed (controls unlock as soon as
          // the player reports a duration, before peaks finish loading).
          // Preserve that selection, only clamping it to the loaded total.
          var s = _start;
          var e = _end;
          if (s < Duration.zero) s = Duration.zero;
          if (s > total - _minimum) s = total - _minimum;
          if (e < s + _minimum) e = s + _minimum;
          if (e > total) e = total;
          if (e - s < _minimum && total >= _minimum) {
            s = total - _minimum;
            e = total;
          }
          _start = s;
          _end = e;
        }
        _selectionReady = true;
        _loadFailed = false;
        if (_c.isTrackLoaded(widget.path, widget.fileId)) {
          _playhead = _c.position;
          _wasPlaying = _c.isPlaying;
          _wasLoaded = true;
        }
      } else {
        _loadFailed = true;
      }
    });
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final c = _c;
    final loaded = c.isTrackLoaded(widget.path, widget.fileId);
    final pos = loaded ? c.position : _playhead;
    final playing = loaded && c.isPlaying;
    var changed = false;
    if (_total == null && loaded && c.duration > Duration.zero) {
      _total = c.duration;
      if (!_selectionReady) {
        _start = Duration.zero;
        _end = c.duration;
        _selectionReady = true;
        _loadFailed = false;
      }
      changed = true;
    }
    if (loaded != _wasLoaded || playing != _wasPlaying || pos != _playhead) {
      changed = true;
    }
    // A clip deleted or renamed elsewhere (e.g. in its detail page, pushed
    // over this editor) changes the catalog; refresh the saved-clips list
    // instead of showing stale entries.
    final pathsKey = c.exportedPaths.join('\u0001');
    if (_exportedPathsKey != null && pathsKey != _exportedPathsKey) {
      _exportedPathsKey = pathsKey;
      unawaited(_refreshClips());
    }
    _enforceAudition(loaded: loaded, playing: playing, position: pos);
    _lastPosition = pos;
    _wasLoaded = loaded;
    _wasPlaying = playing;
    if (changed) {
      setState(() => _playhead = pos);
    }
  }

  void _enforceAudition({
    required bool loaded,
    required bool playing,
    required Duration position,
  }) {
    if (_audition != _Audition.selection || !loaded) return;
    if (playing && position >= _end) {
      if (_loopSeekInFlight) return;
      _loopSeekInFlight = true;
      if (_loop) {
        unawaited(
          _c.seekTo(_start).whenComplete(() => _loopSeekInFlight = false),
        );
      } else {
        _audition = _Audition.none;
        unawaited(_c.pause().whenComplete(() => _loopSeekInFlight = false));
      }
      return;
    }
    // The selection ends exactly at the file end: the player reports
    // "completed" (position reset to zero, not playing) instead of crossing
    // the end position. Restart only on that genuine completion signature —
    // selection reaching the file end, position reset to zero. An external
    // pause near the end leaves the position near the end and must not
    // restart playback.
    if (!playing &&
        _wasPlaying &&
        _loop &&
        position == Duration.zero &&
        _end >= _totalOrZero &&
        _lastPosition >= _end - const Duration(milliseconds: 300) &&
        _lastPosition > _start &&
        !_loopSeekInFlight) {
      _loopSeekInFlight = true;
      unawaited(
        _restartSelection().whenComplete(() => _loopSeekInFlight = false),
      );
    }
  }

  Future<void> _restartSelection() async {
    await _c.seekTo(_start);
    if (!mounted || _audition != _Audition.selection) return;
    setState(() => _playhead = _start);
    // just_audio's play() future only completes when playback stops, so
    // awaiting it here would keep _loopSeekInFlight set for the whole pass
    // and block the next loop (and any end moved earlier in the meantime).
    unawaited(_c.play());
  }

  void _notice(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    // Replace any queued toast instead of stacking behind it, and dismiss
    // automatically after a short interval.
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  static String _errorText(Object error) {
    if (error is StateError) return error.message;
    if (error is ArgumentError) return '${error.message ?? '参数不正确'}';
    return '操作失败，请重试';
  }

  static String _fmt(Duration value) {
    final ms = value.inMilliseconds < 0 ? 0 : value.inMilliseconds;
    final tenths = (ms % 1000) ~/ 100;
    final totalSeconds = ms ~/ 1000;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$mm:$ss.$tenths' : '$mm:$ss.$tenths';
  }

  Duration _snapTo(Duration value) {
    final total = _totalOrZero;
    final totalMs = total.inMilliseconds;
    var ms = value.inMilliseconds;
    // Exact bounds stay exact: snapping the total (e.g. 10.04 s) down to a
    // 100 ms grid would silently trim the end of the recording.
    if (ms <= 0) return Duration.zero;
    if (ms >= totalMs) return total;
    ms = (ms / _snap.inMilliseconds).round() * _snap.inMilliseconds;
    if (ms < 0) ms = 0;
    if (ms > totalMs) ms = totalMs;
    return Duration(milliseconds: ms);
  }

  void _applySelection(Duration start, Duration end) {
    if (!_selectionReady) return;
    final total = _totalOrZero;
    var s = start;
    var e = end;
    if (s < Duration.zero) s = Duration.zero;
    if (s > total - _minimum) s = total - _minimum;
    if (e < s + _minimum) e = s + _minimum;
    if (e > total) e = total;
    if (s == _start && e == _end) return;
    setState(() {
      _start = s;
      _end = e;
      _justSavedPath = null;
    });
  }

  /// Moves only the start edge (drag/stepper), stopping at the end edge.
  void _moveStart(Duration target) {
    if (!_selectionReady) return;
    var s = _snapTo(target);
    final latestStart = _end - _minimum;
    if (s > latestStart) s = latestStart;
    _applySelection(s, _end);
  }

  /// Moves only the end edge (drag/stepper), stopping at the start edge.
  void _moveEnd(Duration target) {
    if (!_selectionReady) return;
    var e = _snapTo(target);
    final earliestEnd = _start + _minimum;
    if (e < earliestEnd) e = earliestEnd;
    _applySelection(_start, e);
  }

  /// Moves the whole selection, preserving its exact length.
  void _moveRange(Duration newStart) {
    if (!_selectionReady) return;
    final length = _end - _start;
    var s = newStart;
    if (s < Duration.zero) s = Duration.zero;
    final maxStart = _totalOrZero - length;
    if (s > maxStart) s = maxStart;
    _applySelection(s, s + length);
  }

  /// Sets the start to the playhead even when the playhead is past the
  /// current end (marking a later clip): the end moves forward to keep a
  /// valid selection instead of clamping the start back before the end.
  void _setStartToPlayhead() {
    if (!_selectionReady) return;
    final t = _snapTo(_playhead);
    if (t + _minimum <= _end) {
      _applySelection(t, _end);
      return;
    }
    var s = t;
    final latestStart = _totalOrZero - _minimum;
    if (s > latestStart) s = latestStart;
    _applySelection(s, s + _minimum);
  }

  /// Mirror of [_setStartToPlayhead] for the end edge.
  void _setEndToPlayhead() {
    if (!_selectionReady) return;
    final t = _snapTo(_playhead);
    if (t - _minimum >= _start) {
      _applySelection(_start, t);
      return;
    }
    var e = t;
    if (e < _minimum) e = _minimum;
    _applySelection(e - _minimum, e);
  }

  void _setPlayingAudition(_Audition value) {
    if (_audition != value) {
      _audition = value;
      if (mounted) setState(() {});
    }
  }

  Future<void> _ensureLoaded() async {
    if (!_c.isTrackLoaded(widget.path, widget.fileId)) {
      await _c.prepareExported(widget.path, fileId: widget.fileId);
    }
  }

  Future<void> _seekPlayhead(Duration target, {bool fromScrub = false}) async {
    final snapped = _snapTo(target);
    if (mounted) setState(() => _playhead = snapped);
    if (fromScrub && _audition == _Audition.selection) {
      _audition = _Audition.full;
    }
    await _ensureLoaded();
    if (!_c.isTrackLoaded(widget.path, widget.fileId)) return;
    await _c.seekTo(snapped);
  }

  Future<void> _toggleSelectionPlayback() async {
    if (!_selectionReady) return;
    if (_audition == _Audition.selection && _c.isPlaying) {
      _setPlayingAudition(_Audition.none);
      await _c.pause();
      return;
    }
    await _ensureLoaded();
    if (!_c.isTrackLoaded(widget.path, widget.fileId)) {
      _notice('无法播放这段录音，请重新下载后重试');
      return;
    }
    // Seek first, with enforcement suppressed, and only then enter selection
    // audition. Otherwise the still-beyond-the-end playhead position during
    // the seek makes the listener pause (loop off) or fight the seek, and
    // playback ends up running past the selection with audition cleared.
    _loopSeekInFlight = true;
    try {
      await _c.seekTo(_start);
      if (!mounted) return;
      setState(() => _playhead = _start);
      _setPlayingAudition(_Audition.selection);
      unawaited(_c.play());
    } finally {
      _loopSeekInFlight = false;
    }
  }

  Future<void> _toggleFullPlayback() async {
    if (!_selectionReady) return;
    if (_audition == _Audition.full && _c.isPlaying) {
      _setPlayingAudition(_Audition.none);
      await _c.pause();
      return;
    }
    await _ensureLoaded();
    if (!_c.isTrackLoaded(widget.path, widget.fileId)) {
      _notice('无法播放这段录音，请重新下载后重试');
      return;
    }
    _setPlayingAudition(_Audition.full);
    // Not awaited: play() completes only when playback stops.
    unawaited(_c.play());
  }

  static String _rangeKeyFor(Duration start, Duration end) =>
      '${start.inMilliseconds}-${end.inMilliseconds}';

  /// Creates (or reuses) the clip for the range captured by the caller.
  /// The range is passed in explicitly so edits made while an earlier save
  /// is still running can never relabel that save's output as their own.
  Future<String> _ensureSavedClip(Duration start, Duration end) async {
    final key = _rangeKeyFor(start, end);
    final existing = _savedByRange[key];
    if (existing != null && await File(existing).exists()) return existing;
    final result = await _c.createClip(
      sourcePath: widget.path,
      sourceFileId: widget.fileId,
      start: start,
      end: end,
    );
    _savedByRange[key] = result.path;
    return result.path;
  }

  bool _refreshInFlight = false;
  bool _clipsStale = false;
  String? _exportedPathsKey;

  Future<void> _refreshClips() async {
    if (_refreshInFlight) {
      _clipsStale = true;
      return;
    }
    _refreshInFlight = true;
    try {
      do {
        _clipsStale = false;
        try {
          final clips = await _c.clipsForPath(widget.path);
          if (!mounted) return;
          setState(() => _clips = clips);
        } catch (_) {}
      } while (_clipsStale && mounted);
    } finally {
      _refreshInFlight = false;
    }
  }

  void _openClip(String path) {
    RecordingNavigation.open(
      context,
      RecordingReference(fileId: _c.fileIdFromPath(path), path: path),
    );
  }

  /// Shows the saved confirmation. The navigation handles are captured now,
  /// while this screen is mounted, because the snackbar outlives the editor:
  /// its action must not depend on this State's context after disposal.
  void _showSavedSnackBar(String path) {
    final reference = RecordingReference(
      fileId: _c.fileIdFromPath(path),
      path: path,
    );
    final navigationWidget =
        context
                .getElementForInheritedWidgetOfExactType<RecordingNavigation>()
                ?.widget
            as RecordingNavigation?;
    final onOpen = navigationWidget?.onOpen;
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        persist: false,
        duration: const Duration(seconds: 3),
        content: const Text('片段已保存，原录音保持不变'),
        action: SnackBarAction(
          label: '查看片段',
          onPressed: () {
            if (onOpen != null) {
              onOpen(reference);
            } else {
              navigator.push(
                MaterialPageRoute<void>(
                  builder: (_) => RecordingDetailScreen(reference: reference),
                ),
              );
            }
          },
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (!_canExport) return;
    final start = _start;
    final end = _end;
    setState(() {
      _saving = true;
      _justSavedPath = null;
    });
    try {
      final path = await _ensureSavedClip(start, end);
      if (!mounted) return;
      // Only celebrate inline when the user is still looking at the range
      // that was saved; edits made during the save keep their own range.
      if (_start == start && _end == end) {
        setState(() => _justSavedPath = path);
      }
      await _refreshClips();
      if (!mounted) return;
      HapticFeedback.lightImpact();
      _showSavedSnackBar(path);
    } catch (error) {
      _notice(_errorText(error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _share() async {
    if (!_canExport) return;
    final start = _start;
    final end = _end;
    setState(() => _sharing = true);
    try {
      final path = await _ensureSavedClip(start, end);
      final paths = await _c.prepareLocalSharePaths([path]);
      if (paths.isEmpty) throw StateError('找不到片段文件');
      if (!mounted) return;
      final box = context.findRenderObject() as RenderBox?;
      await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: widget.title,
          subject: '录音片段',
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
      if (!mounted) return;
      if (_start == start && _end == end) {
        setState(() => _justSavedPath = path);
      }
      await _refreshClips();
    } catch (error) {
      _notice(error is StateError ? error.message : '无法分享片段，请重试');
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  void _showHelp() {
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('剪辑帮助'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _HelpTip(
              icon: Icons.open_with_rounded,
              text: '拖动波形两端的把手，调整片段的开始和结束位置。',
            ),
            _HelpTip(
              icon: Icons.touch_app_outlined,
              text: '点按波形移动播放头；拖动选区内部可以整体移动范围。',
            ),
            _HelpTip(
              icon: Icons.my_location_rounded,
              text: '也可以用下方的步进按钮微调，或把当前播放位置设为起点 / 终点。',
            ),
            _HelpTip(
              icon: Icons.repeat_rounded,
              text: '试听时打开「循环」，选区会反复播放，方便听准边界。',
            ),
            _HelpTip(
              icon: Icons.save_alt_rounded,
              text: '保存后片段会成为一条新录音出现在本地列表中，原录音不会被修改。',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  // ── Waveform gestures ──────────────────────────────────────────────────

  double _frac(Duration value) {
    final totalMs = _totalOrZero.inMilliseconds;
    if (totalMs <= 0) return 0;
    return (value.inMilliseconds / totalMs).clamp(0.0, 1.0);
  }

  Duration _timeAt(double dx, double width) {
    if (width <= 0) return _playhead;
    final totalMs = _totalOrZero.inMilliseconds;
    final ms = (dx / width * totalMs).round();
    return _snapTo(Duration(milliseconds: ms));
  }

  void _onWaveformTap(double dx, double width) {
    if (!_selectionReady) return;
    unawaited(_seekPlayhead(_timeAt(dx, width), fromScrub: true));
  }

  double? _downX;

  void _onDragStart(double dx, double width) {
    if (!_selectionReady || width <= 0) return;
    // Drag-start details report the position where the drag was recognized
    // (already past the touch slop), so classify the gesture from the
    // original pointer-down position instead.
    final startDx = _downX ?? dx;
    final startX = _frac(_start) * width;
    final endX = _frac(_end) * width;
    const handleZone = 30.0;
    final nearStart = (startDx - startX).abs();
    final nearEnd = (startDx - endX).abs();
    if (nearStart <= handleZone || nearEnd <= handleZone) {
      _dragMode = nearStart <= nearEnd ? _DragMode.start : _DragMode.end;
      HapticFeedback.selectionClick();
    } else if (startDx >= startX && startDx <= endX) {
      _dragMode = _DragMode.move;
      _dragAnchor = _timeAt(startDx, width);
      _dragStart = _start;
    } else {
      _dragMode = _DragMode.scrub;
      if (_audition == _Audition.selection) {
        _setPlayingAudition(_Audition.full);
      }
    }
    if (mounted) setState(() {});
  }

  void _onDragUpdate(double dx, double width) {
    if (!_selectionReady || width <= 0) return;
    final t = _timeAt(dx, width);
    switch (_dragMode) {
      case _DragMode.start:
        _moveStart(t);
      case _DragMode.end:
        _moveEnd(t);
      case _DragMode.move:
        final delta = t - _dragAnchor;
        _moveRange(_dragStart + delta);
      case _DragMode.scrub:
        setState(() => _playhead = t);
        final now = DateTime.now();
        if (now.difference(_lastScrubSeek) >=
            const Duration(milliseconds: 90)) {
          _lastScrubSeek = now;
          unawaited(_seekPlayhead(t, fromScrub: true));
        }
      case _DragMode.none:
        break;
    }
  }

  void _onDragEnd() {
    if (_dragMode == _DragMode.scrub) {
      unawaited(_seekPlayhead(_playhead, fromScrub: true));
    }
    if (_dragMode != _DragMode.none && mounted) {
      setState(() => _dragMode = _DragMode.none);
    } else {
      _dragMode = _DragMode.none;
    }
  }

  // ── Build ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(
        backgroundColor: AppColors.bgCard,
        title: const Text('剪辑录音'),
        titleTextStyle: Theme.of(context).textTheme.titleMedium?.copyWith(
          color: AppColors.textPrimary,
          fontSize: 18,
          fontWeight: FontWeight.w600,
        ),
        actions: [
          IconButton(
            tooltip: '剪辑帮助',
            onPressed: _showHelp,
            icon: const Icon(Icons.help_outline_rounded),
          ),
        ],
      ),
      body: _loadFailed && !_selectionReady
          ? _buildLoadError()
          : SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildTitle(),
                      const SizedBox(height: 16),
                      _buildWaveformCard(),
                      const SizedBox(height: 12),
                      _buildReadouts(),
                      const SizedBox(height: 12),
                      _buildSteppers(),
                      const SizedBox(height: 12),
                      _buildAuditionCard(),
                      const SizedBox(height: 12),
                      _buildExportCard(),
                      if (_clips.isNotEmpty) ...[
                        const SizedBox(height: 20),
                        _buildExistingClips(),
                      ],
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildLoadError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.error_outline_rounded,
              size: 40,
              color: AppColors.coral,
            ),
            const SizedBox(height: 16),
            const Text(
              '无法读取这段录音',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            const Text(
              '录音文件可能已损坏或被移除，请重新下载后重试。',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textSecondary, height: 1.5),
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('返回'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTitle() {
    return Row(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: AppColors.accentSoft,
            borderRadius: BorderRadius.circular(12),
          ),
          child: const Icon(Icons.audio_file_outlined, color: AppColors.accent),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                _total == null
                    ? '正在读取录音…'
                    : '总时长 ${_fmt(_total!)} · 剪出需要的片段，另存为新录音',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildWaveformCard() {
    final total = _totalOrZero;
    return SurfaceCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            label:
                '波形选区，起点 ${_fmt(_start)}，终点 ${_fmt(_end)}，'
                '播放头 ${_fmt(_playhead)}',
            child: SizedBox(
              height: 168,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  final waveformHeight = 104.0;
                  return Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (details) =>
                        _downX = details.localPosition.dx,
                    child: GestureDetector(
                      key: const ValueKey('clip-waveform'),
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (details) =>
                          _onWaveformTap(details.localPosition.dx, width),
                      onHorizontalDragStart: (details) =>
                          _onDragStart(details.localPosition.dx, width),
                      onHorizontalDragUpdate: (details) =>
                          _onDragUpdate(details.localPosition.dx, width),
                      onHorizontalDragEnd: (_) => _onDragEnd(),
                      onHorizontalDragCancel: _onDragEnd,
                      child: Stack(
                        children: [
                          Positioned(
                            top: 30,
                            left: 0,
                            right: 0,
                            height: waveformHeight,
                            child: CustomPaint(
                              painter: _WaveformPainter(
                                peaks: _peaks,
                                startFrac: _frac(_start),
                                endFrac: _frac(_end),
                                playheadFrac: _frac(_playhead),
                                highlights: _highlights,
                                totalMs: total.inMilliseconds,
                                showSelection: _selectionReady,
                              ),
                            ),
                          ),
                          if (_dragMode == _DragMode.start)
                            _timeBubble(
                              x: _frac(_start) * width,
                              width: width,
                              label: _fmt(_start),
                            ),
                          if (_dragMode == _DragMode.end)
                            _timeBubble(
                              x: _frac(_end) * width,
                              width: width,
                              label: _fmt(_end),
                            ),
                          if (_dragMode == _DragMode.scrub)
                            _timeBubble(
                              x: _frac(_playhead) * width,
                              width: width,
                              label: _fmt(_playhead),
                            ),
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text('00:00.0', style: _rulerStyle),
                                if (_total != null)
                                  Text(_fmt(total ~/ 2), style: _rulerStyle),
                                Text(
                                  _total == null ? '--:--.-' : _fmt(total),
                                  style: _rulerStyle,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _peaksLoading
                ? '正在生成波形…'
                : _peaks == null
                ? '波形生成失败，仍可拖动把手或用步进按钮选择范围'
                : '拖动两端把手调整范围 · 点按波形移动播放头 · 拖动选区整体移动',
            style: const TextStyle(
              fontSize: 12,
              color: AppColors.textSecondary,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  static const _rulerStyle = TextStyle(
    fontSize: 11,
    color: AppColors.textMuted,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  Widget _timeBubble({
    required double x,
    required double width,
    required String label,
  }) {
    const bubbleWidth = 76.0;
    final left = (x - bubbleWidth / 2)
        .clamp(0.0, math.max(0.0, width - bubbleWidth))
        .toDouble();
    return Positioned(
      top: 0,
      left: left,
      width: bubbleWidth,
      height: 26,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppColors.accent,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Center(
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildReadouts() {
    return Row(
      children: [
        Expanded(
          child: _ReadoutChip(
            key: const ValueKey('clip-start-readout'),
            label: '起点',
            value: _fmt(_start),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ReadoutChip(
            key: const ValueKey('clip-end-readout'),
            label: '终点',
            value: _fmt(_end),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ReadoutChip(
            key: const ValueKey('clip-duration-readout'),
            label: '片段时长',
            value: _fmt(_selectionLength),
            accent: true,
          ),
        ),
      ],
    );
  }

  Widget _buildSteppers() {
    return SurfaceCard(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Column(
        children: [
          _buildStepperRow(
            label: '起点',
            onMinus5: () => _moveStart(_start - const Duration(seconds: 5)),
            onMinus1: () => _moveStart(_start - const Duration(seconds: 1)),
            onPlus1: () => _moveStart(_start + const Duration(seconds: 1)),
            onPlus5: () => _moveStart(_start + const Duration(seconds: 5)),
            onSetToPlayhead: _setStartToPlayhead,
            keyPrefix: 'start',
            tooltip: '把播放头位置设为起点',
          ),
          const Divider(height: 1, color: AppColors.border),
          _buildStepperRow(
            label: '终点',
            onMinus5: () => _moveEnd(_end - const Duration(seconds: 5)),
            onMinus1: () => _moveEnd(_end - const Duration(seconds: 1)),
            onPlus1: () => _moveEnd(_end + const Duration(seconds: 1)),
            onPlus5: () => _moveEnd(_end + const Duration(seconds: 5)),
            onSetToPlayhead: _setEndToPlayhead,
            keyPrefix: 'end',
            tooltip: '把播放头位置设为终点',
          ),
        ],
      ),
    );
  }

  Widget _buildStepperRow({
    required String label,
    required VoidCallback? onMinus5,
    required VoidCallback? onMinus1,
    required VoidCallback? onPlus1,
    required VoidCallback? onPlus5,
    required VoidCallback? onSetToPlayhead,
    required String keyPrefix,
    required String tooltip,
  }) {
    final enabled = _selectionReady;
    Widget step(String text, String key, VoidCallback? onPressed) {
      return Expanded(
        child: OutlinedButton(
          key: ValueKey('clip-$keyPrefix-$key'),
          onPressed: enabled ? onPressed : null,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 42),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            foregroundColor: AppColors.accent,
            side: const BorderSide(color: AppColors.border),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          child: FittedBox(fit: BoxFit.scaleDown, child: Text(text)),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          SizedBox(
            width: 30,
            child: Text(
              label,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Row(
              spacing: 6,
              children: [
                step('-5s', 'minus5', onMinus5),
                step('-1s', 'minus1', onMinus1),
                step('+1s', 'plus1', onPlus1),
                step('+5s', 'plus5', onPlus5),
              ],
            ),
          ),
          IconButton(
            key: ValueKey('clip-$keyPrefix-to-playhead'),
            tooltip: tooltip,
            onPressed: enabled ? onSetToPlayhead : null,
            icon: const Icon(Icons.my_location_rounded),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          ),
        ],
      ),
    );
  }

  Widget _buildAuditionCard() {
    return SurfaceCard(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Material(
                color: AppColors.accent,
                shape: const CircleBorder(),
                child: InkWell(
                  key: const ValueKey('clip-play-selection'),
                  customBorder: const CircleBorder(),
                  onTap: _selectionReady ? _toggleSelectionPlayback : null,
                  child: SizedBox(
                    width: 56,
                    height: 56,
                    child: Tooltip(
                      message: _selectionPlaying ? '暂停试听' : '试听选区',
                      child: Icon(
                        _selectionPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 30,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '试听选区',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '${_fmt(_start)} – ${_fmt(_end)} · 共 ${_fmt(_selectionLength)}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '循环',
                    style: TextStyle(color: AppColors.textSecondary),
                  ),
                  Switch(
                    key: const ValueKey('clip-loop-switch'),
                    value: _loop,
                    onChanged: (value) => setState(() => _loop = value),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 4),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const ValueKey('clip-play-full'),
              onPressed: _selectionReady ? _toggleFullPlayback : null,
              icon: Icon(
                _fullPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: 18,
              ),
              label: Text(_fullPlaying ? '暂停整段' : '播放整段'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExportCard() {
    final caption = _isFullRange
        ? '先拖动波形两端或用步进按钮，选出要保留的部分'
        : '将另存为一条新录音，原录音保持不变';
    return SurfaceCard(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FilledButton.icon(
            key: const ValueKey('clip-save-button'),
            onPressed: _canExport ? _save : null,
            icon: const Icon(Icons.content_cut_rounded),
            label: Text(_saving ? '正在保存片段…' : '保存片段'),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            caption,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 12,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            key: const ValueKey('clip-share-button'),
            onPressed: _canExport ? _share : null,
            icon: const Icon(Icons.ios_share_rounded),
            label: Text(_sharing ? '正在准备分享…' : '分享片段'),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(48),
            ),
          ),
          if (_justSavedPath != null) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(
                  Icons.check_circle_rounded,
                  color: AppColors.mint,
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '已保存到本地录音列表',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                TextButton(
                  onPressed: () => _openClip(_justSavedPath!),
                  child: const Text('查看片段'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildExistingClips() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionLabel('已保存的片段'),
        SurfaceCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              for (var i = 0; i < _clips.length; i++) ...[
                if (i > 0) const Divider(height: 1, color: AppColors.border),
                ListTile(
                  key: ValueKey('clip-existing-${_clips[i].clipId}'),
                  leading: Container(
                    width: 40,
                    height: 40,
                    decoration: const BoxDecoration(
                      color: AppColors.accentSoft,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.content_cut_rounded,
                      color: AppColors.accent,
                      size: 20,
                    ),
                  ),
                  title: Text(
                    _clips[i].label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${_fmt(_clips[i].start)} – ${_fmt(_clips[i].end)} · ${_fmt(_clips[i].duration)}',
                    style: const TextStyle(
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                  trailing: const Icon(
                    Icons.chevron_right_rounded,
                    color: AppColors.textMuted,
                  ),
                  onTap: () => _openClip(_clips[i].path),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ReadoutChip extends StatelessWidget {
  const _ReadoutChip({
    super.key,
    required this.label,
    required this.value,
    this.accent = false,
  });

  final String label;
  final String value;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: accent ? AppColors.accentSoft : AppColors.bgCard,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
        boxShadow: accent ? null : AppColors.cardShadow,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
        child: Column(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                color: accent ? AppColors.accent : AppColors.textMuted,
                fontWeight: accent ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
            const SizedBox(height: 2),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: accent ? AppColors.accent : AppColors.textPrimary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HelpTip extends StatelessWidget {
  const _HelpTip({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: AppColors.accent),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: const TextStyle(height: 1.45))),
        ],
      ),
    );
  }
}

class _WaveformPainter extends CustomPainter {
  _WaveformPainter({
    required this.peaks,
    required this.startFrac,
    required this.endFrac,
    required this.playheadFrac,
    required this.highlights,
    required this.totalMs,
    required this.showSelection,
  });

  final List<double>? peaks;
  final double startFrac;
  final double endFrac;
  final double playheadFrac;
  final List<int> highlights;
  final int totalMs;
  final bool showSelection;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width;
    final height = size.height;
    if (width <= 0 || height <= 0) return;
    final midY = height / 2;

    if (showSelection) {
      final selectionPaint = Paint()
        ..color = AppColors.accent.withValues(alpha: 0.08);
      canvas.drawRect(
        Rect.fromLTRB(startFrac * width, 0, endFrac * width, height),
        selectionPaint,
      );
    }

    // Bars.
    final slotWidth = 5.0;
    final barCount = math.max(1, (width / slotWidth).floor());
    final barWidth = math.max(1.5, slotWidth * 0.55);
    final insidePaint = Paint()..color = AppColors.accent;
    final outsidePaint = Paint()..color = const Color(0xFFC3CEDD);
    final sourcePeaks = peaks;
    for (var i = 0; i < barCount; i++) {
      final centerFrac = (i + 0.5) / barCount;
      final double amplitude;
      if (sourcePeaks == null || sourcePeaks.isEmpty) {
        amplitude = 0.08 + 0.05 * (0.5 + 0.5 * math.sin(i * 1.7));
      } else {
        final startIndex = (i * sourcePeaks.length ~/ barCount).clamp(
          0,
          sourcePeaks.length - 1,
        );
        final endIndex = (((i + 1) * sourcePeaks.length ~/ barCount).clamp(
          startIndex + 1,
          sourcePeaks.length,
        ));
        var peak = 0.0;
        for (var j = startIndex; j < endIndex; j++) {
          if (sourcePeaks[j] > peak) peak = sourcePeaks[j];
        }
        amplitude = peak;
      }
      final barHeight = math.max(3.0, amplitude * height * 0.92);
      final inside =
          showSelection && centerFrac >= startFrac && centerFrac <= endFrac;
      final paint = inside ? insidePaint : outsidePaint;
      final x = i * slotWidth + (slotWidth - barWidth) / 2;
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(x + barWidth / 2, midY),
          width: barWidth,
          height: barHeight,
        ),
        const Radius.circular(2),
      );
      canvas.drawRRect(rect, paint);
    }

    // Hardware highlight ticks.
    if (totalMs > 0) {
      final tickPaint = Paint()..color = AppColors.mint;
      for (final offsetMs in highlights) {
        final x = (offsetMs / totalMs) * width;
        if (x < 0 || x > width) continue;
        canvas.drawCircle(Offset(x, 5), 3, tickPaint);
      }
    }

    if (!showSelection) return;

    // Handles.
    void drawHandle(double frac) {
      final x = frac * width;
      final linePaint = Paint()
        ..color = AppColors.accent
        ..strokeWidth = 3;
      canvas.drawLine(Offset(x, 0), Offset(x, height), linePaint);
      final knobPaint = Paint()..color = Colors.white;
      final knobBorder = Paint()
        ..color = AppColors.accent
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3;
      canvas.drawCircle(Offset(x, midY), 11, knobPaint);
      canvas.drawCircle(Offset(x, midY), 11, knobBorder);
      canvas.drawCircle(
        Offset(x, midY),
        2.5,
        Paint()..color = AppColors.accent,
      );
    }

    drawHandle(startFrac);
    drawHandle(endFrac);

    // Playhead.
    final playheadX = playheadFrac * width;
    final playheadPaint = Paint()
      ..color = AppColors.coral
      ..strokeWidth = 2;
    canvas.drawLine(
      Offset(playheadX, 0),
      Offset(playheadX, height),
      playheadPaint,
    );
    final triangle = Path()
      ..moveTo(playheadX - 5, 0)
      ..lineTo(playheadX + 5, 0)
      ..lineTo(playheadX, 7)
      ..close();
    canvas.drawPath(triangle, Paint()..color = AppColors.coral);
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter old) =>
      old.peaks != peaks ||
      old.startFrac != startFrac ||
      old.endFrac != endFrac ||
      old.playheadFrac != playheadFrac ||
      old.highlights != highlights ||
      old.totalMs != totalMs ||
      old.showSelection != showSelection;
}
