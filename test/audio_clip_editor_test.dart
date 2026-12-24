import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/audio_clip_editor_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/shell.dart';
import 'package:anker_recorder/ui/widgets/inline_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _ClipController extends RecorderController {
  _ClipController() : super(loadPersistedState: false);

  Duration? createdStart;
  Duration? createdEnd;
  List<AudioClipRange>? createdRanges;
  Duration fakeDuration = const Duration(seconds: 60);
  List<SavedAudioClip> existing = const [];

  @override
  Future<void> prepareExported(String path, {int? fileId}) async {
    playingPath = path;
    playingFileId = fileId;
    duration = fakeDuration;
    position = Duration.zero;
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration target) async {
    position = target;
    notifyListeners();
  }

  @override
  Future<void> play() async {
    isPlaying = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
    notifyListeners();
  }

  @override
  Future<AudioClipResult> createClip({
    required String sourcePath,
    int? sourceFileId,
    required Duration start,
    required Duration end,
  }) async {
    createdStart = start;
    createdEnd = end;
    createdRanges = [AudioClipRange(start: start, end: end)];
    return AudioClipResult(
      path: '/tmp/200_片段.wav',
      clipId: 200,
      start: start,
      end: end,
      ranges: createdRanges!,
    );
  }

  @override
  Future<AudioClipResult> createClipFromRanges({
    required String sourcePath,
    int? sourceFileId,
    required List<AudioClipRange> ranges,
  }) async {
    createdStart = ranges.first.start;
    createdEnd = ranges.last.end;
    createdRanges = ranges;
    return AudioClipResult(
      path: '/tmp/201_片段_2段.wav',
      clipId: 201,
      start: ranges.first.start,
      end: ranges.last.end,
      ranges: ranges,
    );
  }

  @override
  Future<List<SavedAudioClip>> clipsForPath(String sourcePath) async =>
      existing;

  @override
  RecordingViewData recordingView(RecordingReference reference) =>
      RecordingViewData(
        reference: reference,
        path: reference.path ?? '/tmp/100.wav',
        title: '访谈录音',
        text: '转写文本',
      );
}

/// Simulates just_audio: play()'s future only completes once playback stops.
class _PendingPlayController extends _ClipController {
  Completer<void>? playCompleter;

  @override
  Future<void> play() {
    isPlaying = true;
    notifyListeners();
    playCompleter ??= Completer<void>();
    return playCompleter!.future;
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
    if (playCompleter != null && !playCompleter!.isCompleted) {
      playCompleter!.complete();
    }
    notifyListeners();
  }
}

/// Seek notifies with the old position first, then applies the target —
/// the lag a real player exhibits between seek request and position update.
class _LagSeekController extends _ClipController {
  @override
  Future<void> seekTo(Duration target) async {
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    position = target;
    notifyListeners();
  }
}

class _SlowSaveController extends _ClipController {
  _SlowSaveController(this.clipFilePath);

  final String clipFilePath;
  int createCalls = 0;

  @override
  Future<AudioClipResult> createClip({
    required String sourcePath,
    int? sourceFileId,
    required Duration start,
    required Duration end,
  }) async {
    createCalls++;
    createdStart = start;
    createdEnd = end;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    // Synchronous IO so the fake completes inside the fake-async zone.
    final file = File(clipFilePath);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(const [1], flush: true);
    return AudioClipResult(
      path: clipFilePath,
      clipId: 200,
      start: start,
      end: end,
    );
  }
}

/// prepareExported stays pending until the test completes [gate], modelling
/// a slow load during which the user can already edit.
class _PendingPrepareController extends _ClipController {
  final Completer<void> gate = Completer<void>();

  @override
  Future<void> prepareExported(String path, {int? fileId}) async {
    playingPath = path;
    playingFileId = fileId;
    duration = const Duration(seconds: 60);
    position = Duration.zero;
    notifyListeners();
    await gate.future;
  }
}

Future<void> _pumpEditor(
  WidgetTester tester,
  _ClipController controller, {
  Widget? child,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  // The editor loads duration/peaks/highlights with real file I/O, which
  // only progresses inside runAsync under the fake-async test zone.
  await tester.runAsync(() async {
    await tester.pumpWidget(
      ChangeNotifierProvider<RecorderController>.value(
        value: controller,
        child: MaterialApp(
          theme: AppTheme.light,
          home:
              child ??
              const AudioClipEditorScreen(
                path: '/tmp/100.wav',
                fileId: 100,
                title: '访谈录音',
              ),
        ),
      ),
    );
    for (var i = 0; i < 50 && controller.playingPath == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 150));
  });
  await tester.pumpAndSettle();
}

Finder chipText(String chipKey, String text) => find.descendant(
  of: find.byKey(ValueKey(chipKey)),
  matching: find.text(text),
);

void main() {
  testWidgets('both stepper rows stay on one line on narrow phones', (
    tester,
  ) async {
    final c = _ClipController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    for (final width in [390.0, 320.0]) {
      tester.view.physicalSize = Size(width, 844);
      await tester.pumpAndSettle();
      for (final edge in ['start', 'end']) {
        final centers = [
          for (final step in ['minus5', 'minus1', 'plus1', 'plus5'])
            tester.getCenter(find.byKey(ValueKey('clip-$edge-$step'))).dy,
        ];
        expect(centers, everyElement(closeTo(centers.first, 1)));
      }
    }
  });

  testWidgets('full range cannot save, steppers trim and save creates a clip', (
    tester,
  ) async {
    final c = _ClipController()
      ..existing = const [
        SavedAudioClip(
          path: '/tmp/200_旧片段.wav',
          clipId: 200,
          startMs: 5000,
          endMs: 55000,
          label: '旧片段',
          createdAtMs: 1,
        ),
      ];
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    expect(find.text('剪辑录音'), findsOneWidget);
    expect(chipText('clip-duration-readout', '01:00.0'), findsOneWidget);
    expect(find.text('已保存的片段'), findsOneWidget);
    expect(find.byKey(const ValueKey('clip-existing-200')), findsOneWidget);
    bool saveEnabled() =>
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('clip-save-button')),
            )
            .onPressed !=
        null;
    expect(saveEnabled(), isFalse);

    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    expect(chipText('clip-end-readout', '00:55.0'), findsOneWidget);
    expect(saveEnabled(), isTrue);

    await tester.tap(find.byKey(const ValueKey('clip-start-plus5')));
    await tester.pump();
    expect(chipText('clip-start-readout', '00:05.0'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('clip-save-button')));
    await tester.tap(find.byKey(const ValueKey('clip-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(c.createdStart, const Duration(seconds: 5));
    expect(c.createdEnd, const Duration(seconds: 55));
    expect(find.text('已保存到本地录音列表'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('dragging the end handle trims the selection', (tester) async {
    final c = _ClipController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    final waveform = find.byKey(const ValueKey('clip-waveform'));
    final rect = tester.getRect(waveform);
    final gesture = await tester.startGesture(
      Offset(rect.right - 4, rect.center.dy),
    );
    // Move incrementally like a finger drag: the first jump only crosses
    // the touch slop and fires drag-start, updates come from later moves.
    await gesture.moveTo(Offset(rect.left + rect.width * 0.8, rect.center.dy));
    await tester.pump();
    await gesture.moveTo(Offset(rect.left + rect.width * 0.5, rect.center.dy));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(chipText('clip-end-readout', '00:30.0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection playback loops back to the selection start', (
    tester,
  ) async {
    final c = _ClipController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('clip-start-plus5')));
    await tester.pump();

    await tester.ensureVisible(
      find.byKey(const ValueKey('clip-play-selection')),
    );
    await tester.tap(find.byKey(const ValueKey('clip-play-selection')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(c.isPlaying, isTrue);
    expect(c.position, const Duration(seconds: 5));

    // Simulate the playhead reaching the selection end (00:55).
    c.position = const Duration(seconds: 55);
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(c.position, const Duration(seconds: 5));
    expect(c.isPlaying, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail player clip button opens the editor', (tester) async {
    final c = _ClipController();
    addTearDown(c.dispose);
    const reference = RecordingReference(fileId: 100, path: '/tmp/100.wav');
    await _pumpEditor(
      tester,
      c,
      child: const RecordingDetailScreen(reference: reference),
    );

    expect(find.byType(InlinePlayer), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('inline-player-clip')));
    await tester.pumpAndSettle();

    expect(find.byType(AudioClipEditorScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('clip-waveform')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('changing the range during a save does not relabel its clip', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('clip-save-race-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final c = _SlowSaveController('${dir.path}/200_片段.wav');
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('clip-start-plus5')));
    await tester.pump();
    expect(chipText('clip-start-readout', '00:05.0'), findsOneWidget);
    expect(chipText('clip-end-readout', '00:55.0'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('clip-save-button')));
    await tester.tap(find.byKey(const ValueKey('clip-save-button')));
    await tester.pump();
    // Edit while the (slow) save is still running: range becomes 5–50.
    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));

    expect(c.createdStart, const Duration(seconds: 5));
    expect(c.createdEnd, const Duration(seconds: 55));
    // The saved banner belongs to the saved range, not the edited one.
    expect(find.text('已保存到本地录音列表'), findsNothing);
    expect(find.text('片段已保存，原录音保持不变'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(SnackBar), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);

    await tester.ensureVisible(find.byKey(const ValueKey('clip-save-button')));
    await tester.tap(find.byKey(const ValueKey('clip-save-button')));
    await tester.pump(const Duration(milliseconds: 150));

    expect(c.createCalls, 2);
    expect(c.createdEnd, const Duration(seconds: 50));
    expect(find.text('已保存到本地录音列表'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('moving only the start preserves the exact file end', (
    tester,
  ) async {
    final c = _ClipController()
      ..fakeDuration = const Duration(milliseconds: 10040);
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    await tester.tap(find.byKey(const ValueKey('clip-start-plus5')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('clip-save-button')));
    await tester.tap(find.byKey(const ValueKey('clip-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(c.createdStart, const Duration(seconds: 5));
    expect(c.createdEnd, const Duration(milliseconds: 10040));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a selection made while loading survives load completion', (
    tester,
  ) async {
    final c = _PendingPrepareController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);
    // Ready via the player duration even though _load is still pending.
    expect(chipText('clip-end-readout', '01:00.0'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    expect(chipText('clip-end-readout', '00:55.0'), findsOneWidget);

    await tester.runAsync(() async {
      c.gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();

    expect(chipText('clip-end-readout', '00:55.0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('set-to-playhead beyond the other edge moves that edge', (
    tester,
  ) async {
    final c = _ClipController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    for (var i = 0; i < 10; i++) {
      await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
      await tester.pump();
    }
    expect(chipText('clip-end-readout', '00:10.0'), findsOneWidget);

    c.position = const Duration(seconds: 30);
    c.notifyListeners();
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('clip-start-to-playhead')));
    await tester.pump();
    expect(chipText('clip-start-readout', '00:30.0'), findsOneWidget);
    expect(chipText('clip-end-readout', '00:31.0'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('clip-end-to-playhead')));
    await tester.pump();
    expect(chipText('clip-start-readout', '00:29.0'), findsOneWidget);
    expect(chipText('clip-end-readout', '00:30.0'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('loop at file end repeats with a pending play() future', (
    tester,
  ) async {
    final c = _PendingPlayController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    final playSelection = find.byKey(const ValueKey('clip-play-selection'));
    await tester.ensureVisible(playSelection);
    await tester.tap(playSelection);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.isPlaying, isTrue);

    // First completion at the file end (position reset to zero by player).
    c.position = const Duration(milliseconds: 59900);
    c.notifyListeners();
    await tester.pump();
    c.position = Duration.zero;
    c.isPlaying = false;
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.isPlaying, isTrue);

    // During the second pass, move the end earlier; the loop must honor it
    // even though the play() future from the restart is still pending.
    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    c.position = const Duration(seconds: 55);
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.position, Duration.zero);
    expect(c.isPlaying, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an external pause near the end does not restart playback', (
    tester,
  ) async {
    final c = _ClipController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    final playSelection = find.byKey(const ValueKey('clip-play-selection'));
    await tester.ensureVisible(playSelection);
    await tester.tap(playSelection);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.isPlaying, isTrue);

    c.position = const Duration(milliseconds: 59900);
    c.notifyListeners();
    await tester.pump();
    // Pause from outside the editor (background controls): position stays.
    c.isPlaying = false;
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(c.isPlaying, isFalse);
    expect(c.position, const Duration(milliseconds: 59900));
    expect(tester.takeException(), isNull);
  });

  testWidgets('selection playback begins at the start despite seek lag', (
    tester,
  ) async {
    final c = _LagSeekController();
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);

    await tester.tap(find.byKey(const ValueKey('clip-loop-switch')));
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
      await tester.pump();
    }
    expect(chipText('clip-end-readout', '00:10.0'), findsOneWidget);

    // Full track already playing beyond the selection end.
    c.position = const Duration(seconds: 30);
    c.isPlaying = true;
    c.notifyListeners();
    await tester.pump();

    final playSelection = find.byKey(const ValueKey('clip-play-selection'));
    await tester.ensureVisible(playSelection);
    await tester.tap(playSelection);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    expect(c.isPlaying, isTrue);
    expect(c.position, Duration.zero);

    // Loop is off: reaching the selection end pauses there.
    c.position = const Duration(seconds: 10);
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(c.isPlaying, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('saved-clips list refreshes when the catalog changes', (
    tester,
  ) async {
    final c = _ClipController()
      ..existing = const [
        SavedAudioClip(
          path: '/tmp/200_旧片段.wav',
          clipId: 200,
          startMs: 5000,
          endMs: 55000,
          label: '旧片段',
          createdAtMs: 1,
        ),
      ];
    addTearDown(c.dispose);
    await _pumpEditor(tester, c);
    expect(find.byKey(const ValueKey('clip-existing-200')), findsOneWidget);

    c.existing = const [];
    c.exportedPaths = ['/tmp/999.wav'];
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.byKey(const ValueKey('clip-existing-200')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shell hides the mini player over the editor and the saved '
      'snackbar still opens the clip after leaving', (tester) async {
    final c = _ClipController()..exportedPaths = ['/tmp/100.wav'];
    addTearDown(c.dispose);
    await _pumpEditor(tester, c, child: const AppShell());

    await tester.tap(find.byKey(const ValueKey('recording-row-/tmp/100.wav')));
    await tester.pumpAndSettle();
    // Tap and pump inside runAsync so the editor's first frame (and its
    // file IO) starts in the real zone.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('inline-player-clip')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();
    });
    await tester.pumpAndSettle();

    expect(find.byType(AudioClipEditorScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('compact-player')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('clip-end-minus5')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey('clip-save-button')));
    await tester.tap(find.byKey(const ValueKey('clip-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('片段已保存，原录音保持不变'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(AudioClipEditorScreen), findsNothing);
    expect(find.byType(RecordingDetailScreen), findsOneWidget);

    await tester.tap(find.text('查看片段'));
    await tester.pumpAndSettle();
    expect(
      find.byType(RecordingDetailScreen, skipOffstage: false),
      findsNWidgets(2),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'splitting at playhead and deleting a part exports the remaining part',
    (tester) async {
      final c = _ClipController();
      addTearDown(c.dispose);
      await _pumpEditor(tester, c);

      // Initially playhead is at 0s so split is disabled, and delete is disabled
      // because only one part exists.
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('clip-split-button')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('clip-delete-segment-button')),
            )
            .onPressed,
        isNull,
      );

      // Move playhead to 20s and split into [0-20s] and [20-60s].
      c.position = const Duration(seconds: 20);
      c.notifyListeners();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('clip-split-button')));
      await tester.pump();

      expect(find.byKey(const ValueKey('clip-segment-0')), findsOneWidget);
      expect(find.byKey(const ValueKey('clip-segment-1')), findsOneWidget);
      // First half is selected right after splitting; delete it.
      await tester.tap(
        find.byKey(const ValueKey('clip-delete-segment-button')),
      );
      await tester.pump();

      expect(chipText('clip-start-readout', '00:20.0'), findsOneWidget);
      expect(chipText('clip-end-readout', '01:00.0'), findsOneWidget);
      expect(chipText('clip-duration-readout', '00:40.0'), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(const ValueKey('clip-save-button')),
      );
      await tester.tap(find.byKey(const ValueKey('clip-save-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(c.createdStart, const Duration(seconds: 20));
      expect(c.createdEnd, const Duration(seconds: 60));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'splitting twice and deleting middle skips deleted gap on audition and splices on save',
    (tester) async {
      final c = _ClipController();
      addTearDown(c.dispose);
      await _pumpEditor(tester, c);

      // Split at 15s -> [0-15s], [15-60s].
      c.position = const Duration(seconds: 15);
      c.notifyListeners();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('clip-split-button')));
      await tester.pump();

      // Split at 40s -> [0-15s], [15-40s] (selected), [40-60s].
      c.position = const Duration(seconds: 40);
      c.notifyListeners();
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('clip-split-button')));
      await tester.pump();

      // Delete middle part [15-40s].
      await tester.tap(
        find.byKey(const ValueKey('clip-delete-segment-button')),
      );
      await tester.pump();
      expect(chipText('clip-duration-readout', '00:35.0'), findsOneWidget);

      // Selecting the deleted chip shows the restore button; undo also works.
      await tester.tap(find.byKey(const ValueKey('clip-segment-1')));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('clip-restore-segment-button')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('clip-restore-segment-button')),
      );
      await tester.pump();
      expect(chipText('clip-duration-readout', '01:00.0'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('clip-undo-button')));
      await tester.pump();
      expect(chipText('clip-duration-readout', '00:35.0'), findsOneWidget);

      // Audition plays [0-15s] then jumps over [15-40s] straight to 40s.
      await tester.ensureVisible(
        find.byKey(const ValueKey('clip-play-selection')),
      );
      await tester.tap(find.byKey(const ValueKey('clip-play-selection')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(c.isPlaying, isTrue);
      expect(c.position, Duration.zero);

      c.position = const Duration(seconds: 15);
      c.notifyListeners();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(c.position, const Duration(seconds: 40));

      // Save splices both kept ranges via createClipFromRanges.
      await tester.ensureVisible(
        find.byKey(const ValueKey('clip-save-button')),
      );
      await tester.tap(find.byKey(const ValueKey('clip-save-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(c.createdRanges, const [
        AudioClipRange(start: Duration.zero, end: Duration(seconds: 15)),
        AudioClipRange(
          start: Duration(seconds: 40),
          end: Duration(seconds: 60),
        ),
      ]);
      expect(tester.takeException(), isNull);
    },
  );
}
