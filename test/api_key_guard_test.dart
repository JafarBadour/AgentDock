import 'package:agenthorde/app/providers.dart';
import 'package:agenthorde/data/secure/secure_store.dart';
import 'package:agenthorde/features/settings/api_keys_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// In-memory stand-in: no keychain, no files.
class _MemorySecureStore extends SecureStore {
  String? cursorKey = 'cursor_abcdefghijklmnopqrstuvwxyz0123';
  int saves = 0;

  @override
  Future<bool> hasCursorApiKey() async => cursorKey != null;

  @override
  Future<void> saveCursorApiKey(String? key) async {
    saves++;
    cursorKey = (key == null || key.trim().isEmpty) ? null : key.trim();
  }
}

void main() {
  late _MemorySecureStore store;

  setUp(() => store = _MemorySecureStore());

  Widget app() => ProviderScope(
        overrides: [secureStoreProvider.overrideWithValue(store)],
        child: const MaterialApp(
          home: ApiKeyEditScreen(kind: ApiKeyKind.cursor),
        ),
      );

  testWidgets('Save on an empty field does not delete the stored key', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('Key stored'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Save key'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Paste a key first'), findsOneWidget);
    // The stored key survives, and nothing claimed to have saved it.
    expect(store.cursorKey, isNotNull);
    expect(store.saves, 0);
    expect(find.textContaining('saved.'), findsNothing);
  });

  testWidgets('Remove is still the way to clear a key', (tester) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(OutlinedButton, 'Remove'));
    await tester.pumpAndSettle();

    expect(store.cursorKey, isNull);
    expect(find.textContaining('removed.'), findsOneWidget);
  });

  testWidgets('a pasted key is saved', (tester) async {
    store.cursorKey = null;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '  cursor_newkey_value  ');
    await tester.tap(find.widgetWithText(FilledButton, 'Save key'));
    await tester.pumpAndSettle();

    expect(store.cursorKey, 'cursor_newkey_value');
    expect(find.textContaining('saved.'), findsOneWidget);
  });
}
