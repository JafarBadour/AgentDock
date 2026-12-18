import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'image_fit.dart';

/// Base64 image payload for ACP `session/prompt` content blocks.
class PromptImage {
  const PromptImage({required this.mimeType, required this.data});

  final String mimeType;

  /// Raw base64 (no data-URI prefix).
  final String data;

  Map<String, dynamic> toAcpBlock() => {
    'type': 'image',
    'mimeType': mimeType,
    'data': data,
  };

  Map<String, dynamic> toWire() => {'mimeType': mimeType, 'data': data};
}

/// A chat-local image file referenced from a persisted user message.
class ChatImageRef {
  const ChatImageRef({
    required this.relativePath,
    required this.mimeType,
    this.absolutePath,
  });

  /// Path under the app documents directory.
  final String relativePath;
  final String mimeType;
  final String? absolutePath;

  static String mimeForName(String name) {
    final ext = p.extension(name).toLowerCase();
    return switch (ext) {
      '.png' => 'image/png',
      '.gif' => 'image/gif',
      '.webp' => 'image/webp',
      '.heic' => 'image/heic',
      '.heif' => 'image/heif',
      '.tif' || '.tiff' => 'image/tiff',
      '.jpg' || '.jpeg' => 'image/jpeg',
      _ => 'image/jpeg',
    };
  }
}

/// Encode/decode image markers in [ChatMessage.content] and build ACP blocks.
abstract final class ChatImageCodec {
  static final RegExp markerRe = RegExp(
    r'<!--agentdock-img:([^|>]+)\|([^>]+)-->\s*',
  );

  static const maxImagesPerPrompt = 5;

  /// The only directory under app documents an image marker may name.
  static const imageRoot = 'chat_images';

  /// True when [relativePath] stays inside `<documents>/chat_images/`.
  ///
  /// Markers arrive from the host (an imported outbound queue entry, a pulled
  /// transcript), so the path in one is attacker-controlled. Joined blind,
  /// `../../../Library/.../secrets/ssh_private_key` would have been read off
  /// disk and base64'd straight into the next `session/prompt`.
  static bool isSafeRelativePath(String relativePath) {
    final raw = relativePath.trim().replaceAll('\\', '/');
    if (raw.isEmpty) return false;
    // Absolute, and Windows drive / UNC forms p.posix does not call absolute.
    if (raw.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(raw)) return false;
    final normalized = p.posix.normalize(raw);
    if (normalized.startsWith('..')) return false;
    final parts = p.posix.split(normalized);
    return parts.length >= 2 && parts.first == imageRoot;
  }

  /// Absolute path for a marker, or null when it escapes [imageRoot].
  static String? resolveSafe(String docsPath, String relativePath) {
    if (!isSafeRelativePath(relativePath)) return null;
    final normalized = p.posix.normalize(
      relativePath.trim().replaceAll('\\', '/'),
    );
    return p.join(docsPath, p.joinAll(p.posix.split(normalized)));
  }

  /// Remove a chat's stored images; called when its row goes away.
  static Future<void> deleteChatImages(String chatId) async {
    if (chatId.isEmpty || chatId.contains('/') || chatId.contains('\\')) return;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final dir = Directory(p.join(docs.path, imageRoot, chatId));
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {
      // A locked/missing directory must never block deleting the chat itself.
    }
  }

  /// Drop `chat_images/<id>/` directories with no chat row left.
  ///
  /// Deletes before this shipped left the files behind forever; on a phone
  /// that is the one directory in the app that only ever grows.
  static Future<int> sweepOrphanImageDirs(Set<String> liveChatIds) async {
    var removed = 0;
    try {
      final docs = await getApplicationDocumentsDirectory();
      final root = Directory(p.join(docs.path, imageRoot));
      if (!await root.exists()) return 0;
      await for (final entity in root.list()) {
        if (entity is! Directory) continue;
        if (liveChatIds.contains(p.basename(entity.path))) continue;
        await entity.delete(recursive: true);
        removed++;
      }
    } catch (_) {}
    return removed;
  }

  /// Transfer cap for an image the device could not decode (HEIC on some
  /// platforms, TIFF, …). Those go as-is and ADSM `images.py` converts them;
  /// everything decodable is shrunk on the device first ([ImageFit]).
  static const maxBytesPerImage = 15 * 1024 * 1024;

  /// Build ACP `prompt` content blocks (images first, then text).
  static List<Map<String, dynamic>> buildAcpBlocks({
    required String text,
    List<PromptImage> images = const [],
  }) {
    final blocks = <Map<String, dynamic>>[
      for (final img in images) img.toAcpBlock(),
    ];
    if (text.isNotEmpty) {
      blocks.add({'type': 'text', 'text': text});
    }
    return blocks;
  }

  /// Persist a picked / dropped image file under `chat_images/<chatId>/`.
  static Future<ChatImageRef> storePickedFile({
    required String chatId,
    required String sourcePath,
    required String fileName,
  }) async {
    final bytes = await File(sourcePath).readAsBytes();
    return storeBytes(chatId: chatId, bytes: bytes, fileName: fileName);
  }

  /// Persist pasted / dropped / keyboard-inserted image bytes, shrunk to
  /// what the agent accepts whatever their original size.
  static Future<ChatImageRef> storeBytes({
    required String chatId,
    required List<int> bytes,
    required String fileName,
  }) async {
    final raw = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final fitted = await ImageFit.fit(raw);
    var out = raw;
    var name = fileName;
    if (fitted != null) {
      out = fitted.bytes;
      name = '${p.basenameWithoutExtension(fileName)}.${fitted.ext}';
    } else if (raw.length > maxBytesPerImage) {
      throw StateError(
        'Could not read this image to shrink it '
        '(${(raw.length / (1024 * 1024)).toStringAsFixed(1)} MB). '
        'Try PNG or JPEG.',
      );
    }
    final (ref, dest) = await _newRef(chatId, name);
    await dest.writeAsBytes(out, flush: true);
    return ref;
  }

  static Future<(ChatImageRef, File)> _newRef(
    String chatId,
    String fileName,
  ) async {
    final docs = await getApplicationDocumentsDirectory();
    final mime = ChatImageRef.mimeForName(fileName);
    final ext = p.extension(fileName).isEmpty
        ? _extForMime(mime)
        : p.extension(fileName).toLowerCase();
    final relative = p.join('chat_images', chatId, '${const Uuid().v4()}$ext');
    final dest = File(p.join(docs.path, relative));
    await dest.parent.create(recursive: true);
    final ref = ChatImageRef(
      relativePath: relative.replaceAll('\\', '/'),
      mimeType: mime,
      absolutePath: dest.path,
    );
    return (ref, dest);
  }

  static String _extForMime(String mime) => switch (mime) {
    'image/png' => '.png',
    'image/gif' => '.gif',
    'image/webp' => '.webp',
    'image/heic' => '.heic',
    'image/heif' => '.heif',
    _ => '.jpg',
  };

  /// Prefix content with markers so images survive SQLite + the outbound queue.
  static String encodeMessage({
    required String text,
    required List<ChatImageRef> images,
  }) {
    if (images.isEmpty) return text;
    final buf = StringBuffer();
    for (final img in images) {
      buf.writeln('<!--agentdock-img:${img.relativePath}|${img.mimeType}-->');
    }
    if (text.isNotEmpty) buf.write(text);
    return buf.toString();
  }

  /// Strip image markers; return plain text + refs (absolute paths filled when possible).
  static Future<({String text, List<ChatImageRef> images})> parse(
    String content,
  ) async {
    final images = <ChatImageRef>[];
    final text = content.replaceAllMapped(markerRe, (m) {
      final relative = m.group(1)!.trim();
      // Drop the marker from the text either way; an escaping path just does
      // not become a readable image. See [isSafeRelativePath].
      if (isSafeRelativePath(relative)) {
        images.add(
          ChatImageRef(relativePath: relative, mimeType: m.group(2)!.trim()),
        );
      }
      return '';
    }).trim();

    if (images.isEmpty) {
      return (text: content, images: const <ChatImageRef>[]);
    }

    final docs = await getApplicationDocumentsDirectory();
    final resolved = [
      for (final img in images)
        ChatImageRef(
          relativePath: img.relativePath,
          mimeType: img.mimeType,
          absolutePath: resolveSafe(docs.path, img.relativePath),
        ),
    ];
    return (text: text, images: resolved);
  }

  /// Text-only view for bubbles (markers removed). Sync — no path resolve.
  static String displayText(String content) {
    return content.replaceAll(markerRe, '').trim();
  }

  /// Relative paths embedded in [content] (for thumbnails without async).
  static List<ChatImageRef> listRefs(String content) {
    return [
      for (final m in markerRe.allMatches(content))
        if (isSafeRelativePath(m.group(1)!.trim()))
          ChatImageRef(
            relativePath: m.group(1)!.trim(),
            mimeType: m.group(2)!.trim(),
          ),
    ];
  }

  static Future<List<PromptImage>> loadPromptImages(
    List<ChatImageRef> refs,
  ) async {
    final docs = await getApplicationDocumentsDirectory();
    final out = <PromptImage>[];
    for (final ref in refs) {
      // Always re-derive from the relative path: a caller may be passing a
      // ref whose absolutePath came straight off a host-supplied marker.
      final path = resolveSafe(docs.path, ref.relativePath);
      if (path == null) continue;
      final file = File(path);
      if (!await file.exists()) continue;
      final bytes = await file.readAsBytes();
      if (bytes.length > maxBytesPerImage) {
        throw StateError(
          'Stored image exceeds size limit: ${ref.relativePath}',
        );
      }
      out.add(PromptImage(mimeType: ref.mimeType, data: base64Encode(bytes)));
    }
    return out;
  }

  static Future<({String text, List<PromptImage> images})> toPromptPayload(
    String content,
  ) async {
    final parsed = await parse(content);
    final images = await loadPromptImages(parsed.images);
    return (text: parsed.text, images: images);
  }
}
