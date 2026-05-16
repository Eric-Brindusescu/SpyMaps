import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'models.dart';
import 'services/sensor_service.dart';
import 'services/location_service.dart';
import 'services/api_service.dart';
import 'services/db_service.dart';
import 'services/wifi_service.dart';

export 'services/location_service.dart' show NavMode;

enum AppPhase { setup, running }

class AppState extends ChangeNotifier {
  // ── Config ──────────────────────────────────────────────────────────────
  String serverUrl = '';
  String agentId   = '';
  String agentName = '';
  String missionCode = '';

  // ── Phase ────────────────────────────────────────────────────────────────
  AppPhase phase = AppPhase.setup;

  // ── Mission ──────────────────────────────────────────────────────────────
  Mission? mission;

  // ── Position (for DB / history trail) ────────────────────────────────────
  PositionRecord? currentPosition;
  final List<PositionRecord> positionHistory = [];

  // ── Particle-filter visualisation state (updated at ~5 Hz) ───────────────
  NavMode navMode = NavMode.waitingForFix;
  double estimatedLat = 0;
  double estimatedLon = 0;
  double uncertaintyM = 9999;
  double heading = 0;
  int totalSteps = 0;
  List<({double lat, double lon})> particles = [];
  double? rawGpsLat, rawGpsLon, rawGpsAccuracyM;

  // ── Redundancy state ─────────────────────────────────────────────────────
  String anchorSource = 'none'; // gps | wifi | cell | ip | inertial | none
  int wifiAPsVisible = 0;       // for UI / debug

  // ── Status ───────────────────────────────────────────────────────────────
  bool isOnline = false;
  String statusMessage = 'Initialising…';
  int pendingCount = 0;

  bool get isPdr =>
      navMode == NavMode.gpsDenied || navMode == NavMode.jamSimulated;
  bool get simulateJam => _location.simulateJam;

  void toggleJam() {
    _location.toggleJam();
    notifyListeners();
  }

  // Dead-man's switch
  DateTime? _lastMovement;
  Timer? _deadManTimer;
  static const _deadManMinutes = 5;

  // ── Services ──────────────────────────────────────────────────────────────
  final _sensors  = SensorService();
  late final LocationService _location;
  final _api      = ApiService();
  final _db       = DbService();
  final _wifi     = WifiService();
  StreamSubscription? _locSub;
  StreamSubscription? _snapSub;
  Timer? _redundancyTimer;
  Timer? _missionRefreshTimer;

  AppState() {
    _location = LocationService(_sensors);
  }

  // ── Setup → Running ────────────────────────────────────────────────────
  Future<String?> startMission({
    required String url,
    required String code,
    required String name,
  }) async {
    // Permissions
    final locPerm = await Permission.location.request();
    if (!locPerm.isGranted) return 'Location permission denied';
    await Permission.locationAlways.request(); // best-effort background
    await Permission.nearbyWifiDevices.request(); // for WiFi positioning on Android 13+

    // Load/generate persistent agent id
    final prefs = await SharedPreferences.getInstance();
    agentId = prefs.getString('agent_id') ?? const Uuid().v4();
    await prefs.setString('agent_id', agentId);
    await prefs.setString('server_url', url);
    await prefs.setString('agent_name', name);
    await prefs.setString('mission_code', code.toUpperCase());

    serverUrl  = url;
    agentName  = name;
    missionCode = code.toUpperCase();

    // Fetch mission. If the server is unreachable we fall back to whatever
    // we cached on the previous successful run - lets agents keep using
    // the route after they lose connectivity in the field.
    _api.start(url);
    final m = await _api.fetchMission(missionCode);
    if (m != null) {
      mission = m;
      statusMessage = 'Mission loaded: ${m.waypoints.length} waypoints';
      await _cacheMission(m);
    } else {
      final cached = await _loadCachedMission(missionCode);
      if (cached != null) {
        mission = cached;
        statusMessage = 'Offline — using cached route (${cached.waypoints.length} wp)';
      } else {
        mission = Mission(code: missionCode, name: missionCode, waypoints: []);
        statusMessage = 'Offline — no route available';
      }
    }

    // Start location tracking
    await _location.start(
      agentId: agentId,
      agentName: agentName,
      missionCode: missionCode,
      waypoints: mission!.waypoints,
    );

    // PositionRecord stream → DB + server sync + waypoint detection
    _locSub = _location.stream.listen(_onPosition);

    // Snapshot stream → visualisation (particle cloud, uncertainty ring, etc.)
    _snapSub = _location.snapshots.listen(_onSnapshot);

    _startDeadManTimer();
    _startRedundancyLoop();
    _startMissionRefresh();

    phase = AppPhase.running;
    notifyListeners();
    return null;
  }

  // ── Snapshot handler (5 Hz visualisation updates) ─────────────────────
  void _onSnapshot(LocationSnapshot s) {
    navMode      = s.navMode;
    estimatedLat = s.estimatedLat;
    estimatedLon = s.estimatedLon;
    uncertaintyM = s.uncertaintyM;
    heading      = s.heading;
    totalSteps   = s.totalSteps;
    particles    = s.particles;
    rawGpsLat    = s.rawGpsLat;
    rawGpsLon    = s.rawGpsLon;
    rawGpsAccuracyM = s.rawGpsAccuracyM;
    anchorSource = s.anchorSource;
    isOnline     = _api.isOnline;
    notifyListeners();
  }

  // Re-fetch the mission every 30s. Picks up route edits the commander
  // makes after the agent has already joined, and survives a temporary
  // outage by falling back to the cached copy.
  void _startMissionRefresh() {
    _missionRefreshTimer?.cancel();
    _missionRefreshTimer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (missionCode.isEmpty) return;
      final m = await _api.fetchMission(missionCode);
      if (m == null) return;
      final hadWps = mission?.waypoints.length ?? 0;
      // Carry over local reached-state so we don't lose progress visually
      final reached = <String, bool>{
        for (final w in (mission?.waypoints ?? [])) '${w.lat},${w.lon}': w.reached,
      };
      for (final w in m.waypoints) {
        w.reached = reached['${w.lat},${w.lon}'] ?? false;
      }
      mission = m;
      _location.updateWaypoints(m.waypoints);
      await _cacheMission(m);
      if (m.waypoints.length != hadWps) {
        statusMessage = 'Route updated (${m.waypoints.length} waypoints)';
      }
      notifyListeners();
    });
  }

  // ── Redundancy loop ───────────────────────────────────────────────────
  // Every 30s:
  //   • GPS active → scan WiFi, upload BSSIDs + GPS pos to build the DB
  //   • GPS lost/jammed → scan WiFi, query backend for a position fix,
  //     feed it into the particle filter via updateFromGeolocate()
  void _startRedundancyLoop() {
    _redundancyTimer?.cancel();
    // Fire once shortly after start, then every 30s
    Timer(const Duration(seconds: 5), _redundancyTick);
    _redundancyTimer = Timer.periodic(const Duration(seconds: 30), (_) => _redundancyTick());
  }

  Future<void> _redundancyTick() async {
    final scan = await _wifi.scan();
    wifiAPsVisible = scan.length;
    notifyListeners();

    if (scan.isEmpty) return;
    final wifiJson = scan.map((s) => s.toJson()).toList();

    final gpsGood = navMode == NavMode.gpsActive &&
        rawGpsLat != null &&
        rawGpsLon != null &&
        (rawGpsAccuracyM ?? 999) < 30;

    if (gpsGood) {
      // Training mode: tell the backend "I see these BSSIDs at this fix"
      await _api.uploadWifiObservations(
        lat: rawGpsLat!,
        lon: rawGpsLon!,
        accuracy: rawGpsAccuracyM ?? 0,
        observations: wifiJson,
      );
    } else {
      // Lookup mode: ask the backend where we are based on WiFi/cell/IP
      final fix = await _api.geolocate(wifi: wifiJson);
      if (fix != null) {
        _location.updateFromGeolocate(
          lat: (fix['lat'] as num).toDouble(),
          lon: (fix['lon'] as num).toDouble(),
          accuracyMetres: (fix['accuracy'] as num).toDouble(),
          source: fix['source'] as String? ?? 'wifi',
        );
        statusMessage = 'Anchored via ${fix['source']} (±${(fix['accuracy'] as num).round()} m)';
        notifyListeners();
      }
    }
  }

  // ── Position handler (GPS / PDR record → DB + server) ─────────────────
  void _onPosition(PositionRecord r) {
    currentPosition = r;
    positionHistory.add(r);
    if (positionHistory.length > 200) positionHistory.removeAt(0);

    // Reset dead-man timer on any movement
    if (r.speed > 0.5 || r.source == 'pdr') _lastMovement = DateTime.now();

    _api.queuePosition(r);
    _checkWaypoints(r);

    _db.unsyncedCount().then((n) {
      pendingCount = n;
      notifyListeners();
    });
  }

  // ── Waypoint detection ─────────────────────────────────────────────────
  void _checkWaypoints(PositionRecord r) {
    final wps = mission?.waypoints;
    if (wps == null || wps.isEmpty) return;

    for (int i = 0; i < wps.length; i++) {
      if (wps[i].reached) continue;
      final d = _haversine(r.lat, r.lon, wps[i].lat, wps[i].lon);
      if (d <= wps[i].radius) {
        wps[i].reached = true;
        statusMessage = 'Checkpoint ${wps[i].name.isNotEmpty ? wps[i].name : "WP${i+1}"} reached';
        notifyListeners();
      }
    }
  }

  // SOS always queues locally first. If we're offline the alert sits in
  // SQLite until the radio comes back, at which point the api drain pushes
  // it through.
  Future<void> sendSOS() async {
    final delivered = await _api.sendAlert(
      agentId: agentId,
      agentName: agentName,
      missionCode: missionCode,
      alertType: 'manual',
      message: '$agentName triggered SOS',
      lat: estimatedLat,
      lon: estimatedLon,
    );
    statusMessage = delivered ? 'SOS sent' : 'SOS queued (offline)';
    notifyListeners();
  }

  Future<void> checkIn() async {
    _lastMovement = DateTime.now();
    final delivered = await _api.sendAlert(
      agentId: agentId,
      agentName: agentName,
      missionCode: missionCode,
      alertType: 'checkin',
      message: '$agentName checked in',
      lat: estimatedLat,
      lon: estimatedLon,
    );
    statusMessage = delivered ? 'Check-in sent' : 'Check-in queued (offline)';
    notifyListeners();
  }

  // ── Dead-man timer ─────────────────────────────────────────────────────
  void _startDeadManTimer() {
    _deadManTimer?.cancel();
    _lastMovement = DateTime.now();
    _deadManTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (_lastMovement == null) return;
      final silentMin = DateTime.now().difference(_lastMovement!).inMinutes;
      if (silentMin >= _deadManMinutes) _onDeadMan(silentMin);
    });
  }

  void _onDeadMan(int minutes) {
    statusMessage = 'No movement for $minutes min';
    notifyListeners();
  }

  // ── Offline restore ────────────────────────────────────────────────────
  Future<bool> tryRestoreSession() async {
    final prefs = await SharedPreferences.getInstance();
    final url  = prefs.getString('server_url');
    final name = prefs.getString('agent_name');
    final code = prefs.getString('mission_code');
    if (url == null || name == null || code == null) return false;
    serverUrl   = url;
    agentName   = name;
    missionCode = code;
    agentId = prefs.getString('agent_id') ?? '';
    return true;
  }

  // Cache the mission JSON so we can still load the route after connectivity
  // drops. Stored per-code so agents can have multiple missions cached.
  Future<void> _cacheMission(Mission m) async {
    final prefs = await SharedPreferences.getInstance();
    final j = {
      'code': m.code,
      'name': m.name,
      'corridor_meters': m.corridorMeters,
      'waypoints': m.waypoints.map((w) => {
        'lat': w.lat, 'lon': w.lon,
        'name': w.name, 'radius': w.radius,
      }).toList(),
    };
    await prefs.setString('mission_cache_${m.code}', jsonEncode(j));
  }

  Future<Mission?> _loadCachedMission(String code) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('mission_cache_$code');
    if (raw == null) return null;
    try {
      return Mission.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  // ── Utils ──────────────────────────────────────────────────────────────
  double _haversine(double lat1, double lon1, double lat2, double lon2) {
    const R = 6371000.0;
    final p1 = lat1 * math.pi / 180;
    final p2 = lat2 * math.pi / 180;
    final dp = (lat2 - lat1) * math.pi / 180;
    final dl = (lon2 - lon1) * math.pi / 180;
    final a = math.pow(math.sin(dp / 2), 2) +
        math.cos(p1) * math.cos(p2) * math.pow(math.sin(dl / 2), 2);
    return 2 * R * math.asin(math.sqrt(a));
  }

  @override
  void dispose() {
    _locSub?.cancel();
    _snapSub?.cancel();
    _redundancyTimer?.cancel();
    _missionRefreshTimer?.cancel();
    _location.dispose();
    _api.dispose();
    _deadManTimer?.cancel();
    super.dispose();
  }
}
