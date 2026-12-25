// Interactive 2D & 3D Multilayer Architectural Floorplan + Multipage 2D CAD Uploader
// Renders either the built-in blueprint or any uploaded multipage 2D CAD (.dxf / .svg / .json) from /api/floorplan.

const STORAGE_KEY_PREFS = 'fah-floorplan-prefs-v2';

const ROOM_NAME_ALIASES = {
  living_room: ['living room', 'wohnzimmer', 'wohnraum', 'lounge'],
  kitchen: ['kitchen', 'küche', 'kueche'],
  hallway: ['hallway', 'vorraum', 'gang', 'flur', 'corridor'],
  bathroom: ['bathroom', 'bad', 'badezimmer', 'wc'],
  bedroom: ['bedroom', 'schlafzimmer'],
  office: ['office', 'arbeitszimmer', 'büro', 'buero', 'study'],
  landing: ['landing', 'stiegenaufgang', 'treppenhaus', 'galerie'],
};

function loadStoredPrefs(fallback) {
  try {
    const raw = localStorage.getItem(STORAGE_KEY_PREFS);
    if (!raw) return { ...fallback };
    return { ...fallback, ...JSON.parse(raw) };
  } catch {
    return { ...fallback };
  }
}

function pointsToSvgString(pts) {
  if (!Array.isArray(pts)) return String(pts || '');
  return pts.map((p) => `${p[0]},${p[1]}`).join(' ');
}

export function createFloorplanController(deps) {
  const {
    state,
    api,
    toast,
    escapeHtml,
    isDeviceActive,
    buildDeviceClusters,
    buildDeviceControlsHtml,
    buildClusterSummaryControlsHtml,
    openDeviceModal,
    TYPE_ICONS,
    TYPE_LABELS,
  } = deps;

  const fp = {
    doc: null,
    hasCustom: false,
    prefs: loadStoredPrefs({
      viewMode: '2d', // '2d' | '3d'
      activeFloor: 'all', // 'all' | floor.id
      showDimensions: true,
      showOffPins: true,
      rotX: 54,
      rotZ: -32,
      layerSpread: 135,
    }),
    selectedSlotId: null, // room.id or '__active__'
    dragging: false,
    dragStartX: 0,
    dragStartY: 0,
    dragOriginRotZ: -32,
    dragOriginRotX: 54,
    slotData: new Map(),
    unmappedClusters: [],
    activeClustersAll: [],
    clustersById: new Map(),
    // CAD Upload Modal draft state
    uploadFiles: [], // [{ name, content }]
    draftDoc: null,
    draftDiag: null,
  };

  function savePrefs() {
    try {
      localStorage.setItem(STORAGE_KEY_PREFS, JSON.stringify(fp.prefs));
    } catch {}
  }

  function getFloors() {
    return fp.doc?.floors || [];
  }

  function getAllSlots() {
    return getFloors().flatMap((f) => (f.rooms || []).map((r) => ({ ...r, floorId: f.id, floorName: f.name })));
  }

  function getSlotRoomName(slot) {
    if (!slot) return '';
    return fp.doc?.roomBindings?.[slot.id] || slot.defaultRoom || slot.archLabel || slot.id;
  }

  function getSvgViewBox(doc = fp.doc) {
    if (!doc || !doc.bounds) return '-88 -54 976 700';
    const b = doc.bounds;
    const w = Math.max(200, (b.maxX - b.minX) || b.widthCm || 800);
    const h = Math.max(200, (b.maxY - b.minY) || b.heightCm || 600);
    const padX = Math.max(66, Math.round(w * 0.11));
    const padTop = Math.max(54, Math.round(h * 0.06));
    const padBot = Math.max(46, Math.round(h * 0.05));
    return `${Math.round(b.minX - padX)} ${Math.round(b.minY - padTop)} ${Math.round(w + padX * 2)} ${Math.round(h + padTop + padBot)}`;
  }

  function isSwitchableType(t) {
    return ['light', 'dimmable_light', 'outlet', 'switch', 'pump', 'fan'].includes(t);
  }

  function isLightType(t) {
    return t === 'light' || t === 'dimmable_light';
  }

  function clusterPrimaryActive(cluster) {
    if (cluster.hasParentGroup && cluster.primary.effectiveType !== 'excluded') {
      return isDeviceActive(cluster.primary);
    }
    return cluster.members.some((m) => m.effectiveType !== 'excluded' && isDeviceActive(m));
  }

  function clusterBrightness(cluster) {
    const dev = cluster.primary;
    const s = dev.state || {};
    if (!clusterPrimaryActive(cluster)) return 0;
    if (dev.effectiveType === 'dimmable_light') {
      return s.brightness !== undefined && s.brightness > 0 ? s.brightness : 100;
    }
    return 100;
  }

  function getClusterCategory(cluster) {
    const t = cluster.primary.effectiveType;
    if (isLightType(t)) return 'light';
    if (['outlet', 'switch', 'pump', 'fan'].includes(t)) return 'power';
    if (t === 'window_covering') return 'blind';
    if (t === 'thermostat') return 'climate';
    return 'sensor';
  }

  function setFloorplanPayload(payload) {
    if (!payload || !payload.floorplan) return;
    fp.doc = payload.floorplan;
    fp.hasCustom = Boolean(payload.hasCustom);

    const floors = getFloors();
    const validFloorIds = new Set(floors.map((f) => f.id));
    if (fp.prefs.activeFloor !== 'all' && !validFloorIds.has(fp.prefs.activeFloor)) {
      fp.prefs.activeFloor = 'all';
    }

    const slots = getAllSlots();
    const validSlotIds = new Set(slots.map((s) => s.id));
    if (fp.selectedSlotId !== '__active__' && (!fp.selectedSlotId || !validSlotIds.has(fp.selectedSlotId))) {
      const preferred = slots.find((s) => s.id === 'living_room') || slots[0];
      fp.selectedSlotId = preferred ? preferred.id : '__active__';
    }
    render();
  }

  async function loadFloorplan() {
    const payload = await api('/api/floorplan');
    setFloorplanPayload(payload);
  }

  function computeRoomData() {
    fp.slotData.clear();
    fp.unmappedClusters = [];
    fp.activeClustersAll = [];
    fp.clustersById.clear();

    const slots = getAllSlots();
    const visibleDevices = state.devices.filter(
      (d) => d.effectiveType !== 'excluded' && !(d.category === 'non_actuator' && d.effectiveType === 'excluded'),
    );
    const clusters = buildDeviceClusters(visibleDevices, true);

    for (const c of clusters) {
      fp.clustersById.set(c.id, c);
    }

    const exactLookup = new Map();
    const aliasLookup = new Map();

    for (const slot of slots) {
      const boundName = getSlotRoomName(slot).trim();
      const boundLow = boundName.toLowerCase();
      if (boundLow && !exactLookup.has(boundLow)) exactLookup.set(boundLow, slot.id);

      for (const aliases of Object.values(ROOM_NAME_ALIASES)) {
        if (aliases.includes(boundLow)) {
          for (const a of aliases) {
            if (!aliasLookup.has(a)) aliasLookup.set(a, slot.id);
          }
        }
      }

      fp.slotData.set(slot.id, {
        slot,
        roomName: boundName,
        clusters: [],
        activeSwitchables: [],
        inactiveSwitchables: [],
        blinds: [],
        thermostats: [],
        sensors: [],
        activeLightCount: 0,
        activePowerCount: 0,
        maxLightBrightness: 0,
        measuredTemp: null,
        targetTemp: null,
        heatingOn: false,
      });
    }

    const matchSlotForCluster = (cluster) => {
      const rNorm = (cluster.room || '').trim().toLowerCase();
      if (rNorm && exactLookup.has(rNorm)) return exactLookup.get(rNorm);
      if (rNorm && aliasLookup.has(rNorm)) return aliasLookup.get(rNorm);

      if (!rNorm) {
        const titleNorm = (cluster.title || '').trim().toLowerCase();
        if (exactLookup.has(titleNorm)) return exactLookup.get(titleNorm);
        if (aliasLookup.has(titleNorm)) return aliasLookup.get(titleNorm);

        const fNorm = (cluster.primary.floorName || '').trim().toLowerCase();
        const matchingFloor = getFloors().find((f) => f.name.toLowerCase() === fNorm && f.rooms.length === 1);
        if (matchingFloor) return matchingFloor.rooms[0].id;
      }
      return null;
    };

    for (const cluster of clusters) {
      const slotId = matchSlotForCluster(cluster);
      const cat = getClusterCategory(cluster);
      const active =
        cat === 'light' || cat === 'power'
          ? clusterPrimaryActive(cluster)
          : cat === 'sensor' && cluster.members.some((m) => isDeviceActive(m));

      if ((cat === 'light' || cat === 'power') && active) {
        fp.activeClustersAll.push({ cluster, slotId });
      }

      if (!slotId || !fp.slotData.has(slotId)) {
        fp.unmappedClusters.push(cluster);
        continue;
      }

      const bucket = fp.slotData.get(slotId);
      bucket.clusters.push(cluster);

      if (cat === 'light' || cat === 'power') {
        if (active) {
          bucket.activeSwitchables.push(cluster);
          if (cat === 'light') {
            bucket.activeLightCount += 1;
            bucket.maxLightBrightness = Math.max(bucket.maxLightBrightness, clusterBrightness(cluster));
          } else {
            bucket.activePowerCount += 1;
          }
        } else {
          bucket.inactiveSwitchables.push(cluster);
        }
      } else if (cat === 'blind') {
        bucket.blinds.push(cluster);
      } else if (cat === 'climate') {
        bucket.thermostats.push(cluster);
        const s = cluster.primary.state || {};
        if (s.measuredTemperature !== undefined && bucket.measuredTemp === null) {
          bucket.measuredTemp = s.measuredTemperature;
        }
        if (s.targetTemperature !== undefined && bucket.targetTemp === null) {
          bucket.targetTemp = s.targetTemperature;
        }
        if (s.thermostatEnabled !== false) bucket.heatingOn = true;
      } else {
        bucket.sensors.push(cluster);
        for (const m of cluster.members) {
          if (m.effectiveType === 'temperature_sensor' && m.state?.measuredTemperature !== undefined && bucket.measuredTemp === null) {
            bucket.measuredTemp = m.state.measuredTemperature;
          }
        }
      }
    }

    const badge = document.getElementById('tab-badge-floorplan');
    if (badge) {
      const totalOn = fp.activeClustersAll.length;
      badge.textContent = `${totalOn} on`;
      badge.classList.toggle('is-lit', totalOn > 0);
    }
  }

  function shortPinLabel(name, roomName) {
    let s = String(name || '').trim();
    s = s.replace(/[Ⓐ-Ⓩ]\s*/g, '').trim();
    if (roomName) {
      const re = new RegExp(`^${roomName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}[\\s|:-]+`, 'i');
      const stripped = s.replace(re, '').trim();
      if (stripped.length >= 2) s = stripped;
    }
    if (s.length > 16) s = s.slice(0, 15) + '…';
    return s || name;
  }

  function renderBlindWallBars(blinds, archKind) {
    const south = [];
    const west = [];
    for (const c of blinds) {
      const n = c.title.toLowerCase();
      const rawPos = c.primary.state?.position ?? 0;
      const pos = c.primary.override?.invertPosition ? 100 - rawPos : rawPos;
      if (n.includes('süd') || n.includes('sued') || n.includes('south')) {
        south.push({ title: c.title, pos });
      } else if (n.includes('west')) {
        west.push({ title: c.title, pos });
      }
    }
    const out = [];
    const ySouth = archKind === 'gal' ? 865 : 870;
    const xWest = archKind === 'gal' ? 28 : 8;

    if (south.length) {
      const segW = 480 / south.length;
      south.forEach((b, idx) => {
        const x = 104 + idx * segW;
        const closed = b.pos > 15;
        out.push(`
          <g class="fp-blind-bar ${closed ? 'is-closed' : 'is-open'}">
            <rect x="${x + 6}" y="${ySouth}" width="${segW - 12}" height="12" rx="4" />
            <title>${escapeHtml(b.title)}: ${b.pos}% closed</title>
          </g>`);
      });
    }
    if (west.length) {
      const topY = archKind === 'gal' ? 626 : 498;
      const totalH = archKind === 'gal' ? 222 : 284;
      const segH = totalH / west.length;
      west.forEach((b, idx) => {
        const y = topY + idx * segH;
        const closed = b.pos > 15;
        out.push(`
          <g class="fp-blind-bar ${closed ? 'is-closed' : 'is-open'}">
            <rect x="${xWest}" y="${y + 5}" width="12" height="${segH - 10}" rx="4" />
            <title>${escapeHtml(b.title)}: ${b.pos}% closed</title>
          </g>`);
      });
    }
    return out.join('');
  }

  function renderBuiltInArchSvg(archKind) {
    const parts = [];
    if (archKind === 'gf') {
      parts.push(`<path class="fp-wall-outer" d="M 0 0 H 800 V 600 H 0 Z M 30 30 V 570 H 770 V 30 Z" fill-rule="evenodd" />`);
      parts.push(`<rect x="450" y="30" width="12" height="330" class="fp-wall-inner" />`);
      parts.push(`<rect x="30" y="360" width="740" height="12" class="fp-wall-inner" />`);
      parts.push(`<rect x="540" y="372" width="12" height="198" class="fp-wall-inner" />`);

      // Staircase in Hallway
      parts.push(`<rect x="40" y="384" width="180" height="96" class="fp-stair-bg" />`);
      for (let sx = 64; sx <= 200; sx += 24) {
        parts.push(`<line x1="${sx}" y1="384" x2="${sx}" y2="480" class="fp-stair-step" />`);
      }
      parts.push(`<line x1="56" y1="432" x2="206" y2="432" class="fp-stair-arrow" />`);
      parts.push(`<polyline points="194,422 206,432 194,442" class="fp-stair-arrow" />`);

      // Doorways
      parts.push(`<rect x="260" y="358" width="70" height="16" class="fp-door-gap" />`);
      parts.push(`<rect x="480" y="358" width="60" height="16" class="fp-door-gap" />`);
      parts.push(`<rect x="538" y="420" width="16" height="60" class="fp-door-gap" />`);

      // Exterior windows
      parts.push(`<rect x="120" y="6" width="220" height="18" class="fp-window" />`);
      parts.push(`<rect x="540" y="6" width="150" height="18" class="fp-window" />`);
      parts.push(`<rect x="6" y="110" width="18" height="170" class="fp-window" />`);
    } else if (archKind === 'uf') {
      parts.push(`<path class="fp-wall-outer" d="M 0 0 H 800 V 600 H 0 Z M 30 30 V 570 H 770 V 30 Z" fill-rule="evenodd" />`);
      parts.push(`<rect x="450" y="30" width="12" height="330" class="fp-wall-inner" />`);
      parts.push(`<rect x="30" y="360" width="740" height="12" class="fp-wall-inner" />`);

      // Stair arrival
      parts.push(`<rect x="40" y="384" width="180" height="96" class="fp-stair-bg" />`);
      for (let sx = 64; sx <= 200; sx += 24) {
        parts.push(`<line x1="${sx}" y1="384" x2="${sx}" y2="480" class="fp-stair-step" />`);
      }
      parts.push(`<line x1="206" y1="432" x2="56" y2="432" class="fp-stair-arrow" />`);
      parts.push(`<polyline points="68,422 56,432 68,442" class="fp-stair-arrow" />`);

      // Doorways
      parts.push(`<rect x="260" y="358" width="70" height="16" class="fp-door-gap" />`);
      parts.push(`<rect x="540" y="358" width="70" height="16" class="fp-door-gap" />`);

      // Exterior windows
      parts.push(`<rect x="120" y="6" width="220" height="18" class="fp-window" />`);
      parts.push(`<rect x="540" y="6" width="150" height="18" class="fp-window" />`);
    }
    return parts.join('');
  }

  function renderCustomCadArchSvg(floor, bounds) {
    const parts = [];
    // Faint outer envelope reference so 3D multilayer plates read clearly
    if (bounds) {
      parts.push(
        `<rect x="${bounds.minX}" y="${bounds.minY}" width="${bounds.widthCm}" height="${bounds.heightCm}" class="fp-void-envelope" />`,
      );
    }
    for (const wp of floor.wallPolys || []) {
      const ptsStr = pointsToSvgString(wp.points);
      const cls = `fp-cad-poly fp-cad-kind-${escapeHtml(wp.kind || 'inner')}`;
      if (wp.closed) {
        parts.push(`<polygon points="${ptsStr}" class="${cls}" />`);
      } else {
        parts.push(`<polyline points="${ptsStr}" class="${cls}" />`);
      }
    }
    for (const ws of floor.wallSegments || []) {
      const cls = `fp-cad-seg fp-cad-kind-${escapeHtml(ws.kind || 'inner')}`;
      parts.push(`<line x1="${ws.x1}" y1="${ws.y1}" x2="${ws.x2}" y2="${ws.y2}" class="${cls}" />`);
    }
    for (const tn of floor.textNotes || []) {
      parts.push(`<text x="${tn.x}" y="${tn.y}" class="fp-arch-note">${escapeHtml(tn.text)}</text>`);
    }
    return parts.join('');
  }

  function renderOuterDimsSvg(bounds) {
    if (!bounds) return '';
    const minX = bounds.minX || 0;
    const minY = bounds.minY || 0;
    const w = bounds.widthCm || (bounds.maxX - minX) || 800;
    const h = bounds.heightCm || (bounds.maxY - minY) || 600;
    const maxX = minX + w;
    const maxY = minY + h;
    const midX = minX + w / 2;
    const midY = minY + h / 2;

    return `
      <g class="fp-dims-outer">
        <line x1="${minX}" y1="${minY - 26}" x2="${maxX}" y2="${minY - 26}" />
        <line x1="${minX}" y1="${minY - 34}" x2="${minX}" y2="${minY - 18}" />
        <line x1="${maxX}" y1="${minY - 34}" x2="${maxX}" y2="${minY - 18}" />
        <text x="${midX}" y="${minY - 33}">${Math.round(w)} cm (außen)</text>

        <line x1="${minX - 30}" y1="${minY}" x2="${minX - 30}" y2="${maxY}" />
        <line x1="${minX - 38}" y1="${minY}" x2="${minX - 22}" y2="${minY}" />
        <line x1="${minX - 38}" y1="${maxY}" x2="${minX - 22}" y2="${maxY}" />
        <text x="${minX - 44}" y="${midY}" transform="rotate(-90 ${minX - 44} ${midY})">${Math.round(h)} cm</text>

        <line x1="${maxX + 30}" y1="${minY}" x2="${maxX + 30}" y2="${maxY}" />
        <line x1="${maxX + 22}" y1="${minY}" x2="${maxX + 38}" y2="${minY}" />
        <line x1="${maxX + 22}" y1="${maxY}" x2="${maxX + 38}" y2="${maxY}" />
        <text x="${maxX + 46}" y="${midY}" transform="rotate(90 ${maxX + 46} ${midY})">${Math.round(h)} cm</text>

        <g class="fp-compass" transform="translate(${minX - 42}, ${minY - 28})">
          <circle cx="0" cy="0" r="14" />
          <polygon points="0,-10 4,4 0,1 -4,4" />
          <text x="0" y="12">N</text>
        </g>
      </g>
    `;
  }

  function renderRoomPinsSvg(room, data) {
    if (!data) return '';
    const switchables = fp.prefs.showOffPins
      ? [...data.activeSwitchables, ...data.inactiveSwitchables]
      : [...data.activeSwitchables];
    if (!switchables.length) return '';

    const box = room.pinsBox || { x: room.labelPos[0] - 60, y: room.labelPos[1] + 24, w: 140, h: 48 };
    const maxPins = box.w > 400 ? 8 : box.w > 220 ? 5 : 3;
    const shown = switchables.slice(0, maxPins);
    const overflow = switchables.length - shown.length;

    const pillH = 26;
    const gap = 8;
    const cols = box.w > 460 ? 3 : box.w > 260 ? 2 : 1;
    const pillW = Math.min(182, Math.max(76, Math.floor((box.w - gap * (cols - 1)) / cols)));

    const out = [];
    shown.forEach((cluster, idx) => {
      const col = idx % cols;
      const row = Math.floor(idx / cols);
      const x = box.x + col * (pillW + gap);
      const y = box.y + row * (pillH + gap);
      if (y + pillH > box.y + box.h + 18) return;

      const offline = Boolean(cluster.primary.unresponsive || cluster.primary.defect || cluster.primary.reachable === false);
      const isOn = !offline && clusterPrimaryActive(cluster);
      const cat = getClusterCategory(cluster);
      const bright = clusterBrightness(cluster);
      const label = shortPinLabel(cluster.title, data.roomName);
      const sub = offline ? ' (offl.)' : isOn && cluster.primary.effectiveType === 'dimmable_light' && bright < 100 ? ` ${bright}%` : '';

      out.push(`
        <g class="fp-pin ${offline ? 'is-unresponsive' : isOn ? 'is-on' : 'is-off'} fp-pin-${cat}"
           data-fp-action="toggle-pin"
           data-cluster-id="${escapeHtml(cluster.id)}"
           role="button"
           tabindex="0">
          <title>${escapeHtml(cluster.title)} — ${offline ? 'UNRESPONSIVE / OFFLINE (No Power)' : isOn ? 'ON (click to turn OFF)' : 'OFF (click to turn ON)'}</title>
          <rect x="${x}" y="${y}" width="${pillW}" height="${pillH}" rx="13" />
          <circle cx="${x + 13}" cy="${y + pillH / 2}" r="4.8" class="fp-pin-dot" />
          <text x="${x + 24}" y="${y + 17.5}">${escapeHtml(label + sub)}</text>
        </g>
      `);
    });

    if (overflow > 0) {
      out.push(`
        <g class="fp-pin-more">
          <text x="${box.x + 4}" y="${box.y + box.h + 6}">+${overflow} more (click room)</text>
        </g>
      `);
    }

    return out.join('');
  }

  function renderFloorSvg(floor, doc = fp.doc, previewOnly = false) {
    const showDims = !previewOnly && fp.prefs.showDimensions;
    const viewBox = getSvgViewBox(doc);
    const roomPolys = [];
    const roomOverlays = [];
    const roomDimLines = [];

    for (const room of floor.rooms || []) {
      const data = previewOnly ? null : fp.slotData.get(room.id);
      const roomName = data ? data.roomName : doc.roomBindings?.[room.id] || room.defaultRoom;
      const selected = !previewOnly && fp.selectedSlotId === room.id;
      const hasLightOn = Boolean(data && data.activeLightCount > 0);
      const hasPowerOn = Boolean(data && data.activePowerCount > 0);
      const anyOn = hasLightOn || hasPowerOn;
      const glowOpacity = hasLightOn
        ? (0.16 + (data.maxLightBrightness / 100) * 0.24).toFixed(2)
        : hasPowerOn
          ? '0.18'
          : '0';

      const classes = [
        'fp-room-poly',
        selected ? 'is-selected' : '',
        hasLightOn ? 'is-lit-warm' : hasPowerOn ? 'is-lit-cool' : 'is-dark',
      ]
        .filter(Boolean)
        .join(' ');

      roomPolys.push(`
        <polygon
          class="${classes}"
          points="${pointsToSvgString(room.points)}"
          ${previewOnly ? '' : `data-fp-action="select-room" data-slot-id="${escapeHtml(room.id)}"`}
          style="${anyOn ? `--room-glow-op:${glowOpacity}` : ''}"
        >
          <title>${escapeHtml(roomName)}${room.dimsLabel ? ` (${room.dimsLabel})` : ''}</title>
        </polygon>
      `);

      if (showDims && room.dimLines) {
        for (const dl of room.dimLines) {
          const vertical = Math.abs(dl.x1 - dl.x2) < 1;
          const mx = (dl.x1 + dl.x2) / 2;
          const my = (dl.y1 + dl.y2) / 2;
          roomDimLines.push(`
            <g class="fp-dim-inner">
              <line x1="${dl.x1}" y1="${dl.y1}" x2="${dl.x2}" y2="${dl.y2}" />
              <text x="${mx}" y="${my - 4}" ${vertical ? `transform="rotate(-90 ${mx} ${my})"` : ''}>${escapeHtml(dl.text)}</text>
            </g>
          `);
        }
      }

      const [lx, ly] = room.labelPos || [0, 0];
      const tempText = data && data.measuredTemp !== null ? `${data.measuredTemp.toFixed(1)}°C` : '';
      const totalSw = data ? data.activeSwitchables.length + data.inactiveSwitchables.length : 0;
      const statusBadge = previewOnly
        ? `${room.areaM2.toFixed(1)} m²`
        : data.activeSwitchables.length > 0
          ? `${data.activeSwitchables.length}/${totalSw} ON`
          : totalSw > 0
            ? `${totalSw} off`
            : data.thermostats.length
              ? 'Climate'
              : '—';

      roomOverlays.push(`
        <g class="fp-room-meta" pointer-events="none">
          <text x="${lx}" y="${ly}" class="fp-room-title ${selected ? 'is-selected' : ''}">${escapeHtml(roomName)}</text>
          <text x="${lx}" y="${ly + 19}" class="fp-room-sub">
            ${previewOnly ? `${room.areaM2.toFixed(1)} m²${room.dimsLabel ? ` · ${room.dimsLabel}` : ''}` : `${room.areaM2.toFixed(1)} m²${tempText ? ` · ${tempText}${data.heatingOn ? ' 🔥' : ''}` : ''} · ${statusBadge}`}
          </text>
        </g>
      `);

      if (!previewOnly && data) {
        roomOverlays.push(renderRoomPinsSvg(room, data));
      }
    }

    const archSvg = floor.useBuiltInArch
      ? renderBuiltInArchSvg(floor.useBuiltInArch)
      : renderCustomCadArchSvg(floor, doc?.bounds);

    const outerDimsSvg = showDims ? renderOuterDimsSvg(doc?.bounds) : '';

    return `
      <svg class="fp-svg" viewBox="${viewBox}" xmlns="http://www.w3.org/2000/svg" role="img" aria-label="${escapeHtml(floor.name)} floorplan">
        <g class="fp-layer-rooms">${roomPolys.join('')}</g>
        <g class="fp-layer-arch">${archSvg}${outerDimsSvg}</g>
        <g class="fp-layer-dims">${roomDimLines.join('')}</g>
        <g class="fp-layer-overlays">${roomOverlays.join('')}</g>
      </svg>
    `;
  }

  function renderFloorPills() {
    const host = document.getElementById('fp-floor-pills');
    if (!host) return;
    const floors = getFloors();
    const activeFloor = fp.prefs.activeFloor;
    host.innerHTML = `
      <button class="fp-seg-btn ${activeFloor === 'all' ? 'active' : ''}" data-fp-floor="all">All Floors (${floors.length})</button>
      ${floors
        .map(
          (f) =>
            `<button class="fp-seg-btn ${activeFloor === f.id ? 'active' : ''}" data-fp-floor="${escapeHtml(f.id)}">${escapeHtml(f.name)} (${escapeHtml(f.elevation)})</button>`,
        )
        .join('')}
    `;

    const sourcePill = document.getElementById('fp-source-badge');
    if (sourcePill && fp.doc) {
      sourcePill.textContent = fp.hasCustom
        ? `CAD: ${fp.doc.sourceFileName || fp.doc.source.toUpperCase()}`
        : 'Sample Blueprint (800 × 600 cm)';
      sourcePill.className = `chip ${fp.hasCustom ? 'chip-online' : ''}`;
    }
  }

  function renderSummaryStrip() {
    const el = document.getElementById('fp-summary-strip');
    if (!el) return;

    let lightsOn = 0;
    let lightsTotal = 0;
    let powerOn = 0;
    let powerTotal = 0;
    let blindsClosed = 0;
    let blindsTotal = 0;
    const temps = [];

    for (const data of fp.slotData.values()) {
      for (const c of [...data.activeSwitchables, ...data.inactiveSwitchables]) {
        const cat = getClusterCategory(c);
        const on = clusterPrimaryActive(c);
        if (cat === 'light') {
          lightsTotal++;
          if (on) lightsOn++;
        } else {
          powerTotal++;
          if (on) powerOn++;
        }
      }
      for (const b of data.blinds) {
        blindsTotal++;
        const rawPos = b.primary.state?.position ?? 0;
        const pos = b.primary.override?.invertPosition ? 100 - rawPos : rawPos;
        if (pos > 50) blindsClosed++;
      }
      if (data.measuredTemp !== null) temps.push(data.measuredTemp);
    }
    const avgTemp = temps.length ? (temps.reduce((a, b) => a + b, 0) / temps.length).toFixed(1) : '—';

    el.innerHTML = `
      <button class="fp-stat-pill ${lightsOn > 0 ? 'is-warm' : ''} ${fp.selectedSlotId === '__active__' ? 'is-selected' : ''}" data-fp-action="select-active-all" title="Show all active devices across all floors">
        <span class="fp-stat-dot warm"></span>
        <span>Lights: <strong>${lightsOn}</strong> / ${lightsTotal} on</span>
      </button>
      <button class="fp-stat-pill ${powerOn > 0 ? 'is-cool' : ''}" data-fp-action="select-active-all" title="Show all active plugs, pumps &amp; switches">
        <span class="fp-stat-dot cool"></span>
        <span>Switches &amp; Pumps: <strong>${powerOn}</strong> / ${powerTotal} on</span>
      </button>
      <div class="fp-stat-pill">
        <span class="fp-stat-dot slate"></span>
        <span>Blinds: <strong>${blindsClosed}</strong>/${blindsTotal} closed</span>
      </div>
      <div class="fp-stat-pill">
        <span class="fp-stat-dot accent"></span>
        <span>Avg Indoor: <strong>${avgTemp}${avgTemp === '—' ? '' : '°C'}</strong></span>
      </div>
    `;
  }

  function renderStage() {
    const stageEl = document.getElementById('fp-stage');
    if (!stageEl || !fp.doc) return;

    const floors = getFloors();
    const mode = fp.prefs.viewMode;
    const activeFloor = fp.prefs.activeFloor;

    const controls3d = document.getElementById('fp-3d-controls');
    if (controls3d) controls3d.classList.toggle('hidden', mode !== '3d');

    document.querySelectorAll('[data-fp-mode]').forEach((b) => {
      b.classList.toggle('active', b.dataset.fpMode === mode);
    });

    if (mode === '2d') {
      const floorsToShow = activeFloor === 'all' ? floors : floors.filter((f) => f.id === activeFloor);
      stageEl.className = `fp-stage fp-stage-2d ${floorsToShow.length === 1 ? 'is-single' : 'is-multi'}`;
      stageEl.innerHTML = floorsToShow
        .map((floor) => {
          const floorActiveCount = (floor.rooms || []).reduce(
            (sum, r) => sum + (fp.slotData.get(r.id)?.activeSwitchables.length || 0),
            0,
          );
          return `
            <div class="fp-floor-card ${floorActiveCount > 0 ? 'has-active' : ''}" data-floor-id="${escapeHtml(floor.id)}">
              <div class="fp-floor-card-head">
                <div class="fp-floor-title-wrap">
                  <span class="fp-floor-elev">${escapeHtml(floor.elevation)}</span>
                  <h3>${escapeHtml(floor.name)}</h3>
                </div>
                <div class="fp-floor-card-badges">
                  ${
                    floorActiveCount > 0
                      ? `<span class="badge badge-warn">${floorActiveCount} active</span>`
                      : '<span class="badge badge-off">All off</span>'
                  }
                  ${
                    activeFloor === 'all' && floors.length > 1
                      ? `<button class="btn btn-sm btn-secondary" data-fp-action="focus-floor" data-floor-id="${escapeHtml(floor.id)}">Focus</button>`
                      : floors.length > 1
                        ? `<button class="btn btn-sm btn-secondary" data-fp-action="focus-floor" data-floor-id="all">All Floors</button>`
                        : ''
                  }
                </div>
              </div>
              <div class="fp-svg-wrap">${renderFloorSvg(floor)}</div>
            </div>
          `;
        })
        .join('');
    } else {
      const spread = Number(fp.prefs.layerSpread) || 135;
      const midIndex = (floors.length - 1) / 2;
      stageEl.className = 'fp-stage fp-stage-3d';
      stageEl.innerHTML = `
        <div class="fp-3d-viewport" id="fp-3d-viewport">
          <div class="fp-3d-hint">Drag to orbit · Click any floor badge to solo · Click a room or glowing pin to control</div>
          <div class="fp-3d-scene" id="fp-3d-scene"
               style="transform: rotateX(${fp.prefs.rotX}deg) rotateZ(${fp.prefs.rotZ}deg);">
            ${floors
              .map((floor, idx) => {
                const floorActiveCount = (floor.rooms || []).reduce(
                  (sum, r) => sum + (fp.slotData.get(r.id)?.activeSwitchables.length || 0),
                  0,
                );
                const isFocused = activeFloor === 'all' || activeFloor === floor.id;
                const zOffset = Math.round((idx - midIndex) * spread);
                return `
                  <div class="fp-3d-plate fp-3d-plate-lvl-${idx % 4} ${isFocused ? 'is-focused' : 'is-dimmed'} ${floorActiveCount > 0 ? 'has-active' : ''}"
                       style="transform: translateZ(${zOffset}px);"
                       data-floor-id="${escapeHtml(floor.id)}"
                       data-plate-idx="${idx}">
                    <button class="fp-3d-label" data-fp-action="toggle-floor-solo" data-floor-id="${escapeHtml(floor.id)}" title="Click to focus / show all floors">
                      <span class="fp-3d-elev">${escapeHtml(floor.elevation)}</span>
                      <strong>${escapeHtml(floor.name)}</strong>
                      ${floorActiveCount > 0 ? `<span class="fp-3d-dot">${floorActiveCount}</span>` : ''}
                    </button>
                    <div class="fp-3d-svg-host">${renderFloorSvg(floor)}</div>
                  </div>
                `;
              })
              .join('')}
          </div>
        </div>
      `;
    }
  }

  function renderInspectorClusterRow(cluster) {
    const offline = Boolean(cluster.primary.unresponsive || cluster.primary.defect || cluster.primary.reachable === false);
    const isSw = isSwitchableType(cluster.primary.effectiveType);
    const active = !offline && (isSw ? clusterPrimaryActive(cluster) : cluster.members.some((m) => isDeviceActive(m)));
    const icon = TYPE_ICONS[cluster.primary.effectiveType] || TYPE_ICONS.light;
    const controlsHtml = cluster.isCluster
      ? buildClusterSummaryControlsHtml(cluster)
      : buildDeviceControlsHtml(cluster.primary);

    return `
      <div class="fp-insp-device ${offline ? 'is-unresponsive' : active ? 'is-active' : 'is-off'} type-${escapeHtml(cluster.primary.effectiveType)}">
        <div class="fp-insp-device-top">
          <div class="fp-insp-device-id">
            <span class="fp-insp-icon">${icon}</span>
            <div style="min-width:0">
              <div class="fp-insp-name" title="${escapeHtml(cluster.title)}">${escapeHtml(cluster.title)}</div>
              <div class="fp-insp-meta">
                <span>${escapeHtml(TYPE_LABELS[cluster.primary.effectiveType] || cluster.primary.effectiveType)}</span>
                ${offline ? '<span class="badge badge-danger">Offline</span>' : ''}
                ${cluster.isCluster ? `<span class="badge badge-custom">${cluster.members.length} entities</span>` : ''}
              </div>
            </div>
          </div>
          <button class="btn btn-sm btn-secondary" data-action="inspect" data-key="${escapeHtml(cluster.primary.key)}" title="Device details &amp; reassignment">⋯</button>
        </div>
        <div class="device-controls">${controlsHtml}</div>
      </div>
    `;
  }

  function renderUnmappedDrawerHtml() {
    if (!fp.unmappedClusters.length) return '';
    return `
      <details class="fp-unmapped-drawer">
        <summary>Unassigned / Other Devices (${fp.unmappedClusters.length})</summary>
        <div class="fp-insp-list" style="margin-top:10px">
          ${fp.unmappedClusters.map(renderInspectorClusterRow).join('')}
        </div>
      </details>
    `;
  }

  function renderInspector() {
    const el = document.getElementById('fp-inspector');
    if (!el || !fp.doc) return;

    if (fp.selectedSlotId === '__active__') {
      const items = fp.activeClustersAll;
      el.innerHTML = `
        <div class="fp-insp-head">
          <div>
            <span class="fp-floor-elev">Whole Home</span>
            <h2>Active Devices (${items.length})</h2>
            <p class="muted">Every light, plug, pump or switch currently turned ON across all floors.</p>
          </div>
        </div>
        ${
          items.length === 0
            ? '<div class="fp-insp-empty">All lights &amp; switches are currently OFF.</div>'
            : `<div class="fp-insp-section">
                <div class="fp-insp-list">
                  ${items
                    .map(({ cluster, slotId }) => {
                      const d = slotId ? fp.slotData.get(slotId) : null;
                      return `
                        <div class="fp-insp-active-wrap">
                          <div class="fp-insp-room-tag">${escapeHtml(d ? d.roomName : 'Unassigned')}</div>
                          ${renderInspectorClusterRow(cluster)}
                        </div>`;
                    })
                    .join('')}
                </div>
              </div>`
        }
        ${renderUnmappedDrawerHtml()}
      `;
      return;
    }

    const firstSlot = getAllSlots()[0];
    const data = fp.slotData.get(fp.selectedSlotId) || (firstSlot ? fp.slotData.get(firstSlot.id) : null);
    if (!data) {
      el.innerHTML = `
        <div class="fp-insp-empty">
          No rooms defined in this floorplan yet. Upload a multipage 2D CAD file with closed room polygons or reset to the default blueprint.
        </div>
        ${renderUnmappedDrawerHtml()}
      `;
      return;
    }

    const slot = data.slot;
    const floorObj = getFloors().find((f) => f.id === slot.floorId);

    const roomChoices = Array.from(
      new Set([data.roomName, slot.defaultRoom, ...state.rooms].filter(Boolean)),
    ).sort();

    const allLights = [...data.activeSwitchables, ...data.inactiveSwitchables].filter(
      (c) => getClusterCategory(c) === 'light',
    );
    const anyLightOn = data.activeLightCount > 0;

    el.innerHTML = `
      <div class="fp-insp-head">
        <div>
          <div class="fp-insp-kicker">
            <span class="fp-floor-elev">${escapeHtml(floorObj?.name || '')} · ${escapeHtml(floorObj?.elevation || '')}</span>
            <span class="badge badge-room">${escapeHtml(slot.dimsLabel || '')}${slot.dimsLabel ? ' · ' : ''}${slot.areaM2.toFixed(1)} m²</span>
          </div>
          <h2>${escapeHtml(data.roomName)}</h2>
        </div>
        ${
          allLights.length > 0
            ? `<button class="btn btn-sm ${anyLightOn ? 'btn-danger-outline' : 'btn-primary'}"
                       data-fp-action="room-lights-toggle"
                       data-slot-id="${escapeHtml(slot.id)}"
                       data-next-on="${!anyLightOn}">
                 ${anyLightOn ? 'All Lights Off' : 'All Lights On'}
               </button>`
            : ''
        }
      </div>

      <div class="fp-insp-binding">
        <label>
          <span>Linked SysAP Room (saved on server)</span>
          <select data-fp-action="rebind-slot" data-slot-id="${escapeHtml(slot.id)}">
            ${roomChoices
              .map((r) => `<option value="${escapeHtml(r)}" ${r === data.roomName ? 'selected' : ''}>${escapeHtml(r)}</option>`)
              .join('')}
          </select>
        </label>
      </div>

      ${
        data.clusters.length === 0
          ? `<div class="fp-insp-empty">No controllable free@home devices assigned to <strong>${escapeHtml(data.roomName)}</strong> yet.</div>`
          : `
            ${
              data.activeSwitchables.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title is-on">Active / On (${data.activeSwitchables.length})</div>
                     <div class="fp-insp-list">${data.activeSwitchables.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.inactiveSwitchables.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Inactive / Off (${data.inactiveSwitchables.length})</div>
                     <div class="fp-insp-list">${data.inactiveSwitchables.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.thermostats.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Climate &amp; Heating (${data.thermostats.length})</div>
                     <div class="fp-insp-list">${data.thermostats.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.blinds.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Blinds &amp; Shutters (${data.blinds.length})</div>
                     <div class="fp-insp-list">${data.blinds.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.sensors.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Sensors (${data.sensors.length})</div>
                     <div class="fp-insp-list">${data.sensors.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
          `
      }

      ${renderUnmappedDrawerHtml()}
    `;
  }

  // ============================================================================
  // Multipage 2D CAD Upload Modal (DXF / SVG / JSON)
  // ============================================================================

  function openCadModal() {
    fp.uploadFiles = [];
    fp.draftDoc = null;
    fp.draftDiag = null;
    const modal = document.getElementById('cad-upload-modal');
    if (!modal) return;
    const fileInput = document.getElementById('cad-file-input');
    if (fileInput) fileInput.value = '';
    const resetBtn = document.getElementById('btn-cad-reset-default');
    if (resetBtn) resetBtn.classList.toggle('hidden', !fp.hasCustom);
    renderCadPreview();
    modal.classList.remove('hidden');
  }

  function closeCadModal() {
    const modal = document.getElementById('cad-upload-modal');
    if (modal) modal.classList.add('hidden');
  }

  async function parseDraftFiles() {
    if (!fp.uploadFiles.length) return;
    const splitMode = document.getElementById('cad-split-mode')?.value || 'auto';
    const unitScale = document.getElementById('cad-unit-scale')?.value || 'auto';
    const statusEl = document.getElementById('cad-parse-status');
    if (statusEl) {
      statusEl.className = 'test-result';
      statusEl.textContent = `Parsing ${fp.uploadFiles.length} CAD file(s)...`;
    }
    try {
      const res = await api('/api/floorplan/parse', {
        method: 'POST',
        body: JSON.stringify({
          files: fp.uploadFiles,
          options: { splitMode, unitScale },
        }),
      });
      fp.draftDoc = res.floorplan;
      fp.draftDiag = res.diagnostics;
      renderCadPreview();
    } catch (err) {
      fp.draftDoc = null;
      fp.draftDiag = null;
      renderCadPreview(err.message);
    }
  }

  function renderCadPreview(errorMsg = '') {
    const statusEl = document.getElementById('cad-parse-status');
    const previewWrap = document.getElementById('cad-preview-wrap');
    const applyBtn = document.getElementById('btn-cad-apply');
    const filesHint = document.getElementById('cad-selected-files');

    if (filesHint) {
      filesHint.textContent = fp.uploadFiles.length
        ? fp.uploadFiles.map((f) => f.name).join(' · ')
        : 'Drop a multipage .dxf, multiple .dxf/.svg files (one per floor), or a .json floorplan here';
    }

    if (errorMsg) {
      if (statusEl) {
        statusEl.className = 'test-result err';
        statusEl.innerHTML = `<strong>CAD Parse Error:</strong> ${escapeHtml(errorMsg)}`;
      }
      if (previewWrap) previewWrap.classList.add('hidden');
      if (applyBtn) applyBtn.disabled = true;
      return;
    }

    if (!fp.draftDoc || !fp.draftDiag) {
      if (statusEl) statusEl.className = 'test-result hidden';
      if (previewWrap) previewWrap.classList.add('hidden');
      if (applyBtn) applyBtn.disabled = true;
      return;
    }

    const d = fp.draftDiag;
    const doc = fp.draftDoc;

    if (statusEl) {
      const warnHtml = d.warnings?.length
        ? `<ul class="cad-warn-list">${d.warnings.map((w) => `<li>${escapeHtml(w)}</li>`).join('')}</ul>`
        : '';
      statusEl.className = 'test-result ok';
      statusEl.innerHTML = `
        <strong>Parsed ${escapeHtml(d.splitStrategy)}</strong> —
        <strong>${d.floorCount}</strong> floor${d.floorCount === 1 ? '' : 's'},
        <strong>${d.roomCount}</strong> room${d.roomCount === 1 ? '' : 's'},
        <strong>${d.wallCount}</strong> CAD wall/line element${d.wallCount === 1 ? '' : 's'}
        · Bounds: <strong>${Math.round(doc.bounds.widthCm)} × ${Math.round(doc.bounds.heightCm)} cm</strong>
        · Units: ${escapeHtml(d.detectedUnits)}
        ${warnHtml}
      `;
    }

    if (previewWrap) {
      previewWrap.classList.remove('hidden');
      const sysapRooms = Array.from(new Set(state.rooms)).sort();

      previewWrap.innerHTML = `
        <div class="cad-preview-grid">
          ${doc.floors
            .map(
              (fl, idx) => `
            <div class="cad-preview-card">
              <div class="cad-preview-head">
                <input type="text" class="cad-floor-name" data-cad-floor-idx="${idx}" value="${escapeHtml(fl.name)}" aria-label="Floor name" />
                <label class="cad-elev-input">
                  <span>Elev (m)</span>
                  <input type="number" step="0.5" class="cad-floor-elev" data-cad-floor-idx="${idx}" value="${fl.elevationMeters}" />
                </label>
              </div>
              <div class="cad-preview-svg">${renderFloorSvg(fl, doc, true)}</div>
              <div class="cad-preview-rooms">
                ${
                  fl.rooms.length === 0
                    ? '<div class="muted" style="font-size:12px">No rooms detected on this page</div>'
                    : fl.rooms
                        .map((rm) => {
                          const bound = doc.roomBindings[rm.id] || rm.defaultRoom;
                          const opts = Array.from(new Set([bound, rm.defaultRoom, ...sysapRooms].filter(Boolean))).sort();
                          return `
                            <div class="cad-room-map-row">
                              <span class="cad-room-label" title="${escapeHtml(rm.dimsLabel || '')}">${escapeHtml(rm.archLabel || rm.defaultRoom)} <em>(${rm.areaM2.toFixed(1)} m²)</em></span>
                              <select class="cad-room-select" data-cad-room-id="${escapeHtml(rm.id)}">
                                ${opts
                                  .map((o) => `<option value="${escapeHtml(o)}" ${o === bound ? 'selected' : ''}>${escapeHtml(o)}</option>`)
                                  .join('')}
                              </select>
                            </div>`;
                        })
                        .join('')
                }
              </div>
            </div>
          `,
            )
            .join('')}
        </div>
      `;
    }

    if (applyBtn) applyBtn.disabled = false;
  }

  async function handleCadFileList(fileList) {
    const files = Array.from(fileList || []);
    if (!files.length) return;
    const loaded = [];
    for (const file of files) {
      if (file.size > 10 * 1024 * 1024) {
        toast(`File "${file.name}" exceeds 10 MB limit`, 'err');
        return;
      }
      const content = await file.text();
      loaded.push({ name: file.name, content });
    }
    fp.uploadFiles = loaded;
    await parseDraftFiles();
  }

  async function toggleCluster(cluster, explicitNextOn) {
    const primaryOffline = Boolean(cluster.primary.unresponsive || cluster.primary.defect || cluster.primary.reachable === false);
    if (cluster.hasParentGroup && cluster.primary.effectiveType !== 'excluded') {
      if (primaryOffline) {
        toast(`"${cluster.title}" is currently unresponsive / offline (no power)`, 'err');
        return;
      }
      const isOn = clusterPrimaryActive(cluster);
      const nextOn = explicitNextOn !== undefined ? explicitNextOn : !isOn;
      await api('/api/devices/command', {
        method: 'POST',
        body: JSON.stringify({ channelKey: cluster.primary.key, action: 'onOff', value: nextOn }),
      });
      return;
    }
    const targets = cluster.members.filter(
      (m) =>
        m.effectiveType !== 'excluded' &&
        !(m.unresponsive || m.defect || m.reachable === false) &&
        isSwitchableType(m.effectiveType),
    );
    if (!targets.length) {
      toast(`"${cluster.title}" is currently unresponsive / offline (no power)`, 'err');
      return;
    }
    const isOn = clusterPrimaryActive(cluster);
    const nextOn = explicitNextOn !== undefined ? explicitNextOn : !isOn;
    await Promise.all(
      targets.map((m) =>
        api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: m.key, action: 'onOff', value: nextOn }),
        }),
      ),
    );
  }

  function render() {
    if (!fp.doc) return;
    computeRoomData();
    if (state.activeTab !== 'floorplan') return;
    renderFloorPills();
    renderSummaryStrip();
    renderStage();
    renderInspector();
  }

  function initEvents() {
    const panel = document.getElementById('panel-floorplan');
    if (!panel) return;

    const cbDims = document.getElementById('fp-toggle-dims');
    const cbOff = document.getElementById('fp-toggle-off');
    const spreadSlider = document.getElementById('fp-3d-spread');
    if (cbDims) cbDims.checked = fp.prefs.showDimensions;
    if (cbOff) cbOff.checked = fp.prefs.showOffPins;
    if (spreadSlider) spreadSlider.value = String(fp.prefs.layerSpread);

    panel.addEventListener('click', async (e) => {
      const modeBtn = e.target.closest('[data-fp-mode]');
      if (modeBtn) {
        fp.prefs.viewMode = modeBtn.dataset.fpMode;
        savePrefs();
        render();
        return;
      }

      const floorBtn = e.target.closest('[data-fp-floor]');
      if (floorBtn) {
        fp.prefs.activeFloor = floorBtn.dataset.fpFloor;
        savePrefs();
        render();
        return;
      }

      const camBtn = e.target.closest('[data-fp-cam]');
      if (camBtn) {
        const preset = camBtn.dataset.fpCam;
        if (preset === 'iso') {
          fp.prefs.rotX = 54;
          fp.prefs.rotZ = -32;
        } else if (preset === 'front') {
          fp.prefs.rotX = 62;
          fp.prefs.rotZ = 0;
        } else if (preset === 'right') {
          fp.prefs.rotX = 52;
          fp.prefs.rotZ = 34;
        } else if (preset === 'top') {
          fp.prefs.rotX = 28;
          fp.prefs.rotZ = -12;
        }
        savePrefs();
        const scene = document.getElementById('fp-3d-scene');
        if (scene) scene.style.transform = `rotateX(${fp.prefs.rotX}deg) rotateZ(${fp.prefs.rotZ}deg)`;
        return;
      }

      const fpActEl = e.target.closest('[data-fp-action]');
      if (fpActEl) {
        const act = fpActEl.dataset.fpAction;
        try {
          if (act === 'open-cad-modal') {
            openCadModal();
            return;
          }
          if (act === 'toggle-pin') {
            e.stopPropagation();
            const cluster = fp.clustersById.get(fpActEl.dataset.clusterId);
            if (cluster) await toggleCluster(cluster);
            return;
          }
          if (act === 'select-room') {
            fp.selectedSlotId = fpActEl.dataset.slotId;
            render();
            return;
          }
          if (act === 'select-active-all') {
            fp.selectedSlotId = '__active__';
            render();
            return;
          }
          if (act === 'focus-floor') {
            fp.prefs.activeFloor = fpActEl.dataset.floorId;
            savePrefs();
            render();
            return;
          }
          if (act === 'toggle-floor-solo') {
            const fid = fpActEl.dataset.floorId;
            fp.prefs.activeFloor = fp.prefs.activeFloor === fid ? 'all' : fid;
            savePrefs();
            render();
            return;
          }
          if (act === 'room-lights-toggle') {
            const data = fp.slotData.get(fpActEl.dataset.slotId);
            const nextOn = fpActEl.dataset.nextOn === 'true';
            if (data) {
              const lights = [...data.activeSwitchables, ...data.inactiveSwitchables].filter(
                (c) => getClusterCategory(c) === 'light',
              );
              await Promise.all(lights.map((c) => toggleCluster(c, nextOn)));
            }
            return;
          }
        } catch (err) {
          toast(err.message, 'err');
          return;
        }
      }

      const btn = e.target.closest('[data-action]');
      if (!btn) return;
      const action = btn.dataset.action;

      try {
        if (action === 'cluster-toggle') {
          const cluster = fp.clustersById.get(btn.dataset.clusterId);
          if (cluster) await toggleCluster(cluster, btn.dataset.on !== 'true');
          return;
        }
        const key = btn.dataset.key;
        const dev = state.devices.find((d) => d.key === key);
        if (!dev) return;

        if (action === 'toggle-onoff') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'onOff', value: btn.dataset.on !== 'true' }),
          });
        } else if (action === 'blind-pos') {
          const uiVal = Number(btn.dataset.val);
          const fahVal = dev.override?.invertPosition ? 100 - uiVal : uiVal;
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'blindPosition', value: fahVal }),
          });
        } else if (action === 'blind-stop') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'stopBlind' }),
          });
        } else if (action === 'temp-step') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'thermostatSetpoint', value: Number(btn.dataset.val) }),
          });
        } else if (action === 'toggle-thermostat') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'thermostatEnabled', value: btn.dataset.on !== 'true' }),
          });
        } else if (action === 'inspect') {
          openDeviceModal(dev);
        }
      } catch (err) {
        toast(err.message, 'err');
      }
    });

    panel.addEventListener('change', async (e) => {
      if (e.target.id === 'fp-toggle-dims') {
        fp.prefs.showDimensions = e.target.checked;
        savePrefs();
        render();
        return;
      }
      if (e.target.id === 'fp-toggle-off') {
        fp.prefs.showOffPins = e.target.checked;
        savePrefs();
        render();
        return;
      }
      const rebind = e.target.closest('[data-fp-action="rebind-slot"]');
      if (rebind) {
        try {
          const res = await api('/api/floorplan/bindings', {
            method: 'PUT',
            body: JSON.stringify({ roomBindings: { [rebind.dataset.slotId]: rebind.value } }),
          });
          setFloorplanPayload(res);
          toast(`Linked floorplan room to "${rebind.value}"`, 'ok');
        } catch (err) {
          toast(err.message, 'err');
        }
        return;
      }

      const el = e.target.closest('[data-action]');
      if (!el) return;
      const key = el.dataset.key;
      const dev = state.devices.find((d) => d.key === key);
      if (!dev) return;

      try {
        if (el.dataset.action === 'slider-brightness') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'brightness', value: Number(el.value) }),
          });
        } else if (el.dataset.action === 'slider-blind') {
          const uiVal = Number(el.value);
          const fahVal = dev.override?.invertPosition ? 100 - uiVal : uiVal;
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'blindPosition', value: fahVal }),
          });
        }
      } catch (err) {
        toast(err.message, 'err');
      }
    });

    panel.addEventListener('input', (e) => {
      if (e.target.id === 'fp-3d-spread') {
        fp.prefs.layerSpread = Number(e.target.value);
        savePrefs();
        const plates = document.querySelectorAll('.fp-3d-plate');
        const mid = (plates.length - 1) / 2;
        plates.forEach((plate, idx) => {
          plate.style.transform = `translateZ(${Math.round((idx - mid) * fp.prefs.layerSpread)}px)`;
        });
      }
    });

    // 3D Orbit Drag
    panel.addEventListener('pointerdown', (e) => {
      if (fp.prefs.viewMode !== '3d') return;
      if (!e.target.closest('#fp-3d-viewport')) return;
      if (e.target.closest('button, [data-fp-action="toggle-pin"]')) return;
      fp.dragging = true;
      fp.dragStartX = e.clientX;
      fp.dragStartY = e.clientY;
      fp.dragOriginRotZ = fp.prefs.rotZ;
      fp.dragOriginRotX = fp.prefs.rotX;
    });

    window.addEventListener('pointermove', (e) => {
      if (!fp.dragging) return;
      const dx = e.clientX - fp.dragStartX;
      const dy = e.clientY - fp.dragStartY;
      if (Math.abs(dx) < 3 && Math.abs(dy) < 3) return;
      fp.prefs.rotZ = Math.max(-75, Math.min(75, fp.dragOriginRotZ - dx * 0.35));
      fp.prefs.rotX = Math.max(22, Math.min(76, fp.dragOriginRotX - dy * 0.25));
      const scene = document.getElementById('fp-3d-scene');
      if (scene) {
        scene.style.transform = `rotateX(${fp.prefs.rotX.toFixed(1)}deg) rotateZ(${fp.prefs.rotZ.toFixed(1)}deg)`;
      }
    });

    window.addEventListener('pointerup', () => {
      if (!fp.dragging) return;
      fp.dragging = false;
      savePrefs();
    });

    // CAD Upload Modal Events
    const modal = document.getElementById('cad-upload-modal');
    if (modal) {
      document.getElementById('btn-cad-modal-close')?.addEventListener('click', closeCadModal);
      document.getElementById('btn-cad-cancel')?.addEventListener('click', closeCadModal);
      modal.addEventListener('click', (e) => {
        if (e.target === modal) closeCadModal();
      });

      const dropzone = document.getElementById('cad-dropzone');
      const fileInput = document.getElementById('cad-file-input');
      if (fileInput) {
        fileInput.addEventListener('change', (e) => handleCadFileList(e.target.files));
      }
      if (dropzone) {
        dropzone.addEventListener('dragover', (e) => {
          e.preventDefault();
          dropzone.classList.add('is-dragover');
        });
        dropzone.addEventListener('dragleave', () => dropzone.classList.remove('is-dragover'));
        dropzone.addEventListener('drop', (e) => {
          e.preventDefault();
          dropzone.classList.remove('is-dragover');
          handleCadFileList(e.dataTransfer?.files);
        });
      }

      document.getElementById('cad-split-mode')?.addEventListener('change', parseDraftFiles);
      document.getElementById('cad-unit-scale')?.addEventListener('change', parseDraftFiles);

      // Inline editing of draft floor names, elevations, and room bindings in preview
      modal.addEventListener('input', (e) => {
        if (!fp.draftDoc) return;
        const nameIn = e.target.closest('.cad-floor-name');
        if (nameIn) {
          const idx = Number(nameIn.dataset.cadFloorIdx);
          if (fp.draftDoc.floors[idx]) fp.draftDoc.floors[idx].name = nameIn.value;
          return;
        }
        const elevIn = e.target.closest('.cad-floor-elev');
        if (elevIn) {
          const idx = Number(elevIn.dataset.cadFloorIdx);
          const v = Number.parseFloat(elevIn.value);
          if (fp.draftDoc.floors[idx] && Number.isFinite(v)) {
            fp.draftDoc.floors[idx].elevationMeters = v;
          }
        }
      });

      modal.addEventListener('change', (e) => {
        if (!fp.draftDoc) return;
        const sel = e.target.closest('.cad-room-select');
        if (sel) {
          fp.draftDoc.roomBindings[sel.dataset.cadRoomId] = sel.value;
        }
      });

      document.getElementById('btn-cad-apply')?.addEventListener('click', async () => {
        if (!fp.draftDoc) return;
        try {
          const res = await api('/api/floorplan', {
            method: 'PUT',
            body: JSON.stringify({ floorplan: fp.draftDoc }),
          });
          setFloorplanPayload(res);
          closeCadModal();
          toast(`Floorplan updated from "${fp.draftDoc.sourceFileName || '2D CAD'}" (${res.floorplan.floors.length} floors)!`, 'ok');
        } catch (err) {
          toast(err.message, 'err');
        }
      });

      document.getElementById('btn-cad-sync-sysap')?.addEventListener('click', async () => {
        try {
          const res = await api('/api/floorplan/sync-sysap', { method: 'POST' });
          fp.uploadFiles = [];
          fp.draftDoc = res.floorplan;
          fp.draftDiag = res.diagnostics;
          renderCadPreview();
          toast('Generated multi-floor schematic from live SysAP REST floors — review & click Apply', 'info');
        } catch (err) {
          toast(err.message, 'err');
        }
      });

      document.getElementById('btn-cad-reset-default')?.addEventListener('click', async () => {
        if (!confirm('Reset floorplan back to the built-in 3-floor architectural blueprint?')) return;
        try {
          const res = await api('/api/floorplan', { method: 'DELETE' });
          setFloorplanPayload(res);
          closeCadModal();
          toast('Restored built-in 3-floor blueprint', 'info');
        } catch (err) {
          toast(err.message, 'err');
        }
      });
    }
  }

  return {
    init: initEvents,
    load: loadFloorplan,
    setPayload: setFloorplanPayload,
    render,
  };
}
