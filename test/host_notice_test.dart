// The host can now write into a chat about the agent — "no activity for
// 15 min, still running" — instead of stopping it. Such a row is stored with
// role `system` like a thought; these pin that it arrives, is marked, and is
// shown as its own notice rather than folded into the agent's thinking.
import 'package:agenthorde/data/models/chat_message.dart';
import 'package:agenthorde/data/models/host_notice_message.dart';
import 'package:agenthorde/data/models/thought_message.dart';
import 'package:agenthorde/features/agents/transcript_blocks.dart';
import 'package:agenthorde/features/agents/transcript_view.dart';
import 'package:agenthorde/services/adsm_client.dart';
import 'package:agenthorde/services/chat_session_runtime.dart';
import 'package:agenthorde/services/cursor_acp_service.dart';
import 'package:flutter_test/flutter_test.dart';

ChatMessage _msg(String id, MessageRole role, String content) => ChatMessage(
  id: id,
  chatId: 'chat',
  role: role,
  content: content,
  createdAt: DateTime.utc(2026, 12, 18, 4, 37),
);

void main() {
  group('notice event', () {
    test('maps to a marked system row', () {
      final m = adsmNoticeMessage({
        'chatId': 'chat',
        'kind': 'notice',
        'messageId': 'n1',
        'text': 'No activity from the agent for 15 min.',
        'createdAt': '2026-12-18T03:37:37+00:00',
      });
      expect(m, isNotNull);
      expect(m!.role, MessageRole.system);
      expect(HostNoticeMessage.isNotice(m.content), isTrue);
      expect(
        HostNoticeMessage.display(m.content),
        'No activity from the agent for 15 min.',
      );
      expect(AcpUpdate.notice(m).kind, AcpUpdateKind.notice);
    });

    test('an empty notice is dropped', () {
      expect(
        adsmNoticeMessage({'chatId': 'chat', 'messageId': 'n1', 'text': ' '}),
        isNull,
      );
    });
  });

  group('rendering', () {
    test('a notice keeps its own row instead of becoming thinking', () {
      final entries = [
        TranscriptEntry.message(_msg('u1', MessageRole.user, 'go')),
        TranscriptEntry.message(
          _msg('n1', MessageRole.system, HostNoticeMessage.encode('idle')),
        ),
        TranscriptEntry.message(
          _msg('t1', MessageRole.system, ThoughtMessage.encode('hmm')),
        ),
        TranscriptEntry.message(_msg('a1', MessageRole.assistant, 'done')),
      ];
      final blocks = buildTranscriptBlocks(entries);
      final ids = blocks.map((b) => b.entry?.messageId).toList();
      expect(ids, contains('n1'), reason: 'notice is a visible block');
      expect(ids, isNot(contains('t1')), reason: 'thought still folds');
    });

    test('the bubble shows the notice text without its marker', () {
      final body = ChatBubble.bodyTextFor(
        MessageRole.system,
        HostNoticeMessage.encode('still running'),
      );
      expect(body, 'still running');
    });

    test('other system rows are untouched', () {
      expect(ChatBubble.bodyTextFor(MessageRole.system, 'plain'), 'plain');
    });
  });
}
