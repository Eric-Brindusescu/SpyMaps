import 'dart:convert';
import 'package:latlong2/latlong.dart';

class Waypoint {
  final double lat;
  final double lon;
  final String name;
  final double radius;
  bool reached;

  Waypoint({
    required this.lat,
    required this.lon,
    this.name = '',
    this.radius = 30,
    this.reached = false,
  });

  factory Waypoint.fromJson(Map<String, dynamic> j) => Waypoint(
        lat: (j['lat'] as num).toDouble(),
        lon: (j['lon'] as num).toDouble(),
        name: j['name'] as String? ?? '',
        radius: (j['radius'] as num?)?.toDouble() ?? 30,
      );

  LatLng get latLng => LatLng(lat, lon);
}

class Mission {
  final String code;
  final String name;
  final List<Waypoint> waypoints;
  final double corridorMeters;

  Mission({
    required this.code,
    required this.name,
    required this.waypoints,
    this.corridorMeters = 100,
  });

  factory Mission.fromJson(Map<String, dynamic> j) {
    List<dynamic> wpsRaw = [];
    final raw = j['waypoints'];
    if (raw is List) {
      wpsRaw = raw;
    } else if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) wpsRaw = decoded;
      } catch (_) {}
    }
    return Mission(
      code: j['code'] as String,
      name: j['name'] as String,
      corridorMeters: (j['corridor_meters'] as num?)?.toDouble() ?? 100,
      waypoints: wpsRaw.map((w) => Waypoint.fromJson(w as Map<String, dynamic>)).toList(),
    );
  }
}

class PositionRecord {
  final String agentId;
  final String agentName;
  final String missionCode;
  final double lat;
  final double lon;
  final double accuracy;
  final double heading;
  final double speed;
  final String source; // 'gps' | 'pdr'
  final DateTime timestamp;

  PositionRecord({
    required this.agentId,
    required this.agentName,
    required this.missionCode,
    required this.lat,
    required this.lon,
    this.accuracy = 0,
    this.heading = 0,
    this.speed = 0,
    this.source = 'gps',
    required this.timestamp,
  });

  Map<String, dynamic> toJson() => {
        'agent_id': agentId,
        'agent_name': agentName,
        'mission_code': missionCode,
        'lat': lat,
        'lon': lon,
        'accuracy': accuracy,
        'heading': heading,
        'speed': speed,
        'source': source,
        'timestamp': timestamp.toUtc().toIso8601String(),
      };

  factory PositionRecord.fromMap(Map<String, dynamic> m) => PositionRecord(
        agentId: m['agent_id'] as String,
        agentName: m['agent_name'] as String,
        missionCode: m['mission_code'] as String,
        lat: (m['lat'] as num).toDouble(),
        lon: (m['lon'] as num).toDouble(),
        accuracy: (m['accuracy'] as num?)?.toDouble() ?? 0,
        heading: (m['heading'] as num?)?.toDouble() ?? 0,
        speed: (m['speed'] as num?)?.toDouble() ?? 0,
        source: m['source'] as String? ?? 'gps',
        timestamp: DateTime.parse(m['timestamp'] as String),
      );

  Map<String, dynamic> toMap() => {
        'agent_id': agentId,
        'agent_name': agentName,
        'mission_code': missionCode,
        'lat': lat,
        'lon': lon,
        'accuracy': accuracy,
        'heading': heading,
        'speed': speed,
        'source': source,
        'timestamp': timestamp.toUtc().toIso8601String(),
      };
}

// What the sensor service publishes
class HeadingAndSteps {
  final double heading; // degrees, 0 = north, clockwise
  final int stepCount;
  HeadingAndSteps(this.heading, this.stepCount);
}
