import Flutter
import MediaPlayer
import UIKit
import XCTest
@testable import Runner

class RunnerTests: XCTestCase {

  @MainActor
  func testRecordingShortcutIsConsumedExactlyOnce() {
    let suiteName = "RecordingShortcutBridgeTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let bridge = RecordingShortcutBridge(defaults: defaults)
    XCTAssertFalse(bridge.consumePendingStartRecording())

    bridge.enqueueStartRecording()
    bridge.enqueueStartRecording()

    XCTAssertTrue(bridge.consumePendingStartRecording())
    XCTAssertFalse(bridge.consumePendingStartRecording())
  }

  @MainActor
  func testNowPlayingInfoReflectsPlayingAndPausedRates() {
    let playing = BackgroundPlaybackBridge.buildNowPlayingInfo(
      title: "会议录音",
      artist: "安克录音豆",
      durationMs: 120_500,
      positionMs: 15_250,
      playing: true,
      speed: 1.5
    )
    XCTAssertEqual(playing[MPMediaItemPropertyTitle] as? String, "会议录音")
    XCTAssertEqual(playing[MPMediaItemPropertyArtist] as? String, "安克录音豆")
    XCTAssertEqual(playing[MPMediaItemPropertyPlaybackDuration] as? Double, 120.5)
    XCTAssertEqual(playing[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 15.25)
    XCTAssertEqual(playing[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1.5)

    let paused = BackgroundPlaybackBridge.buildNowPlayingInfo(
      title: "会议录音",
      artist: "安克录音豆",
      durationMs: 0,
      positionMs: -100,
      playing: false,
      speed: 1.5
    )
    XCTAssertNil(paused[MPMediaItemPropertyPlaybackDuration])
    XCTAssertEqual(paused[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0.0)
    XCTAssertEqual(paused[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0.0)
    XCTAssertEqual(paused[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Double, 1.5)
  }

}
