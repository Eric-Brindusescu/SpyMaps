import 'dart:async';
import 'package:geolocator/geolocator.dart';
import '../models.dart';
import 'sensor_service.dart';
import 'particle_filter.dart';

enum NavMode { waitingForFix, gpsActive, gpsDenied, jamSimulated }

class LocationSnapshot {
  final NavMode navMode;
  final double estimatedLat;
  final double estimatedLon;
  final double uncertaintyM;
  final List<({double lat, double lon})> particles;
  final double? rawGpsLat;
  final double? rawGpsLon;
  final double? rawGpsAccuracyM;
  final double heading;
  final int totalSteps;

  /// What is currently anchoring the particle filter:
  ///   'gps'      — GPS fix (highest quality)
  ///   'wifi'     — WiFi BSSID lookup
  ///   'cell'     — Cell tower lookup
  ///   'ip'       — IP-based geolocation (very coarse)
  ///   'inertial' — No external anchor, just dead reckoning
  final String anchorSource;
  final DateTime? anchorTime;

  const LocationSnapshot({
    required this.navMode,
    required this.estimatedLat,
    required this.estimatedLon,
    required this.uncertaintyM,
    required this.particles,
    this.rawGpsLat,
    this.rawGpsLon,
    this.rawGpsAccuracyM,
    required this.heading,
    required this.totalSteps,
    this.anchorSource = 'none',
    this.anchorTime,
  });
}

/// GPS primary + particle-filter PDR fallback.
///
/// Emits two streams:
///   [stream]    — PositionRecord for SQLite/server sync (throttled to GPS or step events)
///   [snapshots] — LocationSnapshot at sensor rate (~5 Hz) for live map visualisation
class LocationService {
  final SensorService _sensors;
  final _filter = ParticleFilter(n: 200);

  NavMode _navMode = NavMode.waitingForFix;
  bool simulateJam = false;

  double? _rawGpsLat, _rawGpsLon, _rawGpsAccuracyM;
  double _heading = 0;
  int _totalSteps = 0;
  int _lastSteps = 0;

  String _anchorSource = 'none';
  DateTime? _anchorTime;

  StreamSubscription? _gpsSub;
  StreamSubscription? _sensorSub;

  final _recController = StreamController<PositionRecord>.broadcast();
  Stream<PositionRecord> get stream => _recController.stream;

  final _snapController = StreamController<LocationSnapshot>.broadcast();
  Stream<LocationSnapshot> get snapshots => _snapController.stream;

  bool get isPdr =>
      _navMode == NavMode.gpsDenied || _navMode == NavMode.jamSimulated;

  String agentId = '';
  String agentName = '';
  String missionCode = '';

  LocationService(this._sensors);

  Future<void> start({
    required String agentId,
    required String agentName,
    required String missionCode,
    List<Waypoint> waypoints = const [],
  }) async {
    this.agentId = agentId;
    this.agentName = agentName;
    this.missionCode = missionCode;

    _sensors.start();
    _sensorSub = _sensors.stream.listen(_onSensor);
    await _startGps();
  }

  void updateWaypoints(List<Waypoint> wps) {}

  void toggleJam() {
    simulateJam = !simulateJam;
    _navMode = simulateJam ? NavMode.jamSimulated : NavMode.gpsActive;
    _pushSnapshot();
  }

  Future<void> _startGps() async {
    _gpsSub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        distanceFilter: 1,
      ),
    ).listen(_onGps, onError: (_) {});
  }

  void _onGps(Position pos) {
    _rawGpsLat = pos.latitude;
    _rawGpsLon = pos.longitude;
    _rawGpsAccuracyM = pos.accuracy;

    if (!simulateJam) {
      // Anchor step counter at the moment of the first fix so we don't
      // inject a huge step burst from steps taken before GPS locked.
      if (!_filter.isInitialized) _lastSteps = _totalSteps;

      _filter.updateGps(pos.latitude, pos.longitude, pos.accuracy);
      _navMode = NavMode.gpsActive;
      _anchorSource = 'gps';
      _anchorTime = DateTime.now();

      _emitRecord(
        lat: pos.latitude,
        lon: pos.longitude,
        accuracy: pos.accuracy,
        source: 'gps',
        heading: pos.heading >= 0 ? pos.heading : _heading,
      );
    }
    _pushSnapshot();
  }

  /// Inject a position fix from a non-GPS source (WiFi, cell tower, IP).
  /// Used when GPS is denied/jammed. The filter weights it by the given
  /// sigma, so coarse sources (IP ≈ 10 km) don't snap the particles hard.
  void updateFromGeolocate({
    required double lat,
    required double lon,
    required double accuracyMetres,
    required String source, // 'wifi' | 'cell' | 'ip'
  }) {
    if (!_filter.isInitialized) {
      // First fix from any source initialises the filter
      _filter.initFromGps(lat, lon, accuracyMetres);
      _lastSteps = _totalSteps;
    } else {
      _filter.updateCellTower(lat, lon, accuracyMetres);
    }
    _anchorSource = source;
    _anchorTime = DateTime.now();
    // navMode stays whatever it was (gpsDenied / jamSimulated) — anchorSource
    // tells the UI which fallback is doing the anchoring.
    final est = _filter.estimate;
    _emitRecord(
      lat: est.lat,
      lon: est.lon,
      accuracy: est.uncertaintyMetres,
      source: source, // 'wifi' | 'cell' | 'ip'
      heading: _heading,
    );
    _pushSnapshot();
  }

  void _onSensor(HeadingAndSteps hs) {
    _heading = hs.heading;
    _totalSteps = hs.stepCount;

    final delta = _totalSteps - _lastSteps;
    if (delta > 0 && _filter.isInitialized) {
      _lastSteps = _totalSteps;
      _filter.predictSteps(delta, _heading);

      if (simulateJam) {
        _navMode = NavMode.jamSimulated;
      } else if (_navMode != NavMode.gpsActive) {
        _navMode = NavMode.gpsDenied;
      }

      // If we've been step-only for >15s, downgrade anchor source to inertial
      if (_anchorTime == null ||
          DateTime.now().difference(_anchorTime!).inSeconds > 15) {
        if (isPdr) _anchorSource = 'inertial';
      }

      // Only write position records from steps when GPS isn't supplying them.
      if (isPdr) {
        final est = _filter.estimate;
        _emitRecord(
          lat: est.lat,
          lon: est.lon,
          accuracy: est.uncertaintyMetres,
          // Reflect what's actually anchoring us — wifi/cell/ip/inertial
          source: _anchorSource == 'gps' ? 'inertial' : _anchorSource,
          heading: _heading,
        );
      }
    }
    _pushSnapshot();
  }

  void _emitRecord({
    required double lat,
    required double lon,
    required double accuracy,
    required String source,
    required double heading,
  }) {
    if (_recController.isClosed || lat == 0) return;
    _recController.add(PositionRecord(
      agentId: agentId,
      agentName: agentName,
      missionCode: missionCode,
      lat: lat,
      lon: lon,
      accuracy: accuracy,
      heading: heading,
      speed: 0,
      source: source,
      timestamp: DateTime.now().toUtc(),
    ));
  }

  void _pushSnapshot() {
    if (_snapController.isClosed) return;
    final est = _filter.isInitialized ? _filter.estimate : null;
    _snapController.add(LocationSnapshot(
      navMode: _navMode,
      estimatedLat: est?.lat ?? 0,
      estimatedLon: est?.lon ?? 0,
      uncertaintyM: est?.uncertaintyMetres ?? 9999,
      particles: _filter.isInitialized ? _filter.particles : [],
      rawGpsLat: simulateJam ? null : _rawGpsLat,
      rawGpsLon: simulateJam ? null : _rawGpsLon,
      rawGpsAccuracyM: simulateJam ? null : _rawGpsAccuracyM,
      heading: _heading,
      totalSteps: _totalSteps,
      anchorSource: _anchorSource,
      anchorTime: _anchorTime,
    ));
  }

  void stop() {
    _gpsSub?.cancel();
    _sensorSub?.cancel();
    _sensors.stop();
    _gpsSub = null;
    _sensorSub = null;
  }

  void dispose() {
    stop();
    _recController.close();
    _snapController.close();
  }
}
