import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'package:type_the_clipboard/core/keyboard_navigable.dart';
import 'package:type_the_clipboard/input_simulator.dart';
import 'package:type_the_clipboard/services/llm_service.dart';
import 'package:type_the_clipboard/services/ocr_service.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';
import 'package:type_the_clipboard/services/settings_service.dart';
import 'package:type_the_clipboard/services/text_extractor.dart';
import 'package:type_the_clipboard/services/target_typewriter.dart';
import 'package:type_the_clipboard/services/window_text_reader.dart';

/// AI rephrase view: capture text (and optionally a screenshot) from the
/// active window, send it to an LLM, refine it with follow-up remarks, then
/// type the approved result back into the target window.
class AiView extends StatefulWidget {
  final SettingsService settings;
  final String? targetTitle;
  final int? targetHwnd;

  const AiView({
    super.key,
    required this.settings,
    this.targetTitle,
    this.targetHwnd,
  });

  @override
  State<AiView> createState() => AiViewState();
}

class AiViewState extends State<AiView> implements KeyboardNavigableView {
  /// Tasks offered as one-click chips above the command box.
  static const List<({String label, String task})> _presets = [
    (label: 'Rephrase', task: 'Rephrase or correct the text. Keep the meaning '
        'and tone. Reply in the same language as the source.'),
    (label: 'Summarize', task: 'Summarize the text in a few clear sentences, '
        'keeping the key facts and figures.'),
    (label: 'Shorten', task: 'Shorten the text while keeping all important '
        'information.'),
    (label: 'Bullet points', task: 'Convert the text into a concise bullet '
        'list.'),
    (label: 'Formal', task: 'Rewrite the text in a formal, professional '
        'tone.'),
    (label: 'Fix grammar', task: 'Fix spelling and grammar mistakes without '
        'changing the meaning or style.'),
  ];

  String? _sourceText;
  String? _rephrasedText;
  String? _status;
  bool _isBusy = false;

  Uint8List? _screenshot;
  bool _includeScreenshot = false;

  /// Per-capture override of the "send as image" setting. `null` means
  /// "follow Settings".
  bool? _sendImageOverride;

  /// Per-capture override of the capture mode. `null` means "follow
  /// Settings".
  CaptureMode? _modeOverride;

  /// Last task sent, so "Run" can repeat it.
  String? _lastTask;

  final TextEditingController _remarksController = TextEditingController();
  final FocusNode _remarksFocus = FocusNode();
  final TextEditingController _sourceController = TextEditingController();
  final TextEditingController _taskController = TextEditingController();

  /// Set while a capture or LLM request is running.
  CaptureToken? _captureToken;
  Completer<void>? _llmCancel;

  /// True while an approval is typing into the target window.
  bool _typing = false;
  bool _cancelTyping = false;

  /// Above this many characters an approval pastes instead of typing.
  ///
  /// 8 ms per character means anything past a few thousand characters takes
  /// minutes of synthetic keystrokes, during which the user cannot easily
  /// intervene. Pasting is one keystroke and leaves the clipboard holding the
  /// result, which is a reasonable place for it.
  static const int _pasteThreshold = 3000;

  @override
  void dispose() {
    _remarksController.dispose();
    _remarksFocus.dispose();
    _sourceController.dispose();
    _taskController.dispose();
    super.dispose();
  }

  /// Updates both the state and the source text field.
  void _setSourceText(String? text) {
    _sourceText = text;
    final value = text ?? '';
    if (_sourceController.text != value) {
      _sourceController.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
  }

  @override
  void selectPrevious() {
    // No list selection in the AI view.
  }

  @override
  void selectNext() {
    // No list selection in the AI view.
  }

  @override
  Future<void> confirm() async {
    if (_typing) {
      _cancelTyping = true;
      return;
    }
    if (_isBusy) {
      _stop();
      return;
    }
    if (_rephrasedText != null && _rephrasedText!.isNotEmpty) {
      await _approve();
    } else if (_sourceText != null && _sourceText!.isNotEmpty) {
      await _runTask(_currentTask());
    } else {
      await captureOnly(
        widget.targetHwnd ?? InputSimulator.getActiveWindow(),
      );
    }
  }

  /// Captures the text of [hwnd] so the AI tab opens ready to use.
  ///
  /// This deliberately stops there: it does **not** pick a task, does not send
  /// anything to the LLM and never types into the target. Reading the window
  /// is cheap and safe; guessing what the user wants to ask about it is not.
  /// Previously this ran the last task and typed the answer back, which
  /// rewrote the focused window (or a chat box) with text the user never
  /// asked for.
  Future<void> captureOnly(int hwnd) async {
    await _captureWith(CaptureMode.auto, hwnd);
  }

  /// Task for the primary action: the text in the command box when the user
  /// typed something, otherwise the last task, otherwise Rephrase.
  String _currentTask() {
    final typed = _taskController.text.trim();
    if (typed.isNotEmpty) return typed;
    return _lastTask ?? _presets.first.task;
  }

  /// Aborts the running capture or LLM request.
  void _stop() {
    if (_typing) {
      _cancelTyping = true;
      return;
    }
    if (!_isBusy) return;
    _captureToken?.cancel();
    final cancel = _llmCancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    setState(() {
      _isBusy = false;
      _status = 'Stopped.';
    });
  }

  Future<void> _capture([int? overrideHwnd]) async {
    await _captureWith(_captureMode, overrideHwnd);
  }

  /// Capture mode chosen in this view, falling back to Settings.
  CaptureMode get _captureMode =>
      _modeOverride ?? CaptureMode.fromKey(widget.settings.aiCaptureMode);

  Future<void> _captureWith(CaptureMode mode, [int? overrideHwnd]) async {
    final hwnd = overrideHwnd ??
        widget.targetHwnd ??
        InputSimulator.getActiveWindow();
    if (hwnd == 0) {
      setState(() => _status =
          'No target window. Switch to the app you want to edit first.');
      return;
    }

    final token = CaptureToken();
    setState(() {
      _isBusy = true;
      _captureToken = token;
      _status = mode == CaptureMode.selection
          ? 'Copying the selected text...'
          : 'Reading the window...';
      _rephrasedText = null;
    });

    final captureScreenshot =
        _includeScreenshot || widget.settings.aiCaptureScreenshot;
    if (captureScreenshot) {
      // Typecraft is on screen while the button is pressed, so it would be
      // photographed on top of the target. Hide first, then shoot.
      final wasVisible = await windowManager.isVisible();
      if (wasVisible) {
        await windowManager.hide();
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      try {
        final shot = await ScreenCaptureService.captureSelectionOrWindow(hwnd);
        _screenshot = shot?.pngBytes;
      } finally {
        if (wasVisible && mounted) await windowManager.show();
      }
    } else {
      _screenshot = null;
    }

    // Read the screenshot locally: the text goes into the prompt as a hint so
    // small or dense text is not misread, while the picture itself still
    // reaches the model unless the user switched that off.
    String? ocrText;
    if (_screenshot != null && !_sendScreenshotAsImage) {
      setState(() => _status = 'Reading text from the screenshot...');
      ocrText = await OcrService.readText(_screenshot!);
    }

    final read = await WindowTextReader.read(hwnd, token: token, mode: mode);
    _captureToken = null;

    if (!mounted) return;
    if (token.isCancelled) {
      setState(() => _isBusy = false);
      return;
    }

    final text = read.isEmpty ? null : read.text;

    // Send the image whenever OCR could not stand in for it: either the user
    // asked for the image, or local OCR found nothing to add.
    if (ocrText == null) _sendImageOverride = true;

    if (text == null && ocrText == null) {
      _setSourceText(null);
      setState(() {
        _isBusy = false;
        _status = read.warning ??
            'No text captured. Select text in the target window or type '
                'it below.';
      });
      return;
    }

    _setSourceText(mergeScreenshotText(text, ocrText));
    final capturedLength = text?.length ?? 0;
    final status = StringBuffer(
      'Captured $capturedLength characters from ${read.methodLabel}',
    );
    if (ocrText != null) {
      status.write(
        ' and read ${ocrText.length} characters from the screenshot',
      );
    } else if (_screenshot != null) {
      status.write(' and attached the screenshot');
    }
    final summary = '${status.toString()}.';
    setState(() {
      _isBusy = false;
      _status = summary;
    });
  }

  /// Whether the current screenshot should be attached as an image.
  bool get _sendScreenshotAsImage =>
      _sendImageOverride ?? widget.settings.aiScreenshotAsImage;

  /// Joins the captured selection and the text read from the screenshot.
  ///
  /// The OCR text is added as a hint under a marker, and only when it is new:
  /// an empty OCR result, a case-insensitive duplicate, or OCR that is merely
  /// part of the selection is dropped to keep the prompt clean.
  @visibleForTesting
  static String? mergeScreenshotText(String? captured, String? ocrText) {
    final source = captured?.trim() ?? '';
    final ocr = ocrText?.trim() ?? '';
    if (ocr.isEmpty) return source.isEmpty ? null : source;
    if (source.isEmpty) return ocr;

    final haystack = source.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final needle = ocr.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    if (haystack.contains(needle)) return source;

    return '$source\n\n'
        '--- TEXT READ FROM THE SCREENSHOT (may contain OCR mistakes) ---\n'
        '$ocr';
  }

  /// Asks the LLM to perform [task] on the source text (and screenshot).
  ///
  /// [refine] sends the previous result plus the follow-up remarks so the
  /// model keeps context between rounds.
  Future<void> _runTask(
    String task, {
    bool refine = false,
  }) async {
    final source = _sourceText?.trim() ?? '';
    final attachments = (_screenshot != null && _sendScreenshotAsImage)
        ? [LlmAttachment.screenshot(_screenshot!)]
        : const <LlmAttachment>[];
    if (source.isEmpty && attachments.isEmpty) {
      setState(() =>
          _status = 'Nothing to send. Capture or type text first.');
      return;
    }
    if (!widget.settings.hasLlmConfig) {
      setState(() =>
          _status = 'LLM not configured. Add URL and API key in Settings.');
      return;
    }

    final remarks = refine ? _remarksController.text.trim() : null;
    if (refine && (remarks == null || remarks.isEmpty)) {
      setState(() => _status =
          'Type a follow-up remark first, or pick another task above.');
      return;
    }

    final cancel = Completer<void>();
    setState(() {
      _isBusy = true;
      _llmCancel = cancel;
      _status = refine ? 'Refining with the LLM...' : 'Asking the LLM...';
    });

    try {
      final result = await LlmService(widget.settings).call(
        source,
        task: task,
        previousResult: refine ? _rephrasedText : null,
        remarks: remarks,
        attachments: attachments,
        cancel: cancel,
      );
      if (!mounted) return;
      if (result.isEmpty) {
        setState(() {
          _isBusy = false;
          _status = 'Error: the model returned an empty result.';
        });
        return;
      }
      setState(() {
        _rephrasedText = result;
        _lastTask = task;
        _isBusy = false;
        _status = refine
            ? 'Refined. Type, copy or keep it for reading.'
            : 'LLM response ready. Type, copy or keep it for reading.';
      });
      if (refine) _remarksController.clear();
    } on LlmCancelledException {
      if (!mounted) return;
      setState(() => _isBusy = false);
    } on LlmException catch (e) {
      if (!mounted) return;
      setState(() {
        _isBusy = false;
        _status = 'Error: ${e.message}';
      });
    } catch (e) {
      // Full details go to the debug console; the UI shows a short message.
      debugPrint('[AiView] LLM error: $e');
      if (!mounted) return;
      setState(() {
        _isBusy = false;
        _status = 'Error: request failed. See debug console for details.';
      });
    } finally {
      _llmCancel = null;
    }
  }

  Future<void> _approve({bool chatMode = false}) async {
    final text = _rephrasedText;
    if (text == null || text.isEmpty) return;
    if (_typing) return;

    var hwnd = widget.targetHwnd ?? 0;

    // The stored target was captured when the AI tab opened. Warn only when
    // some *other* application is in front — Typecraft itself being in front
    // is the normal case, since that is the app the button was pressed in.
    if (hwnd == 0) {
      hwnd = InputSimulator.getActiveWindow();
    } else {
      final active = InputSimulator.getActiveWindow();
      final someoneElseInFront = active != 0 &&
          active != hwnd &&
          active != await _ownWindowHandle();
      if (someoneElseInFront && !await _confirmBackgroundTarget(hwnd)) {
        return;
      }
    }

    if (hwnd == 0 || !InputSimulator.isUsableTarget(hwnd)) {
      setState(() => _status =
          'No target window to type into. Use Copy result instead.');
      return;

    }

    // Per-character typing at 8 ms is unusable past a few thousand
    // characters: a 50 000-character answer would take ~7 minutes, during
    // which the abort hotkey is the only way out. Long text is pasted with
    // one Ctrl+V instead.
    final usePaste = text.length > _pasteThreshold;

    final pasteLong = usePaste && widget.settings.aiPasteLongResults;
    // Above a few thousand characters, per-character typing at 8 ms takes
    // minutes, so pasting is the default. It is **not** forced: some
    // environments block clipboard pasting by policy while allowing typing,
    // so the user can choose to type instead.
    final typeSlowly = usePaste && !widget.settings.aiPasteLongResults;
    if (typeSlowly) {
      debugPrint('[AiView] typing ${text.length} characters one by one');
    }

    setState(() {
      _typing = true;
      _cancelTyping = false;
      _status = pasteLong
          ? 'Pasting ${text.length} characters into the target '
              '("Paste long results" is ON in Settings).'
          : typeSlowly
              ? 'Typing ${text.length} characters one by one '
                  '("Paste long results" is OFF in Settings).'
              : (chatMode
                  ? 'Typing into the target in chat mode...'
                  : 'Typing into the target window...');
    });

    // Hide for the duration, like the clipboard tab: this window used to sit
    // over the bottom-right of the target. Typing stops by itself when the
    // target loses focus, so nothing depends on it being visible.
    await windowManager.hide();

    final outcome = await TargetTypewriter.write(
      text,
      hwnd: hwnd,
      chatMode: chatMode,
      delayMs: 8,
      pasteLong: pasteLong,
      cancel: () => _cancelTyping,
    );

    final wasCancelled = _cancelTyping;

    if (!mounted) return;
    setState(() {
      _typing = false;
      _cancelTyping = false;
      switch (outcome) {
        case WriteOutcome.noFocus:
          _status = 'Error: the target window did not accept input (it may '
              'be read-only or blocked focus). Nothing was typed.';
        case WriteOutcome.stoppedEarly:
          _status = 'Typing stopped: the target window lost focus.';
        case WriteOutcome.cancelled:
        case WriteOutcome.done:
        case WriteOutcome.noTarget:
        case WriteOutcome.failed:
          if (wasCancelled) {
            _status =
                'Typing stopped. The result is still available to copy.';
          } else {
            _status = 'Text typed into the target window.';
          }
      }
    });
    await windowManager.show();
  }

  /// Handle of Typecraft's own window, or 0.
  ///
  /// Needed because "the active window is not the target" is only a problem
  /// when the active window belongs to *another* application. While the AI tab
  /// is open, Typecraft is the active window and that is expected.
  Future<int> _ownWindowHandle() async {
    try {
      final title = await windowManager.getTitle();
      return InputSimulator.findWindowByTitle(title);
    } catch (_) {
      return 0;
    }
  }

  /// Asks before typing into a window that is no longer in the foreground.
  ///
  /// Returns `true` when the user confirmed typing into [hwnd] anyway.
  Future<bool> _confirmBackgroundTarget(int hwnd) async {
    final title = InputSimulator.getWindowText(hwnd);
    final answer = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E2E),
        title: const Text(
          'The capture target is not in front',
          style: TextStyle(color: Color(0xFFCDD6F4), fontSize: 13),
        ),
        content: Text(
          'The text would be typed into:\n\n${title.isEmpty ? '(untitled)' : title}'
          '\n\nThat window is not the one you are using now. Typing into it '
          'will bring it to the front.',
          style: const TextStyle(color: Color(0xFFA6ADC8), fontSize: 11),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Type there anyway'),
          ),
        ],
      ),
    );
    return answer ?? false;
  }

  /// Whether the captured target can receive typed text at all.
  bool get _targetAcceptsInput {
    final hwnd = widget.targetHwnd ?? 0;
    return hwnd != 0 && InputSimulator.isUsableTarget(hwnd);
  }

  Future<void> _copyResult() async {
    final text = _rephrasedText;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _status = 'Result copied to the clipboard.');
  }

  /// Keeps the result on screen for reading and dismisses the typing actions,
  /// so a read-only question does not end in an Approve prompt.
  void _keepForReading() {
    setState(() => _status =
        'Result kept for reading. It is not typed anywhere — copy it if '
        'you need it.');
  }

  bool _busyOrTyping() => _isBusy || _typing;

  /// Whether a capture, LLM request or approval is running right now.
  bool get isBusy => _isBusy || _typing;

  /// Whether an approval is currently typing into the target window.
  bool get isTyping => _typing;

  /// Stops an approval that is typing into the target.
  ///
  /// Called from the global abort hotkey, so it must work while Typecraft is
  /// hidden — which is exactly when typing happens. Returns `true` when there
  /// was something to stop.
  bool abortTyping() {
    if (!_typing) return false;
    _cancelTyping = true;
    return true;
  }

  bool _isTypingHint() => _typing;

  void _reset() {
    _captureToken?.cancel();
    final cancel = _llmCancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    _setSourceText(null);
    setState(() {
      _rephrasedText = null;
      _screenshot = null;
      _sendImageOverride = null;
      _modeOverride = null;
      _status = null;
      _isBusy = false;
    });
    _remarksController.clear();
  }

  @override
  Widget build(BuildContext context) {
    final canScreenshot =
        _includeScreenshot || widget.settings.aiCaptureScreenshot;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildCaptureRow(),
          if (_isBusy) ...[
            const SizedBox(height: 10),
            const LinearProgressIndicator(minHeight: 2),
          ],
          const SizedBox(height: 10),
          _buildSourceEditor(),
          const SizedBox(height: 10),
          _buildScreenshotRow(canScreenshot),
          if (_screenshot != null) ...[
            const SizedBox(height: 8),
            _buildScreenshotPreview(),
          ],
          const SizedBox(height: 12),
          _buildTaskPicker(),
          if (_rephrasedText != null) ...[
            const SizedBox(height: 14),
            const Text(
              'LLM result',
              style: TextStyle(
                color: Color(0xFF89B4FA),
                fontSize: 10,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF181825),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF89B4FA)),
              ),
              child: SelectableText(
                _rephrasedText!,
                style: const TextStyle(
                  color: Color(0xFFCDD6F4),
                  fontSize: 11,
                ),
              ),
            ),
            if (_isBusy) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(minHeight: 2),
            ],
            const SizedBox(height: 10),
            TextField(
              controller: _remarksController,
              focusNode: _remarksFocus,
              minLines: 1,
              maxLines: 3,
              style: const TextStyle(color: Color(0xFFCDD6F4), fontSize: 11),
              onSubmitted: (_) => _runTask(_currentTask(), refine: true),
              decoration: InputDecoration(
                hintText: 'Follow-up: e.g. "make it shorter", "more formal"',
                hintStyle: const TextStyle(
                  color: Color(0xFF585B70),
                  fontSize: 11,
                ),
                filled: true,
                fillColor: const Color(0xFF181825),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                suffixIcon: IconButton(
                  tooltip: 'Refine',
                  icon: const Icon(
                    Icons.send,
                    size: 14,
                    color: Color(0xFF89B4FA),
                  ),
                  onPressed:
                      _isBusy ? null : () => _runTask(_currentTask(), refine: true),
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFF45475A)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFF89B4FA)),
                ),
              ),
            ),
            const SizedBox(height: 10),
            if (_isTypingHint()) ...[
              const LinearProgressIndicator(minHeight: 2),
              const SizedBox(height: 10),
            ],
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFA6E3A1),
                      foregroundColor: const Color(0xFF1E1E2E),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    onPressed: (_isBusy || _typing) ? null : () => _approve(),
                    icon: const Icon(Icons.check, size: 16),
                    label: Text(_targetAcceptsInput
                        ? 'Replace selection'
                        : 'Type result'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFFA6ADC8),
                      side: const BorderSide(color: Color(0xFF45475A)),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    onPressed: (_isBusy || _typing) ? null : _copyResult,
                    icon: const Icon(Icons.copy, size: 14),
                    label: const Text('Copy'),
                  ),
                ),
              ],
            ),
            if (_targetAcceptsInput) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF89B4FA),
                        side: const BorderSide(color: Color(0xFF45475A)),
                        padding: const EdgeInsets.symmetric(vertical: 8),
                      ),
                      onPressed: (_isBusy || _typing)
                          ? null
                          : () => _approve(chatMode: true),
                      icon: const Icon(Icons.chat_bubble_outline, size: 13),
                      label: const Text(
                        'Type as chat',
                        style: TextStyle(fontSize: 10),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFFA6ADC8),
                        side: const BorderSide(color: Color(0xFF45475A)),
                        padding: const EdgeInsets.symmetric(vertical: 8),
                      ),
                      onPressed: (_busyOrTyping()) ? null : _keepForReading,
                      icon: const Icon(Icons.menu_book, size: 13),
                      label: const Text(
                        'Keep for reading',
                        style: TextStyle(fontSize: 10),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'Type as chat sends line breaks as Shift+Enter (Webex, Teams, '
                'Slack). Replace types real line breaks (Notepad, e-mail).',
                style: TextStyle(color: Color(0xFF585B70), fontSize: 9),
              ),
            ] else ...[
              const SizedBox(height: 6),
              const Text(
                'The captured window cannot take typed text, so Copy is the '
                'only output here. Press Ctrl+Shift+Space from the app you '
                'want to fill to target it.',
                style: TextStyle(color: Color(0xFFF9E2AF), fontSize: 9),
              ),
            ],
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  _status ?? '',
                  style: TextStyle(
                    color: _status != null && _status!.startsWith('Error')
                        ? const Color(0xFFE78284)
                        : const Color(0xFFA6ADC8),
                    fontSize: 11,
                  ),
                ),
              ),
              if (_sourceText != null || _rephrasedText != null)
                TextButton(
                  onPressed: _isBusy ? null : _reset,
                  child: const Text(
                    'Clear',
                    style: TextStyle(color: Color(0xFFA6ADC8), fontSize: 10),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Capture-mode chips plus the capture button.
  ///
  /// The mode decides *what* is read from the focused window: the
  /// highlighted text, or the whole document (Word via UI Automation, other
  /// apps via select-all). It survives until the app restarts, so the last
  /// choice is remembered in Settings.
  Widget _buildCaptureRow() {
    final mode = _captureMode;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            for (final option in CaptureMode.values) ...[
              Expanded(
                child: _ModeChip(
                  label: switch (option) {
                    CaptureMode.auto => 'Auto',
                    CaptureMode.selection => 'Selection',
                    CaptureMode.window => 'Whole window',
                  },
                  selected: option == mode,
                  onTap: _isBusy
                      ? null
                      : () => setState(() => _modeOverride = option),
                ),
              ),
              if (option != CaptureMode.values.last) const SizedBox(width: 6),
            ],
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF89B4FA),
                  foregroundColor: const Color(0xFF1E1E2E),
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: _isBusy ? null : () => _capture(),
                icon: const Icon(Icons.content_paste_go, size: 16),
                label: Text(
                  mode == CaptureMode.selection
                      ? 'Capture selection'
                      : 'Capture window text',
                ),
              ),
            ),
            if (_isBusy) ...[
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFE78284),
                  foregroundColor: const Color(0xFF1E1E2E),
                  padding: const EdgeInsets.symmetric(
                    vertical: 10,
                    horizontal: 12,
                  ),
                ),
                onPressed: _stop,
                icon: const Icon(Icons.stop, size: 16),
                label: const Text('Stop'),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Text(
          switch (mode) {
            CaptureMode.auto => 'Reads the whole document when it can '
                '(Word), otherwise the selected text, otherwise select-all.',
            CaptureMode.selection => 'Copies only the text you highlighted. '
                'Nothing is typed into the window.',
            CaptureMode.window => 'Selects everything (Ctrl+A) and copies it, '
                'so the whole document is used — also beyond the fold.',
          },
          style: const TextStyle(color: Color(0xFF585B70), fontSize: 9),
        ),
        const SizedBox(height: 2),
        // Long results go back into the target either way; the user needs to
        // see which one before pressing Approve, because a paste can be
        // blocked by policy while typing is allowed.
        Text(
          widget.settings.aiPasteLongResults
              ? 'Long results (>3 000 chars): pasted. Change in Settings.'
              : 'Long results (>3 000 chars): typed character by character.',
          style: const TextStyle(color: Color(0xFF6C7086), fontSize: 9),
        ),
      ],
    );
  }


  ///
  /// Chips run a preset immediately; anything typed in the box overrides the
  /// presets, so the user can ask for summaries, translations, replies, etc.
  Widget _buildTaskPicker() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final preset in _presets)
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFCDD6F4),
                  side: const BorderSide(color: Color(0xFF45475A)),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                onPressed: _isBusy ? null : () => _runTask(preset.task),
                child: Text(
                  preset.label,
                  style: const TextStyle(fontSize: 10),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _taskController,
                enabled: !_isBusy,
                style: const TextStyle(
                  color: Color(0xFFCDD6F4),
                  fontSize: 11,
                ),
                onSubmitted: (_) => _runTask(_currentTask()),
                decoration: InputDecoration(
                  hintText: 'What should I do? e.g. summarize, reply politely',
                  hintStyle: const TextStyle(
                    color: Color(0xFF585B70),
                    fontSize: 11,
                  ),
                  filled: true,
                  fillColor: const Color(0xFF181825),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: const BorderSide(color: Color(0xFF45475A)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: const BorderSide(color: Color(0xFF89B4FA)),
                  ),
                ),
              ),
            ),
            if (_isBusy || _typing) ...[
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFE78284),
                  foregroundColor: const Color(0xFF1E1E2E),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                ),
                onPressed: _stop,
                icon: const Icon(Icons.stop, size: 16),
                label: const Text('Stop'),
              ),
            ] else ...[
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF89B4FA),
                  foregroundColor: const Color(0xFF1E1E2E),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                ),
                onPressed: () => _runTask(_currentTask()),
                icon: const Icon(Icons.play_arrow, size: 16),
                label: const Text('Run'),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildSourceEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Source text',
          style: TextStyle(
            color: Color(0xFFA6ADC8),
            fontSize: 10,
            fontWeight: FontWeight.bold,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _sourceController,
          minLines: 3,
          maxLines: 8,
          onChanged: (value) => _sourceText = value,
          style: const TextStyle(color: Color(0xFFCDD6F4), fontSize: 11),
          decoration: InputDecoration(
            hintText: 'Capture a selection, or type/paste text here.',
            hintStyle: const TextStyle(
              color: Color(0xFF585B70),
              fontSize: 11,
            ),
            filled: true,
            fillColor: const Color(0xFF181825),
            contentPadding: const EdgeInsets.all(10),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFF45475A)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFF89B4FA)),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildScreenshotRow(bool canScreenshot) {
    final asImage = _sendScreenshotAsImage;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            SizedBox(
              height: 24,
              width: 24,
              child: Checkbox(
                value: canScreenshot,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.compact,
                onChanged: _isBusy
                    ? null
                    : (value) => setState(() {
                          _includeScreenshot = value ?? false;
                          if (!canScreenshot) _screenshot = null;
                        }),
              ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: GestureDetector(
                onTap: _isBusy
                    ? null
                    : () => setState(() {
                          _includeScreenshot = !canScreenshot;
                          if (!_includeScreenshot) _screenshot = null;
                        }),
                child: const Text(
                  'Attach a screenshot of the selected area',
                  style: TextStyle(color: Color(0xFFA6ADC8), fontSize: 10),
                ),
              ),
            ),
          ],
        ),
        if (canScreenshot)
          Padding(
            padding: const EdgeInsets.only(left: 28),
            child: Row(
              children: [
                SizedBox(
                  height: 20,
                  width: 20,
                  child: Checkbox(
                    value: asImage,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    onChanged: _isBusy
                        ? null
                        : (value) => setState(
                              () => _sendImageOverride = value ?? false,
                            ),
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: GestureDetector(
                    onTap: _isBusy
                        ? null
                        : () => setState(() => _sendImageOverride = !asImage),
                    child: Text(
                      asImage
                          ? 'Send local OCR text only (no image)'
                          : 'Attach the image and the local OCR text',
                      style: const TextStyle(
                        color: Color(0xFF9399B2),
                        fontSize: 9,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildScreenshotPreview() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Stack(
        children: [
          Container(
            constraints: const BoxConstraints(maxHeight: 110),
            width: double.infinity,
            color: const Color(0xFF181825),
            child: Image.memory(
              _screenshot!,
              fit: BoxFit.contain,
              alignment: Alignment.topCenter,
            ),
          ),
          Positioned(
            right: 2,
            top: 2,
            child: InkWell(
              onTap: () => setState(() => _screenshot = null),
              child: const CircleAvatar(
                radius: 9,
                backgroundColor: Color(0xCC1E1E2E),
                child: Icon(Icons.close, size: 11, color: Color(0xFFCDD6F4)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Future<bool> typeUsername() async => false;

  @override
  Future<bool> typePassword() async => false;
}

/// Small pill used to pick the capture mode.
class _ModeChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback? onTap;

  const _ModeChip({
    required this.label,
    required this.selected,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 6),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF313244) : const Color(0xFF181825),
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: selected ? const Color(0xFF89B4FA) : const Color(0xFF45475A),
          ),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 10,
            color: selected ? const Color(0xFF89B4FA) : const Color(0xFFA6ADC8),
            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
          ),
        ),
      ),
    );
  }
}
