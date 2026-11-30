import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_colors.dart';
import '../ui/desktop_docked_panel.dart';
import 'desktop_smooth_scroll.dart';

/// How far, in logical pixels, a mouse must move sideways with the button
/// held before a press on a row turns into a drag. Flutter's own mouse drag
/// starts after a single pixel, so a hand that shook a little during a click
/// scrolled the row instead and the click was lost.
const double kDesktopRowMouseDragSlop = 8;

/// Scroll behaviour of a Windows row: touch, pen and trackpad drag it as
/// Flutter does, while the mouse is left out here because
/// [DesktopRowMouseDrag] drags the row for it with a click-friendly slop.
class DesktopDragScrollBehavior extends MaterialScrollBehavior {
  /// Creates the mouse-free drag behaviour.
  const DesktopDragScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
    for (final kind in super.dragDevices)
      if (kind != PointerDeviceKind.mouse) kind,
  };
}

/// Sideways drag recognizer for a row that only accepts once the mouse has
/// moved more than [slop] pixels, so small wobbles during a click stay a
/// click. Other devices keep Flutter's own slop.
class DesktopRowMouseDragRecognizer extends HorizontalDragGestureRecognizer {
  /// Creates a recognizer that waits for [slop] pixels of mouse movement.
  DesktopRowMouseDragRecognizer({
    super.debugOwner,
    super.supportedDevices,
    this.slop = kDesktopRowMouseDragSlop,
  });

  /// Sideways mouse movement needed before the press becomes a drag.
  double slop;

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    if (pointerDeviceKind != PointerDeviceKind.mouse) {
      return super.hasSufficientGlobalDistanceToAccept(
        pointerDeviceKind,
        deviceTouchSlop,
      );
    }
    return globalDistanceMoved.abs() > slop;
  }
}

/// Lets the mouse drag a horizontal row (scroll view of [controller]) the
/// way a finger does on a phone, but only after [slop] pixels of sideways
/// movement, so a click with a slightly moving mouse still opens the card.
/// Once the drag starts the cards' own clicks are cancelled, and a quick
/// release lets the row coast on without blocking later clicks.
class DesktopRowMouseDrag extends StatefulWidget {
  /// Wraps [child], a horizontal scroll view driven by [controller].
  const DesktopRowMouseDrag({
    super.key,
    required this.controller,
    required this.child,
    this.slop = kDesktopRowMouseDragSlop,
  });

  /// The controller of the row's horizontal scroll view.
  final ScrollController controller;

  /// The row. Its own scroll configuration should leave the mouse out of
  /// its drag devices (see [DesktopDragScrollBehavior]).
  final Widget child;

  /// Sideways mouse movement needed before the press becomes a drag.
  final double slop;

  @override
  State<DesktopRowMouseDrag> createState() => _DesktopRowMouseDragState();
}

/// Feeds the mouse drag into the row's scroll position.
class _DesktopRowMouseDragState extends State<DesktopRowMouseDrag> {
  /// The running drag of the row, if any.
  Drag? _drag;

  /// The row's single scroll position, or null when it has none (yet).
  ScrollPosition? get _position {
    final c = widget.controller;
    return c.hasClients && c.positions.length == 1 ? c.position : null;
  }

  @override
  void dispose() {
    _drag?.cancel();
    super.dispose();
  }

  /// The slop was passed: the row follows the mouse from here.
  void _start(DragStartDetails details) {
    final p = _position;
    if (p == null) return;
    _drag = p.drag(details, () => _drag = null);
  }

  /// The mouse moved while dragging: the row moves with it.
  void _update(DragUpdateDetails details) => _drag?.update(details);

  /// Release: the drag stops in place and any fling speed is handed to a
  /// coast that still lets the cards take clicks and hover.
  void _end(DragEndDetails details) {
    final drag = _drag;
    if (drag == null) return;
    _drag = null;
    drag.end(
      DragEndDetails(
        primaryVelocity: 0,
        globalPosition: details.globalPosition,
        localPosition: details.localPosition,
      ),
    );
    final p = _position;
    final speed = details.primaryVelocity ?? 0;
    if (p == null || speed == 0) return;
    // A drag to the left moves the row forward (same sign rule as Flutter).
    final reversed = axisDirectionIsReversed(p.axisDirection);
    desktopFlingScroll(p, reversed ? speed : -speed);
  }

  /// The drag was abandoned (another gesture won): the row stops in place.
  void _cancel() {
    _drag?.cancel();
    _drag = null;
  }

  @override
  Widget build(BuildContext context) => RawGestureDetector(
    gestures: {
      DesktopRowMouseDragRecognizer:
          GestureRecognizerFactoryWithHandlers<DesktopRowMouseDragRecognizer>(
            () => DesktopRowMouseDragRecognizer(
              debugOwner: this,
              supportedDevices: const {PointerDeviceKind.mouse},
              slop: widget.slop,
            ),
            (r) => r
              ..slop = widget.slop
              ..onStart = _start
              ..onUpdate = _update
              ..onEnd = _end
              ..onCancel = _cancel,
          ),
    },
    child: widget.child,
  );
}

/// Wraps a horizontal row (ListView with [controller]) for mouse users.
///
/// Windows: arrow buttons fade in at both ends on hover (each hidden when
/// the row is already at that end) and scroll one page; Shift+wheel and a
/// horizontal trackpad/tilt wheel scroll the row; the mouse can drag it
/// once it has moved [kDesktopRowMouseDragSlop] pixels, so a click with a
/// shaky hand is never lost to a drag. Elsewhere the child is returned
/// untouched.
class DesktopRowScroller extends StatefulWidget {
  /// Wraps [child], a horizontal scroll view driven by [controller].
  const DesktopRowScroller({
    super.key,
    required this.controller,
    required this.child,
    this.pageFraction = .85,
    this.arrowSize = 36,
    this.stride,
  });

  /// Distance from one card's start to the next (card width plus gap). When
  /// set, an arrow click moves by whole cards and stops on a card edge, so
  /// the row never rests on a half card. Null keeps the plain page scroll.
  final double? stride;

  /// The controller of the row's horizontal scroll view.
  final ScrollController controller;

  /// The row itself.
  final Widget child;

  /// Share of the visible width one arrow click scrolls.
  final double pageFraction;

  /// Diameter of the round arrow buttons.
  final double arrowSize;

  @override
  State<DesktopRowScroller> createState() => _DesktopRowScrollerState();
}

/// Tracks hover and scroll extent to show the arrows, and pages the row.
class _DesktopRowScrollerState extends State<DesktopRowScroller> {
  /// Whether the arrows are shown for a hovering mouse.
  bool _hovered = false;

  /// Where the mouse really is. [_hovered] follows it, but waits while the
  /// page scrolls, so rows passing under the mouse do not fade arrows in and
  /// out (and rebuild) in the middle of a scroll.
  bool _pointerInside = false;

  /// The page whose scroll [_hovered] is waiting for, if any.
  ValueListenable<bool>? _waitingFor;

  /// Pending settle delay after the page stopped scrolling.
  Timer? _hoverDelay;

  /// How long after the page stopped the arrows follow the mouse again.
  static const _hoverSettle = Duration(milliseconds: 100);

  /// Whether the row can scroll back (the back arrow makes sense).
  bool _canBack = false;

  /// Whether the row can scroll forward (the forward arrow makes sense).
  bool _canForward = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_sync);
    // Metrics only exist after the first layout.
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(DesktopRowScroller oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_sync);
      widget.controller.addListener(_sync);
      WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_sync);
    _stopWaiting();
    super.dispose();
  }

  /// The mouse came in or left: shown at once, or once the page is still.
  void _setPointerInside(bool inside) {
    _pointerInside = inside;
    // Already waiting for the page to come to rest.
    if (_hoverDelay != null) return;
    final moving = _movingPage();
    if (moving != null && identical(moving, _waitingFor)) return;
    _stopWaiting();
    if (moving == null) {
      _applyHover();
      return;
    }
    _waitingFor = moving..addListener(_pageMoved);
  }

  /// The scroll signal of the vertical page around this row, if it is moving.
  ValueListenable<bool>? _movingPage() {
    var page = context.findAncestorStateOfType<ScrollableState>();
    while (page != null) {
      if (axisDirectionToAxis(page.axisDirection) == Axis.vertical) {
        final scrolling = page.position.isScrollingNotifier;
        if (scrolling.value) return scrolling;
      }
      page = page.context.findAncestorStateOfType<ScrollableState>();
    }
    return null;
  }

  /// The page's scrolling state changed: follow the mouse once it settles.
  void _pageMoved() {
    _hoverDelay?.cancel();
    _hoverDelay = null;
    if (_waitingFor?.value ?? false) return;
    _hoverDelay = Timer(_hoverSettle, () {
      _stopWaiting();
      _applyHover();
    });
  }

  /// Stops waiting for the page to come to rest.
  void _stopWaiting() {
    _hoverDelay?.cancel();
    _hoverDelay = null;
    _waitingFor?.removeListener(_pageMoved);
    _waitingFor = null;
  }

  /// Shows or hides the arrows to match where the mouse is.
  void _applyHover() {
    if (!mounted) return;
    if (_pointerInside) _sync();
    if (_hovered != _pointerInside) {
      setState(() => _hovered = _pointerInside);
    }
  }

  /// Recomputes which arrows make sense from the row's scroll position.
  void _sync() {
    if (!mounted) return;
    final c = widget.controller;
    var back = false;
    var forward = false;
    if (c.hasClients && c.positions.length == 1) {
      final p = c.position;
      if (p.hasContentDimensions && p.hasPixels) {
        // A pixel of slack avoids an arrow flickering at the very end.
        back = p.pixels > p.minScrollExtent + 1;
        forward = p.pixels < p.maxScrollExtent - 1;
      }
    }
    if (back != _canBack || forward != _canForward) {
      setState(() {
        _canBack = back;
        _canForward = forward;
      });
    }
  }

  /// Animates one page back (-1) or forward (+1).
  void _page(int direction) {
    final c = widget.controller;
    if (!c.hasClients) return;
    final p = c.position;
    final stride = widget.stride;
    final double target;
    if (stride != null && stride > 0) {
      // Whole cards per click (at least one), starting from the card edge
      // nearest to where the row is now.
      final cards = math.max(
        1,
        (p.viewportDimension * widget.pageFraction / stride).floor(),
      );
      final from = (p.pixels / stride).round() * stride;
      target = (from + direction * cards * stride).clamp(
        p.minScrollExtent,
        p.maxScrollExtent,
      );
    } else {
      target =
          (p.pixels + direction * p.viewportDimension * widget.pageFraction)
              .clamp(p.minScrollExtent, p.maxScrollExtent);
    }
    // Same as before the drag slop was added: the row's own controller
    // animates the page (a Home shelf's smooth controller keeps its cards
    // taking hover and clicks while it slides).
    c.animateTo(
      target,
      duration: MediaQuery.disableAnimationsOf(context)
          ? const Duration(milliseconds: 1)
          : const Duration(milliseconds: 380),
      curve: Curves.easeOutCubic,
    );
  }

  /// Shift+wheel (and a horizontal wheel delta) scrolls the row, claimed
  /// through the pointer-signal resolver so the page does not also scroll.
  void _onSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final c = widget.controller;
    if (!c.hasClients) return;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final delta = shift && event.scrollDelta.dx == 0
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0) return;
    GestureBinding.instance.pointerSignalResolver.register(event, (e) {
      // Touchpad and fine-step wheels already move smoothly: apply as is.
      if (!desktopWheelIsNotch(event, MediaQuery.devicePixelRatioOf(context))) {
        c.position.pointerScroll(delta);
        return;
      }
      // Glides like the page wheel instead of jumping a whole notch.
      desktopSmoothScrollBy(
        c.position,
        delta,
        reduceMotion: MediaQuery.disableAnimationsOf(context),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!desktopPanelsEnabled) return widget.child;
    return NotificationListener<ScrollMetricsNotification>(
      // Content width changes (items loaded) can toggle the forward arrow.
      onNotification: (_) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
        return false;
      },
      child: MouseRegion(
        onEnter: (_) => _setPointerInside(true),
        onExit: (_) => _setPointerInside(false),
        child: Listener(
          onPointerSignal: _onSignal,
          child: Stack(
            children: [
              DesktopRowMouseDrag(
                controller: widget.controller,
                child: ScrollConfiguration(
                  behavior: const DesktopDragScrollBehavior(),
                  child: widget.child,
                ),
              ),
              _arrow(back: true, visible: _hovered && _canBack),
              _arrow(back: false, visible: _hovered && _canForward),
            ],
          ),
        ),
      ),
    );
  }

  /// One round arrow button, vertically centred on its edge.
  Widget _arrow({
    required bool back,
    required bool visible,
  }) => PositionedDirectional(
    start: back ? 6 : null,
    end: back ? null : 6,
    top: 0,
    bottom: 0,
    child: Center(
      child: _FadingArrow(
        visible: visible,
        builder: (_) => Material(
          color: DesktopPanelColors.surface.withValues(alpha: .92),
          shape: CircleBorder(side: BorderSide(color: DesktopPanelColors.edge)),
          elevation: 6,
          shadowColor: Colors.black,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _page(back ? -1 : 1),
            child: SizedBox.square(
              dimension: widget.arrowSize,
              child: Icon(
                back ? Icons.chevron_left_rounded : Icons.chevron_right_rounded,
                color: AppColors.textPrimary,
                size: widget.arrowSize * .62,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

/// Fades an arrow in and out. While it is hidden and fully faded nothing is
/// built at all, so a page full of rows carries no invisible buttons.
class _FadingArrow extends StatefulWidget {
  /// Fades the arrow built by [builder] to [visible].
  const _FadingArrow({required this.visible, required this.builder});

  /// Whether the arrow should be shown.
  final bool visible;

  /// Builds the arrow button.
  final WidgetBuilder builder;

  @override
  State<_FadingArrow> createState() => _FadingArrowState();
}

/// Keeps the arrow built while it fades out, then drops it.
class _FadingArrowState extends State<_FadingArrow> {
  /// The arrow is in the tree (shown, or still fading out).
  late bool _built = widget.visible;

  /// The opacity it is fading to. A new arrow starts see-through for one
  /// frame, so it fades in instead of popping up.
  late double _opacity = widget.visible ? 1 : 0;

  @override
  void didUpdateWidget(_FadingArrow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.visible == widget.visible) return;
    if (!widget.visible) {
      _opacity = 0;
      return;
    }
    if (_built) {
      _opacity = 1;
      return;
    }
    _built = true;
    _opacity = 0;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.visible) {
        setState(() => _opacity = 1);
      } else if (_opacity == 0) {
        // Hidden again before it ever showed: no fade-out will end it.
        setState(() => _built = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_built) return const SizedBox.shrink();
    return IgnorePointer(
      ignoring: !widget.visible,
      child: AnimatedOpacity(
        opacity: _opacity,
        duration: const Duration(milliseconds: 140),
        onEnd: () {
          if (mounted && !widget.visible) setState(() => _built = false);
        },
        child: widget.builder(context),
      ),
    );
  }
}
