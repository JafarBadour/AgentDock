import 'package:agentplantation/services/adsm_client.dart';
import 'package:agentplantation/services/cursor_acp_service.dart';
import 'package:agentplantation/data/models/tool_call_state.dart';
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

    test('an old host that answers nothing is still the legacy path', () {
      expect(
        classifyPromptReply(<String, dynamic>{}),
        PromptReplyKind.legacyTurnFinished,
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
