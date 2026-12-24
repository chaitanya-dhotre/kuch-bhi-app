import 'dart:io' show HttpClient;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' show IOClient;
import 'package:pocketbase/pocketbase.dart';

import '../../core/constants/app_constants.dart';
import '../../data/local/secure_storage/secure_storage_service.dart';
import 'server_clock.dart';

/// Connections kept for the next request. The SDK opens and closes a client,
/// and so does a whole TLS handshake, for every call; on a slow phone the
/// handshakes alone took 100 ms of the drawing thread while a chat opened.
class ConnectionPool {
  ConnectionPool([http.Client Function()? create, DateTime Function()? now])
    : _create =
          create ?? (() => IOClient(HttpClient()..idleTimeout = _keep)),
      _now = now ?? DateTime.now;

  /// The server keeps them longer.
  static const _keep = Duration(seconds: 30);

  final http.Client Function() _create;
  final DateTime Function() _now;
  http.Client? _client;
  DateTime? _used;

  /// The network changed: its connections are dead, and a request on one of
  /// them would hang.
  void drop() => _client = null;

  http.Client get client {
    final now = _now();
    final used = _used;
    _used = now;
    // By the clock as well: after a while in the background the timers that
    // close idle connections haven't run yet. The old client is only dropped;
    // closing it would cut off a request still on its way.
    if (used == null || now.difference(used).abs() > _keep) _client = null;
    return _client ??= _create();
  }
}

/// One SDK client on the shared [ConnectionPool]; closing it keeps the pool.
/// The realtime stream gets a client of its own, because the SDK ends that
/// stream by closing it.
class PooledClient extends http.BaseClient {
  PooledClient(this._pool, {http.Client Function() own = http.Client.new})
    : _createOwn = own;

  final ConnectionPool _pool;
  final http.Client Function() _createOwn;
  http.Client? _own;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final stream =
        request.method == 'GET' && request.url.path.endsWith('/api/realtime');
    return (stream ? _own ??= _createOwn() : _pool.client).send(request);
  }

  @override
  void close() => _own?.close();
}

class PocketBaseClient {
  PocketBaseClient._(this._pb, this.serverClock, this._pool);

  /// Test seam: inject a PocketBase built with a MockClient
  /// (pocketbase's httpClientFactory exists "primarily for unit tests").
  @visibleForTesting
  PocketBaseClient.forTest(this._pb)
    : serverClock = ServerClock(),
      _pool = ConnectionPool();

  final ConnectionPool _pool;

  /// Another network, or none: see [ConnectionPool.drop].
  void networkChanged() => _pool.drop();

  final PocketBase _pb;
  final ServerClock serverClock;

  PocketBase get pb => _pb;
  bool get isAuthenticated => _pb.authStore.isValid;

  /// Session-ended D-3/D-4: true while the server refuses this phone's login.
  /// The dead token stays in the store; realtime and resync pause on this.
  final sessionEnded = ValueNotifier<bool>(false);

  /// Session-ended D-1: set by the app; runs on a 401 to a request that sent
  /// a token, except a login refresh (its caller reads that result itself).
  void Function()? onUnauthorized;

  @visibleForTesting
  void reportUnauthorized(http.BaseRequest request) {
    if (sessionEnded.value) return; // already ended: stop asking
    if ((request.headers['Authorization'] ?? '').isEmpty) return;
    if (request.url.path.endsWith('/auth-refresh')) return;
    onUnauthorized?.call();
  }

  static Future<PocketBaseClient> create(
    SecureStorageService storage,
  ) async {
    final clock = ServerClock();
    final pool = ConnectionPool();
    late final PocketBaseClient client;
    final pb = PocketBase(
      AppConstants.baseUrl,
      httpClientFactory: () => ServerClockClient(PooledClient(pool), clock,
          onUnauthorized: (r) => client.reportUnauthorized(r)),
    );

    // Restore token from SecureStorage.
    // Even if this fails, getCurrentUser() will handle the fallback.
    try {
      final token = await storage.getAuthToken();
      if (token != null && token.isNotEmpty) {
        pb.authStore.save(token, null);
        debugPrint('[PB] Token restored from SecureStorage. '
            'isValid: ${pb.authStore.isValid}');
      }
    } catch (e) {
      debugPrint('[PB] SecureStorage restore failed: $e');
    }

    client = PocketBaseClient._(pb, clock, pool);

    // Keep SecureStorage in sync.
    pb.authStore.onChange.listen((event) async {
      try {
        if (event.token.isEmpty) {
          await storage.deleteAuthToken();
        } else {
          await storage.saveAuthToken(event.token);
        }
      } catch (e) {
        debugPrint('[PB] Token sync error: $e');
      }
    });

    return client;
  }

  void clearAuth() => _pb.authStore.clear();
}

// Plain Provider — must be overridden in main() before runApp.
// Using Provider (not FutureProvider) eliminates the loading state
// that caused AuthNotifier to run against _LoadingAuthRepository.
final pocketbaseClientProvider = Provider<PocketBaseClient>((ref) {
  throw StateError(
    'pocketbaseClientProvider must be overridden in main(). '
    'Call overrideWithValue(pbClient) inside ProviderScope.',
  );
});
