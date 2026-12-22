import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import '../../data/models/browser.dart';
import '../../data/models/host.dart';
import '../../data/secure/safe_log.dart';
import '../../services/browser_tunnel_manager.dart';
import 'browser_providers.dart';
import 'browser_url.dart';

/// The Browser tab: every host, and the browsers living on it.
///
/// Grouped like the Agents list because it is the same idea — a host owns
/// its sessions, and you pick one rather than configuring a connection.
class BrowsersScreen extends ConsumerWidget {
  const BrowsersScreen({super.key, this.embedded = false});

  final bool embedded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final groupsAsync = ref.watch(browsersByHostProvider);

    final body = groupsAsync.when(
      data: (groups) {
        if (groups.isEmpty) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Add a host under Hosts first — a browser always belongs to '
                'one, and that is where its pages come from.',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }
        return ListView(
          padding: EdgeInsets.fromLTRB(0, embedded ? 4 : 8, 0, 24),
          children: [
            if (!hostBrowsingSupported)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(
                  'In-app browsing through a host is available on Android. '
                  'Here, pages open in your system browser.',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            for (final group in groups)
              _HostGroup(group: group),
          ],
        );
      },
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, _) => Center(child: Text('Failed to load browsers: $e')),
    );

    if (embedded) return body;
    return Scaffold(
      appBar: AppBar(title: const Text('Browser')),
      body: body,
    );
  }
}

class _HostGroup extends ConsumerWidget {
  const _HostGroup({required this.group});

  final HostBrowsers group;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final manager = ref.watch(browserTunnelManagerProvider);
    final status = manager.statusFor(group.host.id);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  group.host.displayLabel,
                  style: theme.textTheme.titleSmall,
                ),
              ),
              if (status.phase != HostTunnelPhase.idle)
                HostTunnelChip(status: status),
            ],
          ),
        ),
        for (final browser in group.browsers)
          _BrowserRow(browser: browser),
        // Only on desktop: on the phone the history lives where it is used,
        // under the URL bar.
        if (!hostBrowsingSupported) _HostHistory(hostId: group.host.id),
        ListTile(
          dense: true,
          leading: const Icon(Icons.add, size: 20),
          title: const Text('New browser'),
          onTap: () => _newBrowser(context, ref, group.host),
        ),
        const Divider(height: 1),
      ],
    );
  }

  Future<void> _newBrowser(
    BuildContext context,
    WidgetRef ref,
    Host host,
  ) async {
    final db = ref.read(appDatabaseProvider);
    final browser = await db.createBrowser(hostId: host.id);
    ref.read(browsersTickProvider.notifier).state++;
    if (!context.mounted) return;
    if (hostBrowsingSupported) {
      context.push('/browser/${browser.id}');
    }
  }
}

/// The last few pages reached from this host — the desktop panel's stand-in
/// for a URL bar it cannot offer.
class _HostHistory extends ConsumerWidget {
  const _HostHistory({required this.hostId});

  final String hostId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final historyAsync = ref.watch(
      browserHistoryProvider(BrowserHistoryQuery(hostId, '')),
    );
    final visits = historyAsync.value ?? const [];
    if (visits.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            'Recent pages',
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ),
        for (final visit in visits.take(5))
          ListTile(
            dense: true,
            leading: const Icon(Icons.history, size: 18),
            title: Text(
              visit.title.isEmpty ? visit.url : visit.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              visit.url,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: () async {
              try {
                await launchUrl(
                  Uri.parse(visit.url),
                  mode: LaunchMode.externalApplication,
                );
              } catch (e) {
                SafeLog.d('open history entry failed', e);
              }
            },
          ),
      ],
    );
  }
}

class _BrowserRow extends ConsumerWidget {
  const _BrowserRow({required this.browser});

  final Browser browser;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final opened = browser.lastOpenedAt;
    final subtitle = [
      if (browser.url.isNotEmpty) browserUrlLabel(browser.url),
      if (opened != null) 'opened ${_ago(opened)}',
    ].join(' · ');

    return ListTile(
      leading: const Icon(Icons.public, size: 20),
      title: Text(
        browser.title.isEmpty ? 'Untitled' : browser.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: subtitle.isEmpty
          ? const Text('No page yet')
          : Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: () => _open(context, ref),
      trailing: PopupMenuButton<String>(
        itemBuilder: (context) => const [
          PopupMenuItem(value: 'delete', child: Text('Delete')),
        ],
        onSelected: (value) async {
          if (value != 'delete') return;
          await ref.read(appDatabaseProvider).deleteBrowser(browser.id);
          ref.read(browsersTickProvider.notifier).state++;
        },
      ),
    );
  }

  Future<void> _open(BuildContext context, WidgetRef ref) async {
    if (hostBrowsingSupported) {
      context.push('/browser/${browser.id}');
      return;
    }
    // Desktop: there is no proxy override here, so the page cannot be made
    // to leave from the host. Handing it to the system browser at least
    // opens it, and says plainly that it is going out from this machine.
    final url = browser.url;
    if (url.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('This browser has no address yet — open it on your '
              'phone to load a page.'),
        ),
      );
      return;
    }
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (e) {
      SafeLog.d('open in system browser failed', e);
    }
  }

  static String _ago(DateTime at) {
    final delta = DateTime.now().difference(at);
    if (delta.inMinutes < 1) return 'just now';
    if (delta.inHours < 1) return '${delta.inMinutes}m ago';
    if (delta.inDays < 1) return '${delta.inHours}h ago';
    return '${delta.inDays}d ago';
  }
}

/// Which host's tunnel is carrying this page, and whether it is up.
class HostTunnelChip extends StatelessWidget {
  const HostTunnelChip({super.key, required this.status, this.hostLabel});

  final HostTunnelStatus status;
  final String? hostLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, String text, Color color) = switch (status.phase) {
      HostTunnelPhase.up => (
          Icons.lock_outline,
          hostLabel == null ? 'via host' : 'via $hostLabel',
          scheme.primary,
        ),
      HostTunnelPhase.connecting => (
          Icons.sync,
          'connecting…',
          scheme.onSurfaceVariant,
        ),
      HostTunnelPhase.failed => (Icons.error_outline, 'failed', scheme.error),
      HostTunnelPhase.idle => (
          Icons.cloud_off_outlined,
          'off',
          scheme.onSurfaceVariant,
        ),
    };

    final chip = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 4),
        Text(
          text,
          style: TextStyle(fontSize: 11, color: color),
        ),
      ],
    );
    final error = status.error;
    if (error == null) return chip;
    // The reason matters: "failed" alone sends people to Hosts to re-test a
    // connection that is fine.
    return Tooltip(message: error, child: chip);
  }
}
