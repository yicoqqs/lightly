import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'file_icon.dart';
import 'quick_transfer_protocol.dart';
import 'quick_transfer_thumbnails.dart';
import 'transfer_format.dart';

class QuickTransferFilePreview extends StatefulWidget {
  const QuickTransferFilePreview({
    super.key,
    required this.entries,
    this.title,
    this.fileFor,
    this.readThumbnail,
    this.onRemove,
    this.selected = const {},
    this.onSelectionChanged,
    this.maxHeight,
  });

  final List<QuickTransferEntry> entries;
  final String? title;
  final File? Function(QuickTransferEntry)? fileFor;
  final Future<Uint8List?> Function(QuickTransferEntry)? readThumbnail;
  final ValueChanged<QuickTransferEntry>? onRemove;
  final Set<QuickTransferEntry> selected;
  final ValueChanged<Set<QuickTransferEntry>>? onSelectionChanged;
  final double? maxHeight;

  @override
  State<QuickTransferFilePreview> createState() =>
      _QuickTransferFilePreviewState();
}

class _QuickTransferFilePreviewState extends State<QuickTransferFilePreview> {
  final _expandedFolders = <String>{};
  final _thumbnails = QuickTransferThumbnails();
  bool _grid = true;

  @override
  void dispose() {
    _thumbnails.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    String folderKey(Iterable<String> parts) {
      final path = parts.join('/');
      return Platform.isWindows ? path.toLowerCase() : path;
    }

    final children = <String, List<QuickTransferEntry>>{};
    var folders = 0;
    int? bytes = 0;
    for (final entry in widget.entries) {
      final parent = folderKey(entry.path.take(entry.path.length - 1));
      (children[parent] ??= []).add(entry);
      if (entry.directory) {
        folders++;
      } else if (bytes != null) {
        final size = entry.bytes;
        bytes = size == null || size > 0x7fffffffffffffff - bytes
            ? null
            : bytes + size;
      }
    }
    final visible = <QuickTransferEntry>[];
    void append(String parent) {
      for (final entry in children[parent] ?? const <QuickTransferEntry>[]) {
        visible.add(entry);
        final path = folderKey(entry.path);
        if (_expandedFolders.contains(path)) append(path);
      }
    }

    append('');
    final summary = [
      '${widget.entries.length - folders} 个文件',
      if (folders > 0) '$folders 个文件夹',
      if (bytes != null) formatTransferBytes(bytes),
    ].join(' · ');
    final onSelectionChanged = widget.onSelectionChanged;
    final selected = widget.selected;
    final allSelected = selected.length == widget.entries.length;

    Iterable<QuickTransferEntry> branch(QuickTransferEntry entry) sync* {
      yield entry;
      for (final child in children[folderKey(entry.path)] ?? const []) {
        yield* branch(child);
      }
    }

    Widget tile(BuildContext context, int index) {
      final entry = visible[index];
      final path = entry.path.join('/');
      final folder = folderKey(entry.path);
      final expanded = _expandedFolders.contains(folder);
      final file = widget.fileFor?.call(entry);
      final readThumbnail = widget.readThumbnail;
      VoidCallback? select;
      Widget? selectionControl;
      if (onSelectionChanged != null) {
        final group = branch(entry).toList();
        final checked = group.every(selected.contains);
        final partial = !checked && group.any(selected.contains);
        void toggleSelection() => onSelectionChanged(
          checked
              ? selected.difference(group.toSet())
              : {...selected, ...group},
        );

        select = toggleSelection;
        selectionControl = Tooltip(
          message: '选择 $path',
          child: Checkbox(
            value: partial ? null : checked,
            tristate: true,
            visualDensity: VisualDensity.compact,
            onChanged: (_) => toggleSelection(),
          ),
        );
      }
      return _FileTile(
        key: ValueKey(path),
        entry: entry,
        file: file,
        grid: _grid,
        expanded: expanded,
        toggleFolder: children.containsKey(folder)
            ? () => setState(() {
                if (!_expandedFolders.remove(folder)) {
                  _expandedFolders.add(folder);
                }
              })
            : null,
        onRemove: widget.onRemove == null
            ? null
            : () => widget.onRemove!(entry),
        select: select,
        selectionControl: selectionControl,
        thumbnail: supportsQuickTransferThumbnail(entry)
            ? file != null && fileIconForName(entry.path.last) == 'file-video'
                  ? _thumbnails.forFile(file, entry)
                  : readThumbnail?.call(entry)
            : null,
      );
    }

    final fileList = _grid
        ? SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 158,
              mainAxisExtent: 116,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
            ),
            itemCount: visible.length,
            itemBuilder: tile,
          )
        : SliverList.builder(itemCount: visible.length, itemBuilder: tile);
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 6),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (widget.title case final title?)
                        Text(
                          title,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      Text(
                        summary,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      if (onSelectionChanged != null)
                        Text(
                          '已选择 ${selected.length} / ${widget.entries.length} 项',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
                if (onSelectionChanged != null)
                  TextButton(
                    onPressed: () => onSelectionChanged(
                      allSelected ? {} : widget.entries.toSet(),
                    ),
                    child: Text(allSelected ? '取消全选' : '全选'),
                  ),
                IconButton(
                  tooltip: _grid ? '切换到列表' : '切换到缩略图',
                  onPressed: () => setState(() => _grid = !_grid),
                  icon: Icon(
                    _grid ? Icons.view_list_outlined : Icons.grid_view_rounded,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (widget.maxHeight case final maxHeight?)
          SliverToBoxAdapter(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: CustomScrollView(
                primary: false,
                shrinkWrap: true,
                slivers: [fileList],
              ),
            ),
          )
        else
          fileList,
      ],
    );
  }
}

class _FileTile extends StatelessWidget {
  const _FileTile({
    super.key,
    required this.entry,
    required this.file,
    required this.thumbnail,
    required this.grid,
    required this.expanded,
    required this.toggleFolder,
    required this.onRemove,
    required this.select,
    required this.selectionControl,
  });

  final QuickTransferEntry entry;
  final File? file;
  final Future<Uint8List?>? thumbnail;
  final bool grid;
  final bool expanded;
  final VoidCallback? toggleFolder;
  final VoidCallback? onRemove;
  final VoidCallback? select;
  final Widget? selectionControl;

  @override
  Widget build(BuildContext context) {
    final title = entry.path.last;
    final colors = Theme.of(context).colorScheme;
    final type = fileIconForName(title);
    final icon = entry.directory
        ? (expanded ? Icons.folder_open_outlined : Icons.folder_outlined)
        : switch (type) {
            'file-image' => Icons.image_outlined,
            'file-video' => Icons.movie_outlined,
            'file-audio' => Icons.audio_file_outlined,
            'file-archive' => Icons.folder_zip_outlined,
            _ => Icons.description_outlined,
          };
    final fallback = grid
        ? Padding(
            padding: const EdgeInsets.fromLTRB(8, 28, 8, 8),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 27),
                const SizedBox(height: 6),
                Flexible(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          )
        : Center(child: Icon(icon, size: 20));
    final decodingWidth = grid ? 224 : 72;
    final Widget preview;
    if (file case final localFile? when type == 'file-image') {
      preview = Image.file(
        localFile,
        cacheWidth: decodingWidth,
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        errorBuilder: (_, _, _) => fallback,
      );
    } else if (thumbnail != null) {
      preview = FutureBuilder<Uint8List?>(
        future: thumbnail,
        builder: (context, snapshot) {
          final image = snapshot.data;
          if (image == null) return fallback;
          return Image.memory(
            image,
            cacheWidth: decodingWidth,
            fit: BoxFit.cover,
            excludeFromSemantics: true,
            errorBuilder: (_, _, _) => fallback,
          );
        },
      );
    } else {
      preview = fallback;
    }
    final remove = onRemove == null
        ? null
        : IconButton(
            tooltip: '移除 $title',
            visualDensity: VisualDensity.compact,
            onPressed: onRemove,
            icon: const Icon(Icons.close_rounded, size: 17),
          );
    final action = selectionControl ?? remove;
    final path = entry.path.join('/');
    if (!grid) {
      return ListTile(
        dense: true,
        contentPadding: EdgeInsetsDirectional.only(
          start: (entry.path.length - 1).clamp(0, 4) * 12.0,
        ),
        onTap: toggleFolder ?? select,
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(7),
          child: ColoredBox(
            color: colors.surfaceContainerHigh,
            child: SizedBox.square(dimension: 36, child: preview),
          ),
        ),
        title: Tooltip(
          message: path,
          child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        subtitle: Text(
          entry.directory ? '文件夹' : formatTransferBytes(entry.bytes ?? 0),
        ),
        trailing: action,
      );
    }
    return Material(
      color: colors.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Tooltip(
            message: path,
            child: InkWell(onTap: toggleFolder ?? select, child: preview),
          ),
          if (action != null)
            PositionedDirectional(
              end: 2,
              top: 2,
              child: Material(
                shape: const CircleBorder(),
                color: colors.surface,
                child: action,
              ),
            ),
        ],
      ),
    );
  }
}
