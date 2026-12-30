import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/wifi/wifi_export_service.dart';
import 'package:anker_recorder/ui/screens/files_screen.dart';
import 'package:anker_recorder/ui/screens/recording_detail_screen.dart';
import 'package:anker_recorder/ui/widgets/widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Finder iconButton(String tooltip) => find.byWidgetPredicate(
    (widget) => widget is IconButton && widget.tooltip == tooltip,
  );

  Future<void> pumpFiles(
    WidgetTester tester,
    RecorderController controller, {
    Size size = const Size(390, 844),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(body: FilesBody()),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('compact rows open a detail page without expanding the library', (
    tester,
  ) async {
    const path = '/tmp/1783917051.wav';
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path]
      ..transcriptsByPath[path] = List.generate(
        100,
        (i) => '第 $i 段转写文本',
      ).join('\n');
    addTearDown(controller.dispose);
    await pumpFiles(tester, controller);
    final preview = tester.widget<Text>(
      find.byKey(const ValueKey('recording-preview-$path')),
    );
    expect(preview.maxLines, 2);
    expect(find.byTooltip('更多操作'), findsNothing);
    expect(find.byType(SurfaceCard), findsNothing);
    await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
    await tester.pumpAndSettle();
    expect(find.byTooltip('更多操作'), findsOneWidget);
    expect(find.byTooltip('复制原文'), findsOneWidget);
    expect(find.text('第 0 段转写文本'), findsOneWidget);
    expect(find.text('第 99 段转写文本'), findsNothing);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('recording-preview-$path')),
      findsOneWidget,
    );
  });

  testWidgets(
    'device download stays available while another file auto transfers',
    (tester) async {
      final c = _AutoTransferController();
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (2)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byTooltip('正在下载'), findsOneWidget);
      final wifiAll = find.ancestor(
        of: find.text('通过 Wi-Fi 下载全部'),
        matching: find.byType(OutlinedButton),
      );
      expect(tester.widget<OutlinedButton>(wifiAll).onPressed, isNotNull);
      await tester.tap(wifiAll);
      await tester.pump();
      expect(c.wifiExportCalls, 1);

      final download = iconButton('通过蓝牙下载');
      expect(tester.widget<IconButton>(download).onPressed, isNotNull);
      await tester.tap(download);
      await tester.pump();
      expect(c.downloadingFileId, 102);

      // Even during an active manual BLE download, Wi-Fi transfer stays enabled
      // and multi-select remains usable to pick files for Wi-Fi transfer.
      expect(tester.widget<OutlinedButton>(wifiAll).onPressed, isNotNull);
      await tester.longPress(
        find.byKey(const ValueKey('device-recording-row-102')),
      );
      await tester.pump();
      expect(c.selectedFileIds, {102});
      final saveSelected = iconButton('下载所选');
      expect(tester.widget<IconButton>(saveSelected).onPressed, isNotNull);
    },
  );

  testWidgets(
    'device delete stays available during auto transfer and confirms first',
    (tester) async {
      final c = _AutoTransferController();
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (2)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(find.byTooltip('正在下载'), findsOneWidget);

      final deletes = find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == '在设备上删除',
      );
      expect(deletes, findsNWidgets(2));
      expect(
        tester
            .widgetList<IconButton>(deletes)
            .every((b) => b.onPressed != null),
        isTrue,
      );

      await tester.tap(deletes.first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('删除设备端录音？'), findsOneWidget);
      expect(c.deletedIds, isEmpty);

      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(c.deletedIds, [103]);
    },
  );

  testWidgets(
    'detail download shows progress, offers Wi-Fi transfer, and enables sharing while backlog continues',
    (tester) async {
      final c = _AutoTransferController();
      addTearDown(c.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<RecorderController>.value(
          value: c,
          child: const MaterialApp(
            home: RecordingDetailScreen(
              reference: RecordingReference(fileId: 102),
            ),
          ),
        ),
      );
      expect(tester.widget<IconButton>(iconButton('分享录音')).onPressed, isNull);
      final wifiButton = find.ancestor(
        of: find.text('通过 Wi-Fi 下载'),
        matching: find.byType(OutlinedButton),
      );
      expect(tester.widget<OutlinedButton>(wifiButton).onPressed, isNotNull);
      await tester.tap(find.text('下载录音'));
      await tester.pump();
      expect(c.downloadingFileId, 102);
      expect(find.text('下载中…'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(tester.widget<OutlinedButton>(wifiButton).onPressed, isNotNull);
      await tester.tap(wifiButton);
      await tester.pump();
      expect(c.lastWifiTargetIds, [102]);
      c.wifiError = '等待 SoftAP IP（1A05）超时';
      await tester.tap(wifiButton);
      await tester.pump();
      expect(find.text('等待 SoftAP IP（1A05）超时'), findsOneWidget);
      c.wifiError = null;
      c.finishDownload();
      await tester.pump();
      expect(c.autoTransferActive, isTrue);
      expect(find.text('下载中…'), findsNothing);
      expect(
        tester.widget<IconButton>(iconButton('分享录音')).onPressed,
        isNotNull,
      );
      await tester.tap(find.byTooltip('更多操作'));
      await tester.pump();
      expect(
        tester
            .widget<PopupMenuItem<String>>(
              find.ancestor(
                of: find.text('保存录音'),
                matching: find.byType(PopupMenuItem<String>),
              ),
            )
            .enabled,
        isTrue,
      );
    },
  );

  for (final device in [false, true]) {
    for (final populated in [false, true]) {
      testWidgets(
        'pull refreshes ${device ? 'device' : 'local'} ${populated ? 'short' : 'empty'} list',
        (tester) async {
          final c = _RefreshRecorderController()..connected = true;
          if (populated) {
            c.exportedPaths = ['/tmp/1783917051.wav'];
            c.files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)];
          }
          addTearDown(c.dispose);
          await pumpFiles(tester, c);
          if (device) {
            await tester.tap(find.text(populated ? '设备端 (1)' : '设备端'));
            await tester.pumpAndSettle();
          }
          expect(find.byTooltip('刷新'), findsNothing);
          expect(find.text('获取列表'), findsNothing);
          final refresh = find.byKey(
            ValueKey(
              device ? 'device-recordings-refresh' : 'local-recordings-refresh',
            ),
          );
          await tester.drag(refresh, const Offset(0, 350));
          await tester.pump();
          await tester.pump(const Duration(seconds: 1));
          expect(c.deviceRefreshes, device ? 1 : 0);
          expect(c.localRefreshes, device ? 0 : 1);
          expect(find.byType(RefreshProgressIndicator), findsOneWidget);
          c.finished.complete();
          await tester.pumpAndSettle();
          expect(find.byType(RefreshProgressIndicator), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'download-all action is absent when every device recording is local',
    (tester) async {
      const path = '/tmp/1783917051.wav';
      final c = RecorderController(loadPersistedState: false)
        ..connected = true
        ..exportedPaths = [path]
        ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)]
        ..localPathsByFileId[1783917051] = path;
      addTearDown(c.dispose);
      await pumpFiles(tester, c);
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('全部已下载'), findsNothing);
      expect(find.text('通过 Wi-Fi 下载全部'), findsNothing);
      expect(find.byTooltip('刷新'), findsNothing);
    },
  );

  testWidgets('speaker names use one menu action and update the recording', (
    tester,
  ) async {
    const path = '/tmp/1783917051.wav';
    final controller = RecorderController(loadPersistedState: false)
      ..exportedPaths = [path]
      ..transcriptsByPath[path] = '说话人 1：第一句话\n说话人 2：第二句话';
    addTearDown(controller.dispose);
    await pumpFiles(tester, controller);
    await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
    await tester.pumpAndSettle();
    expect(find.byType(ActionChip), findsNothing);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人姓名'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('说话人 1'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('speaker-name-input')),
      '张三：',
    );
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();
    expect(controller.transcriptForPath(path), startsWith('张三：第一句话'));
    expect(find.text('张三：第一句话'), findsOneWidget);
  });

  testWidgets(
    'retranscription is confirmed before replacing an existing result',
    (tester) async {
      const path = '/tmp/1783917051.wav';
      final controller = _TrackingRecorderController()
        ..exportedPaths = [path]
        ..transcriptsByPath[path] = '说话人 1：测试';
      controller.setSonioxApiKey('test-key');
      addTearDown(controller.dispose);
      await pumpFiles(tester, controller);
      await tester.tap(find.byKey(const ValueKey('recording-row-$path')));
      await tester.pumpAndSettle();
      Future<void> confirmDialog() async {
        await tester.tap(find.byTooltip('更多操作'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('重新转写'));
        await tester.pumpAndSettle();
      }

      await confirmDialog();
      expect(find.text('重新转写？'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(controller.transcribeCalls, 0);
      await confirmDialog();
      await tester.tap(find.widgetWithText(FilledButton, '重新转写'));
      await tester.pumpAndSettle();
      expect(controller.transcribeCalls, 1);
    },
  );

  for (final variant in [
    (const Size(393, 852), 1.0),
    (const Size(320, 740), 2.0),
  ]) {
    testWidgets(
      'long press selects rows and keeps batch actions inline at ${variant.$2}x',
      (tester) async {
        const path = '/tmp/1783917051.wav';
        final c = RecorderController(loadPersistedState: false)
          ..connected = true
          ..exportedPaths = [path]
          ..files = [
            OfflineFileEntry(fileId: 1783917051, sizeBytes: 160),
            OfflineFileEntry(fileId: 1783917052, sizeBytes: 160),
          ];
        addTearDown(c.dispose);
        await pumpFiles(tester, c, size: variant.$1, scale: variant.$2);
        expect(find.text('批量管理'), findsNothing);
        await tester.longPress(
          find.byKey(const ValueKey('recording-row-$path')),
        );
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
        expect(find.byTooltip('更多操作'), findsNothing);
        expect(find.text('保存所选'), findsNothing);
        expect(find.text('删除所选'), findsNothing);
        final save = find.byTooltip('保存所选');
        final delete = find.byTooltip('删除所选');
        final cancel = find.byTooltip('取消选择');
        expect(tester.getCenter(save).dy, tester.getCenter(cancel).dy);
        expect(tester.getCenter(delete).dy, tester.getCenter(cancel).dy);
        expect(tester.getSize(save).width, greaterThanOrEqualTo(48));
        expect(tester.takeException(), isNull);
        // Repeating the gesture retains the selected row; it never opens detail.
        await tester.longPress(
          find.byKey(const ValueKey('recording-row-$path')),
        );
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
        final compact = variant.$2 > 1;
        await tester.tap(compact ? find.byTooltip('清空') : find.text('清空'));
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
        expect(
          tester
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.save_alt_rounded),
              )
              .onPressed,
          isNull,
        );
        await tester.tap(compact ? find.byTooltip('全选') : find.text('全选'));
        await tester.pumpAndSettle();
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
        await tester.tap(cancel);
        await tester.tap(find.text('设备端 (2)'));
        await tester.pumpAndSettle();
        expect(find.text('批量管理'), findsNothing);
        await tester.longPress(
          find.byKey(const ValueKey('device-recording-row-1783917051')),
        );
        await tester.pumpAndSettle();
        expect(c.selectedFileIds, {1783917051});
        await tester.tap(compact ? find.byTooltip('全选') : find.text('全选'));
        await tester.pumpAndSettle();
        expect(c.selectedFileIds, {1783917051, 1783917052});
        expect(
          tester.getCenter(find.byTooltip('下载所选')).dy,
          tester.getCenter(find.byTooltip('删除所选')).dy,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  test(
    'share payload always includes audio and includes transcript when set',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'anker-recorder-share-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final stem = DateTime.now().microsecondsSinceEpoch;
      final audio = File('${directory.path}/$stem.wav');
      await audio.writeAsBytes([1, 2, 3]);

      final controller = RecorderController(loadPersistedState: false)
        ..transcriptsByPath[audio.path] = '说话人 1：第一行<end>说话人 1：第二行'
        ..speakerAliasesByPath[audio.path] = {'1': '张三'};
      addTearDown(controller.dispose);

      final paths = await controller.prepareLocalSharePaths([audio.path]);
      addTearDown(() => File(paths.last).delete());

      expect(paths.first, audio.path);
      expect(paths, hasLength(2));
      expect(await File(paths.last).readAsString(), '张三：第一行\n张三：第二行');
    },
  );

  testWidgets(
    'local selection toolbar places rename left of save and renames a single selected item',
    (tester) async {
      const pathA = '/tmp/1783917051_旧名.wav';
      const pathB = '/tmp/1783917052_第二条.wav';
      final c = _RenameTrackingController()
        ..connected = true
        ..exportedPaths = [pathA, pathB]
        ..files = [OfflineFileEntry(fileId: 1783917051, sizeBytes: 160)];
      addTearDown(c.dispose);

      await pumpFiles(tester, c);
      await tester.longPress(
        find.byKey(const ValueKey('recording-row-$pathA')),
      );
      await tester.pumpAndSettle();

      final renameBtn = iconButton('重命名');
      final saveBtn = iconButton('保存所选');
      expect(renameBtn, findsOneWidget);
      expect(tester.widget<IconButton>(renameBtn).onPressed, isNotNull);
      expect(
        tester.getCenter(renameBtn).dx,
        lessThan(tester.getCenter(saveBtn).dx),
      );
      expect(
        tester.getCenter(renameBtn).dy,
        closeTo(tester.getCenter(saveBtn).dy, 1),
      );

      // Selecting a second item disables rename until only 1 item is selected.
      await tester.tap(find.byKey(const ValueKey('recording-row-$pathB')));
      await tester.pumpAndSettle();
      expect(tester.widget<IconButton>(renameBtn).onPressed, isNull);

      // Deselecting the second item re-enables rename and renames the first.
      await tester.tap(find.byKey(const ValueKey('recording-row-$pathB')));
      await tester.pumpAndSettle();
      expect(tester.widget<IconButton>(renameBtn).onPressed, isNotNull);

      await tester.tap(renameBtn);
      await tester.pumpAndSettle();
      expect(find.text('重命名录音'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('local-rename-input')),
        '新名称',
      );
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pumpAndSettle();

      expect(c.renamedCalls, [(pathA, '新名称')]);
      // Selection mode closes cleanly after a successful rename.
      expect(
        find.byKey(const ValueKey('recording-selection-toolbar')),
        findsNothing,
      );

      // Device tab does not show a rename button.
      await tester.tap(find.text('设备端 (1)'));
      await tester.pumpAndSettle();
      await tester.longPress(
        find.byKey(const ValueKey('device-recording-row-1783917051')),
      );
      await tester.pumpAndSettle();
      expect(iconButton('重命名'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}

class _RenameTrackingController extends RecorderController {
  _RenameTrackingController() : super(loadPersistedState: false);

  final renamedCalls = <(String, String)>[];

  @override
  Future<String> renameLocalExport(String path, String label) async {
    renamedCalls.add((path, label));
    final updated = '/tmp/1783917051_$label.wav';
    exportedPaths = [
      for (final item in exportedPaths) item == path ? updated : item,
    ];
    notifyListeners();
    return updated;
  }
}

class _TrackingRecorderController extends RecorderController {
  _TrackingRecorderController() : super(loadPersistedState: false);

  int transcribeCalls = 0;

  @override
  Future<void> transcribeRecording(
    RecordingReference reference, {
    String? sourceLanguage,
    bool prepareLanguages = false,
  }) async {
    transcribeCalls++;
  }
}

class _AutoTransferController extends RecorderController {
  _AutoTransferController() : super(loadPersistedState: false) {
    connected = true;
    phase = AppPhase.busy;
    files = [
      OfflineFileEntry(fileId: 103, sizeBytes: 160),
      OfflineFileEntry(fileId: 102, sizeBytes: 160),
    ];
  }

  int wifiExportCalls = 0;
  List<int>? lastWifiTargetIds;
  String? wifiError;
  final deletedIds = <int>[];

  @override
  Future<void> deleteFile(int fileId) async {
    deletedIds.add(fileId);
  }

  @override
  bool get autoTransferActive => true;
  @override
  int? get activeBleDownloadFileId => downloadingFileId ?? 103;
  @override
  Future<WifiEndpoint?> beginWifiExport({List<OfflineFileEntry>? files}) async {
    wifiExportCalls++;
    lastWifiTargetIds = files?.map((f) => f.fileId).toList();
    errorMessage = wifiError;
    notifyListeners();
    return null;
  }

  @override
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    downloadingFileId = file.fileId;
    notifyListeners();
  }

  void finishDownload() {
    final id = downloadingFileId!;
    final path = '/tmp/$id.wav';
    exportedPaths.add(path);
    localPathsByFileId[id] = path;
    downloadingFileId = null;
    notifyListeners();
  }
}

class _RefreshRecorderController extends RecorderController {
  _RefreshRecorderController() : super(loadPersistedState: false);
  final finished = Completer<void>();
  int localRefreshes = 0;
  int deviceRefreshes = 0;

  @override
  Future<void> refreshLocalFiles() {
    localRefreshes++;
    return finished.future;
  }

  @override
  Future<void> refreshDeviceFiles() {
    deviceRefreshes++;
    return finished.future;
  }
}
