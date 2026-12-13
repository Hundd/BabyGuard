import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';
import 'core/router/app_router.dart';
import 'features/parent_unit/alert_screen.dart';
import 'firebase_options.dart';
import 'providers/pairing_provider.dart';
import 'services/alert_dedup_service.dart';
import 'services/background_service.dart';
import 'services/fcm_service.dart';
import 'services/firebase_service.dart';
import 'services/notification_service.dart';
import 'services/pairing_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // ── Critical path: anything an early frame or background-isolate spawn
  //    depends on must complete before runApp.
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // FCM background handler registration is a synchronous map insert — keep it
  // here so a push that arrives while the app is being launched is handled
  // correctly. Must happen before runApp.
  FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

  // initialRoute is computed once from this; if we defer it, the user always
  // lands on onboarding because the provider would still be empty.
  final initialPairing = await loadPersistedPairingState();

  runApp(ProviderScope(
    overrides: [
      pairingProvider.overrideWith((ref) => PairingNotifier(initialPairing)),
    ],
    child: BabyGuardApp(),
  ));

  // ── Everything below was previously awaited before runApp, blocking the
  //    splash for ~300-600 ms. None of it is required for the first frame:
  //      * NotificationService: only matters when an alert renders, and the
  //        first alert can't arrive before pairing (many seconds later).
  //      * BackgroundService:   only needed when Baby taps Start Monitoring;
  //        that action itself awaits when needed.
  //      * FcmService.listenForeground / setListeners: handle inbound pushes;
  //        missing the first ~200 ms is acceptable.
  SchedulerBinding.instance.addPostFrameCallback((_) async {
    await NotificationService.instance.init();
    await BackgroundService.instance.init();
    AlertDedupService.instance.listenForBackgroundIsolate();
    FcmService.instance.listenForeground();
    AwesomeNotifications().setListeners(
      onActionReceivedMethod: _onNotificationAction,
    );
    if (initialPairing.role == DeviceRole.parent &&
        initialPairing.pairId != null) {
      _syncParentToken(initialPairing.pairId!);
    }
  });
}

/// The Cloud Function pushes to whatever `parentToken` is on the pair doc.
/// FCM rotates tokens (app update, reinstall, cleared data, Play Services
/// refresh), so writing it only at pairing time leaves the function sending
/// to a dead token while the UI still shows "connected". Re-sync on every
/// launch and on every rotation.
Future<void> _syncParentToken(String pairId) async {
  FcmService.instance.onTokenRefresh.listen((token) {
    PairingService.instance
        .updateParentToken(pairId: pairId, token: token)
        .catchError((e) => debugPrint('babyguard.fcm: token refresh sync failed: $e'));
  });
  try {
    await FirebaseService.instance.ensureSignedIn();
    final token = await FcmService.instance.requestAndGetToken();
    if (token == null || token.isEmpty) {
      debugPrint('babyguard.fcm: no FCM token available; alerts will not arrive');
      return;
    }
    await PairingService.instance.updateParentToken(pairId: pairId, token: token);
    debugPrint('babyguard.fcm: parent token synced for pair $pairId');
  } catch (e) {
    debugPrint('babyguard.fcm: parent token sync failed: $e');
  }
}

@pragma('vm:entry-point')
Future<void> _onNotificationAction(ReceivedAction action) async {
  if (action.buttonKeyPressed == 'STOP_ALERT') {
    await NotificationService.instance.cancelAlert();
    return;
  }
  if (action.payload?['type'] == 'alert') {
    if (AlertScreen.isOpen) return; // one alert screen at a time
    final nav = BabyGuardApp.navigatorKey.currentState;
    nav?.pushNamed(AppRouter.alert);
  }
}
