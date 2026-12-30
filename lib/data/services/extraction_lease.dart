import 'dart:convert';
import '../repositories/app_repository.dart';

/// Shared by foreground and WorkManager isolates; only the holder may recover
/// abandoned `processing` rows. Lease expiry always outlasts the drain deadline.
class ExtractionLease {
  static const key = 'statement_extraction_lease';
  final AppRepository repository;
  final String owner;
  final String storageKey;
  ExtractionLease(this.repository, this.owner, {this.storageKey = key});

  Future<bool> acquire(DateTime now, Duration duration) =>
      repository.atomicImport(() async {
        final raw = await repository.getAppSetting(storageKey);
        if (raw != null) {
          final saved = jsonDecode(raw) as Map;
          final expiry = DateTime.tryParse('${saved['expires']}');
          if (expiry != null && expiry.isAfter(now)) return false;
        }
        await repository.setAppSetting(
          storageKey,
          jsonEncode({
            'owner': owner,
            'expires': now.add(duration).toIso8601String(),
          }),
        );
        return true;
      });

  Future<void> release() => repository.atomicImport(() async {
    final raw = await repository.getAppSetting(storageKey);
    if (raw != null && (jsonDecode(raw) as Map)['owner'] == owner) {
      await repository.removeAppSetting(storageKey);
    }
  });
}
