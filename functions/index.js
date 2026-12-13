/**
 * BabyGuard Cloud Function: fan out FCM alerts.
 *
 * When the Baby Unit writes a doc under `pairs/{pairId}/events/{eventId}`,
 * this trigger reads the pair's parentToken and sends a high-priority
 * push so the Parent Unit can render a full-screen alert.
 */

const { onDocumentCreated } = require('firebase-functions/v2/firestore');
const { initializeApp } = require('firebase-admin/app');
const { getFirestore } = require('firebase-admin/firestore');
const { getMessaging } = require('firebase-admin/messaging');

initializeApp();

const MAX_EVENT_AGE_MS = 2 * 60 * 1000;

exports.onAlertEvent = onDocumentCreated(
  'pairs/{pairId}/events/{eventId}',
  async (event) => {
    const { pairId, eventId } = event.params;
    const evtData = event.data && event.data.data();
    if (!evtData) return;

    // After an outage (e.g. billing disabled) Eventarc redelivers the whole
    // backlog at once — don't ring the Parent for alerts that are long over.
    const at = evtData.at && evtData.at.toMillis ? evtData.at.toMillis() : null;
    if (at && Date.now() - at > MAX_EVENT_AGE_MS) {
      console.log(`skipping stale event for pair ${pairId} (${Math.round((Date.now() - at) / 1000)} s old)`);
      return;
    }

    const pairSnap = await getFirestore().collection('pairs').doc(pairId).get();
    if (!pairSnap.exists) {
      console.warn(`pair ${pairId} not found`);
      return;
    }
    const pair = pairSnap.data();
    if (pair.parentMuted === true) {
      console.log(`pair ${pairId} is muted by Parent; skipping FCM`);
      return;
    }
    const token = pair.parentToken;
    if (!token) {
      console.warn(`pair ${pairId} has no parentToken yet`);
      return;
    }

    const db = (evtData.db || 0).toFixed(0);

    const message = {
      token,
      notification: {
        title: 'Baby needs you!',
        body: `Loud sound detected (${db} dB)`,
      },
      data: {
        type: 'alert',
        pairId,
        // Dedupe key shared with the Parent's Firestore backup listener.
        eventId,
        db: String(evtData.db || 0),
      },
      android: {
        priority: 'high',
        ttl: 60_000,
        notification: {
          // Must match NotificationService.alertChannelKey in the Flutter app.
          channelId: 'alert_channel_v2',
          // Resolves to android/app/src/main/res/raw/baby_alert.mp3.
          sound: 'baby_alert',
          // Intentionally no `tag`: tag would coalesce successive alerts and
          // suppress the sound re-play on most Android skins. We want each
          // event to fire a fresh notification so the chime plays again.
        },
      },
      apns: {
        headers: {
          'apns-priority': '10',
          'apns-push-type': 'alert',
        },
        payload: {
          aps: {
            // iOS expects the bundled filename including extension.
            sound: { name: 'baby_alert.caf', critical: 1, volume: 1.0 },
            'interruption-level': 'critical',
            'content-available': 1,
          },
        },
      },
    };

    try {
      const id = await getMessaging().send(message);
      console.log(`sent alert ${id} to pair ${pairId}`);
    } catch (err) {
      // `messaging/registration-token-not-registered` means parentToken is
      // stale — the Parent app re-syncs it on next launch.
      console.error(`FCM send failed for pair ${pairId}: ${err.code}`, err);
    }
  }
);
