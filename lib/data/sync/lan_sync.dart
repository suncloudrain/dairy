import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'sync_revision.dart';
import 'sync_store.dart';

const _timeout = Duration(seconds: 60);
const _inviteLifetime = Duration(minutes: 5);
const _maxMessage = 32 * 1024 * 1024;
const _pageSize = 32;

final class LanInvite {
  const LanInvite._(this.address, this.port, this._key);

  factory LanInvite.parse(String input) {
    final match = RegExp(r'^D1/([0-9.]+):([0-9]{1,5})/([A-Za-z0-9_-]{22})$')
        .firstMatch(input.trim());
    if (match == null) throw const FormatException('配对码格式不正确');
    final address = InternetAddress.tryParse(match[1]!);
    final port = int.parse(match[2]!);
    if (address == null ||
        !_localAddress(address) ||
        port < 1 ||
        port > 65535) {
      throw const FormatException('配对码需要有效的局域网地址');
    }
    return LanInvite._(
      address,
      port,
      SecretKey(base64Url.decode('${match[3]}==')),
    );
  }

  final InternetAddress address;
  final int port;
  final SecretKey _key;

  Future<String> code() async =>
      'D1/${address.address}:$port/'
      '${base64Url.encode(await _key.extractBytes()).replaceAll('=', '')}';
}

final class LanSyncResult {
  const LanSyncResult(this.received, this.conflicts);
  final int received;
  final List<SyncConflict> conflicts;
}

bool _localAddress(InternetAddress ip) {
  if (ip.type != InternetAddressType.IPv4) return false;
  final bytes = ip.rawAddress;
  return ip.isLoopback ||
      bytes[0] == 10 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254);
}

Future<List<InternetAddress>> lanAddresses() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
  );
  return interfaces
      .expand((interface) => interface.addresses)
      .where(_localAddress)
      .toSet()
      .toList();
}

/// Transfers immutable versions. Local reconciliation lives in SyncStore.
final class LanSync {
  const LanSync(this._store);

  final SyncStore _store;

  Future<LanSyncHost> host(InternetAddress address) async {
    if (!_localAddress(address)) throw ArgumentError('Expected LAN address');
    final key = await _Channel.cipher.newSecretKey();
    final server = await HttpServer.bind(address, 0);
    return LanSyncHost._(
      server,
      LanInvite._(address, server.port, key),
      _store,
    );
  }

  Future<LanSyncResult> sync(LanInvite invite) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..findProxy = (_) => 'DIRECT';
    final channel = _Channel(invite._key);
    var sequence = 0;

    Future<Map<String, dynamic>> call(Map<String, Object?> data) async {
      final number = sequence++;
      final uri = Uri(
        scheme: 'http',
        host: invite.address.address,
        port: invite.port,
        path: '/dairy-sync/v1/$number',
      );
      final message = await channel.seal(data, 'request/$number');
      final request = await client.postUrl(uri).timeout(_timeout);
      request
        ..followRedirects = false
        ..contentLength = message.length
        ..add(message);
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        throw const FormatException('配对码已失效，或对方拒绝了同步请求');
      }
      return channel.open(await _read(response), 'response/$number');
    }

    try {
      final mine = await _store.versionIds();
      final peer = _ids((await call({'op': 'hello'}))['ids']);
      final peerSet = peer.toSet();
      final mineSet = mine.toSet();
      final send = mine.where((id) => !peerSet.contains(id)).toList();
      final fetch = peer.where((id) => !mineSet.contains(id)).toList();
      for (final page in _pages(send)) {
        final revisions = await _store.readVersions(page);
        // Separate large snapshots from the rest of their page.
        for (final batch in _revisionBatches(revisions)) {
          await call({'op': 'push', 'versions': batch});
        }
      }
      var received = 0;
      // Request by byte-limited pages; the host may return a shorter prefix.
      for (var offset = 0; offset < fetch.length;) {
        final ids = fetch.skip(offset).take(_pageSize).toList();
        final batch = _versions(
          (await call({'op': 'pull', 'ids': ids}))['versions'],
        );
        if (batch.isEmpty ||
            batch.length > ids.length ||
            !List.generate(
              batch.length,
              (i) => batch[i].id == ids[i],
            ).every((b) => b)) {
          throw const FormatException('版本列表不匹配');
        }
        received += await _store.receive(batch);
        offset += batch.length;
      }
      await call({'op': 'finish'});
      return LanSyncResult(received, await _store.completeSync());
    } finally {
      client.close(force: true);
    }
  }
}

final class LanSyncHost {
  LanSyncHost._(this._server, this.invite, this._store)
    : _channel = _Channel(invite._key) {
    _server.idleTimeout = _timeout;
    _timer = Timer(_inviteLifetime, () => unawaited(close()));
    _server.listen((request) => unawaited(_handle(request)));
  }

  final HttpServer _server;
  final LanInvite invite;
  final SyncStore _store;
  final _Channel _channel;
  final _result = Completer<LanSyncResult?>();
  late final Timer _timer;
  var _sequence = 0;
  var _received = 0;
  var _handling = false;
  Set<String>? _offered;
  Future<List<SyncConflict>>? _reconciling;

  Future<LanSyncResult?> get result => _result.future;

  Future<void> close() async {
    _timer.cancel();
    if (!_result.isCompleted) _result.complete(null);
    await _server.close(force: true);
    // Returning to the app lists must wait for a projection already writing.
    try {
      await _reconciling;
    } catch (_) {
      // A failed reconciliation transaction already rolled back.
    }
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final number = _sequence;
    if (_handling ||
        request.method != 'POST' ||
        request.uri.path != '/dairy-sync/v1/$number') {
      response.statusCode = HttpStatus.badRequest;
      await response.close();
      return;
    }
    _handling = true;
    try {
      final data = await _channel.open(await _read(request), 'request/$number');
      if (_result.isCompleted) return;
      final operation = data['op'];
      final Map<String, Object?> answer;
      LanSyncResult? completed;
      switch (operation) {
        case 'hello' when _offered == null:
          final ids = await _store.versionIds();
          _offered = ids.toSet();
          answer = {'ids': ids};
        case 'push' when _offered != null:
          final versions = _versions(data['versions']);
          if (versions.length > _pageSize) {
            throw const FormatException('Too many revisions');
          }
          _received += await _store.receive(versions);
          answer = {};
        case 'pull' when _offered != null:
          final ids = _ids(data['ids']);
          if (ids.length > _pageSize || !ids.every(_offered!.contains)) {
            throw const FormatException('Unknown revisions');
          }
          final revisions = await _store.readVersions(ids);
          answer = {'versions': _revisionBatches(revisions).first};
        case 'finish' when _offered != null:
          _reconciling = _store.completeSync();
          completed = LanSyncResult(_received, await _reconciling!);
          answer = {};
        default:
          throw const FormatException('Unknown sync operation');
      }
      final payload = await _channel.seal(answer, 'response/$number');
      _sequence++;
      response
        ..contentLength = payload.length
        ..add(payload);
      await response.close();
      if (completed != null && !_result.isCompleted) {
        _result.complete(completed);
        await close();
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badRequest;
        await response.close();
      } catch (_) {
        // The peer may have disconnected while the response was in flight.
      }
    } finally {
      _handling = false;
    }
  }
}

Iterable<List<String>> _pages(List<String> ids) sync* {
  for (var i = 0; i < ids.length; i += _pageSize) {
    yield ids.skip(i).take(_pageSize).toList();
  }
}

Iterable<List<Map<String, Object?>>> _revisionBatches(
  List<SyncRevision> revisions,
) sync* {
  var batch = <Map<String, Object?>>[];
  var size = 0;
  for (final revision in revisions) {
    final data = revision.toJson();
    final bytes = utf8.encode(jsonEncode(data)).length + 1;
    if (bytes > _maxMessage - 128) {
      throw const FormatException('单个日记或任务版本超出同步大小限制');
    }
    if (size + bytes > _maxMessage - 128) {
      yield batch;
      batch = [];
      size = 0;
    }
    batch.add(data);
    size += bytes;
  }
  yield batch;
}

List<String> _ids(Object? value) {
  final ids = (value as List).cast<String>();
  if (ids.any((id) => !SyncRevision.validId(id)) ||
      ids.toSet().length != ids.length) {
    throw const FormatException('Invalid version list');
  }
  return ids;
}

List<SyncRevision> _versions(Object? value) =>
    (value as List).map(SyncRevision.fromJson).toList();

Future<Uint8List> _read(Stream<List<int>> stream) async {
  final buffer = BytesBuilder(copy: false);
  await for (final bytes in stream.timeout(_timeout)) {
    if (buffer.length + bytes.length > _maxMessage) {
      throw const FormatException('同步批次过大');
    }
    buffer.add(bytes);
  }
  return buffer.takeBytes();
}

/// The invitation contains a fresh random AES key, shared by the owner out of
/// band. Request and response positions are authenticated with each message.
final class _Channel {
  const _Channel(this.key);

  static final cipher = AesGcm.with128bits();
  final SecretKey key;

  static List<int> _context(String position) =>
      utf8.encode('dairy-lan/v1/$position');

  Future<List<int>> seal(Map<String, Object?> message, String position) async {
    final plaintext = utf8.encode(jsonEncode(message));
    if (plaintext.length + cipher.nonceLength + 16 > _maxMessage) {
      throw const FormatException('同步批次过大');
    }
    final box = await cipher.encrypt(
      plaintext,
      secretKey: key,
      aad: _context(position),
    );
    return box.concatenation();
  }

  Future<Map<String, dynamic>> open(Uint8List bytes, String position) async {
    final box = SecretBox.fromConcatenation(
      bytes,
      nonceLength: cipher.nonceLength,
      macLength: 16,
    );
    final plaintext = await cipher.decrypt(
      box,
      secretKey: key,
      aad: _context(position),
    );
    return jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
  }
}
