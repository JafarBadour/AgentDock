import 'package:agentplantation/features/settings/licenses_tile.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the licenses entry opens the notices page', (tester) async {
    // A test build carries no package notices; give the page one to list.
    LicenseRegistry.addLicense(
      () => Stream.value(
        const LicenseEntryWithLineBreaks(['some_package'], 'MIT notice text'),
      ),
    );
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: OpenSourceLicensesTile())),
    );

    await tester.tap(find.text('Open-source licenses'));
    await tester.pumpAndSettle();

    expect(find.byType(LicensePage), findsOneWidget);
    expect(find.text(kAppLegalese), findsOneWidget);
    expect(find.text('some_package'), findsOneWidget);
  });
}
