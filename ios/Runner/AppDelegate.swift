import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    AppleSpeechBridge.shared.configure(
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    RecordingShortcutBridge.shared.configure(
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    BackgroundPlaybackBridge.shared.configure(
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
  }
}
