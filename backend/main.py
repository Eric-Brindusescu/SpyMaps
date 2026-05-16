import asyncio
import json
import math
import uuid
from datetime import datetime
from typing import Dict, List, Optional

import urllib.request
from fastapi import FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from database import db
from geo import haversine, min_distance_to_route, newly_reached_waypoints

app = FastAPI(title="Field Monitor")

app.add_middleware(
    CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"]
)

# ── In-memory agent tracking (supplemented by DB) ──────────────────────────
_agent_last_seen: Dict[str, datetime] = {}
_agent_mission: Dict[str, str] = {}
_agent_name: Dict[str, str] = {}


# ── WebSocket manager ───────────────────────────────────────────────────────
class WSManager:
    def __init__(self):
        self._managers: List[WebSocket] = []

    async def connect(self, ws: WebSocket):
        await ws.accept()
        self._managers.append(ws)

    def disconnect(self, ws: WebSocket):
        self._managers.remove(ws)

    async def broadcast(self, msg: dict):
        dead = []
        for ws in self._managers:
            try:
                await ws.send_json(msg)
            except Exception:
                dead.append(ws)
        for ws in dead:
            self._managers.remove(ws)


wsm = WSManager()


# ── Pydantic models ─────────────────────────────────────────────────────────
class MissionCreate(BaseModel):
    name: str
    code: str


class Waypoint(BaseModel):
    lat: float
    lon: float
    name: str = ""
    radius: float = 30.0


class RouteUpdate(BaseModel):
    waypoints: List[Waypoint]
    corridor_meters: float = 100.0


class PositionRecord(BaseModel):
    agent_id: str
    agent_name: str
    mission_code: str
    lat: float
    lon: float
    accuracy: float = 0
    heading: float = 0
    speed: float = 0
    source: str = "gps"
    timestamp: str


class PositionBatch(BaseModel):
    records: List[PositionRecord]


class AlertCreate(BaseModel):
    agent_id: str
    agent_name: str
    mission_code: str
    alert_type: str
    message: str
    lat: float = 0
    lon: float = 0


class WaypointReachedPayload(BaseModel):
    agent_id: str
    agent_name: str
    mission_code: str
    waypoint_index: int
    waypoint_name: str
    lat: float
    lon: float


class WifiObservation(BaseModel):
    bssid: str
    ssid: str = ""
    rssi: int = -70


class WifiObservationBatch(BaseModel):
    """Learning: agent has GPS, records all visible BSSIDs at this fix."""
    lat: float
    lon: float
    accuracy: float = 0
    observations: List[WifiObservation]


class GeolocateRequest(BaseModel):
    """Lookup: agent has no GPS, sends scan results, asks for a position."""
    wifi: List[WifiObservation] = []
    cell_key: Optional[str] = None  # e.g. "MCC-MNC-LAC-CID"


# ── Lifecycle ───────────────────────────────────────────────────────────────
@app.on_event("startup")
async def _startup():
    db.init()
    asyncio.create_task(_inactivity_loop())


async def _inactivity_loop():
    """Alert manager when an agent goes silent for >5 minutes."""
    while True:
        await asyncio.sleep(60)
        now = datetime.utcnow()
        for agent_id, last_seen in list(_agent_last_seen.items()):
            silent_s = (now - last_seen).total_seconds()
            if silent_s < 300:
                continue
            if db.has_recent_inactivity_alert(agent_id, seconds=300):
                continue
            mission_code = _agent_mission.get(agent_id)
            agent_name = _agent_name.get(agent_id, agent_id)
            last_pos = db.get_last_position(agent_id)
            if not (mission_code and last_pos):
                continue
            minutes = int(silent_s // 60)
            alert = {
                "agent_id": agent_id,
                "agent_name": agent_name,
                "mission_code": mission_code,
                "alert_type": "inactivity",
                "message": f"No update from {agent_name} for {minutes} min",
                "lat": last_pos["lat"],
                "lon": last_pos["lon"],
            }
            db.insert_alert(alert)
            await wsm.broadcast(
                {"type": "alert", **alert, "timestamp": now.isoformat()}
            )


# ── Mission endpoints ───────────────────────────────────────────────────────
@app.get("/api/missions")
def get_missions():
    return db.get_missions()


@app.post("/api/missions", status_code=201)
def create_mission(body: MissionCreate):
    mid = str(uuid.uuid4())[:8]
    db.create_mission(mid, body.name, body.code.upper())
    return {"id": mid, "name": body.name, "code": body.code.upper()}


@app.get("/api/missions/{code}")
def get_mission(code: str):
    m = db.get_mission_by_code(code.upper())
    if not m:
        raise HTTPException(404, "Mission not found")
    return m


@app.put("/api/missions/{code}/route")
async def update_route(code: str, body: RouteUpdate):
    if not db.get_mission_by_code(code.upper()):
        raise HTTPException(404)
    wps = [w.dict() for w in body.waypoints]
    db.update_route(code.upper(), wps, body.corridor_meters)
    await wsm.broadcast({"type": "route_updated", "mission_code": code.upper()})
    return {"ok": True}


@app.get("/api/missions/{code}/positions")
def get_positions(code: str, limit: int = 500):
    return db.get_positions(code.upper(), limit)


@app.get("/api/missions/{code}/agents")
def get_agents(code: str):
    return db.get_agent_last_positions(code.upper())


# ── Position endpoint ───────────────────────────────────────────────────────
@app.post("/api/positions")
async def post_positions(batch: PositionBatch):
    if not batch.records:
        return {"received": 0}

    # Load mission once for the batch
    sample = batch.records[0]
    mission = db.get_mission_by_code(sample.mission_code.upper())
    waypoints = []
    corridor = 100.0
    if mission:
        try:
            waypoints = json.loads(mission["waypoints"] or "[]")
        except Exception:
            waypoints = []
        corridor = mission.get("corridor_meters", 100.0)

    for rec in batch.records:
        db.insert_position(rec.dict())
        code = rec.mission_code.upper()

        # Update in-memory tracking
        _agent_last_seen[rec.agent_id] = datetime.utcnow()
        _agent_mission[rec.agent_id] = code
        _agent_name[rec.agent_id] = rec.agent_name

        # Broadcast position to dashboard
        await wsm.broadcast({
            "type": "position",
            "agent_id": rec.agent_id,
            "agent_name": rec.agent_name,
            "mission_code": code,
            "lat": rec.lat,
            "lon": rec.lon,
            "heading": rec.heading,
            "speed": rec.speed,
            "source": rec.source,
            "accuracy": rec.accuracy,
            "timestamp": rec.timestamp,
        })

        if not waypoints:
            continue

        # Server-side deviation check
        dist = min_distance_to_route(rec.lat, rec.lon, waypoints)
        if dist > corridor and not db.has_recent_deviation_alert(rec.agent_id, 120):
            alert = {
                "agent_id": rec.agent_id,
                "agent_name": rec.agent_name,
                "mission_code": code,
                "alert_type": "deviation",
                "message": f"{rec.agent_name} is {int(dist)} m off route",
                "lat": rec.lat,
                "lon": rec.lon,
            }
            db.insert_alert(alert)
            await wsm.broadcast(
                {"type": "alert", **alert, "timestamp": datetime.utcnow().isoformat()}
            )

        # Server-side waypoint arrival check
        reached_so_far = db.get_reached_waypoints(rec.agent_id, code)
        for idx in newly_reached_waypoints(rec.lat, rec.lon, waypoints, reached_so_far):
            db.mark_waypoint_reached(rec.agent_id, code, idx)
            wp_name = waypoints[idx].get("name") or f"WP{idx + 1}"
            event = {
                "type": "waypoint_reached",
                "agent_id": rec.agent_id,
                "agent_name": rec.agent_name,
                "mission_code": code,
                "waypoint_index": idx,
                "waypoint_name": wp_name,
                "lat": rec.lat,
                "lon": rec.lon,
                "timestamp": datetime.utcnow().isoformat(),
            }
            await wsm.broadcast(event)
            db.insert_alert({
                "agent_id": rec.agent_id,
                "agent_name": rec.agent_name,
                "mission_code": code,
                "alert_type": "waypoint",
                "message": f"{rec.agent_name} reached {wp_name}",
                "lat": rec.lat,
                "lon": rec.lon,
            })

    return {"received": len(batch.records)}


# ── Redundancy: WiFi & cell geolocation ─────────────────────────────────────
#
# Tiered fallback when GPS is denied:
#   1. WiFi BSSID lookup       (~25-50 m)
#   2. Cell-tower ID lookup    (~150-500 m)
#   3. IP-based geolocation    (~10 km — city level, used as last resort)
#
# All three return through the same POST /api/geolocate endpoint with a
# `source` field so the agent can weight the result correctly when feeding
# it into the particle filter (sigma scales with declared accuracy).

# RSSI → distance heuristic (free-space path loss approximation)
# Closer signals dominate the weighted average.
def _rssi_weight(rssi: int) -> float:
    # -50 dBm (very close) → weight ~1.0, -90 dBm (far) → weight ~0.01
    return max(0.01, 10 ** ((rssi + 50) / 20.0))


@app.post("/api/observations/wifi")
def record_wifi_observations(batch: WifiObservationBatch):
    """Agent has GPS and is reporting visible WiFi BSSIDs to grow the DB."""
    if batch.accuracy > 50:
        # Bad GPS — don't pollute the DB with noisy training data
        return {"recorded": 0, "skipped_reason": "low_gps_accuracy"}
    n = 0
    for obs in batch.observations:
        if not obs.bssid:
            continue
        db.record_wifi(obs.bssid, obs.ssid, batch.lat, batch.lon, obs.rssi)
        n += 1
    return {"recorded": n, "wifi_db_stats": db.wifi_stats()}


def _ip_geolocate(ip: str) -> Optional[dict]:
    """Free IP-to-location lookup. Coarse (city-level) but works as final fallback."""
    if ip.startswith(("127.", "192.168.", "10.", "172.")):
        return None  # private — can't geolocate
    try:
        with urllib.request.urlopen(f"http://ip-api.com/json/{ip}", timeout=3) as r:
            j = json.loads(r.read().decode())
            if j.get("status") == "success":
                return {
                    "lat": j["lat"],
                    "lon": j["lon"],
                    "accuracy": 10000.0,  # ~10 km
                    "source": "ip",
                    "detail": f"{j.get('city','?')}, {j.get('country','?')}",
                }
    except Exception:
        pass
    return None


@app.post("/api/geolocate")
async def geolocate(req: GeolocateRequest, request: Request):
    """Resolve position from non-GPS sources. Returns the best available estimate."""

    # ── Tier 1: WiFi BSSID lookup ─────────────────────────────────────────
    if req.wifi:
        bssids = [w.bssid for w in req.wifi if w.bssid]
        rssi_by_bssid = {w.bssid.lower(): w.rssi for w in req.wifi}
        hits = db.lookup_wifi(bssids)
        if hits:
            # Weighted average of known positions, weighted by RSSI of the
            # current observation (closer APs dominate).
            sum_w = sum_lat = sum_lon = 0.0
            for h in hits:
                w = _rssi_weight(rssi_by_bssid.get(h["bssid"], -70))
                sum_w += w
                sum_lat += w * h["lat"]
                sum_lon += w * h["lon"]
            if sum_w > 0:
                lat = sum_lat / sum_w
                lon = sum_lon / sum_w
                # Accuracy heuristic: more matches = tighter fix
                unique = len({h["bssid"] for h in hits})
                accuracy = max(15.0, 60.0 - 5 * unique)
                return {
                    "lat": lat, "lon": lon, "accuracy": accuracy,
                    "source": "wifi", "matches": unique,
                }

    # ── Tier 2: Cell tower lookup ─────────────────────────────────────────
    if req.cell_key:
        cell = db.lookup_cell(req.cell_key)
        if cell:
            return {
                "lat": cell["lat"], "lon": cell["lon"],
                "accuracy": 300.0, "source": "cell",
                "observations": cell["n"],
            }

    # ── Tier 3: IP-based geolocation (LTE/mobile data carrier IP) ─────────
    client_ip = request.headers.get("x-forwarded-for", request.client.host).split(",")[0].strip()
    ip_fix = _ip_geolocate(client_ip)
    if ip_fix:
        return ip_fix

    raise HTTPException(404, "No location source available")


# ── Alert endpoints ─────────────────────────────────────────────────────────
@app.post("/api/alerts", status_code=201)
async def create_alert(body: AlertCreate):
    r = body.dict()
    db.insert_alert(r)
    await wsm.broadcast(
        {"type": "alert", **r, "timestamp": datetime.utcnow().isoformat()}
    )
    # Update tracking so inactivity timer resets on SOS
    _agent_last_seen[body.agent_id] = datetime.utcnow()
    _agent_mission[body.agent_id] = body.mission_code.upper()
    _agent_name[body.agent_id] = body.agent_name
    return {"ok": True}


@app.get("/api/alerts")
def get_alerts(
    mission_code: Optional[str] = None, unack_only: bool = False
):
    return db.get_alerts(
        mission_code.upper() if mission_code else None, unack_only
    )


@app.post("/api/alerts/{alert_id}/acknowledge")
def ack_alert(alert_id: int):
    db.acknowledge_alert(alert_id)
    return {"ok": True}


# ── WebSocket ───────────────────────────────────────────────────────────────
@app.websocket("/ws/manager")
async def manager_ws(ws: WebSocket):
    await wsm.connect(ws)
    try:
        while True:
            await ws.receive_text()  # keep-alive ping frames
    except WebSocketDisconnect:
        wsm.disconnect(ws)


# ── Static dashboard ────────────────────────────────────────────────────────
import os
_dashboard = os.path.join(os.path.dirname(__file__), "..", "dashboard")
if os.path.isdir(_dashboard):
    app.mount("/", StaticFiles(directory=_dashboard, html=True), name="ui")
