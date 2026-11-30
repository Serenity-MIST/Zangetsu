import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Shared hover and focus rules for the Windows desktop surfaces.
///
/// On Windows a hover highlight switches on and off at once. A fade made the
/// row or card the mouse had just left stay lit for a moment while the next
/// one lit up, so a quick move down a list left a trail of lit rows. The
/// poster-card halo fix (desktop_media_card.dart) set the pattern; these
/// helpers let every other hover surface follow it from one place.
///
/// The checks use the target platform (not dart:io), so widget tests can opt
/// in with debugDefaultTargetPlatformOverride. Phone, TV and iOS keep their
/// existing timings: every helper returns the caller's own value there.

/// True on the Windows desktop build, where hover highlights are instant.
bool get desktopHoverInstant => defaultTargetPlatform == TargetPlatform.windows;

/// Duration of a hover-driven animation: zero on Windows (no trail) or when
/// the system asks for reduced motion, otherwise [other] unchanged.
Duration desktopHoverDuration(BuildContext context, Duration other) =>
    desktopHoverInstant || MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : other;

/// InkWell.hoverDuration for a desktop surface: zero on Windows, so the
/// InkWell's own hover shade comes and goes on the same frame as the pointer.
/// Null elsewhere keeps the theme default.
Duration? get desktopInkHoverDuration =>
    desktopHoverInstant ? Duration.zero : null;

/// InkWell.hoverColor for a surface that paints its own hover tint: on
/// Windows the InkWell's shade is turned off so only one layer shows hover
/// (two layers fading at different speeds read as a trail). Null elsewhere.
Color? get desktopInkHoverColor =>
    desktopHoverInstant ? Colors.transparent : null;

/// InkWell.focusColor for a surface that paints its own focus mark (accent
/// ring or fill): transparent on Windows, so the grey focus shade does not
/// stack on it. Null elsewhere.
Color? get desktopInkFocusColor =>
    desktopHoverInstant ? Colors.transparent : null;

/// [base] with the theme's InkWell hover (and focus) shade folded in, for a
/// surface that turned the InkWell's own shade off with [desktopInkHoverColor]
/// / [desktopInkFocusColor]. The lit colour stays exactly what the two layers
/// used to add up to, but it is now one layer that switches at once.
Color desktopFoldedHoverFill(
  BuildContext context,
  Color base, {
  bool hovered = false,
  bool focused = false,
}) {
  final theme = Theme.of(context);
  var fill = base;
  if (hovered) fill = Color.alphaBlend(theme.hoverColor, fill);
  if (focused) fill = Color.alphaBlend(theme.focusColor, fill);
  return fill;
}

/// Tracks whether keyboard focus should be drawn on Windows.
///
/// Flutter keeps FocusHighlightMode.traditional for a mouse, so a row that
/// once got focus (Tab, a settings-search reveal, or focus handed back after
/// a page is closed) kept its focus fill and accent edge while the mouse lit
/// another row: two lit rows, one with a lighter edge. Windows itself shows
/// focus marks only after keyboard navigation (its UISF_HIDEFOCUS rule) and
/// hides them when the mouse is used, and this does the same: a focus
/// navigation key (Tab / Shift+Tab, an arrow key) shows focus marks; a mouse
/// click, a mouse move, or the window losing or getting back focus hides them
/// until the next navigation key.
///
/// Other keys never show them. Escape (leaving a page hands focus back to the
/// row the user came from), Backspace, modifiers on their own or held for a
/// shortcut (Win+Shift+S for a screenshot, Alt+Tab, Alt+Left, Ctrl+...),
/// typing, function and media keys, and key events the engine synthesizes to
/// sync modifier state would otherwise light the restored row next to the
/// hovered one.
abstract final class DesktopFocusVisibility {
  static final ValueNotifier<bool> _keyboard = ValueNotifier<bool>(false);
  static bool _installed = false;

  /// Keys that move focus between controls and so show focus marks.
  /// Shift is allowed only together with Tab (Shift+Tab).
  ///
  /// Enter, Space, Home, End, PageUp and PageDown act on or scroll a control
  /// but do not move focus by themselves, so they never turn the marks on;
  /// while the marks are already shown they simply leave them shown.
  static final Set<LogicalKeyboardKey> _navigationKeys = {
    LogicalKeyboardKey.tab,
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
  };

  /// Notifies when focus marks start or stop being drawn.
  static ValueListenable<bool> get listenable {
    _install();
    return _keyboard;
  }

  /// True when a focused control should draw its focus mark: always off
  /// Windows (unchanged behaviour), on Windows only after keyboard use and
  /// while the focus highlight mode is traditional (not touch).
  static bool get visible {
    if (!desktopHoverInstant) return true;
    _install();
    return _keyboard.value &&
        FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
  }

  /// Hooks the keyboard, pointer and window activation once, the first time
  /// it is asked.
  static void _install() {
    if (_installed) return;
    _installed = true;
    HardwareKeyboard.instance.addHandler(_onKey);
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
    // Window deactivated or activated again (Alt+Tab, the snipping overlay,
    // another window clicked). The binding keeps the listener alive.
    AppLifecycleListener(onStateChange: _onLifecycle);
  }

  /// A focus navigation key press brings focus marks back. Never consumes
  /// the key.
  static bool _onKey(KeyEvent event) {
    if (_isNavigation(event)) _keyboard.value = true;
    return false;
  }

  /// True for a real Tab / Shift+Tab or arrow press that moves focus.
  static bool _isNavigation(KeyEvent event) {
    // Key-ups never count; repeats count only for a navigation key held down
    // (a held modifier repeats too, but it is not in the set below).
    if (event is KeyUpEvent) return false;
    // Engine-made events that sync modifier state (mouse move with Ctrl or
    // Shift held, CapsLock / NumLock sync) are not a key the user pressed.
    if (event.synthesized) return false;
    final key = event.logicalKey;
    if (!_navigationKeys.contains(key)) return false;
    final keyboard = HardwareKeyboard.instance;
    // Win, Ctrl or Alt held: a shortcut (Alt+Left back, Ctrl+Tab, ...),
    // not focus navigation.
    if (keyboard.isMetaPressed ||
        keyboard.isControlPressed ||
        keyboard.isAltPressed) {
      return false;
    }
    if (key == LogicalKeyboardKey.tab) return true;
    // Shift+arrow extends a selection; it does not move focus.
    if (keyboard.isShiftPressed) return false;
    // Arrows inside a text field move the caret, not focus.
    return !_textFieldHasFocus();
  }

  /// True when the primary focus sits in an editable text field.
  static bool _textFieldHasFocus() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    return context.widget is EditableText ||
        context.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  /// A mouse click or a real mouse move hides focus marks.
  static void _onPointer(PointerEvent event) {
    if (event.kind != PointerDeviceKind.mouse) return;
    if (event is PointerDownEvent ||
        (event is PointerHoverEvent && event.delta != Offset.zero)) {
      _keyboard.value = false;
    }
  }

  /// The window was deactivated or activated again: hide focus marks, as a
  /// window that comes back to the front shows none until keyboard use.
  static void _onLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.resumed) {
      _keyboard.value = false;
    }
  }

  /// Test hook: puts the tracker back to its starting state (no keyboard
  /// use yet), so one test's key presses do not leak into the next. It also
  /// hooks the keyboard again, because flutter_test drops every
  /// HardwareKeyboard handler when a test ends.
  @visibleForTesting
  static void debugReset() {
    _keyboard.value = false;
    if (!_installed) return;
    HardwareKeyboard.instance
      ..removeHandler(_onKey)
      ..addHandler(_onKey);
  }
}

/// For a State that draws its own focus mark from an onFocusChange flag:
/// repaints when Windows focus marks are shown or hidden, and
/// [desktopFocusShown] tells whether a focused control should draw its mark.
/// Off Windows it adds no listener and [desktopFocusShown] returns the flag.
mixin DesktopFocusVisibilityState<T extends StatefulWidget> on State<T> {
  @override
  void initState() {
    super.initState();
    if (desktopHoverInstant) {
      DesktopFocusVisibility.listenable.addListener(_onFocusVisibility);
    }
  }

  @override
  void dispose() {
    if (desktopHoverInstant) {
      DesktopFocusVisibility.listenable.removeListener(_onFocusVisibility);
    }
    super.dispose();
  }

  /// Focus marks were shown or hidden: repaint.
  void _onFocusVisibility() {
    if (mounted) setState(() {});
  }

  /// True when a control with focus state [focused] should draw its mark.
  bool desktopFocusShown(bool focused) =>
      focused && DesktopFocusVisibility.visible;
}

/// Rebuilds [builder] when Windows focus marks are shown or hidden, with
/// `showFocus` telling the builder whether a focused control should draw its
/// focus mark. Off Windows it builds once with `showFocus` true, so phone, TV
/// and iOS keep their behaviour.
class DesktopFocusVisibilityBuilder extends StatelessWidget {
  const DesktopFocusVisibilityBuilder({super.key, required this.builder});

  /// Builds the child; `showFocus` is false while focus marks are hidden.
  final Widget Function(BuildContext context, bool showFocus) builder;

  @override
  Widget build(BuildContext context) {
    if (!desktopHoverInstant) return builder(context, true);
    return ValueListenableBuilder<bool>(
      valueListenable: DesktopFocusVisibility.listenable,
      builder: (context, _, _) =>
          builder(context, DesktopFocusVisibility.visible),
    );
  }
}
