import 'dart:async';
import 'dart:isolate';
import 'dart:ui';

/// Makes sure each Baby alert event rings the Parent at most once, no matter
/// which path delivered it: FCM in the foreground, FCM in the background
/// isolate, or the Firestore backup listener.
///
/// Lives in the main UI isolate. The FCM background isolate can't share
/// memory with it, so it reports handled event ids through a [SendPort]
/// registered with [IsolateNameServer] (only reachable while the main isolate
/// is alive — which is exactly when the Firestore backup could double-ring).
class AlertDedupService {
  AlertDedupService._();
  static final AlertDedupService instance = AlertDedupService._();

  static const String _portName = 'babyguard.alert_seen';
  static const int _maxRemembered = 500;

  // LinkedHashSet: iteration order == insertion order, so `.first` is oldest.
  final Set<String> _seen = <String>{};
  final StreamController<String> _claims = StreamController<String>.broadcast();
  ReceivePort? _port;

  /// Every event id that was claimed for the first time, from any path.
  Stream<String> get claims => _claims.stream;

  /// Call once from the main isolate so the FCM background isolate can report
  /// the events it rang for.
  void listenForBackgroundIsolate() {
    if (_port != null) return;
    final port = ReceivePort();
    IsolateNameServer.removePortNameMapping(_portName);
    IsolateNameServer.registerPortWithName(port.sendPort, _portName);
    port.listen((msg) {
      if (msg is String) claim(msg);
    });
    _port = port;
  }

  /// Returns true if this is the first time [eventId] is seen — the caller
  /// should ring. Returns false if another path already handled it.
  bool claim(String eventId) {
    if (!_seen.add(eventId)) return false;
    if (_seen.length > _maxRemembered) _seen.remove(_seen.first);
    _claims.add(eventId);
    return true;
  }

  /// From the FCM background isolate: tell the main isolate (if running) that
  /// this event already rang. No-op when the app process was cold-started.
  static void reportFromBackgroundIsolate(String eventId) {
    IsolateNameServer.lookupPortByName(_portName)?.send(eventId);
  }
}
