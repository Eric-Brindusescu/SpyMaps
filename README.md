# SpyMaps

Field team monitoring app with GPS-denied positioning. Built at HackTM 2026 for the NATO "Signal in the Noise" track.

When GPS is jammed (or just gone — basements, indoors, under a bridge) the agent app falls through a tiered set of backups: WiFi BSSID lookup → cell tower → IP geolocation → pure inertial dead reckoning. All of them feed into a particle filter so the position keeps moving smoothly and the uncertainty ring reflects how good the latest fix actually was.

## Layout

```
backend/      FastAPI + SQLite, REST + WebSocket
dashboard/    single-page Leaflet UI for the commander
flutter_app/  Android agent app
```

## Run it

Backend:
```
cd backend
./start.bat
```

Dashboard at `http://localhost:8000`.

Agent app, phone connected with USB debugging on:
```
cd flutter_app
flutter run
```

The phone needs to reach the backend over the network. If you're testing across WiFi/mobile networks, the easiest thing is a cloudflared tunnel (`cloudflared tunnel --url http://localhost:8000`) and pointing the agent app at the resulting `*.trycloudflare.com` URL.

## How it works

GPS is the obvious primary. The interesting bit is what happens when it stops.

**WiFi triangulation.** When agents walk an area with GPS, the phone uploads visible BSSIDs every 30 seconds tagged with the GPS fix. Backend builds a learned BSSID → location table. When GPS later goes away, scanning WiFi and asking the backend resolves a position from the learned data, weighted by RSSI. ~15–40 m accuracy.

**Cell tower fallback.** Same self-learning idea, scaffolding is in place. Reading the actual serving cell ID on Android needs a small Kotlin platform channel that we didn't have time to write.

**IP geolocation.** Last resort. `ip-api.com`, city-level (~10 km). Better than nothing, much worse than anything else.

**Inertial.** Step counter × tilt-compensated compass heading, feeding a 200-particle filter. Drifts roughly 5% of distance travelled, but bridges short outages cleanly.

Every source declares an accuracy alongside its fix. The particle filter weights it as a Gaussian — a tight 4 m GPS fix snaps the cloud, a 10 km IP fix barely nudges it. The "anchor" tier is shown live in the agent app status bar (`GPS`, `JAMMED · WIFI`, `JAMMED · CELL`, `JAMMED · INERTIAL`) and as the colour of the uncertainty ring on the dashboard.

The agent app is offline-first. Positions and alerts both go to local SQLite before they ever touch the network. A `connectivity_plus` listener triggers a burst sync the moment the radio comes back, draining the queue in 50-record batches instead of waiting for the next 30 s tick. The mission/route is cached too, so an agent who lost data after deployment still sees their route.

## Tech

Flutter 3, `geolocator`, `sensors_plus`, `pedometer`, `wifi_scan`, `flutter_map`, `provider`, `sqflite`, `connectivity_plus`, `permission_handler`. Backend is Python 3 + FastAPI + SQLite (WAL). Dashboard is plain JS + Leaflet, served as static files by the same uvicorn process.

## Sensor fusion notes

Compass uses a complementary filter: 98% gyroscope (fast, drifts) + 2% magnetometer (slow, absolute). Magnetometer readings get tilt-compensated using the gravity vector extracted from a low-pass on the accelerometer, so heading still works with the phone in your pocket.

Step detection runs off the hardware pedometer when available (DSP co-processor, basically free in battery terms) with a software fallback that watches linear-acceleration magnitude with a threshold + minimum-gap debouncer.

## Status

Hackathon prototype. Cleartext HTTP, no auth, single org. Don't deploy this in the field.

## License

MIT. See LICENSE.
