import math
from typing import List, Set


def haversine(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    """Great-circle distance in metres."""
    R = 6_371_000
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * R * math.asin(math.sqrt(a))


def _point_to_segment(lat: float, lon: float,
                      la1: float, lo1: float,
                      la2: float, lo2: float) -> float:
    """Distance in metres from (lat,lon) to segment [(la1,lo1)-(la2,lo2)]."""
    # Equirectangular projection centred on segment midpoint (fine for <50 km)
    mid_lat = math.radians((la1 + la2) / 2)
    cos_lat = math.cos(mid_lat)

    # Project everything to a local metric plane (metres)
    def to_xy(la, lo):
        return lo * cos_lat * 111_320, la * 111_320

    px, py = to_xy(lat, lon)
    ax, ay = to_xy(la1, lo1)
    bx, by = to_xy(la2, lo2)

    dx, dy = bx - ax, by - ay
    seg_sq = dx * dx + dy * dy

    if seg_sq == 0:
        return math.hypot(px - ax, py - ay)

    t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / seg_sq))
    cx, cy = ax + t * dx, ay + t * dy
    return math.hypot(px - cx, py - cy)


def min_distance_to_route(lat: float, lon: float, waypoints: List[dict]) -> float:
    """Minimum distance in metres from a point to a route polyline."""
    if not waypoints:
        return float("inf")
    if len(waypoints) == 1:
        return haversine(lat, lon, waypoints[0]["lat"], waypoints[0]["lon"])

    best = float("inf")
    for i in range(len(waypoints) - 1):
        d = _point_to_segment(
            lat, lon,
            waypoints[i]["lat"], waypoints[i]["lon"],
            waypoints[i + 1]["lat"], waypoints[i + 1]["lon"],
        )
        if d < best:
            best = d
    return best


def newly_reached_waypoints(lat: float, lon: float,
                             waypoints: List[dict],
                             already_reached: Set[int]) -> List[int]:
    """Return indices of waypoints just entered (not previously reached)."""
    result = []
    for i, wp in enumerate(waypoints):
        if i in already_reached:
            continue
        r = wp.get("radius", 30)
        if haversine(lat, lon, wp["lat"], wp["lon"]) <= r:
            result.append(i)
    return result
