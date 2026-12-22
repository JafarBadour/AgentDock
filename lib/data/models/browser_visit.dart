import 'iso_time.dart';

/// One committed navigation, remembered per *host* rather than per browser.
///
/// History belongs to the host because that is what the URL bar is really
/// suggesting from: the pages that machine can reach. Two browsers on the
/// same host share one list; two hosts never see each other's.
class BrowserVisit {
  const BrowserVisit({
    this.id,
    required this.hostId,
    required this.url,
    required this.title,
    required this.visitedAt,
  });

  /// Null before the row is written — SQLite assigns it.
  final int? id;
  final String hostId;
  final String url;
  final String title;
  final DateTime visitedAt;

  Map<String, Object?> toMap() => {
        if (id != null) 'id': id,
        'host_id': hostId,
        'url': url,
        'title': title,
        'visited_at': isoUtc(visitedAt),
      };

  factory BrowserVisit.fromMap(Map<String, Object?> map) => BrowserVisit(
        id: map['id'] as int?,
        hostId: map['host_id']! as String,
        url: (map['url'] as String?) ?? '',
        title: (map['title'] as String?) ?? '',
        visitedAt: parseLocal(map['visited_at']! as String),
      );
}
