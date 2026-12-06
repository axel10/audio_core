import AVFoundation
import Foundation

#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

public final class AudioCorePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var channel: FlutterMethodChannel?
  private var converterChannel: FlutterMethodChannel?
  private let conversionQueue = DispatchQueue(
    label: "audio_core.plugin.convert",
    qos: .userInitiated
  )

  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #else
    let messenger = registrar.messenger
    #endif

    let channel = FlutterMethodChannel(
      name: "audio_core.player",
      binaryMessenger: messenger
    )
    let converterChannel = FlutterMethodChannel(
      name: "audio_core.audio_converter",
      binaryMessenger: messenger
    )
    let fftChannel = FlutterEventChannel(
      name: "audio_core.player/fft",
      binaryMessenger: messenger
    )

    let instance = AudioCorePlugin()
    debugPrint("[AudioCorePlugin] register: Created plugin instance \(Unmanaged.passUnretained(instance).toOpaque()).")

    instance.channel = channel
    instance.converterChannel = converterChannel
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.addMethodCallDelegate(instance, channel: converterChannel)
    fftChannel.setStreamHandler(instance)
    debugPrint("[AudioCorePlugin] register: Completed registration for instance \(Unmanaged.passUnretained(instance).toOpaque()).")
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "sayHello":
      result(nil)

    case "getCapabilities":
      result(AppleAudioTranscoder.capabilities())

    case "convertFile":
      guard let args = call.arguments as? [String: Any] else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Arguments are null", details: nil))
        return
      }
      conversionQueue.async {
        let payload = AppleAudioTranscoder.convert(request: args)
        DispatchQueue.main.async {
          result(payload)
        }
      }

    case "dispose":
      result(nil)

    case "logMessage":
      let message = Self.readString(call.arguments, key: "message") ?? ""
      let level = Self.readString(call.arguments, key: "level") ?? "info"
      self.logMessage(level: level, message: message)
      result(nil)

    case "hasIosMediaLibraryPermission":
      #if os(iOS)
      result(IosMediaLibraryService.shared.hasPermission())
      #else
      result(false)
      #endif

    case "ensureIosMediaLibraryPermission":
      #if os(iOS)
      IosMediaLibraryService.shared.ensurePermission { granted in
        result(granted)
      }
      #else
      result(false)
      #endif

    case "scanIosMediaLibrary":
      #if os(iOS)
      DispatchQueue.global(qos: .userInitiated).async {
        let items = IosMediaLibraryService.shared.scanAudioLibrary()
        DispatchQueue.main.async {
          result(items)
        }
      }
      #else
      result([])
      #endif

    case "resolveIosMediaStreamUrl":
      #if os(iOS)
      guard let uri = Self.readString(call.arguments, key: "uri") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "URI is null", details: nil))
        return
      }
      IosMediaStreamProxy.shared.resolveStreamURL(for: uri) { outcome in
        DispatchQueue.main.async {
          switch outcome {
          case .success(let streamUrl):
            result(streamUrl)
          case .failure(let error):
            result(FlutterError(
              code: "IOS_MEDIA_STREAM_PROXY_FAILED",
              message: error.localizedDescription,
              details: nil
            ))
          }
        }
      }
      #else
      result(nil)
      #endif

    case "extractIosMediaArtwork":
      #if os(iOS)
      guard let id = Self.readString(call.arguments, key: "id") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "id is null", details: nil))
        return
      }
      let assetUri = Self.readString(call.arguments, key: "uri")
      let maxSize = (call.arguments as? [String: Any])?["maxSize"] as? Int ?? 500
      DispatchQueue.global(qos: .userInitiated).async {
        let data = IosMediaLibraryService.shared.extractArtwork(
          persistentId: id,
          assetURLString: assetUri,
          maxSize: maxSize <= 0 ? 0 : max(64, maxSize)
        )
        DispatchQueue.main.async {
          result(data.map { FlutterStandardTypedData(bytes: $0) })
        }
      }
      #else
      result(nil)
      #endif

    case "getIosMediaAudioDetails":
      #if os(iOS)
      guard let uri = Self.readString(call.arguments, key: "uri") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "URI is null", details: nil))
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let details = IosMediaLibraryService.shared.extractAudioDetails(assetURLString: uri)
        DispatchQueue.main.async {
          result(details)
        }
      }
      #else
      result(nil)
      #endif

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  public func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    return nil
  }

  deinit {
    debugPrint("[AudioCorePlugin] deinit for instance \(Unmanaged.passUnretained(self).toOpaque())")
    cleanup()
  }

  private func cleanup() {
    debugPrint("[AudioCorePlugin] cleanup called for instance \(Unmanaged.passUnretained(self).toOpaque())")
    channel = nil
    converterChannel = nil
  }

  private func logMessage(level: String, message: String) {
    switch level.lowercased() {
    case "debug":
      debugPrint("[AudioCorePlugin] \(message)")
    case "warning":
      debugPrint("[AudioCorePlugin][warning] \(message)")
    case "error":
      debugPrint("[AudioCorePlugin][error] \(message)")
    default:
      debugPrint("[AudioCorePlugin] \(message)")
    }
  }

  private static func readString(_ arguments: Any?, key: String) -> String? {
    guard let args = arguments as? [String: Any] else { return nil }
    return args[key] as? String
  }
}
