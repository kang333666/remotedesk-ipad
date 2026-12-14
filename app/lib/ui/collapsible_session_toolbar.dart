import 'package:flutter/material.dart';

/// Keeps a small restore control available after hiding the session tools.
class CollapsibleSessionToolbar extends StatefulWidget {
  final Widget child;
  const CollapsibleSessionToolbar({super.key, required this.child});

  @override
  State<CollapsibleSessionToolbar> createState() => _CollapsibleSessionToolbarState();
}

class _CollapsibleSessionToolbarState extends State<CollapsibleSessionToolbar> {
  bool _hidden = false;

  @override
  Widget build(BuildContext context) {
    final toggle = IconButton(
      key: ValueKey(_hidden ? 'restore-session-toolbar' : 'hide-session-toolbar'),
      tooltip: _hidden ? '展开工具栏' : '隐藏工具栏',
      icon: Icon(_hidden ? Icons.more_horiz_rounded : Icons.visibility_off_outlined,
          color: Colors.white, size: 19),
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
      padding: const EdgeInsets.all(6),
      onPressed: () => setState(() => _hidden = !_hidden),
    );
    if (_hidden) return toggle;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(child: widget.child),
      toggle,
    ]);
  }
}
