import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'locale_controller.dart';

/// Trailing label for the App language settings row.
String appLanguageValueLabel(BuildContext context) {
  final l10n = context.l10n;
  final device = View.of(context).platformDispatcher.locale;
  if (LocaleController.followsSystem) {
    return l10n.appLanguageSystemSubtitle(
      LocaleController.nativeNameForDevice(device),
    );
  }
  return LocaleController.nativeNameFor(LocaleController.tag) ??
      LocaleController.tag;
}
