import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import 'package:type_the_clipboard/core/keyboard_navigable.dart';
import 'package:type_the_clipboard/input_simulator.dart';
import 'package:type_the_clipboard/services/llm_service.dart';
import 'package:type_the_clipboard/services/ocr_service.dart';
import 'package:type_the_clipboard/services/screen_capture_service.dart';
import 'package:type_the_clipboard/services/settings_service.dart';
import 'package:type_the_clipboard/services/snip_service.dart';
import 'package:type_the_clipboard/services/text_extractor.dart';
import 'package:type_the_clipboard/services/target_typewriter.dart';
import 'package:type_the_clipboard/services/window_text_reader.dart';
import 'package:type_the_clipboard/views/screenshot_viewer.dart';

/// AI rephrase view: capture text (and optionally a screenshot) from the
/// active window, send it to an LLM, refine it with follow-up remarks, then
/// type the approved result back into the target window.
class AiView extends StatefulWidget {
  final SettingsService settings;
  final String? targetTitle;
  final int? targetHwnd;

  /// Whether the AI tab is currently shown in a near-screen window.
  final bool maximised;

  /// Asks the shell to switch between the small panel and the near-screen
  /// window.
  final Future<void> Function(bool)? onMaximisedChanged;

  /// Enlarges the window for the snip picker, and puts it back afterwards.
  ///
  /// Dragging a rectangle over a 360 px panel is guesswork, so the panel is
  /// grown while the picker is open. This only changes the window's size; the
  /// picture inside is the ordinary window capture.
  final Future<void> Function()? enlargeWindow;
  final Future<void> Function()? restoreWindow;

  const AiView({
    super.key,
    required this.settings,
    this.targetTitle,
    this.targetHwnd,
    this.maximised = false,
    this.onMaximisedChanged,
    this.enlargeWindow,
    this.restoreWindow,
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

  /// The capped picture used only for local OCR of the attachment.
  ///
  /// `_screenshot` is what the user sees and what is sent: the whole window.
  /// OCR runs on this smaller copy because it is faster and its text is only a
  /// hint — but the attachment must never be the small one, or the user is shown
  /// a truncated picture and cannot tell what the model received.
  Uint8List? _ocrHintPng;
  bool _includeScreenshot = false;

  /// Whether the user confirmed the OCR text currently in the source.
  ///
  /// Reset on every capture and whenever the source is edited, so a tick made
  /// for one image can never authorise a different one. OCR misreads `/` as
  /// `l`, `@` as `a` and `0` as `O`, and an answer built on such a decoy is
  /// confidently wrong, so the tick is a per-text gate rather than a setting.
  bool _ocrAcknowledged = false;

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
    // A new capture is a new image: any earlier confirmation does not apply.
    _ocrAcknowledged = false;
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

  /// Handles the "Read window" button.
  ///
  /// Two steps, in the order a user expects: text first, picture only when the
  /// text path found nothing. It used to be two buttons in two places, and the
  /// user had to know which one had the fallback; now there is one.
  Future<void> _readWindow() async {
    final hwnd = widget.targetHwnd ?? InputSimulator.getActiveWindow();
    if (hwnd == 0) {
      setState(() => _status =
          'No target window. Pick one in the bar above, or switch to the app '
          'you want to read.');
      return;
    }
    await captureOnly(hwnd);
    // The text readers drive the target (focus, Ctrl+A, Ctrl+C). The picture
    // reader does not need anything in front, but it must not photograph this
    // panel either — `_snip` hides the window for the capture itself.
    if (mounted && takeOfferSnip()) {
      await beginSnipFromScreen();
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
  ///
  /// When no text can be read at all, the snip is offered (step 4).
  Future<void> captureOnly(int hwnd) async {
    // The hotkey path (`_showClipboardOrCaptureSelection`) shows this panel
    // while the read is still running, so the user sees what is happening.
    // The first `setState` inside `_captureCore` is where that starts; this
    // call is deliberately not hidden behind a modal.
    await _captureCore(CaptureMode.auto, hwnd, offerSnipOnFailure: true);
  }

  /// Whether a capture is currently running. The shell reads this to decide
  /// whether a hotkey press still has a visible "Reading the window…" state.
  bool get isCapturing => _isBusy;

  /// Takes the choice that starts step 4, skipping the text capture.
  ///
  /// Called by the shell after it has settled the window, so the user sees
  /// Typecraft and an ordinary dialog instead of a full-screen overlay opening
  /// by itself out of a hotkey press.
  Future<void> beginSnipFromScreen({bool targetMayBeBehindThisWindow = true}) {
    return _snip(targetMayBeBehindThisWindow: targetMayBeBehindThisWindow);
  }

  /// Whether the last text capture found nothing, so step 4 should follow.
  ///
  /// The shell reads this instead of reacting to a status string: one path,
  /// one decision, and a button press can reuse it.
  bool takeOfferSnip() {
    final offer = _offerSnipAfterCapture;
    _offerSnipAfterCapture = false;
    return offer;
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

  Future<void> _captureWith(
    CaptureMode mode, [
    int? overrideHwnd,
  ]) async {
    await _captureCore(mode, overrideHwnd, offerSnipOnFailure: false);
  }

  Future<void> _captureCore(
    CaptureMode mode,
    int? overrideHwnd, {
    required bool offerSnipOnFailure,
  }) async {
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
          : 'Reading the window... this can take a few seconds '
              '(Ctrl+C on the target, then done).';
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
        // Two pictures, deliberately:
        //
        // * `captureSelectionOrWindow` is capped at 720 px and is what local
        //   OCR reads. It is a hint for the model, so a small picture is fine
        //   and keeps the PowerShell round trip short.
        // * the attachment is the **whole window**. Using the capped picture
        //   here cut a maximised window in half — the attached image showed
        //   30 of 64 lines while the text reached line 62, because the OCR ran
        //   on the capped copy and the user could not see what was sent.
        final hint = await ScreenCaptureService.captureSelectionOrWindow(hwnd);
        final full = await ScreenCaptureService.captureWindow(hwnd);
        _screenshot = (full ?? hint)?.pngBytes;
        _ocrHintPng = hint?.pngBytes;
      } finally {
        if (wasVisible && mounted) await windowManager.show();
      }
    } else {
      _screenshot = null;
      _ocrHintPng = null;
    }

    // Read the screenshot locally: the text goes into the prompt as a hint so
    // small or dense text is not misread, while the picture itself still
    // reaches the model unless the user switched that off.
    String? ocrText;
    if (_screenshot != null && !_sendScreenshotAsImage) {
      setState(() => _status = 'Reading text from the screenshot...');
      ocrText = await OcrService.readText(_ocrHintPng ?? _screenshot!);
    }

    if (mounted) {
      setState(() => _status = 'Reading the window text...');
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
        _status = read.warning ?? 'No text captured.';
      });
      // Step 4: the application shows no text that can be copied, so offer to
      // read it from the screen instead of leaving a dead end. This is the only
      // path where the snip runs on its own, and it runs only because every
      // text strategy already failed.
      if (offerSnipOnFailure && hwnd != 0) {
        _offerSnipAfterCapture = true;
      }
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

  /// Set when the last capture read nothing, so the shell can offer step 4
  /// **after** it has shown the window.
  ///
  /// Opening the overlay from inside `captureOnly` meant the picker only
  /// appeared once the text chain had finished focusing the target and fishing
  /// through it, which takes seconds. By then the user had moved on, so the
  /// picker described a window they were no longer in — and, because the chain
  /// *focuses the target*, that window was on top of Typecraft anyway.
  bool _offerSnipAfterCapture = false;

  /// Whether the current screenshot should be attached as an image.
  bool get _sendScreenshotAsImage =>
      _sendImageOverride ?? widget.settings.aiScreenshotAsImage;

  /// Reads the target application from the screen, on the user's terms.
  /// Reads part of the target window with OCR.
  ///
  /// This is step 4, the manual fallback for windows that expose no copyable
  /// text. It is intentionally small: the window is captured with the same code
  /// the screenshot attachment uses, the resulting picture is shown in a normal
  /// dialog, the user drags a rectangle over it, and the crop is OCR'd.
  ///
  /// Earlier revisions captured the desktop, resized Typecraft to a full-screen
  /// window, froze the screen and drew the picture in an overlay. All of that
  /// failed on a real desktop while the plain window screenshot kept working, so
  /// it was removed rather than repaired: the snip now uses only proven parts.
  Future<void> _snip({bool targetMayBeBehindThisWindow = false}) async {
    final hwnd = widget.targetHwnd ?? InputSimulator.getActiveWindow();
    if (hwnd == 0) {
      setState(() => _status =
          'No target window. Switch to the app you want to read first.');
      return;
    }
    // ---------------------------------------------------------------------
    // Deliberately NOT hiding the window here.
    //
    // `SnipService.snip` now does its OWN short hide (`hideWindow`), only for
    // the one whole-window capture where the GDI fallback would otherwise
    // photograph this panel (bottom-right) instead of the target. The old
    // code hid the window for the WHOLE snip -- including the crop dialog --
    // and showed it again only in `finally` after the user had answered. In a
    // hotkey path the window could be behind the target at that point, so it
    // stayed behind (or appeared to "minimize to tray") while the picker sat
    // there; then opening the app showed the picker waiting. One hide, in the
    // one place that needs it, and the picker is never opened on a hidden
    // window.
    // ---------------------------------------------------------------------
    final result = await SnipService.snip(
      context,
      hwnd: hwnd,
      title: widget.targetTitle,
      enlargeWindow: widget.enlargeWindow,
      restoreWindow: widget.restoreWindow,
      hideWindow: windowManager.hide,
      showWindow: () async {
        if (!mounted) return;
        await windowManager.show();
        await windowManager.focus();
      },
    );

    if (!mounted) return;
    // The crop dialog was answered; make sure the panel is what the user
    // lands on, whichever window the read chain may have focused.
    await windowManager.show();
    await windowManager.focus();
    _applySnip(result);
  }

  /// Puts a snip into the Source, or explains why there is nothing to put.
  ///
  /// A cropped snip **replaces** the read of the window, because that is what
  /// the user asked for by cropping: the area they picked is the subject.
  void _applySnip(SnipResult? snip) {
    if (!mounted) return;
    if (snip == null) {
      setState(() => _status = 'Snip cancelled.');
      return;
    }

    _screenshot = snip.pngBytes;
    // A snip is already exactly the pixels the user picked, so sending the
    // image adds nothing and costs a vision request; the OCR text is the point.
    _sendImageOverride = false;

    if (snip.isEmpty) {
      // Nothing was read, so the picture is the only source left to send.
      setState(() {
        _ocrAcknowledged = false;
        _sendImageOverride = true;
        _status = 'No text found in the snip (OCR read nothing). The image '
            'is attached so the model can look at it.';
      });
      return;
    }

    _setSourceText(mergeScreenshotText(_sourceText, snip.text));
    setState(() {
      _status = 'Read ${snip.text.length} characters from the snip. '
          'Check the text and tick the box before you run a task.';
      _rephrasedText = null;
    });
  }
  /// Marker that precedes text read from an image.
  ///
  /// Public so the Run gate and the tests can look for it without duplicating
  /// the string. OCR is lossy (`/`, `@`, `l` vs `1`), so this text must be
  /// reviewed before it is sent, not silently trusted.
  static const String ocrMarker =
      '--- TEXT READ FROM THE SCREENSHOT (may contain OCR mistakes) ---';

  /// Whether [source] contains text read from an image that the user has not
  /// yet confirmed.
  @visibleForTesting
  static bool hasUnconfirmedOcr(String? source, {required bool acknowledged}) {
    if (source == null) return false;
    if (acknowledged) return false;
    return source.contains(ocrMarker);
  }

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

    return '$source\n\n$ocrMarker\n$ocr';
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
    // OCR text is a guess: it drops symbols and confuses l/1 and O/0. Sending
    // it unreviewed produces confident answers built on a plausible decoy, so
    // the user confirms it first. Typing in the box clears the marker, which
    // is the natural way to acknowledge a small correction.
    if (hasUnconfirmedOcr(source, acknowledged: _ocrAcknowledged)) {
      setState(() => _status =
          'The source contains text read from an image. Check it and tick '
          '"I have checked this text" before sending.');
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
      _ocrHintPng = null;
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
          _buildHeader(),
          const SizedBox(height: 6),
          const SizedBox(height: 8),
          _buildCaptureRow(),
          if (_isBusy) ...[
            const SizedBox(height: 8),
            _buildBusyBanner(),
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

  /// Progress banner that sits where the eye lands after the hotkey.
  ///
  /// The status line at the bottom of the view was below the fold on the
  /// 360×520 panel, so a long read looked like the app had ignored the
  /// hotkey. This mirrors [_status] at the top, with the progress bar and a
  /// Stop button, for as long as a capture or request is running.
  Widget _buildBusyBanner() {
    final capturing = _captureToken != null;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      decoration: BoxDecoration(
        color: const Color(0xFF181825),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFF89B4FA)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.6),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _status ?? (capturing ? 'Reading the window...' : 'Working...'),
                  style: const TextStyle(
                    color: Color(0xFFCDD6F4),
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFE78284),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 24),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: _stop,
                child: const Text('Stop', style: TextStyle(fontSize: 10)),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const LinearProgressIndicator(minHeight: 2),
          if (capturing) ...[
            const SizedBox(height: 6),
            const Text(
              'Reading text from the target window. Apps that only copy via '
              'the clipboard take a few seconds. You can press Stop.',
              style: TextStyle(color: Color(0xFF9399B2), fontSize: 9),
            ),
          ],
        ],
      ),
    );
  }

  /// The two ways to fill the Source, side by side.
  ///
  /// They are different captures, not two settings of one:
  ///
  /// * **Read selected text** copies the text the application itself has
  ///   highlighted. Cheap, exact, never touches the screen.
  /// * **Read window** asks for the text first and falls back to the picture:
  ///   it runs the whole strategy chain (UI Automation, Office, clipboard) and
  ///   offers the snip when the window shows no copyable text at all
  ///   (pictures, PDF viewers, remote desktops).
  ///
  /// "Read window" is the only read button in the application. The target bar
  /// used to carry a second one with the same behaviour under the name "Read",
  /// which made the user guess which of the two had the picture fallback.
  Widget _buildCaptureRow() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
                label: const Text(
                  'Read selected text',
                  overflow: TextOverflow.ellipsis,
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
            ] else ...[
              const SizedBox(width: 8),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFCDD6F4),
                  side: const BorderSide(color: Color(0xFFA6E3A1)),
                  padding: const EdgeInsets.symmetric(
                    vertical: 10,
                    horizontal: 10,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: _readWindow,
                icon: const Icon(Icons.download, size: 15),
                label: const Text(
                  'Read window',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          'Read window takes the text; if the window has none, it reads the '
          'picture instead.',
          style: TextStyle(color: Color(0xFF585B70), fontSize: 9),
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

  /// Header row: the panel title on the left, the window-size toggle on the
  /// right.
  ///
  /// The 360 px panel is right for pasting a password and wrong for reading OCR
  /// text or checking an image before paying for a vision request, so the AI tab
  /// can borrow more of the screen. The choice lasts only for the session: the
  /// small panel is the expected shape on the next start.
  Widget _buildHeader() {
    final maximised = widget.maximised;
    return Row(
      children: [
        const Expanded(
          child: Text(
            'AI',
            style: TextStyle(
              color: Color(0xFF89B4FA),
              fontSize: 10,
              fontWeight: FontWeight.bold,
              letterSpacing: 1,
            ),
          ),
        ),
        Tooltip(
          message: maximised ? 'Back to the small panel' : 'Use more of the screen',
          child: InkWell(
            onTap: widget.onMaximisedChanged == null
                ? null
                : () => widget.onMaximisedChanged!(!maximised),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Icon(
                maximised ? Icons.close_fullscreen : Icons.open_in_full,
                size: 13,
                color: const Color(0xFFA6ADC8),
              ),
            ),
          ),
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
          onChanged: (value) => setState(() {
            _sourceText = value;
            // Deleting the marker is a correction, not an unconfirmed read: the
            // OCR block is gone from the text, so there is nothing left to
            // acknowledge. Clearing the tick here made the checkbox spring back
            // to empty one frame after the user ticked it, so Run stayed
            // blocked unless the marker was deleted by hand first.
          }),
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
        if ((_sourceText ?? '').contains(ocrMarker)) ...[
          const SizedBox(height: 6),
          _buildOcrAcknowledgement(),
        ],
      ],
    );
  }

  /// Checkbox that unlocks Run for text read from an image.
  ///
  /// Shown only while the source still carries [ocrMarker]. Deleting the
  /// marker (or the OCR block under it) is an equally valid acknowledgement
  /// and hides this row, which is why the tick is not a setting: it applies to
  /// this text and no other.
  Widget _buildOcrAcknowledgement() {
    return Row(
      children: [
        SizedBox(
          height: 24,
          width: 24,
          child: Checkbox(
            value: _ocrAcknowledged,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
            onChanged: (value) =>
                setState(() => _ocrAcknowledged = value ?? false),
          ),
        ),
        const SizedBox(width: 4),
        const Expanded(
          child: Text(
            "I've checked this text — OCR can misread / @ 0 O l 1",
            style: TextStyle(color: Color(0xFFF9E2AF), fontSize: 10),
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
                          if (!canScreenshot) {
                            _screenshot = null;
                            _ocrHintPng = null;
                          }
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
                          if (!_includeScreenshot) {
                            _screenshot = null;
                            _ocrHintPng = null;
                          }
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Stack(
            children: [
              // Clicking the preview opens the image at full size: the one
              // reliable way to confirm exactly what a vision request will send
              // before spending it.
              Tooltip(
                message: 'Click to view full size',
                child: InkWell(
                  onTap: _showScreenshotFullSize,
                  child: Container(
                    width: double.infinity,
                    color: const Color(0xFF181825),
                    // Sized from the *image's* aspect ratio, not the panel's.
                    // A full-width box with `maxHeight` lets a 16:9 screenshot
                    // fill the width and overflow — Image.memory centres and
                    // shrinks it, which cut off the bottom half and made it look
                    // as if only the top had been captured.
                    child: _ScreenshotPreviewImage(
                      bytes: _screenshot!,
                      maxHeight: 110,
                    ),
                  ),
                ),
              ),
              Positioned(
                right: 2,
                top: 2,
                child: InkWell(
                  onTap: () => setState(() {
                    _screenshot = null;
                    _ocrHintPng = null;
                  }),
                  child: const CircleAvatar(
                    radius: 9,
                    backgroundColor: Color(0xCC1E1E2E),
                    child: Icon(Icons.close, size: 11, color: Color(0xFFCDD6F4)),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 4),
        InkWell(
          onTap: _showScreenshotFullSize,
          child: Text(
            _sendScreenshotAsImage
                ? 'The image will be sent to the model — click to check it'
                : 'The image will NOT be sent (OCR text only) — click to check',
            style: TextStyle(
              color: _sendScreenshotAsImage
                  ? const Color(0xFFA6E3A1)
                  : const Color(0xFF9399B2),
              fontSize: 9,
            ),
          ),
        ),
      ],
    );
  }

  /// Shows the attached screenshot at full size.
  ///
  /// The viewer must not be bounded by Typecraft's 360 px panel: proving that
  /// the text in the image is legible is the whole point, and a 110 px preview
  /// cannot do it. It opens in the app's own window, zoomable.
  ///
  /// Deliberately in-app instead of handing the file to Windows Photos:
  /// launching another process would steal focus from the target window (and
  /// fail outright where external apps are blocked, as under Citrix), while
  /// the question being answered — "is this what will be sent?" — needs only
  /// the picture and its fate.
  Future<void> _showScreenshotFullSize() async {
    final image = _screenshot;
    if (image == null) return;

    final size = await readPngSize(image);
    if (size == null || size.width <= 0 || size.height <= 0) return;

    // The viewer is worth nothing at 360 px wide, so the window is enlarged for
    // it and put back afterwards — the same treatment the snip picker gets.
    await widget.enlargeWindow?.call();
    ViewerResult? result;
    try {
      if (!mounted) return;
      result = await _presentScreenshotViewer(
        context,
        image,
        size.width,
        size.height,
      );
    } finally {
      await widget.restoreWindow?.call();
    }
    if (result?.region == null) return;
    await _applyViewerCrop(image, result!.region!);
  }

  /// Crops the attached picture and re-reads the area the user kept.
  ///
  /// This exists so a wrong or too-wide attachment does not mean going back to
  /// the window: capture, focus and Ctrl+A all happen again otherwise, and the
  /// window may have moved or changed by then. The crop is local, instant, and
  /// gives exactly the pixels that were picked.
  ///
  /// The Source is **replaced**, not appended: a crop is a narrower question
  /// about the same picture, so two readings side by side would contradict each
  /// other in the prompt.
  Future<void> _applyViewerCrop(
    Uint8List original,
    math.Rectangle<int> region,
  ) async {
    final crop = ScreenCaptureService.cropPng(original, null, region);
    if (crop == null) {
      setState(() => _status = 'Could not crop the picture.');
      return;
    }
    setState(() {
      _screenshot = crop.pngBytes;
      _ocrHintPng = crop.pngBytes;
      _status = 'Reading text from the cropped picture...';
    });

    final text = (await OcrService.readText(crop.pngBytes) ?? '').trim();
    if (!mounted) return;

    if (text.isEmpty) {
      // The picture is still the crop the user chose, so keep it and say so.
      setState(() {
        _ocrAcknowledged = false;
        _status = 'Cropped to ${crop.width} × ${crop.height} px. No text was '
            'read from it, so the source was left unchanged.';
      });
      return;
    }

    _setSourceText(text);
    setState(() {
      _status = 'Cropped to ${crop.width} × ${crop.height} px and read '
          '${text.length} characters. Check the text and tick the box before '
          'you run a task.';
      _rephrasedText = null;
    });
  }

  /// Draws the zoomable viewer and the sentence that says what will be sent.
  Future<ViewerResult?> _presentScreenshotViewer(
    BuildContext hostContext,
    Uint8List image,
    int width,
    int height,
  ) {
    return showDialog<ViewerResult>(
      context: hostContext,
      barrierColor: Colors.black,
      useSafeArea: false,
      builder: (context) => ScreenshotViewer(
        image: image,
        imageWidth: width,
        imageHeight: height,
        willSend: _sendScreenshotAsImage,
      ),
    );
  }

  @override
  Future<bool> typeUsername() async => false;

  @override
  Future<bool> typePassword() async => false;
}

/// Shows a screenshot in a box that fits [maxHeight], keeping its shape.
///
/// The size has to come from the decoded image, and decoding a PNG on the UI
/// thread to ask for it would block the panel, so this uses the header Flutter
/// can read without decoding: `ImageDescriptor` parses the header only.
class _ScreenshotPreviewImage extends StatefulWidget {
  final Uint8List bytes;
  final double maxHeight;

  const _ScreenshotPreviewImage({
    required this.bytes,
    required this.maxHeight,
  });

  @override
  State<_ScreenshotPreviewImage> createState() =>
      _ScreenshotPreviewImageState();
}

class _ScreenshotPreviewImageState extends State<_ScreenshotPreviewImage> {
  Size? _size;

  @override
  void initState() {
    super.initState();
    _readSize();
  }

  @override
  void didUpdateWidget(_ScreenshotPreviewImage old) {
    super.didUpdateWidget(old);
    if (!identical(old.bytes, widget.bytes)) {
      _size = null;
      _readSize();
    }
  }

  Future<void> _readSize() async {
    final bytes = widget.bytes;
    try {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final size = Size(
        descriptor.width.toDouble(),
        descriptor.height.toDouble(),
      );
      descriptor.dispose();
      buffer.dispose();
      if (!mounted) return;
      setState(() => _size = size);
    } catch (e) {
      debugPrint('[AiView] could not read the screenshot size: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = _size;
    if (size == null) {
      // One frame while the header is parsed.
      return SizedBox(height: widget.maxHeight);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final box = screenshotBox(
          image: size,
          availableWidth: constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : size.width,
          maxHeight: widget.maxHeight,
        );
        return SizedBox(
          width: box.width,
          height: box.height,
          child: Image.memory(widget.bytes, fit: BoxFit.contain),
        );
      },
    );
  }
}

/// Largest box of [image]'s shape that fits [availableWidth] × [maxHeight].
///
/// Pure so the arithmetic is testable: getting it wrong crops the preview,
/// which once made a complete capture look like only its top half.
Size screenshotBox({
  required Size image,
  required double availableWidth,
  required double maxHeight,
}) {
  if (image.width <= 0 || image.height <= 0) {
    return Size(availableWidth, maxHeight);
  }
  if (availableWidth <= 0) return const Size(0, 0);
  final scale = math.min(
    availableWidth / image.width,
    maxHeight / image.height,
  );
  final width = image.width * scale;
  final height = image.height * scale;
  // Never ask for more than the image has: a tiny icon stays tiny.
  return Size(
    math.min(width, image.width),
    math.min(height, image.height),
  );
}
