import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/alert_dedup_service.dart';

/// In-memory list of alert timestamps for the current Parent session.
/// Cleared whenever the app process restarts — not persisted.
class AlertHistoryNotifier extends StateNotifier<List<DateTime>> {
  AlertHistoryNotifier() : super(const []);

  static const int _maxEntries = 100;

  void add() {
    state = [DateTime.now(), ...state].take(_maxEntries).toList();
  }
}

final alertHistoryProvider =
    StateNotifierProvider<AlertHistoryNotifier, List<DateTime>>(
        (ref) => AlertHistoryNotifier());

/// One event per unique alert that rang on this device, whichever path
/// delivered it (FCM foreground, FCM background isolate, Firestore backup).
final alertClaimsProvider = StreamProvider<String>(
  (ref) => AlertDedupService.instance.claims,
);
