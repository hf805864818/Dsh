import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

/// 清单条目是哪一种东西。
///
/// - [deb]：系统组件，下载 .deb 交给 Sileo；
/// - [dsh]：DSH 插件（npm 包），交给主机的 installBundle；
/// - [link]：只有官网/仓库，点开浏览器，不负责安装。
enum HostPackageKind { deb, dsh, link }

/// 一个「装到系统里」的 .deb 包（root helper，以及以后的其它越狱插件）。
///
/// 市场卡片不再写死 helper：包清单放在远端 JSON 里，App 内置一份兜底，
/// 所以以后加包只改清单，不用改 App 代码。
class HostPackage {
  const HostPackage({
    required this.id,
    required this.package,
    required this.label,
    required this.title,
    required this.subtitle,
    required this.version,
    required this.url,
    this.kind = HostPackageKind.deb,
    this.mirrors = const <String>[],
    this.proxies = githubProxyPrefixes,
    this.badges = const <HostBadge>[],
    this.guide = const <String>[],
    this.host = '127.0.0.1',
    this.port = 47921,
  });

  /// 卡片 key，也用来给下载的 deb 命名。
  final String id;

  /// dpkg 包名，例如 com.dshgo.hosthelper。
  final String package;

  /// 卡片主标题。
  final String label;

  /// 头像里的字。
  final String title;

  /// 副标题（一行说明）。
  final String subtitle;

  /// 远端最新版本。
  final String version;

  /// 直连下载地址；[HostPackageKind.dsh] 时是 npm 包名，[HostPackageKind.link] 时是要打开的网页。
  final String url;

  /// 见 [HostPackageKind]。
  final HostPackageKind kind;

  /// 清单里额外指定的完整镜像地址（非 GitHub 源也适用）。
  final List<String> mirrors;

  /// GitHub 加速代理前缀；只有直链失败或超时才用到。
  final List<String> proxies;

  final List<HostBadge> badges;

  /// 「怎么装」的说明，点卡片弹出。
  final List<String> guide;

  /// 探活用的本地回环地址。
  final String host;
  final int port;

  factory HostPackage.fromJson(Map<String, dynamic> json) => HostPackage(
    id: _string(json['id']) ?? _string(json['package']) ?? '',
    package: _string(json['package']) ?? '',
    label: _string(json['label']) ?? _string(json['name']) ?? '',
    title: _string(json['title']) ?? '包',
    subtitle: _string(json['subtitle']) ?? '',
    version: _string(json['version']) ?? '0.0.0',
    url: _string(json['url']) ?? '',
    kind: switch (_string(json['type'])) {
      'dsh' => HostPackageKind.dsh,
      'link' => HostPackageKind.link,
      _ => HostPackageKind.deb,
    },
    mirrors: _stringList(json['mirrors']),
    proxies: _stringList(json['proxies']).isEmpty ? githubProxyPrefixes : _stringList(json['proxies']),
    badges: [
      for (final item in _list(json['badges']))
        if (item is Map<String, dynamic>)
          HostBadge(_string(item['label']) ?? '', tone: _string(item['tone']) ?? 'neutral')
        else if (item is String)
          HostBadge(item),
    ],
    guide: _stringList(json['guide']),
    host: _string(json['host']) ?? '127.0.0.1',
    port: _int(json['port']) ?? 47921,
  );
}

class HostBadge {
  const HostBadge(this.label, {this.tone = 'neutral'});

  final String label;
  final String tone;
}

/// GitHub 加速代理，顺序就是回退顺序：直连不通或超时才轮到它们。
/// 只对 GitHub 域名拼接；其它主机的包不受影响。
const githubProxyPrefixes = <String>[
  'https://ghfast.top/',
  'https://gh-proxy.com/',
  'https://gh-proxy.org/',
  'https://ghproxy.net/',
];

/// 能走上面那组代理的 GitHub 下载域名。
const githubDownloadHosts = <String>{
  'github.com',
  'www.github.com',
  'raw.githubusercontent.com',
  'objects.githubusercontent.com',
  'codeload.github.com',
  'gist.githubusercontent.com',
};

/// 直链给 15 秒；代理慢一些，给 20 秒。超时即换下一个源。
const hostDirectTimeout = Duration(seconds: 15);
const hostFallbackTimeout = Duration(seconds: 20);
const hostManifestTimeout = Duration(seconds: 6);

/// 清单本身不值得等太久：整条链最多 12 秒，超了就先用内置清单把卡片画出来。
const hostManifestBudget = Duration(seconds: 12);

bool isGithubDownloadUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
  return githubDownloadHosts.contains(uri.host.toLowerCase());
}

/// 下载顺序：直链 →（GitHub 源）四个加速代理 → 清单里的显式镜像。
/// 去重，空串跳过。
List<String> downloadSourceChain({
  required String url,
  List<String> proxies = githubProxyPrefixes,
  List<String> mirrors = const <String>[],
}) {
  final sources = <String>[];
  void add(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty || sources.contains(trimmed)) return;
    sources.add(trimmed);
  }

  add(url);
  if (isGithubDownloadUrl(url)) {
    for (final proxy in proxies) {
      final base = proxy.endsWith('/') ? proxy : '$proxy/';
      add('$base$url');
    }
  }
  for (final mirror in mirrors) {
    add(mirror);
  }
  return sources;
}

/// 一个卡片对应包的完整下载顺序。
List<String> hostPackageSources(HostPackage package) =>
    downloadSourceChain(url: package.url, proxies: package.proxies, mirrors: package.mirrors);

/// 代理挂掉时常回 200 + 一张 HTML 错误页；只有真正的 ar 归档才是 .deb。
bool looksLikeDeb(List<int> bytes) {
  const magic = <int>[0x21, 0x3C, 0x61, 0x72, 0x63, 0x68, 0x3E, 0x0A]; // !<arch>\n
  if (bytes.length < magic.length) return false;
  for (var i = 0; i < magic.length; i += 1) {
    if (bytes[i] != magic[i]) return false;
  }
  return true;
}

/// 所有源都失败时抛出，带上每个源的失败原因，直接显示给用户看。
class HostDownloadException implements Exception {
  const HostDownloadException(this.attempts);

  final List<String> attempts;

  @override
  String toString() => attempts.isEmpty
      ? '下载失败：没有可用的下载地址'
      : '下载失败（按顺序试过）：${attempts.join('；')}';
}

/// SnackBar 只放得下主机名；完整 URL 太吵，也读不出重点。
String _sourceLabel(String url) {
  final uri = Uri.tryParse(url);
  return uri == null || uri.host.isEmpty ? url : uri.host;
}

/// 每开始试一个源回调一次，UI 用来显示「正在从 ghfast.top 下载（1/5）」。
typedef HostDownloadProgress = void Function(int index, int total, String url);

/// 按 [hostPackageSources] 的顺序拉取 .deb。
///
/// 直链优先；直连报错、超时、非 200、内容不是 deb，都会继续试下一个代理。
/// 全部失败就抛 [HostDownloadException]，**没有内置 deb 兜底**——内置副本
/// 一旦随版本漂移，用户装到的就是旧包，所以只认远端 release。
Future<Uint8List> fetchHostPackage(
  HostPackage package, {
  http.Client? client,
  HostDownloadProgress? onAttempt,
}) async {
  final httpClient = client ?? http.Client();
  final attempts = <String>[];
  try {
    final sources = hostPackageSources(package);
    for (var i = 0; i < sources.length; i += 1) {
      final url = sources[i];
      onAttempt?.call(i + 1, sources.length, url);
      final timeout = i == 0 ? hostDirectTimeout : hostFallbackTimeout;
      try {
        final response = await httpClient.get(Uri.parse(url)).timeout(timeout);
        if (response.statusCode != 200) {
          attempts.add('${_sourceLabel(url)} HTTP ${response.statusCode}');
          continue;
        }
        final bytes = response.bodyBytes;
        if (bytes.isEmpty) {
          attempts.add('${_sourceLabel(url)} 空响应');
          continue;
        }
        if (!looksLikeDeb(bytes)) {
          attempts.add('${_sourceLabel(url)} 不是 deb（多半是代理错误页）');
          continue;
        }
        return bytes;
      } on TimeoutException {
        attempts.add('${_sourceLabel(url)} 超时');
      } catch (error) {
        attempts.add('${_sourceLabel(url)} $error');
      }
    }
    throw HostDownloadException(attempts);
  } finally {
    if (client == null) httpClient.close();
  }
}

/// `flutter test` runs widget tests with a fake clock. Periodic timers left
/// behind by a page that unmounts make the framework fail the test; production
/// polling must not run there.
bool get isFlutterTestMode {
  if (const bool.fromEnvironment('FLUTTER_TEST')) return true;
  try {
    return Platform.environment['FLUTTER_TEST'] == 'true';
  } catch (_) {
    return false;
  }
}

/// 远端清单 + 内置兜底。
class HostPackageCatalog {
  const HostPackageCatalog({required this.packages, this.source = 'asset'});

  final List<HostPackage> packages;

  /// 清单来源，调试时显示。
  final String source;

  static const remoteUrl = 'https://raw.githubusercontent.com/hf805864818/Dsh/main/market/host-packages.json';
  static const assetPath = 'assets/helper/host-packages.json';

  /// `flutter test` marks the process with FLUTTER_TEST (a dart-define in some
  /// tool versions, an environment variable in others). Widget tests must not
  /// reach the network: their fake clock ends while the manifest timeout is
  /// still pending, which fails the test with "Pending timers".
  static bool get _testMode => isFlutterTestMode;

  static Future<HostPackageCatalog> load({http.Client? client}) async {
    if (_testMode) {
      final asset = await rootBundle.loadString(assetPath);
      return _parse(asset, source: 'asset');
    }
    final httpClient = client ?? http.Client();
    try {
      final deadline = DateTime.now().add(hostManifestBudget);
      for (final url in downloadSourceChain(url: remoteUrl)) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        try {
          final response = await httpClient
              .get(Uri.parse(url))
              .timeout(remaining < hostManifestTimeout ? remaining : hostManifestTimeout);
          if (response.statusCode != 200) continue;
          final catalog = _parse(utf8.decode(response.bodyBytes), source: url);
          if (catalog.packages.isNotEmpty) return catalog;
        } catch (_) {
          // 网络不可用或镜像超时：试下一个。
        }
      }
      final asset = await rootBundle.loadString(assetPath);
      return _parse(asset, source: 'asset');
    } finally {
      if (client == null) httpClient.close();
    }
  }

  static HostPackageCatalog _parse(String text, {required String source}) {
    try {
      final decoded = jsonDecode(text);
      final raw = decoded is Map<String, dynamic> ? decoded['packages'] : decoded;
      return HostPackageCatalog(
        packages: [
          for (final item in _list(raw))
            if (item is Map<String, dynamic>) HostPackage.fromJson(item),
        ],
        source: source,
      );
    } catch (_) {
      return HostPackageCatalog(packages: const <HostPackage>[], source: source);
    }
  }
}

/// dpkg 里记着「装没装、装的哪版」，这是判断「卸载后卡片还在」的唯一可靠来源。
/// 探活只能说明进程还活着，不能说明包还在。
const dpkgStatusPaths = <String>[
  '/var/lib/dpkg/status',
  '/var/jb/var/lib/dpkg/status',
  '/var/jb/Library/dpkg/status',
  '/Library/dpkg/status',
];

/// 解析 dpkg 的 status 数据库，只收 `Status: ... installed` 的块。
Map<String, String> parseDpkgStatusText(String text) {
  final versions = <String, String>{};
  for (final block in text.split(RegExp(r'\n\s*\n'))) {
    String? name;
    String? version;
    String? status;
    for (final line in block.split('\n')) {
      if (line.startsWith('Package: ')) {
        name = line.substring('Package: '.length).trim();
      } else if (line.startsWith('Version: ')) {
        version = line.substring('Version: '.length).trim();
      } else if (line.startsWith('Status: ')) {
        status = line.substring('Status: '.length).trim();
      }
    }
    if (name == null || name.isEmpty || version == null || version.isEmpty) continue;
    if (status != null && !status.endsWith(' installed')) continue;
    versions[name] = version;
  }
  return versions;
}

/// 读 dpkg 数据库。返回 null 表示「读不到」（没越狱、沙箱拦住、路径不对），
/// 这和「读到了但没这个包」是两回事：前者不能把已装的说成未安装。
///
/// RootHide 的 dpkg 库可能在 jbroot/Library/dpkg，也可能在 private/var/lib/dpkg；
/// 先找 `/var/containers/Bundle/Application/.jbroot-*`，再退回固定路径，并把
/// 所有读到的数据库合并（jbroot 优先），避免系统库把 jbroot 的包盖掉。
class DpkgStatusReader {
  DpkgStatusReader({Future<List<String>> Function()? pathScanner, DateTime Function()? clock})
      : this._(pathScanner, clock);

  DpkgStatusReader._(this._pathScanner, DateTime Function()? clock) : _clock = clock ?? DateTime.now;

  static const _rescanInterval = Duration(seconds: 5);
  final Future<List<String>> Function()? _pathScanner;
  final DateTime Function() _clock;
  final Map<String, DateTime> _modified = {};
  final Map<String, Map<String, String>> _byPath = {};
  List<String> _paths = const [];
  DateTime? _retryAt;

  /// Every readable dpkg database, merged with the jbroot one first.
  ///
  /// The path set is refreshed periodically as well as after a read failure:
  /// installing Helper or rebuilding RootHide can add a jbroot while the old
  /// system database remains readable.
  Future<Map<String, String>?> read() async {
    if (_retryAt == null || !_clock().isBefore(_retryAt!)) await _locateAll();
    if (_paths.isEmpty) return null;
    final merged = <String, String>{};
    var any = false;
    // A fallback system database cannot prove a RootHide package is absent.
    final hasJbroot = _paths.any((path) => path.contains('/.jbroot-'));
    var jbrootReadable = false;
    for (final path in _paths) {
      try {
        final stat = await File(path).stat();
        var map = _byPath[path];
        if (map == null || _modified[path] != stat.modified) {
          final text = await File(path).readAsString();
          if (!text.contains('Package:')) continue;
          map = parseDpkgStatusText(text);
          _byPath[path] = map;
          _modified[path] = stat.modified;
        }
        any = true;
        if (path.contains('/.jbroot-')) jbrootReadable = true;
        for (final entry in map.entries) {
          merged.putIfAbsent(entry.key, () => entry.value);
        }
      } catch (_) {
        _byPath.remove(path);
        _modified.remove(path);
      }
    }
    if (!any || (hasJbroot && !jbrootReadable)) {
      // A removed or temporarily inaccessible bootstrap may have moved.
      _retryAt = _clock().add(_rescanInterval);
      return null;
    }
    return merged;
  }

  Future<void> _locateAll() async {
    final paths = <String>[];
    void add(String path) {
      if (!paths.contains(path)) paths.add(path);
    }

    if (_pathScanner case final scanner?) {
      try {
        for (final path in await scanner()) {
          add(path);
        }
      } catch (_) {
        // A failed discovery is retried on the next bounded scan.
      }
    } else {
      // The newest jbroot first: an old root can remain readable after a
      // bootstrap rebuild and must not hide the current installation.
      final roots = <(String, DateTime)>[];
      try {
        final root = Directory('/var/containers/Bundle/Application');
        await for (final entry in root.list(followLinks: false)) {
          final name = entry.path.split('/').last;
          if (!name.startsWith('.jbroot-')) continue;
          var modified = DateTime.fromMillisecondsSinceEpoch(0);
          try {
            modified = (await entry.stat()).modified;
          } catch (_) {
            // Keep the candidate; its status file is checked below.
          }
          roots.add((entry.path, modified));
        }
      } catch (_) {
        // Directory unreadable: fall through to the fixed paths.
      }
      roots.sort((a, b) {
        final byTime = b.$2.compareTo(a.$2);
        return byTime != 0 ? byTime : a.$1.compareTo(b.$1);
      });
      for (final (root, _) in roots) {
        for (final sub in const ['Library/dpkg/status', 'var/lib/dpkg/status', 'private/var/lib/dpkg/status']) {
          add('$root/$sub');
        }
      }
      for (final path in dpkgStatusPaths) {
        // The plain system database is the least likely to hold a jbroot
        // package; keep it as a fallback only.
        add(path);
      }
    }

    final existing = <String>[];
    for (final path in paths) {
      try {
        if (await File(path).exists()) existing.add(path);
      } catch (_) {
        // Try the next path.
      }
    }
    _paths = existing;
    _byPath.removeWhere((path, _) => !existing.contains(path));
    _modified.removeWhere((path, _) => !existing.contains(path));
    _retryAt = _clock().add(_rescanInterval);
  }
}

/// 沙箱读不到 dpkg 数据库时的最后一份安装证据。
///
/// RootHide 会把包放进 `.jbroot-*`，而 App 进程未必能读那里的 dpkg 状态库；
/// LaunchDaemon plist 是同一安装事务写入的另一个文件，通常仍可见。这里只把
/// 「文件存在」当成已安装证据，不能证明版本，所以版本先按清单记为当前版本。
Future<Map<String, String>?> readHostPackageReceipts(Iterable<HostPackage> packages) async {
  final roots = <String>['/var/jb', '/'];
  try {
    await for (final entry in Directory('/var/containers/Bundle/Application').list(followLinks: false)) {
      final name = entry.path.split(Platform.pathSeparator).last;
      if (name.startsWith('.jbroot-')) roots.insert(0, entry.path);
    }
  } catch (_) {
    // 读不到目录时退回固定路径。
  }

  final receipts = <String, String>{};
  for (final package in packages) {
    if (package.kind != HostPackageKind.deb) continue;
    const relative = 'Library/LaunchDaemons';
    for (final root in roots) {
      final path = root.endsWith('/') ? '$root$relative/${package.package}.plist' : '$root/$relative/${package.package}.plist';
      try {
        if (await File(path).exists()) {
          receipts[package.package] = package.version;
          break;
        }
      } catch (_) {
        // 换下一个候选路径。
      }
    }
  }
  return receipts.isEmpty ? null : receipts;
}

/// 探活的版本号；没在跑（或 token 不对）返回 null。
///
/// The helper writes its token into the app's own data container. Depending
/// on how Dart reports the temporary directory (and after a container move),
/// that container is either the temp dir's parent or `HOME`; try both before
/// giving up. A 500 ms connect was too tight while the phone was busy.
Future<String?> probeHelperVersion({String host = '127.0.0.1', int port = 47921}) async {
  String? token;
  final homes = <String>{
    Directory.systemTemp.parent.path,
    ?Platform.environment['HOME'],
  };
  for (final home in homes) {
    try {
      final value = (await File('$home/Library/Application Support/dshgo-helper.token').readAsString()).trim();
      if (value.isNotEmpty) {
        token = value;
        break;
      }
    } catch (_) {
      // Try the next location.
    }
  }
  Socket? socket;
  try {
    socket = await Socket.connect(host, port, timeout: const Duration(milliseconds: 1500));
    final request = jsonEncode({'op': 'ping', 'token': token ?? ''});
    socket.write('$request\n');
    final line = await socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 2));
    final decoded = jsonDecode(line);
    if (decoded is Map && decoded['ok'] == true && decoded['value'] is Map) {
      return decoded['value']['version'] as String?;
    }
  } catch (_) {
    // 没在跑，或者 token 过期。
  } finally {
    socket?.destroy();
  }
  return null;
}

enum HostPackageStatus { unknown, notInstalled, installed, outdated, orphaned }

class HostPackageState {
  const HostPackageState({this.status = HostPackageStatus.unknown, this.installedVersion, this.runningVersion});

  final HostPackageStatus status;
  final String? installedVersion;
  final String? runningVersion;

  bool get isInstalled => status == HostPackageStatus.installed || status == HostPackageStatus.outdated;
}

/// 三处证据合起来判断：dpkg 说装没装、进程说跑没跑、清单给最新版本。
///
/// [installed] 为 null 表示 dpkg 读不到；这时只能信进程，版本用运行中的版本，
/// 显示成「已安装（无法确认版本）」。dpkg 和进程都拿不到时给 unknown（状态待确认），
/// 而不是断言「没装」——App 的 vroot 本来就看不到 jbroot 下的 dpkg 库。
HostPackageState resolveHostPackageState(
  HostPackage package, {
  required Map<String, String>? installed,
  required String? runningVersion,
}) {
  if (installed == null) {
    // dpkg 读不到、进程也没探到：不能断言「没装」（App 的 vroot 本来就看不到
    // jbroot），标成待确认，让卡片说清楚，而不是当作未安装。
    if (runningVersion == null) return const HostPackageState(status: HostPackageStatus.unknown);
    return HostPackageState(
      status: compareVersions(runningVersion, package.version) < 0
          ? HostPackageStatus.outdated
          : HostPackageStatus.installed,
      installedVersion: runningVersion,
      runningVersion: runningVersion,
    );
  }
  final installedVersion = installed[package.package];
  if (installedVersion == null && runningVersion == null) {
    return const HostPackageState(status: HostPackageStatus.notInstalled);
  }
  if (installedVersion == null) {
    // 包被卸掉了，但 daemon 还活着（launchctl 没停）。这不是「已安装」。
    return HostPackageState(status: HostPackageStatus.orphaned, runningVersion: runningVersion);
  }
  if (compareVersions(installedVersion, package.version) < 0) {
    return HostPackageState(
      status: HostPackageStatus.outdated,
      installedVersion: installedVersion,
      runningVersion: runningVersion,
    );
  }
  return HostPackageState(
    status: HostPackageStatus.installed,
    installedVersion: installedVersion,
    runningVersion: runningVersion,
  );
}

int compareVersions(String a, String b) {
  final left = a.split('.');
  final right = b.split('.');
  final length = left.length > right.length ? left.length : right.length;
  for (var i = 0; i < length; i += 1) {
    final x = i < left.length ? left[i] : '0';
    final y = i < right.length ? right[i] : '0';
    final xi = int.tryParse(x);
    final yi = int.tryParse(y);
    final result = xi != null && yi != null ? xi.compareTo(yi) : x.compareTo(y);
    if (result != 0) return result;
  }
  return 0;
}

/// 清单多久重拉一次。6 小时内不重复，超过才在进入插件页 / 回前台时刷新。
const hostPackageCatalogTtl = Duration(hours: 6);

/// 清单的持有者：先给旧值，再换新值，失败不清空。
///
/// 原来的 FutureProvider 一个进程只加载一次，仓库改了版本、App 不重启就永远
/// 看不到「更新」；这里补上刷新与 TTL。
class HostPackageCatalogNotifier extends AsyncNotifier<HostPackageCatalog> {
  DateTime? _loadedAt;

  @override
  Future<HostPackageCatalog> build() async {
    final catalog = await HostPackageCatalog.load();
    _loadedAt = DateTime.now();
    return catalog;
  }

  /// 下拉刷新用：保留旧清单直到新的回来；失败继续用旧的。
  Future<void> refresh() async {
    final previous = state.value;
    if (previous == null) state = const AsyncLoading();
    try {
      final next = await HostPackageCatalog.load();
      _loadedAt = DateTime.now();
      state = AsyncData(next);
    } catch (error, stack) {
      state = previous != null ? AsyncData(previous) : AsyncError(error, stack);
    }
  }

  /// 页面重新可见时用：只有缓存过期才真的去拉。
  Future<void> refreshIfStale({Duration ttl = hostPackageCatalogTtl}) async {
    final at = _loadedAt;
    if (at != null && DateTime.now().difference(at) < ttl) return;
    await refresh();
  }
}

final hostPackagesProvider = AsyncNotifierProvider<HostPackageCatalogNotifier, HostPackageCatalog>(
  HostPackageCatalogNotifier.new,
);

/// Last confirmed deb state, kept across plugin-page visits. A probe that
/// fails once (helper restarting, App just resumed) must not turn a known
/// installed package into 「待确认」/「获取」.
final _lastHostPackageStates = <String, (HostPackageState, DateTime)>{};

/// One dpkg read and one helper probe shared by both tabs. Before this, the
/// market card and the installed card polled independently: one could say
/// 「已安装」 while the other said 「获取」 in the same second.
final hostPackageStatesProvider = StreamProvider.autoDispose<Map<String, HostPackageState>>((ref) async* {
  final catalog = ref.watch(hostPackagesProvider).value;
  if (catalog == null) {
    yield const <String, HostPackageState>{};
    return;
  }
  final dpkg = DpkgStatusReader();
  while (ref.mounted) {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      await Future<void>.delayed(const Duration(seconds: 5));
      continue;
    }
    var installed = await dpkg.read();
    if (installed == null) {
      // Some sandboxed installs cannot read the dpkg database but can still see
      // the LaunchDaemon receipt. A receipt is weaker than dpkg, but it is much
      // better than showing an installed helper as 「待确认」/「获取」.
      installed = await readHostPackageReceipts(catalog.packages);
    }
    final next = <String, HostPackageState>{};
    final now = DateTime.now();
    for (final package in catalog.packages) {
      if (package.kind != HostPackageKind.deb) continue;
      final running = (installed == null || installed.containsKey(package.package))
          ? await probeHelperVersion(host: package.host, port: package.port)
          : null;
      var state = resolveHostPackageState(package, installed: installed, runningVersion: running);
      if (state.status == HostPackageStatus.unknown) {
        final previous = _lastHostPackageStates[package.id];
        if (previous != null &&
            now.difference(previous.$2) < const Duration(minutes: 5) &&
            (previous.$1.isInstalled || previous.$1.status == HostPackageStatus.orphaned)) {
          state = previous.$1;
        }
      } else {
        _lastHostPackageStates[package.id] = (state, now);
      }
      next[package.id] = state;
    }
    if (!ref.mounted) return;
    yield next;
    if (isFlutterTestMode) return;
    await Future<void>.delayed(const Duration(seconds: 5));
  }
});

String? _string(Object? value) => value is String && value.isNotEmpty ? value : null;

int? _int(Object? value) => value is int ? value : (value is String ? int.tryParse(value) : null);

List<Object?> _list(Object? value) => value is List ? value : const <Object?>[];

List<String> _stringList(Object? value) => [
  for (final item in _list(value))
    if (item is String && item.isNotEmpty) item,
];
