import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:xterm/xterm.dart';

import '../../app/platform_layout.dart';
import '../../app/providers.dart';
import '../../data/models/host.dart';
import '../../data/secure/safe_log.dart';
import '../../services/local_host_bootstrap.dart';

class TerminalSessionScreen extends ConsumerStatefulWidget {
  const TerminalSessionScreen({
    super.key,
    required this.hostId,
    this.initialDirectory,
  });

  final String hostId;

  /// Working directory after the shell opens (agent project directory).
  final String? initialDirectory;

  @override
  ConsumerState<TerminalSessionScreen> createState() =>
      _TerminalSessionScreenState();
}

class _TerminalSessionScreenState extends ConsumerState<TerminalSessionScreen> {
  final _terminal = Terminal(maxLines: 10000);
  final _terminalController = TerminalController();

  /// Local PTY (VS Code-style) for This Mac / This PC — no SSH / Remote Login.
  Pty? _pty;
  StreamSubscription<Uint8List>? _ptyOutSub;

  /// SSH interactive shell for real remote hosts.
  SSHClient? _client;
  SSHSession? _session;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;

  bool _connecting = true;
  bool _usingLocalPty = false;
  bool _hasSelection = false;
  String? _error;
  String _title = 'Terminal';

  @override
  void initState() {
    super.initState();
    _terminalController.addListener(_onSelectionChanged);
    _connect();
  }

  void _onSelectionChanged() {
    final has = _terminalController.selection != null;
    if (has == _hasSelection) return;
    if (has) {
      HapticFeedback.selectionClick();
    }
    setState(() => _hasSelection = has);
  }

  String? _selectedText() {
    final selection = _terminalController.selection;
    if (selection == null) return null;
    final text = _terminal.buffer.getText(selection);
    return text.isEmpty ? null : text;
  }

  Future<void> _copySelection() async {
    final text = _selectedText();
    if (text == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Long-press text to select, then Copy.'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    await Clipboard.setData(ClipboardData(text: text));
    _terminalController.clearSelection();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Copied'),
        duration: Duration(seconds: 1),
      ),
    );
  }

  Future<void> _pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Clipboard is empty'),
          duration: Duration(seconds: 1),
        ),
      );
      return;
    }
    _terminal.paste(text);
    _terminalController.clearSelection();
  }

  Future<void> _connect() async {
    setState(() {
      _connecting = true;
      _error = null;
      _usingLocalPty = false;
    });
    _terminal.write('Connecting…\r\n');

    try {
      final host = await ref.read(appDatabaseProvider).getHost(widget.hostId);
      if (host == null) {
        throw StateError('Host not found');
      }
      _title = host.displayLabel;

      // Same idea as VS Code’s integrated terminal: spawn a local shell via
      // forkpty / ConPTY. No Remote Login / OpenSSH Server required.
      if (isDesktopLocalHostPlatform && isLocalThisComputerHost(host)) {
        await _connectLocalPty(host);
        return;
      }

      await _connectSsh(host);
    } catch (e) {
      SafeLog.d('terminal connect failed', e);
      final host = await ref.read(appDatabaseProvider).getHost(widget.hostId);
      final message = host == null
          ? e.toString()
          : describeLocalHostConnectError(e, host);
      _terminal.write('\r\nFailed: $message\r\n');
      await _disconnect();
      if (mounted) {
        setState(() {
          _connecting = false;
          _error = message;
        });
      }
    }
  }

  Future<void> _connectLocalPty(Host host) async {
    _bindResize();
    final shell = _localShellExecutable();
    final rows = _terminal.viewHeight > 0 ? _terminal.viewHeight : 24;
    final cols = _terminal.viewWidth > 0 ? _terminal.viewWidth : 80;
    final cwd = widget.initialDirectory?.trim();
    final workingDirectory = (cwd != null && cwd.isNotEmpty) ? cwd : null;

    final pty = Pty.start(
      shell,
      arguments: Platform.isWindows ? const <String>[] : const ['-l'],
      workingDirectory: workingDirectory,
      environment: {
        ...Platform.environment,
        'TERM': 'xterm-256color',
        'COLORTERM': 'truecolor',
      },
      rows: rows,
      columns: cols,
    );
    _pty = pty;
    _usingLocalPty = true;
    _pushCurrentSize();

    _terminal.buffer.clear();
    _terminal.buffer.setCursor(0, 0);

    if (workingDirectory != null) {
      final leaf =
          workingDirectory.split(RegExp(r'[/\\]+')).where((s) => s.isNotEmpty);
      final name = leaf.isEmpty ? workingDirectory : leaf.last;
      _title = '${host.displayLabel} · $name';
    }

    _terminal.onTitleChange = (title) {
      if (!mounted) return;
      setState(() => _title = title.isEmpty ? host.displayLabel : title);
    };

    _terminal.onOutput = (data) {
      pty.write(Uint8List.fromList(utf8.encode(data)));
    };

    _ptyOutSub = pty.output.listen(
      (data) => _terminal.write(utf8.decode(data, allowMalformed: true)),
      onError: (Object e) => SafeLog.d('local pty output error', e),
      onDone: () {
        _terminal.write('\r\n[session closed]\r\n');
      },
    );

    unawaited(
      pty.exitCode.then((code) {
        _terminal.write('\r\n[exit $code]\r\n');
      }),
    );

    if (mounted) {
      setState(() {
        _connecting = false;
        _error = null;
      });
    }
  }

  /// Rotating the phone (or opening the keyboard) while the SSH handshake was
  /// still running used to be dropped: onResize was only wired up after the
  /// await, so the shell kept the pre-rotation geometry and wrapped wrongly
  /// for the whole session.
  void _bindResize() {
    _terminal.onResize = (width, height, pixelWidth, pixelHeight) {
      final pty = _pty;
      if (pty != null) {
        try {
          pty.resize(height, width);
        } catch (e) {
          SafeLog.d('local pty resize failed', e);
        }
        return;
      }
      try {
        _session?.resizeTerminal(width, height, pixelWidth, pixelHeight);
      } catch (e) {
        SafeLog.d('resizeTerminal failed', e);
      }
    };
  }

  /// Push the size the terminal has right now at whatever just opened.
  void _pushCurrentSize() {
    final width = _terminal.viewWidth;
    final height = _terminal.viewHeight;
    if (width <= 0 || height <= 0) return;
    final pty = _pty;
    try {
      if (pty != null) {
        pty.resize(height, width);
      } else {
        _session?.resizeTerminal(width, height);
      }
    } catch (e) {
      SafeLog.d('terminal initial resize failed', e);
    }
  }

  Future<void> _connectSsh(Host host) async {
    if (isLocalThisComputerHost(host) && !await isLocalSshPortOpen(host)) {
      final hint = localThisComputerSshHint();
      _terminal.write('\r\n$hint\r\n');
      if (mounted) {
        setState(() {
          _connecting = false;
          _error = hint;
        });
        unawaited(openLocalRemoteLoginSettings());
      }
      return;
    }

    // Wire resize before the awaits below, so a rotation during the handshake
    // is applied to the session the moment it exists.
    _bindResize();

    final ssh = ref.read(sshServiceProvider);
    // Exclusive client so an interactive shell is not fighting ADSM/agent
    // channels on the shared pool connection.
    final client = await ssh.connectExclusive(host).timeout(
      const Duration(seconds: 25),
      onTimeout: () => throw TimeoutException('SSH connect timed out'),
    );
    _client = client;
    final session = await client
        .shell(
          pty: SSHPtyConfig(
            type: 'xterm-256color',
            width: _terminal.viewWidth > 0 ? _terminal.viewWidth : 80,
            height: _terminal.viewHeight > 0 ? _terminal.viewHeight : 24,
          ),
        )
        .timeout(
          const Duration(seconds: 20),
          onTimeout: () => throw TimeoutException('Opening shell timed out'),
        );
    _session = session;
    _pushCurrentSize();

    _terminal.buffer.clear();
    _terminal.buffer.setCursor(0, 0);

    final cwd = widget.initialDirectory?.trim();
    if (cwd != null && cwd.isNotEmpty) {
      final leaf = cwd.split(RegExp(r'[/\\]+')).where((s) => s.isNotEmpty);
      final name = leaf.isEmpty ? cwd : leaf.last;
      _title = '${host.displayLabel} · $name';
      // Interactive login shells start in $HOME — jump to the agent dir.
      session.write(
        Uint8List.fromList(
          utf8.encode('cd ${_shellQuote(cwd)}\n'),
        ),
      );
    }

    _terminal.onTitleChange = (title) {
      if (!mounted) return;
      setState(() => _title = title.isEmpty ? host.displayLabel : title);
    };

    _terminal.onOutput = (data) {
      session.write(Uint8List.fromList(utf8.encode(data)));
    };

    _stdoutSub = session.stdout.listen(
      (data) => _terminal.write(utf8.decode(data, allowMalformed: true)),
      onError: (Object e) => SafeLog.d('terminal stdout error', e),
      onDone: () {
        _terminal.write('\r\n[session closed]\r\n');
      },
    );
    _stderrSub = session.stderr.listen(
      (data) => _terminal.write(utf8.decode(data, allowMalformed: true)),
    );

    if (mounted) {
      setState(() => _connecting = false);
    }
  }

  static String _localShellExecutable() {
    if (Platform.isWindows) {
      return Platform.environment['COMSPEC'] ?? 'powershell.exe';
    }
    final shell = Platform.environment['SHELL']?.trim();
    if (shell != null && shell.isNotEmpty) return shell;
    return '/bin/zsh';
  }

  Future<void> _closeClient() async {
    final client = _client;
    _client = null;
    if (client == null) return;
    try {
      client.close();
    } catch (_) {}
  }

  Future<void> _disconnect() async {
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    await _ptyOutSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
    _ptyOutSub = null;
    try {
      _session?.close();
    } catch (_) {}
    _session = null;
    try {
      _pty?.kill();
    } catch (_) {}
    _pty = null;
    await _closeClient();
    _usingLocalPty = false;
  }

  void _closeScreen() {
    if (context.canPop()) {
      context.pop();
      return;
    }
    // Desktop center-column embed has no navigator stack under this screen.
    context.go('/agents');
  }

  void _sendKey(String seq) {
    final bytes = Uint8List.fromList(utf8.encode(seq));
    final pty = _pty;
    if (pty != null) {
      pty.write(bytes);
      return;
    }
    final session = _session;
    if (session == null) return;
    session.write(bytes);
  }

  static String _shellQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";

  @override
  void dispose() {
    _terminalController.removeListener(_onSelectionChanged);
    // Leaked on every terminal the user opened before this.
    _terminalController.dispose();
    unawaited(_disconnect());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final desktop = useDesktopShell(context);
    final canPop = GoRouter.of(context).canPop();

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        leading: desktop || !canPop
            ? IconButton(
                tooltip: 'Close terminal',
                icon: const Icon(Icons.close),
                onPressed: _closeScreen,
              )
            : null,
        title: Text(_title),
        actions: [
          IconButton(
            tooltip: 'Copy selection',
            onPressed: () => unawaited(_copySelection()),
            icon: Icon(
              Icons.copy,
              color: _hasSelection ? Colors.white : Colors.white54,
            ),
          ),
          IconButton(
            tooltip: 'Paste',
            onPressed: () => unawaited(_pasteClipboard()),
            icon: const Icon(Icons.paste),
          ),
          if (_connecting)
            const Padding(
              padding: EdgeInsets.all(16),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else
            IconButton(
              tooltip: 'Reconnect',
              onPressed: () async {
                await _disconnect();
                await _connect();
              },
              icon: const Icon(Icons.refresh),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_error != null)
            Material(
              color: Theme.of(context).colorScheme.errorContainer,
              child: ListTile(
                dense: true,
                title: Text(
                  _error!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onErrorContainer,
                  ),
                ),
                // Local PTY never needs Remote Login — only SSH paths do.
                trailing: (!_usingLocalPty &&
                        widget.hostId == kLocalThisComputerHostId)
                    ? TextButton(
                        onPressed: () =>
                            unawaited(openLocalRemoteLoginSettings()),
                        child: const Text('Open settings'),
                      )
                    : null,
              ),
            ),
          Expanded(
            child: TerminalView(
              _terminal,
              controller: _terminalController,
              autofocus: true,
              backgroundOpacity: 1,
              theme: TerminalThemes.whiteOnBlack,
              // Soft keyboards often omit hardware delete events.
              deleteDetection: true,
            ),
          ),
          if (!desktop)
            _SpecialKeysBar(
              onSend: _sendKey,
              onCopy: () => unawaited(_copySelection()),
              onPaste: () => unawaited(_pasteClipboard()),
              onClearSelection:
                  _hasSelection ? _terminalController.clearSelection : null,
              hasSelection: _hasSelection,
            ),
        ],
      ),
    );
  }
}

class _SpecialKeysBar extends StatelessWidget {
  const _SpecialKeysBar({
    required this.onSend,
    required this.onCopy,
    required this.onPaste,
    required this.hasSelection,
    this.onClearSelection,
  });

  final void Function(String seq) onSend;
  final VoidCallback onCopy;
  final VoidCallback onPaste;
  final VoidCallback? onClearSelection;
  final bool hasSelection;

  @override
  Widget build(BuildContext context) {
    final keys = <(String, String)>[
      ('Esc', '\x1b'),
      ('Tab', '\t'),
      ('Ctrl-C', '\x03'),
      ('Ctrl-D', '\x04'),
      ('Ctrl-Z', '\x1a'),
      ('Ctrl-L', '\x0c'),
      ('↑', '\x1b[A'),
      ('↓', '\x1b[B'),
      ('←', '\x1b[D'),
      ('→', '\x1b[C'),
    ];

    return Material(
      color: const Color(0xFF1A1A1A),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: FilledButton.tonal(
                  style: FilledButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: hasSelection
                        ? const Color(0xFF3D5AFE)
                        : const Color(0xFF333333),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 36),
                  ),
                  onPressed: onCopy,
                  child: const Text('Copy', style: TextStyle(fontSize: 12)),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 36),
                  ),
                  onPressed: onPaste,
                  child: const Text('Paste', style: TextStyle(fontSize: 12)),
                ),
              ),
              if (hasSelection && onClearSelection != null)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 36),
                    ),
                    onPressed: onClearSelection,
                    child: const Text('Clear', style: TextStyle(fontSize: 12)),
                  ),
                ),
              for (final key in keys)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      minimumSize: const Size(0, 36),
                    ),
                    onPressed: () => onSend(key.$2),
                    child: Text(key.$1, style: const TextStyle(fontSize: 12)),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
