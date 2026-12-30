import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets(
    'ElevenLabs settings show key and language without translation controls',
    (tester) async {
      tester.view.physicalSize = const Size(390, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = RecorderController(loadPersistedState: false)
        ..setSpeechProvider(SttProvider.elevenlabs);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: controller,
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      expect(find.byKey(const ValueKey('apikey-elevenlabs')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('transcript-language-selector')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('stt-display-mode-selector')),
        findsNothing,
      );
      expect(find.text('录音时生成文字'), findsOneWidget);
      expect(find.textContaining('Apple 设备端需要'), findsNothing);
    },
  );
}
