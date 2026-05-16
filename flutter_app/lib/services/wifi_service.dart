import 'dart:async';
import 'package:wifi_scan/wifi_scan.dart';

class WifiScanResult {
  final String bssid;
  final String ssid;
  final int rssi;
  WifiScanResult(this.bssid, this.ssid, this.rssi);

  Map<String, dynamic> toJson() => {
        'bssid': bssid,
        'ssid': ssid,
        'rssi': rssi,
      };
}

// Thin wrapper around wifi_scan. Android caps foreground apps at 4 scans
// per 2 minutes (since 9) so we keep ours to one every ~25s.
class WifiService {
  DateTime? _lastScan;
  static const _minInterval = Duration(seconds: 25);

  Future<List<WifiScanResult>> scan() async {
    if (_lastScan != null &&
        DateTime.now().difference(_lastScan!) < _minInterval) {
      return [];
    }

    try {
      if (await WiFiScan.instance.canStartScan() != CanStartScan.yes) return [];
      if (!await WiFiScan.instance.startScan()) return [];
      _lastScan = DateTime.now();

      // Wait for the scan to actually finish before reading results.
      await Future.delayed(const Duration(seconds: 2));

      if (await WiFiScan.instance.canGetScannedResults() != CanGetScannedResults.yes) {
        return [];
      }
      final results = await WiFiScan.instance.getScannedResults();
      return results
          .where((r) => r.bssid.isNotEmpty)
          .map((r) => WifiScanResult(r.bssid, r.ssid, r.level))
          .toList();
    } catch (_) {
      return [];
    }
  }
}
