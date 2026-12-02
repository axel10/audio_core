import Foundation

protocol BookmarkPersisting: AnyObject {
  func loadBookmarks() -> [String: Data]
  func saveBookmarks(_ bookmarks: [String: Data])
  func loadFileBookmarkOrder() -> [String]
  func saveFileBookmarkOrder(_ order: [String])
  func loadMigratedAliases() -> [String: String]
  func saveMigratedAliases(_ aliases: [String: String])
}

extension BookmarkPersisting {
  func loadFileBookmarkOrder() -> [String] { [] }
  func saveFileBookmarkOrder(_ order: [String]) {}
  func loadMigratedAliases() -> [String: String] { [:] }
  func saveMigratedAliases(_ aliases: [String: String]) {}
}

final class UserDefaultsBookmarkPersistence: BookmarkPersisting {
  private let storageKey: String
  private let fileOrderStorageKey: String
  private let migratedAliasesStorageKey: String
  private let defaults: UserDefaults

  init(
    storageKey: String = "audio_core.securityScopedBookmarks",
    fileOrderStorageKey: String = "audio_core.securityScopedFileBookmarkOrder",
    migratedAliasesStorageKey: String = "audio_core.securityScopedMigratedAliases",
    defaults: UserDefaults = .standard
  ) {
    self.storageKey = storageKey
    self.fileOrderStorageKey = fileOrderStorageKey
    self.migratedAliasesStorageKey = migratedAliasesStorageKey
    self.defaults = defaults
  }

  func loadBookmarks() -> [String: Data] {
    defaults.dictionary(forKey: storageKey) as? [String: Data] ?? [:]
  }

  func saveBookmarks(_ bookmarks: [String: Data]) {
    defaults.set(bookmarks, forKey: storageKey)
  }

  func loadFileBookmarkOrder() -> [String] {
    defaults.stringArray(forKey: fileOrderStorageKey) ?? []
  }

  func saveFileBookmarkOrder(_ order: [String]) {
    defaults.set(order, forKey: fileOrderStorageKey)
  }

  func loadMigratedAliases() -> [String: String] {
    defaults.dictionary(forKey: migratedAliasesStorageKey) as? [String: String] ?? [:]
  }

  func saveMigratedAliases(_ aliases: [String: String]) {
    defaults.set(aliases, forKey: migratedAliasesStorageKey)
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

struct BookmarkResolutionResult {
  let url: URL
  let parentScopeURL: URL?
  let matchedKey: String?
  let isStale: Bool
}

final class SecurityScopedBookmarkStore {
  private let persistence: BookmarkPersisting
  private let scopeProvider: SecurityScopeProviding
  private let maxFileBookmarks: Int
  private let maxMigratedAliases: Int = 200
  private var bookmarks: [String: Data]
  private var fileBookmarkOrder: [String]
  private var migratedAliases: [String: String]
  private let stateQueue = DispatchQueue(label: "audio_core.security_scoped_bookmark_store")

  init(
    persistence: BookmarkPersisting = UserDefaultsBookmarkPersistence(),
    scopeProvider: SecurityScopeProviding = SystemSecurityScopeProvider(),
    maxFileBookmarks: Int = 200
  ) {
    self.persistence = persistence
    self.scopeProvider = scopeProvider
    self.maxFileBookmarks = max(1, maxFileBookmarks)
    let loadedBookmarks = persistence.loadBookmarks()
    self.bookmarks = loadedBookmarks
    self.fileBookmarkOrder = persistence.loadFileBookmarkOrder().filter { loadedBookmarks[$0] != nil }
    self.migratedAliases = persistence.loadMigratedAliases().filter { _, target in
      loadedBookmarks[target] != nil
    }
  }

  /// Resolves the URL for a path.
  /// 1. Exact match for single-file bookmark (e.g. externally opened file).
  /// 2. If not matched, traverses upwards to find any ancestor folder with a stored bookmark.
  func resolveURL(for path: String) throws -> (url: URL, parentScopeURL: URL?) {
    let resolved = try resolveURLDetailed(for: path)
    return (resolved.url, resolved.parentScopeURL)
  }

  func resolveURLDetailed(for path: String) throws -> BookmarkResolutionResult {
    let candidateURL = Self.url(from: path)

    return try stateQueue.sync {
      // 1. Exact match
      if let (matchedKey, bookmarkData) = lookupBookmarkEntryLocked(for: candidateURL) {
        let (resolved, isStale) = try resolveBookmarkDataLocked(bookmarkData, originalKey: matchedKey)
        return BookmarkResolutionResult(
          url: resolved,
          parentScopeURL: nil,
          matchedKey: matchedKey,
          isStale: isStale
        )
      }

      // 2. Upward traversal for ancestor directories
      var trailingComponents: [String] = [candidateURL.lastPathComponent]
      var current = candidateURL.deletingLastPathComponent()
      while current.path != "/" && !current.path.isEmpty && current.pathComponents.count > 1 {
        if let (parentKey, parentBookmarkData) = lookupBookmarkEntryLocked(for: current) {
          if let (resolvedParent, isStale) = try? resolveBookmarkDataLocked(parentBookmarkData, originalKey: parentKey) {
            let targetURL: URL
            if Self.bookmarkKey(for: resolvedParent) != Self.bookmarkKey(for: current) {
              var rebased = resolvedParent
              for component in trailingComponents.reversed() {
                rebased.appendPathComponent(component)
              }
              targetURL = rebased
            } else {
              targetURL = candidateURL
            }
            return BookmarkResolutionResult(
              url: targetURL,
              parentScopeURL: resolvedParent,
              matchedKey: parentKey,
              isStale: isStale
            )
          }
        }
        trailingComponents.append(current.lastPathComponent)
        let next = current.deletingLastPathComponent()
        if next.path == current.path { break }
        current = next
      }

      return BookmarkResolutionResult(
        url: candidateURL,
        parentScopeURL: nil,
        matchedKey: nil,
        isStale: false
      )
    }
  }

  @discardableResult
  func remember(url: URL, replacingKey oldKey: String? = nil) -> Bool {
    guard url.isFileURL else { return false }

    return stateQueue.sync {
      rememberLocked(url: url, replacingKey: oldKey)
    }
  }

  func hasBookmark(for path: String) -> Bool {
    let url = Self.url(from: path)
    return stateQueue.sync {
      lookupBookmarkEntryLocked(for: url) != nil
    }
  }

  func hasParentBookmark(for path: String) -> Bool {
    let candidateURL = Self.url(from: path)
    return stateQueue.sync {
      var current = candidateURL.deletingLastPathComponent()
      while current.path != "/" && !current.path.isEmpty && current.pathComponents.count > 1 {
        if lookupBookmarkEntryLocked(for: current) != nil {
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
      var keysToRemove: Set<String> = [key, directKey, stdKey]
      for candidate in [key, directKey, stdKey] {
        if let alt = Self.alternatePrivateVarPath(candidate) {
          keysToRemove.insert(alt)
        }
      }
      var changed = false
      for k in keysToRemove {
        if bookmarks.removeValue(forKey: k) != nil {
          changed = true
        }
      }
      let prevOrderCount = fileBookmarkOrder.count
      fileBookmarkOrder.removeAll { keysToRemove.contains($0) }

      let prevAliasCount = migratedAliases.count
      migratedAliases = migratedAliases.filter { aliasKey, targetKey in
        !keysToRemove.contains(aliasKey) && !keysToRemove.contains(targetKey)
      }

      if changed {
        persistence.saveBookmarks(bookmarks)
      }
      if fileBookmarkOrder.count != prevOrderCount {
        persistence.saveFileBookmarkOrder(fileBookmarkOrder)
      }
      if migratedAliases.count != prevAliasCount {
        persistence.saveMigratedAliases(migratedAliases)
      }
    }
  }

  private func candidateKeys(for url: URL) -> [String] {
    let key = Self.bookmarkKey(for: url)
    let stdPath = url.standardizedFileURL.path
    var result: [String] = []
    var seen = Set<String>()
    for raw in [key, url.path, stdPath] {
      if seen.insert(raw).inserted {
        result.append(raw)
      }
      if let alt = Self.alternatePrivateVarPath(raw), seen.insert(alt).inserted {
        result.append(alt)
      }
    }
    return result
  }

  private func lookupBookmarkEntryLocked(for url: URL) -> (key: String, data: Data)? {
    let candidates = candidateKeys(for: url)
    for candidate in candidates {
      if let data = bookmarks[candidate] {
        return (candidate, data)
      }
    }
    for candidate in candidates {
      if let targetKey = migratedAliases[candidate], let data = bookmarks[targetKey] {
        return (targetKey, data)
      }
    }
    return nil
  }

  private func resolveBookmarkDataLocked(
    _ bookmarkData: Data,
    originalKey: String
  ) throws -> (url: URL, isStale: Bool) {
    let (resolvedURL, isStale) = try scopeProvider.resolveBookmarkData(bookmarkData)

    if isStale {
      let started = scopeProvider.startAccessing(resolvedURL)
      defer {
        if started {
          scopeProvider.stopAccessing(resolvedURL)
        }
      }
      _ = rememberLocked(url: resolvedURL, replacingKey: originalKey)
    }

    return (resolvedURL, isStale)
  }

  /// Persists a bookmark for `url`.
  ///
  /// IMPORTANT: `url` must be the original URL returned by the system picker.
  /// Rebuilding it via `standardizedFileURL` / `resolvingSymlinksInPath()`
  /// drops the security-scope token, so the resulting bookmark can never be
  /// started again after the picker session ends.
  private func rememberLocked(url: URL, replacingKey oldKey: String? = nil) -> Bool {
    guard url.isFileURL else { return false }

    do {
      let bookmarkData = try scopeProvider.createBookmarkData(for: url)
      let key = Self.bookmarkKey(for: url)
      bookmarks[key] = bookmarkData

      // Clean up legacy redundant keys and migrated old key if present
      let stdPath = url.standardizedFileURL.path
      if stdPath != key { bookmarks.removeValue(forKey: stdPath) }
      if url.path != key { bookmarks.removeValue(forKey: url.path) }
      if let oldKey, oldKey != key {
        bookmarks.removeValue(forKey: oldKey)
        fileBookmarkOrder.removeAll { $0 == oldKey }

        let altOldKey = Self.alternatePrivateVarPath(oldKey)
        for (aliasKey, target) in migratedAliases {
          if target == oldKey || (altOldKey != nil && target == altOldKey) {
            migratedAliases[aliasKey] = key
          }
        }
        migratedAliases[oldKey] = key
        if let altOldKey, altOldKey != key {
          migratedAliases[altOldKey] = key
        }
        migratedAliases.removeValue(forKey: key)
        if let altKey = Self.alternatePrivateVarPath(key) {
          migratedAliases.removeValue(forKey: altKey)
        }
        while migratedAliases.count > maxMigratedAliases,
              let evictedAlias = migratedAliases.keys.sorted().first {
          migratedAliases.removeValue(forKey: evictedAlias)
        }
        persistence.saveMigratedAliases(migratedAliases)
      }

      // Apply LRU eviction only to single-file bookmarks so directory library roots are never evicted.
      if !Self.isDirectoryURL(url) {
        fileBookmarkOrder.removeAll { $0 == key }
        fileBookmarkOrder.append(key)
        while fileBookmarkOrder.count > maxFileBookmarks {
          let evictedKey = fileBookmarkOrder.removeFirst()
          if evictedKey != key {
            bookmarks.removeValue(forKey: evictedKey)
          }
        }
        persistence.saveFileBookmarkOrder(fileBookmarkOrder)
      } else {
        // Ensure a directory bookmark is not tracked in file LRU order.
        let prevCount = fileBookmarkOrder.count
        fileBookmarkOrder.removeAll { $0 == key }
        if fileBookmarkOrder.count != prevCount {
          persistence.saveFileBookmarkOrder(fileBookmarkOrder)
        }
      }

      persistence.saveBookmarks(bookmarks)
      return true
    } catch {
      return false
    }
  }

  private static func isDirectoryURL(_ url: URL) -> Bool {
    if url.hasDirectoryPath { return true }
    if let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
       let isDir = values.isDirectory {
      return isDir
    }
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
      return isDir.boolValue
    }
    return false
  }

  private static func url(from path: String) -> URL {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
      return url
    }
    return URL(fileURLWithPath: trimmed)
  }

  static func bookmarkKey(for url: URL) -> String {
    url.standardizedFileURL.resolvingSymlinksInPath().path
  }

  static func alternatePrivateVarPath(_ path: String) -> String? {
    if path.hasPrefix("/private/var/") {
      return String(path.dropFirst("/private".count))
    }
    if path.hasPrefix("/var/") {
      return "/private" + path
    }
    return nil
  }
}

final class SecurityScopedFileAccessCoordinator {
  /// Optional App Group identifiers explicitly configured by the host app.
  static var appGroupIdentifiers: [String] = []

  /// Transient holders use reference counts because multiple concurrent short-lived
  /// reads/writes may touch the exact same path simultaneously.
  /// Long-lived holders (`scanner`, `playback`, `sharing`, `converter`, etc.) use
  /// idempotent path sets so Hot Restart or duplicate `begin` calls never leak counts.
  private static let transientHolders: Set<String> = [
    "reader",
    "writer",
    SecurityScopedFileAccessCoordinator.defaultAccessHolder,
  ]

  private enum HolderLeaseState {
    case transientCount(Int)
    case persistentPaths(Set<String>)

    var isEmpty: Bool {
      switch self {
      case .transientCount(let count):
        return count <= 0
      case .persistentPaths(let paths):
        return paths.isEmpty
      }
    }
  }

  private let bookmarkStore: SecurityScopedBookmarkStore
  private let scopeProvider: SecurityScopeProviding
  private let sandboxChecker: (String) -> Bool
  private let sandboxPathResolver: (String) -> String?
  private let fileExistsChecker: (String) -> Bool

  /// scopeKey → (holder → lease state).
  private var activeAccessHolders: [String: [String: HolderLeaseState]] = [:]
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
    fileExistsChecker: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
    maxFileBookmarks: Int = 200
  ) {
    self.scopeProvider = scopeProvider
    self.bookmarkStore = SecurityScopedBookmarkStore(
      persistence: persistence,
      scopeProvider: scopeProvider,
      maxFileBookmarks: maxFileBookmarks
    )
    self.sandboxChecker = sandboxChecker
    self.sandboxPathResolver = sandboxPathResolver
    self.fileExistsChecker = fileExistsChecker
  }

  static func isPath(_ path: String, withinDirectory directory: String) -> Bool {
    guard !path.isEmpty, !directory.isEmpty else { return false }
    if directory == "/" { return path.hasPrefix("/") }
    let normalizedDir = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
    return path == normalizedDir || path.hasPrefix(normalizedDir + "/")
  }

  static func isCurrentSandboxPath(_ path: String) -> Bool {
    return resolveSandboxInternalPath(path) != nil
  }

  static func resolveSandboxInternalPath(_ path: String) -> String? {
    #if os(iOS)
    let rawPath = key(forPath: path)
    let homePath = key(forPath: NSHomeDirectory())
    if isPath(rawPath, withinDirectory: homePath) {
      return rawPath
    }
    for groupId in appGroupIdentifiers {
      if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
        let appGroupPath = key(for: appGroupURL)
        if isPath(rawPath, withinDirectory: appGroupPath) {
          return rawPath
        }
      }
    }
    #elseif os(macOS)
    let home = NSHomeDirectory()
    let isSandboxed = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
      || home.contains("/Library/Containers/")
    if isSandboxed {
      let rawPath = key(forPath: path)
      let homePath = key(forPath: home)
      if isPath(rawPath, withinDirectory: homePath) {
        return rawPath
      }
      for groupId in appGroupIdentifiers {
        if let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
          let appGroupPath = key(for: appGroupURL)
          if isPath(rawPath, withinDirectory: appGroupPath) {
            return rawPath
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
      requestPath: Self.key(forPath: path),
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

    // If a working parent bookmark already covers this path, report true
    // without writing a redundant/unscoped child bookmark that could shadow it.
    if bookmarkStore.hasParentBookmark(for: path) && probeBookmarkAccess(for: path) {
      return true
    }

    let url = URL(fileURLWithPath: path)
    #if os(macOS)
    // On macOS App Sandbox, Powerbox grants process-level access for paths
    // returned by NSOpenPanel / Finder open. Calling
    // `startAccessingSecurityScopedResource()` on a plain `URL(fileURLWithPath:)`
    // always returns `false`, whereas `bookmarkData(options: [.withSecurityScope])`
    // succeeds when the process currently has access and throws otherwise.
    guard bookmarkStore.remember(url: url) else {
      return false
    }
    if probeBookmarkAccess(for: path) {
      return true
    }
    bookmarkStore.forget(path: path)
    return false
    #else
    // iOS: the path may still be inside the picker's authorization window for
    // this process, so start it before saving.
    let started = scopeProvider.startAccessing(url)
    defer {
      if started {
        scopeProvider.stopAccessing(url)
      }
    }
    guard started else {
      return false
    }
    return bookmarkStore.remember(url: url)
    #endif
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
    return retainAccess(
      for: parentScopeURL ?? url,
      requestPath: Self.key(forPath: path),
      holder: holder
    )
  }

  /// Starts the scope for `url` and registers the session only when it really
  /// became active.
  @discardableResult
  private func retainAccess(for url: URL, requestPath: String, holder: String) -> Bool {
    let key = Self.key(for: url)
    var started = false
    stateQueue.sync {
      if startedSecurityScope[key] != true {
        guard scopeProvider.startAccessing(url) else { return }
        activeAccessURLs[key] = url
        startedSecurityScope[key] = true
      }
      var holders = activeAccessHolders[key] ?? [:]
      if Self.transientHolders.contains(holder) {
        if case .transientCount(let count)? = holders[holder] {
          holders[holder] = .transientCount(count + 1)
        } else {
          holders[holder] = .transientCount(1)
        }
      } else {
        if case .persistentPaths(var paths)? = holders[holder] {
          paths.insert(requestPath)
          holders[holder] = .persistentPaths(paths)
        } else {
          holders[holder] = .persistentPaths([requestPath])
        }
      }
      activeAccessHolders[key] = holders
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
    let requestKey = Self.key(forPath: path)
    let altKey = SecurityScopedBookmarkStore.alternatePrivateVarPath(requestKey)
    let resolution = try? bookmarkStore.resolveURLDetailed(for: path)
    let exactMatchedScopeKey: String? = {
      guard let resolution,
            resolution.parentScopeURL == nil,
            resolution.matchedKey != nil else {
        return nil
      }
      return Self.key(for: resolution.url)
    }()

    stateQueue.sync {
      releaseAllAccessLocked(forKey: requestKey)
      if let altKey {
        releaseAllAccessLocked(forKey: altKey)
      }
      if let exactMatchedScopeKey {
        releaseAllAccessLocked(forKey: exactMatchedScopeKey)
      }

      let activeKeys = Array(activeAccessHolders.keys)
      for activeKey in activeKeys {
        if Self.isPath(activeKey, withinDirectory: requestKey) ||
            (altKey != nil && Self.isPath(activeKey, withinDirectory: altKey!)) ||
            (exactMatchedScopeKey != nil && Self.isPath(activeKey, withinDirectory: exactMatchedScopeKey!)) {
          releaseAllAccessLocked(forKey: activeKey)
        }
      }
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
    guard let resolution = try? bookmarkStore.resolveURLDetailed(for: path) else {
      return nil
    }
    let scopeTarget = resolution.parentScopeURL ?? resolution.url
    let started = scopeProvider.startAccessing(scopeTarget)
    defer {
      if started {
        scopeProvider.stopAccessing(scopeTarget)
      }
    }
    guard started, fileExistsChecker(resolution.url.path) else {
      return nil
    }

    // Only rewrite persisted bookmark when stale or when container path migrated,
    // and clean up the obsolete key upon migration.
    let resolvedKey = SecurityScopedBookmarkStore.bookmarkKey(for: scopeTarget)
    let migrated = resolution.matchedKey != nil && resolution.matchedKey != resolvedKey
    if resolution.isStale || migrated {
      _ = bookmarkStore.remember(url: scopeTarget, replacingKey: resolution.matchedKey)
    }

    return resolution.url.path
  }

  func releaseAccess(
    for path: String,
    holder: String = SecurityScopedFileAccessCoordinator.defaultAccessHolder
  ) {
    if sandboxChecker(path) {
      return
    }
    let requestKey = Self.key(forPath: path)
    let scopeKey: String
    if let resolved = try? bookmarkStore.resolveURL(for: path) {
      scopeKey = Self.key(for: resolved.parentScopeURL ?? resolved.url)
    } else {
      scopeKey = requestKey
    }
    stateQueue.sync {
      releaseAccessLocked(forKey: scopeKey, requestPath: requestKey, holder: holder)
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

  private func releaseAccessLocked(forKey key: String, requestPath: String, holder: String) {
    guard var holders = activeAccessHolders[key], let current = holders[holder] else { return }

    let updated: HolderLeaseState
    switch current {
    case .transientCount(let count):
      guard count > 0 else { return }
      updated = .transientCount(count - 1)
    case .persistentPaths(var paths):
      paths.remove(requestPath)
      updated = .persistentPaths(paths)
    }

    if !updated.isEmpty {
      holders[holder] = updated
      activeAccessHolders[key] = holders
      return
    }

    holders.removeValue(forKey: holder)
    if holders.isEmpty {
      releaseAllAccessLocked(forKey: key)
    } else {
      activeAccessHolders[key] = holders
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

  #if DEBUG
  @discardableResult
  func debugForceRememberBookmark(for path: String) -> Bool {
    let url = URL(fileURLWithPath: path)
    return bookmarkStore.remember(url: url)
  }

  func debugVerifyMinimalBookmarkRoundtrip(for path: String) -> String? {
    let url = URL(fileURLWithPath: path)
    do {
      let data = try scopeProvider.createBookmarkData(for: url)
      let (resolvedURL, _) = try scopeProvider.resolveBookmarkData(data)
      return resolvedURL.path
    } catch {
      return nil
    }
  }
  #endif
}
