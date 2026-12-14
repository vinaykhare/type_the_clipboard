# Agent Notes — type_the_clipboard

## Project type
Single-package Flutter **Windows desktop** utility. Runs borderless, always-on-top, from the system tray.

## Toolchain
- Flutter stable.
- Dart SDK `^3.12.2`.
- `flutter_lints` via `analysis_options.yaml`.
- Rust toolchain (`rustc`/`cargo`) required for the first Windows build because `keepass_flutter` compiles a native library via cargokit.

## Run / build
```powershell
flutter run -d windows
flutter build windows
flutter analyze
flutter test
```

## Project structure
- `lib/main.dart` — bootstrap, window setup, loads `.env` defaults, creates `SettingsService`.
- `lib/app/auto_typer_home.dart` — main widget: system tray, global hotkeys, tab layout, in-app keyboard navigation, clipboard history.
- `lib/views/clipboard_view.dart` — clipboard history with Type / Type as chat / Paste actions.
- `lib/views/otp_view.dart` — TOTP-only view with code, countdown, Type/Copy actions.
- `lib/views/credentials_view.dart` — KeePass entry matching, credential fill, and entry management (add / edit / delete).
- `lib/views/entry_form_dialog.dart` — modal form for creating and editing KeePass entries (includes an optional Auto-Type sequence field).
- `lib/views/ai_view.dart` — active-window text capture, LLM task (presets + command box), follow-up refine, type / type-as-chat / copy / keep-for-reading, cancel.
- `lib/views/shortcuts_dialog.dart` — read-only reference of the global hotkeys and in-app keys.
- `lib/views/settings_view.dart` — TOTP secret, LLM, KeePass, and keyboard-shortcut settings form.
- `lib/models/hotkey_binding.dart` — parses/formats hotkey strings (`ctrl+alt+space`), builds `hotkey_manager` `HotKey`s, detects duplicate combinations.
- `lib/services/settings_service.dart` — persisted config (SharedPreferences) with DPAPI-encrypted KeePass master key.
- `lib/services/keepass_service.dart` — opens `.kdbx` via `keepass_flutter`; matching, entry CRUD, save, Auto-Type sequence resolution.
- `lib/services/llm_service.dart` — OpenAI-compatible, Gemini, and Anthropic wrappers; `call(text, task:, attachments:)`, cancellation, vision, short errors. `LlmAttachment` carries image bytes + media type; `openAiContentParts` / `geminiContentParts` / `anthropicContentParts` are static so the request shape is unit-testable.
- `lib/services/ocr_service.dart` — offline OCR of a screenshot via Windows `Windows.Media.Ocr` (PowerShell `-EncodedCommand` bridge, 15 s timeout, returns `null` on any failure).
- `lib/services/import_csv.dart` — Chrome / Firefox / Excel password CSV importer (skip only when title **and** username **and** password all match; otherwise `-1`, `-2`, … suffix).
- `lib/core/file_dialog.dart` — native Open/Save dialogs (`comdlg32`) for `.kdbx`, `.csv` and key files; no `file_picker` dependency.
- `lib/services/text_extractor.dart` — clipboard transport for window text. `CaptureMode` enum (`auto` / `selection` / `window`); `captureFromWindow` (selection first, then select-all), `captureAll`, `captureSelection`. Whatever it copies is **left on the clipboard** (no restore). Timeout-guarded, cancellable.
- `lib/services/window_text_reader.dart` — `WindowTextReader.read(hwnd, mode:)`, the strategy chain that decides *how* a window is read:
  1. **UI Automation** (`TextPattern` on a **descendant** Document element — Word returns its whole body, measured 65 000 chars);
  2. **Office COM** (Word `Content.Text`, Excel every sheet of `UsedRange`), capability-detected per app and cached, never a prerequisite;
  3. **Clipboard** (`Ctrl+C`, then `Ctrl+A`+`Ctrl+C`) — the universal fallback for Excel without Office, PowerPoint, Notepad++, VS Code, browsers, Citrix.
  Returns `WindowText { text, method, warning }`; `methodLabel` feeds the status line so the user knows what happened. Cap `maxChars = 100000`.
  A fourth strategy, **snip + OCR** (`WindowReadMethod.screenshot`), is deliberately *not* attempted inside `read`: it opens a dialog, so it cannot run unseen. `AiView` owns it, and it runs only from the user's **Read window** button. Never add a dialog to `read` — the `Ctrl+Alt+Space` path calls it unattended.
- `lib/core/snip_geometry.dart` — pure geometry for the snip: `normaliseDrag`, `isUsableRegion` (min 8 px), `fitImageBox` (the picture's laid-out shape) and `drawnToImage` (drag pixels → image pixels). Unit-tested because a mistake here crops the wrong pixels with no error anywhere — which is exactly how a drag came back shifted to the right.
- `lib/views/snip_overlay.dart` — `SnipPicker`: an ordinary dialog showing the captured window with a drag-rectangle and exactly three buttons: **Cancel**, **Use the whole window**, **Use this area**. Returns `SnipChoice { region }`; a drag never cancels the read, only Cancel does.
- `lib/services/snip_service.dart` — `SnipService.snip(context, hwnd:)`: take the picture already captured **before** the text read (or capture one) → OCR the **whole** window → show the picker → crop and re-OCR the crop. Returns `SnipResult { text, pngBytes }`.
- `lib/services/screen_capture_service.dart` — window capture via `PrintWindow(PW_RENDERFULLCONTENT)` with a GDI `BitBlt` fallback; `captureRegion`, `cropPng`, `looksBlank`, `windowScale`, `getWindowBounds`; BMP → PNG via `System.Drawing`.
- `lib/startup_helper.dart` — `StartupHelper.setAutoStart(bool)` / `isAutoStartEnabled` via the `HKCU` `Run` key.
- `lib/input_simulator.dart` — Win32 `SendInput` helpers (`typeText`, `pressKey`, `copyViaShortcut`, `activateWindow`, `isFocused`, etc.).
- `lib/core/keyboard_navigable.dart` — interface for tabs that support Up/Down/Enter navigation plus the optional `typeUsername` / `typePassword` actions.
- `lib/core/typing_guard.dart` — `TypingGuard.run(task)`; low-level keyboard hook that swallows injected keystrokes.

## Key behaviour
- Global hotkeys (all **configurable** in Settings, stored as canonical strings
  like `ctrl+alt+space` and parsed by `HotkeyBinding`; defaults below):
  - `Ctrl + Alt + Space` (`HOTKEY_SHOW`) — read the focused window into the
    AI tab's Source text box and open the tab. **Capture only**: no task is
    run, nothing is sent to the LLM and nothing is typed into the target —
    the user picks a task or types a question and presses Run, then approves
    the result. (An earlier build ran the last task and typed the answer back
    automatically, which overwrote the focused window and pasted into chat
    boxes; `captureOnly` is deliberately the whole hotkey path.) With "Read the
    focused window … when Ctrl+Alt+Space is pressed" (`aiAutoCaptureSelection`)
    switched off, it only opens the AI tab.
  - The old behaviour — "capture only if something is selected" — could never
    fire: `InputSimulator.hasSelectedText` queried `AutomationElement.FromHandle`
    on the *window*, but the selection lives in a **descendant** element. It now
    walks `TreeScope::Descendants`, but the hotkey no longer depends on it at
    all: reading is a strategy chain, so "nothing selected" simply means
    "read the whole document".
  - `Ctrl + Alt + Esc` (`HOTKEY_ABORT_TYPING`) — stops an approval that is
    typing into the target. Necessary because the window is **hidden** while
    typing, so the Stop button is unreachable and Escape goes to the target.
    Works because `TypingGuard` only swallows `LLKHF_INJECTED` events; real
    keypresses reach `CallNextHookEx` and therefore `hotkey_manager`. Changing
    that condition would silently disable the abort hotkey.
  - `Ctrl + Alt + T` (`HOTKEY_OTP`) — type the current TOTP into the active window.
  - `Ctrl + Alt + K` (`HOTKEY_CREDENTIALS`) — show the Credentials tab with KeePass matches for the active window.
  - `_registerHotkey` falls back to the default when the saved value cannot be
    parsed or registration fails (e.g. another app owns the combination).
  - Saving Settings re-runs `_initHotkeys()`.
- Window visibility:
  - The UI does **not** auto-hide when it loses focus.
  - A minimize (`—`) and close (`✕`) button in the header hide the window to the system tray.
  - A keyboard icon in the header opens the shortcuts reference (`ShortcutsDialog`);
    its footer notes that combinations can be changed in Settings.
  - `Esc` also hides the window.
  - After a tab's final operation the window auto-hides to the tray.
- In-app keyboard navigation (disabled on the Settings tab):
  - Left/Right arrows switch tabs.
  - Up/Down arrows move selection inside a tab.
  - Enter activates the selected item.
  - `u` / `p` on the Credentials tab type only the username / only the password
    of the selected entry (`KeyboardNavigableView.typeUsername` /
    `typePassword`, default `false` for other tabs). `_handleKeyEvent` ignores
    them while a text field has focus (`_isTextFieldFocused`), so the search
    box, AI source box and settings fields still receive the letters.
  - The `HardwareKeyboard` handler runs **before** the focus tree, hence that
    guard; new in-app letter shortcuts need the same check.
- Clipboard history:
  - A search box filters items as you type.
  - Enter or double-click pastes the selected item (`Ctrl+V`).
  - The action icons also allow plain typing and chat-style typing.
- AI task tab:
  - Three capture-mode chips at the top — **Auto** (whole document when a
    strategy can give it, else the selection, else select-all), **Selection**
    (only what is highlighted; nothing is typed into the window) and **Whole
    window** (`Ctrl+A` + `Ctrl+C`) — plus the capture button. The chips set a
    per-session override (`_modeOverride`); Settings holds the persisted
    default and is only used as the starting point.
  - Text comes from `WindowTextReader`, not from the clipboard alone, so Word
    is read whole (beyond the fold) without touching the clipboard. The status
    line says which strategy produced the text (`Captured N characters from
    UI Automation` / `… from Office` / `… from clipboard` / `… from selection`).
  - Reading a window never modifies it: COM paths only touch documents that are
    already open and never call `Save`/`Open`.
  - Screenshots are taken with Typecraft **off the screen**. The hotkey path
    captures before showing the window, and the manual button hides it for the
    shot (`_captureWith`). Otherwise the app's own panel appears in the
    bottom-right of every screenshot and hides part of the document.
  - Every clipboard/focus step is timeout-guarded, and the **Stop** button cancels capture, LLM requests and typing.
  - The source text is editable, so text can be typed or pasted instead of captured.
  - Task selection: preset chips (Rephrase, Summarize, Shorten, Bullet points, Formal, Fix grammar)
    plus a free-text command box; anything typed in the box overrides the presets.
  - The LLM returns only replacement text (wrapping quotes / code fences are stripped).
  - A follow-up remark box refines the current result (source + previous result + remarks).
  - Full LLM/HTTP failures are logged with `debugPrint`; the UI only shows a short message.
  - Optional screenshot: the AI tab can attach a GDI screenshot of the
    selection region (falling back to the top of the window). Toggle per request
    in the AI tab or by default in Settings (`aiCaptureScreenshot`).
  - Every screenshot is read **locally** first by `OcrService` (Windows
    `Windows.Media.Ocr` through a PowerShell `-EncodedCommand` bridge — no
    package, no upload, ~1.5 s for 1920×1080). The recognised text is appended
    to the source under
    `--- TEXT READ FROM THE SCREENSHOT (may contain OCR mistakes) ---` by
    `AiViewState.mergeScreenshotText`, which drops an empty, duplicate or
    sub-selection result.
  - OCR is a **hint, not a replacement**: it loses symbols (`/`, `@`) and only
    works for installed language packs, so the image is still sent unless
    Settings `aiScreenshotAsImage` (key `AI_SCREENSHOT_TEXT_ONLY`) is on, or
    the per-capture override under the screenshot row is ticked. If OCR returns
    nothing, `_sendImageOverride` falls back to sending the image.
  - **OCR text is gated before it is sent.** While the source still contains
    `AiViewState.ocrMarker`, `_runTask` refuses to run until the user ticks
    "I've checked this text" (Option C). `_ocrAcknowledged` is reset by every
    `_setSourceText` (i.e. every new capture) and by editing the source, so a
    tick for one image can never authorise another. Deleting the marker by hand
    is an equally valid acknowledgement and hides the checkbox. OCR turns `/`
    into `l`, `@` into `a` and `0` into `O`; an answer built on such a decoy is
    confidently wrong, which is why the gate is per-text, not a setting.
  - **Reading a window** has exactly one button, **Read window** (it replaced
    **Capture selection** and the target bar's **Read**, which were the same
    call under two names). It runs the whole text strategy chain and, when the
    window shows no copyable text, opens the snip picker. It is the only
    entry point with the picture fallback, so the user never has to know which
    button has it. Not offered on the Clipboard tab: that list has its own
    Type / Paste actions, and a read there would be a tab switch in disguise.
  - **The snip reads first and crops second.** The window is captured and OCR'd
    **whole** before any dialog appears, so a stray drag or a cancelled crop
    can never lose the text: the picker's primary button reads "Use the whole
    window" until something is selected. The picker has a drag rectangle and
    exactly three buttons — **Cancel**, **Use the whole window**, **Use this
    area**. `Esc` or Cancel abandons the snip.
  - **The attachment is the whole window; only the OCR hint is capped.**
    `captureSelectionOrWindow` caps its picture at **720 px**, which is right
    for a quick local OCR hint and was wrong for everything else. On a
    maximised window the cap is exactly half the picture, so the attached image
    ended at line 30 while the text reached line 62 — the user could not see
    what was being sent. `AiView._captureCore` now takes **two** pictures:
    `_screenshot` (whole window, shown and attached) and `_ocrHintPng` (capped,
    read by `OcrService` only). `test/attachment_is_full_window_test.dart` pins
    the difference on a real maximised window.
  - **The snip always captures the window itself, never the attachment.**
    `SnipService.snip` calls `captureWindow` and takes no picture from the
    caller, so the picker can never be handed a capped picture.
    `test/snip_full_window_test.dart` pins this too.
  - **The picker paints with `RawImage`, not `Image.memory`.** `Image.memory`
    sizes itself from the *decoded picture* rather than from its parent:
    `RenderImage._sizeForConstraints` replaces the incoming constraints with
    `tightFor(width, height)` — both null — so inside the picker's fixed box the
    picture could stop short of the box. `SnipPictureCache` decodes the PNG
    before the dialog opens and `_SizedRawImage` gives `RawImage` an explicit
    size, so it paints into exactly its box.
    `test/snip_picture_painted_test.dart` guards it.
  - **The drag is mapped through the box the picture was actually laid out
    in**, measured with a `LayoutBuilder` (`fitImageBox`), never an assumed
    one. A `Dialog` clamps a child that does not fit, so mapping against the
    unclamped size sent every selection to the right of where it was drawn.
  - **There is no "Tighten" and no "Also read the rest".** Both were removed at
    the user's request: they guessed at what the user wanted instead of letting
    Cancel / Use the whole window / Use this area answer it.
  - **The snip reuses the picture taken before the text was read.** Reading
    text drives the target (focus, `Ctrl+A`, `Ctrl+C`); a window that refuses
    puts up an "Action Blocked" notice within seconds, so a fresh capture taken
    afterwards photographed the notice. `AiView._preReadCapture` is that
    earlier picture, and `SnipService.snip(picture:)` prefers it.
  - **Window capture does not use screen coordinates.** `captureWindow` calls
    `PrintWindow(PW_RENDERFULLCONTENT)` with a bitmap the size of the part of
    the window that is **on screen** (`visibleFrame`), not the raw
    `GetWindowRect`. A maximised window sits at `-8,-8` so its invisible resize
    borders hang off the edges, and Chromium — Chrome, and every PWA built from
    it: Teams, Outlook, WhatsApp Web — paints through a render child
    (`Chrome_RenderWidgetHostHWND` / an intermediate D3D window) that stops at
    the screen edge. `PrintWindow` returns success while leaving the off-screen
    strip unpainted, so asking for the raw frame size loses exactly the window
    frame's height at the bottom. This was reported twice, once as "missing the
    bottom part" and once as the taskbar showing through a full-size preview.
    Windows that refuse to render — some Citrix, Java and older Win32 windows —
    return success with a flat bitmap; `looksBlank` catches that and the GDI
    `BitBlt` path is used instead, which is why
    `ScreenCaptureService.lastWindowMethod` is logged (`PrintWindow` or `GDI`).
  - **No DPI scaling is applied to a window rectangle, anywhere.** An earlier
    revision multiplied by `windowScale(hwnd)` on the assumption that
    `GetWindowRect` returns DIPs; on a per-monitor-aware thread it already
    returns physical pixels. `windowScale` survives only for logging.
  - `tool/measure_window.dart` dumps a real window's rectangle, DWM bounds,
    DPI, children and what `PrintWindow`/`BitBlt` return — run it with
    `dart run tool/measure_window.dart "Teams"` before changing capture code.
  - **Typecraft hides only for the capture**, not for the dialog: the panel
    overlaps the target's bottom-right corner, which the GDI fallback copies.
    The window comes back before the picker opens.
  - A snip switches to **text only** (`_sendImageOverride = false`): the user
    already picked the exact pixels, so the image adds nothing; if OCR finds
    nothing the image is sent instead.
  - **A copy that changes nothing is rejected.** `TextExtractor.isCopyResultValid`
    requires the clipboard to differ from what it held before (and to be
    non-blank). A window that refuses `Ctrl+C` or shows a refusal notice used
    to let the *previous* clipboard contents — or the dialog itself — become
    the captured text; now that strategy simply fails and the chain moves on.
  - **Click the screenshot preview** to open it full-size in an in-app dialog
    (`ScreenshotViewer`), zoomable, with a line saying whether the image will
    actually be sent. Deliberately in-app instead of Windows Photos: no extra
    process, no focus theft from the target, works under Citrix. The caption
    under the preview repeats the send/not-send state.
  - **The viewer can crop the attached picture.** A **Crop** gesture (a
    double-click on the picture, and a button for the mouse-only path) turns
    the viewer into a crop surface; the dragged region is cropped out of the
    picture, OCR'd, and **replaces** the Source text, and the crop becomes the
    attached picture. This is the way to narrow a picture that was read too
    widely: re-reading the window would focus the target and press Ctrl+A again,
    and the window may have moved or changed in the meantime. The Run gate still
    applies after a crop, and a crop that reads nothing leaves the source alone
    and says so. `test/screenshot_viewer_crop_test.dart` covers it.
  - On approval, types the text back into the target window (replacing whatever was selected).
  - Result actions: **Replace selection / Type result** (real line breaks — Notepad,
    e-mail), **Type as chat** (line breaks as `Shift+Enter` — Webex, Teams, Slack),
    **Copy**, and **Keep for reading** (a read-only question needs no typing).
    The two typing buttons only appear when the captured window can take input;
    otherwise only Copy is offered, with a hint to re-open via `Ctrl+Alt+Space`.
  - **Notepad++ does not receive line breaks** from either typing action, while
    VS Code, Outlook, Notepad and the chat apps all do. This is a Notepad++
    quirk, not a defect in the sender: the same `typeText` sequence inserts
    newlines in every other target tested, and the same Enter arrives in the
    Citrix copy of Notepad++. Left unresolved deliberately — use Paste, or a
    different editor, when multi-line output matters.
  - **Remote sessions get a longer pause after each newline**
    (`TargetTypewriter.isRemoteTarget` → `newlineDelayMs = 120`). Citrix
    acknowledges the window before its input pipe accepts keys, so the first
    characters of a line were overwritten when typing resumed on a fixed 40 ms
    timer; losses clustered at line starts and varied between attempts.
  - Approval runs inside `TypingGuard`: injected keystrokes are tagged via
    `InputSimulator.injectedTag` and only *foreign* injected input is swallowed, so
    typing aborts if the target never takes focus and a read-only / unfocusable
    target can no longer swallow the app.
- KeePass credential fill:
  - Matches are **scored and ranked**: entry URL host found in the window title
    (100) > whole entry title found in the window title (90) > URL in title (80)
    > entry title contains the hint (70) > URL contains the hint (60) >
    shared word / username in title (20–25). A window like
    `Enclave - NetScaler AAA` therefore ranks the `NetScaler` entry first instead
    of a `NetCracker` entry that merely shares the token "net".
  - `KeePassEntryRef` copies all field values at construction, so a list that
    was rendered while the database was open can never throw
    `StateError: Database is closed` on a later rebuild.
  - The Credentials tab also lists all entries, has a filter box, and supports
    add / edit / delete; every change is written back to the `.kdbx` file.
  - A **Search all** / **Show matches** toggle (`_searchAll`) switches the list
    between window matches and the whole database, so entries stay findable and
    editable when an application's window title no longer matches them.
  - The filter matches title, username, URL, group name, and notes.
  - Executes a KeePass-style Auto-Type sequence via `AutoTypeExecutor`.
  - Sequence resolution (`KeePassService.autoTypeSequenceFor`): entry attribute
    `AutoType` → entry custom-data `AutoType` → (group default, not readable
    through the FFI) → built-in default.
  - Built-in default: `{USERNAME}{TAB}{PASSWORD}` when both fields exist (no
    trailing Enter), otherwise just the available field.
  - Each row shows always-visible Type user / Type password / Copy user /
    Copy password buttons; the ⋮ menu keeps edit and delete.
  - Typing from the Credentials tab (`Enter` / `u` / `p`) hides the window,
    injects into the captured target, and falls back to copying the value when
    the target refuses input (`_typeField` -> `_copyWithNotice`).
  - Currently selects the first match when multiple entries match.
  - **VDI (Citrix ICA/HDX, VMware Horizon) sessions only accept real
    scancodes**; `KEYEVENTF_UNICODE` events are silently dropped. `_sendChar`
    therefore resolves each character with `VkKeyScan` and injects
    virtual-key + `MapVirtualKeyEx` scancode (plus Shift when needed), keeping
    the unicode path only for characters with no key mapping. Do not "simplify"
    this back to plain unicode injection — typing stops working in VDI.
  - `_sendChar` must send *all* events it built (including the Shift key-up);
    capturing the count before appending modifier releases left Shift stuck,
    which turned `0721` into `)&@!`. `AutoTypeExecutor.emitKey` calls
    `InputSimulator.releaseModifiers()` before TAB/Enter, and `test/
    typing_modifiers_test.dart` guards the balance.
  - `InputSimulator.isFocused` also accepts same-process sibling windows:
    remote-desktop credential prompts live in sibling windows of the client.
- Settings:
  - LLM provider can be switched between OpenAI Compatible, Google Gemini, and Anthropic.
  - The default **System Prompt** is task-agnostic (answer the TASK using the
    source text / screenshot); `LlmService` appends the output rules. Seeded
    `System Prompt` values saved earlier by SharedPreferences must be cleared
    to pick up the new default.
  - **API Base URL** (not the full endpoint): e.g. `https://api.openai.com/v1`,
    `https://litellm.example.cloud/v1`. The model must be the API model id
    (`kimi-latest`), not the display name shown in dashboards.
  - "Read the focused window and run the task when Ctrl+Alt+Space is pressed"
    (`aiAutoCaptureSelection`, default on) controls the `Ctrl+Alt+Space`
    behaviour above.
  - **Capture mode** dropdown (`aiCaptureMode`, key `AI_CAPTURE_MODE`, default
    `auto`): `auto` / `selection` / `window`, also switchable per capture with
    the chips at the top of the AI tab.
  - "Paste long results instead of typing them character by character"
    (`aiPasteLongResults`, key `AI_PASTE_LONG_RESULTS`, default **on**).
    Above 3 000 characters an approval pastes with one `Ctrl+V` instead of
    typing at 8 ms/char (~7 minutes for 50 000). Turn it off where clipboard
    pasting is blocked by policy but typing is allowed.

  - "Send only the text read from the screenshot" (`aiScreenshotAsImage`,
    key `AI_SCREENSHOT_TEXT_ONLY`, default **off**) drops the image and sends
    only the local OCR text. See the OCR notes under the AI task tab.
  - KeePass master password and TOTP secret have working show/hide toggles.
  - **Keyboard shortcuts** section: three text fields (`_buildHotkeyField`) for
    show / credentials / OTP. Each shows the parsed combination live and flags
    unparseable input. `_save` validates every field and rejects duplicates
    before persisting; `onSaved` re-registers the hotkeys.
  - "Start Typecraft when Windows starts" toggles the `HKCU` `Run` entry through
    `StartupHelper.setAutoStart`; the registry is the source of truth and the
    change applies immediately on toggle. Skipped under `flutter test`
    (`Platform.environment.containsKey('FLUTTER_TEST')`) because fake-async
    timers never fire there.
  - A stale saved `hotkeyPassword` / `vdiEntryTitle` value from an older build
    is harmless: the service still reads it but the UI and hotkey registration
    ignore it.

## Important notes
- The product is branded **Typecraft** but the Dart package stays `type_the_clipboard`: the SharedPreferences path is derived from the package name, so renaming it would orphan existing settings in `%APPDATA%\com.example\type_the_clipboard`.
- The exe is `typecraft.exe`. Set it with `set_target_properties(... OUTPUT_NAME "typecraft")` in `windows/runner/CMakeLists.txt`; do **not** change `BINARY_NAME`/`project()` in `windows/CMakeLists.txt` — the Flutter build scaffolding resolves `$<TARGET_FILE_DIR:${BINARY_NAME}>` and fails if they differ from the project name.
- KeePass integration uses `keepass_flutter` from git (`https://github.com/ManyMath/ManyKee.git`, path `packages/keepass_flutter`) because the pub.dev archive is missing the required Rust crate.
- `keepass_flutter`'s FFI exposes **no** Auto-Type accessor (no `default_sequence`, no group `DefaultAutoTypeSequence`) even though `keepass-rs` parses it. A sequence stored natively in KeePassXC therefore cannot be read; this app stores its own in the entry attribute `AutoType` (`keepassAutoTypeKey` in `entry_form_dialog.dart`) and falls back to a non-submitting default. Fixing this properly needs an upstream FFI addition.
- **Databases created by Typecraft are flagged as weak by KeePass 2.x.** The native
  `kpxc_database_create` hardcodes `DatabaseConfig::default()`, whose KDF is
  keepass-rs's Argon2d with `iterations: 50, memory: 1024 * 1024` (1 MiB). KeePass's
  `Argon2Kdf.AreParametersWeak` flags anything with `iterations * memory < 2 * 64 MiB`,
  so 50 MiB loses against the required 128 MiB and KeePass offers to "set them to the
  current default values". KeePass's own defaults are 2 iterations × 64 MiB,
  parallelism 2, Argon2 version 0x13. No Dart or FFI entry point lets us pass a
  `DatabaseConfig`, so the fix needs a patched native build (or an upstream FFI change).
  Likewise the FFI has no re-key / re-save API: `Database` objects parsed by
  `Database.open` keep the *file's* `config`, so saving them again preserves the weak
  KDF — only a database built with `Database::new(config)` carries the config we set.
- `powershell -Command` treats everything after the script as commands, **not** `$args`. Pass values by interpolating quoted literals into the script (see `ScreenCaptureService._encodeScript`, `InputSimulator.hasSelectedText`).
- The `WH_KEYBOARD_LL` hook in `TypingGuard` is thread-affine: install, run and unhook must stay inside one `scheduleMicrotask`.
- `PowerShell -EncodedCommand` (base64 UTF-16LE) is the reliable way to run multi-line PowerShell from Dart; `-Command` mangles quoting. `OcrService` and the OCR test both use it.
- Native tests (`test/keepass_*_test.dart`) need `keepass_flutter_native.dll` in the project root; it is git-ignored and produced by `flutter build windows`.
- `flutter test` runs the live Windows OCR test in `test/ocr_service_test.dart`; it is skipped off Windows.
- `test/window_text_reader_test.dart` also runs live: it starts Notepad on a
  temp file and reads it through `WindowTextReader`. The test runner's isolate
  throws on plugin channels and is not STA, so the test sets
  `TextExtractor.usesPluginShortcuts = false`, which routes shortcuts through
  `SendKeys` and the clipboard through PowerShell (see `test/support/`).
  Production never takes that path.
- Outside Flutter, `SetForegroundWindow` is **refused** unless the caller owns
  the foreground, so the SendKeys fallback attaches the input queues with
  `AttachThreadInput` first. Without it the keystrokes go nowhere and every
  capture comes back empty.
- Measured UIA capability on this machine: Word exposes its whole body
  (`TextPattern` on the `_WwG` Document child of the `OpusApp` window); Windows
  11 Notepad, Excel and PowerPoint do not — Excel's 1 188 `DataItem`s carry
  only cell *addresses* (`A1`, `AA44`) and off-screen rows are absent from the
  tree entirely. Excel therefore goes through COM (measured: all 200 rows via
  `UsedRange`, ~7 s) and falls back to the clipboard without Office.
- DPAPI encryption only works on Windows; the non-Windows fallback is insecure and intended for testing only.
- MobilePASS automation is intentionally out of scope in this branch.
