// Interactive Satellite Map + Arbitrary House Polygon Editor & Side Picker (Leaflet)

const TILE_LAYERS = {
  google_hybrid: {
    url: 'https://mt1.google.com/vt/lyrs=y&x={x}&y={y}&z={z}',
    options: { maxZoom: 22, maxNativeZoom: 20, attribution: '© Google Maps' },
  },
  google_sat: {
    url: 'https://mt1.google.com/vt/lyrs=s&x={x}&y={y}&z={z}',
    options: { maxZoom: 22, maxNativeZoom: 20, attribution: '© Google Maps' },
  },
  esri_sat: {
    url: 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}',
    options: { maxZoom: 21, maxNativeZoom: 19, attribution: '© Esri World Imagery' },
  },
  osm: {
    url: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    options: { maxZoom: 21, maxNativeZoom: 19, attribution: '© OpenStreetMap' },
  },
};

const SIDE_COLORS = ['#38bdf8', '#f59e0b', '#22c55e', '#a78bfa', '#f43f5e', '#14b8a6', '#fb923c', '#ec4899'];
const DEG = Math.PI / 180;
const RAD = 180 / Math.PI;

function normalizeDeg(d) {
  return ((d % 360) + 360) % 360;
}

function azimuthToCompass(deg) {
  const dirs = ['N', 'NNO', 'NO', 'ONO', 'O', 'OSO', 'SO', 'SSO', 'S', 'SSW', 'SW', 'WSW', 'W', 'WNW', 'NW', 'NNW'];
  return dirs[Math.round(normalizeDeg(deg) / 22.5) % 16];
}

function computeClientEdges(polygon) {
  if (!polygon || polygon.length < 3) return [];
  const refLat = polygon.reduce((s, p) => s + p.lat, 0) / polygon.length;
  const refLng = polygon.reduce((s, p) => s + p.lng, 0) / polygon.length;
  const mLat = 111320;
  const mLng = 111320 * Math.cos(refLat * DEG);
  const enu = polygon.map((p) => ({ x: (p.lng - refLng) * mLng, y: (p.lat - refLat) * mLat }));
  let area2 = 0;
  for (let i = 0; i < enu.length; i++) {
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    area2 += a.x * b.y - b.x * a.y;
  }
  const isCcw = area2 >= 0;

  return polygon.map((aGeo, i) => {
    const bGeo = polygon[(i + 1) % polygon.length];
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const lengthMeters = Math.hypot(dx, dy);
    const bearing = normalizeDeg(Math.atan2(dx, dy) * RAD);
    const outwardAz = normalizeDeg(bearing + (isCcw ? 90 : -90));
    const midLat = (aGeo.lat + bGeo.lat) / 2;
    const midLng = (aGeo.lng + bGeo.lng) / 2;
    return { edgeIndex: i, aGeo, bGeo, midLat, midLng, lengthMeters, outwardAz, compass: azimuthToCompass(outwardAz) };
  });
}

function offsetLatLngMeters(lat, lng, azimuthDeg, meters) {
  const rad = azimuthDeg * DEG;
  const dNorth = Math.cos(rad) * meters;
  const dEast = Math.sin(rad) * meters;
  return [lat + dNorth / 111320, lng + dEast / (111320 * Math.cos(lat * DEG))];
}

export function createHouseMapController({ onSelectSide, onPolygonChanged, toast }) {
  let map = null;
  let currentTile = null;
  let overlayGroup = null;
  let drawing = false;
  let draftPolygon = []; // [{ lat, lng }]
  let savedSides = [];
  let selectedSideId = null;
  let initialized = false;

  function ensureInit(lat, lng, zoom) {
    if (initialized || !window.L) return;
    const el = document.getElementById('house-map');
    if (!el) return;

    map = window.L.map(el, {
      center: [lat || 48.2082, lng || 16.3738],
      zoom: zoom || 19,
      maxZoom: 22,
      zoomControl: true,
    });
    setLayer('google_hybrid');
    overlayGroup = window.L.layerGroup().addTo(map);

    map.on('click', (e) => {
      if (!drawing) return;
      draftPolygon.push({ lat: Number(e.latlng.lat.toFixed(7)), lng: Number(e.latlng.lng.toFixed(7)) });
      renderOverlays();
      onPolygonChanged?.(draftPolygon, true);
    });

    initialized = true;
  }

  function setLayer(layerId) {
    if (!map || !window.L) return;
    const def = TILE_LAYERS[layerId] || TILE_LAYERS.google_hybrid;
    if (currentTile) map.removeLayer(currentTile);
    currentTile = window.L.tileLayer(def.url, def.options).addTo(map);
  }

  function invalidate() {
    if (map) {
      setTimeout(() => map.invalidateSize(), 60);
    }
  }

  function flyTo(lat, lng, zoom = 20) {
    ensureInit(lat, lng, zoom);
    if (map) map.setView([lat, lng], zoom);
  }

  function syncData({ location, polygon, sides, activeSideId }) {
    ensureInit(location?.lat, location?.lng, location?.mapZoom || 19);
    savedSides = sides || [];
    selectedSideId = activeSideId || (savedSides[0]?.id ?? null);
    if (!drawing) {
      draftPolygon = (polygon || []).map((p) => ({ lat: p.lat, lng: p.lng }));
    }
    renderOverlays();
  }

  function startDrawing() {
    drawing = true;
    draftPolygon = [];
    renderOverlays();
    toast('Klicke jede Ecke deines Hauses auf der Karte an — dann "Umriss fertigstellen".', 'info');
  }

  function finishDrawing() {
    if (draftPolygon.length < 3) {
      toast('Mindestens 3 Eckpunkte für einen Haus-Umriss erforderlich.', 'err');
      return false;
    }
    drawing = false;
    renderOverlays();
    onPolygonChanged?.(draftPolygon, false);
    return true;
  }

  function undoPoint() {
    if (draftPolygon.length > 0) {
      draftPolygon.pop();
      renderOverlays();
      onPolygonChanged?.(draftPolygon, drawing);
    }
  }

  function clearPolygon() {
    drawing = false;
    draftPolygon = [];
    renderOverlays();
    onPolygonChanged?.(draftPolygon, false);
  }

  function getPolygon() {
    return draftPolygon.map((p) => ({ lat: p.lat, lng: p.lng }));
  }

  function isDrawing() {
    return drawing;
  }

  function setSelectedSide(sideId) {
    selectedSideId = sideId;
    renderOverlays();
  }

  function setSides(sides, activeSideId) {
    savedSides = sides || [];
    if (activeSideId !== undefined) selectedSideId = activeSideId;
    renderOverlays();
  }

  function renderOverlays() {
    if (!map || !overlayGroup || !window.L) return;
    overlayGroup.clearLayers();
    const L = window.L;

    if (draftPolygon.length === 0) return;

    // Filled house footprint polygon
    if (draftPolygon.length >= 3) {
      L.polygon(
        draftPolygon.map((p) => [p.lat, p.lng]),
        {
          color: 'rgba(255,255,255,0.25)',
          weight: 1,
          fillColor: '#f59e0b',
          fillOpacity: drawing ? 0.16 : 0.14,
          interactive: false,
        },
      ).addTo(overlayGroup);
    } else if (draftPolygon.length === 2) {
      L.polyline(
        draftPolygon.map((p) => [p.lat, p.lng]),
        { color: '#f59e0b', weight: 3, dashArray: '6 4' },
      ).addTo(overlayGroup);
    }

    // Draw individual clickable colored facade edges + outward normal arrows
    if (draftPolygon.length >= 3) {
      const edges = computeClientEdges(draftPolygon);
      edges.forEach((edge, idx) => {
        const side = savedSides[idx];
        const color = side?.color || SIDE_COLORS[idx % SIDE_COLORS.length];
        const sideId = side?.id || `side_${idx + 1}`;
        const isSel = !drawing && sideId === selectedSideId;
        const effAz = side?.invertNormal ? normalizeDeg(edge.outwardAz + 180) : edge.outwardAz;
        const blindCount = side?.blindKeys?.length || 0;

        // Thick clickable edge segment (+ wide invisible hit target for easy selection)
        const line = L.polyline(
          [
            [edge.aGeo.lat, edge.aGeo.lng],
            [edge.bGeo.lat, edge.bGeo.lng],
          ],
          {
            color,
            weight: isSel ? 7 : 4.5,
            opacity: isSel ? 1 : 0.88,
          },
        ).addTo(overlayGroup);

        if (!drawing && side) {
          const hitLine = L.polyline(
            [
              [edge.aGeo.lat, edge.aGeo.lng],
              [edge.bGeo.lat, edge.bGeo.lng],
            ],
            { color, weight: 18, opacity: 0 },
          ).addTo(overlayGroup);
          const handleClick = (ev) => {
            L.DomEvent.stopPropagation(ev);
            selectedSideId = side.id;
            renderOverlays();
            onSelectSide?.(side.id);
          };
          line.on('click', handleClick);
          hitLine.on('click', handleClick);
        }

        // Outward normal arrow showing direction the windows/blinds face
        const arrowLen = Math.max(2.2, Math.min(5.5, edge.lengthMeters * 0.35));
        const tip = offsetLatLngMeters(edge.midLat, edge.midLng, effAz, arrowLen);
        L.polyline(
          [
            [edge.midLat, edge.midLng],
            tip,
          ],
          { color, weight: isSel ? 3 : 2, dashArray: '4 3', interactive: false },
        ).addTo(overlayGroup);

        // Arrowhead marker & clickable pill badge
        const labelPos = offsetLatLngMeters(edge.midLat, edge.midLng, effAz, arrowLen + 1.1);
        const labelText = `${idx + 1}. ${azimuthToCompass(effAz)} ${Math.round(effAz)}°${blindCount ? ` · ${blindCount}🪟` : ''}`;
        const icon = L.divIcon({
          className: '',
          html: `<div class="side-edge-label ${isSel ? 'is-selected' : ''}" style="border-color:${color}">${labelText}</div>`,
          iconSize: [0, 0],
          iconAnchor: [42, 12],
        });
        const badgeMarker = L.marker(labelPos, { icon, interactive: !drawing && Boolean(side) }).addTo(overlayGroup);
        if (!drawing && side) {
          badgeMarker.on('click', (ev) => {
            L.DomEvent.stopPropagation(ev);
            selectedSideId = side.id;
            renderOverlays();
            onSelectSide?.(side.id);
          });
        }

        // Midpoint "+" handle to insert an extra corner for arbitrary shapes (L-shape, bay windows)
        if (!drawing) {
          const midIcon = L.divIcon({
            className: '',
            html: `<div style="width:14px;height:14px;border-radius:50%;background:rgba(15,23,42,0.85);border:1.5px solid ${color};color:#fff;font-size:10px;line-height:11px;text-align:center;cursor:copy" title="Ecke auf dieser Seite einfügen">+</div>`,
            iconSize: [14, 14],
            iconAnchor: [7, 7],
          });
          const midMarker = L.marker([edge.midLat, edge.midLng], { icon: midIcon }).addTo(overlayGroup);
          midMarker.on('click', (ev) => {
            L.DomEvent.stopPropagation(ev);
            draftPolygon.splice(idx + 1, 0, {
              lat: Number(edge.midLat.toFixed(7)),
              lng: Number(edge.midLng.toFixed(7)),
            });
            renderOverlays();
            onPolygonChanged?.(draftPolygon, false);
            toast('Neuer Eckpunkt eingefügt — ziehe ihn an die gewünschte Stelle und klicke "Umriss speichern".', 'info');
          });
        }
      });
    }

    // Draggable vertex corner handles
    draftPolygon.forEach((pt, idx) => {
      const vIcon = L.divIcon({
        className: '',
        html: `<div style="width:16px;height:16px;border-radius:50%;background:#f59e0b;border:2.5px solid #fff;box-shadow:0 2px 6px rgba(0,0,0,0.5);cursor:move" title="Ecke ${idx + 1} ziehen (Rechtsklick = löschen)"></div>`,
        iconSize: [16, 16],
        iconAnchor: [8, 8],
      });
      const marker = L.marker([pt.lat, pt.lng], { icon: vIcon, draggable: true }).addTo(overlayGroup);
      marker.on('drag', (ev) => {
        const ll = ev.target.getLatLng();
        draftPolygon[idx] = { lat: Number(ll.lat.toFixed(7)), lng: Number(ll.lng.toFixed(7)) };
      });
      marker.on('dragend', (ev) => {
        const ll = ev.target.getLatLng();
        draftPolygon[idx] = { lat: Number(ll.lat.toFixed(7)), lng: Number(ll.lng.toFixed(7)) };
        renderOverlays();
        onPolygonChanged?.(draftPolygon, drawing);
      });
      marker.on('contextmenu', (ev) => {
        L.DomEvent.stopPropagation(ev);
        if (draftPolygon.length <= 3) {
          toast('Ein Haus-Umriss benötigt mindestens 3 Eckpunkte.', 'err');
          return;
        }
        draftPolygon.splice(idx, 1);
        renderOverlays();
        onPolygonChanged?.(draftPolygon, drawing);
      });
    });
  }

  return {
    ensureInit,
    setLayer,
    invalidate,
    flyTo,
    syncData,
    startDrawing,
    finishDrawing,
    undoPoint,
    clearPolygon,
    getPolygon,
    isDrawing,
    setSelectedSide,
    setSides,
  };
}
