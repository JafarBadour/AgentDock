/// The vocabulary every agent transport speaks: the decoded update stream, the
/// permission prompt, and what the agent said it can do.
///
/// Lived in `services/cursor_acp_service.dart` until the dead direct ACP
/// transport was deleted; that file now only re-exports this one, so existing
/// imports keep working.
library;

import 'dart:async';

import '../secure/safe_log.dart';
import 'agent_mode.dart';
import 'chat_message.dart';
import 'tool_call_state.dart';

/// Thrown when the agent advertises models but implements neither
/// `session/set_config_option` nor `session/set_model`.
class AcpModelSwitchUnsupported implements Exception {
  AcpModelSwitchUnsupported(this.modelId);

  final String modelId;

  @override
  String toString() =>
      'ACP agent cannot switch model in-session (missing set_config_option '
      'and set_model) for $modelId';
}

/// What the remote agent told us it can do, from the `initialize` response.
class AcpAgentCapabilities {
  const AcpAgentCapabilities({this.loadSession = false});

  /// Whether `session/load` is supported, i.e. whether a previous conversation
  /// can be resumed by id instead of started from scratch.
  final bool loadSession;

  factory AcpAgentCapabilities.fromInitializeResult(
    Map<String, dynamic> result,
  ) {
    final caps = result['agentCapabilities'] ?? result['agent_capabilities'];
    if (caps is Map) {
      final value = caps['loadSession'] ?? caps['load_session'];
      if (value is bool) return AcpAgentCapabilities(loadSession: value);
      if (value != null) {
        return AcpAgentCapabilities(loadSession: value.toString() == 'true');
      }
    }
    return const AcpAgentCapabilities();
  }
}

/// How the agent process is reached.
///
/// Only one way left: the direct `cursor-agent acp` channel (a process that
/// died with the connection) was deleted in 0.7.20 — it had no production
/// callers. The enum stays so [AgentSession] keeps advertising its transport.
enum AcpTransport {
  /// Detached tmux-supervised process with a FIFO stdin and a journal stdout.
  /// Survives SSH drops, and output produced while away is replayed.
  durable,
}

/// Wait for [future], giving up only once [idle] passes with no sign of life.
///
/// A wall-clock timeout is the wrong shape for an agent turn: the agent may
/// stream tool calls and text for many minutes, and cancelling a healthy,
/// actively-working turn is indistinguishable to the user from the agent being
/// stuck. [lastActivity] is re-read on every wakeup, so any output pushes the
/// deadline out.
Future<T> awaitWithIdleTimeout<T>({
  required Future<T> future,
  required Duration idle,
  required DateTime Function() lastActivity,
  required Object Function() onTimeout,
}) async {
  while (true) {
    final remaining = idle - DateTime.now().difference(lastActivity());
    if (remaining <= Duration.zero) throw onTimeout();
    try {
      return await future.timeout(remaining);
    } on TimeoutException {
      // Output may have landed while we waited, moving the deadline; recheck
      // rather than failing a live turn.
      continue;
    }
  }
}

/// One choice on a `session/request_permission` prompt.
class PermissionOption {
  const PermissionOption({
    required this.optionId,
    required this.name,
    required this.kind,
  });

  final String optionId;
  final String name;
  final String kind;

  bool get isAllowAlways {
    final k = kind.toLowerCase();
    final id = optionId.toLowerCase();
    return k.contains('always') ||
        id.contains('allow-always') ||
        id.contains('allow_always') ||
        id.contains('allow-all') ||
        id.contains('allow_all');
  }

  bool get isAllowOnce {
    final k = kind.toLowerCase();
    final id = optionId.toLowerCase();
    if (isAllowAlways) return false;
    return k.contains('allow') ||
        id.contains('allow-once') ||
        id.contains('allow_once') ||
        id == 'allow';
  }

  bool get isReject {
    final k = kind.toLowerCase();
    final id = optionId.toLowerCase();
    return k.contains('reject') || id.contains('reject') || id.contains('deny');
  }
}

/// An Ask-mode permission prompt waiting for the user on this device.
class PendingPermissionRequest {
  const PendingPermissionRequest({
    required this.requestId,
    required this.title,
    this.description,
    required this.options,
  });

  final Object requestId;
  final String title;
  final String? description;
  final List<PermissionOption> options;

  factory PendingPermissionRequest.fromParams(
    Object requestId,
    Map<String, dynamic> params,
  ) {
    final options = <PermissionOption>[];
    final raw = params['options'];
    if (raw is List) {
      for (final o in raw) {
        if (o is! Map) continue;
        final id = (o['optionId'] ?? o['id'])?.toString();
        if (id == null || id.isEmpty) continue;
        final name = (o['name'] ?? o['label'] ?? id).toString();
        final kind = (o['kind'] ?? '').toString();
        options.add(PermissionOption(optionId: id, name: name, kind: kind));
      }
    }

    String? title = params['title']?.toString();
    String? description = params['description']?.toString();

    final toolCall = params['toolCall'] ?? params['tool_call'];
    Map? toolMap = toolCall is Map ? toolCall : null;
    final subject = params['subject'];
    if (toolMap == null && subject is Map) {
      final nested = subject['toolCall'] ?? subject['tool_call'];
      if (nested is Map) toolMap = nested;
    }
    if (toolMap != null) {
      final toolTitle = toolMap['title']?.toString();
      if ((title == null || title.isEmpty) &&
          toolTitle != null &&
          toolTitle.isNotEmpty) {
        title = toolTitle;
      }
      final kind = toolMap['kind']?.toString();
      if ((description == null || description.isEmpty) &&
          kind != null &&
          kind.isNotEmpty) {
        description = 'Tool: $kind';
      }
    }

    title = (title == null || title.isEmpty) ? 'Allow this action?' : title;
    if (description != null && description.isEmpty) description = null;

    return PendingPermissionRequest(
      requestId: requestId,
      title: title,
      description: description,
      options: options,
    );
  }
}

class AcpUpdate {
  const AcpUpdate._(
    this.kind,
    this.text, {
    this.title,
    this.tool,
    this.mode,
    this.permissionRequest,
    this.tokensUsed,
    this.contextSize,
    this.streamId,
    this.message,
    this.hostIdleFor,
  });

  /// [streamId]: host-assigned identity of this chunk (ADSM turn id + event
  /// seq). Every device sees the same value, so a segment that starts with
  /// this chunk gets the same message id everywhere.
  const AcpUpdate.delta(String text, {String? streamId})
    : this._(AcpUpdateKind.delta, text, streamId: streamId);
  const AcpUpdate.thought(String text, {String? streamId})
    : this._(AcpUpdateKind.thought, text, streamId: streamId);

  /// A user message the host accepted — possibly sent from another device.
  const AcpUpdate.userMessage(ChatMessage message)
    : this._(AcpUpdateKind.userMessage, '', message: message);
  const AcpUpdate.notice(ChatMessage message)
    : this._(AcpUpdateKind.notice, '', message: message);
  const AcpUpdate.permission(String text, {PendingPermissionRequest? request})
    : this._(AcpUpdateKind.permission, text, permissionRequest: request);
  const AcpUpdate.error(String text) : this._(AcpUpdateKind.error, text);
  const AcpUpdate.closed() : this._(AcpUpdateKind.closed, '');
  const AcpUpdate.ignored() : this._(AcpUpdateKind.ignored, '');

  /// Agent finished the current turn (idle / stopReason), even if the
  /// `session/prompt` JSON-RPC response has not arrived yet.
  const AcpUpdate.turnComplete([String reason = 'end_turn'])
    : this._(AcpUpdateKind.turnComplete, reason);
  const AcpUpdate.status(String text, {String? title})
    : this._(AcpUpdateKind.status, text, title: title);

  /// Host/daemon activity label for the UI (Thinking, Connecting, tool name…).
  const AcpUpdate.activity(String label)
    : this._(AcpUpdateKind.activity, label);

  /// ADSM accepted the user prompt (message is on the host; turn may still run).
  const AcpUpdate.promptAccepted([String userMessageId = ''])
    : this._(AcpUpdateKind.promptAccepted, userMessageId);

  /// The host had already run this message id and refused to run it twice.
  /// A delivery, not a failure — nothing new is coming for it.
  const AcpUpdate.promptDuplicate([String userMessageId = ''])
    : this._(AcpUpdateKind.promptDuplicate, userMessageId);

  /// Host agent lifecycle (`idle` / `running` / …) from ADSM status events.
  /// [idleFor]: how long the host says the agent has produced nothing, when
  /// it knows. A `running` older than the runtime's patience is shown idle.
  const AcpUpdate.daemonStatus(String status, {Duration? idleFor})
    : this._(AcpUpdateKind.daemonStatus, status, hostIdleFor: idleFor);

  /// Context-window usage from ACP `usage_update`.
  const AcpUpdate.usage({required int used, required int size})
    : this._(AcpUpdateKind.usage, '', tokensUsed: used, contextSize: size);

  AcpUpdate.toolCall(ToolCallState tool)
    : this._(AcpUpdateKind.tool, tool.title, tool: tool);
  AcpUpdate.mode(AgentSessionMode mode)
    : this._(AcpUpdateKind.mode, mode.label, mode: mode);

  factory AcpUpdate.fromParams(Map<String, dynamic> params) {
    final update = params['update'] as Map<String, dynamic>? ?? params;
    final type = (update['sessionUpdate'] ?? update['type'] ?? '').toString();

    const ignoreTypes = {
      'available_commands_update',
      'availableCommandsUpdate',
      'config_option_update',
      'configOptionUpdate',
    };
    if (ignoreTypes.contains(type)) {
      return const AcpUpdate.ignored();
    }

    if (type == 'current_mode_update' || type == 'currentModeUpdate') {
      final id = (update['modeId'] ?? update['currentModeId'] ?? '').toString();
      if (id.isEmpty) return const AcpUpdate.ignored();
      return AcpUpdate.mode(AgentSessionMode.fromId(id));
    }

    // ACP v2 ends a turn with state_update{state:idle, stopReason}. Some
    // agents also emit a bare stopReason on other update shapes. Without this
    // the client keeps "running" until the prompt RPC times out — which, when
    // the result never arrives, is minutes of a stuck spinner on a finished
    // answer.
    if (type == 'state_update' || type == 'stateUpdate') {
      final state = (update['state'] ?? '').toString().toLowerCase();
      final stop = (update['stopReason'] ?? update['stop_reason'] ?? '')
          .toString();
      if (state == 'idle' || stop.isNotEmpty) {
        return AcpUpdate.turnComplete(stop.isEmpty ? 'end_turn' : stop);
      }
      return const AcpUpdate.ignored();
    }
    final bareStop = update['stopReason'] ?? update['stop_reason'];
    if (bareStop != null && bareStop.toString().isNotEmpty) {
      return AcpUpdate.turnComplete(bareStop.toString());
    }

    if (type == 'plan' || type == 'plan_update' || type == 'planUpdate') {
      final formatted = _formatPlanUpdate(update);
      if (formatted == null || formatted.isEmpty) {
        return const AcpUpdate.ignored();
      }
      return AcpUpdate.delta(formatted);
    }

    if (type == 'session_info_update' || type == 'sessionInfoUpdate') {
      final title = update['title']?.toString();
      if (title != null && title.isNotEmpty) {
        return AcpUpdate.status('Session', title: title);
      }
      return const AcpUpdate.ignored();
    }

    if (type == 'usage_update' || type == 'usageUpdate') {
      final used = _asInt(update['used']);
      final size = _asInt(update['size']);
      if (used == null || size == null) return const AcpUpdate.ignored();
      return AcpUpdate.usage(used: used, size: size);
    }

    if (type == 'agent_message_chunk' ||
        type == 'agentMessageChunk' ||
        type == 'agent_message' ||
        type == 'agentMessage' ||
        type == 'message') {
      final text = _extractText(update);
      if (text == null || text.isEmpty) return const AcpUpdate.ignored();
      return AcpUpdate.delta(text);
    }

    if (type.contains('thought') ||
        type.contains('Thought') ||
        type.contains('reasoning') ||
        type.contains('Reasoning')) {
      final text = _extractText(update);
      if (text == null || text.isEmpty) return const AcpUpdate.ignored();
      return AcpUpdate.thought(text);
    }

    if (type == 'tool_call' ||
        type == 'toolCall' ||
        type == 'tool_call_update' ||
        type == 'toolCallUpdate' ||
        type.contains('tool') ||
        type.contains('Tool')) {
      final tool = _parseTool(update);
      if (tool == null) return const AcpUpdate.ignored();
      return AcpUpdate.toolCall(tool);
    }

    final text = _extractText(update);
    if (text != null && text.isNotEmpty) {
      return AcpUpdate.delta(text);
    }

    SafeLog.d('ACP ignored update type=$type');
    return const AcpUpdate.ignored();
  }

  static String? _formatPlanUpdate(Map<String, dynamic> update) {
    Object? entries = update['entries'];
    final plan = update['plan'];
    if (plan is Map) {
      entries ??= plan['entries'];
    }
    if (entries is! List || entries.isEmpty) return null;

    final lines = <String>['### Plan'];
    for (final entry in entries) {
      if (entry is! Map) {
        lines.add('- $entry');
        continue;
      }
      final content = (entry['content'] ?? entry['text'] ?? '').toString();
      if (content.isEmpty) continue;
      final status = (entry['status'] ?? '').toString();
      final mark = switch (status) {
        'completed' => '[x]',
        'in_progress' => '[~]',
        'cancelled' => '[-]',
        'pending' => '[ ]',
        _ => status.isEmpty ? '•' : '[$status]',
      };
      lines.add('$mark $content');
    }
    return lines.length <= 1 ? null : lines.join('\n');
  }

  static ToolCallState? _parseTool(Map<String, dynamic> update) {
    final nested = update['toolCall'] is Map
        ? Map<String, dynamic>.from(update['toolCall'] as Map)
        : update;
    final id =
        (nested['toolCallId'] ??
                nested['tool_call_id'] ??
                nested['id'] ??
                update['toolCallId'] ??
                '')
            .toString();
    final title =
        (nested['title'] ??
                nested['name'] ??
                nested['toolName'] ??
                update['title'] ??
                'Tool')
            .toString();
    if (id.isEmpty && title == 'Tool') return null;

    final locations = <String>[];
    final rawLocs = nested['locations'] ?? update['locations'];
    if (rawLocs is List) {
      for (final loc in rawLocs) {
        if (loc is Map) {
          final path = loc['path']?.toString();
          if (path != null && path.isNotEmpty) {
            final line = loc['line'];
            locations.add(line != null ? '$path:$line' : path);
          }
        }
      }
    }

    return ToolCallState(
      toolCallId: id.isEmpty ? title : id,
      title: title,
      kind: (nested['kind'] ?? update['kind'])?.toString(),
      status: (nested['status'] ?? update['status'] ?? 'pending').toString(),
      locations: locations,
      rawInput: ToolCallState.formatOpaque(
        nested['rawInput'] ?? update['rawInput'],
      ),
      rawOutput: ToolCallState.formatOpaque(
        nested['rawOutput'] ?? update['rawOutput'],
      ),
      content: ToolCallState.formatOpaque(
        nested['content'] ?? update['content'],
      ),
    );
  }

  static String? _extractText(Map<String, dynamic> update) {
    final content = update['content'];
    if (content is Map && content['text'] != null) {
      return content['text'].toString();
    }
    if (content is String && content.isNotEmpty) return content;
    if (update['text'] != null) return update['text'].toString();

    final message = update['message'] ?? update['agentMessageChunk'];
    if (message is Map) {
      if (message['text'] != null) return message['text'].toString();
      final inner = message['content'];
      if (inner is Map && inner['text'] != null)
        return inner['text'].toString();
      if (inner is String) return inner;
    }
    if (message is String) return message;

    final delta = update['delta'] ?? update['chunk'];
    if (delta is Map && delta['text'] != null) return delta['text'].toString();
    if (delta is String) return delta;

    return null;
  }

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v == null) return null;
    return int.tryParse(v.toString());
  }

  final AcpUpdateKind kind;
  final String text;
  final String? title;
  final ToolCallState? tool;
  final AgentSessionMode? mode;
  final PendingPermissionRequest? permissionRequest;
  final int? tokensUsed;
  final int? contextSize;
  final String? streamId;
  final ChatMessage? message;
  final Duration? hostIdleFor;
}

enum AcpUpdateKind {
  userMessage,

  /// A system row the host wrote about the agent (see HostNoticeMessage).
  notice,
  delta,
  tool,
  thought,
  permission,
  error,
  closed,
  ignored,
  status,
  mode,
  turnComplete,
  activity,
  promptAccepted,
  promptDuplicate,
  daemonStatus,
  usage,
}