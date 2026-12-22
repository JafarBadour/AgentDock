import 'iso_time.dart';

/// A named browsing session that belongs to one host.
///
/// Shaped like a chat on purpose: the user thinks of a browser the way they
/// think of an agent — one per host, kept around, reopened where it was left.
/// Everything it loads leaves the network from [hostId], not from the phone.
class Browser {
  const Browser({
    required this.id,
    required this.hostId,
    required this.title,
    required this.url,
    required this.createdAt,
    required this.updatedAt,
    this.lastOpenedAt,
  });

  final String id;
  final String hostId;

  /// Page title, or the name the user gave the session before it ever loaded.
  final String title;

  /// Where it was last pointed. Empty until the first navigation.
  final String url;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? lastOpenedAt;

  /// `news.ycombinator.com` — what the list row shows under the title.
  String get urlLabel {
    final parsed = Uri.tryParse(url);
    final host = parsed?.host ?? '';
    return host.isEmpty ? url : host;
  }

  Map<String, Object?> toMap() => {
        'id': id,
        'host_id': hostId,
        'title': title,
        'url': url,
        'created_at': isoUtc(createdAt),
        'updated_at': isoUtc(updatedAt),
        'last_opened_at': isoUtcOrNull(lastOpenedAt),
      };

  factory Browser.fromMap(Map<String, Object?> map) => Browser(
        id: map['id']! as String,
        hostId: map['host_id']! as String,
        title: (map['title'] as String?) ?? '',
        url: (map['url'] as String?) ?? '',
        createdAt: parseLocal(map['created_at']! as String),
        updatedAt: parseLocal(map['updated_at']! as String),
        lastOpenedAt: tryParseLocal(map['last_opened_at']),
      );

  Browser copyWith({
    String? title,
    String? url,
    DateTime? updatedAt,
    DateTime? lastOpenedAt,
  }) =>
      Browser(
        id: id,
        hostId: hostId,
        title: title ?? this.title,
        url: url ?? this.url,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
        lastOpenedAt: lastOpenedAt ?? this.lastOpenedAt,
      );
}
