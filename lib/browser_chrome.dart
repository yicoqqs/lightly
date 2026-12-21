import 'package:flutter/material.dart';

enum BrowserCommand {
  back('后退', Icons.arrow_back),
  forward('前进', Icons.arrow_forward),
  reload('刷新', Icons.refresh),
  home('主页', Icons.home_outlined),
  newTab('新建标签页', Icons.add, 'Ctrl+T'),
  downloads('打开下载标签页', Icons.download_outlined),
  tabSearch('搜索所有标签页 (Ctrl+Shift+A)', Icons.manage_search),
  menu('浏览器菜单', Icons.more_vert),
  history('浏览历史', Icons.history, 'Ctrl+H'),
  bookmarks('书签管理', Icons.bookmarks_outlined, 'Ctrl+Shift+O'),
  showBookmarksBar('显示书签栏', Icons.bookmark_border, 'Ctrl+Shift+B'),
  hideBookmarksBar('隐藏书签栏', Icons.bookmark_border, 'Ctrl+Shift+B'),
  settings('设置', Icons.settings_outlined),
  about('关于轻', Icons.info_outline);

  const BrowserCommand(this.label, this.icon, [this.shortcut]);
  final String label;
  final IconData icon;
  final String? shortcut;
}

class BrowserChrome {
  static const surface = Color(0xfffaf4f7);
  static const ink = Color(0xff514365);
  static const accent = Color(0xff6448bd);
  static const outline = Color(0xffe5dceb);
}

class DetachedBrowserTitleBar extends StatelessWidget {
  const DetachedBrowserTitleBar({
    super.key,
    required this.tabStrip,
    required this.onNewTab,
    required this.onDrag,
    required this.onToggleMaximized,
    required this.actions,
  });

  final Widget tabStrip;
  final VoidCallback onNewTab;
  final VoidCallback onDrag;
  final VoidCallback onToggleMaximized;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Container(
    height: 42,
    color: const Color(0xfff0eafa),
    child: Row(
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: (_) => onDrag(),
                onDoubleTap: onToggleMaximized,
              ),
              Padding(
                padding: const EdgeInsets.only(right: 32),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: tabStrip),
                      BrowserActionButton(
                        command: BrowserCommand.newTab,
                        compact: true,
                        onPressed: onNewTab,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        ...actions,
      ],
    ),
  );
}

class BrowserActionButton extends StatelessWidget {
  const BrowserActionButton({
    super.key,
    required this.command,
    required this.onPressed,
    this.compact = false,
    this.selected,
    this.badgeCount = 0,
  });

  final BrowserCommand command;
  final VoidCallback? onPressed;
  final bool compact;
  final bool? selected;
  final int badgeCount;

  @override
  Widget build(BuildContext context) {
    final icon = Icon(command.icon, size: compact ? 18 : 24);
    return IconButton(
      tooltip: command.label,
      visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
      color: BrowserChrome.ink,
      isSelected: selected,
      style: selected == true
          ? IconButton.styleFrom(backgroundColor: const Color(0xffd4c6ef))
          : null,
      icon: badgeCount > 0
          ? Badge.count(
              count: badgeCount,
              largeSize: 14,
              padding: const EdgeInsets.symmetric(horizontal: 3),
              textStyle: Theme.of(context).textTheme.labelSmall?.copyWith(
                fontSize: 10,
                height: 1,
                fontWeight: FontWeight.w600,
              ),
              offset: Offset(
                badgeCount < 10
                    ? 7
                    : badgeCount < 100
                    ? 4
                    : 0,
                -8,
              ),
              child: icon,
            )
          : icon,
      onPressed: onPressed,
    );
  }
}

class BrowserMenuButton extends StatelessWidget {
  const BrowserMenuButton({
    super.key,
    required this.controller,
    required this.onOpening,
    this.compact = false,
  });

  final MenuController controller;
  final VoidCallback onOpening;
  final bool compact;

  @override
  Widget build(BuildContext context) => BrowserActionButton(
    command: BrowserCommand.menu,
    compact: compact,
    selected: controller.isOpen,
    onPressed: () {
      if (controller.isOpen) {
        controller.close();
      } else {
        onOpening();
        controller.open();
      }
    },
  );
}

class BrowserMenuItem extends StatelessWidget {
  const BrowserMenuItem({
    super.key,
    required this.command,
    required this.onPressed,
    this.desktopStyle,
  });

  final BrowserCommand command;
  final VoidCallback onPressed;
  final ButtonStyle? desktopStyle;

  @override
  Widget build(BuildContext context) => MenuItemButton(
    style: desktopStyle,
    leadingIcon: desktopStyle == null ? Icon(command.icon) : null,
    onPressed: onPressed,
    child: desktopStyle == null
        ? Text(command.label)
        : BrowserMenuLabel(command.label, command.shortcut ?? ''),
  );
}

class BrowserMenuLabel extends StatelessWidget {
  const BrowserMenuLabel(this.label, this.shortcut, {super.key});

  final String label;
  final String shortcut;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(child: Text(label, style: const TextStyle(fontSize: 13))),
      const SizedBox(width: 12),
      Text(
        shortcut,
        style: const TextStyle(fontSize: 12, color: Color(0xff665d72)),
      ),
    ],
  );
}

class BrowserAddressField extends StatelessWidget {
  const BrowserAddressField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.onSubmitted,
    this.compact = false,
    this.leading,
    this.trailing,
    this.trailingWidth = 34,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final ValueChanged<String> onSubmitted;
  final bool compact;
  final Widget? leading;
  final Widget? trailing;
  final double trailingWidth;

  @override
  Widget build(BuildContext context) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(16),
      borderSide: const BorderSide(color: Color(0xffd9d0e0)),
    );
    return DefaultTextEditingShortcuts(
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        onSubmitted: onSubmitted,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.url,
        textInputAction: TextInputAction.go,
        textAlignVertical: TextAlignVertical.center,
        cursorColor: BrowserChrome.accent,
        style: TextStyle(fontSize: compact ? 13 : 15),
        decoration: InputDecoration(
          hintText: '使用 Bing 搜索，或者输入网址',
          hintStyle: TextStyle(
            fontSize: compact ? 13 : 14,
            color: const Color(0xff786d88),
          ),
          prefixIcon:
              leading ??
              const Icon(Icons.search, size: 20, color: BrowserChrome.ink),
          prefixIconConstraints: compact
              ? const BoxConstraints.tightFor(width: 41)
              : null,
          suffixIcon: trailing,
          suffixIconConstraints: compact
              ? BoxConstraints.tightFor(width: trailingWidth, height: 30)
              : null,
          filled: true,
          fillColor: const Color(0xfff8f4fa),
          isDense: true,
          contentPadding: compact
              ? const EdgeInsets.only(right: 12)
              : const EdgeInsets.symmetric(vertical: 10),
          enabledBorder: border,
          disabledBorder: border.copyWith(
            borderSide: const BorderSide(color: BrowserChrome.outline),
          ),
          focusedBorder: border.copyWith(
            borderSide: const BorderSide(color: BrowserChrome.accent, width: 2),
          ),
        ),
      ),
    );
  }
}
