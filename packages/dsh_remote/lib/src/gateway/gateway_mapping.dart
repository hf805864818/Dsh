/// Pure translations between DSH endpoint payloads and gateway frames.
///
/// The carrier's dispatcher is untestable on its own (a `GatewayClient` needs a
/// socket), and every bug this file prevents was silent: a prompt whose text
/// never left the device, a queue action the gateway rejected, an approval
/// outcome it did not recognise. Keeping the arithmetic here lets the shapes be
/// asserted without a Host.
library;

/// Resolves a DSH session address from flat and `{request: {...}}` RPC payloads.
String? sessionAddressId(Map<String, Object?> args) {
  final request = _map(args['request']) ?? args;
  final address = _map(request['address']);
  return _string(address?['sessionId']) ?? _string(address?['id']) ?? _string(request['sessionId']);
}

/// Adapts nested DSH RPC arguments to gateway rename/archive/search/attachment params.
Map<String, Object?> sessionActionParams(Map<String, Object?> args, String action) {
  final request = _map(args['request']) ?? args;
  final sessionId = sessionAddressId(args);
  return switch (action) {
    'rename' => <String, Object?>{
        'sessionId': ?sessionId,
        'title': ?(_string(request['title']) ?? _string(request['name'])),
      },
    'archive' => <String, Object?>{
        'sessionId': ?sessionId,
        if (request['stopActivity'] is bool) 'stopActivity': request['stopActivity'],
      },
    'search' => <String, Object?>{
        'query': _string(request['query']) ?? _string(request['text']) ?? '',
      },
    'attachment' => <String, Object?>{
        'sessionId': ?sessionId,
        'attachmentId': ?(_string(request['attachmentId']) ?? _string(request['id'])),
        if (request['attachment'] != null) 'attachment': request['attachment'],
      },
    _ => throw ArgumentError.value(action, 'action'),
  };
}

/// Splits DSH's `session/prompt` payload into the gateway's `message` params.
///
/// DSH sends `request.content` parts — text, images, file receipts — plus
/// `mode` and `clientTimeZone`; the gateway wants `text`, `images`, `files` and
/// the rest at the top level.
Map<String, Object?> promptMessageParams(Map<String, Object?> args, {String? sessionId}) {
  final request = _map(args['request']) ?? args;
  // The dispatcher usually resolves the address first and passes it here, but
  // mapping tests and future callers may pass the RPC payload directly.
  final address = sessionId ?? sessionAddressId(args);
  final text = _promptText(request);
  final images = <Object?>[];
  final files = <Object?>[];

  // `content` is the current wire name; `parts` was the older one.
  final content = request['content'] ?? request['parts'];
  if (content is List) {
    for (final part in content) {
      final map = _map(part);
      if (map == null) continue;
      switch (map['type']) {
        case 'image':
          images.add(map);
        case 'file':
          files.add(<String, Object?>{'receiptId': map['receiptId']});
      }
    }
  }

  return <String, Object?>{
    // The gateway's message surface is agent-addressed; keep both names so the
    // exact session is unambiguous across gateway plugin versions.
    'sessionId': ?address,
    'agentId': ?address,
    // The Host echoes this back on the `user/message` event as `requestId`;
    // without it the composer's optimistic bubble never clears.
    'requestId': ?_string(request['requestId']),
    'text': ?(text ?? _string(request['text'])),
    if (images.isNotEmpty) 'images': images,
    if (files.isNotEmpty) 'files': files,
    'mode': ?_string(request['mode']),
    'clientTimeZone': ?_string(request['clientTimeZone']),
  };
}

/// The plain text of a prompt: `text` first, else the concatenated `text` parts
/// of `content` (or the older `parts`).
String? _promptText(Map<String, Object?> request) {
  final direct = _string(request['text']);
  if (direct != null) return direct;

  final parts = request['content'] ?? request['parts'];
  if (parts is! List) return null;
  final buffer = StringBuffer();
  for (final part in parts) {
    final map = _map(part);
    if (map == null || map['type'] != 'text') continue;
    final text = _string(map['text']);
    if (text != null) buffer.write(text);
  }
  return buffer.isEmpty ? null : buffer.toString();
}

/// DSH's `session/updateQueue` action map → the gateway's verb plus text.
Map<String, Object?> queueUpdateParams(Map<String, Object?> args, {String? sessionId}) {
  final request = _map(args['request']) ?? args;
  final action = _map(request['action']);
  final kind = _string(action?['kind']) ?? _string(request['action']) ?? 'edit';
  var text = _string(request['text']);
  if (text == null) {
    final content = action?['content'];
    if (content is List && content.isNotEmpty) {
      text = _string(_map(content.first)?['text']);
    }
  }
  return <String, Object?>{
    'sessionId': ?(sessionId ?? _string(request['sessionId'])),
    'itemId': ?_string(request['itemId']),
    'action': kind,
    'text': ?text,
  };
}

/// DSH's outcome map → the gateway's `allowed-once` / `rejected`.
///
/// DSH names the decision field differently per surface (`outcome`, `decision`,
/// `value`), and the gateway only takes those two words.
String approvalOutcome(Object? value) {
  final map = _map(value);
  final raw = _string(map?['outcome']) ?? _string(map?['decision']) ?? _string(map?['value']);
  if (raw == null) return 'rejected';
  return raw.contains('reject') || raw.contains('deny') ? 'rejected' : 'allowed-once';
}

Map<String, Object?>? _map(Object? value) =>
    value is Map ? value.map((key, value) => MapEntry('$key', value)) : null;

String? _string(Object? value) => value is String && value.isNotEmpty ? value : null;
