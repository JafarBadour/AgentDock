import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;

import 'ssh_service.dart' show SshService;

/// Loads the shell scripts AgentHorde runs on a host, and fills in the few
/// values the app injects.
///
/// These used to be ~600 lines of `r'''…'''` inside `SshService`, between the
/// pool, the channel gate and SFTP. A shell script in a Dart string literal is
/// the worst of both: no editor knows it is shell, every review of a one-line
/// install fix scrolled past a connection pool, and the incident comments that
/// explain each line ("`[Pp]ython` so a host whose interpreter is `Python3` is
/// matched too") sat in a file about sockets.
///
/// The scripts are plain files under `assets/host_scripts/` now. They are
/// *not* part of the ADSM payload digest — that covers `host/`, the package
/// uploaded to the host. These run on the host; they are never installed
/// there.
class RemoteToolInstaller {
  RemoteToolInstaller({Future<String> Function(String key)? loadAsset})
    : _load = loadAsset ?? rootBundle.loadString;

  /// Reads the same files off disk instead of the asset bundle: `rootBundle`
  /// needs a binding a plain unit test does not have.
  @visibleForTesting
  factory RemoteToolInstaller.fromDisk([String root = '.']) =>
      RemoteToolInstaller(
        loadAsset: (key) => File('$root/$key').readAsString(),
      );

  static const assetDir = 'assets/host_scripts';

  final Future<String> Function(String key) _load;
  final Map<String, String> _cache = {};

  /// The script named [name], with every `{{placeholder}}` substituted.
  ///
  /// A plain `String` value is shell-quoted ([SshService.shellQuote]) before
  /// it is pasted in — the scripts these replaced quoted every injected value
  /// by hand and none of them may stop. Pass [ShellRaw] to opt out, which is
  /// only right for something that is already a shell word (a pre-quoted list)
  /// or cannot be one (a bare integer inside a Python expression).
  Future<String> script(
    String name, {
    Map<String, Object> params = const {},
  }) async {
    final template = _cache[name] ?? await _load('$assetDir/$name');
    _cache[name] = template;
    return render(template, params, name: name);
  }

  /// [script] without the load, so the substitution can be tested on its own.
  @visibleForTesting
  static String render(
    String template,
    Map<String, Object> params, {
    String name = 'script',
  }) {
    var out = template;
    for (final entry in params.entries) {
      final value = entry.value;
      final text = value is ShellRaw
          ? value.text
          : SshService.shellQuote(value as String);
      out = out.replaceAll('{{${entry.key}}}', text);
    }
    // A renamed placeholder would otherwise reach the host as literal
    // `{{name}}` and fail there, where nobody can see it.
    final leftover = RegExp(r'\{\{(\w+)\}\}').firstMatch(out);
    if (leftover != null) {
      throw StateError(
        '$name still has an unfilled placeholder {{${leftover.group(1)}}}',
      );
    }
    return out;
  }
}

/// A value pasted into a script verbatim, with no quoting.
///
/// Named so the opt-out has to be written out at the call site: everything
/// else goes through `shellQuote`.
class ShellRaw {
  const ShellRaw(this.text);

  /// Already a shell word (or a bare number); never user input.
  final String text;
}
