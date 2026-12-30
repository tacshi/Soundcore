import Flutter
import Foundation
import MediaPlayer

@MainActor
final class BackgroundPlaybackBridge {
  static let shared = BackgroundPlaybackBridge()
  static let channelName = "com.capyvibe.soundcore/background_playback"

  private var channel: FlutterMethodChannel?
  private var remoteCommandsRegistered = false

  static func buildNowPlayingInfo(
    title: String,
    artist: String,
    durationMs: Int,
    positionMs: Int,
    playing: Bool,
    speed: Double
  ) -> [String: Any] {
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: title,
      MPMediaItemPropertyArtist: artist,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(max(0, positionMs)) / 1000.0,
      MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0.0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: speed,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
    ]
    if durationMs > 0 {
      info[MPMediaItemPropertyPlaybackDuration] = Double(durationMs) / 1000.0
    }
    return info
  }

  func configure(binaryMessenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: Self.channelName,
      binaryMessenger: binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      self.handle(call, result: result)
    }
    self.channel = channel
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "updateState":
      let args = call.arguments as? [String: Any] ?? [:]
      let title = (args["title"] as? String) ?? "安克录音豆"
      let artist = (args["artist"] as? String) ?? "安克录音豆"
      let durationMs = (args["durationMs"] as? NSNumber)?.intValue ?? 0
      let positionMs = (args["positionMs"] as? NSNumber)?.intValue ?? 0
      let playing = (args["playing"] as? Bool) ?? false
      let speed = (args["speed"] as? NSNumber)?.doubleValue ?? 1.0
      registerRemoteCommandsIfNeeded()
      setRemoteCommandsEnabled(true, canSeek: durationMs > 0)
      MPNowPlayingInfoCenter.default().nowPlayingInfo = Self.buildNowPlayingInfo(
        title: title,
        artist: artist,
        durationMs: durationMs,
        positionMs: positionMs,
        playing: playing,
        speed: speed
      )
      MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
      result(nil)
    case "clear":
      MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
      MPNowPlayingInfoCenter.default().playbackState = .stopped
      setRemoteCommandsEnabled(false, canSeek: false)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func registerRemoteCommandsIfNeeded() {
    guard !remoteCommandsRegistered else { return }
    remoteCommandsRegistered = true
    let center = MPRemoteCommandCenter.shared()

    center.playCommand.addTarget { [weak self] _ in
      self?.invokeRemote("play")
      return .success
    }
    center.pauseCommand.addTarget { [weak self] _ in
      self?.invokeRemote("pause")
      return .success
    }
    center.togglePlayPauseCommand.addTarget { [weak self] _ in
      self?.invokeRemote("togglePlayPause")
      return .success
    }
    center.stopCommand.addTarget { [weak self] _ in
      self?.invokeRemote("stop")
      return .success
    }
    center.skipBackwardCommand.preferredIntervals = [5]
    center.skipBackwardCommand.addTarget { [weak self] event in
      let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5.0
      let deltaMs = -Int((interval * 1000.0).rounded())
      self?.invokeRemote("seekBy", arguments: ["deltaMs": deltaMs])
      return .success
    }
    center.skipForwardCommand.preferredIntervals = [5]
    center.skipForwardCommand.addTarget { [weak self] event in
      let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5.0
      let deltaMs = Int((interval * 1000.0).rounded())
      self?.invokeRemote("seekBy", arguments: ["deltaMs": deltaMs])
      return .success
    }
    center.changePlaybackPositionCommand.addTarget { [weak self] event in
      guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
        return .commandFailed
      }
      let positionMs = max(0, Int((positionEvent.positionTime * 1000.0).rounded()))
      self?.invokeRemote("seekTo", arguments: ["positionMs": positionMs])
      return .success
    }
  }

  private func setRemoteCommandsEnabled(_ enabled: Bool, canSeek: Bool) {
    let center = MPRemoteCommandCenter.shared()
    center.playCommand.isEnabled = enabled
    center.pauseCommand.isEnabled = enabled
    center.togglePlayPauseCommand.isEnabled = enabled
    center.stopCommand.isEnabled = enabled
    center.skipBackwardCommand.isEnabled = enabled && canSeek
    center.skipForwardCommand.isEnabled = enabled && canSeek
    center.changePlaybackPositionCommand.isEnabled = enabled && canSeek
  }

  private func invokeRemote(_ method: String, arguments: Any? = nil) {
    DispatchQueue.main.async { [weak self] in
      self?.channel?.invokeMethod(method, arguments: arguments)
    }
  }
}
