import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:agenthorde/data/models/tool_call_state.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AdsmSession event mapping', () {
    test('tool map parses into ToolCallState', () {
      final tool = AdsmSession_testHook.toolFrom({
        'toolCallId': 't1',
        'title': 'Read file',
        'kind': 'read',
        'status': 'completed',
        'locations': ['/tmp/a.dart'],
      });
      expect(tool, isNotNull);
      expect(tool!.toolCallId, 't1');
      expect(tool.title, 'Read file');
      expect(tool.status, 'completed');
      expect(tool.locations, ['/tmp/a.dart']);
    });

    test('AcpUpdate kinds cover ADSM event set', () {
      expect(AcpUpdate.delta('x').kind, AcpUpdateKind.delta);
      expect(AcpUpdate.thought('t').kind, AcpUpdateKind.thought);
      expect(AcpUpdate.turnComplete().kind, AcpUpdateKind.turnComplete);
      expect(AcpUpdate.activity('Thinking').kind, AcpUpdateKind.activity);
      expect(
        AcpUpdate.promptAccepted('m1').kind,
        AcpUpdateKind.promptAccepted,
      );
      expect(
        AcpUpdate.promptDuplicate('m1').kind,
        AcpUpdateKind.promptDuplicate,
      );
      expect(
        AcpUpdate.daemonStatus('idle').kind,
        AcpUpdateKind.daemonStatus,
      );
      expect(
        AcpUpdate.toolCall(
          const ToolCallState(toolCallId: '1', title: 'T'),
        ).kind,
        AcpUpdateKind.tool,
      );
    });
  });

  group('what a session.prompt reply means', () {
    test('accepted starts a turn', () {
      expect(
        classifyPromptReply({'accepted': true, 'userMessageId': 'm1'}),
        PromptReplyKind.accepted,
      );
    });

    test('a refused repeat is a delivery, not a legacy turn', () {
      // The app reads anything that is not `accepted` as a pre-0.4.3 host
      // finishing the turn inline. Mistaking the repeat refusal for that
      // would have it flush buffers for a turn that never ran.
      final reply = {
        'accepted': false,
        'duplicate': true,
        'userMessageId': 'm1',
        'status': 'idle',
      };
      expect(classifyPromptReply(reply), PromptReplyKind.alreadyRun);
      expect(promptReplySaysHostRunning(reply), isFalse);
    });

    test('a repeat refused mid-turn keeps the chat working', () {
      expect(
        promptReplySaysHostRunning({
          'duplicate': true,
          'status': 'running',
        }),
        isTrue,
      );
    });

    test('an old host that hands back the turn result is the legacy path', () {
      expect(
        classifyPromptReply(<String, dynamic>{'stopReason': 'end_turn'}),
        PromptReplyKind.legacyTurnFinished,
      );
    });

    // "Turn already finished" was the default, so every unknown reply shape
    // read as a completed turn and the user's message was marked delivered
    // without ever being sent. Failing the delivery keeps it in the queue.
    test('a reply shape we do not understand is not a delivery', () {
      expect(
        classifyPromptReply(<String, dynamic>{}),
        PromptReplyKind.unrecognised,
      );
      expect(
        classifyPromptReply(<String, dynamic>{'queued': true}),
        PromptReplyKind.unrecognised,
      );
    });
  });

  group('classifying a delivery failure', () {
    test('a structured code outranks the wording', () {
      // The host does not send these yet; the client has to be ready for the
      // day it does, so control flow stops depending on English prose.
      expect(
        classifyPromptFailure(
          AdsmRpcError({'code': -32603, 'message': 'der Agent arbeitet noch'}),
        ),
        PromptFailure.fatal,
        reason: 'no symbolic code and no known wording',
      );
      expect(
        classifyPromptFailure(
          AdsmRpcError({
            'code': -32603,
            'message': 'der Agent arbeitet noch',
            'data': {'code': 'agent_busy'},
          }),
        ),
        PromptFailure.hostBusy,
      );
    });

    test('the wording is still read when there is no code', () {
      expect(
        classifyPromptFailure(
          AdsmRpcError({
            'code': -32603,
            'message': 'agent is already running a turn — wait for it',
          }),
        ),
        PromptFailure.hostBusy,
      );
      expect(
        classifyPromptFailure(StateError('ADSM channel closed')),
        PromptFailure.retryable,
      );
    });

    test('the numeric JSON-RPC code is not mistaken for a symbolic one', () {
      expect(adsmErrorCode(AdsmRpcError({'code': -32603})), isNull);
      expect(adsmErrorCode(AdsmRpcError({'code': 'agent_busy'})), 'agent_busy');
      expect(adsmErrorCode(StateError('boom')), isNull);
    });

    test('the error text is unchanged, so the old guards still match', () {
      // `agentNeedsReensure`, `isTransientBridgeError` and friends all match
      // on the message text of whatever the request threw.
      expect(
        AdsmRpcError({'code': -32603, 'message': 'x'}).toString(),
        Exception({'code': -32603, 'message': 'x'}.toString()).toString(),
      );
    });
  });

  group('prioritising RPC replies over notifications', () {
    test('a reply frame is recognised', () {
      expect(
        AdsmClient.looksLikeRpcResponse('{"id": 7, "result": {"agents": []}}'),
        isTrue,
      );
      expect(
        AdsmClient.looksLikeRpcResponse(
          '{"id": 7, "error": {"code": -32603, "message": "no"}}',
        ),
        isTrue,
      );
    });

    test('a notification is not, even when it carries an id', () {
      expect(
        AdsmClient.looksLikeRpcResponse(
          '{"method": "event", "params": {"chatId": "c", "id": "m1"}}',
        ),
        isFalse,
      );
      expect(
        AdsmClient.looksLikeRpcResponse(
          '{"id": "m1", "method": "event", "params": {}}',
        ),
        isFalse,
      );
    });
  });
}

/// Expose private mapper for tests without making it public API.
class AdsmSession_testHook {
  static ToolCallState? toolFrom(Object? raw) {
    // Mirror of AdsmSession._toolFrom
    if (raw is! Map) return null;
    final m = Map<String, dynamic>.from(raw);
    final id = (m['toolCallId'] ?? m['id'] ?? '').toString();
    final title = (m['title'] ?? 'Tool').toString();
    if (id.isEmpty && title == 'Tool') return null;
    final locations = <String>[];
    final locs = m['locations'];
    if (locs is List) {
      for (final loc in locs) {
        locations.add(loc.toString());
      }
    }
    return ToolCallState(
      toolCallId: id.isEmpty ? title : id,
      title: title,
      kind: m['kind']?.toString(),
      status: (m['status'] ?? 'pending').toString(),
      locations: locations,
    );
  }
}
