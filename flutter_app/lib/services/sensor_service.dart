import 'dart:async';
import 'dart:math' as math;
import 'package:sensors_plus/sensors_plus.dart';
import 'package:pedometer/pedometer.dart';
import '../models.dart';

/// Fuses accelerometer + gyroscope + magnetometer into a tilt-compensated
/// heading and counts steps via the hardware pedometer.
///
/// Pocket-mode safe: step detection uses linear-acceleration magnitude
/// (orientation-independent). Compass uses tilt compensation via the
/// gravity vector so it works in any orientation.
class SensorService {
  // ── Low-pass filter state (gravity extraction) ──────────────────────
  double _gx = 0, _gy = 0, _gz = 9.81;
  static const double _alpha = 0.85; // gravity low-pass coefficient

  // ── Magnetometer (raw) ───────────────────────────────────────────────
  double _mx = 0, _my = 0, _mz = 0;

  // ── Gyroscope heading integration (complementary filter) ─────────────
  double _gyroHeading = 0;
  DateTime? _lastGyroTime;

  // ── Fusion heading output ─────────────────────────────────────────────
  double _heading = 0; // degrees, 0 = north, clockwise

  // ── Step detection (magnitude-based, orientation-independent) ─────────
  double _prevMag = 9.81;
  bool _stepPeak = false;
  DateTime? _lastStepTime;
  int _sessionSteps = 0;        // steps counted this session (from magnitude peaks)
  int _pedometerSteps = 0;      // hardware pedometer baseline
  int _pedometerBaseline = -1;
  int _totalSteps = 0;          // best available

  // ── Subscriptions ─────────────────────────────────────────────────────
  StreamSubscription? _accelSub;
  StreamSubscription? _gyroSub;
  StreamSubscription? _magSub;
  StreamSubscription? _pedoSub;

  // ── Output stream ─────────────────────────────────────────────────────
  final _controller = StreamController<HeadingAndSteps>.broadcast();
  Stream<HeadingAndSteps> get stream => _controller.stream;

  double get heading => _heading;
  int    get totalSteps => _totalSteps;

  void start() {
    // Accelerometer — 50 ms interval (battery-friendly)
    _accelSub = accelerometerEventStream(
      samplingPeriod: const Duration(milliseconds: 50),
    ).listen(_onAccel);

    // Gyroscope — same interval
    _gyroSub = gyroscopeEventStream(
      samplingPeriod: const Duration(milliseconds: 50),
    ).listen(_onGyro);

    // Magnetometer — 100 ms is plenty for heading
    _magSub = magnetometerEventStream(
      samplingPeriod: const Duration(milliseconds: 100),
    ).listen(_onMag);

    // Hardware pedometer — runs on DSP co-processor, negligible battery
    _pedoSub = Pedometer.stepCountStream.listen(_onPedometer);
  }

  void stop() {
    _accelSub?.cancel();
    _gyroSub?.cancel();
    _magSub?.cancel();
    _pedoSub?.cancel();
    _accelSub = _gyroSub = _magSub = _pedoSub = null;
  }

  // ── Accelerometer handler ─────────────────────────────────────────────
  void _onAccel(AccelerometerEvent e) {
    // Extract gravity via low-pass filter
    _gx = _alpha * _gx + (1 - _alpha) * e.x;
    _gy = _alpha * _gy + (1 - _alpha) * e.y;
    _gz = _alpha * _gz + (1 - _alpha) * e.z;

    // Linear acceleration (gravity removed)
    final lx = e.x - _gx;
    final ly = e.y - _gy;
    final lz = e.z - _gz;
    final mag = math.sqrt(lx * lx + ly * ly + lz * lz);

    // Step detection: look for peaks above threshold with minimum gap 250 ms
    const threshold = 2.0; // m/s²
    final now = DateTime.now();
    final gapOk = _lastStepTime == null ||
        now.difference(_lastStepTime!).inMilliseconds > 250;

    if (!_stepPeak && mag > threshold && gapOk) {
      _stepPeak = true;
    } else if (_stepPeak && mag < threshold / 2) {
      _stepPeak = false;
      _sessionSteps++;
      _lastStepTime = now;
      _publishIfChanged();
    }

    // Update tilt-compensated compass
    _updateCompass();
  }

  // ── Gyroscope handler ─────────────────────────────────────────────────
  void _onGyro(GyroscopeEvent e) {
    final now = DateTime.now();
    if (_lastGyroTime != null) {
      final dt = now.difference(_lastGyroTime!).inMicroseconds / 1e6;
      // Integrate Z-axis rotation (yaw) — e.z is rad/s
      _gyroHeading += e.z * dt * (180 / math.pi);
    }
    _lastGyroTime = now;
  }

  // ── Magnetometer handler ──────────────────────────────────────────────
  void _onMag(MagnetometerEvent e) {
    _mx = e.x;
    _my = e.y;
    _mz = e.z;
  }

  // ── Hardware pedometer (overrides session count when available) ───────
  void _onPedometer(StepCount event) {
    if (_pedometerBaseline < 0) {
      _pedometerBaseline = event.steps;
    }
    _pedometerSteps = event.steps - _pedometerBaseline;
    _totalSteps = _pedometerSteps;
    _publishIfChanged();
  }

  // ── Tilt-compensated compass ──────────────────────────────────────────
  void _updateCompass() {
    final gNorm = math.sqrt(_gx * _gx + _gy * _gy + _gz * _gz);
    if (gNorm < 0.1) return; // sensor not ready

    final ax = _gx / gNorm;
    final ay = _gy / gNorm;
    final az = _gz / gNorm;

    // Roll and pitch from gravity vector
    final roll  = math.atan2(ay, az);
    final pitch = math.atan2(-ax, math.sqrt(ay * ay + az * az));

    // Tilt-compensated magnetometer readings
    final cosR = math.cos(roll),  sinR = math.sin(roll);
    final cosP = math.cos(pitch), sinP = math.sin(pitch);

    final bx = _mx * cosP + _my * sinR * sinP + _mz * cosR * sinP;
    final by = _my * cosR - _mz * sinR;

    // Compass heading (magnetic north, 0° = north, clockwise)
    var compassHeading = math.atan2(-by, bx) * (180 / math.pi);
    if (compassHeading < 0) compassHeading += 360;

    // Complementary filter: trust gyro for fast changes, compass for drift correction
    // 2% compass per sample (at 50 ms → ~0.98^20 ≈ 66% gyro weight over 1 second)
    _heading = 0.98 * (_gyroHeading % 360 + 360) % 360 + 0.02 * compassHeading;
    if (_heading < 0) _heading += 360;
    if (_heading >= 360) _heading -= 360;

    // Re-sync gyro integration to fused heading to prevent unbounded drift
    _gyroHeading = _heading;

    if (_pedometerBaseline < 0) {
      _totalSteps = _sessionSteps;
    }

    _publishIfChanged();
  }

  DateTime? _lastPublish;
  void _publishIfChanged() {
    final now = DateTime.now();
    if (_lastPublish != null && now.difference(_lastPublish!).inMilliseconds < 200) {
      return; // rate-limit output to 5 Hz
    }
    _lastPublish = now;
    if (!_controller.isClosed) {
      _controller.add(HeadingAndSteps(_heading, _totalSteps));
    }
  }

  void dispose() {
    stop();
    _controller.close();
  }
}
