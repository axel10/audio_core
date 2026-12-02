import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'apple_file_access_holder.dart';

/// 苹果安全作用域的底层通道抽象。
///
/// 生产环境由 [MethodChannelAppleFileAccessGateway] 对接原生插件，
/// 单元测试可直接传入内存 Fake 实现，无需依赖宿主或全局通道 mock。
abstract interface class AppleFileAccessGateway {
  Future<bool> beginScopedAccess({
    required String path,
    required String holder,
  });

  Future<void> endScopedAccess({
    required String path,
    required String holder,
  });

  Future<bool> registerPersistentAccess(String path);

  Future<void> forgetPersistentAccess(String path);

  Future<bool> hasPersistentAccess(String path);

  Future<List<String>> listPersistentAccessPaths();

  Future<String?> resolveBookmarkPath(String path);

  Future<String?> pickAndAuthorizeDirectory();

  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  });
}

/// 基于 `audio_core.apple_file_access` MethodChannel 的默认网关实现。
class MethodChannelAppleFileAccessGateway implements AppleFileAccessGateway {
  const MethodChannelAppleFileAccessGateway();

  static const MethodChannel channel = MethodChannel(
    'audio_core.apple_file_access',
  );

  @override
  Future<bool> beginScopedAccess({
    required String path,
    required String holder,
  }) async {
    final result = await channel.invokeMethod<bool>(
      'beginScopedAccess',
      <String, Object?>{'path': path, 'holder': holder},
    );
    return result ?? false;
  }

  @override
  Future<void> endScopedAccess({
    required String path,
    required String holder,
  }) async {
    await channel.invokeMethod<void>(
      'endScopedAccess',
      <String, Object?>{'path': path, 'holder': holder},
    );
  }

  @override
  Future<bool> registerPersistentAccess(String path) async {
    final result = await channel.invokeMethod<bool>(
      'registerPersistentAccess',
      <String, Object?>{'path': path},
    );
    return result ?? false;
  }

  @override
  Future<void> forgetPersistentAccess(String path) async {
    await channel.invokeMethod<void>(
      'forgetPersistentAccess',
      <String, Object?>{'path': path},
    );
  }

  @override
  Future<bool> hasPersistentAccess(String path) async {
    final result = await channel.invokeMethod<bool>(
      'hasPersistentAccess',
      <String, Object?>{'path': path},
    );
    return result ?? false;
  }

  @override
  Future<List<String>> listPersistentAccessPaths() async {
    final result = await channel.invokeListMethod<String>(
      'listPersistentAccessPaths',
    );
    return result ?? const <String>[];
  }

  @override
  Future<String?> resolveBookmarkPath(String path) {
    return channel.invokeMethod<String>(
      'resolveBookmarkPath',
      <String, Object?>{'path': path},
    );
  }

  @override
  Future<String?> pickAndAuthorizeDirectory() {
    return channel.invokeMethod<String>('pickAndAuthorizeDirectory');
  }

  @override
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) {
    return channel.invokeListMethod<String>(
      'pickAndAuthorizeFiles',
      <String, Object?>{
        if (extensions != null && extensions.isNotEmpty)
          'extensions': extensions,
        'allowMultiple': allowMultiple,
      },
    );
  }
}

/// 一次安全作用域占用。由 [AppleFileAccess.hold] 或 [AppleFileAccessManager.hold] 返回，
/// 只能释放自己那一份。
class AppleFileAccessLease {
  AppleFileAccessLease._({
    required this.path,
    required this.holder,
    required this.granted,
    required bool actuallyAcquired,
    required AppleFileAccessManager manager,
  }) : _actuallyAcquired = actuallyAcquired,
       _manager = manager;

  /// 本次占用的路径（已规范化）。
  final String path;

  /// 占用的持有者标识，见 [AppleFileAccessHolder]。
  final String holder;

  /// 本次是否真的拿到了系统作用域。
  ///
  /// `false` 不代表失败：路径本来就在可访问范围内（沙盒容器、LaunchServices
  /// 给的临时扩展）时 `startAccessingSecurityScopedResource()` 天然返回 false，
  /// 系统没有为此增加引用计数，我们也就不能去减。
  final bool granted;

  /// 本次是否由自己真正 begin 过。去重命中时为 false。
  final bool _actuallyAcquired;

  final AppleFileAccessManager _manager;

  bool _released = false;

  /// 释放本次占用。幂等。
  ///
  /// 只有真正 begin 成功过的租约才会下发 `endScopedAccess`，否则会把别的
  /// 调用方（或别的 holder）的计数减掉。
  Future<void> release() async {
    if (_released || !_actuallyAcquired) return;
    _released = true;
    _manager._removeHeldLease(this);
    await _manager._releaseRaw(path, holder);
  }
}

/// 可独立实例化、可注入 Gateway 的苹果文件权限管理器。
class AppleFileAccessManager {
  AppleFileAccessManager({
    AppleFileAccessGateway? gateway,
    bool? isSupportedOverride,
    bool? isIOSOverride,
  }) : _gateway = gateway ?? const MethodChannelAppleFileAccessGateway(),
       _isSupportedOverride = isSupportedOverride,
       _isIOSOverride = isIOSOverride;

  final AppleFileAccessGateway _gateway;
  final bool? _isSupportedOverride;
  final bool? _isIOSOverride;

  bool get isSupported =>
      _isSupportedOverride ?? (Platform.isIOS || Platform.isMacOS);

  bool get _isIOS => _isIOSOverride ?? Platform.isIOS;

  /// 已持有的常驻租约，key 为 `holder|规范化路径`。
  final Map<String, AppleFileAccessLease> _held =
      <String, AppleFileAccessLease>{};

  /// 正在申请中的占用，避免并发重复 begin。
  final Map<String, Future<AppleFileAccessLease>> _pending =
      <String, Future<AppleFileAccessLease>>{};

  static String _key(String holder, String path) => '$holder|$path';

  static String normalizePath(String path) {
    var trimmed = path.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.startsWith('file://')) {
      try {
        trimmed = Uri.parse(trimmed).toFilePath();
      } catch (_) {}
    }
    var normalized = p.normalize(trimmed);
    if (normalized.length > 1 && normalized.endsWith(p.separator)) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    if (normalized.startsWith('/private/var/')) {
      normalized = normalized.substring('/private'.length);
    }
    return normalized;
  }

  void _removeHeldLease(AppleFileAccessLease lease) {
    _held.removeWhere((_, existing) => identical(existing, lease));
  }

  /// 申请一次常驻占用；同一 `(路径, holder)` 重复申请是 no-op。
  ///
  /// begin 失败时会先登记持久授权再重试一次（首次选目录、重启后恢复都走这条）。
  Future<AppleFileAccessLease> hold({
    required String path,
    required String holder,
  }) {
    final normalized = normalizePath(path);
    final key = _key(holder, normalized);

    final existing = _held[key];
    if (existing != null) return Future.value(_dedupedView(normalized, holder));

    final inFlight = _pending[key];
    if (inFlight != null) {
      return inFlight.then((_) => _dedupedView(normalized, holder));
    }

    final future = _acquire(normalized, holder, key);
    _pending[key] = future;
    future.whenComplete(() => _pending.remove(key));
    return future;
  }

  Future<AppleFileAccessLease> _acquire(
    String normalized,
    String holder,
    String key,
  ) async {
    if (!isSupported) {
      final lease = AppleFileAccessLease._(
        path: normalized,
        holder: holder,
        granted: true,
        actuallyAcquired: false,
        manager: this,
      );
      _held[key] = lease;
      return lease;
    }

    var granted = await _beginRaw(normalized, holder);
    if (!granted) {
      await registerPersistent(normalized);
      granted = await _beginRaw(normalized, holder);
    }

    final lease = AppleFileAccessLease._(
      path: normalized,
      holder: holder,
      granted: granted,
      actuallyAcquired: granted,
      manager: this,
    );
    // 只有真正拿到作用域的租约才写入 _held；失败不缓存，避免用户重新授权后
    // 再次 hold 仍被失败的去重视图卡死。
    if (granted) {
      _held[key] = lease;
    }
    return lease;
  }

  /// 以独占方式持有某 holder 名下的单个路径：先申请新路径，再释放该 holder
  /// 名下的其余历史路径（用于播放器切歌，避免旧曲目租约持续累积）。
  Future<AppleFileAccessLease> holdExclusive({
    required String path,
    required String holder,
  }) async {
    final normalized = normalizePath(path);
    final targetKey = _key(holder, normalized);
    final lease = await hold(path: normalized, holder: holder);

    final staleKeys = _held.entries
        .where((entry) => entry.value.holder == holder && entry.key != targetKey)
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final key in staleKeys) {
      final stale = _held.remove(key);
      if (stale != null) {
        await stale.release();
      }
    }
    return lease;
  }

  AppleFileAccessLease _dedupedView(String path, String holder) {
    final existing = _held[_key(holder, path)];
    return AppleFileAccessLease._(
      path: path,
      holder: holder,
      granted: existing?.granted ?? false,
      actuallyAcquired: false,
      manager: this,
    );
  }

  /// 释放某个 holder 名下的单个路径占用（若存在）。
  Future<void> release({required String path, required String holder}) async {
    final normalized = normalizePath(path);
    final lease = _held.remove(_key(holder, normalized));
    if (lease != null) {
      await lease.release();
    }
  }

  /// 释放某个 holder 名下的全部常驻占用（切换目录、关闭功能、清空队列时用）。
  Future<void> releaseAll({required String holder}) async {
    final keys = _held.entries
        .where((entry) => entry.value.holder == holder)
        .map((entry) => entry.key)
        .toList(growable: false);
    for (final key in keys) {
      final lease = _held.remove(key);
      if (lease != null) await lease.release();
    }
  }

  /// 当前 holder 是否已经持有该路径。
  bool isHeld({required String path, required String holder}) =>
      _held.containsKey(_key(holder, normalizePath(path)));

  /// 当前 holder 名下所有已持有的规范化路径快照。
  Set<String> heldPaths({required String holder}) => _held.values
      .where((lease) => lease.holder == holder)
      .map((lease) => lease.path)
      .toSet();

  /// 瞬态读租约：只覆盖 [body] 执行期间。
  Future<T> withRead<T>(String path, Future<T> Function() body) =>
      _withTransient(<String>[path], AppleFileAccessHolder.reader, body);

  Future<T> withReadMany<T>(
    List<String> paths,
    Future<T> Function() body,
  ) => _withTransient(paths, AppleFileAccessHolder.reader, body);

  /// 瞬态写租约：覆盖若干路径的写入过程（写标签、转码输出等）。
  Future<T> withWrite<T>(
    Iterable<String> paths,
    Future<T> Function() body,
  ) => _withTransient(paths, AppleFileAccessHolder.writer, body);

  Future<T> _withTransient<T>(
    Iterable<String> paths,
    String holder,
    Future<T> Function() body,
  ) async {
    if (!isSupported) return body();

    final acquired = <String>[];
    try {
      for (final raw in paths) {
        if (raw.isEmpty) continue;
        final path = normalizePath(raw);
        if (await _beginRaw(path, holder)) {
          acquired.add(path);
        }
      }
      return await body();
    } finally {
      for (final path in acquired) {
        await _releaseRaw(path, holder);
      }
    }
  }

  /// 登记持久授权（bookmark），不做占用。
  Future<bool> registerPersistent(String path) async {
    if (!isSupported || path.isEmpty) return true;
    try {
      return await _gateway.registerPersistentAccess(normalizePath(path));
    } catch (e) {
      debugPrint('[AppleFileAccess] registerPersistentAccess failed: $e');
      return false;
    }
  }

  /// 移除指定路径的持久授权，并级联释放其自身及子路径的活跃占用。
  Future<void> forgetPersistent(String path) async {
    if (!isSupported || path.isEmpty) return;
    final normalized = normalizePath(path);
    final matchingLeases = _held.values
        .where(
          (lease) =>
              lease.path == normalized || p.isWithin(normalized, lease.path),
        )
        .toList(growable: false);
    for (final lease in matchingLeases) {
      await lease.release();
    }
    try {
      await _gateway.forgetPersistentAccess(normalized);
    } catch (e) {
      debugPrint('[AppleFileAccess] forgetPersistentAccess failed: $e');
    }
  }

  /// 检查指定路径（或其父目录）是否存在持久授权。
  Future<bool> hasPersistent(String path) async {
    if (!isSupported || path.isEmpty) return true;
    try {
      return await _gateway.hasPersistentAccess(normalizePath(path));
    } catch (e) {
      debugPrint('[AppleFileAccess] hasPersistentAccess failed: $e');
      return false;
    }
  }

  /// 列出已保存的所有持久授权路径。
  Future<List<String>> listPersistentPaths() async {
    if (!isSupported) return const <String>[];
    try {
      return await _gateway.listPersistentAccessPaths();
    } catch (e) {
      debugPrint('[AppleFileAccess] listPersistentAccessPaths failed: $e');
      return const <String>[];
    }
  }

  /// 解析已存书签并返回当前有效的文件系统路径。
  Future<String?> resolveBookmarkPath(String path) async {
    if (!isSupported || path.isEmpty) return null;
    try {
      return await _gateway.resolveBookmarkPath(normalizePath(path));
    } catch (e) {
      debugPrint('[AppleFileAccess] resolveBookmarkPath failed: $e');
      return null;
    }
  }

  /// 弹系统目录选择器并当场拿到授权（仅 iOS 走原生）。
  Future<({String? path, bool denied})> pickAndAuthorizeDirectory() async {
    if (!_isIOS) {
      return (path: null, denied: false);
    }
    try {
      final path = await _gateway.pickAndAuthorizeDirectory();
      return (path: path, denied: false);
    } on PlatformException catch (e) {
      debugPrint('[AppleFileAccess] pickAndAuthorizeDirectory failed: $e');
      return (path: null, denied: e.code == 'DIRECTORY_ACCESS_DENIED');
    } catch (e) {
      debugPrint('[AppleFileAccess] pickAndAuthorizeDirectory failed: $e');
      return (path: null, denied: false);
    }
  }

  /// 弹系统文件选择器并当场拿到原位读写授权（仅 iOS 走原生）。
  Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) async {
    if (!_isIOS) {
      return null;
    }
    try {
      return await _gateway.pickAndAuthorizeFiles(
        extensions: extensions,
        allowMultiple: allowMultiple,
      );
    } catch (e) {
      debugPrint('[AppleFileAccess] pickAndAuthorizeFiles failed: $e');
      return null;
    }
  }

  Future<bool> _beginRaw(String path, String holder) async {
    if (!isSupported) return true;
    try {
      return await _gateway.beginScopedAccess(path: path, holder: holder);
    } catch (e) {
      debugPrint('[AppleFileAccess] beginScopedAccess failed for $path: $e');
      return false;
    }
  }

  Future<void> _releaseRaw(String path, String holder) async {
    if (!isSupported) return;
    try {
      await _gateway.endScopedAccess(path: path, holder: holder);
    } catch (_) {}
  }

  void clearForTest() {
    _held.clear();
    _pending.clear();
  }
}

/// 苹果平台安全作用域（security-scoped resource）的**唯一** Dart 门面。
abstract final class AppleFileAccess {
  static AppleFileAccessManager _instance = AppleFileAccessManager();

  static bool get isSupported => _instance.isSupported;

  static Future<AppleFileAccessLease> hold({
    required String path,
    required String holder,
  }) => _instance.hold(path: path, holder: holder);

  static Future<AppleFileAccessLease> holdExclusive({
    required String path,
    required String holder,
  }) => _instance.holdExclusive(path: path, holder: holder);

  static Future<void> release({
    required String path,
    required String holder,
  }) => _instance.release(path: path, holder: holder);

  static Future<void> releaseAll({required String holder}) =>
      _instance.releaseAll(holder: holder);

  static bool isHeld({required String path, required String holder}) =>
      _instance.isHeld(path: path, holder: holder);

  static Set<String> heldPaths({required String holder}) =>
      _instance.heldPaths(holder: holder);

  static Future<T> withRead<T>(String path, Future<T> Function() body) =>
      _instance.withRead(path, body);

  static Future<T> withReadMany<T>(
    List<String> paths,
    Future<T> Function() body,
  ) => _instance.withReadMany(paths, body);

  static Future<T> withWrite<T>(
    Iterable<String> paths,
    Future<T> Function() body,
  ) => _instance.withWrite(paths, body);

  static Future<bool> registerPersistent(String path) =>
      _instance.registerPersistent(path);

  static Future<void> forgetPersistent(String path) =>
      _instance.forgetPersistent(path);

  static Future<bool> hasPersistent(String path) =>
      _instance.hasPersistent(path);

  static Future<List<String>> listPersistentPaths() =>
      _instance.listPersistentPaths();

  static Future<String?> resolveBookmarkPath(String path) =>
      _instance.resolveBookmarkPath(path);

  static Future<({String? path, bool denied})> pickAndAuthorizeDirectory() =>
      _instance.pickAndAuthorizeDirectory();

  static Future<List<String>?> pickAndAuthorizeFiles({
    List<String>? extensions,
    bool allowMultiple = false,
  }) => _instance.pickAndAuthorizeFiles(
    extensions: extensions,
    allowMultiple: allowMultiple,
  );

  /// 仅测试用：替换底层网关（或恢复默认网关）并清空进程内登记表。
  @visibleForTesting
  static void setGatewayForTest(
    AppleFileAccessGateway? gateway, {
    bool? isSupportedOverride,
    bool? isIOSOverride,
  }) {
    _instance = AppleFileAccessManager(
      gateway: gateway,
      isSupportedOverride: isSupportedOverride,
      isIOSOverride: isIOSOverride,
    );
  }

  /// 清空进程内的登记表（仅测试用）。
  @visibleForTesting
  static void resetForTest() {
    _instance.clearForTest();
  }
}
