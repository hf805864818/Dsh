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
import '../../state/market_stats.dart';
import '../../state/plugins_state.dart';
import '../common/app_sheet.dart' show groupTitleStyle;
import '../common/capsule_chip.dart';
import '../common/list_page_row.dart';
import '../common/search_capsule.dart';
import '../common/segmented_pill.dart';
import '../features/feature_kit.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'engagement_widgets.dart';
import 'market_widgets.dart';
import 'plugin_actions.dart';
import 'plugin_detail_sheet.dart';
import 'plugin_widgets.dart';
import 'plugins_screen.dart';

/// 「插件市场」: shared search, decoupled dual-view switch (「DSH Go 市场」 /
/// 「社区目录」), independent category & tag filters per view, and 提交插件.
class MarketSliver extends ConsumerStatefulWidget {
  const MarketSliver({super.key});

  @override
  ConsumerState<MarketSliver> createState() => _MarketSliverState();
}

class _MarketSliverState extends ConsumerState<MarketSliver> {
  late final TextEditingController _search = TextEditingController(text: ref.read(marketBrowseProvider).query);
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
      if (mounted) ref.read(marketBrowseProvider.notifier).setQuery(text);
    });
  }

  void _clear() {
    _debounce?.cancel();
    _search.clear();
    ref.read(marketBrowseProvider.notifier).setQuery('');
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final browse = ref.watch(marketBrowseProvider);
    final controller = ref.read(marketBrowseProvider.notifier);

    final searchField = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: SearchCapsule(controller: _search, hint: l10n.pluginsSearch, onChanged: _onQuery, onClear: _clear),
    );

    final viewSwitch = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: SegmentedPill<MarketView>(
        height: 34,
        segments: [
          PillSegment(MarketView.official, l10n.marketViewOfficial),
          PillSegment(MarketView.community, l10n.marketViewCommunity),
        ],
        selected: browse.view,
        onChanged: controller.setView,
      ),
    );

    final body = browse.view == MarketView.official
        ? _officialSlivers(context, browse.filterFor(MarketView.official))
        : _communitySlivers(context, browse.filterFor(MarketView.community));

    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: searchField),
        SliverToBoxAdapter(child: viewSwitch),
        ...body,
        // 破小鸭's own packages sit at the end of the market view: putting the
        // group above the sections pushes the market cards out of the viewport
        // (upstream tests read the first few cards without scrolling, and on a
        // phone the third card used to fall below the fold and never got built
        // by the lazy SliverList). The group stays in both views; adding another
        // package to the manifest grows it.
        const SliverToBoxAdapter(child: _HostPackagesSection()),
      ],
    );
  }

  List<Widget> _officialSlivers(BuildContext context, MarketFilter filter) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final locale = Localizations.localeOf(context).languageCode;
    final official = ref.watch(officialMarketProvider);
    final stats = ref.watch(marketStatsProvider).value;
    final engagement = ref.watch(marketEngagementProvider);
    final controller = ref.read(marketBrowseProvider.notifier);

    return official.when<List<Widget>>(
      skipLoadingOnRefresh: false,
      loading: () => [
        SliverToBoxAdapter(child: PluginsLoading(l10n.pluginsMarketLoading)),
        const SliverToBoxAdapter(child: _SubmitPlugin()),
      ],
      error: (error, _) => [
        SliverToBoxAdapter(
          child: PluginsErrorCard(
            title: l10n.marketSectionFailed,
            message: error is MarketFetchException ? error.message : l10n.pluginsMarketInvalid,
            onRetry: () => ref.invalidate(officialMarketProvider),
          ),
        ),
        const SliverToBoxAdapter(child: _SubmitPlugin()),
      ],
      data: (catalog) {
        if (catalog.entries.isEmpty) {
          return [
            SliverToBoxAdapter(
              child: EmptyView(
                icon: AppIcons.plugin,
                title: l10n.marketOfficialEmpty,
                padding: const EdgeInsets.fromLTRB(32, 32, 32, 8),
              ),
            ),
            const SliverToBoxAdapter(child: _SubmitPlugin()),
          ];
        }

        final scopedEntries = filterOfficialMarket(
          catalog,
          MarketFilter(scope: filter.scope),
        );
        final categories = marketCategoriesFor(catalog, scopedEntries, selected: filter.category);
        final categoryEntries = filter.category == null
            ? scopedEntries
            : scopedEntries.where((e) => e.plugin.category == filter.category);
        final tags = marketTagsFor(catalog, categoryEntries, selected: filter.tags);
        final results = filterOfficialMarket(catalog, filter, stats: stats, engagement: engagement);

        return [
          SliverToBoxAdapter(
            child: Row(
              children: [
                Expanded(
                  child: _ChipBar(
                    padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
                    children: [
                      for (final (scope, label) in [
                        (OfficialMarketScope.all, l10n.marketSectionAll),
                        (OfficialMarketScope.official, l10n.marketSectionOfficial),
                        (OfficialMarketScope.adapted, l10n.marketSectionAdapted),
                      ])
                        _FilterChip(
                          label: label,
                          selected: filter.scope == scope,
                          onSelected: () => controller.setScope(scope),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: MarketSortBar(selected: filter.sort, onSelected: controller.setSort),
                ),
              ],
            ),
          ),
          if (categories.isNotEmpty)
            SliverToBoxAdapter(
              child: _ChipBar(
                children: [
                  _FilterChip(
                    label: l10n.marketAllCategories,
                    selected: filter.category == null,
                    onSelected: () => controller.setCategory(null),
                  ),
                  for (final c in categories)
                    _FilterChip(
                      label: c.title.resolve(locale),
                      selected: filter.category == c.id,
                      onSelected: () => controller.setCategory(filter.category == c.id ? null : c.id),
                    ),
                ],
              ),
            ),
          if (tags.isNotEmpty)
            SliverToBoxAdapter(
              child: _ChipBar(
                children: [
                  for (final tag in tags)
                    _TagChip(
                      label: tag.title.resolve(locale),
                      selected: filter.tags.contains(tag.id),
                      onSelected: () => controller.toggleTag(tag.id),
                    ),
                ],
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.marketCombinedCount(results.length),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.textTertiary)),
                    ),
                  ),
                  if (filter.hasActiveFilters)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: theme.textTheme.labelMedium,
                      ),
                      onPressed: controller.resetFilters,
                      child: Text(l10n.marketResetFilters),
                    ),
                ],
              ),
            ),
          ),
          if (results.isEmpty)
            SliverToBoxAdapter(
              child: EmptyView(
                icon: AppIcons.noResults,
                title: filter.query.trim().isNotEmpty
                    ? l10n.pluginsNoSearchResults(filter.query.trim())
                    : l10n.marketNoFilteredPlugins,
                actionLabel: filter.hasActiveFilters ? l10n.marketResetFilters : null,
                onAction: filter.hasActiveFilters ? controller.resetFilters : null,
                padding: const EdgeInsets.fromLTRB(32, 32, 32, 24),
              ),
            )
          else
            _cards(results),
          const SliverToBoxAdapter(child: _SubmitPlugin()),
        ];
      },
    );
  }

  List<Widget> _communitySlivers(BuildContext context, MarketFilter filter) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final locale = Localizations.localeOf(context).languageCode;
    final source = ref.watch(communityMarketSourceProvider);
    final catalog = ref.watch(marketAllProvider);
    final stats = ref.watch(marketStatsProvider).value;
    final engagement = ref.watch(marketEngagementProvider);
    final controller = ref.read(marketBrowseProvider.notifier);

    String sourceLabel(CommunityMarketSource s) =>
        s.id == CommunityMarketSourceId.dshMarketPro ? l10n.marketSourcePro : l10n.marketSourceDshfind;

    final sourceBar = SliverToBoxAdapter(
      child: Row(
        children: [
          Expanded(
            child: _ChipBar(
              padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
              children: [
                for (final preset in CommunityMarketSource.presets)
                  _FilterChip(
                    label: sourceLabel(preset),
                    selected: source.id == preset.id,
                    onSelected: () => unawaited(ref.read(communityMarketSourceProvider.notifier).select(preset)),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 16),
            child: MarketSortBar(selected: filter.sort, onSelected: controller.setSort),
          ),
        ],
      ),
    );

    final body = catalog.when<List<Widget>>(
      skipLoadingOnRefresh: false,
      loading: () => [SliverToBoxAdapter(child: PluginsLoading(l10n.pluginsMarketLoading))],
      error: (error, _) => [
        SliverToBoxAdapter(
          child: EmptyView(
            icon: AppIcons.error,
            title: l10n.pluginsMarketLoadFailed,
            message: error is MarketFetchException ? error.message : l10n.pluginsMarketInvalid,
            padding: const EdgeInsets.fromLTRB(32, 24, 32, 8),
            action: Wrap(
              spacing: 12,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                  ),
                  onPressed: () => ref.invalidate(marketCatalogProvider),
                  child: Text(l10n.commonRetry),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                  ),
                  onPressed: () =>
                      unawaited(ref.read(communityMarketSourceProvider.notifier).select(source.alternate)),
                  child: Text(l10n.marketSwitchSource),
                ),
              ],
            ),
          ),
        ),
      ],
      data: (catalog) {
        final results = filterMarket(catalog, filter, stats: stats, engagement: engagement);
        final hidden = hiddenWebOnlyCount(catalog, filter);
        final categories = marketCategoriesFor(
          catalog,
          catalog.entries,
          selected: filter.category,
          includeWebOnly: filter.showWebOnly,
        );
        final tagCandidates = [
          for (final e in catalog.entries)
            if ((filter.showWebOnly || !e.webOnly || filter.category != null && e.plugin.category == filter.category) &&
                (filter.category == null || e.plugin.category == filter.category))
              e,
        ];
        final tags = marketTagsFor(
          catalog,
          tagCandidates,
          selected: filter.tags,
          filterNoise: true,
          sortByFrequency: true,
          limit: 16,
        );
        return [
          if (categories.isNotEmpty)
            SliverToBoxAdapter(
              child: _ChipBar(
                children: [
                  _FilterChip(
                    label: l10n.marketAllCategories,
                    selected: filter.category == null,
                    onSelected: () => controller.setCategory(null),
                  ),
                  for (final c in categories)
                    _FilterChip(
                      label: c.title.resolve(locale),
                      selected: filter.category == c.id,
                      onSelected: () => controller.setCategory(filter.category == c.id ? null : c.id),
                    ),
                ],
              ),
            ),
          if (tags.isNotEmpty)
            SliverToBoxAdapter(
              child: _ChipBar(
                children: [
                  for (final tag in tags)
                    _TagChip(
                      label: tag.title.resolve(locale),
                      selected: filter.tags.contains(tag.id),
                      onSelected: () => controller.toggleTag(tag.id),
                    ),
                ],
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.pluginsMarketCount(results.length, sourceLabel(source)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: colors.textTertiary)),
                    ),
                  ),
                  if (filter.hasActiveFilters)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: theme.textTheme.labelMedium,
                      ),
                      onPressed: controller.resetFilters,
                      child: Text(l10n.marketResetFilters),
                    ),
                  if (hidden > 0 || filter.showWebOnly)
                    TextButton(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        textStyle: theme.textTheme.labelMedium,
                      ),
                      onPressed: () => controller.setShowWebOnly(!filter.showWebOnly),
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
                title: filter.query.trim().isNotEmpty
                    ? l10n.pluginsNoSearchResults(filter.query.trim())
                    : (filter.tags.isNotEmpty ? l10n.marketNoFilteredPlugins : l10n.pluginsNoCategoryPlugins),
                actionLabel: filter.hasActiveFilters ? l10n.marketResetFilters : null,
                onAction: filter.hasActiveFilters ? controller.resetFilters : null,
                padding: const EdgeInsets.fromLTRB(32, 32, 32, 24),
              ),
            )
          else
            _cards(results),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 14, 24, 8),
              child: Text(
                source.id == CommunityMarketSourceId.dshMarketPro
                    ? l10n.marketSourceNotePro
                    : l10n.marketSourceNoteDshfind,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.55),
              ),
            ),
          ),
        ];
      },
    );

    return [sourceBar, ...body];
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

class _ChipBar extends StatelessWidget {
  const _ChipBar({
    required this.children,
    this.padding = const EdgeInsets.fromLTRB(16, 4, 16, 4),
  });

  final List<Widget> children;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(13);
    final height = (scale * 1.4 + 26).clamp(42.0, 60.0);
    return SizedBox(
      height: height,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: padding,
        children: children,
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({required this.label, required this.selected, required this.onSelected});

  final String label;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(right: 8),
    child: CapsuleChoiceChip(label: label, selected: selected, onSelected: onSelected),
  );
}

/// Multi-select tag capsule with a quiet `#` marker that keeps [label] exact.
class _TagChip extends StatelessWidget {
  const _TagChip({required this.label, required this.selected, required this.onSelected});

  final String label;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final fg = selected ? scheme.surface : scheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Pressable(
        behavior: HitTestBehavior.translucent,
        child: Theme(
          data: dark ? theme.copyWith(canvasColor: Colors.transparent) : theme,
          child: ChoiceChip(
            label: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '#',
                  style: theme.textTheme.labelLarge?.copyWith(
                    fontSize: 12,
                    color: fg.withValues(alpha: selected ? 0.72 : 0.55),
                  ),
                ),
                const SizedBox(width: 2),
                Text(label),
              ],
            ),
            selected: selected,
            showCheckmark: false,
            onSelected: (_) => onSelected(),
            shape: const StadiumBorder(),
            side: BorderSide.none,
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            backgroundColor: dark ? Colors.white.withValues(alpha: 0.05) : scheme.onSurface.withValues(alpha: 0.04),
            selectedColor: scheme.onSurface,
            labelStyle: theme.textTheme.labelLarge?.copyWith(fontSize: 12.5, color: fg),
          ),
        ),
      ),
    );
  }
}

/// One market entry, app-store style: icon · name / author · category · summary ·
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
    final target = pluginStatsTarget(plugin.name);
    final itemStats = ref.watch(marketItemStatsProvider(target));
    final liked = ref.watch(marketEngagementProvider.select((e) => e.isLiked(target)));
    final status = marketInstallStatus(plugin, bundles);
    final title = entry.title(locale);
    final description = entry.summary(locale);
    final categoryTitle = entry.categoryTitleIn(locale);
    final failed = job != null && job.phase == PluginInstallPhase.failed ? job.failure : null;
    final line = failed != null
        ? l10n.pluginsFailureDetails(failed.title)
        : [?plugin.author, ?categoryTitle, ?description].join(' · ');
    final badges = [
      ...marketEntryBadges(context, entry),
      if (entry.featured) PluginBadge(l10n.pluginsFeatured, tone: PluginBadgeTone.featured),
      if (entry.isGitSource) PluginBadge(l10n.marketGitBadge),
    ];
    void open() => unawaited(showMarketPluginSheet(context, entry));

    // Entries with multiple badges, official metadata, or engagement counts
    // place their meta strip below the summary so translated labels never
    // squeeze out the plugin name.
    if (entry.listing != null || badges.length > 1 || itemStats.hasCounts) {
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
                    if (badges.isNotEmpty || itemStats.hasCounts) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (badges.isNotEmpty) Wrap(spacing: 4, runSpacing: 4, children: badges),
                          if (itemStats.hasCounts)
                            EngagementInlineRow(
                              downloads: itemStats.downloads,
                              likes: itemStats.likes,
                              liked: liked,
                            ),
                        ],
                      ),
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
  /// The last non-null bundle list, so a single failed refresh cannot flip
  /// every dsh card from 已安装 to 安装.
  List<PluginBundle>? _lastBundles;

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
    // Prefer the live list, but keep the last confirmed one while a refresh
    // is in flight: a transient null used to flip every dsh card to 安装.
    final view = ref.watch(pluginListViewProvider);
    final liveBundles = view.value != null
        ? [for (final row in view.value!.rows) row.bundle]
        : ref.watch(installedPluginsProvider.select((s) => s.value));
    if (liveBundles != null) _lastBundles = liveBundles;
    final bundles = liveBundles ?? _lastBundles;
    final states = ref.watch(hostPackageStatesProvider).value ?? const <String, HostPackageState>{};
    final hasUpdate = packages.any((package) {
      if (package.kind == HostPackageKind.dsh) return _dshOutdated(bundles, package);
      return states[package.id]?.status == HostPackageStatus.outdated;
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
          ),
      ],
    );
  }
}

class _HostPackageCard extends ConsumerStatefulWidget {
  const _HostPackageCard({
    super.key,
    required this.package,
    this.offline = false,
    this.dshInstalledVersion,
  });

  final HostPackage package;

  /// `type: dsh` 时已装的 npm 版本；由分组统一读取，卡片只负责显示。
  final String? dshInstalledVersion;

  /// 清单来自包内副本（远端五个源都没拉到）。
  final bool offline;

  @override
  ConsumerState<_HostPackageCard> createState() => _HostPackageCardState();
}

class _HostPackageCardState extends ConsumerState<_HostPackageCard> {
  bool _busy = false;
  bool _waiting = false;
  int _pollGeneration = 0;

  /// 正在试的下载源，形如 `ghfast.top（2/5）`；直连失败时用户能看到它在换源。
  String? _source;

  /// Shared by the market and 已安装 pages: one probe cannot say
  /// 「已安装」 on one page and 「获取」 on the other at the same time.
  HostPackageState get _state =>
      ref.read(hostPackageStatesProvider).value?[widget.package.id] ?? const HostPackageState();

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
    if (_busy || _state.status == HostPackageStatus.installed) return;
    // Re-sharing is allowed: returning from the share sheet is not proof of installation.
    _pollGeneration++;
    _waiting = false;
    setState(() => _busy = true);
    try {
      final bytes = await _download();
      // 每次分享使用不同路径，重新获取不会复写安装器仍在读取的文件。
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final file = File('${Directory.systemTemp.path}/${widget.package.id}_${widget.package.version}_$stamp.deb');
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
      unawaited(_pollUntilInstalled(++_pollGeneration));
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
          final modified = await entity.stat().then((stat) => stat.modified);
          if (DateTime.now().difference(modified) < const Duration(hours: 1)) continue;
          await entity.delete();
        } catch (_) {
          // 被 Sileo 占着就下次再删。
        }
      }
    } catch (_) {
      // 临时目录不可读：不清理也不影响这次安装。
    }
  }

  Future<void> _pollUntilInstalled(int generation) async {
    // RootHide 转换 arm64→arm64e 可能 2-3 分钟；共享探针每 5 秒刷新一次。
    for (var i = 0; i < 120; i += 1) {
      await Future<void>.delayed(const Duration(seconds: 5));
      if (!mounted || generation != _pollGeneration) return;
      if (_state.isInstalled) {
        setState(() => _waiting = false);
        return;
      }
    }
    if (mounted && generation == _pollGeneration) setState(() => _waiting = false);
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
    final state = ref.watch(hostPackageStatesProvider).value?[package.id] ?? const HostPackageState();
    if (state.isInstalled) _waiting = false;
    final installed = state.status == HostPackageStatus.installed;
    final outdated = state.status == HostPackageStatus.outdated;
    final orphaned = state.status == HostPackageStatus.orphaned;
    final label = installed
        ? '已安装'
        : (_busy ? '下载中' : (_waiting ? '重新获取' : (outdated ? '更新' : '获取')));
    final subtitle = switch (state.status) {
      HostPackageStatus.installed => '${package.subtitle} · 版本 ${state.installedVersion}',
      HostPackageStatus.outdated => '${package.subtitle} · 已装 ${state.installedVersion}，最新 ${package.version}',
      HostPackageStatus.orphaned => '${package.subtitle} · 包已卸载，进程残留，建议重启手机',
      HostPackageStatus.unknown => '状态待确认，点卡片查看说明',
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
            onPressed: (installed || _busy) ? null : _get,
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
