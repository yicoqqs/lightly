import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bookmark_store.dart';
import 'browser_passwords.dart';
import 'browser_sync.dart';
import 'browser_sync_page.dart';
import 'cast_preferences.dart';

class BrowserPreferences {
  const BrowserPreferences({
    this.homeUrl,
    this.openHomeInNewTabs = false,
    this.recordHistory = true,
    this.autoTranslateHosts = const {},
  });

  final String? homeUrl;
  final bool openHomeInNewTabs;
  final bool recordHistory;
  final Set<String> autoTranslateHosts;

  static Set<String> _translationHosts(Object? value) =>
      value is List ? value.whereType<String>().toSet() : {};

  static String? parseHomeUrl(String input) {
    final value = input.trim();
    if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;
    final uri = Uri.tryParse(value.contains('://') ? value : 'https://$value');
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri.toString();
  }

  static BrowserPreferences load(File? file) {
    if (file == null) return const BrowserPreferences();
    try {
      final data = jsonDecode(file.readAsStringSync());
      if (data is Map<String, dynamic>) {
        final storedUrl = data['homeUrl'];
        final url = storedUrl is String ? parseHomeUrl(storedUrl) : null;
        return BrowserPreferences(
          homeUrl: url,
          openHomeInNewTabs: url != null && data['openHomeInNewTabs'] == true,
          recordHistory: data['recordHistory'] != false,
          autoTranslateHosts: _translationHosts(data['autoTranslateHosts']),
        );
      }
    } on FileSystemException {
      return const BrowserPreferences();
    } on FormatException {
      return const BrowserPreferences();
    }
    return const BrowserPreferences();
  }

  void save(File? file) => _update(file, (data) {
    data.addAll({
      'homeUrl': homeUrl,
      'openHomeInNewTabs': openHomeInNewTabs,
      'recordHistory': recordHistory,
    });
  });

  static void setAutoTranslateHost(File? file, String host, bool enabled) {
    _update(file, (data) {
      final hosts = _translationHosts(data['autoTranslateHosts']);
      if (enabled) {
        hosts.add(host);
      } else {
        hosts.remove(host);
      }
      data['autoTranslateHosts'] = hosts.toList()..sort();
    });
  }

  static void _update(File? file, void Function(Map<String, dynamic>) update) {
    if (file == null) return;
    withProfileFileWriteLock(file, () {
      Map<String, dynamic> previous = {};
      try {
        final data = jsonDecode(file.readAsStringSync());
        if (data is Map<String, dynamic>) previous = data;
      } on PathNotFoundException {
        // First save on this device.
      } on FormatException {
        // Allow the settings page to repair invalid JSON.
      }
      update(previous);
      final temporary = File('${file.path}.$pid.tmp');
      temporary.writeAsStringSync(jsonEncode(previous), flush: true);
      temporary.renameSync(file.path);
    });
  }
}

enum BrowserPrivacyPage {
  clearBrowsingData,
  privacyGuide,
  thirdPartyCookies,
  security,
  siteSettings,
}

typedef _PrivacySetting = ({
  IconData icon,
  String title,
  String description,
  String keywords,
  BrowserPrivacyPage page,
});

enum _CastControl {
  openRemote('投屏成功后自动打开遥控器', CastOption.autoOpenRemote, '跳转 遥控 投屏遥控器'),
  closeWindow(
    '投屏时关闭窗口',
    null,
    '关闭浏览器 退出轻 每次询问 后台继续投屏 停止投屏并退出 系统托盘',
    '后台投屏时，可从系统托盘或重新打开轻找回遥控器。',
  ),
  exitAfterCast('投屏结束后自动退出后台', CastOption.exitAfterCast, '后台运行 系统托盘'),
  preventSleep('投屏期间防止电脑自动休眠', CastOption.preventSleep, '睡眠 防止休眠'),
  startup('启动时检查未结束的投屏', CastOption.checkOnStartup, '重启 继续上次投屏 续投 恢复投屏'),
  speed('自动恢复上次倍速', CastOption.restoreSpeed, '播放速度 续投'),
  volume('自动恢复上次音量', CastOption.restoreVolume, '声音 续投'),
  resolution(
    '默认投屏分辨率',
    CastOption.originalResolution,
    '原分辨率 画质 帧率 兼容模式 720p fps',
    '仅在电脑转码时生效。原分辨率跟随片源帧率，兼容模式为 30 fps。',
  );

  const _CastControl(
    this.title,
    this.option,
    this.keywords, [
    this.description,
  ]);

  final String title;
  final CastOption? option;
  final String keywords;
  final String? description;
}

class BrowserSettingsPage extends StatefulWidget {
  const BrowserSettingsPage({
    super.key,
    required this.preferences,
    required this.onSave,
    required this.onOpenHistory,
    this.onOpenPrivacyPage,
    this.passwordPageRequest = 0,
    this.passwordPageSite,
    this.sync,
    this.castPreferences,
  });

  final BrowserPreferences preferences;
  final bool Function(BrowserPreferences) onSave;
  final VoidCallback onOpenHistory;
  final ValueChanged<BrowserPrivacyPage>? onOpenPrivacyPage;
  final int passwordPageRequest;
  final String? passwordPageSite;
  final BrowserSync? sync;
  final CastPreferences? castPreferences;

  @override
  State<BrowserSettingsPage> createState() => _BrowserSettingsPageState();
}

class _BrowserSettingsPageState extends State<BrowserSettingsPage> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  bool get _searching => _search.text.trim().isNotEmpty;
  late final _home = TextEditingController(text: widget.preferences.homeUrl);
  String? _homeError;
  String? _defaultBrowserError;
  bool _openingDefaultBrowserSettings = false;
  late String _section = widget.passwordPageRequest != 0 ? 'passwords' : 'home';
  late int _seenLocalDataRevision;

  @override
  void initState() {
    super.initState();
    _seenLocalDataRevision = widget.sync?.localDataRevision ?? 0;
    widget.sync?.addListener(_onLocalDataReset);
  }

  void _onLocalDataReset() {
    final revision = widget.sync?.localDataRevision ?? 0;
    if (!mounted || revision == _seenLocalDataRevision) return;
    _seenLocalDataRevision = revision;
    if (_showCast) _castPreferences.reload();
    setState(() {
      _search.clear();
      _home.clear();
      _homeError = null;
    });
  }

  @override
  void didUpdateWidget(covariant BrowserSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sync != widget.sync) {
      oldWidget.sync?.removeListener(_onLocalDataReset);
      widget.sync?.addListener(_onLocalDataReset);
      _seenLocalDataRevision = widget.sync?.localDataRevision ?? 0;
    }
    if (oldWidget.preferences.homeUrl != widget.preferences.homeUrl &&
        _home.text == (oldWidget.preferences.homeUrl ?? '')) {
      _home.text = widget.preferences.homeUrl ?? '';
    }
    if (oldWidget.passwordPageRequest != widget.passwordPageRequest) {
      _search.clear();
      _section = 'passwords';
    }
  }

  @override
  void dispose() {
    widget.sync?.removeListener(_onLocalDataReset);
    _search.dispose();
    _searchFocus.dispose();
    _home.dispose();
    super.dispose();
  }

  void _saveHome() {
    final url = BrowserPreferences.parseHomeUrl(_home.text);
    if (url == null && _home.text.trim().isNotEmpty) {
      setState(() => _homeError = '请输入有效的 HTTP 或 HTTPS 网址');
      return;
    }
    if (widget.onSave(
      BrowserPreferences(
        homeUrl: url,
        openHomeInNewTabs: url != null && widget.preferences.openHomeInNewTabs,
        recordHistory: widget.preferences.recordHistory,
      ),
    )) {
      _home.text = url ?? '';
      setState(() => _homeError = null);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('主页设置已保存')));
    }
  }

  static const _accent = Color(0xff6441aa);
  static const _ink = Color(0xff2f2540);
  static const _muted = Color(0xff625970);
  static const _line = Color(0xffe7e0ed);

  void _selectSection(String section) {
    _searchFocus.unfocus();
    if (section == 'cast') _castPreferences.reload();
    setState(() {
      _search.clear();
      _section = section;
    });
  }

  void _clearSearch() {
    setState(_search.clear);
    _searchFocus.requestFocus();
  }

  Widget _searchBox() {
    final border = OutlineInputBorder(
      borderSide: const BorderSide(color: _line),
      borderRadius: BorderRadius.circular(12),
    );
    return CallbackShortcuts(
      bindings: {
        if (_search.text.isNotEmpty)
          const SingleActivator(LogicalKeyboardKey.escape): _clearSearch,
      },
      child: TextField(
        controller: _search,
        focusNode: _searchFocus,
        onChanged: (_) => setState(() {}),
        textInputAction: TextInputAction.search,
        decoration: InputDecoration(
          hintText: '搜索设置',
          isDense: true,
          filled: true,
          fillColor: Colors.white,
          prefixIcon: const Icon(Icons.search, size: 20, color: _muted),
          prefixIconConstraints: const BoxConstraints(
            minWidth: 40,
            minHeight: 44,
          ),
          suffixIconConstraints: const BoxConstraints(
            minWidth: 40,
            minHeight: 44,
          ),
          suffixIcon: _search.text.isEmpty
              ? null
              : IconButton(
                  tooltip: '清空搜索',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: _clearSearch,
                ),
          enabledBorder: border,
          focusedBorder: border.copyWith(
            borderSide: const BorderSide(color: _accent),
          ),
        ),
      ),
    );
  }

  Future<void> _openDefaultBrowserSettings() async {
    const browser = MethodChannel('clear_download/browser');
    setState(() {
      _openingDefaultBrowserSettings = true;
      _defaultBrowserError = null;
    });
    String? message;
    try {
      await browser.invokeMethod<void>('openDefaultBrowserSettings');
    } on PlatformException catch (error) {
      message = error.code == 'browser_registration_failed'
          ? 'Windows 未能注册「轻」为可选浏览器。'
          : '无法打开 Windows 默认应用设置。';
    } on MissingPluginException {
      message = '无法打开 Windows 默认应用设置。';
    }
    if (mounted) {
      setState(() {
        _openingDefaultBrowserSettings = false;
        _defaultBrowserError = message;
      });
    }
  }

  Widget _card(IconData icon, String title, List<Widget> children) => Container(
    padding: const EdgeInsets.all(20),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: _line),
      borderRadius: BorderRadius.circular(18),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0a342646),
          blurRadius: 12,
          offset: Offset(0, 4),
        ),
      ],
    ),
    child: Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xfff1eafa),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: _accent, size: 19),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    color: _ink,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          ...children,
        ],
      ),
    ),
  );

  Widget _defaultBrowserCard() => _card(Icons.language, '默认浏览器', [
    const Text(
      '在 Windows 默认应用中选择「轻」来打开 HTTP 和 HTTPS 网页链接。',
      style: TextStyle(color: _muted, height: 1.5),
    ),
    const SizedBox(height: 12),
    FilledButton(
      onPressed: _openingDefaultBrowserSettings
          ? null
          : _openDefaultBrowserSettings,
      child: const Text('设为默认浏览器'),
    ),
    if (_defaultBrowserError case final error?) ...[
      const SizedBox(height: 8),
      Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ],
  ]);

  Widget _homeCard(BrowserPreferences preferences) {
    final address = TextField(
      controller: _home,
      keyboardType: TextInputType.url,
      onSubmitted: (_) => _saveHome(),
      decoration: InputDecoration(
        labelText: '主页网址',
        hintText: 'https://example.com',
        errorText: _homeError,
        filled: true,
        fillColor: const Color(0xfffcfafd),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
    final save = FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: _accent,
        minimumSize: const Size(0, 46),
      ),
      onPressed: _saveHome,
      child: const Text('保存主页'),
    );
    return _card(Icons.home_outlined, '主页', [
      const Text(
        '点击主页按钮时打开此网址。启动浏览器和新建标签页时打开下方所选的页面。',
        style: TextStyle(color: _muted, height: 1.5),
      ),
      const SizedBox(height: 14),
      LayoutBuilder(
        builder: (context, constraints) {
          final inline =
              constraints.maxWidth >=
              410 * MediaQuery.textScalerOf(context).scale(1);
          if (inline) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: address),
                const SizedBox(width: 12),
                Padding(padding: const EdgeInsets.only(top: 5), child: save),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [address, const SizedBox(height: 10), save],
          );
        },
      ),
      const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Divider(color: _line),
      ),
      InputDecorator(
        decoration: InputDecoration(
          labelText: '启动浏览器和新标签页',
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<bool>(
            isDense: true,
            isExpanded: true,
            borderRadius: BorderRadius.circular(12),
            value: preferences.openHomeInNewTabs,
            items: const [
              DropdownMenuItem(value: false, child: Text('空白页')),
              DropdownMenuItem(value: true, child: Text('主页')),
            ],
            onChanged: preferences.homeUrl == null
                ? null
                : (value) {
                    if (value == null) return;
                    widget.onSave(
                      BrowserPreferences(
                        homeUrl: preferences.homeUrl,
                        openHomeInNewTabs: value,
                        recordHistory: preferences.recordHistory,
                      ),
                    );
                  },
          ),
        ),
      ),
    ]);
  }

  Widget _activityCard(BrowserPreferences preferences) =>
      _card(Icons.history, '活动', [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('记录浏览历史'),
          subtitle: const Text('关闭后仍可查看已有记录'),
          value: preferences.recordHistory,
          onChanged: (value) => widget.onSave(
            BrowserPreferences(
              homeUrl: preferences.homeUrl,
              openHomeInNewTabs: preferences.openHomeInNewTabs,
              recordHistory: value,
            ),
          ),
        ),
        const Divider(color: _line),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: widget.onOpenHistory,
            icon: const Icon(Icons.arrow_forward, size: 17),
            label: const Text('管理浏览历史'),
          ),
        ),
      ]);

  static const _privacyItems = <_PrivacySetting>[
    (
      icon: Icons.delete_outline,
      title: '删除浏览数据',
      description: '清除浏览历史、Cookie 和网页缓存',
      keywords: '清理浏览数据 清除浏览数据 清空历史记录 删除历史记录 清除缓存',
      page: BrowserPrivacyPage.clearBrowsingData,
    ),
    (
      icon: Icons.rule_outlined,
      title: '隐私保护指南',
      description: '逐步检查隐私和安全设置',
      keywords: '隐私与安全',
      page: BrowserPrivacyPage.privacyGuide,
    ),
    (
      icon: Icons.cookie_outlined,
      title: '第三方 Cookie',
      description: '管理跨网站 Cookie 和例外规则',
      keywords: '阻止第三方Cookie 跨站Cookie 添加例外',
      page: BrowserPrivacyPage.thirdPartyCookies,
    ),
    (
      icon: Icons.lock_outline,
      title: '安全',
      description: '管理 HTTPS 安全连接设置',
      keywords: '始终优先使用HTTPS HTTPS优先 平衡模式 内网',
      page: BrowserPrivacyPage.security,
    ),
    (
      icon: Icons.tune,
      title: '网站设置',
      description: '管理位置、摄像头、麦克风和弹出式窗口等权限',
      keywords: '网站权限 站点权限 麦克风权限 摄像头权限 定位 弹窗',
      page: BrowserPrivacyPage.siteSettings,
    ),
  ];

  Widget _settingsLink(
    IconData icon,
    String title,
    String description,
    VoidCallback open,
  ) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: Icon(icon, color: _accent),
    title: Text(title),
    subtitle: Text(description),
    trailing: const Icon(Icons.chevron_right),
    onTap: open,
  );

  Widget _privacyCard(Iterable<_PrivacySetting> items) =>
      _card(Icons.shield_outlined, '隐私与安全', [
        for (final (index, item) in items.indexed) ...[
          if (index > 0) const Divider(height: 1, color: _line),
          _settingsLink(
            item.icon,
            item.title,
            item.description,
            () => widget.onOpenPrivacyPage!(item.page),
          ),
        ],
      ]);

  bool get _showCast => Platform.isWindows || widget.castPreferences != null;
  CastPreferences get _castPreferences =>
      widget.castPreferences ?? CastPreferences.instance;

  Future<void> _saveCastOption(Future<void> save) async {
    try {
      await save;
    } on FileSystemException {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('未能保存投屏设置，请检查本地数据目录')));
    }
  }

  Widget _castSelection<T>(
    _CastControl control,
    T current,
    Map<T, String> options,
    Future<void> Function(T) save,
  ) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 14),
    child: InputDecorator(
      decoration: InputDecoration(
        labelText: control.title,
        helperText: control.description,
        helperMaxLines: 4,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          isDense: true,
          isExpanded: true,
          borderRadius: BorderRadius.circular(12),
          value: current,
          items: [
            for (final item in options.entries)
              DropdownMenuItem(
                value: item.key,
                child: Text(item.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (value) {
            if (value != null) _saveCastOption(save(value));
          },
        ),
      ),
    ),
  );

  Widget _castControl(_CastControl control) {
    final prefs = _castPreferences;
    final option = control.option;
    if (option == null) {
      return _castSelection(control, prefs.closeBehavior, const {
        CastCloseBehavior.ask: '每次询问',
        CastCloseBehavior.background: '后台继续投屏',
        CastCloseBehavior.exit: '停止投屏并退出',
      }, prefs.setCloseBehavior);
    }
    Future<void> save(bool value) => prefs.setEnabled(option, value);
    if (option == CastOption.originalResolution) {
      return _castSelection(control, prefs.originalResolution, const {
        true: '原分辨率',
        false: '兼容模式（最高 720p）',
      }, save);
    }
    return SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(control.title),
      value: prefs.enabled(option),
      onChanged: (value) => _saveCastOption(save(value)),
    );
  }

  Widget _castCard(Iterable<_CastControl> controls) => ListenableBuilder(
    listenable: _castPreferences,
    builder: (context, _) => _card(Icons.cast, '投屏设置', [
      for (final (index, control) in controls.indexed) ...[
        if (index > 0) const Divider(height: 1, color: _line),
        _castControl(control),
      ],
    ]),
  );

  Widget _scrollPage(double gutter, Widget child, {Key? key}) =>
      SingleChildScrollView(
        key: key,
        padding: EdgeInsets.all(gutter),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: child,
          ),
        ),
      );

  Widget _searchResults(double gutter) {
    final terms = _search.text.trim().toLowerCase().split(RegExp(r'\s+'));
    bool matches(String words) => terms.every(words.toLowerCase().contains);

    final privacy = _privacyItems.where(
      (item) =>
          matches('隐私设置 ${item.title} ${item.description} ${item.keywords}'),
    );
    final cast = _CastControl.values.where(
      (item) => matches(
        '投屏设置 DLNA 电视 ${item.title} ${item.keywords} ${item.description ?? ''}',
      ),
    );
    final passwords = matches('密码管理 管理已保存的密码 网站密码 添加密码 导入旧密码 登录 账号 站点 CSV');
    final sync =
        widget.sync != null &&
        matches(
          '管理同步 同步平台 自动同步 书签 密码 夸克登录会话 GitHub Gist Gitee 代码片段 访问Key 云端恢复 同步冲突',
        );
    final homeSection = terms.join() == '主页与活动';
    final cards = [
      if (homeSection || matches('主页网址 保存主页 首页 启动浏览器 新建标签页 新标签页 空白页 启动页'))
        _homeCard(widget.preferences),
      if (homeSection || matches('活动 记录浏览历史 管理浏览历史 浏览记录 历史记录'))
        _activityCard(widget.preferences),
      if (Platform.isWindows && matches('设为默认浏览器 Windows 默认应用 网页链接'))
        _defaultBrowserCard(),
      if (_showCast && cast.isNotEmpty) _castCard(cast),
      if (widget.onOpenPrivacyPage != null && privacy.isNotEmpty)
        _privacyCard(privacy),
      if (passwords || sync)
        _card(Icons.settings_outlined, '更多设置', [
          if (passwords)
            _settingsLink(
              Icons.key_outlined,
              '管理已保存的密码',
              '添加密码、导入旧密码，按站点或账号查找',
              () => _selectSection('passwords'),
            ),
          if (passwords && sync) const Divider(height: 1, color: _line),
          if (sync)
            _settingsLink(
              Icons.sync_outlined,
              '管理同步',
              '配置同步平台、自动同步和云端恢复',
              () => _selectSection('sync'),
            ),
        ]),
    ];
    return _scrollPage(
      gutter,
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (cards.isEmpty)
            Center(
              child: Column(
                children: [
                  const Icon(Icons.search_off, size: 36, color: _muted),
                  const SizedBox(height: 12),
                  const Text('没有匹配的设置', style: TextStyle(color: _ink)),
                  TextButton(
                    onPressed: _clearSearch,
                    child: const Text('显示全部设置'),
                  ),
                ],
              ),
            )
          else ...[
            Semantics(
              liveRegion: true,
              child: Text(
                '搜索结果',
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            for (final card in cards) ...[const SizedBox(height: 16), card],
          ],
        ],
      ),
      key: ValueKey(terms.join(' ')),
    );
  }

  Widget _sectionButton({
    required String section,
    required IconData icon,
    required String label,
  }) {
    final selected = !_searching && _section == section;
    return Semantics(
      selected: selected,
      child: TextButton.icon(
        onPressed: () => _selectSection(section),
        style: TextButton.styleFrom(
          alignment: Alignment.centerLeft,
          backgroundColor: selected ? const Color(0xffeee6f8) : null,
          foregroundColor: selected ? _accent : _muted,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
        ),
        icon: Icon(icon, size: 18),
        label: Text(label),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final preferences = widget.preferences;
    return ColoredBox(
      color: const Color(0xfff8f6fa),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final compact = constraints.maxWidth < 680;
          final gutter = compact ? 16.0 : 32.0;
          final homeAndActivity = SingleChildScrollView(
            padding: EdgeInsets.symmetric(horizontal: gutter, vertical: gutter),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1100),
                child: LayoutBuilder(
                  builder: (context, contentConstraints) {
                    final twoColumns =
                        contentConstraints.maxWidth >=
                        860 * MediaQuery.textScalerOf(context).scale(1);
                    final home = _homeCard(preferences);
                    final activity = _activityCard(preferences);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '主页与活动',
                          style: Theme.of(context).textTheme.headlineSmall
                              ?.copyWith(
                                color: _ink,
                                fontWeight: FontWeight.w700,
                              ),
                        ),
                        const SizedBox(height: 20),
                        if (Platform.isWindows) ...[
                          _defaultBrowserCard(),
                          const SizedBox(height: 16),
                        ],
                        if (twoColumns)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(flex: 5, child: home),
                              const SizedBox(width: 20),
                              Expanded(flex: 3, child: activity),
                            ],
                          )
                        else ...[
                          home,
                          const SizedBox(height: 16),
                          activity,
                        ],
                      ],
                    );
                  },
                ),
              ),
            ),
          );
          final page = _section == 'sync' && widget.sync != null
              ? BrowserSyncPage(sync: widget.sync!)
              : _section == 'passwords'
              ? ListenableBuilder(
                  listenable: widget.sync ?? const AlwaysStoppedAnimation(0),
                  builder: (context, _) => BrowserPasswordsPage(
                    key: ValueKey((
                      widget.sync?.lastSync,
                      widget.sync?.localDataRevision,
                    )),
                    siteRequest: widget.passwordPageRequest,
                    requestedSite: widget.passwordPageSite,
                  ),
                )
              : _section == 'privacy' && widget.onOpenPrivacyPage != null
              ? _scrollPage(gutter, _privacyCard(_privacyItems))
              : _section == 'cast' && _showCast
              ? _scrollPage(gutter, _castCard(_CastControl.values))
              : homeAndActivity;
          final content = Stack(
            fit: StackFit.expand,
            children: [
              Visibility(
                visible: !_searching,
                // These pages own filters and unsaved form fields.
                maintainState: _section == 'passwords' || _section == 'sync',
                child: page,
              ),
              if (_searching) _searchResults(gutter),
            ],
          );
          final homeSection = _sectionButton(
            section: 'home',
            icon: Icons.home_outlined,
            label: '主页与活动',
          );
          final passwordSection = _sectionButton(
            section: 'passwords',
            icon: Icons.key_outlined,
            label: '密码管理',
          );
          final privacySection = _sectionButton(
            section: 'privacy',
            icon: Icons.shield_outlined,
            label: '隐私与安全',
          );
          final syncSection = _sectionButton(
            section: 'sync',
            icon: Icons.sync_outlined,
            label: '同步',
          );
          final castSection = _sectionButton(
            section: 'cast',
            icon: Icons.cast,
            label: '投屏',
          );
          if (compact) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: _searchBox(),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                  child: Row(
                    children: [
                      homeSection,
                      passwordSection,
                      if (widget.onOpenPrivacyPage != null) privacySection,
                      if (widget.sync != null) syncSection,
                      if (_showCast) castSection,
                    ],
                  ),
                ),
                Expanded(child: content),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: (constraints.maxWidth * .18).clamp(212.0, 244.0),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 28, 18, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text('设置', style: Theme.of(context).textTheme.titleLarge),
                      const SizedBox(height: 18),
                      _searchBox(),
                      const SizedBox(height: 12),
                      homeSection,
                      const SizedBox(height: 4),
                      passwordSection,
                      if (widget.onOpenPrivacyPage != null) ...[
                        const SizedBox(height: 4),
                        privacySection,
                      ],
                      if (widget.sync != null) ...[
                        const SizedBox(height: 4),
                        syncSection,
                      ],
                      if (_showCast) ...[
                        const SizedBox(height: 4),
                        castSection,
                      ],
                    ],
                  ),
                ),
              ),
              const VerticalDivider(width: 1, color: _line),
              Expanded(child: content),
            ],
          );
        },
      ),
    );
  }
}
