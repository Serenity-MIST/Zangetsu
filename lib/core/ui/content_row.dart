import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../desktop/desktop_row_scroller.dart';
import '../../l10n/l10n.dart';
import '../theme/app_colors.dart';
import '../theme/app_text.dart';
import 'placement_slide.dart';
import 'reveal_item.dart';

/// An edge-bleed horizontal content row with an optional header and "See All" link.
///
/// Content scrolls lazily via [ListView.builder] so items off-screen are never
/// built. Left/right padding is 16 px; items spill off the right edge to signal
/// "more" (no right-side padding on the list itself).
///
/// When [itemKeys] is provided (one stable key per item, aligned with
/// [itemCount]), the row diffs items across rebuilds and glides moved cards
/// from their old slot instead of teleporting them — the same placement
/// animation as the library grid. Uniform-width rows only (a single
/// [itemWidth] plus the 12px gap); rows with per-index widths skip placement
/// and behave exactly as before.
class ContentRow extends StatefulWidget {
  const ContentRow({
    super.key,
    required this.title,
    this.overline,
    required this.itemCount,
    required this.itemBuilder,
    this.itemWidth = 124,
    this.itemWidthForIndex,
    this.itemHeight = 210,
    this.onSeeAll,
    this.itemKeys,
    // 300ms like the library grid: reads as a glide, not a snap.
    this.slideDuration = const Duration(milliseconds: 300),
  });

  final String title;
  final String? overline;
  final int itemCount;
  final Widget Function(BuildContext context, int index) itemBuilder;
  final double itemWidth;
  final double Function(int index)? itemWidthForIndex;
  final double itemHeight;
  final VoidCallback? onSeeAll;
  final List<String>? itemKeys;
  final Duration slideDuration;

  @override
  State<ContentRow> createState() => _ContentRowState();
}

class _ContentRowState extends State<ContentRow> {
  /// Item key → where its card starts gliding from. Same shape as the library
  /// grid's map: ends at zero, which is always the true spot.
  final Map<String, Offset> _placing = {};

  @override
  void didUpdateWidget(ContentRow old) {
    super.didUpdateWidget(old);
    final keys = _itemKeys;
    if (keys == null || widget.itemWidthForIndex != null) return;
    if (identical(keys, _prevKeys)) return;
    final step = _scaledWidth(widget.itemWidth) + _gap;
    final oldIndex = <String, int>{};
    for (var i = 0; i < _prevKeys.length; i++) {
      oldIndex.putIfAbsent(_prevKeys[i], () => i);
    }
    for (var i = 0; i < keys.length; i++) {
      final from = oldIndex[keys[i]];
      if (from == null || from == i) continue;
      // Everything moves along one axis here: left by the slots jumped.
      _placing[keys[i]] = Offset((from - i) * step, 0);
    }
    _placing.removeWhere((k, _) => !keys.contains(k));
    _prevKeys = keys;
  }

  List<String> _prevKeys = const [];

  /// Windows keeps the row it had before the merge: no placement glide, so
  /// the item keys are ignored there. Phone, TV and iOS use [ContentRow.itemKeys].
  static bool get _windowsRow =>
      defaultTargetPlatform == TargetPlatform.windows;

  /// The item keys the placement glide works from; null on Windows.
  List<String>? get _itemKeys => _windowsRow ? null : widget.itemKeys;

  /// Gap after each card: wider on Windows to match the desktop card size.
  double get _gap => Platform.isWindows ? 20 : 12;

  /// Scales a phone-sized card width to the Windows desktop card size
  /// (portrait posters to a 166px-wide basis, landscape cards by 1.2).
  /// Phone, TV and iOS keep [width] unchanged.
  double _scaledWidth(double width) {
    if (!Platform.isWindows) return width;
    return widget.itemHeight > widget.itemWidth
        ? width * 166 / widget.itemWidth
        : width * 1.2;
  }

  /// Row height, scaled the same way as [_scaledWidth] on Windows.
  double get _rowHeight {
    if (!Platform.isWindows) return widget.itemHeight;
    return widget.itemHeight > widget.itemWidth
        ? (widget.itemHeight / widget.itemWidth * 166).clamp(240.0, 320.0)
        : widget.itemHeight * 1.2;
  }

  @override
  Widget build(BuildContext context) {
    // Baseline the key list on first build (didUpdateWidget never runs for
    // it). Mutating here triggers no rebuild — it only keeps the next diff
    // honest — and the next build recomputes from scratch anyway.
    final keys = _itemKeys;
    if (_prevKeys.isEmpty && keys != null && keys.isNotEmpty) {
      _prevKeys = keys;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _Header(
          title: widget.title,
          overline: widget.overline,
          onSeeAll: widget.onSeeAll,
        ),
        SizedBox(
          height: _rowHeight,
          child: _DesktopHorizontalScroll(
            builder: (controller) => ListView.builder(
              controller: controller,
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              // With a screen reader on, build every item (not just the lazy
              // window) so TalkBack can focus each one and the row auto-scrolls to
              // it — otherwise horizontal swipe navigation stalls at the first few.
              // Sighted users keep the lazy 600px window unchanged.
              cacheExtent: MediaQuery.of(context).accessibleNavigation
                  ? double.infinity
                  : 600,
              itemCount: widget.itemCount,
              // Keyed cells: each entry's element (image included) travels to
              // its new slot instead of a fresh card remounting there with a
              // fade-in. Null keys (rows that don't opt in) behave exactly as
              // before.
              findChildIndexCallback: (key) {
                final keys = _itemKeys;
                if (keys == null || key is! ValueKey<String>) return null;
                const prefix = 'cell:';
                final v = key.value;
                if (!v.startsWith(prefix)) return null;
                final i = keys.indexOf(v.substring(prefix.length));
                return i < 0 ? null : i;
              },
              itemBuilder: (context, index) {
                final keys = _itemKeys;
                final key = keys != null && index < keys.length
                    ? keys[index]
                    : null;
                final from = key == null
                    ? Offset.zero
                    : (_placing[key] ?? Offset.zero);
                return Padding(
                  // The key lives on the slot widget itself: only direct sliver
                  // children participate in key-based moves, so a key deeper
                  // inside would remount (and replay the entrance) on every
                  // shift.
                  key: key == null ? null : ValueKey('cell:$key'),
                  padding: EdgeInsetsDirectional.only(end: _gap),
                  child: SizedBox(
                    width: _scaledWidth(
                      widget.itemWidthForIndex?.call(index) ?? widget.itemWidth,
                    ),
                    child: RepaintBoundary(
                      child: RevealItem(
                        index: index,
                        // The slide rides INSIDE the entrance wrapper for the
                        // same reason — and stays mounted (zero travel when
                        // still) so the subtree shape never changes and cached
                        // images never remount. Windows has no glide: the
                        // card sits in the entrance wrapper directly, as
                        // before the merge.
                        child: _windowsRow
                            ? widget.itemBuilder(context, index)
                            : PlacementSlide(
                                from: from,
                                duration: widget.slideDuration,
                                onDone: key == null
                                    ? () {}
                                    : () => _placing.remove(key),
                                child: widget.itemBuilder(context, index),
                              ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// Gives a content row an owned controller and, on Windows, the desktop row
/// mouse drag (drag only, no arrows or Shift+wheel, as before the merge).
class _DesktopHorizontalScroll extends StatefulWidget {
  /// Builds the row's scroll view around the owned controller.
  const _DesktopHorizontalScroll({required this.builder});

  /// Builds the horizontal scroll view driven by the given controller.
  final Widget Function(ScrollController) builder;

  @override
  State<_DesktopHorizontalScroll> createState() =>
      _DesktopHorizontalScrollState();
}

/// Owns the row controller. Windows keeps the drag-only row it always had,
/// now with an 8 px mouse slop ([DesktopRowMouseDrag]) so a slightly moving
/// click still opens the card; no hover arrows or Shift+wheel paging.
class _DesktopHorizontalScrollState extends State<_DesktopHorizontalScroll> {
  final _controller = ScrollController();
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.builder(_controller);
    if (!Platform.isWindows) return child;
    return DesktopRowMouseDrag(
      controller: _controller,
      child: ScrollConfiguration(
        behavior: const DesktopDragScrollBehavior(),
        child: child,
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.title, this.overline, this.onSeeAll});

  final String title;
  final String? overline;
  final VoidCallback? onSeeAll;

  @override
  Widget build(BuildContext context) {
    return Padding(
      // Top clears the previous row's posters so each section reads as its
      // own block; bottom is the tighter title-to-poster gap within this row.
      // The two are deliberately far apart — a header belongs to the row under
      // it, so the space above must beat the space below or the title reads as
      // a caption on the row above. Now that the poster title is a fixed two
      // lines, this gap is the same under every row instead of shifting with
      // how long the last title happened to be.
      //
      // A "See All" row carries its own 48dp tap target, so its vertical
      // padding is folded into that target instead of being added on top of it.
      // Windows keeps its own fixed header spacing and plain text link.
      padding: Platform.isWindows || onSeeAll == null
          ? const EdgeInsets.fromLTRB(16, 26, 16, 14)
          : const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (overline != null) ...[
            Text(overline!, style: AppText.overline),
            const SizedBox(height: 2),
          ],
          if (onSeeAll != null)
            Row(
              children: [
                Expanded(child: Text(title, style: AppText.headline)),
                // Windows keeps the plain text link (mouse, no 48dp target).
                if (Platform.isWindows)
                  GestureDetector(
                    onTap: onSeeAll,
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(start: 8),
                      child: Text(
                        context.l10n.seeAll2,
                        style: AppText.caption.copyWith(
                          color: AppColors.accent,
                        ),
                      ),
                    ),
                  )
                else
                // A 48dp target instead of the bare ~17dp text: the label
                // stays where it was, but the whole button is comfortably
                // tappable. TextButton also gives it the normal ripple.
                TextButton(
                  onPressed: onSeeAll,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: AppColors.accent,
                    textStyle: AppText.caption,
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  child: Text(context.l10n.seeAll2),
                ),
              ],
            )
          else
            Text(title, style: AppText.headline),
        ],
      ),
    );
  }
}
