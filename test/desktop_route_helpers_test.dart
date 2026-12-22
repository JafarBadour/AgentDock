import 'package:agenthorde/app/platform_layout.dart';
import 'package:agenthorde/app/providers.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('desktop route helpers', () {
    test('panel roots open the right rail panel only', () {
      expect(isDesktopPanelRoot('/hosts'), isTrue);
      expect(isDesktopPanelRoot('/browser'), isTrue);
      expect(isDesktopPanelRoot('/archon'), isTrue);
      expect(isDesktopPanelRoot('/connect'), isFalse);
      expect(isDesktopPanelRoot('/settings'), isTrue);
      expect(isDesktopPanelRoot('/hosts/new'), isFalse);
      expect(isDesktopDetailRoute('/hosts'), isFalse);
    });

    test('nested host/schedule routes are desktop details; settings stay in panel',
        () {
      expect(isDesktopDetailRoute('/hosts/new'), isTrue);
      expect(isDesktopDetailRoute('/hosts/edit/abc'), isTrue);
      expect(isDesktopDetailRoute('/hosts/terminal/abc'), isTrue);
      expect(isDesktopDetailRoute('/archon/schedule/new'), isTrue);
      expect(isDesktopDetailRoute('/archon/schedule/edit/1'), isTrue);
      expect(isDesktopDetailRoute('/settings/mcp/new'), isFalse);
      expect(isDesktopDetailRoute('/settings/mcp/x'), isFalse);
      expect(isDesktopDetailRoute('/settings/keys'), isFalse);
      expect(isDesktopDetailRoute('/settings/keys/cursor'), isFalse);
      expect(isDesktopSettingsSubroute('/settings/mcp/x'), isTrue);
      expect(isDesktopSettingsSubroute('/settings/keys'), isTrue);
      // Desktop has no in-app web view, so a browser id never takes over
      // the centre column.
      expect(isDesktopDetailRoute('/browser'), isFalse);
      expect(isDesktopDetailRoute('/agents'), isFalse);
      expect(isDesktopDetailRoute('/agents/chat/1'), isFalse);
    });

    test('terminal host id is parsed from the session path', () {
      expect(terminalHostIdFromPath('/hosts/terminal/abc'), 'abc');
      expect(terminalHostIdFromPath('/hosts/terminal/abc/extra'), 'abc');
      expect(terminalHostIdFromPath('/hosts/edit/abc'), isNull);
      expect(terminalHostIdFromPath('/agents'), isNull);
    });

    test('panel-for-path still maps sections', () {
      expect(desktopPanelForPath('/hosts/new'), DesktopRightPanel.hosts);
      expect(desktopPanelForPath('/browser'), DesktopRightPanel.browser);
      expect(
        desktopPanelForPath('/browser/abc'),
        DesktopRightPanel.browser,
        reason: 'a browser opened by id still belongs to the Browser panel',
      );
      expect(desktopPanelForPath('/archon'), DesktopRightPanel.archon);
      expect(desktopPanelForPath('/connect'), DesktopRightPanel.settings);
      expect(desktopPanelForPath('/agents/chat/1'), isNull);
    });
  });
}
