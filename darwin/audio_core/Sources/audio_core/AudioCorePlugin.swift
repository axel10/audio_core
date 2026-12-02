import AVFoundation
import Foundation

#if os(iOS)
import Flutter
import UniformTypeIdentifiers
#elseif os(macOS)
import FlutterMacOS
#endif

public final class AudioCorePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private enum ActivePickerMode {
    case directory
    case files
  }

  private static let sharedFileAccess = SecurityScopedFileAccessCoordinator()
  let fileAccess: SecurityScopedFileAccessCoordinator
  private var channel: FlutterMethodChannel?
  private var appleFileAccessChannel: FlutterMethodChannel?
  private var appleOpenedFilesChannel: FlutterMethodChannel?
  private var converterChannel: FlutterMethodChannel?
  private var pendingPickerResult: FlutterResult?
  private var activePickerMode: ActivePickerMode?
  private var isOpenedFilesChannelReady = false
  private let conversionQueue = DispatchQueue(
    label: "audio_core.plugin.convert",
    qos: .userInitiated
  )
  
  private var preparedAccessPaths: [String: Int] = [:]
  private let preparedAccessPathsLock = NSLock()

  /// 冷启动或 Dart 尚未调用 `AppleOpenedFiles.attach()` 时攒下的外部打开路径。
  private static var pendingOpenedPaths: [String] = []
  private static let pendingOpenedPathsLock = NSLock()

  public override convenience init() {
    self.init(fileAccess: Self.sharedFileAccess)
  }

  init(fileAccess: SecurityScopedFileAccessCoordinator) {
    self.fileAccess = fileAccess
    super.init()
  }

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
    let appleFileAccessChannel = FlutterMethodChannel(
      name: "audio_core.apple_file_access",
      binaryMessenger: messenger
    )
    let appleOpenedFilesChannel = FlutterMethodChannel(
      name: "audio_core.apple_opened_files",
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
    
    // 每个 FlutterEngine / macOS 副窗口创建独立插件实例，绑定各自的 MethodChannel，
    // 避免多窗口或热重启时互相覆盖通道；所有实例共享同一份进程级 `sharedFileAccess` 账本。
    let instance = AudioCorePlugin(fileAccess: sharedFileAccess)
    debugPrint("[AudioCorePlugin] register: Created plugin instance \(Unmanaged.passUnretained(instance).toOpaque()).")
    
    instance.channel = channel
    instance.appleFileAccessChannel = appleFileAccessChannel
    instance.appleOpenedFilesChannel = appleOpenedFilesChannel
    instance.converterChannel = converterChannel
    registrar.addMethodCallDelegate(instance, channel: channel)
    registrar.addMethodCallDelegate(instance, channel: appleFileAccessChannel)
    registrar.addMethodCallDelegate(instance, channel: appleOpenedFilesChannel)
    registrar.addMethodCallDelegate(instance, channel: converterChannel)
    #if os(iOS)
    // 文档打开走的是 UIScene 生命周期（冷启动 `willConnectTo` / 热启动 `openURLContexts`），
    // Flutter 的插件生命周期委托只转发 openURL（自定义 scheme），
    // 所以必须额外注册为 scene 委托，否则「文件 app → 用 Vynody 打开」无人接收。
    if #available(iOS 13.0, *) {
      registrar.addSceneDelegate(instance)
    }
    #endif
    fftChannel.setStreamHandler(instance)
    debugPrint("[AudioCorePlugin] register: Completed registration for instance \(Unmanaged.passUnretained(instance).toOpaque()).")
  }

  private func normalizedFilePath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
      return url.standardizedFileURL.resolvingSymlinksInPath().path
    }
    return URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
  }

  private func prepareForFileWrite(path: String) throws {
    let normalized = normalizedFilePath(path)
    preparedAccessPathsLock.lock()
    defer { preparedAccessPathsLock.unlock() }
    let count = preparedAccessPaths[normalized] ?? 0
    if count == 0 {
      _ = try fileAccess.acquireAccess(for: normalized)
    }
    preparedAccessPaths[normalized] = count + 1
  }

  private func finishFileWrite(path: String) {
    let normalized = normalizedFilePath(path)
    preparedAccessPathsLock.lock()
    defer { preparedAccessPathsLock.unlock() }
    guard let count = preparedAccessPaths[normalized], count > 0 else { return }
    if count == 1 {
      fileAccess.releaseAccess(for: normalized)
      preparedAccessPaths.removeValue(forKey: normalized)
    } else {
      preparedAccessPaths[normalized] = count - 1
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "sayHello":
      result(nil)

    case "prepareForFileWrite":
      do {
        if let paths = Self.readStringArray(call.arguments, key: "paths"), !paths.isEmpty {
          for path in paths {
            try prepareForFileWrite(path: path)
          }
        } else if let path = Self.readString(call.arguments, key: "path") {
          try prepareForFileWrite(path: path)
        }
        result(nil)
      } catch {
        result(FlutterError(
          code: "PREPARE_FILE_WRITE_FAILED",
          message: error.localizedDescription,
          details: nil
        ))
      }

    case "finishFileWrite":
      if let paths = Self.readStringArray(call.arguments, key: "paths"), !paths.isEmpty {
        for path in paths {
          finishFileWrite(path: path)
        }
      } else if let path = Self.readString(call.arguments, key: "path") {
        finishFileWrite(path: path)
      }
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

    case "pickAndAuthorizeDirectory":
      #if os(iOS)
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
      picker.allowsMultipleSelection = false
      presentDocumentPicker(picker, mode: .directory, result: result)
      #else
      result(nil)
      #endif

    case "pickAndAuthorizeFiles":
      #if os(iOS)
      let extensions = Self.readStringArray(call.arguments, key: "extensions") ?? []
      let allowMultiple = (call.arguments as? [String: Any])?["allowMultiple"] as? Bool ?? false
      let mappedTypes = extensions
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .map { $0.hasPrefix(".") ? String($0.dropFirst()) : $0 }
        .filter { !$0.isEmpty }
        .compactMap { UTType(filenameExtension: $0) }
      let contentTypes = mappedTypes.isEmpty ? [UTType.item] : mappedTypes
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
      picker.allowsMultipleSelection = allowMultiple
      presentDocumentPicker(picker, mode: .files, result: result)
      #else
      result(nil)
      #endif

    case "registerPersistentAccess":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      result(fileAccess.registerPersistentAccess(for: path))

    case "forgetPersistentAccess":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      fileAccess.forgetPersistentAccess(for: path)
      result(nil)

    case "hasPersistentAccess":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      result(fileAccess.hasPersistentAccess(for: path))

    case "listPersistentAccessPaths":
      result(fileAccess.listPersistentAccessPaths())

    case "resolveBookmarkPath":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      result(fileAccess.resolveBookmarkPath(for: path))

    #if DEBUG
    case "debugVerifyMinimalBookmarkRoundtrip":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      result(fileAccess.debugVerifyMinimalBookmarkRoundtrip(for: path))
    #endif

    case "getPendingOpenedFiles":
      // 冷启动阶段或 Dart attach 之前由 scene 回调攒下的外部打开路径，
      // Dart 就绪后主动拉取，并在同一把锁内将通道标记为已就绪，消除竞态丢消息。
      result(markOpenedFilesChannelReadyAndDrain())

    case "beginScopedAccess":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      // Report the real scope state. Returning `true` unconditionally made the
      // Dart side believe a root path was authorized while every directory
      // listing was actually rejected with EPERM.
      result(fileAccess.beginScopedAccess(
        for: path,
        holder: Self.readAccessHolder(call.arguments)
      ))

    case "endScopedAccess":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      fileAccess.releaseAccess(
        for: path,
        holder: Self.readAccessHolder(call.arguments)
      )
      result(nil)

    case "getDirectoryDisplayName":
      guard let path = Self.readString(call.arguments, key: "path") else {
        result(FlutterError(code: "INVALID_ARGUMENT", message: "Path is null", details: nil))
        return
      }
      result(Self.resolveDisplayName(forPath: path))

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
      let maxSize = (call.arguments as? [String: Any])?["maxSize"] as? Int ?? 500
      DispatchQueue.global(qos: .userInitiated).async {
        let data = IosMediaLibraryService.shared.extractArtwork(
          persistentId: id,
          maxSize: max(64, maxSize)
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
    // 仅回收本插件实例发起的临时写入锁；切勿调用 `fileAccess.releaseAllAccess()`：
    // 多窗口（macOS 副窗口关闭）或热重启销毁旧实例时，应用级的曲库 root / 分享 / 播放
    // 作用域仍归主窗口及共享 `sharedFileAccess` 持有。
    preparedAccessPathsLock.lock()
    for path in preparedAccessPaths.keys {
      fileAccess.releaseAccess(for: path)
    }
    preparedAccessPaths.removeAll()
    preparedAccessPathsLock.unlock()

    Self.pendingOpenedPathsLock.lock()
    isOpenedFilesChannelReady = false
    Self.pendingOpenedPathsLock.unlock()

    channel = nil
    appleFileAccessChannel = nil
    appleOpenedFilesChannel = nil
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

  /// 读取 `beginScopedAccess` / `endScopedAccess` 的持有者标识。
  ///
  /// 缺省走 coordinator 的 default holder，保证旧调用方（示例页、写入锁）
  /// 各自成对时仍然闭合。
  private static func readAccessHolder(_ arguments: Any?) -> String {
    let holder = readString(arguments, key: "holder")?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let holder, !holder.isEmpty else {
      return SecurityScopedFileAccessCoordinator.defaultAccessHolder
    }
    return holder
  }

  private static func readStringArray(_ arguments: Any?, key: String) -> [String]? {
    guard let args = arguments as? [String: Any] else { return nil }
    guard let values = args[key] as? [Any] else { return nil }
    let strings = values.compactMap { $0 as? String }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    return strings.isEmpty ? nil : strings
  }

  /// Returns whether the directory at [path] can actually be opened for
  /// listing. Uses `opendir` so probing a huge folder stays O(1).
  static func isDirectoryReadable(path: String) -> Bool {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
          isDirectory.boolValue else {
      return false
    }
    guard let handle = opendir(path) else {
      return false
    }
    closedir(handle)
    return true
  }

  public static func resolveDisplayName(forPath path: String) -> String? {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let url: URL
    if trimmed.hasPrefix("file://"), let parsed = URL(string: trimmed) {
      url = parsed
    } else {
      url = URL(fileURLWithPath: trimmed)
    }
    return resolveDisplayName(for: url)
  }

  public static func resolveDisplayName(for url: URL) -> String? {
    let standardized = url.standardizedFileURL.resolvingSymlinksInPath()

    // 1. Try URL localizedNameKey
    if let resourceValues = try? standardized.resourceValues(forKeys: [.localizedNameKey]),
       let localizedName = resourceValues.localizedName,
       !localizedName.isEmpty,
       localizedName != "Documents" && localizedName != "Document" {
      return localizedName
    }

    // 2. Try FileManager displayName
    let fmDisplayName = FileManager.default.displayName(atPath: standardized.path)
    if !fmDisplayName.isEmpty && fmDisplayName != "Documents" && fmDisplayName != "Document" && fmDisplayName != standardized.lastPathComponent {
      return fmDisplayName
    }

    // 3. Check if this is an iOS App Documents directory
    let path = standardized.path
    if path.hasSuffix("/Documents") || path.hasSuffix("/Document") || standardized.lastPathComponent == "Documents" {
      #if os(iOS)
      // Check if it's the current app's own Documents directory
      if let appDocPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.resolvingSymlinksInPath().path {
        if path == appDocPath || url.standardizedFileURL.path == appDocPath {
          let appName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String
            ?? Bundle.main.infoDictionary?["CFBundleName"] as? String
            ?? "Vynody"
          return appName
        }
      }
      return "Documents"
      #endif
    }

    return nil
  }

  #if os(iOS)
  private func presentDocumentPicker(
    _ picker: UIDocumentPickerViewController,
    mode: ActivePickerMode,
    result: @escaping FlutterResult
  ) {
    if self.pendingPickerResult != nil {
      result(FlutterError(
        code: "PICKER_ALREADY_ACTIVE",
        message: "A document picker is already active",
        details: nil
      ))
      return
    }
    self.pendingPickerResult = result
    self.activePickerMode = mode
    picker.delegate = self

    var topVC: UIViewController?
    if let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
       let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first {
      topVC = window.rootViewController
    } else if let window = UIApplication.shared.windows.first(where: { $0.isKeyWindow }) ?? UIApplication.shared.windows.first {
      topVC = window.rootViewController
    }
    while let presented = topVC?.presentedViewController {
      topVC = presented
    }
    if let topVC = topVC {
      topVC.present(picker, animated: true)
    } else {
      self.pendingPickerResult = nil
      self.activePickerMode = nil
      result(FlutterError(code: "NO_VIEW_CONTROLLER", message: "Failed to find key window root view controller", details: nil))
    }
  }
  #endif

  // MARK: - 外部打开（供 scene 委托使用）

  func markOpenedFilesChannelReadyAndDrain() -> [String] {
    Self.pendingOpenedPathsLock.lock()
    defer { Self.pendingOpenedPathsLock.unlock() }
    isOpenedFilesChannelReady = true
    let paths = Self.pendingOpenedPaths
    Self.pendingOpenedPaths.removeAll()
    return paths
  }

  /// 把已拿到授权的外部路径推给 Dart；通道尚未就绪（包括插件已注册但 Dart 尚未
  /// 调用 `AppleOpenedFiles.attach()` 的窗口期）一律先攒在队列里等 Dart 拉取。
  func notifyOpenedPaths(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    var targetChannel: FlutterMethodChannel?
    Self.pendingOpenedPathsLock.lock()
    if isOpenedFilesChannelReady, let activeChannel = appleOpenedFilesChannel {
      targetChannel = activeChannel
    } else {
      Self.pendingOpenedPaths.append(contentsOf: paths)
    }
    Self.pendingOpenedPathsLock.unlock()

    if let targetChannel {
      DispatchQueue.main.async {
        targetChannel.invokeMethod("onOpenFiles", arguments: paths)
      }
    }
  }

  /// 登记外部传入文件 URL 的持久化书签并投递给 Dart（供冷/热启动 scene 委托与测试共用）。
  @discardableResult
  func handleOpenedFileURLs(_ urls: [URL]) -> [String] {
    var paths: [String] = []
    for url in urls {
      guard url.isFileURL else { continue }
      let started = url.startAccessingSecurityScopedResource()
      defer {
        if started {
          url.stopAccessingSecurityScopedResource()
        }
      }
      _ = fileAccess.registerPersistentAccess(for: url)
      paths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
    }
    notifyOpenedPaths(paths)
    return paths
  }

  #if DEBUG
  func debugAttachOpenedFilesChannelForTest(_ channel: FlutterMethodChannel) {
    self.appleOpenedFilesChannel = channel
  }

  static func debugResetPendingOpenedPathsForTest() {
    pendingOpenedPathsLock.lock()
    pendingOpenedPaths.removeAll()
    pendingOpenedPathsLock.unlock()
  }
  #endif
}

#if os(iOS)
@available(iOS 13.0, *)
extension AudioCorePlugin: FlutterSceneLifeCycleDelegate {
  /// 冷启动时通过「文件 app → 用 Vynody 打开」进入的入口。
  public func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    guard let urlContexts = connectionOptions?.urlContexts, !urlContexts.isEmpty else {
      return false
    }
    return handleOpenURLContexts(urlContexts)
  }

  /// 热启动时文档「打开方式 → Vynody」的入口。
  ///
  /// 必须在回调内用**原始 URL** 落 bookmark：security scope 只挂在
  /// 这个 URL 对象上，一旦标准化或降级成路径字符串就再也拿不回来。回调返回后
  /// 这个 URL 即失效，所以授权动作不能推迟到 Dart 侧再做。
  /// 临时启动的 scope 随回调结束即释放（不留 `"default"` 占位），后续由播放或
  /// 扫描链路按各自 holder 正式持有。
  public func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    return handleOpenURLContexts(URLContexts)
  }

  private func handleOpenURLContexts(_ URLContexts: Set<UIOpenURLContext>) -> Bool {
    let urls = URLContexts.map { $0.url }
    return !handleOpenedFileURLs(urls).isEmpty
  }
}
#endif

#if os(iOS)
extension AudioCorePlugin: UIDocumentPickerDelegate {
  public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let mode = activePickerMode ?? .directory
    let callback = pendingPickerResult
    pendingPickerResult = nil
    activePickerMode = nil

    switch mode {
    case .directory:
      guard let url = urls.first else {
        callback?(nil)
        return
      }

      // The security scope lives only in this exact URL object. Standardizing it
      // (`standardizedFileURL` / `resolvingSymlinksInPath()`) before calling
      // `startAccessingSecurityScopedResource()` silently kills the grant, and
      // every later directory listing fails with EPERM. Verify readability and
      // persist the bookmark from the original URL while scope is active, then
      // release the temporary picker scope so no `"default"` holder leaks.
      let started = url.startAccessingSecurityScopedResource()
      defer {
        if started {
          url.stopAccessingSecurityScopedResource()
        }
      }

      let path = url.standardizedFileURL.resolvingSymlinksInPath().path

      // Verify instead of assuming: a picked directory we cannot list would show
      // up in the library as "0 songs" with no explanation.
      guard Self.isDirectoryReadable(path: path) else {
        debugPrint("[AudioCorePlugin] picked directory is not readable: \(path)")
        callback?(FlutterError(
          code: "DIRECTORY_ACCESS_DENIED",
          message: path,
          details: nil
        ))
        return
      }

      _ = fileAccess.registerPersistentAccess(for: url)
      callback?(path)

    case .files:
      var pickedPaths: [String] = []
      for url in urls {
        guard url.isFileURL else { continue }
        let started = url.startAccessingSecurityScopedResource()
        defer {
          if started {
            url.stopAccessingSecurityScopedResource()
          }
        }
        _ = fileAccess.registerPersistentAccess(for: url)
        pickedPaths.append(url.standardizedFileURL.resolvingSymlinksInPath().path)
      }
      callback?(pickedPaths.isEmpty ? nil : pickedPaths)
    }
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let callback = pendingPickerResult
    pendingPickerResult = nil
    activePickerMode = nil
    callback?(nil)
  }
}
#endif
