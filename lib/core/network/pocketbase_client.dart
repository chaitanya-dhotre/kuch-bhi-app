import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:pocketbase/pocketbase.dart';

import '../../core/constants/app_constants.dart';
import '../../data/local/secure_storage/secure_storage_service.dart';
import 'server_clock.dart';

class PocketBaseClient {
  PocketBaseClient._(this._pb, this.serverClock);

  /// Test seam: inject a PocketBase built with a MockClient
  /// (pocketbase's httpClientFactory exists "primarily for unit tests").
  @visibleForTesting
  PocketBaseClient.forTest(this._pb) : serverClock = ServerClock();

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
    late final PocketBaseClient client;
    final pb = PocketBase(
      AppConstants.baseUrl,
      httpClientFactory: () => ServerClockClient(http.Client(), clock,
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

    client = PocketBaseClient._(pb, clock);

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
