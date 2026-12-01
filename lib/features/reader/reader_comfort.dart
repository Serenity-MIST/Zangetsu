import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/di/injector.dart';
import '../../core/desktop/desktop_window.dart';
import '../../core/reading/reader_prefs.dart';

/// Shared "reading comfort" side effects for both readers — keep-awake and
/// window full screen. Both are global state, so every knob
/// [applyReaderComfort] can set MUST be undone by [restoreReaderComfort]
/// (call from `dispose`), otherwise leaving the reader can leave the PC
/// awake or the window full screen behind it.
mixin ReaderComfortMixin<T extends StatefulWidget> on State<T> {
  bool? _previousWindowFullscreen;
  Future<void> _windowChanges = Future.value();

  /// Set (synchronously) as soon as the reader queues any change to the
  /// window's full screen state, so dispose knows to restore it even when
  /// the queued native call has not answered yet.
  bool _touchedWindow = false;

  /// The "Reader fullscreen" value last applied on Windows (null before the
  /// first apply), so re-applying comfort only touches the window when that
  /// setting actually changed.
  bool? _appliedFullscreenPref;

  /// Serializes changes and disposal so a late native reply cannot fullscreen
  /// the library after the reader has already closed.
  void _applyWindowFullscreen(bool? enabled) {
    if (enabled != null) _touchedWindow = true;
    _windowChanges = _windowChanges
        .then((_) async {
          _previousWindowFullscreen ??= await DesktopWindow.isFullscreen();
          await DesktopWindow.setFullscreen(
            enabled ?? _previousWindowFullscreen!,
          );
        })
        .catchError((Object _) {});
  }

  /// Windows (reader-4): F / F11 in the reader flips full screen for this
  /// session. Queued behind any pending change, and the window's state from
  /// before the reader opened is remembered so closing the reader puts it
  /// back however often it was toggled.
  void toggleReaderFullscreen() {
    _touchedWindow = true;
    _windowChanges = _windowChanges
        .then((_) async {
          final now = await DesktopWindow.isFullscreen();
          _previousWindowFullscreen ??= now;
          await DesktopWindow.setFullscreen(!now);
        })
        .catchError((Object _) {});
  }

  /// Applies the current comfort prefs. Call once from `initState`, and
  /// again whenever a comfort pref changes from a settings sheet so the
  /// change takes effect immediately.
  void applyReaderComfort() {
    final prefs = sl<ReaderPrefs>();

    if (prefs.keepScreenOn) {
      WakelockPlus.enable().ignore();
    } else {
      WakelockPlus.disable().ignore();
    }

    // Desktop brightness and orientation belong to Windows/the monitor, so
    // the stored brightness/orientation prefs are deliberately not applied.
    // Only act when the fullscreen setting itself changed (or on first
    // apply): this also runs when an unrelated comfort pref changes, and must
    // not undo a full screen the user just toggled with F / F11.
    if (_appliedFullscreenPref == prefs.fullscreen) return;
    _appliedFullscreenPref = prefs.fullscreen;
    // On: go full screen. Off: leave the window as the user had it, unless
    // the reader itself changed it this session (the setting was switched
    // off mid-read), in which case put the earlier state back.
    if (prefs.fullscreen) {
      _applyWindowFullscreen(true);
    } else if (_touchedWindow) {
      _applyWindowFullscreen(null);
    }
  }

  /// Undoes every side effect [applyReaderComfort] can set — call from
  /// `dispose`.
  void restoreReaderComfort() {
    WakelockPlus.disable().ignore();
    // Nothing to undo when the reader never touched the window.
    if (_touchedWindow) _applyWindowFullscreen(null);
  }
}
