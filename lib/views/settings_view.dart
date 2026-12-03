import 'dart:io';

import 'package:flutter/material.dart';
import 'package:type_the_clipboard/core/file_dialog.dart';
import 'package:type_the_clipboard/models/hotkey_binding.dart';
import 'package:type_the_clipboard/models/llm_provider.dart';
import 'package:type_the_clipboard/services/import_csv.dart';
import 'package:type_the_clipboard/services/keepass_service.dart';
import 'package:type_the_clipboard/services/llm_service.dart';
import 'package:type_the_clipboard/services/settings_service.dart';
import 'package:type_the_clipboard/services/text_extractor.dart';
import 'package:type_the_clipboard/startup_helper.dart';

class SettingsView extends StatefulWidget {
  final SettingsService settings;
  final VoidCallback onSaved;

  const SettingsView({
    super.key,
    required this.settings,
    required this.onSaved,
  });

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  late final TextEditingController _secretController;
  late final TextEditingController _llmUrlController;
  late final TextEditingController _llmKeyController;
  late final TextEditingController _llmModelController;
  late final TextEditingController _llmPromptController;
  late final TextEditingController _dbPathController;
  late final TextEditingController _dbKeyFileController;
  late final TextEditingController _dbPasswordController;
  late final TextEditingController _hotkeyShowController;
  late final TextEditingController _hotkeyCredentialsController;
  late final TextEditingController _hotkeyOtpController;
  late final TextEditingController _hotkeyClipboardController;

  bool _obscureSecret = true;
  bool _obscurePassword = true;
  bool _obscureApiKey = true;
  bool _captureScreenshot = false;
  bool _screenshotAsImage = false;
  bool _autoCapture = true;
  bool _pasteLongResults = true;
  CaptureMode _captureMode = CaptureMode.auto;
  bool _autoStart = false;
  String? _hotkeyError;
  /// Set when Create database / Test Connection is pressed with an empty
  /// master password; shown as a red `errorText` under the field.
  String? _passwordError;
  LlmProvider _llmProvider = LlmProvider.openAiCompatible;
  String? _testMessage;
  bool _testing = false;
  bool _creatingDb = false;
  bool _createWithKeyFile = false;
  String? _llmTestMessage;
  bool _testingLlm = false;
  bool _importing = false;

  @override
  void initState() {
    super.initState();
    final s = widget.settings;
    _secretController = TextEditingController(text: s.secretKey);
    _llmUrlController = TextEditingController(text: s.llmUrl);
    _llmKeyController = TextEditingController(text: s.llmApiKey);
    _llmModelController = TextEditingController(text: s.llmModel);
    _llmProvider = s.llmProvider;
    _llmPromptController = TextEditingController(text: s.llmSystemPrompt);
    _captureScreenshot = s.aiCaptureScreenshot;
    _screenshotAsImage = s.aiScreenshotAsImage;
    _autoCapture = s.aiAutoCaptureSelection;
    _dbPathController = TextEditingController(text: s.keepassDbPath);
    _dbKeyFileController = TextEditingController(text: s.keepassKeyFilePath);
    _dbPasswordController = TextEditingController(text: s.keepassMasterKey);
    _hotkeyShowController = TextEditingController(text: s.hotkeyShow);
    _hotkeyCredentialsController =
        TextEditingController(text: s.hotkeyCredentials);
    _hotkeyOtpController = TextEditingController(text: s.hotkeyOtp);
    _hotkeyClipboardController =
        TextEditingController(text: s.hotkeyClipboard);
    _captureMode = CaptureMode.fromKey(s.aiCaptureMode);
    _pasteLongResults = s.aiPasteLongResults;
    // The registry, not the settings file, is the source of truth here.
    StartupHelper.isAutoStartEnabled().then((enabled) {
      if (mounted) setState(() => _autoStart = enabled);
    });
  }

  @override
  void dispose() {
    _secretController.dispose();
    _llmUrlController.dispose();
    _llmKeyController.dispose();
    _llmModelController.dispose();
    _llmPromptController.dispose();
    _dbPathController.dispose();
    _dbKeyFileController.dispose();
    _dbPasswordController.dispose();
    _hotkeyShowController.dispose();
    _hotkeyCredentialsController.dispose();
    _hotkeyOtpController.dispose();
    _hotkeyClipboardController.dispose();
    super.dispose();
  }

  /// Applies the Windows-startup toggle immediately (it lives in the registry,
  /// not in the settings file) and reflects the real result.
  Future<void> _setAutoStart(bool enable) async {
    setState(() => _autoStart = enable);
    final ok = await StartupHelper.setAutoStart(enable);
    final actual = await StartupHelper.isAutoStartEnabled();
    if (!mounted) return;
    setState(() => _autoStart = actual);
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(
            ok
                ? (enable
                    ? 'Typecraft will start with Windows.'
                    : 'Typecraft will no longer start with Windows.')
                : 'Could not change the startup setting.',
          ),
          duration: const Duration(seconds: 3),
        ),
      );
  }

  Future<void> _save() async {
    // A master password is mandatory whenever a KeePass database is set up.
    final dbPath = _dbPathController.text.trim();
    if (dbPath.isNotEmpty && !_requirePassword()) return;
    if (dbPath.isNotEmpty) _passwordError = null;
    // Validate hotkeys: every field must parse and all must be distinct.
    final bindings = <String, HotkeyBinding?>{
      'Show Typecraft': HotkeyBinding.parse(_hotkeyShowController.text),
      'Show clipboard': HotkeyBinding.parse(_hotkeyClipboardController.text),
      'Show credentials': HotkeyBinding.parse(_hotkeyCredentialsController.text),
      'Type current OTP': HotkeyBinding.parse(_hotkeyOtpController.text),
    };
    for (final entry in bindings.entries) {
      if (entry.value == null) {
        setState(() => _hotkeyError =
            '${entry.key}: "${_hotkeyFieldFor(entry.key).text.trim()}" is not '
            'a valid combination. Use modifiers + key, e.g. ctrl+alt+space.');
        return;
      }
    }
    final seen = <String, String>{};
    for (final entry in bindings.entries) {
      final canonical = entry.value!.canonical;
      final clash = seen[canonical];
      if (clash != null) {
        setState(() => _hotkeyError =
            '${entry.key} and $clash use the same combination '
            '(${entry.value!.display}). Pick different ones.');
        return;
      }
      seen[canonical] = entry.key;
    }

    // Some combinations can never work: Windows reserves them (Ctrl+Esc,
    // Ctrl+Shift+Esc) and a low-level hook is never even called for them, so
    // the keys go to the target application instead. Reject them here rather
    // than let the user discover it while text is being typed.
    final reserved = HotkeyBinding.reservedCombinations(bindings.values);
    if (reserved != null) {
      setState(() => _hotkeyError =
          '$reserved is reserved by Windows and cannot be used as a '
          'hotkey. Pick something else, e.g. ctrl+alt+a.');
      return;
    }

    setState(() => _hotkeyError = null);

    await widget.settings.save(
      secretKey: _secretController.text.trim(),
      llmUrl: _llmUrlController.text.trim(),
      llmApiKey: _llmKeyController.text.trim(),
      llmModel: _llmModelController.text.trim(),
      llmProvider: _llmProvider,
      llmSystemPrompt: _llmPromptController.text.trim(),
      aiCaptureScreenshot: _captureScreenshot,
      aiScreenshotAsImage: _screenshotAsImage,
      aiAutoCaptureSelection: _autoCapture,
      aiCaptureMode: _captureMode.key,
      aiPasteLongResults: _pasteLongResults,
      keepassDbPath: _dbPathController.text.trim(),
      keepassMasterKey: _dbPasswordController.text,
      keepassKeyFilePath: _dbKeyFileController.text.trim(),
      hotkeyShow: bindings['Show Typecraft']!.canonical,
      hotkeyClipboard: bindings['Show clipboard']!.canonical,
      hotkeyCredentials: bindings['Show credentials']!.canonical,
      hotkeyOtp: bindings['Type current OTP']!.canonical,
    );
    // Connection settings may have changed; drop the cached handle so the
    // Credentials tab reopens with the new path / credentials.
    KeePassService.closeAll();
    widget.onSaved();
    // Stay open so the confirmation is actually visible. It used to hide on
    // the next line, which tore the window away before the SnackBar could
    // paint — the user saw it close with no sign the save had worked.
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Settings saved'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  /// A master password is mandatory for every KeePass operation, whether the
  /// database already exists or is about to be created. Returns `true` and
  /// paints a red error under the field when it is missing.
  bool _requirePassword() {
    if (_dbPasswordController.text.trim().isNotEmpty) {
      if (_passwordError != null) setState(() => _passwordError = null);
      return true;
    }
    setState(() {
      _passwordError = 'Enter the master password to continue.';
      _testMessage = null;
    });
    return false;
  }

  Future<void> _testKeePass() async {
    if (!_requirePassword()) return;
    // Forget any handle opened earlier (possibly with another password), so
    // the test really opens the file with what is in the field now.
    KeePassService.closeAll();
    // Temporarily use the values from the text fields so the user can test
    // before saving.
    final testSettings = _KeePassSettingsOverlay(widget.settings, this);

    setState(() {
      _testing = true;
      _testMessage = null;
    });

    try {
      final count = await KeePassService(testSettings).testConnection();
      setState(() {
        _testing = false;
        _testMessage = count >= 0
            ? 'KeePass opened successfully. Found $count entries.'
            : 'Could not open KeePass database. Check path and credentials.';
      });
    } catch (e) {
      setState(() {
        _testing = false;
        _testMessage = 'Error: $e';
      });
    }
  }

  Future<void> _testLlm() async {
    final testSettings = _LlmSettingsOverlay(widget.settings, this);
    if (!testSettings.hasLlmConfig) {
      setState(() {
        _llmTestMessage = _llmProvider == LlmProvider.googleGemini
            ? 'Gemini needs an API key and a model.'
            : 'LLM base URL and API key are required.';
      });
      return;
    }

    setState(() {
      _testingLlm = true;
      _llmTestMessage = null;
    });

    try {
      final response = await LlmService(testSettings).rephrase('Say OK.');
      final preview = response.length > 80
          ? '${response.substring(0, 80)}...'
          : response;
      setState(() {
        _testingLlm = false;
        _llmTestMessage = 'LLM reachable. Response: $preview';
      });
    } catch (e) {
      setState(() {
        _testingLlm = false;
        _llmTestMessage = 'Error: $e';
      });
    }
  }

  /// Opens a native dialog to pick an **existing** `.kdbx` file.
  ///
  /// Creating a database always goes through [createDatabase], which asks for
  /// its own location, so this only ever opens an existing file.
  Future<void> _browseDbPath() async {
    final path = FileDialog.open(
      title: 'Choose existing KeePass database',
      filter: FileDialog.kdbxFilter,
      initialDirectory: _directoryOf(_dbPathController.text) ??
          _defaultKeepassDirectory(),
    );
    if (path == null || !mounted) return;
    setState(() {
      _dbPathController.text = path;
      // A different database normally has its own key file.
      if (_dbKeyFileController.text.trim().isNotEmpty) {
        _dbKeyFileController.text = '';
      }
      _testMessage = null;
    });
  }

  /// Opens a native dialog to fill the key-file path field.
  Future<void> _browseKeyFile() async {
    final path = FileDialog.open(
      title: 'Choose KeePass key file',
      filter: FileDialog.keyFilter,
      initialDirectory: _directoryOf(_dbKeyFileController.text) ??
          _directoryOf(_dbPathController.text),
    );
    if (path == null || !mounted) return;
    setState(() {
      _dbKeyFileController.text = path;
      _testMessage = null;
    });
  }

  /// Creates a brand-new `.kdbx` (plus a `.keyx` when key-file protection is
  /// enabled) and fills the form so the user can test it and press Save.
  Future<void> _createDatabase() async {
    if (_creatingDb || _importing) return;
    if (!_requirePassword()) return;
    final password = _dbPasswordController.text;
    final keyFileEnabled = _useKeyFile;

    final dbPath = FileDialog.save(
      title: 'Create KeePass database',
      filter: FileDialog.kdbxFilter,
      suggestedName: _suggestedDbName(),
      initialDirectory: _directoryOf(_dbPathController.text) ??
          _defaultKeepassDirectory(),
    );
    if (dbPath == null || !mounted) return;

    var keyFilePath = '';
    if (keyFileEnabled) {
      keyFilePath = FileDialog.save(
        title: 'Create or reuse key file',
        filter: FileDialog.keyFilter,
        suggestedName: '${_fileStem(dbPath)}.keyx',
        initialDirectory: _directoryOf(dbPath),
      ) ??
          '${_withoutExtension(dbPath)}.keyx';
    }

    setState(() {
      _creatingDb = true;
      _testMessage = null;
    });

    try {
      await KeePassService.createDatabase(
        dbPath,
        password: password,
        keyFilePath: keyFileEnabled ? keyFilePath : null,
      );
      // The file was written. Forget cached handles so nothing stale is
      // reused for the form's new path.
      KeePassService.closeAll();
      if (!mounted) return;
      // Reopen the file once with exactly what was written to disk, so an
      // unreadable database is reported here instead of the first time the
      // user opens the tab. This bypasses the shared cache on purpose.
      final verified = KeePassService.verifyOpen(
        dbPath,
        password: password,
        keyFilePath: keyFileEnabled ? keyFilePath : null,
      );
      setState(() {
        _creatingDb = false;
        _dbPathController.text = dbPath;
        _dbKeyFileController.text = keyFileEnabled ? keyFilePath : '';
        // The form now points at a fresh database that opens with the entered
        // password, so a "could not be opened" message left over from the
        // previously configured database no longer applies.
        _testMessage = verified
            ? 'Database created at $dbPath. Press Save to use it.'
            : 'Database created at $dbPath, but it could not be reopened. '
                'Check the password and key file.';
      });
    } catch (e) {
      debugPrint('[Settings] create database failed: $e');
      if (!mounted) return;
      setState(() {
        _creatingDb = false;
        _testMessage = 'Could not create the database: $e';
      });
    }
  }

  /// Imports a Chrome / Edge / Brave / Firefox password export (CSV) into the
  /// configured database — creating one first when no database exists yet.
  Future<void> _importPasswords() async {
    if (_importing || _creatingDb) return;
    if (!_requirePassword()) return;

    final csvPath = FileDialog.open(
      title: 'Import browser passwords',
      filter: 'Password export (*.csv)\u0000*.csv\u0000'
          'All files (*.*)\u0000*.*\u0000\u0000',
      initialDirectory: _directoryOf(_dbPathController.text),
    );
    if (csvPath == null || !mounted) return;

    setState(() => _importing = true);

    try {
      final file = File(csvPath);
      final parsed = ImportCsv.parse(await file.readAsString());
      if (parsed.credentials.isEmpty) {
        if (!mounted) return;
        setState(() => _importing = false);
        _showTransientMessage(
          'The file contained no importable credentials.',
          isError: true,
        );
        return;
      }

      // No database configured? Offer to create one right here.
      var dbPath = _dbPathController.text.trim();
      var keyFilePath = _dbKeyFileController.text.trim();
      if (dbPath.isEmpty) {
        final created = await _createDatabaseForImport();
        if (!mounted) return;
        if (created == null) {
          setState(() => _importing = false);
          _showTransientMessage('Import cancelled: no database selected.',
              isError: true);
          return;
        }
        dbPath = created.dbPath;
        keyFilePath = created.keyFilePath;
      }

      final target = _KeePassSettingsOverlay(widget.settings, this);
      final service = KeePassService(target);
      final summary = await service.importCredentials(parsed.credentials);
      if (!mounted) return;
      setState(() {
        _importing = false;
        _dbPathController.text = dbPath;
        _dbKeyFileController.text = keyFilePath;
      });
      _showTransientMessage([
        'Imported ${parsed.count} browser rows: ${summary.label}',
        if (parsed.skipped > 0)
          '${parsed.skipped} row(s) in the file were empty and skipped.',
        'Press Save to store these settings.',
      ].join('\n'));
    } on FormatException catch (e) {
      if (!mounted) return;
      setState(() => _importing = false);
      _showTransientMessage(
        'Not a browser password export: ${e.message}',
        isError: true,
      );
    } catch (e) {
      debugPrint('[Settings] import failed: $e');
      if (!mounted) return;
      setState(() => _importing = false);
      _showTransientMessage('Import failed: $e', isError: true);
    }
  }

  /// Shows a message in a snackbar that dismisses itself.
  ///
  /// Import / create results used to be painted as persistent labels in the
  /// form, which stayed on screen until the app was restarted.
  void _showTransientMessage(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: Duration(seconds: isError ? 6 : 5),
          backgroundColor:
              isError ? const Color(0xFF7F2A2C) : const Color(0xFF2D4B36),
          action: SnackBarAction(
            label: 'Dismiss',
            textColor: const Color(0xFFCDD6F4),
            onPressed: () =>
                ScaffoldMessenger.of(context).hideCurrentSnackBar(),
          ),
        ),
      );
  }

  /// Asks for a path and creates an empty database for the import.
  Future<({String dbPath, String keyFilePath})?> _createDatabaseForImport() async {
    if (!_requirePassword()) return null;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF1E1E2E),
        title: const Text(
          'No database configured',
          style: TextStyle(color: Color(0xFFCDD6F4), fontSize: 14),
        ),
        content: Text(
          'Create a new KeePass database to hold the imported passwords?',
          style: TextStyle(color: const Color(0xFFA6ADC8), fontSize: 12),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return null;

    final dbPath = FileDialog.save(
      title: 'Create KeePass database',
      filter: FileDialog.kdbxFilter,
      suggestedName: _suggestedDbName(),
      initialDirectory: _defaultKeepassDirectory(),
    );
    if (dbPath == null) return null;

    final useKeyFile = _useKeyFile;
    final keyFilePath = useKeyFile
        ? (_dbKeyFileController.text.trim().isEmpty
            ? '${_withoutExtension(dbPath)}.keyx'
            : _dbKeyFileController.text.trim())
        : '';
    // createDatabase writes the key file itself when it is missing.
    await KeePassService.createDatabase(
      dbPath,
      password: _dbPasswordController.text,
      keyFilePath: useKeyFile ? keyFilePath : null,
    );
    KeePassService.closeAll();
    return (dbPath: dbPath, keyFilePath: keyFilePath);
  }

  bool get _useKeyFile => _createWithKeyFile;

  String _suggestedDbName() {
    final host = Platform.environment['USERNAME'] ?? 'Typecraft';
    return host.isEmpty ? 'Typecraft.kdbx' : 'Typecraft-$host.kdbx';
  }

  static String? _directoryOf(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return null;
    final index = trimmed.lastIndexOf(RegExp(r'[\\/]'));
    if (index <= 0) return null;
    return trimmed.substring(0, index);
  }

  static String _fileStem(String path) {
    final name = path.split(RegExp(r'[\\/]')).last;
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(0, dot) : name;
  }

  static String _withoutExtension(String path) {
    final dot = path.lastIndexOf('.');
    final slash = path.lastIndexOf(RegExp(r'[\\/]'));
    return dot > slash ? path.substring(0, dot) : path;
  }

  static String? _defaultKeepassDirectory() {
    final userProfile = Platform.environment['USERPROFILE'];
    if (userProfile == null || userProfile.isEmpty) return null;
    final documents = '$userProfile\\Documents';
    return Directory(documents).existsSync() ? documents : userProfile;
  }

  Widget _buildCheckboxRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged,
  ) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          SizedBox(
            height: 24,
            width: 24,
            child: Checkbox(
              value: value,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              onChanged: (next) => onChanged(next ?? false),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: GestureDetector(
              onTap: () => onChanged(!value),
              child: Text(
                label,
                style: const TextStyle(
                  color: Color(0xFFCDD6F4),
                  fontSize: 10,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Capture mode for the AI tab and the global hotkey.
  Widget _buildCaptureModeField() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DropdownButtonFormField<CaptureMode>(
        initialValue: _captureMode,
        dropdownColor: const Color(0xFF181825),
        decoration: InputDecoration(
          labelText: 'Capture mode',
          labelStyle: const TextStyle(color: Color(0xFFA6ADC8), fontSize: 11),
          filled: true,
          fillColor: const Color(0xFF181825),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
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
        style: const TextStyle(color: Color(0xFFCDD6F4), fontSize: 12),
        onChanged: (value) {
          if (value != null) setState(() => _captureMode = value);
        },
        items: CaptureMode.values
            .map(
              (mode) => DropdownMenuItem(
                value: mode,
                child: Text(mode.label),
              ),
            )
            .toList(),
      ),
    );
  }

  Widget _buildSectionTitle(String title) {    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Text(
        title,
        style: const TextStyle(
          color: Color(0xFF89B4FA),
          fontSize: 11,
          fontWeight: FontWeight.bold,
        ),
      ),
    );
  }

  Widget _buildTextField(
    TextEditingController controller,
    String label, {
    String? hint,
    bool obscure = false,
    Widget? suffixIcon,
    int? maxLines,
    String? errorText,
    ValueChanged<String>? onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TextField(
        controller: controller,
        obscureText: obscure,
        maxLines: maxLines ?? 1,
        onChanged: onChanged,
        style: const TextStyle(
          color: Color(0xFFCDD6F4),
          fontSize: 12,
        ),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          labelStyle: const TextStyle(color: Color(0xFFA6ADC8), fontSize: 11),
          hintStyle: const TextStyle(color: Color(0xFF9399B2), fontSize: 11),
          errorText: errorText,
          errorStyle: const TextStyle(color: Color(0xFFE78284), fontSize: 10),
          filled: true,
          fillColor: const Color(0xFF181825),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(
              color: errorText == null
                  ? const Color(0xFF45475A)
                  : const Color(0xFFE78284),
            ),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(
              color: errorText == null
                  ? const Color(0xFF89B4FA)
                  : const Color(0xFFE78284),
            ),
          ),
          suffixIcon: suffixIcon,
        ),
      ),
    );
  }

  /// A hotkey field that shows what the typed combination currently means
  /// and flags values that cannot be parsed.
  Widget _buildHotkeyField(
    TextEditingController controller,
    String label,
    String fallback,
  ) {
    final binding = HotkeyBinding.parse(controller.text);
    final hint = binding?.display ?? 'invalid - using $fallback';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: TextField(
        controller: controller,
        style: const TextStyle(color: Color(0xFFCDD6F4), fontSize: 12),
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          labelStyle: const TextStyle(color: Color(0xFFA6ADC8), fontSize: 11),
          hintStyle: TextStyle(
            color: binding == null
                ? const Color(0xFFE78284)
                : const Color(0xFF9399B2),
            fontSize: 11,
          ),
          helperText: binding == null ? null : hint,
          helperStyle: const TextStyle(color: Color(0xFFA6E3A1), fontSize: 9),
          filled: true,
          fillColor: const Color(0xFF181825),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 10,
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
    );
  }

  /// Folder button that sits next to a path field and opens a dialog.
  ///
  /// The chip is drawn by hand rather than through `OutlinedButton` / the
  /// default `IconButton` styling, which resolved a nearly invisible icon on
  /// this dark surface. A plain `Container` + `IconTheme` keeps the glyph
  /// colour and size deterministic.
  Widget _buildBrowseButton({
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, left: 6),
      child: Tooltip(
        message: tooltip,
        child: Material(
          color: const Color(0xFF313244),
          borderRadius: BorderRadius.circular(8),
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: onTap,
            child: Container(
              width: 40,
              height: 39,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFF7F849C)),
              ),
              child: const IconTheme(
                data: IconThemeData(color: Color(0xFFF5E0DC), size: 20),
                child: Icon(Icons.folder_open),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Maps a hotkey label back to its controller, for error messages.
  TextEditingController _hotkeyFieldFor(String label) {
    switch (label) {
      case 'Show Typecraft':
        return _hotkeyShowController;
      case 'Show clipboard':
        return _hotkeyClipboardController;
      case 'Show credentials':
        return _hotkeyCredentialsController;
      default:
        return _hotkeyOtpController;
    }
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildSectionTitle('Application'),
          _buildCheckboxRow(
            'Start Typecraft when Windows starts',
            _autoStart,
            _setAutoStart,
          ),
          _buildSectionTitle('TOTP'),
          _buildTextField(
            _secretController,
            'Shared Secret (Base32)',
            hint: 'e.g. JBSWY3DPEHPK3PXP',
            obscure: _obscureSecret,
            suffixIcon: IconButton(
              icon: Icon(
                _obscureSecret ? Icons.visibility_off : Icons.visibility,
                size: 14,
                color: const Color(0xFFA6ADC8),
              ),
              onPressed: () => setState(
                () => _obscureSecret = !_obscureSecret,
              ),
            ),
          ),
          _buildSectionTitle('AI / LLM'),
          _buildTextField(
            _llmUrlController,
            'API Base URL',
            hint: _llmProvider.defaultBaseUrl,
          ),
          _buildTextField(
            _llmKeyController,
            'API Key',
            obscure: _obscureApiKey,
            suffixIcon: IconButton(
              icon: Icon(
                _obscureApiKey ? Icons.visibility_off : Icons.visibility,
                size: 14,
                color: const Color(0xFFA6ADC8),
              ),
              onPressed: () => setState(
                () => _obscureApiKey = !_obscureApiKey,
              ),
            ),
          ),
          _buildTextField(
            _llmModelController,
            'Model',
            hint: 'gpt-4o-mini',
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: DropdownButtonFormField<LlmProvider>(
              initialValue: _llmProvider,
              dropdownColor: const Color(0xFF181825),
              decoration: InputDecoration(
                labelText: 'Provider',
                labelStyle: const TextStyle(
                  color: Color(0xFFA6ADC8),
                  fontSize: 11,
                ),
                filled: true,
                fillColor: const Color(0xFF181825),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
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
              style: const TextStyle(
                color: Color(0xFFCDD6F4),
                fontSize: 12,
              ),
              onChanged: (value) {
                if (value == null) return;
                setState(() {
                  _llmProvider = value;
                  // Prefill sensible defaults so switching provider works
                  // without knowing the exact URL/model naming.
                  if (_llmUrlController.text.trim().isEmpty) {
                    _llmUrlController.text = value.defaultBaseUrl;
                  }
                  if (_llmModelController.text.trim().isEmpty) {
                    _llmModelController.text = value.defaultModel;
                  }
                });
              },
              items: LlmProvider.values
                  .map(
                    (p) => DropdownMenuItem(
                      value: p,
                      child: Text(p.label),
                    ),
                  )
                  .toList(),
            ),
          ),
          _buildTextField(
            _llmPromptController,
            'System Prompt',
            maxLines: 3,
          ),
          _buildCheckboxRow(
            'Read the focused window and run the task when Ctrl+Alt+Space is '
            'pressed (off = just open the AI tab)',
            _autoCapture,
            (value) => setState(() => _autoCapture = value),
          ),
          _buildCaptureModeField(),
          _buildCheckboxRow(
            'Paste long results instead of typing them character by character '
            '(much faster; turn off if pasting is blocked by policy)',
            _pasteLongResults,
            (value) => setState(() => _pasteLongResults = value),
          ),
          _buildCheckboxRow(
            'Attach a screenshot of the selected area to AI requests',
            _captureScreenshot,
            (value) => setState(() => _captureScreenshot = value),
          ),
          _buildCheckboxRow(
            'Send only the text read from the screenshot (local Windows OCR, '
            'text models, no image upload)',
            _screenshotAsImage,
            (value) => setState(() => _screenshotAsImage = value),
          ),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFCDD6F4),
                    side: const BorderSide(color: Color(0xFF45475A)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onPressed: _testingLlm ? null : _testLlm,
                  child: _testingLlm
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Test LLM'),
                ),
              ),
            ],
          ),
          if (_llmTestMessage != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _llmTestMessage!,
                style: TextStyle(
                  color: _llmTestMessage!.startsWith('LLM reachable')
                      ? const Color(0xFFA6E3A1)
                      : const Color(0xFFE78284),
                  fontSize: 11,
                ),
              ),
            ),
          _buildSectionTitle('KeePass'),
          Row(
            children: [
              Expanded(
                child: _buildTextField(
                  _dbPathController,
                  'Database Path (.kdbx)',
                ),
              ),
              _buildBrowseButton(tooltip: 'Choose database path', onTap: _browseDbPath),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: _buildTextField(
                  _dbKeyFileController,
                  'Key File Path (optional)',
                ),
              ),
              _buildBrowseButton(tooltip: 'Choose key file', onTap: _browseKeyFile),
            ],
          ),
          _buildTextField(
            _dbPasswordController,
            'Master Password / Key',
            obscure: _obscurePassword,
            errorText: _passwordError,
            onChanged: (value) {
              if (_passwordError != null && value.trim().isNotEmpty) {
                setState(() => _passwordError = null);
              }
            },
            suffixIcon: IconButton(
              icon: Icon(
                _obscurePassword ? Icons.visibility_off : Icons.visibility,
                size: 14,
                color: const Color(0xFFA6ADC8),
              ),
              onPressed: () => setState(
                () => _obscurePassword = !_obscurePassword,
              ),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFCDD6F4),
                    side: const BorderSide(color: Color(0xFF45475A)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onPressed: _testing ? null : _testKeePass,
                  child: _testing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Test Connection'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFCDD6F4),
                    side: const BorderSide(color: Color(0xFF45475A)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onPressed: (_creatingDb || _importing) ? null : _createDatabase,
                  child: _creatingDb
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('Create database'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _buildCheckboxRow(
            'Also create a .keyx key file (used together with the password)',
            _createWithKeyFile,
            (value) => setState(() => _createWithKeyFile = value),
          ),
          const Text(
            'No KeePass database yet? Enter a path and a master password, then '
            'press Create database. New KeePass users can start here.',
            style: TextStyle(color: Color(0xFF9399B2), fontSize: 9),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFCDD6F4),
                    side: const BorderSide(color: Color(0xFF45475A)),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onPressed: (_creatingDb || _importing) ? null : _importPasswords,
                  icon: _importing
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.upload_file, size: 14),
                  label: const Text('Import browser passwords (CSV)'),
                ),
              ),
            ],
          ),
          const Text(
            'Chrome / Edge / Brave: Settings > Passwords > Export. Firefox: '
            'Logins > ... > Export. Rows that already exist with the same '
            'title, username and password are skipped; a different password '
            'gets a new entry titled -1, -2, ... New entries go to an '
            '"Imported" group.',
            style: TextStyle(color: Color(0xFF9399B2), fontSize: 9),
          ),
          if (_testMessage != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _testMessage!,
                style: TextStyle(
                  color: _testMessage!.startsWith('Could not') ||
                          _testMessage!.startsWith('Error') ||
                          _testMessage!.contains('could not be reopened')
                      ? const Color(0xFFE78284)
                      : const Color(0xFFA6E3A1),
                  fontSize: 11,
                ),
              ),
            ),
          const SizedBox(height: 16),
          _buildSectionTitle('Keyboard shortcuts'),
          const Text(
            'Global combinations, usable from any application. Format: '
            'modifiers + key, e.g. ctrl+alt+space. Changes apply after Save.',
            style: TextStyle(color: Color(0xFF9399B2), fontSize: 9),
          ),
          const SizedBox(height: 8),
          _buildHotkeyField(
            _hotkeyShowController,
            'Show Typecraft',
            SettingsService.defaultHotkeyShow,
          ),
          _buildHotkeyField(
            _hotkeyClipboardController,
            'Show clipboard',
            SettingsService.defaultHotkeyClipboard,
          ),
          _buildHotkeyField(
            _hotkeyCredentialsController,
            'Show credentials',
            SettingsService.defaultHotkeyCredentials,
          ),
          _buildHotkeyField(
            _hotkeyOtpController,
            'Type current OTP',
            SettingsService.defaultHotkeyOtp,
          ),
          const Text(
            'In the Credentials tab: Up/Down to pick an entry, Enter to type '
            'the Auto-Type sequence, "u" for username only, "p" for password '
            'only.',
            style: TextStyle(color: Color(0xFF9399B2), fontSize: 9),
          ),
          const SizedBox(height: 6),
          const Text(
            'Typing stops by itself as soon as the target window loses focus. '
            'There is no separate abort key: a global combination reaches the '
            'target application and is typed into it.',
            style: TextStyle(color: Color(0xFF9399B2), fontSize: 9),
          ),
          if (_hotkeyError != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _hotkeyError!,
                style: const TextStyle(
                  color: Color(0xFFE78284),
                  fontSize: 10,
                ),
              ),
            ),
          const SizedBox(height: 16),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF89B4FA),
              foregroundColor: const Color(0xFF1E1E2E),
              padding: const EdgeInsets.symmetric(vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            onPressed: _save,
            child: const Text(
              'Save',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }
}

/// A temporary overlay that reads the KeePass form fields so the user can
/// test before saving.
class _KeePassSettingsOverlay implements SettingsService {
  final SettingsService _base;
  final _SettingsViewState _state;

  _KeePassSettingsOverlay(this._base, this._state);

  @override
  String get secretKey => _base.secretKey;

  @override
  String get llmUrl => _base.llmUrl;

  @override
  String get llmApiKey => _base.llmApiKey;

  @override
  String get llmModel => _base.llmModel;

  @override
  String get llmSystemPrompt => _base.llmSystemPrompt;

  @override
  String get keepassDbPath => _state._dbPathController.text.trim();

  @override
  String get keepassKeyFilePath => _state._dbKeyFileController.text.trim();

  @override
  String get keepassMasterKey => _state._dbPasswordController.text;

  @override
  String get vdiEntryTitle => _base.vdiEntryTitle;

  @override
  bool get hasLlmConfig => _base.hasLlmConfig;

  @override
  bool get hasTotpSecret => secretKey.isNotEmpty;

  @override
  bool get hasKeepassConfig =>
      keepassDbPath.isNotEmpty && keepassMasterKey.isNotEmpty;

  @override
  Future<void> save({
    required String secretKey,
    required String llmUrl,
    required String llmApiKey,
    required String llmModel,
    required LlmProvider llmProvider,
    String llmSystemPrompt = '',
    bool aiCaptureScreenshot = false,
    bool aiScreenshotAsImage = false,
    bool aiAutoCaptureSelection = true,
    String? aiCaptureMode,
    bool aiPasteLongResults = true,
    required String keepassDbPath,
    required String keepassMasterKey,
    required String keepassKeyFilePath,
    String? hotkeyShow,
    String? hotkeyClipboard,
    String? hotkeyCredentials,
    String? hotkeyOtp,
    String? hotkeyPassword,
    String? vdiEntryTitle,
  }) {
    throw UnsupportedError('Test overlay cannot save');
  }

  // DPAPI helpers are not used through this overlay.
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A temporary overlay that reads the LLM form fields so the user can test
/// before saving.
class _LlmSettingsOverlay implements SettingsService {
  final SettingsService _base;
  final _SettingsViewState _state;

  _LlmSettingsOverlay(this._base, this._state);

  @override
  String get secretKey => _base.secretKey;

  @override
  String get llmUrl => _state._llmUrlController.text.trim();

  @override
  String get llmApiKey => _state._llmKeyController.text.trim();

  @override
  String get llmModel => _state._llmModelController.text.trim();

  @override
  LlmProvider get llmProvider => _state._llmProvider;

  @override
  String get llmSystemPrompt => _state._llmPromptController.text.trim();

  @override
  String get keepassDbPath => _base.keepassDbPath;

  @override
  String get keepassKeyFilePath => _base.keepassKeyFilePath;

  @override
  String get keepassMasterKey => _base.keepassMasterKey;

  @override
  String get vdiEntryTitle => _base.vdiEntryTitle;

  @override
  bool get hasLlmConfig {
    switch (llmProvider) {
      case LlmProvider.openAiCompatible:
      case LlmProvider.anthropic:
        return llmUrl.isNotEmpty && llmApiKey.isNotEmpty;
      case LlmProvider.googleGemini:
        return llmApiKey.isNotEmpty && llmModel.isNotEmpty;
    }
  }

  @override
  bool get hasTotpSecret => _base.hasTotpSecret;

  @override
  bool get hasKeepassConfig => _base.hasKeepassConfig;

  @override
  Future<void> save({
    required String secretKey,
    required String llmUrl,
    required String llmApiKey,
    required String llmModel,
    required LlmProvider llmProvider,
    String llmSystemPrompt = '',
    bool aiCaptureScreenshot = false,
    bool aiScreenshotAsImage = false,
    bool aiAutoCaptureSelection = true,
    String? aiCaptureMode,
    bool aiPasteLongResults = true,
    required String keepassDbPath,
    required String keepassMasterKey,
    required String keepassKeyFilePath,
    String? hotkeyShow,
    String? hotkeyClipboard,
    String? hotkeyCredentials,
    String? hotkeyOtp,
    String? hotkeyPassword,
    String? vdiEntryTitle,
  }) {
    throw UnsupportedError('Test overlay cannot save');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
