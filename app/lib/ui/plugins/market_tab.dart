import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart' show PluginBundle;
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';
import '../../state/host_packages.dart';
import '../../state/plugins_state.dart';
import '../common/app_sheet.dart' show groupTitleStyle;
import '../common/capsule_chip.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../features/feature_kit.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'market_widgets.dart';
import 'plugin_actions.dart';
import 'plugin_detail_sheet.dart';
import 'plugin_widgets.dart';
import 'plugins_screen.dart';

/// 「插件市场」: search, then three sections (docs/design/plugin-market.md
/// §2) — 官方 and 适配 DSH Go from the official index, 全部 (dshfind's
/// catalogue with the official entries in place, category chips) as cards —
/// and 提交插件 at the bottom.
class MarketSliver extends ConsumerStatefulWidget {
  const MarketSliver({super.key});

  @override
  ConsumerState<MarketSliver> createState() => _MarketSliverState();
}

class _MarketSliverState extends ConsumerState<MarketSliver> {
  late final TextEditingController _search = TextEditingController(text: ref.read(marketFilterProvider).query);
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onQuery(String text) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) ref.read(marketFilterProvider.notifier).setQuery(text);
    });
  }

  void _clear() {
    _debounce?.cancel();
    _search.clear();
    ref.read(marketFilterProvider.notifier).setQuery('');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final filter = ref.watch(marketFilterProvider);
    final catalog = ref.watch(marketAllProvider);
    final official = ref.watch(officialMarketProvider);
    final searching = filter.terms.isNotEmpty;

    final searchField = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
      child: SearchCapsule(controller: _search, hint: l10n.pluginsSearch, onChanged: _onQuery, onClear: _clear),
    );

    // 官方 and 适配 DSH Go: the official index. Searching hides a section with
    // nothing to show; otherwise it says 暂无, or that it didn't load.
    List<Widget> section(MarketSection which, String title) {
      final entries = official.whenOrNull(data: (c) => marketSection(c, which, filter));
      if (searching && (entries == null || entries.isEmpty)) return const [];
      return [
        SliverToBoxAdapter(child: _SectionTitle(title)),
        if (entries != null && entries.isNotEmpty)
          _cards(entries)
        else
          SliverToBoxAdapter(
            child: official.when(
              skipLoadingOnRefresh: false,
              loading: () => _SectionNote(l10n.marketSectionLoading),
              error: (error, _) => _SectionNote(
                l10n.marketSectionFailed,
                action: l10n.commonRetry,
                onAction: () => ref.invalidate(officialMarketProvider),
              ),
              data: (_) => _SectionNote(l10n.marketSectionEmpty),
            ),
          ),
      ];
    }

    final body = catalog.when<List<Widget>>(
      skipLoadingOnRefresh: false,
      loading: () => [SliverToBoxAdapter(child: PluginsLoading(l10n.pluginsMarketLoading))],
      error: (error, _) => [
        SliverToBoxAdapter(
          child: PluginsErrorCard(
            title: l10n.pluginsMarketLoadFailed,
            message: error is MarketFetchException ? error.message : l10n.pluginsMarketInvalid,
            onRetry: () => ref.invalidate(marketCatalogProvider),
          ),
        ),
      ],
      data: (catalog) {
        final results = filterMarket(catalog, filter);
        final hidden = hiddenWebOnlyCount(catalog, filter);
        final categories = [
          for (final c in catalog.categories)
            if (filter.showWebOnly ||
                filter.category == c.id ||
                catalog.entries.any((e) => e.plugin.category == c.id && !e.webOnly))
              c,
        ];
        return [
          SliverToBoxAdapter(
            child: SizedBox(
              height: 52,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
                children: [
                  _CategoryChip(
                    label: l10n.pluginsAll,
                    selected: filter.category == null,
                    onSelected: () => ref.read(marketFilterProvider.notifier).setCategory(null),
                  ),
                  for (final c in categories)
                    _CategoryChip(
                      label: c.title.resolve(Localizations.localeOf(context).languageCode),
                      selected: filter.category == c.id,
                      onSelected: () =>
                          ref.read(marketFilterProvider.notifier).setCategory(filter.category == c.id ? null : c.id),
                    ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      (official.value?.entries.isNotEmpty ?? false)
                          ? l10n.marketCombinedCount(results.length)
                          : l10n.pluginsMarketCount(results.length),
                      style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.textTertiary)),
                    ),
                  ),
                  if (hidden > 0 || filter.showWebOnly)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: theme.textTheme.labelMedium,
                      ),
                      onPressed: () => ref.read(marketFilterProvider.notifier).setShowWebOnly(!filter.showWebOnly),
                      child: Text(filter.showWebOnly ? l10n.pluginsHideWeb : l10n.pluginsShowWebCount(hidden)),
                    ),
                ],
              ),
            ),
          ),
          if (results.isEmpty)
            SliverToBoxAdapter(
              child: EmptyView(
                icon: AppIcons.noResults,
                title: filter.query.trim().isEmpty
                    ? l10n.pluginsNoCategoryPlugins
                    : l10n.pluginsNoSearchResults(filter.query.trim()),
                padding: const EdgeInsets.fromLTRB(32, 32, 32, 24),
              ),
            )
          else
            _cards(results),
        ];
      },
    );

    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: searchField),
        // 破小鸭's own packages sit right under the search field: they are the
        // ones this fork ships and maintains, so they come before the market's
        // sections. Adding another package to the manifest grows this group.
        const SliverToBoxAdapter(child: _HostPackagesSection()),
        ...section(MarketSection.official, l10n.marketSectionOfficial),
        ...section(MarketSection.adapted, l10n.marketSectionAdapted),
        SliverToBoxAdapter(child: _SectionTitle(l10n.marketSectionAll)),
        ...body,
        const SliverToBoxAdapter(child: _SubmitPlugin()),
      ],
    );
  }

  /// One card in segments, so rows stay lazily built.
  static Widget _cards(List<MarketEntry> entries) => SliverList.builder(
    itemCount: entries.length,
    itemBuilder: (context, i) {
      final first = i == 0;
      final last = i == entries.length - 1;
      return FadeSlideIn(
        index: i,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            color: DshSurfaces.of(context).card.fill,
            clipBehavior: Clip.antiAlias,
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.vertical(
                top: first ? AppShape.radiusLg.topLeft : Radius.zero,
                bottom: last ? AppShape.radiusLg.bottomLeft : Radius.zero,
              ),
            ),
            child: Padding(
              padding: EdgeInsets.only(top: first ? 4 : 0, bottom: last ? 4 : 0),
              child: MarketCard(key: ValueKey(entries[i].name), entry: entries[i]),
            ),
          ),
        ),
      );
    },
  );
}

/// A section's small faint title, on the page's 24 column.
class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
    child: Semantics(header: true, child: Text(text, style: groupTitleStyle(context))),
  );
}

/// What an official section says instead of cards: 暂无, still loading, or
/// that it didn't load (with 重试). One quiet line, not an empty-state block:
/// 全部 below still works.
class _SectionNote extends StatelessWidget {
  const _SectionNote(this.text, {this.action, this.onAction});

  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 16, 0),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: Row(
          children: [
            Expanded(
              child: Text(text, style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
            ),
            if (action case final action?)
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  textStyle: theme.textTheme.labelMedium,
                ),
                onPressed: onAction,
                child: Text(action),
              ),
          ],
        ),
      ),
    );
  }
}

/// The market repository's submission guide (GitHub), at the bottom.
const marketSubmitUrl = 'https://github.com/ccch1mneyyy/dsh-go-market#提交插件';

class _SubmitPlugin extends StatelessWidget {
  const _SubmitPlugin();

  Future<void> _open(BuildContext context) async {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final uri = Uri.parse(marketSubmitUrl);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.hubPluginBrowserFailed(uri.host))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: ListPageCard(
        children: [
          ListPageRow(
            icon: AppIcons.add,
            title: l10n.marketSubmit,
            subtitle: l10n.marketSubmitHint,
            chevron: true,
            onTap: () => unawaited(_open(context)),
          ),
        ],
      ),
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({required this.label, required this.selected, required this.onSelected});

  final String label;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: CapsuleChoiceChip(label: label, selected: selected, onSelected: onSelected),
  );
}

/// One market entry, app-store style: icon · name / author · one line ·
/// the 获取 capsule, inside the lazily built segmented card.
class MarketCard extends ConsumerWidget {
  const MarketCard({super.key, required this.entry});

  final MarketEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    final locale = Localizations.localeOf(context).languageCode;
    final plugin = entry.plugin;
    final bundles = ref.watch(installedPluginsProvider.select((s) => s.value));
    final job = ref.watch(pluginInstallsProvider.select((jobs) => jobs[plugin.name]));
    final status = marketInstallStatus(plugin, bundles);
    final title = entry.title(locale);
    final description = entry.summary(locale);
    final failed = job != null && job.phase == PluginInstallPhase.failed ? job.failure : null;
    final line = failed != null ? l10n.pluginsFailureDetails(failed.title) : [?plugin.author, ?description].join(' · ');
    final badges = [
      ...marketEntryBadges(context, entry),
      if (entry.featured) PluginBadge(l10n.pluginsFeatured, tone: PluginBadgeTone.featured),
    ];
    void open() => unawaited(showMarketPluginSheet(context, entry));

    // Official cards carry two labels, which need their own wrapping line
    // so translated labels never squeeze out the plugin's name.
    if (entry.listing != null) {
      return InkWell(
        onTap: open,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              PluginAvatar(name: plugin.name, title: title, icon: plugin.icon),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: pluginRowTitle(context)),
                    if (line.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        line,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: failed != null ? colors.danger : colors.textTertiary),
                      ),
                    ],
                    if (badges.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Wrap(spacing: 4, runSpacing: 4, children: badges),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 12),
              PluginInstallButton(status: status, job: job, onPressed: open),
            ],
          ),
        ),
      );
    }

    return ListPageRow(
      leading: PluginAvatar(name: plugin.name, title: title, icon: plugin.icon),
      leadingWidth: 40,
      title: title,
      titleStyle: pluginRowTitle(context),
      badge: badges.isEmpty ? null : Row(mainAxisSize: MainAxisSize.min, spacing: 4, children: badges),
      subtitle: line.isEmpty ? null : line,
      subtitleColor: failed != null ? colors.danger : null,
      trailing: PluginInstallButton(status: status, job: job, onPressed: open),
      onTap: open,
    );
  }
}


/// 系统组件：清单里的 .deb（root helper 等），下载后交给 Sileo/Filza 安装。
/// 清单条目也可以声明 type: dsh（npm 插件）或 link（只打开网页）。
/// 卡片状态来自三处证据：dpkg 说装没装、回环进程说跑没跑、清单给最新版本。
/// 只看「进程还活着」会把「已卸载但 daemon 残留」误判成已安装，这里不再这么做。
///
/// 分组标题右边的「有更新」来自每张卡片回调上来的状态，不再另拉一遍 dpkg。
class _HostPackagesSection extends ConsumerStatefulWidget {
  const _HostPackagesSection();

  @override
  ConsumerState<_HostPackagesSection> createState() => _HostPackagesSectionState();
}

class _HostPackagesSectionState extends ConsumerState<_HostPackagesSection> {
  final Map<String, HostPackageState> _states = <String, HostPackageState>{};

  void _remember(String id, HostPackageState state) {
    if (!mounted) return;
    final previous = _states[id];
    if (previous != null &&
        previous.status == state.status &&
        previous.installedVersion == state.installedVersion &&
        previous.runningVersion == state.runningVersion) {
      return;
    }
    setState(() => _states[id] = state);
  }

  String? _installedDshVersion(List<PluginBundle>? bundles, HostPackage package) {
    for (final bundle in bundles ?? const <PluginBundle>[]) {
      if (bundle.name == package.package && bundle.installed) return bundle.version;
    }
    return null;
  }

  bool _dshOutdated(List<PluginBundle>? bundles, HostPackage package) {
    final installed = _installedDshVersion(bundles, package);
    return installed != null && compareVersions(package.version, installed) > 0;
  }

  @override
  Widget build(BuildContext context) {
    final catalog = ref.watch(hostPackagesProvider);
    final packages = catalog.value?.packages ?? const <HostPackage>[];
    if (packages.isEmpty) return const SizedBox.shrink();
    // 清单来自包内副本时说明五个源都没拉到：卡片照常显示，但要标出来，
    // 免得用户以为是 release 上的最新版本。
    final offline = catalog.value?.source == 'asset';
    final bundles = ref.watch(installedPluginsProvider.select((s) => s.value));
    final hasUpdate = packages.any((package) {
      if (package.kind == HostPackageKind.dsh) return _dshOutdated(bundles, package);
      return _states[package.id]?.status == HostPackageStatus.outdated;
    });
    final accent = Theme.of(context).colorScheme.primary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text('破小鸭', style: groupTitleStyle(context)),
                ),
              ),
              if (hasUpdate)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(shape: BoxShape.circle, color: accent),
                    ),
                    const SizedBox(width: 6),
                    Text('有更新', style: Theme.of(context).textTheme.labelSmall?.copyWith(color: accent)),
                  ],
                ),
            ],
          ),
        ),
        for (final package in packages)
          _HostPackageCard(
            key: ValueKey(package.id),
            package: package,
            offline: offline,
            dshInstalledVersion: _installedDshVersion(bundles, package),
            onState: (state) => _remember(package.id, state),
          ),
      ],
    );
  }
}

class _HostPackageCard extends StatefulWidget {
  const _HostPackageCard({
    super.key,
    required this.package,
    this.offline = false,
    this.dshInstalledVersion,
    this.onState,
  });

  final HostPackage package;

  /// `type: dsh` 时已装的 npm 版本；由分组统一读取，卡片只负责显示。
  final String? dshInstalledVersion;

  /// 清单来自包内副本（远端五个源都没拉到）。
  final bool offline;

  /// 状态变化时回调给分组，用来点亮标题右边的「有更新」。
  final ValueChanged<HostPackageState>? onState;

  @override
  State<_HostPackageCard> createState() => _HostPackageCardState();
}

class _HostPackageCardState extends State<_HostPackageCard> with WidgetsBindingObserver {
  HostPackageState _state = const HostPackageState();
  final DpkgStatusReader _dpkg = DpkgStatusReader();
  bool _busy = false;
  bool _waiting = false;
  Timer? _watcher;

  /// 正在试的下载源，形如 `ghfast.top（2/5）`；直连失败时用户能看到它在换源。
  String? _source;

  /// 页面在后台时不探活：每 5 秒一次 dpkg 读 + TCP 连接，切走了还跑就是白耗电。
  bool _paused = false;

  @override
  void initState() {
    super.initState();
    // dsh / link 条目没有 dpkg 包、也没有本地端口，不跑 deb 的状态机。
    if (widget.package.kind != HostPackageKind.deb) return;
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    // Sileo 可能在本页已经打开时装完，也可能在别处卸载；两种情况都要能反映到卡片上。
    _watcher = Timer.periodic(const Duration(seconds: 5), (_) => unawaited(_tick()));
  }

  /// 只在页面前台可见时轮询：被 push 盖住（路由不再是 current）或 App 退到后台都跳过。
  Future<void> _tick() async {
    if (_paused || !mounted) return;
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    await _refresh();
  }

  @override
  void dispose() {
    _watcher?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _paused = state != AppLifecycleState.resumed;
    if (!_paused) unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final installed = await _dpkg.read();
    final running = await probeHelperVersion(host: widget.package.host, port: widget.package.port);
    if (!mounted) return;
    final next = resolveHostPackageState(widget.package, installed: installed, runningVersion: running);
    final changed = next.status != _state.status ||
        next.installedVersion != _state.installedVersion ||
        next.runningVersion != _state.runningVersion;
    if (!changed) return;
    setState(() {
      _state = next;
      if (next.isInstalled) _waiting = false;
    });
    widget.onState?.call(next);
  }

  /// 直链优先，连不上 / 超时才换加速代理（顺序见 [githubProxyPrefixes]）。
  /// 不内置 deb：版本永远以 release 上的那一份为准。
  Future<Uint8List> _download() => fetchHostPackage(
    widget.package,
    onAttempt: (index, total, url) {
      if (!mounted) return;
      final host = Uri.tryParse(url)?.host ?? url;
      setState(() => _source = '$host（$index/$total）');
    },
  );

  Future<void> _get() async {
    if (_busy || _waiting || _state.status == HostPackageStatus.installed) return;
    setState(() => _busy = true);
    try {
      final bytes = await _download();
      // 文件名带版本：Sileo 按文件名缓存，同名会让它拿旧包当新包。
      final file = File('${Directory.systemTemp.path}/${widget.package.id}_${widget.package.version}.deb');
      await _removeStaleDownloads();
      await file.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          // 不写 mimeType：分享面板才会解析 .deb 的 UTI，交给 Sileo/Filza。
          files: [XFile(file.path)],
          text: '${widget.package.label}：用 Sileo 或 Filza 安装。',
        ),
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _waiting = true;
        _source = null;
      });
      unawaited(_pollUntilInstalled());
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _source = null;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger?.showSnackBar(
        SnackBar(
          content: Text('$error'),
          duration: const Duration(seconds: 8),
          // Dismiss on its own: a notice with an action otherwise stays until
          // the action is used (see test/common/brief_notice_test.dart).
          persist: false,
          action: SnackBarAction(
            label: '打开发布页',
            onPressed: () => unawaited(launchUrl(Uri.parse(widget.package.url), mode: LaunchMode.externalApplication)),
          ),
        ),
      );
    }
  }

  /// 旧版本的 .deb 留在临时目录里没人清，装一次攒一个；写新包前先删掉同 id 的。
  Future<void> _removeStaleDownloads() async {
    try {
      await for (final entity in Directory.systemTemp.list(followLinks: false)) {
        final name = entity.path.split('/').last;
        if (!name.startsWith('${widget.package.id}_') || !name.endsWith('.deb')) continue;
        try {
          await entity.delete();
        } catch (_) {
          // 被 Sileo 占着就下次再删。
        }
      }
    } catch (_) {
      // 临时目录不可读：不清理也不影响这次安装。
    }
  }

  Future<void> _pollUntilInstalled() async {
    // RootHide 转换 arm64→arm64e 可能 2-3 分钟；以 dpkg 版本为准，最多等 10 分钟。
    for (var i = 0; i < 600; i += 1) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return;
      await _refresh();
      if (_state.isInstalled) return;
    }
    if (mounted) setState(() => _waiting = false);
  }

  String get _statusLine => switch (_state.status) {
    HostPackageStatus.installed => '已安装 ${_state.installedVersion}',
    HostPackageStatus.outdated => '已装 ${_state.installedVersion}，最新 ${widget.package.version}',
    HostPackageStatus.orphaned => '包已卸载，但 helper 进程还在跑（${_state.runningVersion}）',
    HostPackageStatus.notInstalled => '未安装',
    HostPackageStatus.unknown => '状态待确认，点卡片看说明',
  };

  void _guide() {
    final package = widget.package;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 4, 22, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(package.label, style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 6),
              Text(
                package.kind == HostPackageKind.deb
                    ? _statusLine
                    : package.kind == HostPackageKind.dsh
                    ? 'DSH 插件 · 由主机安装'
                    : '外部链接 · 不负责安装',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              for (var i = 0; i < package.guide.length; i += 1)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text('${i + 1}. ${package.guide[i]}'),
                ),
              const SizedBox(height: 10),
              Text(
                'root 包是独立的 LaunchDaemon，必须由 Sileo/Filza 安装一次；App 不能静默写 /Library/LaunchDaemons。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _installDsh(String? installedVersion) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await runPluginInstall(
        context,
        PluginInstallRequest(
          name: widget.package.package,
          spec: '${widget.package.package}@${widget.package.version}',
          title: widget.package.label,
          replaceInstalled: installedVersion != null,
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// `type: "dsh"`：npm 插件，交给主机的 installBundle，不经过 Sileo。
  Widget _dshCard(BuildContext context) {
    final package = widget.package;
    final installed = widget.dshInstalledVersion;
    final update = installed != null && compareVersions(package.version, installed) > 0;
    final label = installed == null ? '安装' : (update ? '更新' : '已安装');
    final subtitle = installed == null
        ? package.subtitle
        : update
        ? '${package.subtitle} · 已装 $installed，最新 ${package.version}'
        : '${package.subtitle} · 版本 $installed';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Material(
        color: DshSurfaces.of(context).card.fill,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusLg),
        child: ListPageRow(
          leading: PluginAvatar(name: package.id, title: package.title, size: 40),
          leadingWidth: 40,
          title: package.label,
          titleStyle: pluginRowTitle(context),
          badge: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final badge in package.badges) PluginBadge(badge.label, tone: _badgeTone(badge.tone)),
              if (installed != null && !update) const PluginBadge('已安装', tone: PluginBadgeTone.official),
              if (update) const PluginBadge('可更新', tone: PluginBadgeTone.warning),
            ],
          ),
          subtitle: subtitle,
          subtitleMaxLines: 2,
          trailing: _HelperButton(
            label: label,
            busy: _busy,
            installed: installed != null && !update,
            onPressed: installed != null && !update ? null : () => unawaited(_installDsh(installed)),
          ),
          onTap: _guide,
        ),
      ),
    );
  }

  /// `type: "link"`：只有官网或仓库，点开浏览器。
  Widget _linkCard(BuildContext context) {
    final package = widget.package;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Material(
        color: DshSurfaces.of(context).card.fill,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusLg),
        child: ListPageRow(
          leading: PluginAvatar(name: package.id, title: package.title, size: 40),
          leadingWidth: 40,
          title: package.label,
          titleStyle: pluginRowTitle(context),
          badge: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final badge in package.badges) PluginBadge(badge.label, tone: _badgeTone(badge.tone)),
              const PluginBadge('外部链接', tone: PluginBadgeTone.neutral),
            ],
          ),
          subtitle: package.subtitle,
          subtitleMaxLines: 2,
          trailing: _HelperButton(
            label: '打开',
            busy: false,
            installed: false,
            onPressed: () => unawaited(launchUrl(Uri.parse(package.url), mode: LaunchMode.externalApplication)),
          ),
          onTap: () => unawaited(launchUrl(Uri.parse(package.url), mode: LaunchMode.externalApplication)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final package = widget.package;
    if (package.kind == HostPackageKind.dsh) return _dshCard(context);
    if (package.kind == HostPackageKind.link) return _linkCard(context);
    final installed = _state.status == HostPackageStatus.installed;
    final outdated = _state.status == HostPackageStatus.outdated;
    final orphaned = _state.status == HostPackageStatus.orphaned;
    final label = installed
        ? '已安装'
        : (_busy ? '下载中' : (_waiting ? '安装中' : (outdated ? '更新' : '获取')));
    final subtitle = switch (_state.status) {
      HostPackageStatus.installed => '${package.subtitle} · 版本 ${_state.installedVersion}',
      HostPackageStatus.outdated => '${package.subtitle} · 已装 ${_state.installedVersion}，最新 ${package.version}',
      HostPackageStatus.orphaned => '${package.subtitle} · 包已卸载，进程残留，建议重启手机',
      _ => _busy && _source != null ? '正在从 $_source 下载' : package.subtitle,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Material(
        color: DshSurfaces.of(context).card.fill,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusLg),
        child: ListPageRow(
          leading: PluginAvatar(name: package.id, title: package.title, size: 40),
          leadingWidth: 40,
          title: package.label,
          titleStyle: pluginRowTitle(context),
          // Flexible so three badges wrap instead of overflowing the row at
          // 360dp with 1.3× text (the golden test checks exactly that).
          badge: Flexible(
            child: Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final badge in package.badges)
                  PluginBadge(badge.label, tone: _badgeTone(badge.tone)),
                if (widget.offline) const PluginBadge('离线清单', tone: PluginBadgeTone.warning),
                if (installed) const PluginBadge('已安装', tone: PluginBadgeTone.official),
                if (outdated) const PluginBadge('可更新', tone: PluginBadgeTone.warning),
                if (orphaned) const PluginBadge('残留进程', tone: PluginBadgeTone.danger),
              ],
            ),
          ),
          subtitle: subtitle,
          subtitleMaxLines: 2,
          trailing: _HelperButton(
            label: label,
            busy: _busy,
            installed: installed,
            onPressed: (installed || _busy || _waiting) ? null : _get,
          ),
          onTap: _guide,
        ),
      ),
    );
  }

  static PluginBadgeTone _badgeTone(String tone) => switch (tone) {
    'danger' => PluginBadgeTone.danger,
    'warning' => PluginBadgeTone.warning,
    'official' => PluginBadgeTone.official,
    'featured' => PluginBadgeTone.featured,
    _ => PluginBadgeTone.neutral,
  };
}

/// The helper card's action button, styled exactly like [PluginInstallButton]
/// so the built-in section and the market rows read as one list.
class _HelperButton extends StatelessWidget {
  const _HelperButton({required this.label, required this.busy, required this.installed, this.onPressed});

  final String label;
  final bool busy;
  final bool installed;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final track = dark ? Colors.white.withValues(alpha: 0.09) : scheme.onSurface.withValues(alpha: 0.06);
    final fg = installed ? colors.textTertiary : scheme.primary;
    return FilledButton.tonal(
      style: FilledButton.styleFrom(
        backgroundColor: installed ? Colors.transparent : track,
        foregroundColor: fg,
        minimumSize: const Size(68, 30),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        shape: const StadiumBorder(),
        elevation: 0,
        textStyle: theme.textTheme.labelLarge?.copyWith(fontSize: 13.5),
      ),
      onPressed: onPressed,
      child: AnimatedSwitcher(
        duration: AppMotion.of(context, AppMotion.quick),
        child: Row(
          key: ValueKey(label),
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy) ...[
              SizedBox.square(
                dimension: 12,
                child: CircularProgressIndicator(strokeWidth: 1.8, strokeCap: StrokeCap.round, color: fg),
              ),
              const SizedBox(width: 6),
            ],
            Text(label),
          ],
        ),
      ),
    );
  }
}
