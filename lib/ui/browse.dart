import 'package:flutter/material.dart';

import 'icons.dart';
import 'theme.dart';
import 'widgets.dart';

/// Pieces shared by the screens for going through long lists: municipalities
/// and finds.

/// Search box with a magnifying glass and a button to clear it.
class SearchBox extends StatelessWidget {
  const SearchBox(
      {super.key,
      required this.controller,
      required this.hint,
      required this.onChanged});
  final TextEditingController controller;
  final String hint;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        onChanged: onChanged,
        textInputAction: TextInputAction.search,
        autocorrect: false,
        style: BrText.ui(15),
        cursorColor: Br.green,
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: BrText.ui(15, color: Br.textMuted),
          filled: true,
          fillColor: Br.surface,
          contentPadding: const EdgeInsets.symmetric(vertical: 14),
          border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(16),
              borderSide: BorderSide.none),
          prefixIcon: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 14),
            child: BrIcon(BrIcons.search, size: 20, color: Br.textMuted, stroke: 2),
          ),
          prefixIconConstraints: const BoxConstraints(minHeight: 48),
          suffixIcon: controller.text.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Borrar búsqueda',
                  icon: const BrIcon(BrIcons.close,
                      size: 18, color: Br.textMuted, stroke: 2),
                  onPressed: () {
                    controller.clear();
                    onChanged('');
                  },
                ),
        ),
      );
}

/// Title of a group that folds and unfolds.
class GroupHeader extends StatelessWidget {
  const GroupHeader({
    super.key,
    required this.title,
    required this.note,
    required this.open,
    required this.onTap,
    this.trailing,
    this.leading,
  });
  final String title;
  final String note;
  final String? trailing;
  final Widget? leading;
  final bool open;

  /// Null when the group cannot be folded (while searching).
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: onTap != null,
        expanded: open,
        child: SurfaceCard(
          radius: 16,
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          onTap: onTap,
          child: Row(children: [
            if (leading != null) ...[leading!, const SizedBox(width: 12)],
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(15, weight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(note,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: BrText.ui(12, color: Br.textMuted)),
              ]),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 10),
              Text(trailing!, style: BrText.display(16)),
            ],
            const SizedBox(width: 8),
            AnimatedRotation(
              turns: open ? .25 : 0,
              duration: const Duration(milliseconds: 200),
              curve: Br.curve,
              child: BrIcon(BrIcons.chevron,
                  size: 18,
                  color: onTap == null ? Br.outline : Br.textMuted,
                  stroke: 2),
            ),
          ]),
        ),
      );
}

/// Card that leads to a full list: "Ver los 86 municipios".
class SeeAllCard extends StatelessWidget {
  const SeeAllCard({super.key, required this.title, required this.note, required this.onTap});
  final String title;
  final String note;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SurfaceCard(
        radius: 18,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        onTap: onTap,
        child: Row(children: [
          const BrIcon(BrIcons.search, size: 20, color: Br.green, stroke: 2),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title,
                  style: BrText.ui(15, weight: FontWeight.w700, color: Br.green)),
              const SizedBox(height: 2),
              Text(note, style: BrText.ui(12, color: Br.textMuted)),
            ]),
          ),
          const SizedBox(width: 8),
          const BrIcon(BrIcons.chevron, size: 18, color: Br.textMuted, stroke: 2),
        ]),
      );
}

/// Frame of these screens: title and controls that stay in place, and a list
/// that builds only what is on screen.
class BrowseFrame extends StatelessWidget {
  const BrowseFrame({
    super.key,
    required this.title,
    required this.count,
    required this.search,
    required this.controls,
    required this.items,
    required this.empty,
  });
  final String title;
  final String count;
  final Widget search;

  /// Rows under the search box; they reach both edges of the screen.
  final List<Widget> controls;
  final List<Widget Function()> items;
  final String empty;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(
          bottom: false,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 20, 0),
              child: Row(children: [
                const BackArrow(),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: BrText.display(24, height: 1.2)),
                ),
                const SizedBox(width: 10),
                Text(count, style: BrText.ui(13, color: Br.textMuted)),
              ]),
            ),
            Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 0), child: search),
            for (final c in controls)
              Padding(padding: const EdgeInsets.only(top: 12), child: c),
            const SizedBox(height: 12),
            const Divider(height: 1, color: Br.divider),
            Expanded(
              child: items.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(32, 48, 32, 0),
                      child: Text(empty,
                          textAlign: TextAlign.center,
                          style: BrText.ui(14, color: Br.textMuted, height: 1.5)),
                    )
                  : ListView.builder(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: EdgeInsets.fromLTRB(
                          20, 14, 20, 24 + MediaQuery.paddingOf(context).bottom),
                      itemCount: items.length,
                      itemBuilder: (_, i) => items[i](),
                    ),
            ),
          ]),
        ),
      );
}

/// A row of chips that scrolls sideways.
class ChipRow extends StatelessWidget {
  const ChipRow({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: Row(children: [
          for (final (i, c) in children.indexed) ...[
            if (i > 0) const SizedBox(width: 8),
            c,
          ],
        ]),
      );
}
