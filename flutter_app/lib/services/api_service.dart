import 'dart:async';
import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;
import '../models.dart';
import 'db_service.dart';

// Talks to the FastAPI backend. Everything goes through SQLite first so we
// can keep recording while offline. The sync timer drains the queue every
// 30s, and we also burst-sync the moment connectivity comes back.
class ApiService {
  String baseUrl = '';

  bool _online = false;
  bool get isOnline => _online;

  Timer? _syncTimer;
  StreamSubscription? _connSub;
  bool _busySync = false;

  void start(String url) {
    baseUrl = url.trim().replaceAll(RegExp(r'/$'), '');
    _syncTimer?.cancel();
    _connSub?.cancel();

    _syncTimer = Timer.periodic(const Duration(seconds: 30), (_) => drain());

    // Burst-sync the instant the radio comes back. Way faster than waiting
    // for the next 30s tick.
    _connSub = Connectivity().onConnectivityChanged.listen((results) {
      final hasNet = results.any((r) =>
          r != ConnectivityResult.none && r != ConnectivityResult.bluetooth);
      if (hasNet) {
        // Small delay - radio is "up" but DHCP / DNS may not be ready yet
        Future.delayed(const Duration(milliseconds: 800), drain);
      }
    });

    drain();
  }

  void stop() {
    _syncTimer?.cancel();
    _connSub?.cancel();
    _syncTimer = null;
    _connSub = null;
  }

  // Pull the mission. If it works, also stash the response so the agent
  // can still see the route after losing connectivity.
  Future<Mission?> fetchMission(String code) async {
    try {
      final url = '$baseUrl/api/missions/${code.toUpperCase()}';
      // ignore: avoid_print
      print('[API] fetchMission -> $url');
      final res = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 10));
      _online = true;
      // ignore: avoid_print
      print('[API] fetchMission <- ${res.statusCode}');
      if (res.statusCode == 200) {
        final j = jsonDecode(res.body) as Map<String, dynamic>;
        final wpsRaw = j['waypoints'];
        if (wpsRaw is String) j['waypoints'] = jsonDecode(wpsRaw);
        return Mission.fromJson(j);
      }
    } catch (e) {
      _online = false;
      // ignore: avoid_print
      print('[API] fetchMission error: $e');
    }
    return null;
  }

  Future<void> queuePosition(PositionRecord r) async {
    await DbService().insertPosition(r);
  }

  // Drains both queues: positions first, then alerts. Called by the 30s
  // timer, by the connectivity listener, and once on start().
  Future<void> drain() async {
    if (_busySync) return;
    _busySync = true;
    try {
      await _drainPositions();
      await _drainAlerts();
    } finally {
      _busySync = false;
    }
  }

  // Old name kept for callers that still use it.
  Future<void> syncPositions() => drain();

  Future<void> _drainPositions() async {
    final pending = await DbService().getUnsynced(limit: 50);
    if (pending.isEmpty) {
      // No work to do, but ping anyway so the UI's ONLINE pill is accurate
      try {
        final res = await http
            .get(Uri.parse('$baseUrl/api/missions'))
            .timeout(const Duration(seconds: 5));
        _online = res.statusCode < 500;
      } catch (_) {
        _online = false;
      }
      return;
    }

    // Keep pushing batches until the queue is empty or we hit an error.
    // This is what handles "phone offline for 20 minutes, then reconnects" -
    // we'll fire 4-5 batches in a row instead of waiting 30s between each.
    var remaining = await DbService().unsyncedCount();
    while (remaining > 0) {
      final batch = await DbService().getUnsynced(limit: 50);
      if (batch.isEmpty) break;
      try {
        final res = await http
            .post(
              Uri.parse('$baseUrl/api/positions'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'records': batch.map((r) => r.toJson()).toList()}),
            )
            .timeout(const Duration(seconds: 15));
        if (res.statusCode != 200) {
          _online = false;
          return;
        }
        _online = true;
        await DbService().markOldestNSynced(batch.length);
        remaining -= batch.length;
      } catch (_) {
        _online = false;
        return;
      }
    }
    await DbService().pruneOld();
  }

  Future<void> _drainAlerts() async {
    final pending = await DbService().pendingAlerts();
    for (final a in pending) {
      try {
        final res = await http
            .post(
              Uri.parse('$baseUrl/api/alerts'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({
                'agent_id':     a['agent_id'],
                'agent_name':   a['agent_name'],
                'mission_code': a['mission_code'],
                'alert_type':   a['alert_type'],
                'message':      a['message'],
                'lat':          a['lat'],
                'lon':          a['lon'],
              }),
            )
            .timeout(const Duration(seconds: 8));
        if (res.statusCode == 201 || res.statusCode == 200) {
          await DbService().deleteAlert(a['id'] as int);
          _online = true;
        } else {
          // Server rejected it (bad payload?). Drop so we don't loop forever.
          await DbService().deleteAlert(a['id'] as int);
        }
      } catch (_) {
        _online = false;
        return; // try again next drain
      }
    }
  }

  // Public alert entry point. Always writes to the local queue first, then
  // immediately tries to flush. If the flush fails, the next drain() picks
  // it up. Returns true if it was uploaded right away.
  Future<bool> sendAlert({
    required String agentId,
    required String agentName,
    required String missionCode,
    required String alertType,
    required String message,
    double lat = 0,
    double lon = 0,
  }) async {
    await DbService().queueAlert(
      agentId: agentId, agentName: agentName, missionCode: missionCode,
      alertType: alertType, message: message, lat: lat, lon: lon,
    );
    await _drainAlerts();
    return (await DbService().pendingAlertCount()) == 0;
  }

  // WiFi: training (we have GPS, tell the backend what BSSIDs we see here)
  Future<void> uploadWifiObservations({
    required double lat,
    required double lon,
    required double accuracy,
    required List<Map<String, dynamic>> observations,
  }) async {
    if (observations.isEmpty) return;
    try {
      await http
          .post(
            Uri.parse('$baseUrl/api/observations/wifi'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'lat': lat, 'lon': lon, 'accuracy': accuracy,
              'observations': observations,
            }),
          )
          .timeout(const Duration(seconds: 8));
      _online = true;
    } catch (_) {
      // best-effort - WiFi data isn't critical
    }
  }

  // WiFi: lookup (no GPS, ask the backend where these BSSIDs are)
  Future<Map<String, dynamic>?> geolocate({
    required List<Map<String, dynamic>> wifi,
    String? cellKey,
  }) async {
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/api/geolocate'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'wifi': wifi,
              if (cellKey != null) 'cell_key': cellKey,
            }),
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        _online = true;
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
    } catch (e) {
      // ignore: avoid_print
      print('[API] geolocate error: $e');
    }
    return null;
  }

  void dispose() => stop();
}
