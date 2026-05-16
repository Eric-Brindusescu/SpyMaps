import sqlite3
import json
import os
from contextlib import contextmanager
from datetime import datetime, timedelta
from typing import Optional

DB_PATH = os.path.join(os.path.dirname(__file__), "fieldmonitor.db")

SCHEMA = """
PRAGMA journal_mode=WAL;

CREATE TABLE IF NOT EXISTS missions (
    id       TEXT PRIMARY KEY,
    name     TEXT NOT NULL,
    code     TEXT UNIQUE NOT NULL,
    status   TEXT DEFAULT 'planned',
    waypoints        TEXT DEFAULT '[]',
    corridor_meters  REAL DEFAULT 100.0,
    created_at       TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
);

CREATE TABLE IF NOT EXISTS positions (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id    TEXT NOT NULL,
    agent_name  TEXT NOT NULL,
    mission_code TEXT NOT NULL,
    lat         REAL NOT NULL,
    lon         REAL NOT NULL,
    accuracy    REAL DEFAULT 0,
    heading     REAL DEFAULT 0,
    speed       REAL DEFAULT 0,
    source      TEXT DEFAULT 'gps',
    timestamp   TEXT NOT NULL,
    received_at TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
);

CREATE TABLE IF NOT EXISTS alerts (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    agent_id     TEXT NOT NULL,
    agent_name   TEXT NOT NULL,
    mission_code TEXT NOT NULL,
    alert_type   TEXT NOT NULL,
    message      TEXT NOT NULL,
    lat          REAL DEFAULT 0,
    lon          REAL DEFAULT 0,
    acknowledged INTEGER DEFAULT 0,
    timestamp    TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
);

CREATE TABLE IF NOT EXISTS waypoint_progress (
    agent_id       TEXT NOT NULL,
    mission_code   TEXT NOT NULL,
    waypoint_index INTEGER NOT NULL,
    reached_at     TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
    PRIMARY KEY (agent_id, mission_code, waypoint_index)
);

-- WiFi access points observed near a known position. Built incrementally:
-- whenever an agent has GPS, all currently visible BSSIDs are recorded with
-- the GPS fix. Later, an agent with no GPS can scan the BSSIDs in range and
-- look them up here to anchor the particle filter.
CREATE TABLE IF NOT EXISTS wifi_observations (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    bssid       TEXT NOT NULL,
    ssid        TEXT,
    lat         REAL NOT NULL,
    lon         REAL NOT NULL,
    rssi        INTEGER DEFAULT -70,
    observed_at TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
);

-- Cell tower observations (same idea, but with cell IDs).
CREATE TABLE IF NOT EXISTS cell_observations (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    cell_key    TEXT NOT NULL,
    lat         REAL NOT NULL,
    lon         REAL NOT NULL,
    observed_at TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now'))
);

CREATE INDEX IF NOT EXISTS idx_pos_mission   ON positions(mission_code);
CREATE INDEX IF NOT EXISTS idx_pos_agent     ON positions(agent_id, mission_code);
CREATE INDEX IF NOT EXISTS idx_alerts_mission ON alerts(mission_code);
CREATE INDEX IF NOT EXISTS idx_wifi_bssid    ON wifi_observations(bssid);
CREATE INDEX IF NOT EXISTS idx_cell_key      ON cell_observations(cell_key);
"""


@contextmanager
def _conn():
    c = sqlite3.connect(DB_PATH)
    c.row_factory = sqlite3.Row
    try:
        yield c
        c.commit()
    finally:
        c.close()


class Database:
    def init(self):
        with _conn() as c:
            c.executescript(SCHEMA)

    # ── Missions ──────────────────────────────────────────────────────────
    def create_mission(self, id_: str, name: str, code: str):
        with _conn() as c:
            c.execute("INSERT INTO missions (id,name,code) VALUES (?,?,?)",
                      (id_, name, code))

    def get_missions(self):
        with _conn() as c:
            return [dict(r) for r in
                    c.execute("SELECT * FROM missions ORDER BY created_at DESC")]

    def get_mission_by_code(self, code: str) -> Optional[dict]:
        with _conn() as c:
            r = c.execute("SELECT * FROM missions WHERE code=?", (code,)).fetchone()
            return dict(r) if r else None

    def update_route(self, code: str, waypoints: list, corridor_meters: float):
        with _conn() as c:
            c.execute(
                "UPDATE missions SET waypoints=?, corridor_meters=?, status='active' WHERE code=?",
                (json.dumps(waypoints), corridor_meters, code),
            )

    # ── Positions ─────────────────────────────────────────────────────────
    def insert_position(self, r: dict):
        with _conn() as c:
            c.execute(
                """INSERT INTO positions
                   (agent_id,agent_name,mission_code,lat,lon,accuracy,heading,speed,source,timestamp)
                   VALUES (?,?,?,?,?,?,?,?,?,?)""",
                (r["agent_id"], r["agent_name"], r["mission_code"],
                 r["lat"], r["lon"], r.get("accuracy", 0),
                 r.get("heading", 0), r.get("speed", 0),
                 r.get("source", "gps"), r["timestamp"]),
            )

    def get_positions(self, mission_code: str, limit: int = 500):
        with _conn() as c:
            return [dict(r) for r in c.execute(
                "SELECT * FROM positions WHERE mission_code=? ORDER BY timestamp DESC LIMIT ?",
                (mission_code, limit),
            )]

    def get_last_position(self, agent_id: str) -> Optional[dict]:
        with _conn() as c:
            r = c.execute(
                "SELECT * FROM positions WHERE agent_id=? ORDER BY timestamp DESC LIMIT 1",
                (agent_id,),
            ).fetchone()
            return dict(r) if r else None

    def get_agent_last_positions(self, mission_code: str):
        """Latest position per agent for a mission (for dashboard load)."""
        with _conn() as c:
            return [dict(r) for r in c.execute(
                """SELECT p.*
                   FROM positions p
                   INNER JOIN (
                       SELECT agent_id, MAX(timestamp) AS mt
                       FROM positions WHERE mission_code=? GROUP BY agent_id
                   ) latest ON p.agent_id=latest.agent_id AND p.timestamp=latest.mt
                   WHERE p.mission_code=?""",
                (mission_code, mission_code),
            )]

    # ── Alerts ────────────────────────────────────────────────────────────
    def insert_alert(self, r: dict):
        with _conn() as c:
            c.execute(
                """INSERT INTO alerts (agent_id,agent_name,mission_code,alert_type,message,lat,lon)
                   VALUES (?,?,?,?,?,?,?)""",
                (r["agent_id"], r["agent_name"], r["mission_code"],
                 r["alert_type"], r["message"], r.get("lat", 0), r.get("lon", 0)),
            )

    def has_recent_deviation_alert(self, agent_id: str, seconds: int = 120) -> bool:
        cutoff = (datetime.utcnow() - timedelta(seconds=seconds)).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        with _conn() as c:
            r = c.execute(
                "SELECT id FROM alerts WHERE agent_id=? AND alert_type='deviation' AND timestamp>? LIMIT 1",
                (agent_id, cutoff),
            ).fetchone()
            return r is not None

    def has_recent_inactivity_alert(self, agent_id: str, seconds: int = 300) -> bool:
        cutoff = (datetime.utcnow() - timedelta(seconds=seconds)).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        with _conn() as c:
            r = c.execute(
                "SELECT id FROM alerts WHERE agent_id=? AND alert_type='inactivity' AND timestamp>? LIMIT 1",
                (agent_id, cutoff),
            ).fetchone()
            return r is not None

    def get_alerts(self, mission_code: Optional[str] = None, unack_only: bool = False):
        sql = "SELECT * FROM alerts WHERE 1=1"
        params: list = []
        if mission_code:
            sql += " AND mission_code=?"; params.append(mission_code)
        if unack_only:
            sql += " AND acknowledged=0"
        sql += " ORDER BY timestamp DESC LIMIT 200"
        with _conn() as c:
            return [dict(r) for r in c.execute(sql, params)]

    def acknowledge_alert(self, alert_id: int):
        with _conn() as c:
            c.execute("UPDATE alerts SET acknowledged=1 WHERE id=?", (alert_id,))

    # ── Waypoint progress ─────────────────────────────────────────────────
    def get_reached_waypoints(self, agent_id: str, mission_code: str) -> set:
        with _conn() as c:
            rows = c.execute(
                "SELECT waypoint_index FROM waypoint_progress WHERE agent_id=? AND mission_code=?",
                (agent_id, mission_code),
            ).fetchall()
            return {r[0] for r in rows}

    def mark_waypoint_reached(self, agent_id: str, mission_code: str, index: int):
        with _conn() as c:
            c.execute(
                "INSERT OR IGNORE INTO waypoint_progress (agent_id,mission_code,waypoint_index) VALUES (?,?,?)",
                (agent_id, mission_code, index),
            )

    # ── WiFi observations ─────────────────────────────────────────────────
    def record_wifi(self, bssid: str, ssid: str, lat: float, lon: float, rssi: int):
        with _conn() as c:
            c.execute(
                "INSERT INTO wifi_observations (bssid,ssid,lat,lon,rssi) VALUES (?,?,?,?,?)",
                (bssid.lower(), ssid or "", lat, lon, rssi),
            )

    def lookup_wifi(self, bssids: list) -> list:
        """Return all known observations for the given BSSIDs."""
        if not bssids:
            return []
        bssids = [b.lower() for b in bssids]
        placeholders = ",".join("?" * len(bssids))
        with _conn() as c:
            return [
                dict(r)
                for r in c.execute(
                    f"SELECT bssid,lat,lon,rssi FROM wifi_observations WHERE bssid IN ({placeholders})",
                    bssids,
                )
            ]

    def wifi_stats(self) -> dict:
        with _conn() as c:
            r = c.execute(
                "SELECT COUNT(*) AS obs, COUNT(DISTINCT bssid) AS unique_bssids FROM wifi_observations"
            ).fetchone()
            return dict(r)

    # ── Cell tower observations ───────────────────────────────────────────
    def record_cell(self, cell_key: str, lat: float, lon: float):
        with _conn() as c:
            c.execute(
                "INSERT INTO cell_observations (cell_key,lat,lon) VALUES (?,?,?)",
                (cell_key, lat, lon),
            )

    def lookup_cell(self, cell_key: str) -> Optional[dict]:
        """Average position of all observations for this cell."""
        with _conn() as c:
            r = c.execute(
                "SELECT AVG(lat) AS lat, AVG(lon) AS lon, COUNT(*) AS n FROM cell_observations WHERE cell_key=?",
                (cell_key,),
            ).fetchone()
            if r and r["n"]:
                return dict(r)
            return None


db = Database()
