import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:share_plus/share_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';
import '../../state/plugins_state.dart';
import '../common/app_sheet.dart' show groupTitleStyle;
import '../common/capsule_chip.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../features/feature_kit.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'market_widgets.dart';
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
        const SliverToBoxAdapter(child: _HelperAccessCard()),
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


/// Built-in full-access helper entry. The root daemon is not an npm market
/// package: this card downloads the deb, opens the system share sheet so Sileo
/// or Filza can install it, and then watches for the helper socket.
class _HelperAccessCard extends StatefulWidget {
  const _HelperAccessCard();

  @override
  State<_HelperAccessCard> createState() => _HelperAccessCardState();
}

class _HelperAccessCardState extends State<_HelperAccessCard> with WidgetsBindingObserver {
  /// Shipped inside the IPA, so "获取" works with no network and no release
  /// upload. The URL is only a fallback for builds that dropped the asset.
  static const _debAsset = 'assets/helper/dshgo-helper.deb';
  static const _debUrl =
      'https://github.com/hf805864818/Dsh/releases/download/dshgo-helper-v1/dshgo-helper_1.1.8_iphoneos-arm64.deb';
  bool _installed = false;
  bool _busy = false;
  bool _waiting = false;
  Timer? _watcher;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
    // Sileo can finish installing while this page is already open, and a
    // resume event is not guaranteed. Poll until the socket appears.
    _watcher = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!_installed) unawaited(_refresh());
    });
  }

  @override
  void dispose() {
    _watcher?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<bool> _socketExists() async {
    // RootHide maps "/" to the bootstrap; the helper publishes short
    // rendezvous sockets at the vroot-visible /var/run and /tmp. Those exist
    // only while the daemon runs.
    for (final path in const ['/var/run/dshgo-helper.sock', '/tmp/dshgo-helper.sock']) {
      if (await File(path).exists()) return true;
    }
    // The App sandbox answers EPERM for Unix sockets outside the container on
    // this platform, so the daemon also listens on loopback. A refused TCP
    // connect means "not running", which is the same answer as a missing file.
    try {
      final socket = await Socket.connect(
        '127.0.0.1',
        47921,
        timeout: const Duration(milliseconds: 400),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _refresh() async {
    final installed = await _socketExists();
    if (!mounted) return;
    if (installed) {
      _watcher?.cancel();
      _watcher = null;
    }
    if (installed != _installed || (installed && _waiting)) {
      setState(() {
        _installed = installed;
        if (installed) _waiting = false;
      });
    }
  }

  Future<Uint8List> _helperDeb() async {
    try {
      final data = await rootBundle.load(_debAsset);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } catch (_) {
      // Asset missing from this build: fall back to the release download.
      final response = await http.get(Uri.parse(_debUrl));
      if (response.statusCode != 200) throw Exception('HTTP ${response.statusCode}');
      return response.bodyBytes;
    }
  }

  Future<void> _get() async {
    if (_busy || _installed || _waiting) return;
    setState(() => _busy = true);
    try {
      final bytes = await _helperDeb();
      final file = File('${Directory.systemTemp.path}/dshgo-helper.deb');
      await file.writeAsBytes(bytes, flush: true);
      if (!mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          // No mimeType: the sheet then resolves the .deb uniform type
          // identifier that Sileo/Filza register, instead of a MIME string
          // iOS does not know and silently downgrades to public.data.
          files: [XFile(file.path)],
          text: 'DSH Go 全权限 Helper：用 Sileo 或 Filza 安装。',
        ),
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _waiting = true;
      });
      unawaited(_pollInstalled());
    } catch (error) {
      if (!mounted) return;
      setState(() => _busy = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('下载失败：$error')),
      );
    }
  }

  Future<void> _pollInstalled() async {
    // RootHidePatcher converts the arm64 binary to arm64e during the Sileo
    // install; that can take 2-3 minutes. Keep waiting for ten.
    for (var i = 0; i < 600; i += 1) {
      if (await _socketExists()) {
        if (mounted) {
          setState(() {
            _installed = true;
            _waiting = false;
          });
        }
        return;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (mounted) setState(() => _waiting = false);
  }

  void _guide() {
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
              Text('安装 DSH Go 全权限 Helper', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              const Text('1. 点“获取”，deb 已随 App 内置，直接弹出分享面板。'),
              const Text('2. 在分享面板里选择 Sileo 或 Filza。'),
              const Text('3. RootHide 转换 arm64→arm64e 可能要 2-3 分钟，卡片会显示“安装中”并持续检查。'),
              const SizedBox(height: 10),
              Text(
                'root helper 是独立的 LaunchDaemon，必须由 Sileo/Filza 安装一次；普通插件不能静默写 /Library/LaunchDaemons。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final label = _installed
        ? '已安装'
        : (_busy
            ? '下载中'
            : (_waiting ? '安装中' : '获取'));
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Material(
        color: DshSurfaces.of(context).card.fill,
        clipBehavior: Clip.antiAlias,
        shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusLg),
        child: ListPageRow(
          leading: const PluginAvatar(name: 'dshgo-helper', title: '权', size: 40),
          leadingWidth: 40,
          title: 'DSH Go 全权限 Helper',
          titleStyle: pluginRowTitle(context),
          badge: Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              const PluginBadge('越狱', tone: PluginBadgeTone.danger),
              const PluginBadge('高风险', tone: PluginBadgeTone.warning),
              if (_installed) const PluginBadge('已安装', tone: PluginBadgeTone.official),
            ],
          ),
          subtitle: '独立 root helper · Unix socket · 一次安装',
          subtitleMaxLines: 2,
          trailing: _HelperButton(
            label: label,
            busy: _busy,
            installed: _installed,
            onPressed: (_busy || _installed || _waiting) ? null : _get,
          ),
          onTap: _guide,
        ),
      ),
    );
  }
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
