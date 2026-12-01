import 'package:flutter/material.dart';
import '../desktop/desktop_row_scroller.dart';
import '../../l10n/l10n.dart';
import '../theme/app_colors.dart';
import '../theme/app_text.dart';
import 'reveal_item.dart';

/// An edge-bleed horizontal content row with an optional header and "See All" link.
///
/// Content scrolls lazily via [ListView.builder] so items off-screen are never
/// built. Left/right padding is 16 px; items spill off the right edge to signal
/// "more" (no right-side padding on the list itself).
///
/// Cards are scaled to the Windows desktop size and the row has the desktop
/// mouse drag. [itemKeys] and [slideDuration] are still accepted so callers
/// stay unchanged, but the Windows row has no placement glide and ignores them.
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

  /// Stable per-item keys; unused on Windows (no placement glide).
  final List<String>? itemKeys;

  /// Placement glide duration; unused on Windows (no placement glide).
  final Duration slideDuration;

  @override
  State<ContentRow> createState() => _ContentRowState();
}

class _ContentRowState extends State<ContentRow> {
  /// Gap after each card, sized for the desktop cards.
  static const double _gap = 20;

  /// Scales a phone-sized card width to the Windows desktop card size
  /// (portrait posters to a 166px-wide basis, landscape cards by 1.2).
  double _scaledWidth(double width) {
    return widget.itemHeight > widget.itemWidth
        ? width * 166 / widget.itemWidth
        : width * 1.2;
  }

  /// Row height, scaled the same way as [_scaledWidth].
  double get _rowHeight {
    return widget.itemHeight > widget.itemWidth
        ? (widget.itemHeight / widget.itemWidth * 166).clamp(240.0, 320.0)
        : widget.itemHeight * 1.2;
  }

  @override
  Widget build(BuildContext context) {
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
              // window) so each one can be focused and the row auto-scrolls to
              // it. Sighted users keep the lazy 600px window unchanged.
              cacheExtent: MediaQuery.of(context).accessibleNavigation
                  ? double.infinity
                  : 600,
              itemCount: widget.itemCount,
              itemBuilder: (context, index) {
                return Padding(
                  padding: const EdgeInsetsDirectional.only(end: _gap),
                  child: SizedBox(
                    width: _scaledWidth(
                      widget.itemWidthForIndex?.call(index) ?? widget.itemWidth,
                    ),
                    child: RepaintBoundary(
                      child: RevealItem(
                        index: index,
                        // No placement glide on Windows: the card sits in the
                        // entrance wrapper directly.
                        child: widget.itemBuilder(context, index),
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

/// Gives a content row an owned controller and the desktop row mouse drag
/// (drag only, no arrows or Shift+wheel).
class _DesktopHorizontalScroll extends StatefulWidget {
  /// Builds the row's scroll view around the owned controller.
  const _DesktopHorizontalScroll({required this.builder});

  /// Builds the horizontal scroll view driven by the given controller.
  final Widget Function(ScrollController) builder;

  @override
  State<_DesktopHorizontalScroll> createState() =>
      _DesktopHorizontalScrollState();
}

/// Owns the row controller. The row is drag-only, with an 8 px mouse slop
/// ([DesktopRowMouseDrag]) so a slightly moving click still opens the card;
/// no hover arrows or Shift+wheel paging.
class _DesktopHorizontalScrollState extends State<_DesktopHorizontalScroll> {
  final _controller = ScrollController();
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DesktopRowMouseDrag(
      controller: _controller,
      child: ScrollConfiguration(
        behavior: const DesktopDragScrollBehavior(),
        child: widget.builder(_controller),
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
      // The space above beats the space below so the title belongs to the
      // row under it.
      padding: const EdgeInsets.fromLTRB(16, 26, 16, 14),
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
                // Plain text link for the mouse (no 48dp touch target).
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
