import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bookmark_store.dart';
import 'browser_passwords.dart';
import 'browser_sync.dart';
import 'browser_sync_page.dart';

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

  static void _update(
    File? file,
    void Function(Map<String, dynamic>) update,
  ) {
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
  });

  final BrowserPreferences preferences;
  final bool Function(BrowserPreferences) onSave;
  final VoidCallback onOpenHistory;
  final ValueChanged<BrowserPrivacyPage>? onOpenPrivacyPage;
  final int passwordPageRequest;
  final String? passwordPageSite;
  final BrowserSync? sync;

  @override
  State<BrowserSettingsPage> createState() => _BrowserSettingsPageState();
}

class _BrowserSettingsPageState extends State<BrowserSettingsPage> {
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
    setState(() {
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
      _section = 'passwords';
    }
  }

  @override
  void dispose() {
    widget.sync?.removeListener(_onLocalDataReset);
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

  Widget _privacySection(double gutter) {
    final open = widget.onOpenPrivacyPage!;
    final items = [
      (
        Icons.delete_outline,
        '删除浏览数据',
        '清除浏览历史、Cookie 和网页缓存',
        BrowserPrivacyPage.clearBrowsingData,
      ),
      (
        Icons.rule_outlined,
        '隐私保护指南',
        '逐步检查隐私和安全设置',
        BrowserPrivacyPage.privacyGuide,
      ),
      (
        Icons.cookie_outlined,
        '第三方 Cookie',
        '管理跨网站 Cookie 和例外规则',
        BrowserPrivacyPage.thirdPartyCookies,
      ),
      (
        Icons.lock_outline,
        '安全',
        '管理 HTTPS 安全连接设置',
        BrowserPrivacyPage.security,
      ),
      (
        Icons.tune,
        '网站设置',
        '管理位置、摄像头、麦克风和弹出式窗口等权限',
        BrowserPrivacyPage.siteSettings,
      ),
    ];
    return SingleChildScrollView(
      padding: EdgeInsets.all(gutter),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: _card(Icons.shield_outlined, '隐私与安全', [
            for (final (index, item) in items.indexed) ...[
              if (index > 0) const Divider(height: 1, color: _line),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(item.$1, color: _accent),
                title: Text(item.$2),
                subtitle: Text(item.$3),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => open(item.$4),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _sectionButton({
    required String section,
    required IconData icon,
    required String label,
  }) {
    final selected = _section == section;
    return Semantics(
      selected: selected,
      child: TextButton.icon(
        onPressed: () => setState(() => _section = section),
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
                          _card(Icons.language, '默认浏览器', [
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
                              Text(
                                error,
                                style: TextStyle(color: Theme.of(context).colorScheme.error),
                              ),
                            ],
                          ]),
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
          final content = _section == 'sync' && widget.sync != null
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
              : _section == 'privacy'
              ? _privacySection(gutter)
              : homeAndActivity;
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
          if (compact) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Wrap(
                    spacing: 8,
                    children: [
                      homeSection,
                      passwordSection,
                      if (widget.onOpenPrivacyPage != null) privacySection,
                      if (widget.sync != null) syncSection,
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
                width: (constraints.maxWidth * .18).clamp(174.0, 224.0),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(18, 28, 18, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text('设置', style: Theme.of(context).textTheme.titleLarge),
                      const SizedBox(height: 18),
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
