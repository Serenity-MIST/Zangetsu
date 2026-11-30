import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/backup/source_install_runner.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_text.dart';
import '../../core/ui/desktop_docked_panel.dart';
import '../../l10n/l10n.dart';

/// Windows restore, second step: installs the CloudStream plugins and
/// extensions of a restored backup one by one with visible progress
/// ('Installing sources: 7 of 32 - Anikoto'), a time limit per source and a
/// Cancel button. Library and settings are already restored when this shows.
///
/// [plan] looks the sources up in their repos (see
/// `BackupService.planSourceInstalls`) and gets the dialog's cancel switch,
/// so Cancel also stops the lookups. Returns the summary, whose failures
/// include the sources that could not be found while planning.
Future<SourceInstallSummary> showSourceInstallProgress(
  BuildContext context, {
  required Future<SourceInstallPlan> Function(SourceInstallCancel cancel) plan,
  Duration perItemTimeout = const Duration(seconds: 90),
}) async {
  final summary = await showDialog<SourceInstallSummary>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        SourceInstallProgressDialog(plan: plan, perItemTimeout: perItemTimeout),
  );
  return summary ??
      const SourceInstallSummary(
        total: 0,
        installed: 0,
        failures: [],
        cancelled: true,
      );
}

/// The progress dialog body. Public for widget tests.
class SourceInstallProgressDialog extends StatefulWidget {
  /// Creates the dialog; it starts [plan] and then the installs at once.
  const SourceInstallProgressDialog({
    super.key,
    required this.plan,
    this.perItemTimeout = const Duration(seconds: 90),
  });

  /// Looks the sources to install up in their repos; stops looking once the
  /// given cancel switch is cancelled.
  final Future<SourceInstallPlan> Function(SourceInstallCancel cancel) plan;

  /// Time limit for each install.
  final Duration perItemTimeout;

  @override
  State<SourceInstallProgressDialog> createState() =>
      _SourceInstallProgressDialogState();
}

/// State of [SourceInstallProgressDialog]: runs the lookup and the install
/// queue, shows the progress line and handles Cancel / Esc.
class _SourceInstallProgressDialogState
    extends State<SourceInstallProgressDialog> {
  /// Cancel switch shared by the lookup and the install queue; Cancel and
  /// Esc flip it.
  final SourceInstallCancel _cancel = SourceInstallCancel();

  /// Null while the sources are still being looked up.
  SourceInstallProgress? _progress;

  @override
  void initState() {
    super.initState();
    unawaited(_run());
  }

  /// Plans, runs the queue and closes the dialog with the summary. Cancel
  /// during the lookup closes the dialog at once: the lookup is raced
  /// against the cancel switch, so a slow repo can't keep it open.
  Future<void> _run() async {
    SourceInstallPlan plan;
    try {
      plan = await Future.any([
        Future<SourceInstallPlan>.sync(() => widget.plan(_cancel)),
        _cancel.whenCancelled.then(
          (_) => SourceInstallPlan(
            tasks: const [],
            failures: [appL10n.sourceInstallCancelledFailure],
          ),
        ),
      ]);
    } catch (_) {
      plan = SourceInstallPlan(
        tasks: const [],
        failures: [appL10n.sourceInstallLookupFailed],
      );
    }
    final summary = await runSourceInstalls(
      plan.tasks,
      perItemTimeout: widget.perItemTimeout,
      cancel: _cancel,
      onProgress: (p) {
        if (mounted) setState(() => _progress = p);
      },
    );
    if (!mounted) return;
    Navigator.of(context).pop(
      SourceInstallSummary(
        total: summary.total,
        installed: summary.installed,
        failures: [...plan.failures, ...summary.failures],
        cancelled: summary.cancelled || _cancel.isCancelled,
      ),
    );
  }

  /// Stops the queue; the dialog closes when the runner returns.
  void _onCancel() {
    if (_cancel.isCancelled) return;
    setState(_cancel.cancel);
  }

  /// 'Installing sources: 7 of 32 - Anikoto' (1-based), or the lookup text.
  String _line() {
    final p = _progress;
    final l10n = context.l10n;
    final current = p?.current;
    if (p == null) return l10n.sourceInstallLookingUp;
    if (current == null) return l10n.sourceInstallFinishing;
    return l10n.sourceInstallProgress(p.done + 1, p.total, current);
  }

  @override
  Widget build(BuildContext context) {
    final p = _progress;
    final value = p == null || p.total == 0 ? null : p.done / p.total;
    final cancelling = _cancel.isCancelled;
    return PopScope(
      canPop: false,
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _onCancel},
        child: Focus(
          autofocus: true,
          child: Dialog(
            backgroundColor: DesktopPanelColors.surface,
            surfaceTintColor: Colors.transparent,
            insetPadding: const EdgeInsets.all(24),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(color: DesktopPanelColors.edge),
            ),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.l10n.sourceInstallTitle,
                      style: AppText.headline.copyWith(
                        fontSize: 20,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      context.l10n.sourceInstallIntro,
                      style: AppText.caption.copyWith(height: 1.4),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      cancelling
                          ? context.l10n.sourceInstallCancelling
                          : _line(),
                      key: const ValueKey('source-install-progress-line'),
                      style: AppText.body.copyWith(
                        color: AppColors.textPrimary,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 10),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: value,
                        minHeight: 6,
                        color: AppColors.accent,
                        backgroundColor: DesktopPanelColors.edge,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key: const ValueKey('source-install-cancel'),
                        onPressed: cancelling ? null : _onCancel,
                        style: TextButton.styleFrom(
                          foregroundColor: AppColors.textSecondary,
                        ),
                        child: Text(context.l10n.cancel),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
