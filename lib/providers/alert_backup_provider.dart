import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../services/alert_dedup_service.dart';
import '../services/firebase_service.dart';
import '../services/notification_service.dart';
import 'pairing_provider.dart';

/// How long to wait for the FCM push before ringing from Firestore instead.
/// FCM normally lands well under a second; this only fires when the Cloud
/// Function / FCM path is down or slow.
const Duration _kFcmGrace = Duration(seconds: 5);

/// Mirrors MAX_EVENT_AGE_MS in functions/index.js — never ring for old events
/// (e.g. the batch Firestore replays when the listener first attaches).
const Duration _kMaxEventAge = Duration(minutes: 2);

/// Backup delivery path for the Parent: while the app process is alive, watch
/// `pairs/{pairId}/events` directly and ring locally if FCM didn't deliver.
///
/// Exists because the only push path is Cloud Function -> FCM, and when the
/// server side breaks (billing lapse, Cloud Run outage) the Parent UI still
/// shows "connected" while alerts silently vanish. Firestore itself kept
/// working through those outages. Watched by ParentMonitorScreen, so it lives
/// as long as that screen does — including while the app is backgrounded.
final firestoreAlertBackupProvider = Provider.autoDispose<void>((ref) {
  final pairId = ref.watch(pairingProvider.select((p) => p.pairId));
  if (pairId == null) return;

  final timers = <Timer>{};
  var disposed = false;
  // The first snapshot replays the latest events, which FCM most likely
  // already rang for before this process started (the dedupe set is
  // in-memory and lost on restart). Only react to events written after the
  // listener attached; the margin absorbs phone-vs-server clock skew.
  final listeningSince = DateTime.now().subtract(const Duration(seconds: 5));

  final sub = FirebaseService.instance
      .events(pairId)
      .orderBy('at', descending: true)
      .limit(5)
      .snapshots()
      .listen((snap) {
    for (final change in snap.docChanges) {
      if (change.type != DocumentChangeType.added) continue;
      final data = change.doc.data();
      final at = data?['at'];
      if (at is Timestamp) {
        final atTime = at.toDate();
        if (atTime.isBefore(listeningSince)) continue;
        if (DateTime.now().difference(atTime).abs() > _kMaxEventAge) continue;
      }
      final eventId = change.doc.id;
      final db = (data?['db'] as num?)?.toDouble() ?? 0;

      late final Timer timer;
      timer = Timer(_kFcmGrace, () async {
        timers.remove(timer);
        if (disposed) return;
        final muted = ref.read(pairDocProvider).value?.data()?['parentMuted'] == true;
        if (muted) return;
        if (!AlertDedupService.instance.claim(eventId)) return;
        debugPrint('babyguard.backup: FCM missed $eventId, ringing from Firestore');
        await NotificationService.instance.showAlert(
          body: 'Loud sound detected (${db.toStringAsFixed(0)} dB)',
        );
      });
      timers.add(timer);
    }
  }, onError: (Object e) {
    debugPrint('babyguard.backup: events listener error: $e');
  });

  ref.onDispose(() {
    disposed = true;
    sub.cancel();
    for (final t in timers) {
      t.cancel();
    }
  });
});
