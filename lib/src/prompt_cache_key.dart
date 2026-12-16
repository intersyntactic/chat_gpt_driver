import 'dart:convert';

import 'package:checked_json/checked_json.dart';
import 'package:crypto/crypto.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart';

/// The key that sends every call of one conversation to the server holding
/// that conversation's prompt cache. ChatGPT routes a call by its
/// `session-id` header, so without one each call lands somewhere cold.
///
/// A call names no conversation, so the key is drawn from what every call
/// of one conversation shares: the model, the instructions and the input
/// up to and including its first user message. The items before that are
/// tools and notes that many conversations share, so the user message is
/// what tells them apart. Two conversations that still match share a key,
/// which costs nothing: their prefixes match, so their cache does too.
final class PromptCacheKey {
  const PromptCacheKey._(this.value);

  /// A UUID in form (version 8, its bits taken from a SHA-256), since
  /// ChatGPT's own client sends a UUID here.
  final String value;

  /// The key for a conversation asked of [model] under [instructions] whose
  /// input, so far, is [input]. Only its opening counts, so the key stays
  /// the same as the conversation grows.
  factory PromptCacheKey.ofConversation(
    ModelName model,
    String instructions,
    List<JsonObject> input,
  ) {
    final firstUser = input.indexWhere(
      (item) => item.raw('role') == 'user', // wire-ok: an input item's role
    );
    // With no user message, the first item is all that is sure to stay.
    final opening = input.take(firstUser < 0 ? 1 : firstUser + 1).toList();
    final bytes = sha256
        .convert(utf8.encode(jsonEncode([model.value, instructions, opening])))
        .bytes
        .sublist(0, 16);
    bytes[6] = (bytes[6] & 0x0f) | 0x80;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')]
        .join();
    return PromptCacheKey._(
      '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}',
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PromptCacheKey && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => value;
}
