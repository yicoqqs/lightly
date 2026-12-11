import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bookmark_store.dart';
import 'browser_list_search.dart';
import 'desktop_paths.dart';
import 'native_dialog.dart';

typedef BrowserVisit = ({String url, String title, DateTime time});

class BrowserHistory extends ChangeNotifier {
  BrowserHistory({File? file}) : _file = file;

  static final shared = BrowserHistory(file: _profileFile());

  final File? _file;
  List<BrowserVisit>? _visits;

  static File? _profileFile() {
    final local = desktopDataPath;
    return local == null
        ? null
        : File('$local/browser-history.json');
  }

  List<BrowserVisit> get visits => _visits ??= List.unmodifiable(_read());

  List<BrowserVisit> _read() {
    final file = _file;
    if (file == null) return [...?_visits];
    if (!file.existsSync()) return [];
    final records = jsonDecode(file.readAsStringSync()) as List;
    return [
      for (final item in records)
        (
          url: item['url'] as String,
          title: item['title'] as String,
          time: DateTime.parse(item['time'] as String).toLocal(),
        ),
    ];
  }

  void refresh() {
    _publish(_read());
  }

  void _publish(List<BrowserVisit> latest) {
    if (listEquals(_visits, latest)) return;
    _visits = List.unmodifiable(latest);
    notifyListeners();
  }

  Future<void> record(BrowserVisit visit) async {
    _update((latest) {
      latest.insert(0, visit);
      if (latest.length > 5000) latest.removeLast();
      return true;
    });
  }

  Future<void> updateTitle(BrowserVisit visit, String title) async {
    _update((latest) {
      final index = latest.indexWhere((record) => _sameVisit(record, visit));
      if (index == -1 || latest[index].title == title) return false;
      latest[index] = (url: visit.url, title: title, time: latest[index].time);
      return true;
    });
  }

  bool _sameVisit(BrowserVisit a, BrowserVisit b) =>
      a.url == b.url && a.time.isAtSameMomentAs(b.time);

  Future<BrowserVisit?> remove(BrowserVisit visit) async {
    BrowserVisit? removed;
    _update((latest) {
      final index = latest.indexWhere((record) => _sameVisit(record, visit));
      if (index == -1) return false;
      removed = latest.removeAt(index);
      return true;
    });
    return removed;
  }

  Future<void> restore(BrowserVisit visit) async {
    _update((latest) {
      if (latest.any((record) => _sameVisit(record, visit))) return false;
      final index = latest.indexWhere(
        (record) => record.time.isBefore(visit.time),
      );
      latest.insert(index == -1 ? latest.length : index, visit);
      if (latest.length > 5000) latest.removeLast();
      return true;
    });
  }

  Future<void> clear({Duration? range}) async {
    final cutoff = range == null ? null : DateTime.now().subtract(range);
    _update((latest) {
      final before = latest.length;
      latest.removeWhere(
        (visit) => cutoff == null || !visit.time.isBefore(cutoff),
      );
      return before != latest.length;
    });
  }

  void _update(bool Function(List<BrowserVisit>) mutate) {
    final file = _file;
    final latest = withProfileFileWriteLock(file, () {
      final latest = _read();
      if (mutate(latest) && file != null) _save(file, latest);
      return latest;
    });
    _publish(latest);
  }

  void _save(File file, List<BrowserVisit> latest) {
    final snapshot = jsonEncode([
      for (final visit in latest)
        {
          'url': visit.url,
          'title': visit.title,
          'time': visit.time.toUtc().toIso8601String(),
        },
    ]);
    final temporary = File('${file.path}.tmp');
    temporary.writeAsStringSync(snapshot, flush: true);
    temporary.renameSync(file.path);
  }
}

class BrowserHistoryPage extends StatefulWidget {
  const BrowserHistoryPage({
    super.key,
    required this.history,
    required this.onOpen,
    required this.searchFocus,
    required this.searchController,
  });
  final BrowserHistory history;
  final ValueChanged<String> onOpen;
  final FocusNode searchFocus;
  final TextEditingController searchController;

  @override
  State<BrowserHistoryPage> createState() => _BrowserHistoryPageState();
}

enum _HistoryDateFilter { all, today, week, custom }

class _BrowserHistoryPageState extends State<BrowserHistoryPage> {
  var query = '';
  var _dateFilter = _HistoryDateFilter.all;
  DateTimeRange? _customDates;

  final _scroll = ScrollController(keepScrollOffset: false);
  final _firstResultFocus = FocusNode();

  @override
  void dispose() {
    _scroll.dispose();
    _firstResultFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: widget.history, builder: _buildHistory);

  Future<void> _removeVisit(BrowserVisit visit) async {
    final history = widget.history;
    final messenger = ScaffoldMessenger.of(context);
    void showSaveError() {
      if (!messenger.mounted) return;
      messenger.showSnackBar(const SnackBar(content: Text('无法保存浏览历史')));
    }

    try {
      final removed = await history.remove(visit);
      if (removed == null || !mounted || !messenger.mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: const Text('已删除一条浏览记录'),
          action: SnackBarAction(
            label: '撤销',
            onPressed: () async {
              try {
                await history.restore(removed);
              } on FileSystemException {
                showSaveError();
              }
            },
          ),
        ),
      );
    } on FileSystemException {
      showSaveError();
    }
  }

  Future<void> _selectDateFilter(_HistoryDateFilter filter) async {
    if (filter == _HistoryDateFilter.custom) {
      final today = DateUtils.dateOnly(DateTime.now());
      var firstDate = DateTime(today.year - 1, today.month, today.day);
      for (final visit in widget.history.visits) {
        final day = DateUtils.dateOnly(visit.time);
        if (day.isBefore(firstDate)) firstDate = day;
      }
      final customDates = _customDates;
      if (customDates != null && customDates.start.isBefore(firstDate)) {
        firstDate = customDates.start;
      }
      final selected = await showDateRangePicker(
        context: context,
        firstDate: firstDate,
        lastDate: today,
        initialDateRange: customDates != null && !customDates.end.isAfter(today)
            ? customDates
            : null,
        helpText: '选择浏览历史日期',
        cancelText: '取消',
        saveText: '应用',
      );
      if (!mounted || selected == null) return;
      setState(() {
        _customDates = selected;
        _dateFilter = filter;
      });
      return;
    }
    setState(() => _dateFilter = filter);
  }

  Widget _buildHistory(BuildContext context, Widget? child) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final history = widget.history;
    final terms = browserSearchTerms(query);
    final dates = MaterialLocalizations.of(context);
    final today = DateUtils.dateOnly(DateTime.now());
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    String dayLabel(DateTime day) {
      if (day == today) return '今天';
      if (day == yesterday) return '昨天';
      return day.year == today.year
          ? dates.formatMediumDate(day)
          : dates.formatShortDate(day);
    }

    final firstDay = switch (_dateFilter) {
      _HistoryDateFilter.all => null,
      _HistoryDateFilter.today => today,
      _HistoryDateFilter.week => DateTime(
        today.year,
        today.month,
        today.day - 6,
      ),
      _HistoryDateFilter.custom => _customDates!.start,
    };
    final lastDay = _dateFilter == _HistoryDateFilter.custom
        ? _customDates!.end
        : today;
    final isFiltered = query.isNotEmpty || firstDay != null;
    final dateLabel = switch (_dateFilter) {
      _HistoryDateFilter.all => '全部时间',
      _HistoryDateFilter.today => '今天',
      _HistoryDateFilter.week => '最近 7 天',
      _HistoryDateFilter.custom =>
        '${dates.formatShortDate(firstDay!)} – ${dates.formatShortDate(lastDay)}',
    };

    final visits = history.visits.where((visit) {
      final day = DateUtils.dateOnly(visit.time);
      if (firstDay != null &&
          (day.isBefore(firstDay) || day.isAfter(lastDay))) {
        return false;
      }
      if (terms.isEmpty) return true;
      final isoDate = day.toIso8601String().split('T').first;
      final monthDay = '${day.month}月${day.day}日';
      return matchesBrowserSearch(
        terms,
        '${visit.title} ${dayLabel(day)} $isoDate ${day.year}年$monthDay',
        visit.url,
      );
    }).toList();
    final groupStarts = <int>[];
    DateTime? previousDay;
    for (var index = 0; index < visits.length; index++) {
      final day = DateUtils.dateOnly(visits[index].time);
      if (day != previousDay) groupStarts.add(index);
      previousDay = day;
    }
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        children: [
          BrowserListSearch(
            controller: widget.searchController,
            focusNode: widget.searchFocus,
            onOpenFirst: () {
              if (visits.isNotEmpty) widget.onOpen(visits.first.url);
            },
            onMove: (direction) {
              if (direction < 0 || !_scroll.hasClients) return;
              if (_scroll.offset == 0 && _firstResultFocus.context != null) {
                _firstResultFocus.requestFocus();
                return;
              }
              _scroll.jumpTo(0);
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _firstResultFocus.context != null) {
                  _firstResultFocus.requestFocus();
                }
              });
              WidgetsBinding.instance.ensureVisualUpdate();
            },
            hint: '搜索标题、网址或日期',
            onChanged: (value) =>
                setState(() => query = value.trim().toLowerCase()),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                PopupMenuButton<_HistoryDateFilter>(
                  tooltip: '筛选日期',
                  initialValue: _dateFilter,
                  onSelected: _selectDateFilter,
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: _HistoryDateFilter.all,
                      child: Text('全部时间'),
                    ),
                    PopupMenuItem(
                      value: _HistoryDateFilter.today,
                      child: Text('今天'),
                    ),
                    PopupMenuItem(
                      value: _HistoryDateFilter.week,
                      child: Text('最近 7 天'),
                    ),
                    PopupMenuItem(
                      value: _HistoryDateFilter.custom,
                      child: Text('自定义日期…'),
                    ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.calendar_today_outlined, size: 16),
                        const SizedBox(width: 6),
                        Text(dateLabel, style: theme.textTheme.labelMedium),
                        const Icon(Icons.arrow_drop_down, size: 18),
                      ],
                    ),
                  ),
                ),
                if (isFiltered)
                  Expanded(
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        '找到 ${visits.length} 条记录',
                        textAlign: TextAlign.end,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: visits.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isFiltered ? Icons.search_off : Icons.history,
                          size: 36,
                          color: colors.onSurfaceVariant,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          isFiltered ? '没有匹配的记录' : '还没有浏览记录',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  )
                : ScrollConfiguration(
                    behavior: ScrollConfiguration.of(
                      context,
                    ).copyWith(scrollbars: false),
                    child: Scrollbar(
                      controller: _scroll,
                      thumbVisibility: true,
                      child: CustomScrollView(
                        key: ValueKey((query, _dateFilter, firstDay, lastDay)),
                        controller: _scroll,
                        slivers: [
                          for (
                            var group = 0;
                            group < groupStarts.length;
                            group++
                          )
                            _dayGroup(
                              context,
                              dayLabel(
                                DateUtils.dateOnly(
                                  visits[groupStarts[group]].time,
                                ),
                              ),
                              visits,
                              groupStarts[group],
                              group + 1 < groupStarts.length
                                  ? groupStarts[group + 1]
                                  : visits.length,
                            ),
                          const SliverToBoxAdapter(child: SizedBox(height: 12)),
                        ],
                      ),
                    ),
                  ),
          ),
          PopupMenuButton<int>(
            enabled: history.visits.isNotEmpty,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.delete_sweep_outlined,
                    size: 18,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '清除浏览历史',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: history.visits.isEmpty
                          ? theme.disabledColor
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 1, child: Text('最近 1 小时')),
              PopupMenuItem(value: 24, child: Text('最近 24 小时')),
              PopupMenuItem(value: 168, child: Text('最近 7 天')),
              PopupMenuItem(value: 0, child: Text('全部历史')),
            ],
            onSelected: (hours) async {
              final confirmed = await showAppDialog<bool>(
                context: context,
                useRootNavigator: false,
                builder: (dialogContext) => WindowAlertDialog(
                  title: const Text('清除浏览历史？'),
                  content: Text(
                    hours == 0
                        ? '将删除全部浏览历史。'
                        : '将删除最近 ${hours == 168 ? '7 天' : '$hours 小时'}的浏览历史。',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext, false),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(dialogContext, true),
                      child: const Text('清除'),
                    ),
                  ],
                ),
              );
              if (confirmed != true || !context.mounted) return;
              try {
                await history.clear(
                  range: hours == 0 ? null : Duration(hours: hours),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context).clearSnackBars();
                }
              } on FileSystemException {
                if (context.mounted) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(const SnackBar(content: Text('无法保存浏览历史')));
                }
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _dayGroup(
    BuildContext context,
    String label,
    List<BrowserVisit> visits,
    int start,
    int end,
  ) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return SliverPadding(
      padding: const EdgeInsets.only(right: 12),
      sliver: SliverMainAxisGroup(
        slivers: [
          PinnedHeaderSliver(
            child: ColoredBox(
              color: theme.scaffoldBackgroundColor,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(4, 10, 4, 8),
                child: Semantics(
                  header: true,
                  child: Text.rich(
                    TextSpan(
                      text: label,
                      children: [
                        TextSpan(
                          text: ' · ${end - start} 条',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ),
          ),
          SliverList.builder(
            itemCount: end - start,
            itemBuilder: (context, index) => _visitRow(
              context,
              visits[start + index],
              startsDay: index == 0,
              endsDay: start + index == end - 1,
              isFirstResult: start + index == 0,
            ),
          ),
        ],
      ),
    );
  }

  Widget _visitRow(
    BuildContext context,
    BrowserVisit visit, {
    required bool startsDay,
    required bool endsDay,
    required bool isFirstResult,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final host = Uri.tryParse(visit.url)?.host ?? '';
    final location = host.isEmpty ? visit.url : host;
    final time = MaterialLocalizations.of(
      context,
    ).formatTimeOfDay(TimeOfDay.fromDateTime(visit.time));
    final title = visit.title.trim().isEmpty ? location : visit.title;
    const corner = Radius.circular(12);
    return Column(
      children: [
        Material(
          color: colors.surfaceContainerLow,
          borderRadius: BorderRadius.vertical(
            top: startsDay ? corner : Radius.zero,
            bottom: endsDay ? corner : Radius.zero,
          ),
          clipBehavior: Clip.antiAlias,
          child: GestureDetector(
            onTertiaryTapUp: (_) => widget.onOpen(visit.url),
            child: _HistoryActionVisibility(
              builder: (context, showActions) => ListTile(
                dense: true,
                minVerticalPadding: 6,
                horizontalTitleGap: 10,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                focusNode: isFirstResult ? _firstResultFocus : null,
                leading: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: colors.secondaryContainer,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Icon(
                    Icons.language,
                    size: 18,
                    color: colors.onSecondaryContainer,
                  ),
                ),
                title: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Tooltip(
                  message: visit.url,
                  child: Text(
                    location,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ),
                onTap: () => widget.onOpen(visit.url),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      time,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Opacity(
                      opacity: showActions ? 1 : 0,
                      child: IgnorePointer(
                        ignoring: !showActions,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: '复制网址',
                              icon: const Icon(Icons.copy_outlined, size: 18),
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: visit.url),
                                );
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(content: Text('已复制网址')),
                                  );
                                }
                              },
                            ),
                            IconButton(
                              tooltip: '删除此记录',
                              icon: const Icon(Icons.delete_outline, size: 18),
                              onPressed: () => _removeVisit(visit),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (!endsDay)
          Divider(
            height: 1,
            indent: 52,
            endIndent: 12,
            color: colors.outlineVariant,
          ),
      ],
    );
  }
}

class _HistoryActionVisibility extends StatefulWidget {
  const _HistoryActionVisibility({required this.builder});

  final Widget Function(BuildContext context, bool showActions) builder;

  @override
  State<_HistoryActionVisibility> createState() =>
      _HistoryActionVisibilityState();
}

class _HistoryActionVisibilityState extends State<_HistoryActionVisibility> {
  bool _hovering = false;
  bool _hasFocus = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hovering = true),
    onExit: (_) => setState(() => _hovering = false),
    child: Focus(
      canRequestFocus: false,
      onFocusChange: (focused) => setState(() => _hasFocus = focused),
      child: widget.builder(context, _hovering || _hasFocus),
    ),
  );
}
