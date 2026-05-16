import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:provider/provider.dart';
import '../app_state.dart';
import '../models.dart';

class AgentScreen extends StatefulWidget {
  const AgentScreen({super.key});
  @override
  State<AgentScreen> createState() => _AgentScreenState();
}

class _AgentScreenState extends State<AgentScreen>
    with TickerProviderStateMixin {
  final _mapCtrl = MapController();
  bool _followAgent = true;
  late AnimationController _jamPulse;

  @override
  void initState() {
    super.initState();
    _jamPulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _jamPulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final mission = state.mission;
    final hasPosition = state.estimatedLat != 0;

    if (hasPosition && _followAgent) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _mapCtrl.move(
          LatLng(state.estimatedLat, state.estimatedLon),
          _mapCtrl.camera.zoom,
        );
      });
    }

    return Scaffold(
      backgroundColor: const Color(0xFF0d1117),
      body: Stack(
        children: [
          // ── Map ──────────────────────────────────────────────────────────
          FlutterMap(
            mapController: _mapCtrl,
            options: MapOptions(
              initialCenter: hasPosition
                  ? LatLng(state.estimatedLat, state.estimatedLon)
                  : const LatLng(45.75, 21.23),
              initialZoom: 16,
              onTap: (_, __) => setState(() => _followAgent = false),
              onPositionChanged: (_, hasGesture) {
                if (hasGesture) setState(() => _followAgent = false);
              },
            ),
            children: [
              TileLayer(
                urlTemplate:
                    'https://{s}.basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png',
                subdomains: const ['a', 'b', 'c', 'd'],
                maxZoom: 20,
                userAgentPackageName: 'com.fieldmonitor.app',
              ),

              // Route corridor (faint wide band)
              if (_routeLatLngs(mission).length >= 2)
                PolylineLayer(polylines: [
                  Polyline(
                    points: _routeLatLngs(mission),
                    strokeWidth: (mission?.corridorMeters ?? 100) / 8,
                    color: const Color(0x221f6feb),
                  ),
                ]),

              // Route centre line
              if (_routeLatLngs(mission).length >= 2)
                PolylineLayer(polylines: [
                  Polyline(
                    points: _routeLatLngs(mission),
                    strokeWidth: 2,
                    color: const Color(0x8058a6ff),
                    isDotted: true,
                  ),
                ]),

              // Position history trail
              if (state.positionHistory.length >= 2)
                PolylineLayer(polylines: [
                  Polyline(
                    points: state.positionHistory
                        .map((r) => LatLng(r.lat, r.lon))
                        .toList(),
                    strokeWidth: 2,
                    color: const Color(0x6058a6ff),
                  ),
                ]),

              // Waypoint arrival circles
              if (mission != null)
                CircleLayer(circles: [
                  for (final wp in mission.waypoints)
                    CircleMarker(
                      point: wp.latLng,
                      radius: wp.radius,
                      useRadiusInMeter: true,
                      color: wp.reached
                          ? const Color(0x2238a832)
                          : const Color(0x221f6feb),
                      borderColor: wp.reached
                          ? const Color(0xFF3fb950)
                          : const Color(0xFF58a6ff),
                      borderStrokeWidth: 1.5,
                    ),
                ]),

              // Waypoint pins
              if (mission != null)
                MarkerLayer(markers: [
                  for (int i = 0; i < mission.waypoints.length; i++)
                    Marker(
                      point: mission.waypoints[i].latLng,
                      width: 28,
                      height: 28,
                      child: _WaypointPin(
                        index: i + 1,
                        reached: mission.waypoints[i].reached,
                        name: mission.waypoints[i].name,
                      ),
                    ),
                ]),

              // ── Particle cloud ───────────────────────────────────────────
              if (state.particles.isNotEmpty)
                CircleLayer(
                  circles: state.particles
                      .map((p) => CircleMarker(
                            point: LatLng(p.lat, p.lon),
                            radius: 3.5,
                            useRadiusInMeter: false,
                            color: state.simulateJam
                                ? const Color(0x55f0883e)
                                : const Color(0x4458a6ff),
                            borderStrokeWidth: 0,
                          ))
                      .toList(),
                ),

              // ── 1-σ uncertainty ring ─────────────────────────────────────
              if (hasPosition)
                CircleLayer(circles: [
                  CircleMarker(
                    point: LatLng(state.estimatedLat, state.estimatedLon),
                    radius: state.uncertaintyM.clamp(2, 2000),
                    useRadiusInMeter: true,
                    color: state.simulateJam
                        ? const Color(0x18f85149)
                        : const Color(0x183fb950),
                    borderColor: state.simulateJam
                        ? const Color(0x88f85149)
                        : const Color(0x883fb950),
                    borderStrokeWidth: 1.2,
                  ),
                ]),

              // ── Raw GPS dot (greyed out — shows where GPS says you are) ──
              if (state.rawGpsLat != null && !state.simulateJam)
                CircleLayer(circles: [
                  CircleMarker(
                    point: LatLng(state.rawGpsLat!, state.rawGpsLon!),
                    radius: (state.rawGpsAccuracyM ?? 20).clamp(2, 200),
                    useRadiusInMeter: true,
                    color: const Color(0x116e7681),
                    borderColor: const Color(0x446e7681),
                    borderStrokeWidth: 1,
                  ),
                ]),

              // ── Agent position dot ────────────────────────────────────────
              if (hasPosition)
                MarkerLayer(markers: [
                  Marker(
                    point: LatLng(state.estimatedLat, state.estimatedLon),
                    width: 36,
                    height: 36,
                    child: _AgentArrow(
                      navMode: state.navMode,
                      heading: state.heading,
                    ),
                  ),
                ]),
            ],
          ),

          // ── Top status bar ────────────────────────────────────────────────
          Positioned(
            top: MediaQuery.of(context).padding.top + 8,
            left: 12,
            right: 12,
            child: _StatusBar(state: state, pulse: _jamPulse),
          ),

          // ── Waypoint checklist (right panel) ─────────────────────────────
          if (mission != null && mission.waypoints.isNotEmpty)
            Positioned(
              right: 8,
              top: MediaQuery.of(context).padding.top + 68,
              child: _WaypointList(waypoints: mission.waypoints),
            ),

          // ── Re-centre button ──────────────────────────────────────────────
          if (!_followAgent)
            Positioned(
              bottom: 200,
              right: 16,
              child: FloatingActionButton.small(
                heroTag: 'follow',
                backgroundColor: const Color(0xFF21262d),
                onPressed: () {
                  setState(() => _followAgent = true);
                  if (hasPosition) {
                    _mapCtrl.move(
                      LatLng(state.estimatedLat, state.estimatedLon),
                      16,
                    );
                  }
                },
                child: const Icon(Icons.my_location, color: Color(0xFF58a6ff)),
              ),
            ),

          // ── Bottom controls (jam toggle + check-in/SOS) ───────────────────
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _JamBar(state: state, pulse: _jamPulse),
                _BottomBar(state: state),
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<LatLng> _routeLatLngs(Mission? m) {
    if (m == null) return [];
    return m.waypoints.map((w) => w.latLng).toList();
  }
}

// ── Agent arrow marker ─────────────────────────────────────────────────────
class _AgentArrow extends StatelessWidget {
  final NavMode navMode;
  final double heading;
  const _AgentArrow({required this.navMode, required this.heading});

  @override
  Widget build(BuildContext context) {
    final color = switch (navMode) {
      NavMode.gpsActive     => const Color(0xFF3fb950),
      NavMode.gpsDenied     => const Color(0xFFe3b341),
      NavMode.jamSimulated  => const Color(0xFFf0883e),
      NavMode.waitingForFix => const Color(0xFF8b949e),
    };
    return Transform.rotate(
      angle: heading * 3.14159265 / 180,
      child: Container(
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 2),
          boxShadow: [
            BoxShadow(color: color.withOpacity(0.6), blurRadius: 8),
          ],
        ),
        child: const Icon(Icons.navigation, color: Colors.white, size: 18),
      ),
    );
  }
}

// ── Waypoint pin ───────────────────────────────────────────────────────────
class _WaypointPin extends StatelessWidget {
  final int index;
  final bool reached;
  final String name;
  const _WaypointPin(
      {required this.index, required this.reached, required this.name});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: name.isNotEmpty ? name : 'WP$index',
      child: Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: reached
              ? const Color(0xFF238636)
              : const Color(0xFF1f6feb),
          shape: BoxShape.circle,
          border: Border.all(color: Colors.white, width: 1.5),
        ),
        child: Center(
          child: Text('$index',
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  fontWeight: FontWeight.w800)),
        ),
      ),
    );
  }
}

// ── Top status bar ─────────────────────────────────────────────────────────
class _StatusBar extends StatelessWidget {
  final AppState state;
  final AnimationController pulse;
  const _StatusBar({required this.state, required this.pulse});

  @override
  Widget build(BuildContext context) {
    final jammed = state.simulateJam;

    // Anchor source overrides label when GPS is denied — shows the active fallback
    String modeLabel;
    Color modeColor;
    IconData modeIcon;
    final base = switch (state.navMode) {
      NavMode.waitingForFix => ('ACQUIRING', const Color(0xFF8b949e), Icons.gps_not_fixed),
      NavMode.gpsActive     => ('GPS', const Color(0xFF3fb950), Icons.gps_fixed),
      NavMode.gpsDenied     => ('INERTIAL', const Color(0xFFe3b341), Icons.explore),
      NavMode.jamSimulated  => ('JAMMED', const Color(0xFFf85149), Icons.block),
    };
    modeLabel = base.$1; modeColor = base.$2; modeIcon = base.$3;

    // When GPS is unavailable, surface the active redundancy tier
    if (state.navMode != NavMode.gpsActive && state.navMode != NavMode.waitingForFix) {
      switch (state.anchorSource) {
        case 'wifi':
          modeLabel = '${base.$1} · WIFI';
          modeColor = const Color(0xFF58a6ff);
          modeIcon = Icons.wifi;
          break;
        case 'cell':
          modeLabel = '${base.$1} · CELL';
          modeColor = const Color(0xFFa371f7);
          modeIcon = Icons.cell_tower;
          break;
        case 'ip':
          modeLabel = '${base.$1} · IP-GEO';
          modeColor = const Color(0xFFe3b341);
          modeIcon = Icons.public;
          break;
        case 'inertial':
        case 'none':
          modeLabel = '${base.$1} · INERTIAL';
          break;
      }
    }

    return AnimatedBuilder(
      animation: pulse,
      builder: (_, __) {
        final opacity = jammed ? 0.7 + 0.3 * pulse.value : 1.0;
        return Opacity(
          opacity: opacity,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xE6161b22),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: modeColor.withOpacity(0.5), width: 1.2),
            ),
            child: Row(
              children: [
                Icon(modeIcon, color: modeColor, size: 14),
                const SizedBox(width: 6),
                _pill(modeLabel, modeColor),
                const SizedBox(width: 8),
                _pill(
                  state.isOnline ? 'ONLINE' : 'OFFLINE',
                  state.isOnline
                      ? const Color(0xFF3fb950)
                      : const Color(0xFF8b949e),
                ),
                if (state.pendingCount > 0) ...[
                  const SizedBox(width: 6),
                  _pill('${state.pendingCount}↑', const Color(0xFF58a6ff)),
                ],
                const Spacer(),
                if (state.uncertaintyM < 9000)
                  Text(
                    '±${state.uncertaintyM.toStringAsFixed(0)} m',
                    style: TextStyle(
                        color: modeColor.withOpacity(0.85),
                        fontSize: 11,
                        fontWeight: FontWeight.w600),
                  ),
                const SizedBox(width: 8),
                Text(
                  state.missionCode,
                  style: const TextStyle(
                      color: Color(0xFF58a6ff),
                      fontSize: 11,
                      fontWeight: FontWeight.w700),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _pill(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withOpacity(0.15),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: color.withOpacity(0.5)),
      ),
      child: Text(text,
          style: TextStyle(
              color: color, fontSize: 10, fontWeight: FontWeight.w700)),
    );
  }
}

// ── Waypoint checklist ─────────────────────────────────────────────────────
class _WaypointList extends StatelessWidget {
  final List<Waypoint> waypoints;
  const _WaypointList({required this.waypoints});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 130,
      constraints: const BoxConstraints(maxHeight: 300),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xE6161b22),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFF30363d)),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('WAYPOINTS',
                style: TextStyle(
                    color: Color(0xFF8b949e),
                    fontSize: 9,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1)),
            const SizedBox(height: 6),
            ...waypoints.asMap().entries.map((e) {
              final i = e.key;
              final wp = e.value;
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(children: [
                  Icon(
                    wp.reached
                        ? Icons.check_circle
                        : Icons.radio_button_unchecked,
                    size: 12,
                    color: wp.reached
                        ? const Color(0xFF3fb950)
                        : const Color(0xFF58a6ff),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      wp.name.isNotEmpty ? wp.name : 'WP${i + 1}',
                      style: TextStyle(
                        color: wp.reached
                            ? const Color(0xFF3fb950)
                            : const Color(0xFFc9d1d9),
                        fontSize: 11,
                        decoration:
                            wp.reached ? TextDecoration.lineThrough : null,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ]),
              );
            }),
          ],
        ),
      ),
    );
  }
}

// ── GPS jam toggle bar ─────────────────────────────────────────────────────
class _JamBar extends StatelessWidget {
  final AppState state;
  final AnimationController pulse;
  const _JamBar({required this.state, required this.pulse});

  @override
  Widget build(BuildContext context) {
    final jammed = state.simulateJam;
    return AnimatedBuilder(
      animation: pulse,
      builder: (_, __) => Container(
        color: const Color(0xFF0d1117),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: SizedBox(
          width: double.infinity,
          height: 44,
          child: ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: jammed
                  ? const Color(0xFF3fb950)
                  : const Color(0xFFb91c1c),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
              elevation: jammed ? 0 : 4,
            ),
            icon: Icon(jammed ? Icons.gps_fixed : Icons.block, size: 18),
            label: Text(
              jammed ? 'RESTORE GPS SIGNAL' : 'SIMULATE GPS JAMMING',
              style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 12,
                  letterSpacing: 0.8),
            ),
            onPressed: () => state.toggleJam(),
          ),
        ),
      ),
    );
  }
}

// ── Bottom bar (check-in + SOS) ────────────────────────────────────────────
class _BottomBar extends StatelessWidget {
  final AppState state;
  const _BottomBar({required this.state});

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFF161b22),
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 10,
        bottom: MediaQuery.of(context).padding.bottom + 12,
      ),
      child: Row(
        children: [
          // Check-in button
          Expanded(
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF58a6ff),
                side: const BorderSide(color: Color(0xFF30363d)),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () => state.checkIn(),
              icon: const Icon(Icons.check, size: 18),
              label: const Text('CHECK IN',
                  style: TextStyle(
                      fontWeight: FontWeight.w700, fontSize: 12)),
            ),
          ),
          const SizedBox(width: 16),

          // SOS button — hold 1.5 s to prevent accidental trigger
          GestureDetector(
            onLongPress: () async {
              await state.sendSOS();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('SOS SENT — help is on the way'),
                    backgroundColor: Color(0xFFf85149),
                    duration: Duration(seconds: 4),
                  ),
                );
              }
            },
            child: Container(
              width: 90,
              height: 54,
              decoration: BoxDecoration(
                color: const Color(0xFFf85149),
                borderRadius: BorderRadius.circular(12),
                boxShadow: const [
                  BoxShadow(
                      color: Color(0x88f85149),
                      blurRadius: 12,
                      spreadRadius: 2),
                ],
              ),
              child: const Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.warning_amber_rounded,
                      color: Colors.white, size: 20),
                  Text('SOS',
                      style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w900,
                          fontSize: 13,
                          letterSpacing: 1)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
