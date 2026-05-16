import 'dart:math';

// Sequential Monte Carlo localisation for pedestrian tracking.
//
// Each particle is one guess at where the agent actually is. When we get a
// GPS fix the particles get weighted by how well they match it and
// resampled, so the cloud tightens around the truth. When GPS is gone we
// just predict forward from step + heading, with noise on both, so the
// cloud naturally grows the longer we go without an anchor.
//
// Everything inside is in local metres relative to the first fix. Lat/lon
// only happens at the boundary - keeps the maths from going weird near the
// equator or the poles.
class ParticleFilter {
  static const _stepLength    = 0.75;
  static const _stepLengthSig = 0.12;
  static const _headingSig    = 7.0;
  static const _driftSigPerM  = 0.04;

  final int n;
  final Random _rng;

  late List<double> _px;
  late List<double> _py;
  late List<double> _pw;

  double? _oLat;
  double? _oLon;
  double? _oCosLat;

  bool get isInitialized => _oLat != null;

  // Effective sample size - cheap diagnostic, drops as the weight
  // distribution skews. Below n/2 we resample.
  double get effectiveSampleSize {
    if (!isInitialized) return 0;
    double sumSq = 0;
    for (final w in _pw) sumSq += w * w;
    return 1.0 / sumSq;
  }

  ParticleFilter({this.n = 200}) : _rng = Random();

  void initFromGps(double lat, double lon, double accuracyMetres) {
    _oLat    = lat;
    _oLon    = lon;
    _oCosLat = cos(lat * pi / 180);
    final sig = max(accuracyMetres, 3.0);
    _px = List.generate(n, (_) => _gauss(sig));
    _py = List.generate(n, (_) => _gauss(sig));
    _pw = List.filled(n, 1.0 / n);
  }

  // Push every particle forward by `stepDelta` steps in the given heading,
  // injecting Gaussian noise on both length and direction. The extra drift
  // term at the end models small biases (mostly compass error) that
  // accumulate with distance.
  void predictSteps(int stepDelta, double headingDeg) {
    if (!isInitialized || stepDelta <= 0) return;
    for (int i = 0; i < n; i++) {
      for (int s = 0; s < stepDelta; s++) {
        final h   = (headingDeg + _gauss(_headingSig)) * pi / 180;
        final len = _stepLength + _gauss(_stepLengthSig);
        _px[i] += len * sin(h);
        _py[i] += len * cos(h);
      }
      final drift = _driftSigPerM * _stepLength * stepDelta;
      _px[i] += _gauss(drift);
      _py[i] += _gauss(drift);
    }
  }

  void updateGps(double lat, double lon, double accuracyMetres) {
    if (!isInitialized) { initFromGps(lat, lon, accuracyMetres); return; }
    _updateFromFix(lat, lon, max(accuracyMetres, 4.0));
  }

  // Same machinery as updateGps but with a wider default sigma. Used for
  // WiFi/cell/IP fixes - they're coarser, so they shouldn't snap the cloud
  // as hard as a tight GPS fix would.
  void updateCellTower(double lat, double lon, double accuracyMetres) {
    if (!isInitialized) return;
    _updateFromFix(lat, lon, max(accuracyMetres, 150.0));
  }

  void _updateFromFix(double lat, double lon, double sigma) {
    final (fx, fy) = _toLocal(lat, lon);
    final inv2s2 = 1.0 / (2.0 * sigma * sigma);
    double wSum = 0.0;
    for (int i = 0; i < n; i++) {
      final dx = _px[i] - fx;
      final dy = _py[i] - fy;
      _pw[i] *= exp(-(dx * dx + dy * dy) * inv2s2);
      wSum += _pw[i];
    }
    // All weights collapsed to ~0 - the cloud lost the truth completely.
    // Easier to just reinitialize than try to recover.
    if (wSum < 1e-300) { initFromGps(lat, lon, sigma); return; }
    for (int i = 0; i < n; i++) _pw[i] /= wSum;
    if (effectiveSampleSize < n / 2) _systematicResample();
  }

  // Systematic resampling - one uniform random offset, then step through
  // the cumulative weights. Faster and lower-variance than multinomial.
  void _systematicResample() {
    final cum = List<double>.filled(n, 0.0);
    cum[0] = _pw[0];
    for (int i = 1; i < n; i++) cum[i] = cum[i - 1] + _pw[i];
    final newX = List<double>.filled(n, 0.0);
    final newY = List<double>.filled(n, 0.0);
    double u = _rng.nextDouble() / n;
    int j = 0;
    for (int i = 0; i < n; i++) {
      while (j < n - 1 && cum[j] < u) j++;
      newX[i] = _px[j];
      newY[i] = _py[j];
      u += 1.0 / n;
    }
    _px = newX; _py = newY;
    _pw = List.filled(n, 1.0 / n);
  }

  ({double lat, double lon, double uncertaintyMetres}) get estimate {
    if (!isInitialized) return (lat: 0, lon: 0, uncertaintyMetres: 9999);
    double ex = 0, ey = 0;
    for (int i = 0; i < n; i++) { ex += _pw[i] * _px[i]; ey += _pw[i] * _py[i]; }
    double variance = 0;
    for (int i = 0; i < n; i++) {
      final dx = _px[i] - ex; final dy = _py[i] - ey;
      variance += _pw[i] * (dx * dx + dy * dy);
    }
    final (lat, lon) = _fromLocal(ex, ey);
    return (lat: lat, lon: lon, uncertaintyMetres: sqrt(variance));
  }

  List<({double lat, double lon})> get particles {
    if (!isInitialized) return [];
    return List.generate(n, (i) {
      final (lat, lon) = _fromLocal(_px[i], _py[i]);
      return (lat: lat, lon: lon);
    });
  }

  // Equirectangular projection. Good enough at the scales we care about
  // (a few km from the anchor). Don't use this for cross-continent paths.
  (double x, double y) _toLocal(double lat, double lon) {
    final y = (lat - _oLat!) * 111111.0;
    final x = (lon - _oLon!) * 111111.0 * _oCosLat!;
    return (x, y);
  }

  (double lat, double lon) _fromLocal(double x, double y) {
    final lat = _oLat! + y / 111111.0;
    final lon = _oLon! + x / (111111.0 * _oCosLat!);
    return (lat, lon);
  }

  // Box-Muller. Dart doesn't ship a Gaussian RNG so we roll our own.
  double _gauss(double std) {
    final u1 = max(_rng.nextDouble(), 1e-10);
    final u2 = _rng.nextDouble();
    return std * sqrt(-2.0 * log(u1)) * cos(2.0 * pi * u2);
  }
}
