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

class _ClipSegment {
  const _ClipSegment({
    required this.start,
    required this.end,
    this.deleted = false,
  });

  final Duration start;
  final Duration end;
  final bool deleted;

  Duration get duration => end - start;

  _ClipSegment copyWith({Duration? start, Duration? end, bool? deleted}) =>
      _ClipSegment(
        start: start ?? this.start,
        end: end ?? this.end,
        deleted: deleted ?? this.deleted,
      );
}

class _UndoSnapshot {
  const _UndoSnapshot(this.segments, this.selectedIndex);

  final List<_ClipSegment> segments;
  final int selectedIndex;
}

/// Full-screen clip editor for one local recording.
///
/// Gestures mirror common mobile editors: drag either handle to trim, tap the
/// waveform to move the playhead, drag inside the selection to move the whole
/// range, split at the playhead into multiple parts, and delete any unwanted
/// part. Stepper buttons and "set to playhead" actions provide a precise,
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

  List<_ClipSegment> _segments = const [];
  int _selectedIndex = 0;
  final List<_UndoSnapshot> _undoStack = [];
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
  static const _minSplitPart = Duration(milliseconds: 500);
  static const _snap = Duration(milliseconds: 100);
  static const _maxUndoEntries = 50;

  Duration get _totalOrZero => _total ?? Duration.zero;

  _ClipSegment? get _activeSegment => _segments.isEmpty
      ? null
      : _segments[_selectedIndex.clamp(0, _segments.length - 1)];

  Duration get _start => _activeSegment?.start ?? Duration.zero;
  Duration get _end => _activeSegment?.end ?? Duration.zero;
  Duration get _minSegmentDuration =>
      _segments.length == 1 ? _minimum : _minSplitPart;

  List<_ClipSegment> get _keptSegments =>
      _segments.where((segment) => !segment.deleted).toList();

  /// Merged chronological kept ranges ready for audition and export.
  List<AudioClipRange> get _keptRanges {
    final ranges = <AudioClipRange>[];
    for (final segment in _segments) {
      if (segment.deleted || segment.end <= segment.start) continue;
      if (ranges.isNotEmpty && segment.start <= ranges.last.end) {
        final previous = ranges.removeLast();
        ranges.add(
          AudioClipRange(
            start: previous.start,
            end: segment.end > previous.end ? segment.end : previous.end,
          ),
        );
      } else {
        ranges.add(AudioClipRange(start: segment.start, end: segment.end));
      }
    }
    return ranges;
  }

  Duration get _totalKeptDuration =>
      _keptRanges.fold(Duration.zero, (sum, range) => sum + range.duration);

  bool get _isFullRange {
    if (!_selectionReady || _total == null) return false;
    final ranges = _keptRanges;
    return ranges.length == 1 &&
        ranges.single.start == Duration.zero &&
        ranges.single.end == _total;
  }

  bool get _canExport =>
      _selectionReady &&
      !_isFullRange &&
      _totalKeptDuration >= _minimum &&
      !_saving &&
      !_sharing;

  int? get _splittableSegmentIndex {
    if (!_selectionReady) return null;
    final t = _snapTo(_playhead);
    for (var i = 0; i < _segments.length; i++) {
      final segment = _segments[i];
      if (segment.deleted) continue;
      if (t >= segment.start + _minSplitPart &&
          t <= segment.end - _minSplitPart) {
        return i;
      }
    }
    return null;
  }

  bool get _canSplit => _splittableSegmentIndex != null;

  bool get _activeIsDeleted => _activeSegment?.deleted ?? false;

  bool get _canDeleteSelected =>
      _selectionReady &&
      _activeSegment != null &&
      !_activeSegment!.deleted &&
      _keptSegments.length > 1;

  bool get _canAdjustActive =>
      _selectionReady && _activeSegment != null && !_activeSegment!.deleted;

  bool get _selectionPlaying => _audition == _Audition.selection && _wasPlaying;
  bool get _fullPlaying => _audition == _Audition.full && _wasPlaying;

  ({Duration minStart, Duration maxEnd}) _boundsFor(int index) {
    final minStart = index > 0 ? _segments[index - 1].end : Duration.zero;
    final maxEnd = index + 1 < _segments.length
        ? _segments[index + 1].start
        : _totalOrZero;
    return (minStart: minStart, maxEnd: maxEnd);
  }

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
        if (!_selectionReady || _segments.isEmpty) {
          _segments = [_ClipSegment(start: Duration.zero, end: total)];
          _selectedIndex = 0;
        } else {
          // The user may already have edited (controls unlock as soon as the
          // player reports a duration, before peaks finish loading).
          // Preserve those segments, only clamping them to the loaded total.
          final clamped = <_ClipSegment>[];
          for (final seg in _segments) {
            var s = seg.start;
            var e = seg.end;
            if (s < Duration.zero) s = Duration.zero;
            if (e > total) e = total;
            if (clamped.isNotEmpty && s < clamped.last.end) {
              s = clamped.last.end;
            }
            if (e > s) {
              clamped.add(seg.copyWith(start: s, end: e));
            }
          }
          if (clamped.isEmpty) {
            _segments = [_ClipSegment(start: Duration.zero, end: total)];
            _selectedIndex = 0;
          } else {
            if (clamped.length == 1 &&
                clamped.single.duration < _minimum &&
                total >= _minimum) {
              var s = clamped.single.start;
              if (s > total - _minimum) s = total - _minimum;
              clamped[0] = clamped.single.copyWith(start: s, end: s + _minimum);
            }
            _segments = clamped;
            _selectedIndex = _selectedIndex.clamp(0, _segments.length - 1);
          }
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
        _segments = [_ClipSegment(start: Duration.zero, end: c.duration)];
        _selectedIndex = 0;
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
    final ranges = _keptRanges;
    if (ranges.isEmpty) return;

    if (playing) {
      if (position >= ranges.last.end) {
        if (_loopSeekInFlight) return;
        _loopSeekInFlight = true;
        if (_loop) {
          unawaited(
            _c
                .seekTo(ranges.first.start)
                .whenComplete(() => _loopSeekInFlight = false),
          );
        } else {
          _audition = _Audition.none;
          unawaited(_c.pause().whenComplete(() => _loopSeekInFlight = false));
        }
        return;
      }
      // Skip deleted gaps during multi-segment audition.
      for (var i = 0; i < ranges.length - 1; i++) {
        if (position >= ranges[i].end && position < ranges[i + 1].start) {
          if (_loopSeekInFlight) return;
          _loopSeekInFlight = true;
          unawaited(
            _c
                .seekTo(ranges[i + 1].start)
                .whenComplete(() => _loopSeekInFlight = false),
          );
          return;
        }
      }
    }

    // The final kept range ends at the file end: the player reports
    // "completed" (position reset to zero, not playing) instead of crossing
    // the end position. Restart only on that genuine completion signature.
    if (!playing &&
        _wasPlaying &&
        _loop &&
        position == Duration.zero &&
        ranges.last.end >= _totalOrZero &&
        _lastPosition >= ranges.last.end - const Duration(milliseconds: 300) &&
        _lastPosition > ranges.first.start &&
        !_loopSeekInFlight) {
      _loopSeekInFlight = true;
      unawaited(
        _restartSelection(
          ranges.first.start,
        ).whenComplete(() => _loopSeekInFlight = false),
      );
    }
  }

  Future<void> _restartSelection(Duration start) async {
    await _c.seekTo(start);
    if (!mounted || _audition != _Audition.selection) return;
    setState(() => _playhead = start);
    // just_audio's play() future only completes when playback stops, so
    // awaiting it here would keep _loopSeekInFlight set for the whole pass
    // and block the next loop (and any end moved earlier in the meantime).
    unawaited(_c.play());
  }

  void _notice(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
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

  static String _fmtShort(Duration value) {
    final totalSeconds = value.inSeconds < 0 ? 0 : value.inSeconds;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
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

  void _pushUndo() {
    _undoStack.add(_UndoSnapshot(List.of(_segments), _selectedIndex));
    if (_undoStack.length > _maxUndoEntries) {
      _undoStack.removeAt(0);
    }
  }

  void _undo() {
    if (_undoStack.isEmpty) return;
    final snapshot = _undoStack.removeLast();
    HapticFeedback.selectionClick();
    setState(() {
      _segments = snapshot.segments;
      _selectedIndex = snapshot.selectedIndex.clamp(0, _segments.length - 1);
      _justSavedPath = null;
    });
  }

  void _splitAtPlayhead() {
    final index = _splittableSegmentIndex;
    if (index == null) return;
    final cut = _snapTo(_playhead);
    final segment = _segments[index];
    _pushUndo();
    HapticFeedback.selectionClick();
    final updated = List<_ClipSegment>.of(_segments);
    updated.replaceRange(index, index + 1, [
      segment.copyWith(end: cut),
      segment.copyWith(start: cut),
    ]);
    setState(() {
      _segments = updated;
      _selectedIndex = index;
      _justSavedPath = null;
    });
  }

  void _deleteSelectedSegment() {
    if (!_canDeleteSelected) return;
    final index = _selectedIndex.clamp(0, _segments.length - 1);
    _pushUndo();
    HapticFeedback.selectionClick();
    final updated = List<_ClipSegment>.of(_segments);
    updated[index] = updated[index].copyWith(deleted: true);

    // Move selection to the nearest remaining kept segment so handles and
    // steppers stay immediately usable.
    var nextSelected = index;
    for (var i = index + 1; i < updated.length; i++) {
      if (!updated[i].deleted) {
        nextSelected = i;
        break;
      }
    }
    if (nextSelected == index) {
      for (var i = index - 1; i >= 0; i--) {
        if (!updated[i].deleted) {
          nextSelected = i;
          break;
        }
      }
    }
    setState(() {
      _segments = updated;
      _selectedIndex = nextSelected;
      _justSavedPath = null;
    });
  }

  void _restoreSelectedSegment() {
    final segment = _activeSegment;
    if (!_selectionReady || segment == null || !segment.deleted) return;
    final index = _selectedIndex.clamp(0, _segments.length - 1);
    _pushUndo();
    HapticFeedback.selectionClick();
    final updated = List<_ClipSegment>.of(_segments);
    updated[index] = updated[index].copyWith(deleted: false);
    setState(() {
      _segments = updated;
      _justSavedPath = null;
    });
  }

  void _selectSegment(int index, {bool seekToStart = true}) {
    if (index < 0 || index >= _segments.length) return;
    setState(() => _selectedIndex = index);
    if (seekToStart) {
      unawaited(_seekPlayhead(_segments[index].start, fromScrub: true));
    }
  }

  void _applyActiveSelection(Duration start, Duration end) {
    if (!_canAdjustActive) return;
    final index = _selectedIndex.clamp(0, _segments.length - 1);
    final bounds = _boundsFor(index);
    final minLen = _minSegmentDuration;
    var s = start;
    var e = end;
    if (s < bounds.minStart) s = bounds.minStart;
    if (s > bounds.maxEnd - minLen) s = bounds.maxEnd - minLen;
    if (e < s + minLen) e = s + minLen;
    if (e > bounds.maxEnd) e = bounds.maxEnd;
    final current = _segments[index];
    if (s == current.start && e == current.end) return;
    final updated = List<_ClipSegment>.of(_segments);
    updated[index] = current.copyWith(start: s, end: e);
    setState(() {
      _segments = updated;
      _justSavedPath = null;
    });
  }

  /// Moves only the start edge (drag/stepper), stopping at the end edge.
  void _moveStart(Duration target) {
    if (!_canAdjustActive) return;
    var s = _snapTo(target);
    final latestStart = _end - _minSegmentDuration;
    if (s > latestStart) s = latestStart;
    _applyActiveSelection(s, _end);
  }

  /// Moves only the end edge (drag/stepper), stopping at the start edge.
  void _moveEnd(Duration target) {
    if (!_canAdjustActive) return;
    var e = _snapTo(target);
    final earliestEnd = _start + _minSegmentDuration;
    if (e < earliestEnd) e = earliestEnd;
    _applyActiveSelection(_start, e);
  }

  /// Moves the whole active segment, preserving its exact length.
  void _moveRange(Duration newStart) {
    if (!_canAdjustActive) return;
    final index = _selectedIndex.clamp(0, _segments.length - 1);
    final bounds = _boundsFor(index);
    final length = _end - _start;
    var s = newStart;
    if (s < bounds.minStart) s = bounds.minStart;
    final maxStart = bounds.maxEnd - length;
    if (s > maxStart) s = maxStart;
    _applyActiveSelection(s, s + length);
  }

  /// Sets the start to the playhead even when the playhead is past the
  /// current end (marking a later clip): the end moves forward to keep a
  /// valid selection instead of clamping the start back before the end.
  void _setStartToPlayhead() {
    if (!_canAdjustActive) return;
    final index = _selectedIndex.clamp(0, _segments.length - 1);
    final bounds = _boundsFor(index);
    final minLen = _minSegmentDuration;
    final t = _snapTo(_playhead);
    if (t + minLen <= _end) {
      _applyActiveSelection(t, _end);
      return;
    }
    var s = t;
    final latestStart = bounds.maxEnd - minLen;
    if (s > latestStart) s = latestStart;
    _applyActiveSelection(s, s + minLen);
  }

  /// Mirror of [_setStartToPlayhead] for the end edge.
  void _setEndToPlayhead() {
    if (!_canAdjustActive) return;
    final index = _selectedIndex.clamp(0, _segments.length - 1);
    final bounds = _boundsFor(index);
    final minLen = _minSegmentDuration;
    final t = _snapTo(_playhead);
    if (t - minLen >= _start) {
      _applyActiveSelection(_start, t);
      return;
    }
    var e = t;
    final earliestEnd = bounds.minStart + minLen;
    if (e < earliestEnd) e = earliestEnd;
    _applyActiveSelection(e - minLen, e);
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
    final ranges = _keptRanges;
    if (ranges.isEmpty) return;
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
    // the seek makes the listener pause (loop off) or fight the seek.
    _loopSeekInFlight = true;
    try {
      final firstStart = ranges.first.start;
      await _c.seekTo(firstStart);
      if (!mounted) return;
      setState(() => _playhead = firstStart);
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

  static String _rangeKeyFor(List<AudioClipRange> ranges) => ranges
      .map((r) => '${r.start.inMilliseconds}-${r.end.inMilliseconds}')
      .join(',');

  /// Creates (or reuses) the clip for the ranges captured by the caller.
  /// Ranges are passed in explicitly so edits made while an earlier save
  /// is still running can never relabel that save's output as their own.
  Future<String> _ensureSavedClip(List<AudioClipRange> ranges) async {
    final key = _rangeKeyFor(ranges);
    final existing = _savedByRange[key];
    if (existing != null && await File(existing).exists()) return existing;
    final AudioClipResult result;
    if (ranges.length == 1) {
      result = await _c.createClip(
        sourcePath: widget.path,
        sourceFileId: widget.fileId,
        start: ranges.single.start,
        end: ranges.single.end,
      );
    } else {
      result = await _c.createClipFromRanges(
        sourcePath: widget.path,
        sourceFileId: widget.fileId,
        ranges: ranges,
      );
    }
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
    final ranges = _keptRanges;
    final savedKey = _rangeKeyFor(ranges);
    setState(() {
      _saving = true;
      _justSavedPath = null;
    });
    try {
      final path = await _ensureSavedClip(ranges);
      if (!mounted) return;
      // Only celebrate inline when the user is still looking at the ranges
      // that were saved; edits made during the save keep their own state.
      if (_rangeKeyFor(_keptRanges) == savedKey) {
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
    final ranges = _keptRanges;
    final savedKey = _rangeKeyFor(ranges);
    setState(() => _sharing = true);
    try {
      final path = await _ensureSavedClip(ranges);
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
      if (_rangeKeyFor(_keptRanges) == savedKey) {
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
              icon: Icons.content_cut_rounded,
              text: '点按波形移动红色播放头，再点「分割」把录音在播放头处切开，然后选中不需要的片段并删除。',
            ),
            _HelpTip(
              icon: Icons.open_with_rounded,
              text: '拖动波形两端的把手，微调当前片段的开始和结束位置。',
            ),
            _HelpTip(
              icon: Icons.my_location_rounded,
              text: '也可以用下方的步进按钮微调，或把当前播放位置设为起点 / 终点。',
            ),
            _HelpTip(
              icon: Icons.repeat_rounded,
              text: '试听时会自动跳过已删除的部分，打开「循环」可反复听准边界。',
            ),
            _HelpTip(
              icon: Icons.save_alt_rounded,
              text: '保存后保留的片段会拼接成一条新录音出现在本地列表中，原录音不会被修改。',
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

  int? _segmentIndexAt(Duration t) {
    for (var i = 0; i < _segments.length; i++) {
      final segment = _segments[i];
      if (t >= segment.start && t <= segment.end) return i;
    }
    return null;
  }

  void _onWaveformTap(double dx, double width) {
    if (!_selectionReady) return;
    final t = _timeAt(dx, width);
    if (_segments.length > 1) {
      final hit = _segmentIndexAt(t);
      if (hit != null && hit != _selectedIndex) {
        setState(() => _selectedIndex = hit);
      }
    }
    unawaited(_seekPlayhead(t, fromScrub: true));
  }

  double? _downX;

  void _onDragStart(double dx, double width) {
    if (!_selectionReady || width <= 0) return;
    // Drag-start details report the position where the drag was recognized
    // (already past the touch slop), so classify the gesture from the
    // original pointer-down position instead.
    final startDx = _downX ?? dx;
    final active = _activeSegment;
    if (active != null && !active.deleted) {
      final startX = _frac(active.start) * width;
      final endX = _frac(active.end) * width;
      const handleZone = 30.0;
      final nearStart = (startDx - startX).abs();
      final nearEnd = (startDx - endX).abs();
      if (nearStart <= handleZone || nearEnd <= handleZone) {
        _dragMode = nearStart <= nearEnd ? _DragMode.start : _DragMode.end;
        HapticFeedback.selectionClick();
      } else if (startDx >= startX && startDx <= endX) {
        final index = _selectedIndex.clamp(0, _segments.length - 1);
        final bounds = _boundsFor(index);
        final hasRoomToMove =
            active.start > bounds.minStart || active.end < bounds.maxEnd;
        if (hasRoomToMove) {
          _dragMode = _DragMode.move;
          _dragAnchor = _timeAt(startDx, width);
          _dragStart = active.start;
        } else {
          _dragMode = _DragMode.scrub;
          if (_audition == _Audition.selection) {
            _setPlayingAudition(_Audition.full);
          }
        }
      } else {
        _dragMode = _DragMode.scrub;
        if (_audition == _Audition.selection) {
          _setPlayingAudition(_Audition.full);
        }
      }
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
    final painterSegments = [
      for (var i = 0; i < _segments.length; i++)
        _PainterSegment(
          startFrac: _frac(_segments[i].start),
          endFrac: _frac(_segments[i].end),
          deleted: _segments[i].deleted,
          selected: i == _selectedIndex,
        ),
    ];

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
                  const waveformHeight = 104.0;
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
                                segments: painterSegments,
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
                                const Text('00:00.0', style: _rulerStyle),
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
          const SizedBox(height: 10),
          _buildCutToolbar(),
          if (_segments.length > 1) ...[
            const SizedBox(height: 10),
            _buildSegmentStrip(),
          ],
          const SizedBox(height: 8),
          Text(
            _peaksLoading
                ? '正在生成波形…'
                : _peaks == null
                ? '波形生成失败，仍可拖动把手、分割片段或用步进按钮选择范围'
                : _segments.length > 1
                ? '点选片段切换 · 拖动两端把手微调 · 点按播放头位置可继续分割'
                : '点按波形移动播放头 · 点「分割」切开后可删除不需要的片段 · 拖动把手调整范围',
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

  Widget _buildCutToolbar() {
    final activeDeleted = _activeIsDeleted;
    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            key: const ValueKey('clip-split-button'),
            onPressed: _canSplit ? _splitAtPlayhead : null,
            icon: const Icon(Icons.content_cut_rounded, size: 17),
            label: const FittedBox(fit: BoxFit.scaleDown, child: Text('分割')),
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(0, 42),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              foregroundColor: AppColors.accent,
              side: BorderSide(
                color: _canSplit
                    ? AppColors.accent.withValues(alpha: 0.45)
                    : AppColors.border,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: activeDeleted
              ? OutlinedButton.icon(
                  key: const ValueKey('clip-restore-segment-button'),
                  onPressed: _restoreSelectedSegment,
                  icon: const Icon(Icons.restore_rounded, size: 18),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('恢复此段'),
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 42),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    foregroundColor: AppColors.accent,
                    side: BorderSide(
                      color: AppColors.accent.withValues(alpha: 0.45),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                )
              : OutlinedButton.icon(
                  key: const ValueKey('clip-delete-segment-button'),
                  onPressed: _canDeleteSelected ? _deleteSelectedSegment : null,
                  icon: const Icon(Icons.delete_outline_rounded, size: 18),
                  label: const FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text('删除此段'),
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 42),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    foregroundColor: AppColors.coral,
                    side: BorderSide(
                      color: _canDeleteSelected
                          ? AppColors.coral.withValues(alpha: 0.45)
                          : AppColors.border,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
        ),
        if (_undoStack.isNotEmpty) ...[
          const SizedBox(width: 4),
          IconButton(
            key: const ValueKey('clip-undo-button'),
            tooltip: '撤销',
            onPressed: _undo,
            icon: const Icon(Icons.undo_rounded, size: 20),
            constraints: const BoxConstraints(minWidth: 42, minHeight: 42),
          ),
        ],
      ],
    );
  }

  Widget _buildSegmentStrip() {
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (var i = 0; i < _segments.length; i++)
          _buildSegmentChip(i, _segments[i]),
      ],
    );
  }

  Widget _buildSegmentChip(int index, _ClipSegment segment) {
    final selected = index == _selectedIndex;
    final deleted = segment.deleted;
    final bgColor = deleted
        ? (selected
              ? AppColors.coral.withValues(alpha: 0.16)
              : AppColors.bgElevated)
        : (selected ? AppColors.accentSoft : AppColors.bgElevated);
    final borderColor = deleted
        ? (selected ? AppColors.coral : AppColors.border)
        : (selected ? AppColors.accent : AppColors.border);
    final textColor = deleted
        ? (selected ? AppColors.coral : AppColors.textMuted)
        : (selected ? AppColors.accent : AppColors.textPrimary);

    return InkWell(
      key: ValueKey('clip-segment-$index'),
      borderRadius: BorderRadius.circular(999),
      onTap: () => _selectSegment(index),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: borderColor),
        ),
        child: Text(
          '${index + 1} · ${_fmtShort(segment.start)}–${_fmtShort(segment.end)}'
          '${deleted ? ' 已删' : ''}',
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: textColor,
            decoration: deleted ? TextDecoration.lineThrough : null,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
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
    final multiSegment = _segments.length > 1;
    return Row(
      children: [
        Expanded(
          child: _ReadoutChip(
            key: const ValueKey('clip-start-readout'),
            label: multiSegment ? '本段起点' : '起点',
            value: _fmt(_start),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ReadoutChip(
            key: const ValueKey('clip-end-readout'),
            label: multiSegment ? '本段终点' : '终点',
            value: _fmt(_end),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: _ReadoutChip(
            key: const ValueKey('clip-duration-readout'),
            label: _keptRanges.length > 1 ? '保留时长' : '片段时长',
            value: _fmt(_totalKeptDuration),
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
    final enabled = _canAdjustActive;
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
    final ranges = _keptRanges;
    final subtitle = ranges.length > 1
        ? '已保留 ${ranges.length} 段 · 共 ${_fmt(_totalKeptDuration)}'
        : '${_fmt(ranges.isEmpty ? Duration.zero : ranges.single.start)} – '
              '${_fmt(ranges.isEmpty ? Duration.zero : ranges.single.end)} · '
              '共 ${_fmt(_totalKeptDuration)}';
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
                      subtitle,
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
    final ranges = _keptRanges;
    final String caption;
    if (_isFullRange) {
      caption = _segments.length > 1
          ? '选中不需要的片段并删除，或拖动两端把手调整范围'
          : '先拖动波形两端、用步进按钮，或点「分割」后删除不需要的部分';
    } else if (_totalKeptDuration < _minimum) {
      caption = '保留的片段总时长至少需要 1 秒';
    } else if (ranges.length > 1) {
      caption = '将拼接保留的 ${ranges.length} 段另存为新录音，原录音保持不变';
    } else {
      caption = '将另存为一条新录音，原录音保持不变';
    }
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
                    _clips[i].segmentCount > 1
                        ? '${_clips[i].segmentCount} 段拼接 · ${_fmt(_clips[i].duration)}'
                        : '${_fmt(_clips[i].start)} – ${_fmt(_clips[i].end)} · ${_fmt(_clips[i].duration)}',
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

class _PainterSegment {
  const _PainterSegment({
    required this.startFrac,
    required this.endFrac,
    required this.deleted,
    required this.selected,
  });

  final double startFrac;
  final double endFrac;
  final bool deleted;
  final bool selected;

  @override
  bool operator ==(Object other) =>
      other is _PainterSegment &&
      startFrac == other.startFrac &&
      endFrac == other.endFrac &&
      deleted == other.deleted &&
      selected == other.selected;

  @override
  int get hashCode => Object.hash(startFrac, endFrac, deleted, selected);
}

class _WaveformPainter extends CustomPainter {
  _WaveformPainter({
    required this.peaks,
    required this.segments,
    required this.playheadFrac,
    required this.highlights,
    required this.totalMs,
    required this.showSelection,
  });

  final List<double>? peaks;
  final List<_PainterSegment> segments;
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
    final multi = segments.length > 1;

    if (showSelection) {
      for (final seg in segments) {
        final left = seg.startFrac * width;
        final right = seg.endFrac * width;
        if (right <= left) continue;
        final rect = Rect.fromLTRB(left, 0, right, height);
        if (seg.deleted) {
          canvas.drawRect(
            rect,
            Paint()
              ..color = AppColors.coral.withValues(
                alpha: seg.selected ? 0.12 : 0.06,
              ),
          );
          if (seg.selected) {
            canvas.drawRect(
              rect.deflate(1),
              Paint()
                ..color = AppColors.coral.withValues(alpha: 0.45)
                ..style = PaintingStyle.stroke
                ..strokeWidth = 1.5,
            );
          }
        } else {
          canvas.drawRect(
            rect,
            Paint()
              ..color = AppColors.accent.withValues(
                alpha: multi && seg.selected ? 0.14 : 0.08,
              ),
          );
        }
      }
    }

    // Bars.
    const slotWidth = 5.0;
    final barCount = math.max(1, (width / slotWidth).floor());
    final barWidth = math.max(1.5, slotWidth * 0.55);
    final insidePaint = Paint()..color = AppColors.accent;
    final deletedPaint = Paint()..color = const Color(0xFFD9C7CA);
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
      Paint paint = outsidePaint;
      if (showSelection) {
        for (final seg in segments) {
          if (centerFrac >= seg.startFrac && centerFrac <= seg.endFrac) {
            paint = seg.deleted ? deletedPaint : insidePaint;
            break;
          }
        }
      }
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

    // Subtle strikethrough line across deleted segments.
    if (showSelection) {
      final strikePaint = Paint()
        ..color = AppColors.coral.withValues(alpha: 0.45)
        ..strokeWidth = 1.5;
      for (final seg in segments) {
        if (!seg.deleted) continue;
        canvas.drawLine(
          Offset(seg.startFrac * width, midY),
          Offset(seg.endFrac * width, midY),
          strikePaint,
        );
      }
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

    // Non-active segment cut boundaries.
    if (multi) {
      final dividerPaint = Paint()
        ..color = AppColors.accent.withValues(alpha: 0.5)
        ..strokeWidth = 1.5;
      for (final seg in segments) {
        if (seg.selected) continue;
        for (final edge in [seg.startFrac, seg.endFrac]) {
          if (edge <= 0 || edge >= 1) continue;
          final x = edge * width;
          canvas.drawLine(Offset(x, 0), Offset(x, height), dividerPaint);
        }
      }
    }

    // Active segment handles (only when kept).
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

    for (final seg in segments) {
      if (seg.selected && !seg.deleted) {
        drawHandle(seg.startFrac);
        drawHandle(seg.endFrac);
      }
    }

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
  bool shouldRepaint(covariant _WaveformPainter old) {
    if (old.peaks != peaks ||
        old.playheadFrac != playheadFrac ||
        old.highlights != highlights ||
        old.totalMs != totalMs ||
        old.showSelection != showSelection ||
        old.segments.length != segments.length) {
      return true;
    }
    for (var i = 0; i < segments.length; i++) {
      if (old.segments[i] != segments[i]) return true;
    }
    return false;
  }
}
