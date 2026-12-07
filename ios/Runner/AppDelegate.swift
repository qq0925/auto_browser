import AVFoundation
import Flutter
import Photos
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  private let keepAliveChannelName = "com.example.auto_browser/background_keep_alive"
  private let mediaSaverChannelName = "com.example.auto_browser/media_saver"
  private var isScriptKeepAliveEnabled = false
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var silentAudioPlayer: AVAudioPlayer?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
    }
    GeneratedPluginRegistrant.register(with: self)

    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: keepAliveChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(false)
          return
        }
        switch call.method {
        case "startKeepAlive", "updateKeepAlive":
          self.isScriptKeepAliveEnabled = true
          self.startSilentAudioKeepAlive()
          if UIApplication.shared.applicationState == .background {
            self.beginShortBackgroundTask()
          }
          result(true)
        case "stopKeepAlive":
          self.isScriptKeepAliveEnabled = false
          self.stopSilentAudioKeepAlive()
          self.endShortBackgroundTask()
          result(true)
        case "isIgnoringBatteryOptimizations", "requestIgnoreBatteryOptimizations":
          result(false)
        default:
          result(FlutterMethodNotImplemented)
        }
      }

      let mediaChannel = FlutterMethodChannel(
        name: mediaSaverChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      mediaChannel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else {
          result(false)
          return
        }
        switch call.method {
        case "saveImageToGallery":
          guard let args = call.arguments as? [String: Any],
                let typedData = args["bytes"] as? FlutterStandardTypedData else {
            result(false)
            return
          }
          self.saveImageToPhotoLibrary(data: typedData.data, result: result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    registerLifecycleAndAudioObservers()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func saveImageToPhotoLibrary(data: Data, result: @escaping FlutterResult) {
    let performSave = {
      PHPhotoLibrary.shared().performChanges({
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .photo, data: data, options: nil)
      }) { success, _ in
        DispatchQueue.main.async {
          result(success)
        }
      }
    }

    if #available(iOS 14, *) {
      let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
      if status == .authorized || status == .limited {
        performSave()
      } else if status == .notDetermined {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
          if newStatus == .authorized || newStatus == .limited {
            performSave()
          } else {
            DispatchQueue.main.async { result(false) }
          }
        }
      } else {
        result(false)
      }
    } else {
      let status = PHPhotoLibrary.authorizationStatus()
      if status == .authorized {
        performSave()
      } else if status == .notDetermined {
        PHPhotoLibrary.requestAuthorization { newStatus in
          if newStatus == .authorized {
            performSave()
          } else {
            DispatchQueue.main.async { result(false) }
          }
        }
      } else {
        result(false)
      }
    }
  }

  private func registerLifecycleAndAudioObservers() {
    let nc = NotificationCenter.default
    nc.addObserver(
      self,
      selector: #selector(handleDidEnterBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    nc.addObserver(
      self,
      selector: #selector(handleWillEnterForeground),
      name: UIApplication.willEnterForegroundNotification,
      object: nil
    )
    nc.addObserver(
      self,
      selector: #selector(handleAudioInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: nil
    )
    nc.addObserver(
      self,
      selector: #selector(handleAudioRouteChange(_:)),
      name: AVAudioSession.routeChangeNotification,
      object: nil
    )
    nc.addObserver(
      self,
      selector: #selector(handleMediaServicesReset),
      name: AVAudioSession.mediaServicesWereResetNotification,
      object: nil
    )
  }

  @objc private func handleDidEnterBackground() {
    guard isScriptKeepAliveEnabled else { return }
    beginShortBackgroundTask()
    startSilentAudioKeepAlive()
  }

  @objc private func handleWillEnterForeground() {
    endShortBackgroundTask()
    if isScriptKeepAliveEnabled {
      ensureAudioPlayingIfNeeded()
    }
  }

  @objc private func handleAudioInterruption(_ notification: Notification) {
    guard isScriptKeepAliveEnabled else { return }
    guard let info = notification.userInfo,
          let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
      return
    }
    if type == .ended {
      startSilentAudioKeepAlive()
    }
  }

  @objc private func handleAudioRouteChange(_ notification: Notification) {
    guard isScriptKeepAliveEnabled else { return }
    ensureAudioPlayingIfNeeded()
  }

  @objc private func handleMediaServicesReset() {
    silentAudioPlayer = nil
    guard isScriptKeepAliveEnabled else { return }
    startSilentAudioKeepAlive()
  }

  /// 开启混音静音音频后台长驻保活（UIBackgroundModes: audio）
  private func startSilentAudioKeepAlive() {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)

      if silentAudioPlayer == nil {
        let wavData = buildSilentWavData()
        let player = try AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue)
        player.numberOfLoops = -1
        player.volume = 0.001
        player.prepareToPlay()
        silentAudioPlayer = player
      }

      if silentAudioPlayer?.isPlaying == false {
        silentAudioPlayer?.play()
      }
    } catch {
    }
  }

  private func ensureAudioPlayingIfNeeded() {
    guard isScriptKeepAliveEnabled else { return }
    if silentAudioPlayer == nil {
      startSilentAudioKeepAlive()
      return
    }
    if silentAudioPlayer?.isPlaying == false {
      do {
        try AVAudioSession.sharedInstance().setActive(true)
        silentAudioPlayer?.play()
      } catch {
      }
    }
  }

  private func stopSilentAudioKeepAlive() {
    silentAudioPlayer?.stop()
    silentAudioPlayer = nil
    do {
      try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
    }
  }

  /// 申请短时后台任务缓冲窗口，作为音频打断或极端情况的双重兜底
  private func beginShortBackgroundTask() {
    if backgroundTaskId != .invalid { return }
    backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "AuokScriptKeepAlive") { [weak self] in
      self?.endShortBackgroundTask()
    }
  }

  private func endShortBackgroundTask() {
    guard backgroundTaskId != .invalid else { return }
    let taskId = backgroundTaskId
    backgroundTaskId = .invalid
    UIApplication.shared.endBackgroundTask(taskId)
  }

  /// 纯内存构建 1 秒 8kHz 16-bit 单声道极微幅 PCM WAV（约 16KB），无需打包额外音频文件
  private func buildSilentWavData() -> Data {
    let sampleRate: UInt32 = 8000
    let numChannels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let sampleCount = Int(sampleRate)
    let dataSize = UInt32(sampleCount * Int(numChannels) * Int(bitsPerSample / 8))
    let chunkSize = 36 + dataSize

    var data = Data(capacity: 44 + Int(dataSize))
    data.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
    appendLittleEndian(chunkSize, to: &data)
    data.append(contentsOf: [0x57, 0x41, 0x56, 0x45])
    data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
    appendLittleEndian(UInt32(16), to: &data)
    appendLittleEndian(UInt16(1), to: &data)
    appendLittleEndian(numChannels, to: &data)
    appendLittleEndian(sampleRate, to: &data)
    let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
    appendLittleEndian(byteRate, to: &data)
    let blockAlign = numChannels * (bitsPerSample / 8)
    appendLittleEndian(blockAlign, to: &data)
    appendLittleEndian(bitsPerSample, to: &data)
    data.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
    appendLittleEndian(dataSize, to: &data)

    var pcm = Data(count: Int(dataSize))
    pcm.withUnsafeMutableBytes { rawBuffer in
      guard let ptr = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
      var i = 0
      while i < sampleCount {
        ptr[i] = 1
        i += 800
      }
    }
    data.append(pcm)
    return data
  }

  private func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { bytes in
      data.append(contentsOf: bytes)
    }
  }
}
