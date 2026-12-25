# Sonnenfolger — ABB / Busch-Jaeger free@home Solar Blind & Slat Tracker

Self-hosted Proxmox VE LXC container that automatically controls free@home blinds and Raffstore slat tilt angles (*Anstellwinkel*) based on exact 3D sun incidence, house geometry drawn directly on a satellite map, live internet + local weather irradiance, seasonal rules, and an interactive **0–24h freeform curve editor**.

## Key Features

- **free@home Local API v1 (REST + WebSocket):** Auto-discovers all blinds/shutters/roof windows, automatically detects which actuators support slat tilt (`PID 36 / 290 / 292`) vs position-only (`PID 35 / 289`), detects manual wall-switch overrides, and optionally fuses readings from a local free@home Weather Station (brightness lux, wind speed/alarm, rain alarm, outdoor temperature).
- **Interactive Satellite Map & Arbitrary House Polygon:** Search by address (Google Maps Geocoding/Places with optional API key, or built-in Photon/Nominatim + Google Maps `@lat,lng` URL parser) on Google Hybrid Satellite / Satellite / Esri / OSM tiles. Draw any N-sided house outline directly on the map; outward facade normals and wall lengths are computed automatically.
- **Map-Based Blind Assignment:** Click any colored facade edge on the map to assign one or multiple blinds to that side.
- **Seasonal Rules & Slat-Only Tracking (*Anstellwinkel*):** Separate `Sommer`, `Winter`, and `Übergang` rules per facade side:
  - `fully_open` — keep open
  - `fully_closed` — close fully when sun hits the facade (e.g., peak summer heat protection)
  - `closed_slat_tracking` — keep blind lowered (`closedPosition`) and adjust only the slat angle (*Anstellwinkel*) via trigonometric cut-off shading, winter solar-gain alignment, linear tracking, or a custom curve (with configurable fallback for non-slat blinds such as roof windows)
  - `custom_24h` — follow the freely drawn 0–24h blind position and slat angle curves
- **0–24h Interactive Graph Tracker:** Drag/add/delete control points or paint freehand across `00:00–24:00` for both blind position and slat angle, switch between `linear`, `step`, and `smooth` (monotone cubic) interpolation, overlay live solar irradiance and weather icons, preview the Raffstore slat cross-section live, and scrub through a 24h simulation.
- **Live Sun, Weather & Safety Protection:** High-accuracy NOAA/Meeus solar position, 3D angle of incidence $\theta_i$ and vertical profile angle $\Omega$, live Open-Meteo (GeoSphere/ICON-D2/ECMWF) + optional GeoSphere Austria TAWES + local SysAP weather station fusion, direct Bergfex link, plus automatic wind/rain/frost safety retract.
- **Safe Defaults:** Ships with `automation.enabled = false` and `dryRun = true` so blinds never move until you finish configuring your house outline and rules.

## Deployment on Proxmox VE

Run directly on your Proxmox VE host:

```bash
# Provision a new LXC and copy SysAP credentials cleanly from matterbridge-freeathome (e.g. CT 120):
bash sonnenfolger/ct/sonnenfolger.sh \
  --non-interactive \
  --ctid 125 \
  --hostname sonnenfolger \
  --ip 192.168.50.125/24 \
  --copy-sysap-from-ct 120
```

Or run interactively with the whiptail wizard:

```bash
bash sonnenfolger/setup.sh
```

## Development & Installer Sync

```bash
npm --prefix sonnenfolger/app install
npm --prefix sonnenfolger/app run build
npm --prefix sonnenfolger/app test
python3 sonnenfolger/scripts/sync-installer.py
python3 sonnenfolger/scripts/sync-installer.py --check
```
