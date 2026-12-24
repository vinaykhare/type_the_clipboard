import 'package:flutter/material.dart';

import 'package:type_the_clipboard/services/keepass_service.dart';

const Color _surface = Color(0xFF1E1E2E);
const Color _fieldFill = Color(0xFF181825);
const Color _border = Color(0xFF45475A);
const Color _accent = Color(0xFF89B4FA);
const Color _textColor = Color(0xFFCDD6F4);
const Color _muted = Color(0xFFA6ADC8);
const Color _warning = Color(0xFFF9E2AF);

/// What the bulk-update dialog decided to do, or `null` when cancelled.
class BulkUpdateRequest {
  final BulkMatchMode mode;
  final String matchValue;
  final String newPassword;
  final Set<String> selectedUuids;

  const BulkUpdateRequest({
    required this.mode,
    required this.matchValue,
    required this.newPassword,
    required this.selectedUuids,
  });
}

InputDecoration _decoration(String label, {String? hint, Widget? suffix}) {
  return InputDecoration(
    labelText: label,
    hintText: hint,
    labelStyle: const TextStyle(color: _muted, fontSize: 11),
    hintStyle: const TextStyle(color: Color(0xFF585B70), fontSize: 11),
    filled: true,
    fillColor: _fieldFill,
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
    suffixIcon: suffix,
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: _border),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: _accent),
    ),
  );
}

const TextStyle _textStyle = TextStyle(color: _textColor, fontSize: 12);

/// Confirms and describes a bulk password update before it runs.
///
/// The dialog knows the whole entry list, so it can show the **exact** set of
/// entries the chosen mode would rewrite, and the count, before anything is
/// written. [initialMode] and [initialValue] pre-fill the mode/value from the
/// row the user was standing on, so the common case ("update everything with
/// this username") is two clicks.
Future<BulkUpdateRequest?> showBulkPasswordDialog(
  BuildContext context, {
  required List<KeePassEntryRef> allEntries,
  required Set<String> selectedUuids,
  BulkMatchMode initialMode = BulkMatchMode.username,
  String initialValue = '',
}) {
  return showDialog<BulkUpdateRequest>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _BulkPasswordDialog(
      allEntries: allEntries,
      selectedUuids: selectedUuids,
      initialMode: initialMode,
      initialValue: initialValue,
    ),
  );
}

class _BulkPasswordDialog extends StatefulWidget {
  final List<KeePassEntryRef> allEntries;
  final Set<String> selectedUuids;
  final BulkMatchMode initialMode;
  final String initialValue;

  const _BulkPasswordDialog({
    required this.allEntries,
    required this.selectedUuids,
    required this.initialMode,
    required this.initialValue,
  });

  @override
  State<_BulkPasswordDialog> createState() => _BulkPasswordDialogState();
}

class _BulkPasswordDialogState extends State<_BulkPasswordDialog> {
  late BulkMatchMode _mode;
  late final TextEditingController _matchController;
  final TextEditingController _newPasswordController = TextEditingController();
  bool _obscure = true;
  bool _showAll = false;

  @override
  void initState() {
    super.initState();
    _mode = widget.selectedUuids.isNotEmpty
        ? BulkMatchMode.selected
        : widget.initialMode;
    _matchController = TextEditingController(
      // The caller passes the value belonging to [initialMode] (a username,
      // or the current password for the "same password" mode). Switching the
      // chip afterwards leaves the field alone so the user can correct it.
      text: _mode == BulkMatchMode.selected ? '' : widget.initialValue,
    );
  }

  @override
  void dispose() {
    _matchController.dispose();
    _newPasswordController.dispose();
    super.dispose();
  }

  /// The value a username/password mode matches on. Callers pre-fill it from
  /// the highlighted entry (its username or its current password), so the
  /// common case is one click.
  String get _matchValue => _matchController.text;

  List<KeePassEntryRef> get _targets => KeePassService.matchingForBulk(
        widget.allEntries,
        mode: _mode,
        matchValue: _matchValue,
        newPassword: _newPasswordController.text,
        selectedUuids: widget.selectedUuids,
      );

  int get _matchedTotal {
    switch (_mode) {
      case BulkMatchMode.username:
        return widget.allEntries
            .where((e) => e.username == _matchValue)
            .length;
      case BulkMatchMode.password:
        return widget.allEntries
            .where((e) => e.password == _matchValue)
            .length;
      case BulkMatchMode.selected:
        return widget.selectedUuids
            .where((uuid) => widget.allEntries.any((e) => e.uuid == uuid))
            .length;
    }
  }

  bool get _canApply =>
      _newPasswordController.text.isNotEmpty && _targets.isNotEmpty;

  void _submit() {
    if (!_canApply) return;
    Navigator.of(context).pop(
      BulkUpdateRequest(
        mode: _mode,
        matchValue: _matchValue,
        newPassword: _newPasswordController.text,
        selectedUuids: Set.of(widget.selectedUuids),
      ),
    );
  }

  String _modeLabel(BulkMatchMode mode) => switch (mode) {
        BulkMatchMode.username => 'Same username',
        BulkMatchMode.password => 'Same password',
        BulkMatchMode.selected => 'Selected entries',
      };

  String _modeHint(BulkMatchMode mode) => switch (mode) {
        BulkMatchMode.username =>
          'Every entry whose username equals the value below.',
        BulkMatchMode.password =>
          'Every entry whose current password equals the value below.',
        BulkMatchMode.selected =>
          'Only the entries you ticked in the list.',
      };

  @override
  Widget build(BuildContext context) {
    final targets = _targets;
    final showCount = targets.length;
    final extra = _matchedTotal - showCount;
    final previewLimit = _showAll ? targets.length : 6;
    final shown = targets.take(previewLimit).toList();

    return Dialog(
      backgroundColor: _surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      insetPadding: const EdgeInsets.all(16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440, maxHeight: 620),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Bulk update password',
                      style: TextStyle(
                        color: _textColor,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close, size: 16, color: _muted),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final mode in BulkMatchMode.values)
                          ChoiceChip(
                            label: Text(
                              _modeLabel(mode),
                              style: const TextStyle(fontSize: 10),
                            ),
                            selected: _mode == mode,
                            onSelected: (_) => setState(() {
                              // Switching between the two match modes
                              // invalidates the value: a username must not
                              // sit in the "current password" box.
                              if (_mode != mode &&
                                  _mode != BulkMatchMode.selected &&
                                  mode != BulkMatchMode.selected) {
                                _matchController.clear();
                              }
                              _mode = mode;
                              _showAll = false;
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _modeHint(_mode),
                      style: const TextStyle(color: _muted, fontSize: 9),
                    ),
                    if (_mode != BulkMatchMode.selected) ...[
                      const SizedBox(height: 8),
                      TextField(
                        controller: _matchController,
                        style: _textStyle,
                        onChanged: (_) => setState(() => _showAll = false),
                        decoration: _decoration(
                          _mode == BulkMatchMode.username
                              ? 'Username to match (exact)'
                              : 'Current password to match (exact)',
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      controller: _newPasswordController,
                      style: _textStyle,
                      obscureText: _obscure,
                      onChanged: (_) => setState(() {}),
                      decoration: _decoration(
                        'New password',
                        suffix: IconButton(
                          icon: Icon(
                            _obscure ? Icons.visibility_off : Icons.visibility,
                            size: 14,
                            color: _muted,
                          ),
                          onPressed: () => setState(() => _obscure = !_obscure),
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (_matchedTotal == 0 && _mode != BulkMatchMode.selected)
                      Text(
                        'No entry matches "{$_matchValue}" yet — check the '
                        'exact username above.',
                        style: const TextStyle(color: _warning, fontSize: 10),
                      )
                    else if (_newPasswordController.text.isEmpty)
                      const Text(
                        'Enter the new password first to preview which '
                        'entries will change.',
                        style: TextStyle(color: _muted, fontSize: 10),
                      )
                    else if (showCount == 0 && extra > 0)
                      Text(
                        'All $extra matching entries already carry this '
                        'password. Nothing to do.',
                        style: const TextStyle(color: _muted, fontSize: 10),
                      )
                    else if (showCount == 0)
                      const Text(
                        'Nothing to change.',
                        style: TextStyle(color: _muted, fontSize: 10),
                      )
                    else ...[
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: const Color(0xFF313244),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Will change $showCount '
                              'entr${showCount == 1 ? 'y' : 'ies'}'
                              '${extra > 0 ? ' ($extra matching '
                                  'entr${extra == 1 ? 'y' : 'ies'} already '
                                  'has this password)' : ''}:',
                              style: const TextStyle(
                                color: _textColor,
                                fontSize: 10,
                              ),
                            ),
                            const SizedBox(height: 4),
                            for (final entry in shown)
                              Text(
                                '• ${entry.title.isEmpty ? '(no title)' : entry.title}'
                                '${entry.username.isEmpty ? '' : ' — ${entry.username}'}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: _muted,
                                  fontSize: 10,
                                ),
                              ),
                            if (targets.length > 6 && !_showAll)
                              TextButton(
                                onPressed: () => setState(() => _showAll = true),
                                child: Text(
                                  'Show all ${targets.length}',
                                  style: const TextStyle(
                                    color: _accent,
                                    fontSize: 10,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel',
                        style: TextStyle(color: _muted)),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: _warning,
                      foregroundColor: _surface,
                      disabledBackgroundColor: const Color(0xFF45475A),
                      disabledForegroundColor: const Color(0xFF6C7086),
                    ),
                    onPressed: _canApply ? _submit : null,
                    child: Text(
                      _canApply
                          ? 'Apply to ${targets.length}'
                          : 'Apply',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
