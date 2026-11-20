import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

List<String> browserSearchTerms(String query) => query
    .trim()
    .toLowerCase()
    .split(RegExp(r'\s+'))
    .where((term) => term.isNotEmpty)
    .toList();

bool matchesBrowserSearch(List<String> terms, String title, String url) {
  final name = title.toLowerCase();
  final address = url.toLowerCase();
  return terms.every((term) => name.contains(term) || address.contains(term));
}

class BrowserListSearch extends StatelessWidget {
  const BrowserListSearch({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.hint,
    required this.onChanged,
    required this.onOpenFirst,
    this.autofocus = false,
    this.onEmptyEscape,
    this.onMove,
    this.onPageMove,
    this.onMoveToEdge,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String hint;
  final ValueChanged<String> onChanged;
  final VoidCallback onOpenFirst;
  final bool autofocus;
  final VoidCallback? onEmptyEscape;
  final ValueChanged<int>? onMove;
  final ValueChanged<int>? onPageMove;
  final ValueChanged<bool>? onMoveToEdge;

  void _clear() {
    if (controller.text.isEmpty) return;
    controller.clear();
    onChanged('');
    focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      if (onMove != null) ...{
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => onMove!(-1),
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => onMove!(1),
      },
      if (onPageMove != null) ...{
        const SingleActivator(LogicalKeyboardKey.pageUp): () => onPageMove!(-1),
        const SingleActivator(LogicalKeyboardKey.pageDown): () =>
            onPageMove!(1),
      },
      if (onMoveToEdge != null) ...{
        const SingleActivator(LogicalKeyboardKey.home, control: true): () =>
            onMoveToEdge!(false),
        const SingleActivator(LogicalKeyboardKey.end, control: true): () =>
            onMoveToEdge!(true),
      },
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (controller.text.isEmpty) {
          onEmptyEscape?.call();
        } else {
          _clear();
        }
      },
    },
    child: TextField(
      controller: controller,
      focusNode: focusNode,
      autofocus: autofocus,
      onSubmitted: (_) => onOpenFirst(),
      onChanged: onChanged,
      decoration: InputDecoration(
        hintText: hint,
        suffixIcon: ValueListenableBuilder<TextEditingValue>(
          valueListenable: controller,
          builder: (_, value, _) => value.text.isEmpty
              ? const SizedBox.shrink()
              : IconButton(
                  tooltip: '清除搜索',
                  onPressed: _clear,
                  icon: const Icon(Icons.close),
                ),
        ),
      ),
    ),
  );
}
