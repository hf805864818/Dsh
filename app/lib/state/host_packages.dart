import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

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
    this.mirrors = const <String>[],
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

  /// 直连下载地址。
  final String url;

  /// 镜像地址（按顺序尝试）。
  final List<String> mirrors;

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
    mirrors: _stringList(json['mirrors']),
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

/// 远端清单 + 内置兜底。
class HostPackageCatalog {
  const HostPackageCatalog({required this.packages, this.source = 'asset'});

  final List<HostPackage> packages;

  /// 清单来源，调试时显示。
  final String source;

  static const remoteUrl = 'https://raw.githubusercontent.com/hf805864818/Dsh/main/market/host-packages.json';
  static const remoteMirror =
      'https://gh-proxy.com/https://raw.githubusercontent.com/hf805864818/Dsh/main/market/host-packages.json';
  static const assetPath = 'assets/helper/host-packages.json';

  static Future<HostPackageCatalog> load({http.Client? client}) async {
    final httpClient = client ?? http.Client();
    try {
      for (final url in const [remoteUrl, remoteMirror]) {
        try {
          final response = await httpClient.get(Uri.parse(url)).timeout(const Duration(seconds: 5));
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
/// 先试固定路径，再在 `/var/containers/Bundle/Application/.jbroot-*` 下找。
class DpkgStatusReader {
  String? _path;
  DateTime? _modified;
  Map<String, String>? _cache;

  /// 找不到数据库时别每 2 秒重扫一遍 jbroot 目录；两分钟后再试。
  DateTime? _failedAt;

  Future<Map<String, String>?> read() async {
    final path = _path ?? await _locate();
    if (path == null) return null;
    try {
      final stat = await File(path).stat();
      if (_modified == stat.modified) return _cache;
      final text = await File(path).readAsString();
      if (!text.contains('Package:')) return null;
      _cache = parseDpkgStatusText(text);
      _modified = stat.modified;
      _path = path;
      return _cache;
    } catch (_) {
      _path = null;
      _failedAt = DateTime.now();
      return null;
    }
  }

  Future<String?> _locate() async {
    final now = DateTime.now();
    if (_failedAt != null && now.difference(_failedAt!) < const Duration(minutes: 2)) return null;
    for (final path in dpkgStatusPaths) {
      try {
        if (await File(path).exists()) {
          _failedAt = null;
          return path;
        }
      } catch (_) {
        continue;
      }
    }
    try {
      final root = Directory('/var/containers/Bundle/Application');
      await for (final entry in root.list(followLinks: false)) {
        final name = entry.path.split('/').last;
        if (!name.startsWith('.jbroot-')) continue;
        for (final sub in const ['Library/dpkg/status', 'var/lib/dpkg/status', 'private/var/lib/dpkg/status']) {
          final candidate = File('${entry.path}/$sub');
          try {
            if (await candidate.exists()) {
              _failedAt = null;
              return candidate.path;
            }
          } catch (_) {
            continue;
          }
        }
      }
    } catch (_) {
      // 目录不可读：交给调用方按「读不到」处理。
    }
    _failedAt = now;
    return null;
  }
}

/// 探活的版本号；没在跑（或 token 不对）返回 null。
Future<String?> probeHelperVersion({String host = '127.0.0.1', int port = 47921}) async {
  String? token;
  try {
    final home = Directory.systemTemp.parent.path;
    token = (await File('$home/Library/Application Support/dshgo-helper.token').readAsString()).trim();
  } catch (_) {
    token = null;
  }
  Socket? socket;
  try {
    socket = await Socket.connect(host, port, timeout: const Duration(milliseconds: 500));
    socket.write(jsonEncode({'op': 'ping', 'token': token ?? ''}) + '\n');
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
/// 显示成「已安装（无法确认版本）」，而不是把已装的说成未安装。
HostPackageState resolveHostPackageState(
  HostPackage package, {
  required Map<String, String>? installed,
  required String? runningVersion,
}) {
  if (installed == null) {
    if (runningVersion == null) return const HostPackageState(status: HostPackageStatus.notInstalled);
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

final hostPackagesProvider = FutureProvider<HostPackageCatalog>((ref) => HostPackageCatalog.load());

String? _string(Object? value) => value is String && value.isNotEmpty ? value : null;

int? _int(Object? value) => value is int ? value : (value is String ? int.tryParse(value) : null);

List<Object?> _list(Object? value) => value is List ? value : const <Object?>[];

List<String> _stringList(Object? value) => [
  for (final item in _list(value))
    if (item is String && item.isNotEmpty) item,
];
