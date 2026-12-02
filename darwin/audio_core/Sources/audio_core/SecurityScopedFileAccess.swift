import Foundation

protocol BookmarkPersisting: AnyObject {
  func loadBookmarks() -> [String: Data]
  func saveBookmarks(_ bookmarks: [String: Data])
}

final class UserDefaultsBookmarkPersistence: BookmarkPersisting {
  private let storageKey: String
  private let defaults: UserDefaults

  init(
    storageKey: String = "audio_core.securityScopedBookmarks",
    defaults: UserDefaults = .standard
  ) {
    self.storageKey = storageKey
    self.defaults = defaults
  }

  func loadBookmarks() -> [String: Data] {
    defaults.dictionary(forKey: storageKey) as? [String: Data] ?? [:]
  }

  func saveBookmarks(_ bookmarks: [String: Data]) {
    defaults.set(bookmarks, forKey: storageKey)
  }
}

protocol SecurityScopeProviding: AnyObject {
  func startAccessing(_ url: URL) -> Bool
  func stopAccessing(_ url: URL)
  func createBookmarkData(for url: URL) throws -> Data
  func resolveBookmarkData(_ data: Data) throws -> (url: URL, isStale: Bool)
}

final class SystemSecurityScopeProvider: SecurityScopeProviding {
  func startAccessing(_ url: URL) -> Bool {
    url.startAccessingSecurityScopedResource()
  }

  func stopAccessing(_ url: URL) {
    url.stopAccessingSecurityScopedResource()
  }

  /// Creates the persisted bookmark data for `url`.
  ///
  /// `.minimalBookmark` is the only creation option iOS keeps across launches;
  /// an empty option set yields a bookmark that resolves to a plain
  /// (non scoped) URL, and `startAccessingSecurityScopedResource()` then fails
  /// on every later launch.
  func createBookmarkData(for url: URL) throws -> Data {
    #if os(macOS)
    return try url.bookmarkData(
      options: [.withSecurityScope],
      includingResourceValuesForKeys: nil,
      relativeTo: nil
    )
    #else
    do {
      return try url.bookmarkData(
        options: .minimalBookmark,
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
    } catch {
      return try url.bookmarkData(
        options: [],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
    }
    #endif
  }

  func resolveBookmarkData(_ data: Data) throws -> (url: URL, isStale: Bool) {
    var isStale = false
    #if os(macOS)
    let resolvedURL = try URL(
      resolvingBookmarkData: data,
      options: [.withSecurityScope],
      relativeTo: nil,
      bookmarkDataIsStale: &isStale
    )
    #else
    let resolvedURL = try URL(
      resolvingBookmarkData: data,
      options: [.withoutUI],
      relativeTo: nil,
      bookmarkDataIsStale: &isStale
    )
    #endif
    return (resolvedURL, isStale)
  }
}

final class SecurityScopedBookmarkStore {
  private let persistence: BookmarkPersisting
  private let scopeProvider: SecurityScopeProviding
  private var bookmarks: [String: Data]
  private let stateQueue = DispatchQueue(label: "audio_core.security_scoped_bookmark_store")

  init(
    persistence: BookmarkPersisting = UserDefaultsBookmarkPersistence(),
    scopeProvider: SecurityScopeProviding = SystemSecurityScopeProvider()
  ) {
    self.persistence = persistence
    self.scopeProvider = scopeProvider
    self.bookmarks = persistence.loadBookmarks()
  }

  /// Resolves the URL for a path.
  /// 1. Exact match for single-file bookmark (e.g. externally opened file).
  /// 2. If not matched, traverses upwards to find any ancestor folder with a stored bookmark.
  /// Returns a tuple of (targetURL, resolvedParentScopeURL?).
  func resolveURL(for path: String) throws -> (url: URL, parentScopeURL: URL?) {
    let candidateURL = Self.url(from: path)

    return try stateQueue.sync {
      // 1. Exact match
      if let bookmarkData = lookupBookmarkLocked(for: candidateURL) {
        let resolved = try resolveBookmarkDataLocked(bookmarkData)
        return (resolved, nil)
      }

      // 2. Upward traversal for ancestor directories
      var current = candidateURL.deletingLastPathComponent()
      while current.path != "/" && !current.path.isEmpty && current.pathComponents.count > 1 {
        if let parentBookmarkData = lookupBookmarkLocked(for: current) {
          if let resolvedParent = try? resolveBookmarkDataLocked(parentBookmarkData) {
            return (candidateURL, resolvedParent)
          }
        }
        let next = current.deletingLastPathComponent()
        if next.path == current.path { break }
        current = next
      }

      return (candidateURL, nil)
    }
  }

  @discardableResult
  func remember(url: URL) -> Bool {
    guard url.isFileURL else { return false }

    return stateQueue.sync {
      rememberLocked(url: url)
    }
  }

  func hasBookmark(for path: String) -> Bool {
    let url = Self.url(from: path)
    return stateQueue.sync {
      lookupBookmarkLocked(for: url) != nil
    }
  }

  func hasParentBookmark(for path: String) -> Bool {
    let candidateURL = Self.url(from: path)
    return stateQueue.sync {
      var current = candidateURL.deletingLastPathComponent()
      while current.path != "/" && !current.path.isEmpty && current.pathComponents.count > 1 {
        if lookupBookmarkLocked(for: current) != nil {
          return true
        }
        let next = current.deletingLastPathComponent()
        if next.path == current.path { break }
        current = next
      }
      return false
    }
  }

  func storedPaths() -> [String] {
    stateQueue.sync {
      bookmarks.keys.sorted()
    }
  }

  func forget(path: String) {
    let url = Self.url(from: path)
    let key = Self.bookmarkKey(for: url)
    let directKey = url.path
    let stdKey = url.standardizedFileURL.path
    stateQueue.sync {
      bookmarks.removeValue(forKey: key)
      bookmarks.removeValue(forKey: directKey)
      bookmarks.removeValue(forKey: stdKey)
      persistence.saveBookmarks(bookmarks)
    }
  }

  private func lookupBookmarkLocked(for url: URL) -> Data? {
    let key = Self.bookmarkKey(for: url)
    if let data = bookmarks[key] { return data }
    if let data = bookmarks[url.path] { return data }
    return bookmarks[url.standardizedFileURL.path]
  }

  private func resolveBookmarkDataLocked(_ bookmarkData: Data) throws -> URL {
    let (resolvedURL, isStale) = try scopeProvider.resolveBookmarkData(bookmarkData)

    if isStale {
      let started = scopeProvider.startAccessing(resolvedURL)
      defer {
        if started {
          scopeProvider.stopAccessing(resolvedURL)
        }
      }
      _ = rememberLocked(url: resolvedURL)
    }

    return resolvedURL
  }

  /// Persists a bookmark for `url`.
  ///
  /// IMPORTANT: `url` must be the original URL returned by the system picker.
  /// Rebuilding it via `standardizedFileURL` / `resolvingSymlinksInPath()`
  /// drops the security-scope token, so the resulting bookmark can never be
  /// started again after the picker session ends.
  private func rememberLocked(url: URL) -> Bool {
    guard url.isFileURL else { return false }

    do {
      let bookmarkData = try scopeProvider.createBookmarkData(for: url)
      let key = Self.bookmarkKey(for: url)
      bookmarks[key] = bookmarkData
      // Clean up legacy redundant keys if present
      let stdPath = url.standardizedFileURL.path
      if stdPath != key { bookmarks.removeValue(forKey: stdPath) }
      if url.path != key { bookmarks.removeValue(forKey: url.path) }
      persistence.saveBookmarks(bookmarks)
      return true
    } catch {
      return false
    }
  }

  private static func url(from path: String) -> URL {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
      return url
    }
    return URL(fileURLWithPath: trimmed)
  }

  private static func bookmarkKey(for url: URL) -> String {
    url.standardizedFileURL.resolvingSymlinksInPath().path
  }
}

final class SecurityScopedFileAccessCoordinator {
  private let bookmarkStore: SecurityScopedBookmarkStore
  private let scopeProvider: SecurityScopeProviding
  private let sandboxChecker: (String) -> Bool
  private let sandboxPathResolver: (String) -> String?
  private let fileExistsChecker: (String) -> Bool

  /// key → (holder → 引用计数)。
  private var activeAccessHolders: [String: [String: Int]] = [:]
  private var activeAccessURLs: [String: URL] = [:]
  private var startedSecurityScope: [String: Bool] = [:]
  private let stateQueue = DispatchQueue(label: "audio_core.security_scoped_file_access")

  /// 未声明 holder 的调用方（文件写入的临时授权、示例页等）。
  static let defaultAccessHolder = "default"

  init(
    persistence: BookmarkPersisting = UserDefaultsBookmarkPersistence(),
    scopeProvider: SecurityScopeProviding = SystemSecurityScopeProvider(),
    sandboxChecker: @escaping (String) -> Bool = SecurityScopedFileAccessCoordinator.isCurrentSandboxPath,
    sandboxPathResolver: @escaping (String) -> String? = SecurityScopedFileAccessCoordinator.resolveSandboxInternalPath,
    fileExistsChecker: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
  ) {
    self.scopeProvider = scopeProvider
    self.bookmarkStore = SecurityScopedBookmarkStore(
      persistence: persistence,
      scopeProvider: scopeProvider
    )
    self.sandboxChecker = sandboxChecker
    self.sandboxPathResolver = sandboxPathResolver
    self.fileExistsChecker = fileExistsChecker
  }

  static func isCurrentSandboxPath(_ path: String) -> Bool {
    #if os(iOS)
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawPath = trimmed.hasPrefix("file://")
      ? (URL(string: trimmed)?.standardizedFileURL.resolvingSymlinksInPath().path ?? trimmed)
      : URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path

    let home = NSHomeDirectory()
    let homePath = URL(fileURLWithPath: home).standardizedFileURL.resolvingSymlinksInPath().path
    if rawPath.hasPrefix(homePath) {
      return true
    }
    if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.vynody.player") {
      let appGroupPath = appGroupURL.standardizedFileURL.resolvingSymlinksInPath().path
      if rawPath.hasPrefix(appGroupPath) {
        return true
      }
    }
    #endif
    return false
  }

  static func resolveSandboxInternalPath(_ path: String) -> String? {
    #if os(iOS)
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    let rawPath = trimmed.hasPrefix("file://")
      ? (URL(string: trimmed)?.standardizedFileURL.resolvingSymlinksInPath().path ?? trimmed)
      : URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path

    let home = NSHomeDirectory()
    let homePath = URL(fileURLWithPath: home).standardizedFileURL.resolvingSymlinksInPath().path
    if rawPath.hasPrefix(homePath) {
      return rawPath
    }
    if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.vynody.player") {
      let appGroupPath = appGroupURL.standardizedFileURL.resolvingSymlinksInPath().path
      if rawPath.hasPrefix(appGroupPath) {
        return rawPath
      }
    }

    // Match any legacy / stale sandbox container UUID for Documents / Library / tmp that exists in current home sandbox
    // ONLY if the rawPath does not exist on disk and candidate exists in current home sandbox.
    if !FileManager.default.fileExists(atPath: rawPath) {
      if let range = rawPath.range(of: #"/Containers/Data/Application/[^/]+/(Documents|Library|tmp)($|/.*)"#, options: .regularExpression) {
        let match = String(rawPath[range])
        if let subRange = match.range(of: #"/(Documents|Library|tmp)($|/.*)"#, options: .regularExpression) {
          let subPath = String(match[subRange])
          let candidate = homePath + subPath
          if FileManager.default.fileExists(atPath: candidate) {
            return candidate
          }
        }
      }
    }
    #endif
    return nil
  }

  func resolveURL(for path: String) throws -> URL {
    if let resolved = sandboxPathResolver(path) {
      return URL(fileURLWithPath: resolved)
    }
    let (url, _) = try bookmarkStore.resolveURL(for: path)
    return url
  }

  /// Acquires transient default-holder access for [path] (e.g. file-write sync).
  ///
  /// Does NOT persist a bookmark for [path] itself, because when [path] is a
  /// child file under an authorized parent folder, `url` is a plain path URL
  /// without a security scope; saving it would shadow the parent's working
  /// bookmark on subsequent launches.
  func acquireAccess(for path: String) throws -> URL {
    if let resolved = sandboxPathResolver(path) {
      return URL(fileURLWithPath: resolved)
    }

    let (url, parentScopeURL) = try bookmarkStore.resolveURL(for: path)
    _ = retainAccess(
      for: parentScopeURL ?? url,
      holder: Self.defaultAccessHolder
    )
    return url
  }

  /// Registers persistent access for [path].
  ///
  /// Returns `true` only when the path is actually usable right now. A stored
  /// bookmark that can no longer be started (created without a security scope,
  /// or a File Provider location whose grant was revoked) must not be reported
  /// as success — otherwise the library silently scans zero files.
  @discardableResult
  func registerPersistentAccess(for path: String) -> Bool {
    if sandboxChecker(path) {
      return true
    }

    if bookmarkStore.hasBookmark(for: path) && probeBookmarkAccess(for: path) {
      return true
    }

    // No usable bookmark yet: the path may still be inside the picker's
    // authorization window for this process, so start it before saving.
    let url = URL(fileURLWithPath: path)
    let started = scopeProvider.startAccessing(url)
    defer {
      if started {
        scopeProvider.stopAccessing(url)
      }
    }
    guard started else {
      // If a parent bookmark already covers this path and works, report true
      // without writing a redundant/unscoped child bookmark.
      if bookmarkStore.hasParentBookmark(for: path) {
        return probeBookmarkAccess(for: path)
      }
      return false
    }
    return bookmarkStore.remember(url: url)
  }

  @discardableResult
  func registerPersistentAccess(for url: URL) -> Bool {
    guard url.isFileURL else { return false }
    if sandboxChecker(url.path) {
      return true
    }
    // Keep the original URL: any standardization drops the security scope.
    return bookmarkStore.remember(url: url)
  }

  /// Starts a security-scoped access session for [path] on behalf of [holder].
  ///
  /// Unlike [acquireAccess], the return value is authoritative: it reports
  /// whether the scope is really active, so callers can roll back a root path
  /// that would otherwise scan to zero files.
  @discardableResult
  func beginScopedAccess(
    for path: String,
    holder: String = SecurityScopedFileAccessCoordinator.defaultAccessHolder
  ) -> Bool {
    if sandboxPathResolver(path) != nil {
      return true
    }

    guard let (url, parentScopeURL) = try? bookmarkStore.resolveURL(for: path) else {
      return false
    }
    return retainAccess(for: parentScopeURL ?? url, holder: holder)
  }

  /// Starts the scope for `url` and registers the session only when it really
  /// became active.
  @discardableResult
  private func retainAccess(for url: URL, holder: String) -> Bool {
    let key = Self.key(for: url)
    var started = false
    stateQueue.sync {
      if startedSecurityScope[key] != true {
        guard scopeProvider.startAccessing(url) else { return }
        activeAccessURLs[key] = url
        startedSecurityScope[key] = true
      }
      var counts = activeAccessHolders[key] ?? [:]
      counts[holder, default: 0] += 1
      activeAccessHolders[key] = counts
      started = true
    }
    return started
  }

  /// Starts and immediately stops the stored bookmark to verify it still works.
  private func probeBookmarkAccess(for path: String) -> Bool {
    guard let (url, parentScopeURL) = try? bookmarkStore.resolveURL(for: path) else {
      return false
    }
    let target = parentScopeURL ?? url
    let started = scopeProvider.startAccessing(target)
    if started {
      scopeProvider.stopAccessing(target)
    }
    return started
  }

  func forgetPersistentAccess(for path: String) {
    let key = Self.key(forPath: path)
    stateQueue.sync {
      releaseAllAccessLocked(forKey: key)
    }
    bookmarkStore.forget(path: path)
  }

  func hasPersistentAccess(for path: String) -> Bool {
    if sandboxChecker(path) {
      return true
    }
    return bookmarkStore.hasBookmark(for: path) || bookmarkStore.hasParentBookmark(for: path)
  }

  func listPersistentAccessPaths() -> [String] {
    bookmarkStore.storedPaths()
  }

  /// Resolves a stored security-scoped bookmark for [path] and returns its
  /// current filesystem path when accessible.
  func resolveBookmarkPath(for path: String) -> String? {
    if sandboxPathResolver(path) != nil {
      return nil
    }
    guard bookmarkStore.hasBookmark(for: path) || bookmarkStore.hasParentBookmark(for: path) else {
      return nil
    }
    guard let (url, parentScopeURL) = try? bookmarkStore.resolveURL(for: path) else {
      return nil
    }
    let scopeTarget = parentScopeURL ?? url
    let started = scopeProvider.startAccessing(scopeTarget)
    defer {
      if started {
        scopeProvider.stopAccessing(scopeTarget)
      }
    }
    guard started, fileExistsChecker(url.path) else {
      return nil
    }
    if parentScopeURL == nil {
      _ = bookmarkStore.remember(url: url)
    } else if let parentScopeURL {
      _ = bookmarkStore.remember(url: parentScopeURL)
    }
    return url.path
  }

  func releaseAccess(
    for path: String,
    holder: String = SecurityScopedFileAccessCoordinator.defaultAccessHolder
  ) {
    if sandboxChecker(path) {
      return
    }
    let key: String
    if let resolved = try? bookmarkStore.resolveURL(for: path) {
      key = Self.key(for: resolved.parentScopeURL ?? resolved.url)
    } else {
      key = Self.key(forPath: path)
    }
    stateQueue.sync {
      releaseAccessLocked(forKey: key, holder: holder)
    }
  }

  func releaseAccess(
    for url: URL,
    holder: String = SecurityScopedFileAccessCoordinator.defaultAccessHolder
  ) {
    releaseAccess(for: url.path, holder: holder)
  }

  func releaseAllAccess() {
    stateQueue.sync {
      let keys = Array(activeAccessHolders.keys)
      for key in keys {
        releaseAllAccessLocked(forKey: key)
      }
    }
  }

  func withTemporaryAccess<T>(for path: String, _ body: (URL) throws -> T) throws -> T {
    let url = try acquireAccess(for: path)
    defer { releaseAccess(for: path) }
    return try body(url)
  }

  private func releaseAccessLocked(forKey key: String, holder: String) {
    guard var counts = activeAccessHolders[key] else { return }
    guard let current = counts[holder], current > 0 else { return }

    let next = current - 1
    if next > 0 {
      counts[holder] = next
      activeAccessHolders[key] = counts
      return
    }

    counts.removeValue(forKey: holder)
    if counts.isEmpty {
      releaseAllAccessLocked(forKey: key)
    } else {
      activeAccessHolders[key] = counts
    }
  }

  private func releaseAllAccessLocked(forKey key: String) {
    if startedSecurityScope[key] == true, let url = activeAccessURLs[key] {
      scopeProvider.stopAccessing(url)
    }

    activeAccessHolders[key] = nil
    activeAccessURLs[key] = nil
    startedSecurityScope[key] = nil
  }

  private static func key(for url: URL) -> String {
    url.standardizedFileURL.resolvingSymlinksInPath().path
  }

  private static func key(forPath path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
      return key(for: url)
    }
    return key(for: URL(fileURLWithPath: trimmed))
  }
}
