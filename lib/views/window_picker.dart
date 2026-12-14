import 'dart:io';

import 'package:flutter/material.dart';

import 'package:type_the_clipboard/input_simulator.dart';

/// A window the user can pick as the target.
class WindowChoice {
  final int handle;
  final String title;
  final String process;

  const WindowChoice({
    required this.handle,
    required this.title,
    required this.process,
  });
}

/// Lists the visible top-level windows a user could plausibly target.
///
/// Only windows with a real title are listed: an application's invisible helper
/// windows (IME frames, "Default IME", the tray overflow) are not something a
/// person can recognise or mean. Typecraft's own windows are excluded, because
/// typing into itself is never the intent.
List<WindowChoice> listTargetWindows({required int selfHandle}) {
  final result = <WindowChoice>[];
  final children = InputSimulator.listTopLevelWindows();
  for (final hwnd in children) {
    if (hwnd == selfHandle) continue;
    final title = InputSimulator.getWindowText(hwnd).trim();
    if (title.isEmpty) continue;
    final process = InputSimulator.getProcessName(hwnd);
    // Typecraft itself: the panel, its dialogs, its IME windows.
    if (process.toLowerCase() == 'typecraft') continue;
    // Shell furniture people cannot usefully target.
    if (process.toLowerCase() == 'explorer' && title.length < 4) continue;
    // The desktop itself is a window, but there is nothing to read or type in.
    if (title == 'Program Manager') continue;
    result.add(WindowChoice(handle: hwnd, title: title, process: process));
  }
  result.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
  return result;
}

/// Dialog listing the open windows; returns the chosen handle, or `null`.
///
/// This replaces clicking a frozen screenshot of the desktop. A list is
/// unambiguous — every choice is named — and it needs no screenshot at all, so
/// nothing can be captured from the wrong place. Typing a few letters filters
/// it, which is faster than aiming at a window behind the panel.
Future<int?> showWindowChooser(
  BuildContext context, {
  required int selfHandle,
  String? currentHandleTitle,
}) {
  final choices = listTargetWindows(selfHandle: selfHandle);
  return showDialog<int>(
    context: context,
    builder: (context) => _WindowChooserDialog(
      choices: choices,
      currentTitle: currentHandleTitle,
    ),
  );
}

class _WindowChooserDialog extends StatefulWidget {
  final List<WindowChoice> choices;
  final String? currentTitle;

  const _WindowChooserDialog({required this.choices, this.currentTitle});

  @override
  State<_WindowChooserDialog> createState() => _WindowChooserDialogState();
}

class _WindowChooserDialogState extends State<_WindowChooserDialog> {
  final TextEditingController _filter = TextEditingController();
  final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _filter.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _filter.text.trim().toLowerCase();
    final visible = query.isEmpty
        ? widget.choices
        : widget.choices
            .where((c) =>
                c.title.toLowerCase().contains(query) ||
                c.process.toLowerCase().contains(query))
            .toList();

    return AlertDialog(
      backgroundColor: const Color(0xFF1E1E2E),
      title: const Text(
        'Choose the target window',
        style: TextStyle(color: Color(0xFFCDD6F4), fontSize: 14),
      ),
      content: SizedBox(
        width: 520,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.currentTitle != null &&
                widget.currentTitle!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Current: ${widget.currentTitle}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFA6E3A1),
                    fontSize: 10,
                  ),
                ),
              ),
            TextField(
              controller: _filter,
              focusNode: _focus,
              autofocus: true,
              style: const TextStyle(color: Color(0xFFCDD6F4), fontSize: 11),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (visible.isNotEmpty) {
                  Navigator.of(context).pop(visible.first.handle);
                }
              },
              decoration: InputDecoration(
                hintText: 'Filter by title or application',
                hintStyle: const TextStyle(
                  color: Color(0xFF585B70),
                  fontSize: 11,
                ),
                isDense: true,
                filled: true,
                fillColor: const Color(0xFF181825),
                contentPadding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFF45475A)),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: visible.isEmpty
                  ? const Center(
                      child: Text(
                        'No window matches.',
                        style: TextStyle(
                          color: Color(0xFF6C7086),
                          fontSize: 11,
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: visible.length,
                      itemBuilder: (context, i) {
                        final c = visible[i];
                        return ListTile(
                          dense: true,
                          visualDensity: VisualDensity.compact,
                          onTap: () => Navigator.of(context).pop(c.handle),
                          leading: const Icon(
                            Icons.web_asset,
                            size: 15,
                            color: Color(0xFF89B4FA),
                          ),
                          title: Text(
                            c.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Color(0xFFCDD6F4),
                              fontSize: 11,
                            ),
                          ),
                          subtitle: Text(
                            c.process,
                            style: const TextStyle(
                              color: Color(0xFF6C7086),
                              fontSize: 9,
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}

/// Titles of the windows currently open, for tests and diagnostics.
List<String> debugWindowTitles({int selfHandle = 0}) =>
    listTargetWindows(selfHandle: selfHandle).map((c) => c.title).toList();

/// Whether this platform can list windows at all.
bool get canListWindows => Platform.isWindows;
