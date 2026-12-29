import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var wakeObserver: NSObjectProtocol?
  private var wakeChannel: FlutterMethodChannel?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // Match the recorder's phone-like layout on first launch while keeping the
    // native macOS window fully resizable.
    self.contentMinSize = NSSize(width: 520, height: 720)
    self.setContentSize(NSSize(width: 625, height: 1000))
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "com.anker.anker_recorder/system_wake",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    self.wakeChannel = channel
    self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak channel] _ in
      channel?.invokeMethod("didWake", arguments: nil)
    }

    super.awakeFromNib()
  }

  deinit {
    if let observer = wakeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
  }
}
