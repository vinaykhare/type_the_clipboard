import 'dart:io';

import 'package:clipboard_watcher/clipboard_watcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hotkey_manager/hotkey_manager.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:win32/win32.dart';
import 'package:window_manager/window_manager.dart';

import 'package:type_the_clipboard/core/keyboard_navigable.dart';
import 'package:type_the_clipboard/core/target_window.dart';
import 'package:type_the_clipboard/core/typing_guard.dart';
import 'package:type_the_clipboard/input_simulator.dart';
import 'package:type_the_clipboard/models/hotkey_binding.dart';
import 'package:type_the_clipboard/services/settings_service.dart';
import 'package:type_the_clipboard/services/target_typewriter.dart';
import 'package:type_the_clipboard/views/ai_view.dart';
import 'package:type_the_clipboard/views/clipboard_view.dart';
import 'package:type_the_clipboard/views/credentials_view.dart';
import 'package:type_the_clipboard/views/otp_view.dart';
import 'package:type_the_clipboard/views/settings_view.dart';
import 'package:type_the_clipboard/views/shortcuts_dialog.dart';
import 'package:type_the_clipboard/views/target_bar.dart';
import 'package:type_the_clipboard/views/window_picker.dart';

class AutoTyperHome extends StatefulWidget {
  final SettingsService settings;

  const AutoTyperHome({super.key, required this.settings});

  @override
  State<AutoTyperHome> createState() => _AutoTyperHomeState();
}

class _AutoTyperHomeState extends State<AutoTyperHome>
    with TrayListener, WindowListener, ClipboardListener {
  static const int _clipboardTab = 0;
  static const int _otpTab = 1;
  static const int _credentialsTab = 2;
  static const int _aiTab = 3;
  static const int _settingsTab = 4;

  final List<GlobalKey<State>> _tabKeys = [
    GlobalKey<ClipboardViewState>(),
    GlobalKey<OtpViewState>(),
    GlobalKey<CredentialsViewState>(),
    GlobalKey<AiViewState>(),
  ];

  int _tabIndex = _clipboardTab;
  final List<String> _history = [];
  final int _maxHistory = 10;

  /// The window every tab reads from and types into.
  ///
  /// Shared, because the AI tab reads it, OTP types into it and the Credentials
  /// tab matches against its title. Set by a hotkey (which knows what was in
  /// front at that instant) or by the user clicking "Pick window".
  final TargetWindow _target = TargetWindow();
  bool _isExitDialogOpen = false;

  /// Whether the AI tab is shown in a generous, near-screen window.
  ///
  /// Not persisted: it is a session convenience, so the small always-on-top
  /// panel comes back after a restart. Turning it on moves the window to the
  /// top-left and grows it; turning it off restores the panel size.
  bool _aiMaximised = false;

  late final KeyEventCallback _keyboardHandler;

  @override
  void initState() {
    super.initState();
    _keyboardHandler = _handleKeyEvent;
    // The target is shown in the AI tab and used by several tabs, so a change
    // has to reach the widgets.
    _target.addListener(_onTargetChanged);
    windowManager.addListener(this);
    trayManager.addListener(this);
    clipboardWatcher.addListener(this);
    clipboardWatcher.start();
    _initSystemTray();
    _initHotkeys();
    HardwareKeyboard.instance.addHandler(_keyboardHandler);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_keyboardHandler);
    _target.removeListener(_onTargetChanged);
    _target.dispose();
    windowManager.removeListener(this);
    trayManager.removeListener(this);
    clipboardWatcher.removeListener(this);
    clipboardWatcher.stop();
    hotKeyManager.unregisterAll();
    super.dispose();
  }

  void _onTargetChanged() {
    if (mounted) setState(() {});
  }

  @override
  void onClipboardChanged() async {    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.trim().isNotEmpty) {
      setState(() {
        _history.remove(text);
        _history.insert(0, text);
        if (_history.length > _maxHistory) {
          _history.removeLast();
        }
      });
    }
  }

  // System Tray
  Future<void> _initSystemTray() async {
    await trayManager.setIcon('assets/app_icon.ico');
    await trayManager.setToolTip('Typecraft');

    final menu = Menu(
      items: [
        MenuItem(key: 'title', label: 'Typecraft'),
        MenuItem.separator(),
        MenuItem(key: 'settings', label: 'Settings'),
        MenuItem.separator(),
        MenuItem(key: 'exit', label: 'Exit'),
      ],
    );

    await trayManager.setContextMenu(menu);
  }

  @override
  void onTrayIconMouseDown() async {
    _showWindow(_settingsTab);
  }

  @override
  void onTrayIconRightMouseDown() async {
    _showExitDialog();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    if (menuItem.key == 'exit') {
      await trayManager.destroy();
      await windowManager.destroy();
      exit(0);
    } else if (menuItem.key == 'settings') {
      _showWindow(_settingsTab);
    }
  }

  // Hotkeys
  Future<void> _initHotkeys() async {
    await hotKeyManager.unregisterAll();
    final settings = widget.settings;

    // Show app / AI tab with selection.
    await _registerHotkey(
      settings.hotkeyShow,
      SettingsService.defaultHotkeyShow,
      (_) async {
        _captureTarget();
        await _showClipboardOrCaptureSelection();
      },
    );

    // Type the current OTP.
    await _registerHotkey(
      settings.hotkeyOtp,
      SettingsService.defaultHotkeyOtp,
      (_) async {
        _captureTarget();
        await _typeOtpIntoTarget();
      },
    );

    // Show the credentials tab.
    await _registerHotkey(
      settings.hotkeyCredentials,
      SettingsService.defaultHotkeyCredentials,
      (_) async {
        _captureTarget();
        await _showWindow(_credentialsTab);
      },
    );

    // Show the clipboard tab. Nothing is captured: that tab works on copied
    // entries, not on the focused window.
    await _registerHotkey(
      settings.hotkeyClipboard,
      SettingsService.defaultHotkeyClipboard,
      (_) async {
        _captureTarget();
        await _showWindow(_clipboardTab);
      },
    );

    // Typing has no abort key. A global combination is delivered to the target
    // application — Windows reserves some combinations outright, and a
    // low-level hook is not reliably first in the chain — so the "abort" was
    // typed into the document instead of stopping it. Typing now stops when
    // the target loses focus; see TargetTypewriter.
    TypingGuard.abortBinding = null;
    TypingGuard.onAbortPressed = null;
  }

  /// Registers [configured] as a global hotkey, falling back to [fallback]
  /// when the saved value is unparseable.
  ///
  /// Returns `true` when a combination was actually registered. Callers must
  /// not assume success: Windows reserves some combinations outright, and a
  /// silent failure leaves the app looking like it has a hotkey it does not.
  Future<bool> _registerHotkey(
    String configured,
    String fallback,
    Future<void> Function(HotKey) handler,
  ) async {
    final binding =
        HotkeyBinding.parse(configured) ?? HotkeyBinding.parse(fallback);
    if (binding == null) return false;
    try {
      await hotKeyManager.register(binding.toHotKey(), keyDownHandler: handler);
      return true;
    } catch (e) {
      debugPrint('[Hotkeys] failed to register ${binding.display}: $e');
      // Try the default so the app stays usable after a bad combination
      // (e.g. one already owned by another application).
      if (binding.canonical != fallback) {
        final safe = HotkeyBinding.parse(fallback);
        if (safe != null) {
          try {
            await hotKeyManager.register(
              safe.toHotKey(),
              keyDownHandler: handler,
            );
            return true;
          } catch (inner) {
            debugPrint('[Hotkeys] fallback failed too: $inner');
          }
        }
      }
      return false;
    }
  }

  /// Lets the user choose the target from a list of open windows.
  ///
  /// A named list, not a click on a screenshot: every entry can be read, it
  /// cannot select the wrong window because a capture was offset, and it works
  /// without any keyboard shortcut.
  Future<int?> _pickTargetWindow() async {
    if (!mounted) return null;
    final self = await _ownHandle();
    if (!mounted) return null;
    final chosen = await showWindowChooser(
      context,
      selfHandle: self,
      currentHandleTitle: _target.title,
    );
    if (chosen != null && chosen != 0) {
      _target.set(chosen);
    }
    return chosen;
  }

  /// This window's handle, so the picker can never select Typecraft itself.
  ///
  /// Read from the same method channel `window_manager` uses; there is no
  /// getter for it in 0.5.x.
  Future<int> _ownHandle() async {
    try {
      final id = await const MethodChannel('window_manager')
          .invokeMethod<int>('getHandle');
      return id ?? 0;
    } catch (e) {
      debugPrint('[Target] could not read own window handle: $e');
      return 0;
    }
  }

  void _captureTarget() {
    _target.set(InputSimulator.getActiveWindow());
  }

  Future<void> _showWindow(int tab) async {
    setState(() {
      _tabIndex = tab;
      _isExitDialogOpen = false;
    });
    if (tab == _credentialsTab) {
      _reloadCredentials();
    }
    // The near-screen AI window keeps its position and size. Re-aligning it to
    // the bottom-right corner would move it off the screen edge every time a
    // hotkey brought it forward.
    if (!(_aiMaximised && tab == _aiTab)) {
      await windowManager.setAlignment(Alignment.bottomRight);
    }
    await windowManager.show();
    await windowManager.focus();
  }

  /// Puts the panel back in its usual corner when the AI tab no longer needs
  /// the room.
  ///
  /// The window has no frame, so a near-screen panel is also the only way back
  /// to "normal" for a user who moved it somewhere awkward.
  Future<void> _resetPanelLayout() async {
    if (_aiMaximised) return;
    await windowManager.setSize(const Size(360, 520));
    await windowManager.setAlignment(Alignment.bottomRight);
  }

  /// Grows the window to a generous, near-screen panel for the AI tab.
  ///
  /// The default 360 px panel is right for pasting a password and wrong for
  /// reading OCR text or checking what an image request contains, which is why
  /// the AI tab can ask for room.
  Future<void> _applyMaximisedPanel() async {
    if (!mounted) return;
    // MediaQuery rather than the window: it reports the same device pixel ratio
    // as the widgets that draw, which is what the size below is expressed in.
    final ratio = MediaQuery.of(context).devicePixelRatio;
    final scale = ratio <= 0 ? 1.0 : ratio;
    final screenWidth = GetSystemMetrics(SM_CXVIRTUALSCREEN) / scale;
    final screenHeight = GetSystemMetrics(SM_CYVIRTUALSCREEN) / scale;
    final width = (screenWidth * 0.62).clamp(360.0, screenWidth);
    final height = (screenHeight * 0.78).clamp(420.0, screenHeight);
    await windowManager.setMinimumSize(Size(width * 0.5, height * 0.5));
    await windowManager.setBounds(Rect.fromLTWH(24, 24, width, height));
  }

  /// Grows the window while the snip picker is open.
  ///
  /// Remembered so the panel can be put back exactly as it was: a user who had
  /// already enlarged it with the ⛶ button must not be shrunk by cancelling a
  /// snip.
  Rect? _pickerSavedBounds;

  Future<void> _enlargeWindow() async {
    if (!mounted) return;
    // Read the ratio before the await so the context is not used across the gap.
    final ratio = MediaQuery.of(context).devicePixelRatio;
    _pickerSavedBounds = await windowManager.getBounds();
    final scale = ratio <= 0 ? 1.0 : ratio;
    final screenWidth = GetSystemMetrics(SM_CXVIRTUALSCREEN) / scale;
    final screenHeight = GetSystemMetrics(SM_CYVIRTUALSCREEN) / scale;
    // Nearly the whole screen: the point of the resize is to see the picture
    // well enough to aim at a word.
    final width = (screenWidth * 0.94).clamp(360.0, screenWidth);
    final height = (screenHeight * 0.90).clamp(420.0, screenHeight);
    await windowManager.setMinimumSize(Size(width * 0.5, height * 0.5));
    await windowManager.setBounds(Rect.fromLTWH(12, 12, width, height));
  }

  Future<void> _restoreWindow() async {
    final saved = _pickerSavedBounds;
    _pickerSavedBounds = null;
    if (saved == null) return;
    if (_aiMaximised) {
      await _applyMaximisedPanel();
    } else {
      await windowManager.setMinimumSize(const Size(360, 420));
      await windowManager.setBounds(saved);
    }
  }

  Future<void> _setAiMaximised(bool value) async {
    setState(() => _aiMaximised = value);
    if (value) {
      await _applyMaximisedPanel();
      return;
    }
    await windowManager.setMinimumSize(const Size(360, 420));
    await windowManager.setSize(const Size(360, 520));
    await windowManager.setAlignment(Alignment.bottomRight);
  }

  /// Hotkey entry point: opens the AI tab with the focused window already
  /// read into the Source text box.
  ///
  /// Capture only — no task is run and nothing is typed into the target. The
  /// user picks the task, or asks a question, and presses Run themselves.
  ///
  /// The panel is shown **immediately**, before the read starts. It used to
  /// stay hidden until the read finished, and the read runs the clipboard
  /// fallback (Ctrl+C, then Ctrl+A + Ctrl+C) which takes several seconds on a
  /// large window — so the user pressed the hotkey and saw nothing for the
  /// whole time. The window is now visible with a "Reading the window..." status
  /// and a Stop button, so the work is explained instead of looking ignored.
  ///
  /// The AI tab hides the window itself only for the parts that photograph it
  /// (`_captureCore` for the screenshot, `_snip` for the picker), so showing
  /// the panel early does not put it into any screenshot.
  Future<void> _showClipboardOrCaptureSelection() async {
    final hwnd = _target.handle;

    if (!widget.settings.aiAutoCaptureSelection || hwnd == 0) {
      await _showWindow(_aiTab);
      return;
    }

    // Show the panel on the AI tab first, so the user sees Typecraft and the
    // "Reading the window..." status while the capture is still running.
    final state = _tabKeys[_aiTab].currentState as AiViewState?;
    // Kick the capture off and let it paint its busy state in the same frame
    // the window appears: awaiting `_showWindow` first would leave the panel
    // up with an empty status until the first paint.
    final read = state?.captureOnly(hwnd) ?? Future<void>.value();

    await _showWindow(_aiTab);
    // Give the busy status one frame to paint before the read's own timers
    // start, so a fast target does not flash an empty panel.
    await WidgetsBinding.instance.endOfFrame;
    await read;

    if (!mounted) return;

    // Step 4, only after Typecraft is on screen. The user should see the app
    // and be asked what to read, not have a full-screen overlay appear while
    // the text chain is still moving focus around.
    if (state?.takeOfferSnip() ?? false) {
      await state?.beginSnipFromScreen();
    }
  }

  Future<void> _reloadCredentials() async {
    await Future.delayed(const Duration(milliseconds: 50));
    final state = _tabKeys[_credentialsTab].currentState as CredentialsViewState?;
    await state?.reload();
  }

  Future<void> _showExitDialog() async {
    setState(() => _isExitDialogOpen = true);
    await windowManager.setAlignment(Alignment.center);
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _typeOtpIntoTarget() async {
    final state = _tabKeys[_otpTab].currentState as OtpViewState?;
    if (state == null) return;

    // Drive the OTP view to compute a code without opening the UI.
    state.refresh();
    final code = state.currentCode;
    if (code.length != 6 || _target.handle == 0) return;

    await TargetTypewriter.write(
      code,
      hwnd: _target.handle,
      delayMs: 10,
    );
  }

  KeyboardNavigableView? _currentNavigableView() {
    if (_tabIndex == _settingsTab) return null;
    final key = _tabKeys[_tabIndex];
    final state = key.currentState;
    if (state is KeyboardNavigableView) {
      return state as KeyboardNavigableView;
    }
    return null;
  }

  bool _handleKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return false;

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_isExitDialogOpen) {
        setState(() => _isExitDialogOpen = false);
      }
      windowManager.hide();
      return true;
    }

    // In-app keyboard navigation is disabled while the Settings form is open
    // and while a text field has focus: arrows move the caret / cycle the
    // value there, so they must not switch tabs or move list selections.
    if (_tabIndex == _settingsTab) return false;
    if (_isTextFieldFocused(event)) return false;
    if (event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      _changeTab(-1);
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowRight) {
      _changeTab(1);
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      _currentNavigableView()?.selectPrevious();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _currentNavigableView()?.selectNext();
      return true;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter) {
      _currentNavigableView()?.confirm();
      return true;
    }

    // Credentials-only quick actions: "u" types the username, "p" the
    // password of the highlighted entry. Text fields are excluded above, so
    // typing in the search box still works normally.
    if (_tabIndex == _credentialsTab &&
        (event.logicalKey == LogicalKeyboardKey.keyU ||
            event.logicalKey == LogicalKeyboardKey.keyP)) {
      final view = _currentNavigableView();
      if (view != null) {
        if (event.logicalKey == LogicalKeyboardKey.keyU) {
          view.typeUsername();
        } else {
          view.typePassword();
        }
        return true;
      }
    }

    return false;
  }

  /// True when a text input currently owns the keyboard focus.
  ///
  /// `EditableText` registers its own focus node with the debug label
  /// `EditableText`, which covers every `TextField` / `TextFormField` /
  /// `SelectableText` even when the widget context is not resolvable.
  static bool _isTextFieldFocused(KeyEvent event) {
    final node = FocusManager.instance.primaryFocus;
    if (node == null) return false;
    if (node is EditableText) return true;
    final label = node.debugLabel;
    if (label != null && label.startsWith('EditableText')) return true;
    final context = node.context;
    if (context == null) return false;
    return context.widget is EditableText ||
        context.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  void _changeTab(int delta) {
    final next = (_tabIndex + delta).clamp(0, _settingsTab);
    if (next != _tabIndex) {
      setState(() => _tabIndex = next);
      if (next == _credentialsTab) _reloadCredentials();
    }
  }

  Widget _buildTabButton(String label, int index) {
    final isSelected = _tabIndex == index;
    return Expanded(
      child: InkWell(
        onTap: () => setState(() {
          _tabIndex = index;
          _isExitDialogOpen = false;
        }),
        onTapDown: index == _credentialsTab ? (_) => _reloadCredentials() : null,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            color: isSelected ? const Color(0xFF45475A) : Colors.transparent,
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 10,
              fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
              color: isSelected
                  ? const Color(0xFF89B4FA)
                  : const Color(0xFFA6ADC8),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF1E1E2E),
      body: Container(
        decoration: BoxDecoration(
          border: Border.all(color: const Color(0xFF45475A), width: 1),
        ),
        child: _isExitDialogOpen
            ? _buildExitView()
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Header
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    color: const Color(0xFF181825),
                    child: Row(
                      children: [
                        Expanded(
                          child: DragToMoveArea(
                            child: Container(
                              color: Colors.transparent,
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: const Text(
                                'Typecraft',
                                style: TextStyle(
                                  color: Color(0xFFCDD6F4),
                                  fontWeight: FontWeight.bold,
                                  fontSize: 11,
                                ),
                              ),
                            ),
                          ),
                        ),
                        InkWell(
                          onTap: () => ShortcutsDialog.show(context),
                          hoverColor: const Color(0xFF89B4FA),
                          borderRadius: BorderRadius.circular(4),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Tooltip(
                              message: 'Keyboard shortcuts',
                              child: Icon(
                                Icons.keyboard_outlined,
                                size: 13,
                                color: Color(0xFFA6ADC8),
                              ),
                            ),
                          ),
                        ),
                        if (!_aiMaximised) ...[
                          const SizedBox(width: 2),
                          // Without a frame there is no title bar to drag, so
                          // this is how a panel moved somewhere awkward gets
                          // back to its corner.
                          InkWell(
                            onTap: _resetPanelLayout,
                            hoverColor: const Color(0xFF89B4FA),
                            borderRadius: BorderRadius.circular(4),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              child: Tooltip(
                                message: 'Reset window position',
                                child: Icon(
                                  Icons.restart_alt,
                                  size: 13,
                                  color: Color(0xFFA6ADC8),
                                ),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 4),
                        InkWell(
                          onTap: () => windowManager.hide(),
                          hoverColor: const Color(0xFFF9E2AF),
                          borderRadius: BorderRadius.circular(4),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Text(
                              '—',
                              style: TextStyle(
                                color: Color(0xFFA6ADC8),
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        InkWell(
                          onTap: () => windowManager.hide(),
                          hoverColor: const Color(0xFFE78284),
                          borderRadius: BorderRadius.circular(4),
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Text(
                              '✕',
                              style: TextStyle(
                                color: Color(0xFFA6ADC8),
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                  // Tabs
                  Container(
                    color: const Color(0xFF181825),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Row(
                      children: [
                        _buildTabButton('Clipboard', _clipboardTab),
                        const SizedBox(width: 4),
                        _buildTabButton('OTP', _otpTab),
                        const SizedBox(width: 4),
                        _buildTabButton('Credentials', _credentialsTab),
                        const SizedBox(width: 4),
                        _buildTabButton('AI', _aiTab),
                        const SizedBox(width: 4),
                        _buildTabButton('⚙', _settingsTab),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Color(0xFF45475A)),

                  // Target bar: global, because every tab reads from or types
                  // into the same window. Not shown on Settings, which has no
                  // target.
                  if (_tabIndex != _settingsTab)
                    TargetBar(
                      target: _target,
                      busy: false,
                      onPick: _pickTargetWindow,
                    ),

                  // Body
                  Expanded(
                    child: IndexedStack(
                      index: _tabIndex,
                      children: [
                        ClipboardView(
                          key: _tabKeys[_clipboardTab]
                              as GlobalKey<ClipboardViewState>,
                          history: _history,
                          onClear: () => setState(() => _history.clear()),
                          settings: widget.settings,
                          targetHwnd: _target.handle,
                        ),
                        OtpView(
                          key: _tabKeys[_otpTab] as GlobalKey<OtpViewState>,
                          settings: widget.settings,
                          targetHwnd: _target.handle,
                        ),
                        CredentialsView(
                          key: _tabKeys[_credentialsTab]
                              as GlobalKey<CredentialsViewState>,
                          settings: widget.settings,
                          targetTitle: _target.title,
                          targetHwnd: _target.handle,
                        ),
                        AiView(
                          key: _tabKeys[_aiTab] as GlobalKey<AiViewState>,
                          settings: widget.settings,
                          targetTitle: _target.title,
                          targetHwnd: _target.handle,
                          maximised: _aiMaximised,
                          onMaximisedChanged: _setAiMaximised,
                          enlargeWindow: _enlargeWindow,
                          restoreWindow: _restoreWindow,
                        ),
                        SettingsView(
                          settings: widget.settings,
                          onSaved: () {
                            setState(() {});
                            // Hotkeys may have changed: re-register them.
                            _initHotkeys();
                          },
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }

  Widget _buildExitView() {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  'Confirm Exit',
                  style: TextStyle(
                    color: Color(0xFFCDD6F4),
                    fontWeight: FontWeight.bold,
                    fontSize: 11,
                  ),
                ),
              ),
              InkWell(
                onTap: () {
                  setState(() => _isExitDialogOpen = false);
                  windowManager.hide();
                },
                child: const Text(
                  '✕',
                  style: TextStyle(color: Color(0xFFA6ADC8), fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
          child: Column(
            children: [
              const Text(
                'Are you sure you want to exit Typecraft?',
                textAlign: TextAlign.center,
                style: TextStyle(color: Color(0xFFCDD6F4), fontSize: 13),
              ),
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: () {
                      setState(() => _isExitDialogOpen = false);
                      windowManager.hide();
                    },
                    child: const Text(
                      'Cancel',
                      style: TextStyle(color: Color(0xFFA6ADC8)),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFE78284),
                    ),
                    onPressed: () async {
                      await trayManager.destroy();
                      await windowManager.destroy();
                      exit(0);
                    },
                    child: const Text(
                      'Exit App',
                      style: TextStyle(
                        color: Color(0xFF1E1E2E),
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}



