// Sonnenfolger SPA Controller
import { createHouseMapController } from './map.js';
import { createCurveEditor, formatMinute, renderSlatCrossSectionSvg } from './tracker.js';

const WEATHER_ICONS = {
  sunny: '☀️',
  partly_cloudy: '⛅',
  cloudy: '☁️',
  foggy: '🌫️',
  rainy: '🌧️',
  snowy: '❄️',
  stormy: '⛈️',
};

const SEASON_LABELS = {
  summer: '☀️ Sommer',
  winter: '❄️ Winter',
  transition: '🌤️ Übergang',
};

const MODE_LABELS = {
  fully_open: 'Vollständig öffnen',
  fully_closed: 'Vollständig schließen',
  closed_slat_tracking: 'Geschlossen + Anstellwinkel',
  custom_24h: 'Freier 0–24h Graph',
};

const $ = (id) => document.getElementById(id);

const app = {
  state: null,
  simulation: null,
  trackerSimulation: null,
  activeTab: 'live',
  selectedMapSideId: null,
  trackerSideId: null,
  trackerSeason: 'summer',
  trackerDateMode: 'today', // 'today' | 'summer' | 'winter'
  compassDateMode: 'today',
  scrubMinute: null, // null = live
  testMode: {
    active: false,
    dateIso: '',
    minuteOfDay: 720,
    weatherOverride: 'sunny',
    evaluation: null,
    playTimer: null,
    fetchTimer: null,
  },
  settingsHydrated: false,
  mapSideDirty: false,
  blindSaveInFlight: false,
  blindSavePendingSideId: null,
  lastCalibrationSig: '',
  logs: [],
};

let mapCtrl = null;
let curveEditor = null;

function escapeHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function toast(msg, type = 'info') {
  const el = document.createElement('div');
  el.className = `toast ${type}`;
  el.textContent = msg;
  $('toast-container').appendChild(el);
  setTimeout(() => el.remove(), 4200);
}

async function api(url, opts = {}) {
  const res = await fetch(url, {
    headers: { 'Content-Type': 'application/json', ...(opts.headers || {}) },
    ...opts,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return data;
}

function dateIsoForMode(mode) {
  const year = new Date().getFullYear();
  if (mode === 'spring') return `${year}-03-21`;
  if (mode === 'summer') return `${year}-06-21`;
  if (mode === 'autumn') return `${year}-09-21`;
  if (mode === 'winter') return `${year}-12-21`;
  return app.state?.evaluation?.dateIso || new Date().toISOString().slice(0, 10);
}

function getActiveEval() {
  if (app.testMode.active && app.testMode.evaluation) return app.testMode.evaluation;
  return app.state?.evaluation || null;
}

// Theme & Tabs
function initTheme() {
  const saved = localStorage.getItem('sf-theme') || 'dark';
  document.documentElement.setAttribute('data-theme', saved);
  $('btn-theme').addEventListener('click', () => {
    const next = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', next);
    localStorage.setItem('sf-theme', next);
    curveEditor?.redraw();
  });
}

function switchTab(name) {
  app.activeTab = name;
  document.querySelectorAll('.tab').forEach((b) => {
    const on = b.dataset.tab === name;
    b.classList.toggle('active', on);
    b.setAttribute('aria-selected', String(on));
  });
  document.querySelectorAll('.tab-panel').forEach((p) => {
    p.classList.toggle('active', p.id === `panel-${name}`);
  });
  if (name === 'map') {
    mapCtrl?.syncData({
      location: app.state?.config?.location,
      polygon: app.state?.config?.polygon,
      sides: app.state?.config?.sides,
      activeSideId: app.selectedMapSideId,
    });
    mapCtrl?.invalidate();
  } else if (name === 'tracker') {
    refreshTrackerView();
  } else if (name === 'live') {
    renderLive();
  }
}

function initTabs() {
  document.querySelectorAll('[data-tab]').forEach((b) => b.addEventListener('click', () => switchTab(b.dataset.tab)));
  document.querySelectorAll('[data-jump]').forEach((b) => b.addEventListener('click', () => switchTab(b.dataset.jump)));
}

// ===========================================================
// SOLAR COMPASS SVG (House Outline + Live Sun Ray + Facade Glow)
// ===========================================================
function renderSolarCompass() {
  const svg = $('solar-compass-svg');
  if (!svg || !app.state) return;

  const cfg = app.state.config;
  const sim = app.simulation;
  const liveEval = getActiveEval();
  const activeMinute = app.testMode.active
    ? app.testMode.minuteOfDay
    : app.scrubMinute !== null
      ? app.scrubMinute
      : liveEval?.minuteOfDay ?? 720;

  $('live-time-scrubber').value = String(Math.min(1440, Math.round(activeMinute / 5) * 5));
  $('live-time-label').textContent = app.testMode.active
    ? `🧪 ${formatMinute(activeMinute)}`
    : app.scrubMinute === null
      ? `Live (${formatMinute(activeMinute)})`
      : formatMinute(activeMinute);

  const simPt =
    sim?.points?.reduce((best, p) =>
      Math.abs(p.minute - activeMinute) < Math.abs(best.minute - activeMinute) ? p : best,
    ) || null;

  const useExactTestEval = app.testMode.active && app.testMode.evaluation;
  const sunAz = useExactTestEval ? app.testMode.evaluation.sun.azimuthDeg : simPt ? simPt.sunAzimuthDeg : liveEval?.sun?.azimuthDeg ?? 180;
  const sunEl = useExactTestEval ? app.testMode.evaluation.sun.elevationDeg : simPt ? simPt.sunElevationDeg : liveEval?.sun?.elevationDeg ?? 0;
  const isDay = sunEl > 0;

  const R = 152;
  const azToXY = (azDeg, radius) => {
    const rad = ((azDeg - 90) * Math.PI) / 180;
    return [Math.cos(rad) * radius, Math.sin(rad) * radius];
  };

  // Build sun arc path across daylight points
  const arcPts = (sim?.points || [])
    .filter((p) => p.sunElevationDeg > 0)
    .map((p) => {
      const r = R * (1 - Math.min(75, p.sunElevationDeg) / 105);
      const [x, y] = azToXY(p.sunAzimuthDeg, r);
      return `${x.toFixed(1)},${y.toFixed(1)}`;
    });

  // Project house polygon to center SVG coordinates
  let houseSvg = '';
  const poly = cfg.polygon || [];
  if (poly.length >= 3) {
    const refLat = poly.reduce((s, p) => s + p.lat, 0) / poly.length;
    const refLng = poly.reduce((s, p) => s + p.lng, 0) / poly.length;
    const mLat = 111320;
    const mLng = 111320 * Math.cos((refLat * Math.PI) / 180);
    const enu = poly.map((p) => ({ x: (p.lng - refLng) * mLng, y: -(p.lat - refLat) * mLat })); // SVG y down = South
    const maxAbs = Math.max(1, ...enu.map((p) => Math.max(Math.abs(p.x), Math.abs(p.y))));
    const scale = 68 / maxAbs;
    const ptsStr = enu.map((p) => `${(p.x * scale).toFixed(1)},${(p.y * scale).toFixed(1)}`).join(' ');
    houseSvg += `<polygon points="${ptsStr}" fill="rgba(56,189,248,0.14)" stroke="rgba(148,163,184,0.35)" stroke-width="1.5" />`;

    cfg.sides.forEach((side, idx) => {
      const a = enu[idx % enu.length];
      const b = enu[(idx + 1) % enu.length];
      const evalSide = useExactTestEval ? app.testMode.evaluation.sides?.find((x) => x.sideId === side.id) : null;
      const sSim = simPt?.sides?.[side.id];
      const hit = Boolean(evalSide ? evalSide.incidence?.isSunOnFacade : sSim?.isSunOnFacade);
      const x1 = a.x * scale;
      const y1 = a.y * scale;
      const x2 = b.x * scale;
      const y2 = b.y * scale;
      const mx = (x1 + x2) / 2;
      const my = (y1 + y2) / 2;
      const effAz = side.invertNormal ? (side.azimuthDeg + 180) % 360 : side.azimuthDeg;
      const [nx, ny] = azToXY(effAz, 16);
      houseSvg += `
        <line x1="${x1.toFixed(1)}" y1="${y1.toFixed(1)}" x2="${x2.toFixed(1)}" y2="${y2.toFixed(1)}"
              stroke="${side.color}" stroke-width="${hit ? 6 : 3.5}" stroke-linecap="round"
              opacity="${hit ? 1 : 0.65}" />
        <line x1="${mx.toFixed(1)}" y1="${my.toFixed(1)}" x2="${(mx + nx).toFixed(1)}" y2="${(my + ny).toFixed(1)}"
              stroke="${side.color}" stroke-width="1.8" stroke-dasharray="2 2" />
      `;
    });
  } else {
    houseSvg = `<rect x="-32" y="-24" width="64" height="48" rx="6" fill="rgba(148,163,184,0.12)" stroke="rgba(148,163,184,0.35)" stroke-dasharray="4 3" />
                <text x="0" y="4" text-anchor="middle" font-size="10" fill="#94a3b8">Kein Umriss</text>`;
  }

  const sunRadius = isDay ? R * (1 - Math.min(75, sunEl) / 105) : R + 8;
  const [sx, sy] = azToXY(sunAz, sunRadius);

  svg.innerHTML = `
    <circle cx="0" cy="0" r="${R}" fill="rgba(15,23,42,0.35)" stroke="rgba(148,163,184,0.22)" stroke-width="1.5" />
    <circle cx="0" cy="0" r="${Math.round(R * 0.66)}" fill="none" stroke="rgba(148,163,184,0.12)" stroke-dasharray="3 3" />
    <circle cx="0" cy="0" r="${Math.round(R * 0.33)}" fill="none" stroke="rgba(148,163,184,0.12)" stroke-dasharray="3 3" />
    <line x1="0" y1="-${R}" x2="0" y2="${R}" stroke="rgba(148,163,184,0.12)" />
    <line x1="-${R}" y1="0" x2="${R}" y2="0" stroke="rgba(148,163,184,0.12)" />
    <text x="0" y="-${R + 10}" text-anchor="middle" font-size="12" font-weight="800" fill="#f1f5f9">N</text>
    <text x="${R + 14}" y="4" text-anchor="middle" font-size="12" font-weight="800" fill="#94a3b8">O</text>
    <text x="0" y="${R + 18}" text-anchor="middle" font-size="12" font-weight="800" fill="#f59e0b">S</text>
    <text x="-${R + 14}" y="4" text-anchor="middle" font-size="12" font-weight="800" fill="#94a3b8">W</text>
    ${arcPts.length > 1 ? `<polyline points="${arcPts.join(' ')}" fill="none" stroke="#f59e0b" stroke-width="2.2" stroke-dasharray="5 3" opacity="0.65" />` : ''}
    ${isDay ? `<line x1="${sx.toFixed(1)}" y1="${sy.toFixed(1)}" x2="0" y2="0" stroke="#fbbf24" stroke-width="2" stroke-dasharray="4 3" opacity="0.7" />` : ''}
    ${houseSvg}
    <circle cx="${sx.toFixed(1)}" cy="${sy.toFixed(1)}" r="${isDay ? 11 : 7}" fill="${isDay ? '#f59e0b' : '#475569'}" stroke="#fff" stroke-width="2" />
    <text x="0" y="${R - 14}" text-anchor="middle" font-size="11" fill="#94a3b8">
      Az ${sunAz.toFixed(0)}° · Höhe ${sunEl.toFixed(1)}° ${simPt ? `· ${simPt.directWm2} W/m²` : ''}
    </text>
  `;

  renderLiveSidesSummary(simPt);
}

function renderLiveSidesSummary(simPt) {
  const wrap = $('live-sides-summary');
  const cfg = app.state?.config;
  const activeEval = getActiveEval();
  const evalSides = activeEval?.sides || [];
  if (!cfg?.sides?.length) {
    wrap.innerHTML = '<div class="empty-inline">Noch keine Fassadenseiten vorhanden.</div>';
    return;
  }

  wrap.innerHTML = cfg.sides
    .map((side) => {
      const liveS = evalSides.find((x) => x.sideId === side.id);
      const sSim = !app.testMode.active && app.scrubMinute !== null ? simPt?.sides?.[side.id] : null;
      const isHit = sSim ? sSim.isSunOnFacade : liveS?.incidence?.isSunOnFacade;
      const incDeg = sSim ? sSim.incidenceAngleDeg : liveS?.incidence?.incidenceAngleDeg ?? 90;
      const wm2 = sSim ? sSim.effectiveIrradianceWm2 : liveS?.incidence?.effectiveIrradianceWm2 ?? 0;
      const pos = sSim ? sSim.targetPositionPct : liveS?.targetPositionPct ?? 0;
      const slat = sSim ? sSim.targetSlatPct : liveS?.targetSlatPct ?? 0;
      const effAz = side.invertNormal ? (side.azimuthDeg + 180) % 360 : side.azimuthDeg;

      return `
        <div class="side-sum-row" style="border-left-color:${side.color}">
          <div>
            <div class="side-sum-title">${escapeHtml(side.name)} <span class="muted small">(${Math.round(effAz)}°)</span></div>
            <div class="side-sum-meta">
              ${isHit ? `☀️ Sonne aktiv · θ=${incDeg}° · ${wm2} W/m²` : `Schatten / kein direkter Einfall · ${wm2} W/m²`}
              · ${side.blindKeys.length} Jalousie${side.blindKeys.length === 1 ? '' : 'n'}
            </div>
          </div>
          <div class="side-sum-targets">
            <span class="badge badge-sky">Behang ${pos}%</span>
            <span class="badge badge-sun">Lamelle ${slat}%</span>
          </div>
        </div>
      `;
    })
    .join('');
}

// ===========================================================
// RENDER GLOBAL + TAB 1 LIVE
// ===========================================================
function renderGlobalHeader() {
  const s = app.state;
  if (!s) return;

  const sys = s.sysap;
  const sysChip = $('chip-sysap');
  if (sys.status === 'connected') {
    sysChip.textContent = `SysAP: ${sys.blindCount} Jalousien${sys.wsConnected ? ' · WS' : ''}`;
    sysChip.className = 'chip chip-ok';
  } else if (sys.status === 'unconfigured') {
    sysChip.textContent = 'SysAP: Nicht konfiguriert';
    sysChip.className = 'chip chip-warn';
  } else {
    sysChip.textContent = `SysAP: ${sys.status}`;
    sysChip.className = 'chip chip-danger';
  }

  const w = s.weather?.current;
  const wChip = $('chip-weather');
  if (w) {
    wChip.textContent = `${WEATHER_ICONS[w.condition] || '🌤️'} ${w.temperatureC}°C · ${w.directWm2} W/m²`;
    wChip.className = w.isSunny ? 'chip chip-warn' : 'chip chip-sky';
  }

  const auto = s.config.automation;
  const aChip = $('chip-auto');
  if (!auto.enabled) {
    aChip.textContent = 'Automatik: AUS';
    aChip.className = 'chip';
  } else if (auto.dryRun) {
    aChip.textContent = 'Automatik: Dry-Run';
    aChip.className = 'chip chip-warn';
  } else {
    aChip.textContent = 'Automatik: LIVE';
    aChip.className = 'chip chip-ok';
  }

  $('badge-sides').textContent = String(s.config.sides?.length || 0);
  $('setup-banner').classList.toggle('hidden', (s.config.sides?.length || 0) > 0);

  const safety = s.evaluation?.safetyAlert;
  const sb = $('safety-banner');
  if (safety?.active) {
    sb.textContent = `⚠️ ${safety.reason}`;
    sb.classList.remove('hidden');
  } else {
    sb.classList.add('hidden');
  }
}

function renderLive() {
  const s = app.state;
  if (!s) return;
  const cfg = s.config;
  const ev = getActiveEval();
  const w = s.weather;

  $('toggle-auto-enabled').checked = Boolean(cfg.automation.enabled);
  $('toggle-dry-run').checked = Boolean(cfg.automation.dryRun);
  $('toggle-test-mode').checked = Boolean(app.testMode.active);
  $('test-mode-panel').classList.toggle('hidden', !app.testMode.active);
  $('select-season-mode').value = cfg.automation.seasonMode;
  const minUpd = cfg.automation.minUpdateIntervalMinutes ?? 60;
  $('chip-update-limit').textContent = minUpd > 0 ? `⏱ Limit: ${minUpd} min` : '⏱ Limit: aus';

  if (app.testMode.active && ev) {
    $('test-mode-badge').textContent = `${ev.dateIso} · ${formatMinute(ev.minuteOfDay)} · ${SEASON_LABELS[ev.activeSeason] || ev.activeSeason}`;
    $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
    $('test-time-slider').value = String(app.testMode.minuteOfDay);
  }

  if (ev) {
    $('kpi-sun-pos').textContent = `${app.testMode.active ? '🧪 ' : ''}${ev.sun.azimuthDeg.toFixed(1)}° / ${ev.sun.elevationDeg.toFixed(1)}°`;
    const sr = ev.daySummary.sunriseMinute !== null ? formatMinute(ev.daySummary.sunriseMinute) : '—';
    const ss = ev.daySummary.sunsetMinute !== null ? formatMinute(ev.daySummary.sunsetMinute) : '—';
    $('kpi-sun-times').textContent = `Aufgang ${sr} · Mittag ${formatMinute(ev.daySummary.solarNoonMinute)} · Untergang ${ss}`;
    $('kpi-active-season').textContent = `${app.testMode.active ? 'Test-Saison' : 'Aktive Saison'}: ${SEASON_LABELS[ev.activeSeason] || ev.activeSeason}`;
  }

  if (app.testMode.active && ev) {
    $('kpi-weather-cond').textContent = `${WEATHER_ICONS[ev.weatherCondition] || '🌤️'} ${ev.weatherLabel}`;
    $('kpi-weather-rad').textContent = `Klarhimmel DNI ${ev.sun.clearSkyDniWm2} W/m² · GHI ${ev.sun.clearSkyGhiWm2} W/m² (Simuliert)`;
  } else if (w) {
    const c = w.current;
    $('kpi-weather-cond').textContent = `${WEATHER_ICONS[c.condition] || '🌤️'} ${c.conditionLabel}`;
    $('kpi-weather-rad').textContent = `Direkt ${c.directWm2} W/m² · DNI ${c.dniWm2} W/m² · Wolken ${c.cloudCoverPct}% · Wind ${c.windSpeedKmh} km/h`;
  }

  if (w) {
    $('weather-provider-label').textContent = `${w.providerUsed} · Aktualisiert ${new Date(w.fetchedAt).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}`;

    const curHr = ev ? Math.floor(ev.minuteOfDay / 60) : new Date().getHours();
    $('weather-hourly-strip').innerHTML = (w.hourly || [])
      .map(
        (h) => `
        <div class="wh-cell ${h.hour === curHr ? 'is-now' : ''}" title="${escapeHtml(h.conditionLabel)} · Wolken ${h.cloudCoverPct}% · Wind ${h.windSpeedKmh} km/h">
          <span>${String(h.hour).padStart(2, '0')}h</span>
          <span class="wh-icon">${WEATHER_ICONS[h.condition] || '🌤️'}</span>
          <span>${Math.round(h.temperatureC)}°</span>
          <span class="wh-rad">${h.directWm2}W</span>
        </div>`,
      )
      .join('');
  }

  const lw = s.localWeather;
  if (lw) {
    $('kpi-local-lux').textContent = lw.lux !== undefined ? `${Math.round(lw.lux).toLocaleString()} lx` : 'Verbunden';
    const parts = [];
    if (lw.outdoorTempC !== undefined) parts.push(`${lw.outdoorTempC.toFixed(1)} °C`);
    if (lw.windSpeedMs !== undefined) parts.push(`Wind ${(lw.windSpeedMs * 3.6).toFixed(0)} km/h`);
    if (lw.windAlarm) parts.push('⚠️ WINDALARM');
    if (lw.rainAlarm) parts.push('🌧️ REGEN');
    if (lw.frostAlarm) parts.push('❄️ FROST');
    $('kpi-local-meta').textContent = parts.join(' · ') || 'SysAP Wetterstation aktiv';
  } else {
    $('kpi-local-lux').textContent = '—';
    $('kpi-local-meta').textContent = 'Nur Internet-Wetter aktiv';
  }

  if (cfg.location.bergfexUrl) {
    $('link-bergfex').href = cfg.location.bergfexUrl;
  }

  const assignedKeys = new Set(cfg.sides.flatMap((side) => side.blindKeys));
  $('kpi-active-blinds').textContent = `${assignedKeys.size} / ${s.blinds.length} zugeordnet`;

  renderSolarCompass();
  renderLiveBlinds();
}

function renderLiveBlinds() {
  const wrap = $('live-blinds-container');
  const activeEval = getActiveEval();
  const sides = activeEval?.sides || [];
  const allDecisions = sides.flatMap((s) => s.blinds);
  const overrideCount = Object.keys(app.state?.manualOverrides || {}).length;
  $('btn-clear-all-overrides').classList.toggle('hidden', overrideCount === 0);

  if (!allDecisions.length) {
    wrap.innerHTML =
      '<div class="empty-inline">Noch keine Jalousien einer Fassadenseite zugeordnet. Öffne <b>1. Karte &amp; Jalousien</b>, um Jalousien zuzuweisen.</div>';
    return;
  }

  wrap.innerHTML = allDecisions
    .map((d) => {
      const cooldownMins =
        d.nextUpdateAt ? Math.max(1, Math.ceil((new Date(d.nextUpdateAt).getTime() - Date.now()) / 60000)) : 0;
      const actionBadge = app.testMode.active
        ? '<span class="badge badge-test">🧪 Test-Ziel</span>'
        : d.action === 'apply'
          ? '<span class="badge badge-ok">Gesendet</span>'
          : d.action === 'safety_retract'
            ? '<span class="badge badge-danger">Schutzfahrt</span>'
            : d.action === 'skip_cooldown'
              ? `<span class="badge badge-sun" title="Update-Limit aktiv">⏳ Intervall (${cooldownMins} min)</span>`
              : d.action === 'skip_manual_override'
                ? '<span class="badge badge-sun">Manuell pausiert</span>'
                : d.action === 'skip_offline'
                  ? '<span class="badge badge-danger">Offline</span>'
                  : d.action === 'skip_disabled'
                    ? '<span class="badge">Deaktiviert</span>'
                    : d.action === 'dry_run'
                      ? '<span class="badge badge-sky">Vorschau</span>'
                      : '<span class="badge badge-ok">Im Ziel</span>';

      return `
        <div class="blind-live-card">
          <div class="blind-live-top">
            <div>
              <div class="blind-live-name">${escapeHtml(d.blindName)}</div>
              <div class="muted small">${escapeHtml(d.sideName)}${d.roomName ? ` · ${escapeHtml(d.roomName)}` : ''}</div>
            </div>
            <div style="display:flex;gap:4px;flex-wrap:wrap;justify-content:flex-end">
              ${d.supportsSlatTilt ? '<span class="badge badge-sun">Anstellwinkel ✓</span>' : '<span class="badge">Nur Höhe</span>'}
              ${actionBadge}
            </div>
          </div>

          <div class="blind-bars">
            <div class="bar-row">
              <span>Behang</span>
              <div class="bar-track">
                <div class="bar-fill" style="width:${d.currentPositionPct}%"></div>
                <div class="bar-target-pin" style="left:${d.targetPositionPct}%" title="Ziel: ${d.targetPositionPct}%"></div>
              </div>
              <span style="text-align:right">${d.currentPositionPct}% → <b>${d.targetPositionPct}%</b></span>
            </div>
            ${
              d.supportsSlatTilt
                ? `
              <div class="bar-row">
                <span>Lamelle</span>
                <div class="bar-track">
                  <div class="bar-fill is-slat" style="width:${d.currentSlatPct}%"></div>
                  <div class="bar-target-pin" style="left:${d.targetSlatPct ?? 0}%" title="Ziel: ${d.targetSlatPct ?? 0}%"></div>
                </div>
                <span style="text-align:right">${d.currentSlatPct}% → <b>${d.targetSlatPct ?? 0}%</b></span>
              </div>`
                : ''
            }
          </div>

          <div class="muted small">${escapeHtml(d.reason)}</div>

          <div class="blind-live-foot">
            <div style="display:flex;gap:5px">
              <button class="btn btn-xs btn-secondary" data-blind-cmd="open" data-key="${escapeHtml(d.channelKey)}">Auf</button>
              <button class="btn btn-xs btn-secondary" data-blind-cmd="close" data-key="${escapeHtml(d.channelKey)}">Zu</button>
              <button class="btn btn-xs btn-primary" data-blind-cmd="apply-target" data-key="${escapeHtml(d.channelKey)}" data-pos="${d.targetPositionPct}" data-slat="${d.targetSlatPct ?? ''}">Ziel fahren</button>
            </div>
            ${
              d.manualOverrideUntil
                ? `<button class="btn btn-xs btn-secondary" data-clear-override="${escapeHtml(d.channelKey)}">Pause aufheben</button>`
                : ''
            }
          </div>
        </div>
      `;
    })
    .join('');
}

// ===========================================================
// TAB 2: MAP & SIDE-TO-BLIND ASSIGNMENT
// ===========================================================
function renderMapSidebar() {
  const sides = app.state?.config?.sides || [];
  const blinds = app.state?.blinds || [];
  const pillsWrap = $('map-sides-pills');
  const editor = $('map-side-editor');
  const empty = $('map-side-empty');

  if (!sides.length) {
    pillsWrap.innerHTML = '';
    editor.classList.add('hidden');
    empty.classList.remove('hidden');
    return;
  }

  empty.classList.add('hidden');
  editor.classList.remove('hidden');

  if (!app.selectedMapSideId || !sides.some((s) => s.id === app.selectedMapSideId)) {
    app.selectedMapSideId = sides[0].id;
  }

  pillsWrap.innerHTML = sides
    .map(
      (side) => `
      <button class="side-pill ${side.id === app.selectedMapSideId ? 'active' : ''}" data-pick-map-side="${escapeHtml(side.id)}">
        <span class="side-dot" style="background:${side.color}"></span>
        <span>${escapeHtml(side.name)}</span>
        <span class="muted">(${side.blindKeys.length})</span>
      </button>`,
    )
    .join('');

  const active = sides.find((s) => s.id === app.selectedMapSideId);
  if (!active) return;

  const effAz = active.invertNormal ? (active.azimuthDeg + 180) % 360 : active.azimuthDeg;
  $('side-edit-name').value = active.name;
  $('side-edit-azimuth').textContent = `${effAz.toFixed(1)}° (${active.lengthMeters} m)`;
  $('side-edit-fov').value = String(active.fovHalfDeg);
  $('side-edit-minelev').value = String(active.minElevationDeg);
  $('side-edit-slatratio').value = String(active.slatRatio);
  $('side-edit-enabled').checked = Boolean(active.enabled);

  const selectedSet = new Set(active.blindKeys);
  const assignedElsewhere = new Map();
  sides.forEach((s) => {
    if (s.id === active.id) return;
    s.blindKeys.forEach((k) => assignedElsewhere.set(k, s.name));
  });

  $('side-blind-count').textContent = `${selectedSet.size} ausgewählt`;
  if (!blinds.length) {
    $('side-blinds-checklist').innerHTML =
      '<div class="empty-inline">Keine Jalousien vom SysAP geladen. Prüfe das SysAP Login unter Einstellungen.</div>';
  } else {
    $('side-blinds-checklist').innerHTML = blinds
      .map((b) => {
        const checked = selectedSet.has(b.key);
        const other = assignedElsewhere.get(b.key);
        return `
          <label class="blind-check-row ${checked ? 'is-checked' : ''}">
            <div class="blind-check-left">
              <input type="checkbox" class="side-blind-cb" value="${escapeHtml(b.key)}" ${checked ? 'checked' : ''} />
              <div>
                <div class="blind-check-name">${escapeHtml(b.name)}</div>
                <div class="blind-check-sub">
                  ${escapeHtml(b.roomName || 'Ohne Raum')} · ${escapeHtml(b.serial)}/${escapeHtml(b.channelId)}
                  ${other ? ` · auch auf "${escapeHtml(other)}"` : ''}
                </div>
              </div>
            </div>
            <div style="display:flex;gap:4px">
              ${b.supportsSlatTilt ? '<span class="badge badge-sun">Anstellwinkel ✓</span>' : '<span class="badge">Nur Höhe</span>'}
            </div>
          </label>`;
      })
      .join('');
  }
}

// ===========================================================
// TAB 3: 24h TRACKER & SEASON RULES
// ===========================================================
async function refreshTrackerView() {
  const sides = app.state?.config?.sides || [];
  const hasSides = sides.length > 0;
  $('tracker-empty-notice').classList.toggle('hidden', hasSides);
  $('tracker-workspace').classList.toggle('hidden', !hasSides);
  if (!hasSides) return;

  if (!app.trackerSideId || !sides.some((s) => s.id === app.trackerSideId)) {
    app.trackerSideId = app.selectedMapSideId || sides[0].id;
  }

  const sel = $('tracker-side-select');
  sel.innerHTML = sides
    .map((s) => `<option value="${escapeHtml(s.id)}" ${s.id === app.trackerSideId ? 'selected' : ''}>${escapeHtml(s.name)} (${Math.round(s.invertNormal ? (s.azimuthDeg + 180) % 360 : s.azimuthDeg)}°)</option>`)
    .join('');

  const side = sides.find((s) => s.id === app.trackerSideId);
  if (!side) return;
  const rule = side.seasons[app.trackerSeason];

  // Capability hint for blinds on this side
  const blinds = side.blindKeys.map((k) => app.state.blinds.find((b) => b.key === k)).filter(Boolean);
  const slatBlinds = blinds.filter((b) => b.supportsSlatTilt).length;
  const nonSlatBlinds = blinds.length - slatBlinds;
  $('tracker-side-caps').textContent =
    blinds.length === 0
      ? 'Hinweis: Dieser Seite sind noch keine Jalousien zugeordnet.'
      : `${blinds.length} Jalousie(n) zugeordnet: ${slatBlinds}× mit Anstellwinkel (Lamellen), ${nonSlatBlinds}× nur Behanghöhe.`;

  // Hydrate rule form inputs
  document.querySelectorAll('input[name="rule-mode"]').forEach((r) => {
    r.checked = r.value === rule.mode;
  });
  $('rule-slat-strategy').value = rule.slatStrategy;
  $('rule-closed-pos').value = String(rule.closedPosition);
  $('rule-linear-min').value = String(rule.linearMinSlat);
  $('rule-linear-max').value = String(rule.linearMaxSlat);
  $('rule-nonslat-fallback').value = rule.nonSlatFallback;
  $('rule-respect-weather').checked = Boolean(rule.respectWeather);
  $('rule-min-irradiance').value = String(rule.minIrradianceWm2);
  $('rule-cloudy-action').value = rule.cloudyAction;
  $('slat-strategy-box').classList.toggle('hidden', rule.mode !== 'closed_slat_tracking');

  // Fetch 24h simulation for the selected date & season
  try {
    const dateIso = dateIsoForMode(app.trackerDateMode);
    app.trackerSimulation = await api(`/api/simulate?date=${encodeURIComponent(dateIso)}&season=${app.trackerSeason}`);
  } catch {
    app.trackerSimulation = app.simulation;
  }

  curveEditor.setData({
    posCurve: rule.positionCurve,
    slCurve: rule.slatCurve,
    simulation: app.trackerSimulation,
    activeSideId: side.id,
    currentMinute: app.state.evaluation?.minuteOfDay ?? null,
  });
  $('curve-interp-select').value = curveEditor.getActiveInterpolation();

  // Default slat cross-section preview at solar noon or current minute
  const refMin = app.state.evaluation?.minuteOfDay ?? 720;
  const simPt = app.trackerSimulation?.points?.find((p) => p.minute === Math.round(refMin / 15) * 15)?.sides?.[side.id];
  updateSlatPreview(simPt?.targetPositionPct ?? 100, simPt?.targetSlatPct ?? 45, simPt);
}

function updateSlatPreview(posPct, slatPct, simPt) {
  renderSlatCrossSectionSvg($('slat-preview-svg'), {
    positionPct: posPct,
    slatPct,
    profileAngleDeg: simPt?.profileAngleDeg ?? 35,
    isSunOnFacade: simPt ? simPt.isSunOnFacade : true,
  });
  $('prev-pos-val').textContent = `${posPct}%`;
  $('prev-slat-val').textContent = `${slatPct}% (${Math.round((slatPct / 100) * 86)}°)`;
  $('prev-inc-val').textContent = simPt ? `${simPt.incidenceAngleDeg}°` : '—';
  $('prev-prof-val').textContent = simPt ? `${simPt.profileAngleDeg}°` : '—';
}

function collectTrackerRulePatch() {
  const mode = document.querySelector('input[name="rule-mode"]:checked')?.value || 'closed_slat_tracking';
  const curves = curveEditor.getCurves();
  return {
    mode,
    slatStrategy: $('rule-slat-strategy').value,
    closedPosition: Number($('rule-closed-pos').value) || 100,
    linearMinSlat: Number($('rule-linear-min').value) || 0,
    linearMaxSlat: Number($('rule-linear-max').value) || 90,
    nonSlatFallback: $('rule-nonslat-fallback').value,
    respectWeather: $('rule-respect-weather').checked,
    minIrradianceWm2: Number($('rule-min-irradiance').value) || 0,
    cloudyAction: $('rule-cloudy-action').value,
    positionCurve: curves.positionCurve,
    slatCurve: curves.slatCurve,
  };
}

// ===========================================================
// TAB 4: SETTINGS & LOGS
// ===========================================================
function renderSettings() {
  const s = app.state;
  if (!s) return;
  const cfg = s.config;

  const chip = $('settings-sysap-chip');
  chip.textContent = s.sysap.status === 'connected' ? `Verbunden (${s.sysap.sysapName})` : s.sysap.status;
  chip.className = s.sysap.status === 'connected' ? 'chip chip-ok' : 'chip chip-warn';

  if (!app.settingsHydrated) {
    app.settingsHydrated = true;
    $('input-sysap-host').value = cfg.sysap.host || '';
    $('input-sysap-protocol').value = cfg.sysap.protocol || 'http';
    $('input-sysap-port').value = String(cfg.sysap.port || 80);
    $('input-sysap-poll').value = String(cfg.sysap.pollFallbackSeconds || 300);
    $('input-sysap-user').value = cfg.sysap.username || '';

    $('input-weather-provider').value = cfg.weather.provider;
    $('input-weather-refresh').value = String(cfg.weather.refreshMinutes);
    $('input-geosphere-station').value = cfg.weather.geosphereStationId || '11035';
    $('input-cloudy-pct').value = String(cfg.weather.cloudyCoverThresholdPct);
    $('input-lux-sunny').value = String(cfg.weather.localLuxSunnyThreshold);
    $('input-use-local-lux').checked = Boolean(cfg.weather.useLocalLux);
    $('input-bergfex-url').value = cfg.location.bergfexUrl || '';
    $('input-gmaps-key').value = cfg.location.googleMapsApiKey || '';

    $('input-min-update-min').value = String(cfg.automation.minUpdateIntervalMinutes ?? 60);
    $('input-eval-sec').value = String(cfg.automation.evalIntervalSeconds);
    $('input-deadband').value = String(cfg.automation.minChangeDeltaPct);
    $('input-hysteresis').value = String(cfg.automation.weatherHysteresisMinutes);
    $('input-manual-pause').value = String(cfg.automation.manualOverrideMinutes);
    $('input-wind-limit').value = String(cfg.automation.windSpeedLimitKmh);
    $('input-wind-protect').checked = Boolean(cfg.automation.windProtectionEnabled);
    $('input-rain-protect').checked = Boolean(cfg.automation.rainProtectionEnabled);
    $('input-frost-protect').checked = Boolean(cfg.automation.frostProtectionEnabled);
    $('input-night-close').checked = Boolean(cfg.automation.nightCloseEnabled);
    $('log-level-select').value = s.logLevel || 'info';
  }

  // Calibration table (only rebuild when blinds/calibration actually changed)
  const calSig = JSON.stringify((s.blinds || []).map((b) => [b.key, b.name, b.supportsSlatTilt, cfg.blindCalibration?.[b.key] || null]));
  if (calSig !== app.lastCalibrationSig) {
    app.lastCalibrationSig = calSig;
    const tbody = $('calibration-tbody');
    tbody.innerHTML = (s.blinds || [])
      .map((b) => {
        const cal = cfg.blindCalibration?.[b.key] || {};
        return `
          <tr>
            <td>
              <strong>${escapeHtml(b.name)}</strong>
              <div class="muted small">${escapeHtml(b.roomName || '—')} · ${escapeHtml(b.key)}</div>
            </td>
            <td>${b.supportsSlatTilt ? '<span class="badge badge-sun">Ja</span>' : '<span class="badge">Nein</span>'}</td>
            <td><input type="checkbox" data-cal-key="${escapeHtml(b.key)}" data-cal-field="disabled" ${cal.disabled ? 'checked' : ''} /></td>
            <td><input type="checkbox" data-cal-key="${escapeHtml(b.key)}" data-cal-field="invertPosition" ${cal.invertPosition ? 'checked' : ''} /></td>
            <td><input type="checkbox" data-cal-key="${escapeHtml(b.key)}" data-cal-field="invertSlat" ${cal.invertSlat ? 'checked' : ''} ${b.supportsSlatTilt ? '' : 'disabled'} /></td>
          </tr>`;
      })
      .join('');
  }
}

function renderLogs() {
  const q = $('log-search').value.trim().toLowerCase();
  const vp = $('logs-viewport');
  const filtered = q
    ? app.logs.filter((e) => `${e.component} ${e.message} ${JSON.stringify(e.meta || '')}`.toLowerCase().includes(q))
    : app.logs;
  vp.innerHTML = filtered
    .slice(-500)
    .map(
      (e) =>
        `<div class="log-line"><span class="log-ts">${escapeHtml(e.timestamp.slice(11, 23))}</span> <span class="log-lvl-${escapeHtml(e.level)}">[${escapeHtml(e.level.toUpperCase())}]</span> <span class="log-comp">[${escapeHtml(e.component)}]</span> ${escapeHtml(e.message)}</div>`,
    )
    .join('');
  $('badge-logs').textContent = String(app.logs.length);
  if ($('log-autoscroll').checked) vp.scrollTop = vp.scrollHeight;
}

// ===========================================================
// WIRE EVENTS & LIVE SSE
// ===========================================================
async function loadSimulationForCompass() {
  const dateIso = app.testMode.active && app.testMode.dateIso ? app.testMode.dateIso : dateIsoForMode(app.compassDateMode);
  const weatherParam = app.testMode.active ? `&weather=${encodeURIComponent(app.testMode.weatherOverride)}` : '';
  app.simulation = await api(`/api/simulate?date=${encodeURIComponent(dateIso)}${weatherParam}`);
  renderSolarCompass();
}

function stopTestPlayback() {
  if (app.testMode.playTimer) {
    clearInterval(app.testMode.playTimer);
    app.testMode.playTimer = null;
  }
  const btn = $('btn-test-play');
  if (btn) btn.textContent = '▶ Play';
}

async function runTestEvaluation(applyToBlinds = false) {
  if (!app.testMode.active) return;
  const dateIso = app.testMode.dateIso || dateIsoForMode('today');
  try {
    const res = await api('/api/test/evaluate', {
      method: 'POST',
      body: JSON.stringify({
        dateIso,
        minuteOfDay: app.testMode.minuteOfDay,
        weatherOverride: app.testMode.weatherOverride,
        applyToBlinds,
      }),
    });
    app.testMode.evaluation = res.evaluation;
    if (res.state) {
      app.state = res.state;
      renderGlobalHeader();
    }
    renderLive();
    if (applyToBlinds) {
      toast(
        `Test-Stand (${dateIso} ${formatMinute(app.testMode.minuteOfDay)}) an ${res.evaluation.appliedCount} Jalousie(n) gesendet!`,
        'ok',
      );
    }
  } catch (err) {
    toast(`Test-Auswertung fehlgeschlagen: ${err.message}`, 'err');
  }
}

function scheduleTestEval() {
  $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
  renderSolarCompass();
  if (app.testMode.fetchTimer) clearTimeout(app.testMode.fetchTimer);
  app.testMode.fetchTimer = setTimeout(() => {
    app.testMode.fetchTimer = null;
    runTestEvaluation(false);
  }, 55);
}

async function setTestModeActive(active) {
  app.testMode.active = Boolean(active);
  if (!app.testMode.active) {
    stopTestPlayback();
    app.testMode.evaluation = null;
    app.scrubMinute = null;
    await loadSimulationForCompass();
    renderLive();
    return;
  }
  if (!app.testMode.dateIso) {
    app.testMode.dateIso = dateIsoForMode('today');
    app.testMode.minuteOfDay = app.state?.evaluation?.minuteOfDay ?? 720;
  }
  $('test-date-input').value = app.testMode.dateIso;
  $('test-time-slider').value = String(app.testMode.minuteOfDay);
  $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
  $('test-weather-select').value = app.testMode.weatherOverride;
  await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
}

function applyNewState(nextState, opts = {}) {
  const fromSse = Boolean(opts.fromSse);
  const prevBlindCount = app.state?.blinds?.length ?? -1;
  const prevSideCount = app.state?.config?.sides?.length ?? -1;
  app.state = nextState;
  renderGlobalHeader();
  renderLive();
  renderSettings();

  // Never clobber in-progress blind checkboxes, form edits, or map drawing on background SSE ticks!
  const editingMapForm =
    app.mapSideDirty ||
    app.blindSaveInFlight ||
    Boolean(document.activeElement && $('map-side-editor')?.contains(document.activeElement));

  const structureChanged =
    (nextState.blinds?.length ?? 0) !== prevBlindCount || (nextState.config?.sides?.length ?? 0) !== prevSideCount;

  if (!fromSse || (!editingMapForm && (app.activeTab !== 'map' || structureChanged))) {
    renderMapSidebar();
  }

  if (!fromSse && app.activeTab === 'map') {
    mapCtrl?.syncData({
      location: nextState.config.location,
      polygon: nextState.config.polygon,
      sides: nextState.config.sides,
      activeSideId: app.selectedMapSideId,
    });
  }
}

function initEvents() {
  // Live control strip
  $('toggle-auto-enabled').addEventListener('change', async (e) => {
    try {
      const next = await api('/api/automation/config', { method: 'PUT', body: JSON.stringify({ enabled: e.target.checked }) });
      applyNewState(next);
      toast(`Automatik ${e.target.checked ? 'aktiviert' : 'deaktiviert'}`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('toggle-dry-run').addEventListener('change', async (e) => {
    try {
      const next = await api('/api/automation/config', { method: 'PUT', body: JSON.stringify({ dryRun: e.target.checked }) });
      applyNewState(next);
      toast(e.target.checked ? 'Dry-Run Vorschau aktiv (keine Befehle gesendet)' : 'LIVE-Modus aktiv!', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  // Test Mode Controls (Date picker + Time slider + Weather simulation + Timelapse + Apply)
  $('toggle-test-mode').addEventListener('change', (e) => {
    setTestModeActive(e.target.checked);
  });

  $('btn-test-exit').addEventListener('click', () => {
    setTestModeActive(false);
  });

  $('test-date-input').addEventListener('change', async (e) => {
    if (!e.target.value) return;
    app.testMode.dateIso = e.target.value;
    document.querySelectorAll('#test-date-presets .seg-btn').forEach((b) => b.classList.remove('active'));
    await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
  });

  $('test-date-presets').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-test-date]');
    if (!btn) return;
    app.testMode.dateIso = dateIsoForMode(btn.dataset.testDate);
    $('test-date-input').value = app.testMode.dateIso;
    document.querySelectorAll('#test-date-presets .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
  });

  $('test-weather-select').addEventListener('change', async (e) => {
    app.testMode.weatherOverride = e.target.value;
    await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
  });

  $('test-time-slider').addEventListener('input', (e) => {
    stopTestPlayback();
    app.testMode.minuteOfDay = Number(e.target.value);
    scheduleTestEval();
  });

  $('btn-test-minus15').addEventListener('click', () => {
    stopTestPlayback();
    app.testMode.minuteOfDay = Math.max(0, app.testMode.minuteOfDay - 15);
    $('test-time-slider').value = String(app.testMode.minuteOfDay);
    scheduleTestEval();
  });

  $('btn-test-plus15').addEventListener('click', () => {
    stopTestPlayback();
    app.testMode.minuteOfDay = Math.min(1435, app.testMode.minuteOfDay + 15);
    $('test-time-slider').value = String(app.testMode.minuteOfDay);
    scheduleTestEval();
  });

  $('btn-test-play').addEventListener('click', () => {
    if (app.testMode.playTimer) {
      stopTestPlayback();
      return;
    }
    if (app.testMode.minuteOfDay < 300 || app.testMode.minuteOfDay >= 1320) {
      app.testMode.minuteOfDay = 300;
    }
    $('btn-test-play').textContent = '⏸ Pause';
    app.testMode.playTimer = setInterval(() => {
      app.testMode.minuteOfDay += 15;
      if (app.testMode.minuteOfDay > 1320) {
        app.testMode.minuteOfDay = 300;
      }
      $('test-time-slider').value = String(app.testMode.minuteOfDay);
      $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
      runTestEvaluation(false);
    }, 650);
  });

  $('btn-test-apply-real').addEventListener('click', () => {
    runTestEvaluation(true);
  });

  $('select-season-mode').addEventListener('change', async (e) => {
    try {
      const next = await api('/api/automation/config', { method: 'PUT', body: JSON.stringify({ seasonMode: e.target.value }) });
      applyNewState(next);
      await loadSimulationForCompass();
      toast('Saison-Modus aktualisiert', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-refresh-weather').addEventListener('click', async () => {
    try {
      const next = await api('/api/weather/refresh', { method: 'POST' });
      applyNewState(next);
      await loadSimulationForCompass();
      toast('Wetter & Sonneneinstrahlung aktualisiert', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-eval-preview').addEventListener('click', async () => {
    try {
      const res = await api('/api/automation/evaluate', { method: 'POST', body: JSON.stringify({ forceApply: false }) });
      applyNewState(res.state);
      toast('Sonnenstand & Zielwerte neu berechnet', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-apply-now').addEventListener('click', async () => {
    try {
      const res = await api('/api/automation/evaluate', { method: 'POST', body: JSON.stringify({ forceApply: true }) });
      applyNewState(res.state);
      toast(`Zielwerte angewendet (${res.evaluation.appliedCount} Jalousie(n) bewegt)`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-clear-all-overrides').addEventListener('click', async () => {
    const next = await api('/api/blinds/clear-override', { method: 'POST', body: JSON.stringify({}) });
    applyNewState(next);
    toast('Alle manuellen Pausen gelöscht', 'info');
  });

  // Compass time scrubber & date presets (seamlessly synced with Test Mode)
  $('live-time-scrubber').addEventListener('input', (e) => {
    const val = Number(e.target.value);
    if (app.testMode.active) {
      stopTestPlayback();
      app.testMode.minuteOfDay = Math.min(1435, val);
      $('test-time-slider').value = String(app.testMode.minuteOfDay);
      scheduleTestEval();
    } else {
      app.scrubMinute = val;
      renderSolarCompass();
    }
  });
  $('btn-scrub-now').addEventListener('click', () => {
    if (app.testMode.active) {
      setTestModeActive(false);
    } else {
      app.scrubMinute = null;
      renderSolarCompass();
    }
  });
  $('compass-date-presets').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-sim-date]');
    if (!btn) return;
    app.compassDateMode = btn.dataset.simDate;
    document.querySelectorAll('#compass-date-presets .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    if (app.testMode.active) {
      app.testMode.dateIso = dateIsoForMode(btn.dataset.simDate);
      $('test-date-input').value = app.testMode.dateIso;
      await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
    } else {
      await loadSimulationForCompass();
    }
  });

  // Live blinds direct manual actions
  $('live-blinds-container').addEventListener('click', async (e) => {
    const clearBtn = e.target.closest('[data-clear-override]');
    if (clearBtn) {
      const next = await api('/api/blinds/clear-override', {
        method: 'POST',
        body: JSON.stringify({ channelKey: clearBtn.dataset.clearOverride }),
      });
      applyNewState(next);
      toast('Manuelle Pause aufgehoben', 'info');
      return;
    }
    const cmdBtn = e.target.closest('[data-blind-cmd]');
    if (!cmdBtn) return;
    const key = cmdBtn.dataset.key;
    const cmd = cmdBtn.dataset.blindCmd;
    try {
      let pos = 0;
      let slat = 0;
      if (cmd === 'close') {
        pos = 100;
        slat = 100;
      } else if (cmd === 'apply-target') {
        pos = Number(cmdBtn.dataset.pos);
        slat = cmdBtn.dataset.slat !== '' ? Number(cmdBtn.dataset.slat) : undefined;
      }
      const res = await api('/api/blinds/command', {
        method: 'POST',
        body: JSON.stringify({ channelKey: key, positionPct: pos, ...(slat !== undefined ? { slatPct: slat } : {}) }),
      });
      applyNewState(res.state);
      toast(`Befehl gesendet (Behang ${pos}%${slat !== undefined ? `, Lamelle ${slat}%` : ''})`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  // Map Tab — Address search & polygon drawing
  $('form-geocode').addEventListener('submit', async (e) => {
    e.preventDefault();
    const q = $('input-address-search').value.trim();
    if (!q) return;
    try {
      const res = await api(`/api/geocode?q=${encodeURIComponent(q)}`);
      const list = $('geocode-results');
      if (!res.results?.length) {
        list.innerHTML = '<div class="muted small">Keine Treffer gefunden — versuche z.B. "Straße Nr, Ort" oder füge einen Google Maps Link ein.</div>';
        list.classList.remove('hidden');
        return;
      }
      list.innerHTML = res.results
        .map(
          (r) => `
          <button type="button" class="geo-item" data-geo-lat="${r.lat}" data-geo-lng="${r.lng}" data-geo-name="${escapeHtml(r.displayName)}">
            <span>${escapeHtml(r.displayName)}</span>
            <span class="muted">${r.lat.toFixed(5)}, ${r.lng.toFixed(5)} (${r.source})</span>
          </button>`,
        )
        .join('');
      list.classList.remove('hidden');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('geocode-results').addEventListener('click', async (e) => {
    const item = e.target.closest('[data-geo-lat]');
    if (!item) return;
    const lat = Number(item.dataset.geoLat);
    const lng = Number(item.dataset.geoLng);
    const address = item.dataset.geoName;
    $('geocode-results').classList.add('hidden');
    $('input-address-search').value = address;
    mapCtrl.flyTo(lat, lng, 20);
    try {
      const next = await api('/api/location', { method: 'PUT', body: JSON.stringify({ address, lat, lng }) });
      applyNewState(next);
      await loadSimulationForCompass();
      toast(`Standort gesetzt: ${address}`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('select-map-layer').addEventListener('change', (e) => mapCtrl.setLayer(e.target.value));

  const syncDrawButtons = (drawing) => {
    $('btn-draw-start').classList.toggle('hidden', drawing);
    $('btn-draw-finish').classList.toggle('hidden', !drawing);
    $('btn-draw-undo').classList.toggle('hidden', !drawing);
    $('map-draw-hint').textContent = drawing
      ? 'Klicke alle Hausecken der Reihe nach an — dann auf "Umriss fertigstellen" und "Umriss speichern".'
      : 'Ziehe orange Eckpunkte zum Feinjustieren, klicke "+" zum Einfügen, oder klicke eine farbige Hausseite an.';
  };

  $('btn-draw-start').addEventListener('click', () => {
    mapCtrl.startDrawing();
    syncDrawButtons(true);
  });
  $('btn-draw-finish').addEventListener('click', () => {
    if (mapCtrl.finishDrawing()) syncDrawButtons(false);
  });
  $('btn-draw-undo').addEventListener('click', () => mapCtrl.undoPoint());
  $('btn-draw-clear').addEventListener('click', () => {
    mapCtrl.clearPolygon();
    syncDrawButtons(false);
  });

  $('btn-save-geometry').addEventListener('click', async () => {
    if (mapCtrl.isDrawing()) mapCtrl.finishDrawing();
    syncDrawButtons(false);
    const poly = mapCtrl.getPolygon();
    if (poly.length < 3) {
      toast('Bitte zuerst mindestens 3 Eckpunkte auf der Karte zeichnen.', 'err');
      return;
    }
    try {
      const next = await api('/api/house/geometry', { method: 'PUT', body: JSON.stringify({ polygon: poly }) });
      applyNewState(next);
      await loadSimulationForCompass();
      toast(`Haus-Umriss gespeichert (${next.config.sides.length} Fassadenseiten berechnet)!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-map-rediscover').addEventListener('click', async () => {
    try {
      const res = await api('/api/sysap/rediscover', { method: 'POST' });
      applyNewState(res.state);
      toast(`${res.blindCount} Jalousien vom SysAP aktualisiert`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('map-sides-pills').addEventListener('click', (e) => {
    const pill = e.target.closest('[data-pick-map-side]');
    if (!pill) return;
    app.selectedMapSideId = pill.dataset.pickMapSide;
    app.mapSideDirty = false;
    mapCtrl.setSelectedSide(app.selectedMapSideId);
    renderMapSidebar();
  });

  ['side-edit-name', 'side-edit-fov', 'side-edit-minelev', 'side-edit-slatratio', 'side-edit-enabled'].forEach((id) => {
    $(id).addEventListener('input', () => {
      app.mapSideDirty = true;
    });
    $(id).addEventListener('change', () => {
      app.mapSideDirty = true;
    });
  });

  async function flushBlindSelectionSave(sideId) {
    if (app.blindSaveInFlight) {
      app.blindSavePendingSideId = sideId;
      return;
    }
    app.blindSaveInFlight = true;
    try {
      const targetSideId = sideId;
      const blindKeys = Array.from(document.querySelectorAll('#side-blinds-checklist .side-blind-cb:checked')).map((el) => el.value);
      // Optimistically update local state & map badges immediately
      const localSide = app.state?.config?.sides?.find((s) => s.id === targetSideId);
      if (localSide) {
        localSide.blindKeys = blindKeys;
        const activePill = document.querySelector(`[data-pick-map-side="${CSS.escape(targetSideId)}"] .muted`);
        if (activePill) activePill.textContent = `(${blindKeys.length})`;
        mapCtrl?.setSides(app.state.config.sides, app.selectedMapSideId);
      }
      const next = await api(`/api/sides/${encodeURIComponent(targetSideId)}`, {
        method: 'PUT',
        body: JSON.stringify({ blindKeys }),
      });
      app.state = next;
      renderGlobalHeader();
      renderLive();
      $('side-blind-count').textContent = `${blindKeys.length} ausgewählt · ✓ gespeichert`;
      loadSimulationForCompass().catch(() => {});
    } catch (err) {
      toast(`Jalousie-Auswahl konnte nicht gespeichert werden: ${err.message}`, 'err');
    } finally {
      app.blindSaveInFlight = false;
      const queued = app.blindSavePendingSideId;
      app.blindSavePendingSideId = null;
      if (queued && queued === app.selectedMapSideId) {
        flushBlindSelectionSave(queued);
      }
    }
  }

  $('side-blinds-checklist').addEventListener('change', () => {
    const cbs = document.querySelectorAll('#side-blinds-checklist .side-blind-cb');
    let count = 0;
    cbs.forEach((cb) => {
      cb.closest('.blind-check-row')?.classList.toggle('is-checked', cb.checked);
      if (cb.checked) count++;
    });
    $('side-blind-count').textContent = `${count} ausgewählt · speichere...`;
    if (app.selectedMapSideId) {
      flushBlindSelectionSave(app.selectedMapSideId);
    }
  });

  $('btn-side-flip-normal').addEventListener('click', async () => {
    const side = app.state?.config?.sides?.find((s) => s.id === app.selectedMapSideId);
    if (!side) return;
    const next = await api(`/api/sides/${encodeURIComponent(side.id)}`, {
      method: 'PUT',
      body: JSON.stringify({ invertNormal: !side.invertNormal }),
    });
    app.mapSideDirty = false;
    applyNewState(next);
    await loadSimulationForCompass();
    toast('Normalenrichtung umgedreht', 'info');
  });

  $('btn-save-side-assign').addEventListener('click', async () => {
    const sideId = app.selectedMapSideId;
    if (!sideId) return;
    const blindKeys = Array.from(document.querySelectorAll('#side-blinds-checklist .side-blind-cb:checked')).map((el) => el.value);
    try {
      const next = await api(`/api/sides/${encodeURIComponent(sideId)}`, {
        method: 'PUT',
        body: JSON.stringify({
          name: $('side-edit-name').value.trim(),
          fovHalfDeg: Number($('side-edit-fov').value) || 82,
          minElevationDeg: Number($('side-edit-minelev').value) || 5,
          slatRatio: Number($('side-edit-slatratio').value) || 0.85,
          enabled: $('side-edit-enabled').checked,
          blindKeys,
        }),
      });
      app.mapSideDirty = false;
      applyNewState(next);
      await loadSimulationForCompass();
      toast(`Fassadenseite & ${blindKeys.length} Jalousie(n) gespeichert!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-open-side-in-tracker').addEventListener('click', () => {
    app.trackerSideId = app.selectedMapSideId;
    switchTab('tracker');
  });

  // Tracker Tab events
  $('tracker-side-select').addEventListener('change', (e) => {
    app.trackerSideId = e.target.value;
    refreshTrackerView();
  });

  $('tracker-season-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-tr-season]');
    if (!btn) return;
    app.trackerSeason = btn.dataset.trSeason;
    document.querySelectorAll('#tracker-season-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    refreshTrackerView();
  });

  $('tracker-date-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-tr-date]');
    if (!btn) return;
    app.trackerDateMode = btn.dataset.trDate;
    document.querySelectorAll('#tracker-date-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    refreshTrackerView();
  });

  $('curve-channel-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-curve-ch]');
    if (!btn) return;
    document.querySelectorAll('#curve-channel-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    curveEditor.setActiveChannel(btn.dataset.curveCh);
    $('curve-interp-select').value = curveEditor.getActiveInterpolation();
  });

  $('curve-tool-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-curve-tool]');
    if (!btn) return;
    document.querySelectorAll('#curve-tool-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    curveEditor.setTool(btn.dataset.curveTool);
  });

  $('curve-interp-select').addEventListener('change', (e) => {
    curveEditor.setInterpolation(e.target.value);
  });

  $('tracker-mode-cards').addEventListener('change', () => {
    const mode = document.querySelector('input[name="rule-mode"]:checked')?.value;
    $('slat-strategy-box').classList.toggle('hidden', mode !== 'closed_slat_tracking');
  });

  document.querySelectorAll('[data-preset]').forEach((btn) => {
    btn.addEventListener('click', async () => {
      if (!app.trackerSideId) return;
      try {
        const next = await api(`/api/sides/${encodeURIComponent(app.trackerSideId)}/preset`, {
          method: 'POST',
          body: JSON.stringify({
            preset: btn.dataset.preset,
            season: app.trackerSeason,
            dateIso: dateIsoForMode(app.trackerDateMode),
          }),
        });
        applyNewState(next);
        await refreshTrackerView();
        await loadSimulationForCompass();
        toast('Physik-Vorlage auf diese Fassade berechnet — du kannst sie jetzt frei weiterbearbeiten!', 'ok');
      } catch (err) {
        toast(err.message, 'err');
      }
    });
  });

  $('btn-tracker-save').addEventListener('click', async () => {
    const side = app.state?.config?.sides?.find((s) => s.id === app.trackerSideId);
    if (!side) return;
    try {
      const rulePatch = collectTrackerRulePatch();
      const next = await api(`/api/sides/${encodeURIComponent(side.id)}`, {
        method: 'PUT',
        body: JSON.stringify({
          seasons: { ...side.seasons, [app.trackerSeason]: rulePatch },
        }),
      });
      applyNewState(next);
      await refreshTrackerView();
      await loadSimulationForCompass();
      toast(`Regeln & 24h-Kurve für "${side.name}" (${app.trackerSeason}) gespeichert!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-tracker-test-side').addEventListener('click', async () => {
    if (!app.trackerSideId) return;
    try {
      const res = await api('/api/automation/evaluate', {
        method: 'POST',
        body: JSON.stringify({ forceApply: true, sideId: app.trackerSideId }),
      });
      applyNewState(res.state);
      toast(`Seite getestet (${res.evaluation.appliedCount} Jalousie(n) bewegt)`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  // Settings Tab Forms
  const readSysApForm = () => ({
    host: $('input-sysap-host').value.trim(),
    protocol: $('input-sysap-protocol').value,
    port: Number($('input-sysap-port').value) || 80,
    pollFallbackSeconds: Number($('input-sysap-poll').value) || 300,
    username: $('input-sysap-user').value.trim(),
    password: $('input-sysap-pass').value,
  });

  $('btn-test-sysap').addEventListener('click', async () => {
    const box = $('sysap-test-result');
    box.className = 'test-result';
    box.textContent = 'Teste Verbindung...';
    try {
      const res = await api('/api/sysap/test', { method: 'POST', body: JSON.stringify(readSysApForm()) });
      box.className = 'test-result ok';
      box.textContent = `Verbunden mit "${res.sysapName}" — ${res.blindCount} Jalousien (${res.slatBlindCount} mit Anstellwinkel)${res.hasWeatherStation ? ' + Wetterstation' : ''} in ${res.latencyMs}ms.`;
    } catch (err) {
      box.className = 'test-result err';
      box.textContent = `Fehler: ${err.message}`;
    }
  });

  $('btn-rediscover-sysap').addEventListener('click', async () => {
    try {
      const res = await api('/api/sysap/rediscover', { method: 'POST' });
      applyNewState(res.state);
      toast(`${res.blindCount} Jalousien neu eingelesen`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('form-sysap').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const next = await api('/api/sysap/config', { method: 'PUT', body: JSON.stringify(readSysApForm()) });
      $('input-sysap-pass').value = '';
      applyNewState(next);
      toast('SysAP Login gespeichert & verbunden!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('form-weather').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      await api('/api/location', {
        method: 'PUT',
        body: JSON.stringify({
          bergfexUrl: $('input-bergfex-url').value.trim(),
          googleMapsApiKey: $('input-gmaps-key').value.trim(),
        }),
      });
      const next = await api('/api/weather/config', {
        method: 'PUT',
        body: JSON.stringify({
          provider: $('input-weather-provider').value,
          refreshMinutes: Number($('input-weather-refresh').value) || 15,
          geosphereStationId: $('input-geosphere-station').value.trim(),
          cloudyCoverThresholdPct: Number($('input-cloudy-pct').value) || 75,
          localLuxSunnyThreshold: Number($('input-lux-sunny').value) || 25000,
          useLocalLux: $('input-use-local-lux').checked,
        }),
      });
      applyNewState(next);
      await loadSimulationForCompass();
      toast('Wetter- & Karten-Einstellungen gespeichert!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('form-automation').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const minUpdRaw = $('input-min-update-min').value;
      const minUpdateIntervalMinutes = minUpdRaw === '' ? 60 : Math.max(0, Math.min(360, Number(minUpdRaw)));
      const next = await api('/api/automation/config', {
        method: 'PUT',
        body: JSON.stringify({
          minUpdateIntervalMinutes,
          evalIntervalSeconds: Number($('input-eval-sec').value) || 60,
          minChangeDeltaPct: Number($('input-deadband').value) || 5,
          weatherHysteresisMinutes: Number($('input-hysteresis').value) || 10,
          manualOverrideMinutes: Number($('input-manual-pause').value) || 45,
          windSpeedLimitKmh: Number($('input-wind-limit').value) || 45,
          windProtectionEnabled: $('input-wind-protect').checked,
          rainProtectionEnabled: $('input-rain-protect').checked,
          frostProtectionEnabled: $('input-frost-protect').checked,
          nightCloseEnabled: $('input-night-close').checked,
        }),
      });
      applyNewState(next);
      toast('Automatik- & Schutzparameter gespeichert!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('calibration-tbody').addEventListener('change', async (e) => {
    const cb = e.target.closest('[data-cal-key]');
    if (!cb) return;
    const key = cb.dataset.calKey;
    const field = cb.dataset.calField;
    const cur = app.state?.config?.blindCalibration?.[key] || {};
    const next = await api('/api/blinds/calibration', {
      method: 'PUT',
      body: JSON.stringify({ channelKey: key, calibration: { ...cur, [field]: cb.checked } }),
    });
    applyNewState(next);
    toast('Kalibrierung gespeichert', 'info');
  });

  // Logs
  $('log-level-select').addEventListener('change', async (e) => {
    await api('/api/logs/level', { method: 'PUT', body: JSON.stringify({ level: e.target.value }) });
    toast(`Log-Level: ${e.target.value.toUpperCase()}`, 'info');
  });
  $('log-search').addEventListener('input', renderLogs);
  $('btn-clear-logs').addEventListener('click', async () => {
    await api('/api/logs', { method: 'DELETE' });
    app.logs = [];
    renderLogs();
  });
}

function connectSse() {
  const es = new EventSource('/api/events');
  es.addEventListener('state', (ev) => {
    try {
      applyNewState(JSON.parse(ev.data), { fromSse: true });
    } catch {}
  });
  es.addEventListener('log', (ev) => {
    try {
      app.logs.push(JSON.parse(ev.data));
      if (app.logs.length > 1500) app.logs.shift();
      renderLogs();
    } catch {}
  });
}

async function main() {
  initTheme();
  initTabs();

  mapCtrl = createHouseMapController({
    toast,
    onSelectSide(sideId) {
      app.selectedMapSideId = sideId;
      app.mapSideDirty = false;
      renderMapSidebar();
    },
    onPolygonChanged() {},
  });

  curveEditor = createCurveEditor({
    canvas: $('tracker-canvas'),
    onCurveChanged() {
      // Auto-switch radio to custom_24h if user edits curve directly and is in open/closed mode
      const checked = document.querySelector('input[name="rule-mode"]:checked')?.value;
      if (checked === 'fully_open' || checked === 'fully_closed') {
        const customRadio = document.querySelector('input[name="rule-mode"][value="custom_24h"]');
        if (customRadio) {
          customRadio.checked = true;
          $('slat-strategy-box').classList.add('hidden');
        }
      }
    },
    onHover({ minute, posVal, slatVal, simPt }) {
      $('graph-hover-readout').textContent = `${formatMinute(minute)} · Kurve Behang ${posVal}% · Lamelle ${slatVal}%${
        simPt ? ` · Sonne ${simPt.effectiveIrradianceWm2} W/m² (θ=${simPt.incidenceAngleDeg}°)` : ''
      }`;
      updateSlatPreview(posVal, slatVal, simPt);
    },
  });

  initEvents();

  const [stateData, logsData] = await Promise.all([api('/api/state'), api('/api/logs?limit=400')]);
  app.logs = logsData.entries || [];
  applyNewState(stateData);
  renderLogs();
  await loadSimulationForCompass();
  connectSse();
}

main().catch((err) => {
  console.error(err);
  toast(`Startfehler: ${err.message}`, 'err');
});
