// free@home Matter Bridge — Interactive SPA Client
import { createFloorplanController } from './floorplan.js';

const TYPE_LABELS = {
  light: 'Light',
  dimmable_light: 'Dimmable Light',
  outlet: 'Outlet / Plug',
  switch: 'Switch',
  pump: 'Pump',
  fan: 'Fan',
  window_covering: 'Blind / Shutter',
  thermostat: 'Thermostat',
  contact_sensor: 'Contact Sensor',
  temperature_sensor: 'Temp Sensor',
  occupancy_sensor: 'Motion Sensor',
  illuminance_sensor: 'Light Sensor',
  excluded: 'Excluded (Hidden)',
};

const TYPE_ICONS = {
  light: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M9 18h6M10 22h4M12 2a7 7 0 0 0-4 12.7c.6.5 1 1.2 1 2h6c0-.8.4-1.5 1-2A7 7 0 0 0 12 2Z"/></svg>',
  dimmable_light: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="4"/><path d="M12 2v2m0 16v2M4.93 4.93l1.41 1.41m11.32 11.32 1.41 1.41M2 12h2m16 0h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"/></svg>',
  outlet: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 22v-5M9 8V2m6 6V2M18 8v5a4 4 0 0 1-4 4h-4a4 4 0 0 1-4-4V8Z"/></svg>',
  switch: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><rect x="2" y="6" width="20" height="12" rx="6"/><circle cx="16" cy="12" r="3"/></svg>',
  pump: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 2.69l5.66 5.66a8 8 0 1 1-11.31 0z"/></svg>',
  fan: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M10.827 16.379a6.082 6.082 0 0 1-8.618-7.002l5.412 1.45a6.082 6.082 0 0 1 7.002-8.618l-1.45 5.412a6.082 6.082 0 0 1 8.618 7.002l-5.412-1.45a6.082 6.082 0 0 1-7.002 8.618l1.45-5.412Z"/><circle cx="12" cy="12" r="1"/></svg>',
  window_covering: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="18" height="18" rx="2"/><path d="M3 8h18M3 13h18M12 13v8"/></svg>',
  thermostat: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M14 4v10.54a4 4 0 1 1-4 0V4a2 2 0 0 1 4 0Z"/></svg>',
  contact_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M18 20V6a2 2 0 0 0-2-2H8a2 2 0 0 0-2 2v14M2 20h20M14 12v.01"/></svg>',
  temperature_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M14 4v10.54a4 4 0 1 1-4 0V4a2 2 0 0 1 4 0Z"/></svg>',
  occupancy_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="5" r="2"/><path d="m9 20 2-6 3 2v4m-5-9 3-2 4 2 2-2"/></svg>',
  illuminance_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="5"/><path d="M12 1v2m0 18v2M4.22 4.22l1.42 1.42m12.72 12.72 1.42 1.42M1 12h2m18 0h2"/></svg>',
  excluded: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="9"/><path d="m4.93 4.93 14.14 14.14"/></svg>',
};

const state = {
  status: null,
  devices: [],
  rooms: [],
  logs: [],
  activeTab: 'devices',
  sysapFormHydrated: false,
  matterFormHydrated: false,
  selectedKeys: new Set(),
  lastVisibleKeys: [],
  lastCheckedKey: null,
  collapsedRooms: new Set(),
  collapsedSubgroups: new Set(),
  expandedClusters: new Set(),
  clustersById: new Map(),
  roomKeysMap: new Map(),
  subgroupKeysMap: new Map(),
  mcp: null,
  mcpSelectedTokenId: '',
  mcpRevealSecrets: false,
  mcpSnippetTab: 'header',
};

let floorplan = null;

const $ = (id) => document.getElementById(id);

function escapeHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function toast(message, type = 'info') {
  const container = $('toast-container');
  const el = document.createElement('div');
  el.className = `toast ${type}`;
  el.textContent = message;
  container.appendChild(el);
  setTimeout(() => el.remove(), 4200);
}

async function api(url, options = {}) {
  const res = await fetch(url, {
    headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
    ...options,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || `HTTP ${res.status}`);
  }
  return data;
}

// Theme
function initTheme() {
  const saved = localStorage.getItem('fah-theme') || 'dark';
  document.documentElement.setAttribute('data-theme', saved);
  $('btn-theme').addEventListener('click', () => {
    const cur = document.documentElement.getAttribute('data-theme');
    const next = cur === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', next);
    localStorage.setItem('fah-theme', next);
  });
}

// Tabs
function switchTab(tabName) {
  state.activeTab = tabName;
  document.querySelectorAll('.tab').forEach((btn) => {
    const active = btn.dataset.tab === tabName;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-selected', String(active));
  });
  document.querySelectorAll('.tab-panel').forEach((panel) => {
    panel.classList.toggle('active', panel.id === `panel-${tabName}`);
  });
  if (tabName === 'logs') {
    scrollLogsToBottom();
  } else if (tabName === 'floorplan') {
    floorplan?.render();
  } else if (tabName === 'mcp') {
    loadMcp().catch(() => {});
  }
}

function initTabs() {
  document.querySelectorAll('[data-tab]').forEach((btn) => {
    btn.addEventListener('click', () => switchTab(btn.dataset.tab));
  });
  document.querySelectorAll('[data-tab-jump]').forEach((btn) => {
    btn.addEventListener('click', () => switchTab(btn.dataset.tabJump));
  });
}

// Render status
function renderStatus(status) {
  state.status = status;
  const sysap = status.sysap;
  const matter = status.matter;

  $('hero-title').textContent = matter.bridgeName || 'free@home Matter Bridge';
  $('hero-subtitle').textContent = sysap.sysapName
    ? `${sysap.sysapName} (${sysap.host}) → Native Multi-Admin Matter Bridge`
    : 'ABB / Busch-Jaeger Local API → Native Multi-Admin Matter Bridge';

  // SysAP pill
  const pillSysap = $('pill-sysap');
  pillSysap.className = 'status-pill';
  if (sysap.status === 'connected') {
    pillSysap.classList.add('is-online');
    $('pill-sysap-text').textContent = sysap.wsConnected ? 'Connected (WS Live)' : 'Connected (REST)';
  } else if (sysap.status === 'unconfigured') {
    pillSysap.classList.add('is-warn');
    $('pill-sysap-text').textContent = 'Not Configured';
  } else if (sysap.status === 'connecting' || sysap.status === 'reconnecting') {
    pillSysap.classList.add('is-warn');
    $('pill-sysap-text').textContent = 'Connecting...';
  } else {
    pillSysap.classList.add('is-error');
    $('pill-sysap-text').textContent = 'Error';
  }

  // Matter pill
  const pillMatter = $('pill-matter');
  pillMatter.className = 'status-pill';
  const activeSubs = matter.activeSubscriptionCount ?? 0;
  const activeSess = matter.activeSessionCount ?? 0;
  if (!matter.running) {
    pillMatter.classList.add('is-error');
    $('pill-matter-text').textContent = 'Stopped';
  } else if (matter.healthWarning) {
    pillMatter.classList.add('is-warn');
    $('pill-matter-text').textContent = `${matter.bridgedCount} devices · 0 hubs connected`;
  } else if (matter.commissioned && activeSubs > 0) {
    pillMatter.classList.add('is-online');
    $('pill-matter-text').textContent = `${matter.bridgedCount} devices · ${activeSubs} sub${activeSubs === 1 ? '' : 's'} live`;
  } else {
    pillMatter.classList.add('is-online');
    $('pill-matter-text').textContent = `${matter.bridgedCount} devices · ${matter.fabrics.length} fabric${matter.fabrics.length === 1 ? '' : 's'}`;
  }

  $('banner-unconfigured').classList.toggle('hidden', sysap.status !== 'unconfigured');
  const noCtrlBanner = $('banner-no-controllers');
  if (noCtrlBanner) {
    noCtrlBanner.classList.toggle('hidden', !matter.healthWarning);
    if (matter.healthWarning) {
      $('banner-no-controllers-text').textContent = matter.healthWarning;
    }
  }

  // KPIs & badges
  $('kpi-bridged').textContent = String(status.counts.bridgedDevices);
  $('kpi-reassigned').textContent = String(status.counts.reassignedCount);
  $('kpi-excluded').textContent = String(status.counts.excludedCount);
  const kpiUnresp = $('kpi-unresponsive');
  if (kpiUnresp) {
    const uCount = status.counts.unresponsiveCount ?? 0;
    kpiUnresp.textContent = String(uCount);
    kpiUnresp.className = `kpi-value ${uCount > 0 ? 'accent-danger' : 'accent-muted'}`;
  }
  $('kpi-total').textContent = String(status.counts.totalChannels);
  $('tab-badge-devices').textContent = String(status.counts.bridgedDevices);
  $('tab-badge-fabrics').textContent = String(matter.fabrics.length);
  const mcpBadge = $('tab-badge-mcp');
  if (mcpBadge && status.config?.mcp) {
    const m = status.config.mcp;
    mcpBadge.textContent = !m.enabled ? 'Off' : !m.requireAuth ? 'Open' : `${m.activeTokenCount} key${m.activeTokenCount === 1 ? '' : 's'}`;
  }

  // Matter Pairing Tab
  const winChip = $('matter-window-chip');
  winChip.textContent = matter.commissioningWindowStatus;
  winChip.className = 'chip ' + (matter.commissioningWindowStatus.includes('Open') ? 'chip-online' : 'chip-warn');
  const closeWinBtn = $('btn-close-window');
  if (closeWinBtn) {
    const canClose =
      Boolean(matter.commissioned) &&
      (matter.commissioningWindowStatus === 'BasicWindowOpen' ||
        matter.commissioningWindowStatus === 'EnhancedWindowOpen');
    closeWinBtn.classList.toggle('hidden', !canClose);
  }
  $('matter-manual-code').textContent = formatManualCode(matter.manualPairingCode);
  $('matter-qr-code').textContent = matter.qrPairingCode || '—';
  $('matter-port').textContent = String(matter.port);
  $('matter-discriminator').textContent = String(matter.discriminator);
  $('matter-passcode').textContent = String(matter.passcode);
  $('matter-serial').textContent = matter.serialNumber || '—';
  if (matter.qrSvg) {
    $('matter-qr-box').innerHTML = matter.qrSvg;
  }

  // Fabrics + live controller sessions per fabric
  const fabricsChip = $('fabrics-count-chip');
  fabricsChip.textContent = `${matter.fabrics.length} Fabric${matter.fabrics.length === 1 ? '' : 's'} · ${activeSubs} Live Sub${activeSubs === 1 ? '' : 's'}`;
  fabricsChip.className = 'chip ' + (matter.healthWarning ? 'chip-warn' : 'chip-online');

  const sessionsByFabric = new Map();
  for (const sess of matter.activeSessions || []) {
    const key = sess.fabricIndex ?? -1;
    const arr = sessionsByFabric.get(key) || [];
    arr.push(sess);
    sessionsByFabric.set(key, arr);
  }

  const fabricsEl = $('fabrics-list');
  if (!matter.fabrics.length) {
    fabricsEl.innerHTML = '<p class="muted">No Matter controllers paired yet. Scan the QR code with Apple Home or paste the 11-digit code into Home Assistant.</p>';
  } else {
    fabricsEl.innerHTML = matter.fabrics
      .map((f) => {
        const fSessions = sessionsByFabric.get(f.fabricIndex) || [];
        const fSubs = fSessions.reduce((acc, s) => acc + (s.activeSubscriptions || 0), 0);
        const peers = fSessions
          .map((s) => `${s.peerAddress || s.peerNodeId}${s.activeSubscriptions ? ` (${s.activeSubscriptions} sub)` : ''}`)
          .join(', ');
        const badgeHtml =
          fSubs > 0
            ? `<span class="badge badge-ep">Connected (${fSubs} sub${fSubs === 1 ? '' : 's'})</span>`
            : fSessions.length > 0
              ? '<span class="badge badge-warn">Session Idle</span>'
              : '<span class="badge badge-warn">Disconnected</span>';
        return `
      <div class="fabric-row">
        <div>
          <strong>${escapeHtml(f.vendorName)}${f.label ? ` — ${escapeHtml(f.label)}` : ''}</strong>
          <div class="device-meta">Fabric #${f.fabricIndex} · Node ${escapeHtml(f.nodeId)} · Vendor 0x${f.rootVendorId.toString(16).toUpperCase()}</div>
          ${peers ? `<div class="device-meta">Hub peer: <code>${escapeHtml(peers)}</code></div>` : ''}
        </div>
        ${badgeHtml}
      </div>`;
      })
      .join('');
  }

  const telSubs = $('tel-matter-subs');
  if (telSubs) {
    telSubs.textContent = `${activeSubs} (${activeSess} session${activeSess === 1 ? '' : 's'})`;
    $('tel-matter-last-seen').textContent = formatTime(matter.lastControllerSeenAt);
    $('tel-matter-mdns').textContent = matter.lastMdnsAnnounceAt
      ? `${formatTime(matter.lastMdnsAnnounceAt)} (#${matter.mdnsAnnounceCount || 1})`
      : '—';
    $('tel-matter-ttl').textContent = matter.mdnsTtlPatched ? '255 (RFC 6762 ✓)' : 'Default (1)';
  }

  // Network IPs
  const allIps = [...(status.network?.ipv4 || []), ...(status.network?.ipv6 || [])];
  $('network-ips').innerHTML = allIps.length
    ? allIps.map((ip) => `<span class="chip">${escapeHtml(ip)}</span>`).join('')
    : '<span class="muted">No external interfaces detected</span>';

  // Hydrate forms once
  if (!state.sysapFormHydrated && status.config?.sysap) {
    const sc = status.config.sysap;
    $('input-sysap-host').value = sc.host || '';
    $('input-sysap-protocol').value = sc.protocol || 'http';
    $('input-sysap-port').value = sc.port || 80;
    $('input-sysap-username').value = sc.username || '';
    $('input-sysap-password').placeholder = sc.hasPassword
      ? '•••••••• (saved — leave blank to keep)'
      : 'Enter Local API password';
    $('input-sysap-poll').value = sc.pollFallbackSeconds || 300;
    $('input-sysap-tls').checked = Boolean(sc.rejectUnauthorized);
    state.sysapFormHydrated = true;
  }

  if (!state.matterFormHydrated && status.config?.matter) {
    $('input-matter-name').value = status.config.matter.bridgeName || 'free@home Matter Bridge';
    $('input-matter-port').value = status.config.matter.port || 5540;
    state.matterFormHydrated = true;
  }

  // Telemetry
  $('tel-sysap-name').textContent = sysap.sysapName || '—';
  $('tel-sysap-uuid').textContent = sysap.sysapUuid || '—';
  $('tel-ws').textContent = sysap.wsConnected ? 'Connected' : 'Disconnected';
  $('tel-last-disc').textContent = formatTime(sysap.lastDiscoveryAt);
  $('tel-last-ws').textContent = formatTime(sysap.lastWsMessageAt);
  $('tel-last-err').textContent = sysap.lastError || 'None';

  // Log level select
  if (status.logLevel) {
    $('log-server-level').value = status.logLevel;
  }
}

function formatManualCode(code) {
  if (!code) return '—';
  const digits = code.replace(/\D/g, '');
  if (digits.length === 11) {
    return `${digits.slice(0, 4)}-${digits.slice(4, 7)}-${digits.slice(7)}`;
  }
  return code;
}

function formatTime(iso) {
  if (!iso) return '—';
  try {
    return new Date(iso).toLocaleTimeString();
  } catch {
    return iso;
  }
}

// Devices
function renderRoomFilter() {
  const select = $('filter-room');
  const prev = select.value;
  const unassignedCount = state.devices.filter(
    (d) => !d.effectiveRoom && (d.category !== 'non_actuator' || d.effectiveType !== 'excluded'),
  ).length;
  let html = '<option value="">All Rooms</option>';
  if (unassignedCount > 0) {
    html += `<option value="__unassigned__">Unassigned / No Room (${unassignedCount})</option>`;
  }
  html += state.rooms.map((r) => `<option value="${escapeHtml(r)}">${escapeHtml(r)}</option>`).join('');
  select.innerHTML = html;
  if (prev === '__unassigned__' && unassignedCount > 0) {
    select.value = prev;
  } else if (state.rooms.includes(prev)) {
    select.value = prev;
  }

  const unassignedBtn = $('btn-select-unassigned');
  const visibleUnassigned = state.devices.filter(
    (d) => !d.effectiveRoom && d.category !== 'non_actuator' && d.effectiveType !== 'excluded',
  ).length;
  unassignedBtn.classList.toggle('hidden', visibleUnassigned === 0);
  if (visibleUnassigned > 0) {
    unassignedBtn.textContent = `Select unassigned (${visibleUnassigned})`;
  }

  const datalist = $('rooms-datalist');
  if (datalist) {
    datalist.innerHTML = state.rooms.map((r) => `<option value="${escapeHtml(r)}"></option>`).join('');
  }
}

function updateBatchBar() {
  const count = state.selectedKeys.size;
  $('batch-count').textContent = String(count);
  $('batch-bar').classList.toggle('hidden', count === 0);
}

function isDeviceOffline(dev) {
  return Boolean(dev?.unresponsive || dev?.defect || dev?.reachable === false);
}

function isDeviceActive(dev) {
  if (isDeviceOffline(dev)) return false;
  const s = dev.state || {};
  switch (dev.effectiveType) {
    case 'light':
    case 'dimmable_light':
    case 'outlet':
    case 'switch':
    case 'pump':
    case 'fan':
      return s.on !== undefined ? Boolean(s.on) : (s.brightness ?? 0) > 0;
    case 'contact_sensor':
      return Boolean(s.contactOpen);
    case 'occupancy_sensor':
      return Boolean(s.motionDetected);
    case 'thermostat':
      return s.thermostatEnabled !== false;
    default:
      return false;
  }
}

function buildDeviceControlsHtml(dev) {
  const s = dev.state || {};
  const keyAttr = escapeHtml(dev.key);
  const t = dev.effectiveType;

  if (t === 'excluded') {
    return `<span class="muted">Hidden from Matter (${escapeHtml(dev.reason)})</span>`;
  }

  if (isDeviceOffline(dev)) {
    const why = dev.defect ? 'Device reported defect' : 'Unresponsive / No Power (Matter: Not Reachable)';
    return `<span class="unresponsive-banner" title="${escapeHtml(why)}">⊘ ${escapeHtml(why)}</span>`;
  }

  if (t === 'light' || t === 'outlet' || t === 'switch' || t === 'pump') {
    const on = Boolean(s.on);
    return `
      <div class="control-group">
        <span class="state-readout">${on ? 'ON' : 'OFF'}</span>
      </div>
      <button class="toggle-btn ${on ? 'is-on' : ''}" data-action="toggle-onoff" data-key="${keyAttr}" data-on="${on}" aria-label="Toggle ${escapeHtml(dev.effectiveName)}"></button>
    `;
  }

  if (t === 'dimmable_light' || t === 'fan') {
    const on = s.on !== undefined ? Boolean(s.on) : (s.brightness ?? 0) > 0;
    const pct = on ? (s.brightness !== undefined ? s.brightness : 100) : (s.brightness ?? 0);
    const hasDim = Boolean(dev.bindings?.dimLevelInput);
    return `
      <div class="control-group">
        ${
          hasDim
            ? `<input type="range" class="control-slider" min="0" max="100" value="${pct}" data-action="slider-brightness" data-key="${keyAttr}" />
               <span class="state-readout">${pct}%</span>`
            : `<span class="state-readout">${on ? 'ON' : 'OFF'}</span>`
        }
      </div>
      <button class="toggle-btn ${on ? 'is-on' : ''}" data-action="toggle-onoff" data-key="${keyAttr}" data-on="${on}" aria-label="Toggle"></button>
    `;
  }

  if (t === 'window_covering') {
    const rawPos = s.position ?? 0;
    const pos = dev.override?.invertPosition ? 100 - rawPos : rawPos;
    return `
      <div class="control-group">
        <button class="btn btn-sm btn-secondary" data-action="blind-pos" data-key="${keyAttr}" data-val="0" title="Open">▲</button>
        <button class="btn btn-sm btn-secondary" data-action="blind-stop" data-key="${keyAttr}" title="Stop">■</button>
        <button class="btn btn-sm btn-secondary" data-action="blind-pos" data-key="${keyAttr}" data-val="100" title="Close">▼</button>
        <input type="range" class="control-slider" min="0" max="100" value="${pos}" data-action="slider-blind" data-key="${keyAttr}" />
        <span class="state-readout">${pos}%</span>
      </div>
    `;
  }

  if (t === 'thermostat') {
    const measured = s.measuredTemperature !== undefined ? `${s.measuredTemperature.toFixed(1)}°C` : '—';
    const target = s.targetTemperature !== undefined ? s.targetTemperature : 21.0;
    const enabled = s.thermostatEnabled !== false;
    return `
      <div class="control-group">
        <span class="badge badge-room">Now ${measured}</span>
        <button class="btn btn-sm btn-secondary" data-action="temp-step" data-key="${keyAttr}" data-val="${(target - 0.5).toFixed(1)}">−</button>
        <span class="state-readout">${target.toFixed(1)}°C</span>
        <button class="btn btn-sm btn-secondary" data-action="temp-step" data-key="${keyAttr}" data-val="${(target + 0.5).toFixed(1)}">+</button>
      </div>
      <button class="toggle-btn ${enabled ? 'is-on' : ''}" data-action="toggle-thermostat" data-key="${keyAttr}" data-on="${enabled}" title="Heating On/Off"></button>
    `;
  }

  if (t === 'contact_sensor') {
    const open = dev.override?.invertContact ? !s.contactOpen : Boolean(s.contactOpen);
    return `<span class="badge ${open ? 'badge-warn' : 'badge-ep'}">${open ? 'OPEN' : 'CLOSED'}</span>`;
  }

  if (t === 'temperature_sensor') {
    const val = s.measuredTemperature !== undefined ? `${s.measuredTemperature.toFixed(1)} °C` : '—';
    return `<span class="state-readout">${val}</span>`;
  }

  if (t === 'occupancy_sensor') {
    const occ = Boolean(s.motionDetected);
    return `<span class="badge ${occ ? 'badge-warn' : 'badge-off'}">${occ ? 'MOTION DETECTED' : 'CLEAR'}</span>`;
  }

  if (t === 'illuminance_sensor') {
    const val = s.illuminanceLux !== undefined ? `${Math.round(s.illuminanceLux)} lx` : '—';
    return `<span class="state-readout">${val}</span>`;
  }

  return `<span class="muted">—</span>`;
}

const EYE_SVG = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2"><path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/></svg>';
const EYE_OFF_SVG = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2"><path d="M9.88 9.88a3 3 0 1 0 4.24 4.24"/><path d="M10.73 5.08A10.43 10.43 0 0 1 12 5c7 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"/><path d="M6.61 6.61A13.526 13.526 0 0 0 2 12s3 7 10 7a9.74 9.74 0 0 0 5.39-1.61"/><line x1="2" x2="22" y1="2" y2="22"/></svg>';

function extractSeriesInfo(rawName) {
  const clean = String(rawName || '').trim();
  const match = clean.match(/^(.*?)[\s_-]+(?:#|nr\.?|no\.?)?(\d+)$/i);
  if (match && match[1].trim().length >= 3) {
    return {
      stem: match[1].trim().toLowerCase(),
      displayStem: match[1].trim(),
      hasNumber: true,
      num: Number.parseInt(match[2], 10),
    };
  }
  return {
    stem: clean.toLowerCase(),
    displayStem: clean,
    hasNumber: false,
    num: 0,
  };
}

function stemsMatch(stemA, stemB) {
  if (!stemA || !stemB || stemA.length < 3 || stemB.length < 3) return false;
  if (stemA === stemB) return true;
  if (stemA + 's' === stemB || stemB + 's' === stemA) return true;
  if (stemA + 'e' === stemB || stemB + 'e' === stemA) return true;
  if (stemA + 'en' === stemB || stemB + 'en' === stemA) return true;
  return false;
}

function buildDeviceClusters(devices, enableClustering) {
  if (!enableClustering) {
    return devices.map((dev) => ({
      id: `single:${dev.key}`,
      title: dev.effectiveName,
      room: dev.effectiveRoom || '',
      primary: dev,
      members: [dev],
      isCluster: false,
      isCustomGroup: false,
      source: 'single',
    }));
  }

  const assigned = new Set();
  const clusters = [];

  const finalizeCluster = (id, title, members, isCustomGroup, source) => {
    // Pick best primary: huegroup > un-numbered with room > un-numbered > first bridged > first
    const sorted = [...members].sort((a, b) => {
      const score = (d) => {
        let s = 0;
        if (d.deviceInterface === 'huegroup') s += 100;
        if (!extractSeriesInfo(d.effectiveName).hasNumber) s += 40;
        if (d.effectiveRoom) s += 20;
        if (d.bridged) s += 10;
        return s;
      };
      const diff = score(b) - score(a);
      if (diff !== 0) return diff;
      return a.effectiveName.localeCompare(b.effectiveName, undefined, { numeric: true });
    });
    const primary = sorted[0];
    const room = primary.effectiveRoom || sorted.find((m) => m.effectiveRoom)?.effectiveRoom || '';
    const hasParentGroup =
      primary.deviceInterface === 'huegroup' ||
      (!extractSeriesInfo(primary.effectiveName).hasNumber &&
        sorted.slice(1).some((m) => extractSeriesInfo(m.effectiveName).hasNumber));

    clusters.push({
      id,
      title: title || primary.effectiveName,
      room,
      primary,
      hasParentGroup,
      members: sorted,
      isCluster: sorted.length > 1,
      isCustomGroup,
      source,
    });
  };

  // 1. Explicit user-defined custom groups (always win)
  const customMap = new Map();
  for (const dev of devices) {
    if (dev.effectiveGroup && !dev.isUngrouped) {
      const norm = dev.effectiveGroup.trim().toLowerCase();
      if (!customMap.has(norm)) customMap.set(norm, { title: dev.effectiveGroup.trim(), members: [] });
      customMap.get(norm).members.push(dev);
      assigned.add(dev.key);
    }
  }
  for (const [norm, grp] of customMap.entries()) {
    finalizeCluster(`custom:${norm}`, grp.title, grp.members, true, 'custom');
  }

  // 2. Multi-channel physical devices sharing the same serial AND deviceDisplayName prefix (e.g. Weather station)
  const bySerial = new Map();
  for (const dev of devices) {
    if (assigned.has(dev.key) || dev.isUngrouped) continue;
    if (!bySerial.has(dev.serial)) bySerial.set(dev.serial, []);
    bySerial.get(dev.serial).push(dev);
  }
  for (const [serial, list] of bySerial.entries()) {
    if (list.length < 2) continue;
    const baseDevName = (list[0].deviceDisplayName || '').trim().toLowerCase();
    // Only merge channels of the same serial when channels share the physical device name (avoids merging unrelated MDRC breaker relays)
    const allShareDeviceName =
      baseDevName.length >= 3 &&
      !baseDevName.includes('mdrc') &&
      !baseDevName.includes('gang') &&
      list.every((d) => d.channelDisplayName.toLowerCase().startsWith(baseDevName));
    if (allShareDeviceName) {
      list.forEach((d) => assigned.add(d.key));
      finalizeCluster(`serial:${serial}`, list[0].deviceDisplayName, list, false, 'multi-channel');
    }
  }

  // 3. Detect multi-device virtual bridge prefixes generically (e.g., 8-char Hue bridge prefix)
  const prefixSerials = new Map();
  for (const dev of devices) {
    if (dev.serial && dev.serial.length >= 10) {
      const pfx = dev.serial.slice(0, 8);
      if (!prefixSerials.has(pfx)) prefixSerials.set(pfx, new Set());
      prefixSerials.get(pfx).add(dev.serial);
    }
  }
  const virtualPrefixes = new Set(
    Array.from(prefixSerials.entries())
      .filter(([, s]) => s.size >= 2)
      .map(([pfx]) => pfx),
  );

  // 4. Sibling / Hue group + sub-entity series clustering
  const remaining = devices.filter((d) => !assigned.has(d.key) && !d.isUngrouped);
  // Seed buckets from numbered series or huegroups
  const remainingUsed = new Set();

  // Normalize interface family so e.g. Hue bulbs ('hue') cluster with Hue groups ('huegroup'),
  // but NEVER auto-cluster across unrelated ecosystems (e.g. 'hue' vs 'vdev:homeconnect-connector').
  const ifaceFamily = (d) => {
    const raw = (d.deviceInterface || '').trim().toLowerCase();
    if (raw === 'hue' || raw === 'huegroup') return 'hue';
    return raw || 'unknown';
  };

  // Group by compatible interface family AND (same virtual bridge prefix OR same non-empty room)
  const sameScope = (a, b) => {
    if (ifaceFamily(a) !== ifaceFamily(b)) return false;
    const pfxA = a.serial?.length >= 10 ? a.serial.slice(0, 8) : '';
    const pfxB = b.serial?.length >= 10 ? b.serial.slice(0, 8) : '';
    if (pfxA && pfxA === pfxB && virtualPrefixes.has(pfxA)) return true;
    if (a.effectiveRoom && a.effectiveRoom === b.effectiveRoom) return true;
    return false;
  };

  // First attach hue/sibling numbered bulbs to matching huegroup / un-numbered parent
  for (const parent of remaining) {
    if (remainingUsed.has(parent.key)) continue;
    const pInfo = extractSeriesInfo(parent.effectiveName);
    if (pInfo.hasNumber || pInfo.stem.length < 3) continue;

    const kids = remaining.filter((cand) => {
      if (cand.key === parent.key || remainingUsed.has(cand.key)) return false;
      if (!sameScope(parent, cand)) return false;
      const cInfo = extractSeriesInfo(cand.effectiveName);
      if (stemsMatch(pInfo.stem, cInfo.stem)) return true;
      // Match Hue group multi-word title (e.g. "Kitchen Hood" + "Kitchen Hood 1", "Kitchen Hood 2")
      if (
        parent.deviceInterface === 'huegroup' &&
        cand.deviceInterface === 'hue' &&
        cInfo.hasNumber &&
        cInfo.stem.length >= 4 &&
        pInfo.stem.startsWith(`${cInfo.stem} `)
      ) {
        return true;
      }
      return false;
    });

    if (kids.length > 0) {
      const members = [parent, ...kids];
      members.forEach((m) => {
        remainingUsed.add(m.key);
        assigned.add(m.key);
      });
      finalizeCluster(`series:${parent.key}`, parent.effectiveName, members, false, 'auto-group');
    }
  }

  // Next cluster remaining numbered siblings (e.g. "Hallway 1..5", "Spot 1..3")
  for (const seed of remaining) {
    if (remainingUsed.has(seed.key)) continue;
    const sInfo = extractSeriesInfo(seed.effectiveName);
    if (!sInfo.hasNumber || sInfo.stem.length < 3) continue;

    const siblings = remaining.filter((cand) => {
      if (remainingUsed.has(cand.key)) return false;
      if (cand.key === seed.key) return true;
      if (!sameScope(seed, cand)) return false;
      const cInfo = extractSeriesInfo(cand.effectiveName);
      return stemsMatch(sInfo.stem, cInfo.stem);
    });

    if (siblings.length >= 2) {
      siblings.forEach((m) => {
        remainingUsed.add(m.key);
        assigned.add(m.key);
      });
      finalizeCluster(`series:${sInfo.stem}:${seed.serial.slice(0, 8)}`, sInfo.displayStem, siblings, false, 'auto-series');
    }
  }

  // 5. Everything left becomes a normal single device card
  for (const dev of devices) {
    if (assigned.has(dev.key)) continue;
    clusters.push({
      id: `single:${dev.key}`,
      title: dev.effectiveName,
      room: dev.effectiveRoom || '',
      primary: dev,
      hasParentGroup: false,
      members: [dev],
      isCluster: false,
      isCustomGroup: false,
      source: 'single',
    });
  }

  clusters.sort((a, b) => a.title.localeCompare(b.title, undefined, { numeric: true }));
  return clusters;
}

function renderSingleCardHtml(dev, insideRoomSection) {
  const offline = isDeviceOffline(dev);
  const active = !offline && isDeviceActive(dev);
  const excluded = dev.effectiveType === 'excluded';
  const selected = state.selectedKeys.has(dev.key);
  const icon = TYPE_ICONS[dev.effectiveType] || TYPE_ICONS.excluded;
  const optionsHtml = dev.allowedTypes
    .map((t) => {
      const autoTag = t === dev.detectedType ? ' (Auto)' : '';
      const sel = t === dev.effectiveType ? 'selected' : '';
      return `<option value="${t}" ${sel}>${escapeHtml(TYPE_LABELS[t] || t)}${autoTag}</option>`;
    })
    .join('');

  const canUnhide = excluded && dev.detectedType !== 'excluded';
  const hideBtnHtml = excluded
    ? canUnhide
      ? `<button class="btn btn-hide-toggle is-hidden-state" data-action="quick-unhide" data-key="${escapeHtml(dev.key)}" title="Unhide and restore to Matter">${EYE_SVG}</button>`
      : ''
    : `<button class="btn btn-hide-toggle" data-action="quick-hide" data-key="${escapeHtml(dev.key)}" title="Hide from Matter">${EYE_OFF_SVG}</button>`;

  const ifaceBadge =
    dev.deviceInterface === 'huegroup'
      ? '<span class="badge badge-custom">Hue Group</span>'
      : dev.deviceInterface === 'hue'
        ? '<span class="badge badge-room">Hue</span>'
        : '';

  const iconBadge =
    dev.selectedIconLabel && !dev.isReassigned && ['light', 'outlet', 'pump', 'fan', 'switch'].includes(dev.effectiveType)
      ? `<span class="badge badge-room" title="Synced from free@home icon 0x${escapeHtml(dev.selectedIcon)}">${escapeHtml(dev.selectedIconLabel)}</span>`
      : '';

  return `
    <article class="device-card type-${escapeHtml(dev.effectiveType)} ${active ? 'is-active' : ''} ${offline ? 'is-unresponsive' : ''} ${excluded ? 'is-excluded' : ''} ${selected ? 'is-selected' : ''}" data-card-key="${escapeHtml(dev.key)}">
      <div class="device-head">
        <div class="device-id-wrap">
          <label class="device-select-wrap" title="Select for batch action (Shift+Click for range)">
            <input type="checkbox" class="device-select-cb" data-action="select-card" data-key="${escapeHtml(dev.key)}" ${selected ? 'checked' : ''} />
          </label>
          <div class="device-icon">${icon}</div>
          <div style="min-width:0">
            <div class="device-name" title="${escapeHtml(dev.effectiveName)}">${escapeHtml(dev.effectiveName)}</div>
            <div class="device-meta">
              ${
                !insideRoomSection
                  ? dev.effectiveRoom
                    ? `<span class="badge badge-room">${escapeHtml(dev.effectiveRoom)}</span>`
                    : `<span class="badge badge-warn">Unassigned${dev.floorName ? ` · ${escapeHtml(dev.floorName)}` : ''}</span>`
                  : !dev.effectiveRoom && dev.floorName
                    ? `<span class="badge badge-room">${escapeHtml(dev.floorName)}</span>`
                    : ''
              }
              ${offline ? `<span class="badge badge-danger">${dev.defect ? 'Defect' : 'Unresponsive'}</span>` : ''}
              ${ifaceBadge}
              ${iconBadge}
              ${dev.bridged ? `<span class="badge badge-ep">EP #${dev.bridged.endpointNumber ?? '?'}</span>` : '<span class="badge badge-off">Hidden</span>'}
              ${dev.isCustomized ? '<span class="badge badge-custom">Custom</span>' : ''}
              <span>${escapeHtml(dev.serial)}/${escapeHtml(dev.channelId)}</span>
            </div>
          </div>
        </div>
        ${hideBtnHtml}
      </div>

      ${dev.override?.notes ? `<div class="device-note">${escapeHtml(dev.override.notes)}</div>` : ''}

      <div class="device-controls">
        ${buildDeviceControlsHtml(dev)}
      </div>

      <div class="device-footer">
        <select class="reassign-select" data-action="quick-reassign" data-key="${escapeHtml(dev.key)}" title="Reassign Matter device type">
          ${optionsHtml}
        </select>
        <button class="btn btn-sm btn-secondary" data-action="inspect" data-key="${escapeHtml(dev.key)}">Details</button>
      </div>
    </article>`;
}

function buildClusterSummaryControlsHtml(cluster) {
  const cid = escapeHtml(cluster.id);
  // If cluster has an explicit primary actuator group (like "Living Room Spots"), control it directly!
  if (cluster.hasParentGroup && cluster.primary.effectiveType !== 'excluded') {
    return buildDeviceControlsHtml(cluster.primary);
  }

  // Otherwise check if members are switchable/dimmable -> provide Master On/Off toggle
  const switchables = cluster.members.filter(
    (m) =>
      m.effectiveType !== 'excluded' &&
      !isDeviceOffline(m) &&
      ['light', 'dimmable_light', 'outlet', 'switch', 'pump', 'fan'].includes(m.effectiveType),
  );
  if (switchables.length > 0) {
    const anyOn = switchables.some((m) => isDeviceActive(m));
    const onCount = switchables.filter((m) => isDeviceActive(m)).length;
    return `
      <div class="control-group">
        <span class="state-readout">${anyOn ? `${onCount}/${switchables.length} ON` : 'ALL OFF'}</span>
      </div>
      <button class="toggle-btn ${anyOn ? 'is-on' : ''}" data-action="cluster-toggle" data-cluster-id="${cid}" data-on="${anyOn}" aria-label="Toggle all in ${escapeHtml(cluster.title)}"></button>
    `;
  }
  if (cluster.members.every((m) => isDeviceOffline(m))) {
    return `<span class="unresponsive-banner">⊘ All entities unresponsive / offline</span>`;
  }

  // Multi-sensor summary (e.g. Weather station)
  const parts = [];
  for (const m of cluster.members) {
    const s = m.state || {};
    if (m.effectiveType === 'temperature_sensor' && s.measuredTemperature !== undefined) {
      parts.push(`${s.measuredTemperature.toFixed(1)} °C`);
    } else if (m.effectiveType === 'illuminance_sensor' && s.illuminanceLux !== undefined) {
      parts.push(`${Math.round(s.illuminanceLux)} lx`);
    } else if (m.effectiveType === 'contact_sensor') {
      parts.push(s.contactOpen ? 'OPEN' : 'CLOSED');
    } else if (m.effectiveType === 'occupancy_sensor') {
      parts.push(s.motionDetected ? 'MOTION' : 'CLEAR');
    }
  }
  return `<span class="state-readout">${escapeHtml(parts.join(' · ') || `${cluster.members.length} entities`)}</span>`;
}

function renderClusterCardHtml(cluster, insideRoomSection) {
  const cid = escapeHtml(cluster.id);
  const expanded = state.expandedClusters.has(cluster.id);
  const memberKeys = cluster.members.map((m) => m.key);
  const selectedCount = memberKeys.filter((k) => state.selectedKeys.has(k)).length;
  const allSelected = selectedCount === memberKeys.length && memberKeys.length > 0;
  const bridgedCount = cluster.members.filter((m) => Boolean(m.bridged)).length;
  const offlineCount = cluster.members.filter((m) => isDeviceOffline(m)).length;
  const allOffline = offlineCount === cluster.members.length && cluster.members.length > 0;
  const allExcluded = cluster.members.every((m) => m.effectiveType === 'excluded');
  const active = !allOffline && cluster.members.some((m) => isDeviceActive(m));
  const primaryType = cluster.primary.effectiveType;
  const icon = TYPE_ICONS[primaryType] || TYPE_ICONS.light;

  const subMembers = cluster.hasParentGroup ? cluster.members.slice(1) : [];
  const activeSubKeys = subMembers.filter((m) => m.effectiveType !== 'excluded').map((m) => m.key);

  const entityRowsHtml = cluster.members
    .map((m, idx) => {
      const mSelected = state.selectedKeys.has(m.key);
      const mExcluded = m.effectiveType === 'excluded';
      const mOffline = isDeviceOffline(m);
      const isPrimary = idx === 0 && cluster.hasParentGroup;
      const optionsHtml = m.allowedTypes
        .map((t) => {
          const autoTag = t === m.detectedType ? ' (Auto)' : '';
          const sel = t === m.effectiveType ? 'selected' : '';
          return `<option value="${t}" ${sel}>${escapeHtml(TYPE_LABELS[t] || t)}${autoTag}</option>`;
        })
        .join('');
      const canUnhide = mExcluded && m.detectedType !== 'excluded';
      const hideBtn = mExcluded
        ? canUnhide
          ? `<button class="btn btn-hide-toggle is-hidden-state" data-action="quick-unhide" data-key="${escapeHtml(m.key)}" title="Unhide">${EYE_SVG}</button>`
          : ''
        : `<button class="btn btn-hide-toggle" data-action="quick-hide" data-key="${escapeHtml(m.key)}" title="Hide from Matter">${EYE_OFF_SVG}</button>`;

      return `
        <div class="cluster-entity-row ${isPrimary ? 'is-primary' : ''} ${mOffline ? 'is-unresponsive' : ''} ${mExcluded ? 'is-excluded' : ''} ${mSelected ? 'is-selected' : ''}">
          <div class="cluster-entity-top">
            <div class="cluster-entity-title">
              <input type="checkbox" class="device-select-cb" data-action="select-card" data-key="${escapeHtml(m.key)}" ${mSelected ? 'checked' : ''} />
              <span title="${escapeHtml(m.effectiveName)}">${escapeHtml(m.effectiveName)}</span>
              ${isPrimary ? '<span class="badge badge-custom">Primary</span>' : ''}
              ${mOffline ? `<span class="badge badge-danger">${m.defect ? 'Defect' : 'Offline'}</span>` : ''}
              ${m.bridged ? `<span class="badge badge-ep">EP #${m.bridged.endpointNumber ?? '?'}</span>` : '<span class="badge badge-off">Hidden</span>'}
            </div>
            <div style="display:flex;gap:5px;align-items:center">
              ${hideBtn}
              <button class="btn btn-sm btn-secondary" data-action="ungroup-one" data-key="${escapeHtml(m.key)}" title="Split this entity out into its own standalone card">Split</button>
              <button class="btn btn-sm btn-secondary" data-action="inspect" data-key="${escapeHtml(m.key)}">Details</button>
            </div>
          </div>
          <div class="device-controls">${buildDeviceControlsHtml(m)}</div>
          <div class="cluster-entity-bottom">
            <select class="reassign-select" data-action="quick-reassign" data-key="${escapeHtml(m.key)}">${optionsHtml}</select>
            <span class="device-meta">${escapeHtml(m.serial)}/${escapeHtml(m.channelId)}</span>
          </div>
        </div>`;
    })
    .join('');

  const clusterHideBtn = allExcluded
    ? `<button class="btn btn-hide-toggle is-hidden-state" data-action="cluster-unhide" data-cluster-id="${cid}" title="Unhide all entities in this cluster">${EYE_SVG}</button>`
    : `<button class="btn btn-hide-toggle" data-action="cluster-hide" data-cluster-id="${cid}" title="Hide all entities in this cluster">${EYE_OFF_SVG}</button>`;

  return `
    <article class="device-card device-cluster-card type-${escapeHtml(primaryType)} ${active ? 'is-active' : ''} ${allOffline ? 'is-unresponsive' : ''} ${allExcluded ? 'is-excluded' : ''} ${allSelected ? 'is-selected' : ''} ${expanded ? 'is-expanded' : ''}" data-cluster-id="${cid}">
      <div class="device-head">
        <div class="device-id-wrap">
          <label class="device-select-wrap" title="Select all ${cluster.members.length} entities in this device">
            <input type="checkbox" class="device-select-cb" data-action="select-cluster" data-cluster-id="${cid}" ${allSelected ? 'checked' : ''} />
          </label>
          <div class="device-icon">${icon}</div>
          <div style="min-width:0">
            <div class="device-name" title="${escapeHtml(cluster.title)}">${escapeHtml(cluster.title)}</div>
            <div class="device-meta">
              ${
                !insideRoomSection
                  ? cluster.room
                    ? `<span class="badge badge-room">${escapeHtml(cluster.room)}</span>`
                    : '<span class="badge badge-warn">Unassigned</span>'
                  : ''
              }
              ${offlineCount > 0 ? `<span class="badge badge-danger">${allOffline ? 'Offline' : `${offlineCount}/${cluster.members.length} offline`}</span>` : ''}
              <span class="badge badge-custom">${cluster.members.length} entities</span>
              <span class="badge ${bridgedCount > 0 ? 'badge-ep' : 'badge-off'}">${bridgedCount}/${cluster.members.length} bridged</span>
              ${cluster.isCustomGroup ? '<span class="badge badge-room">Custom Group</span>' : ''}
            </div>
          </div>
        </div>
        ${clusterHideBtn}
      </div>

      <div class="device-controls">
        ${buildClusterSummaryControlsHtml(cluster)}
      </div>

      <div class="device-footer">
        <button class="btn btn-sm btn-secondary cluster-expand-btn" data-action="toggle-cluster" data-cluster-id="${cid}">
          <span>${expanded ? 'Hide' : 'Show'} ${cluster.members.length} entities</span>
          <span class="chev">▾</span>
        </button>
        <div style="display:flex;gap:6px">
          ${
            activeSubKeys.length > 0
              ? `<button class="btn btn-sm btn-secondary" data-action="cluster-hide-subs" data-cluster-id="${cid}" title="Keep '${escapeHtml(cluster.primary.effectiveName)}' bridged and hide the ${activeSubKeys.length} individual sub-entities from Matter">Hide ${activeSubKeys.length} sub-spots</button>`
              : ''
          }
          <button class="btn btn-sm btn-secondary" data-action="cluster-ungroup" data-cluster-id="${cid}" title="Ungroup into standalone cards">Ungroup</button>
        </div>
      </div>

      <div class="cluster-drawer">
        <div class="cluster-drawer-head">
          <span>Click any entity to toggle, reassign Matter type, hide, split out, or inspect raw datapoints.</span>
          <button class="btn btn-sm btn-secondary" data-action="select-cluster-btn" data-cluster-id="${cid}">Select all ${cluster.members.length}</button>
        </div>
        <div class="cluster-entity-list">
          ${entityRowsHtml}
        </div>
      </div>
    </article>`;
}

const TYPE_SUBGROUPS = [
  { id: 'lights', label: 'Lights & Dimmers', icon: TYPE_ICONS.light, types: new Set(['light', 'dimmable_light']) },
  { id: 'power', label: 'Outlets, Switches & Appliances', icon: TYPE_ICONS.outlet, types: new Set(['outlet', 'switch', 'pump', 'fan']) },
  { id: 'covers', label: 'Blinds & Shutters', icon: TYPE_ICONS.window_covering, types: new Set(['window_covering']) },
  { id: 'climate', label: 'Climate & Heating', icon: TYPE_ICONS.thermostat, types: new Set(['thermostat']) },
  {
    id: 'sensors',
    label: 'Sensors',
    icon: TYPE_ICONS.temperature_sensor,
    types: new Set(['contact_sensor', 'temperature_sensor', 'occupancy_sensor', 'illuminance_sensor']),
  },
  { id: 'hidden', label: 'Hidden / Excluded', icon: TYPE_ICONS.excluded, types: new Set(['excluded']) },
];

function getClusterSubgroupId(cluster) {
  if (cluster.members.every((m) => m.effectiveType === 'excluded')) return 'hidden';
  const ref =
    cluster.primary.effectiveType !== 'excluded'
      ? cluster.primary
      : cluster.members.find((m) => m.effectiveType !== 'excluded') || cluster.primary;
  for (const sg of TYPE_SUBGROUPS) {
    if (sg.types.has(ref.effectiveType)) return sg.id;
  }
  return 'power';
}

function renderDevices() {
  const search = $('filter-search').value.trim().toLowerCase();
  const roomFilter = $('filter-room').value;
  const typeFilter = $('filter-type').value;
  const groupByRoom = $('filter-group-rooms').checked;
  const subgroupEl = $('filter-subgroup-type');
  const subgroupByType = Boolean(subgroupEl?.checked);
  if (subgroupEl) {
    subgroupEl.disabled = !groupByRoom;
    const wrap = $('wrap-subgroup-type');
    if (wrap) wrap.style.opacity = groupByRoom ? '1' : '0.45';
  }
  const clusterDevices = $('filter-cluster-devices').checked;
  const showHidden = $('filter-show-hidden').checked;
  const showAll = $('filter-show-all').checked;

  const hiddenActuatorCount = state.devices.filter(
    (d) => d.category !== 'non_actuator' && d.effectiveType === 'excluded',
  ).length;
  $('label-show-hidden').textContent = `Show hidden (${hiddenActuatorCount})`;

  // Step 1: Visibility filtering (before clustering, so hidden sub-entities respect "Show hidden")
  const visibleDevices = state.devices.filter((dev) => {
    if (!showAll && dev.category === 'non_actuator' && dev.effectiveType === 'excluded') {
      return false;
    }
    if (!showHidden && typeFilter !== 'excluded' && dev.effectiveType === 'excluded') {
      return false;
    }
    if (typeFilter && dev.effectiveType !== typeFilter) return false;
    return true;
  });

  // Step 2: Build clusters (so Hue sub-spots inherit their parent's room!)
  const allClusters = buildDeviceClusters(visibleDevices, clusterDevices);

  // Step 3: Filter clusters by Room and Search
  const filteredClusters = allClusters.filter((cluster) => {
    if (roomFilter === '__unassigned__') {
      if (cluster.room) return false;
    } else if (roomFilter && cluster.room !== roomFilter) {
      return false;
    }
    if (search) {
      const hay = [
        cluster.title,
        cluster.room,
        ...cluster.members.map(
          (d) =>
            `${d.effectiveName} ${d.defaultName} ${d.effectiveRoom} ${d.serial} ${d.channelId} ${d.functionName} ${d.functionId} ${d.override?.notes || ''}`,
        ),
      ]
        .join(' ')
        .toLowerCase();
      if (!hay.includes(search)) return false;
    }
    return true;
  });

  state.clustersById.clear();
  state.roomKeysMap.clear();
  state.subgroupKeysMap.clear();
  const flatVisibleKeys = [];
  for (const c of filteredClusters) {
    state.clustersById.set(c.id, c);
    for (const m of c.members) flatVisibleKeys.push(m.key);
  }
  state.lastVisibleKeys = flatVisibleKeys;

  const existingSet = new Set(state.devices.map((d) => d.key));
  for (const k of Array.from(state.selectedKeys)) {
    if (!existingSet.has(k)) state.selectedKeys.delete(k);
  }
  updateBatchBar();

  const container = $('devices-container');
  const empty = $('devices-empty');

  if (filteredClusters.length === 0) {
    container.innerHTML = '';
    empty.classList.remove('hidden');
    if (state.devices.length === 0) {
      $('devices-empty-title').textContent = 'No devices discovered yet';
      $('devices-empty-desc').textContent = 'Configure your SysAP 2.0 Local API connection to automatically load all free@home channels.';
    } else if (hiddenActuatorCount > 0 && !showHidden) {
      $('devices-empty-title').textContent = 'No visible devices match your filters';
      $('devices-empty-desc').textContent = `${hiddenActuatorCount} hidden device(s) are currently excluded. Enable "Show hidden" to view or restore them.`;
    } else {
      $('devices-empty-title').textContent = 'No channels match your filters';
      $('devices-empty-desc').textContent = 'Try clearing the search query or enabling "Show wall buttons & auxiliary".';
    }
    return;
  }

  empty.classList.add('hidden');

  if (!groupByRoom) {
    container.innerHTML = `<div class="devices-grid">${filteredClusters
      .map((c) => (c.isCluster ? renderClusterCardHtml(c, false) : renderSingleCardHtml(c.primary, false)))
      .join('')}</div>`;
    return;
  }

  // Group clusters into collapsible Room sections (named rooms sorted A-Z, Unassigned last)
  const byRoom = new Map();
  for (const c of filteredClusters) {
    const rKey = c.room || '__unassigned__';
    if (!byRoom.has(rKey)) byRoom.set(rKey, []);
    byRoom.get(rKey).push(c);
  }
  const sortedRoomKeys = Array.from(byRoom.keys()).sort((a, b) => {
    if (a === '__unassigned__') return 1;
    if (b === '__unassigned__') return -1;
    return a.localeCompare(b);
  });

  container.innerHTML = sortedRoomKeys
    .map((rKey) => {
      const roomClusters = byRoom.get(rKey);
      const isUnassigned = rKey === '__unassigned__';
      const label = isUnassigned ? 'Unassigned / No Room' : rKey;
      const roomKeys = roomClusters.flatMap((c) => c.members.map((m) => m.key));
      state.roomKeysMap.set(rKey, roomKeys);
      const roomSelectedAll = roomKeys.length > 0 && roomKeys.every((k) => state.selectedKeys.has(k));
      const collapsed = state.collapsedRooms.has(rKey);
      const activeCount = roomClusters.reduce(
        (acc, c) => acc + c.members.filter((m) => isDeviceActive(m)).length,
        0,
      );
      const offlineCount = roomClusters.reduce(
        (acc, c) => acc + c.members.filter((m) => isDeviceOffline(m)).length,
        0,
      );
      const bridgedInRoom = roomClusters.reduce(
        (acc, c) => acc + c.members.filter((m) => Boolean(m.bridged)).length,
        0,
      );

      let roomBodyHtml;
      if (subgroupByType) {
        const bySubgroup = new Map();
        for (const c of roomClusters) {
          const sgId = getClusterSubgroupId(c);
          if (!bySubgroup.has(sgId)) bySubgroup.set(sgId, []);
          bySubgroup.get(sgId).push(c);
        }
        const subgroupBlocks = TYPE_SUBGROUPS.filter((sg) => bySubgroup.has(sg.id))
          .map((sg) => {
            const sgClusters = bySubgroup.get(sg.id);
            const sgKey = `${rKey}::${sg.id}`;
            const sgKeys = sgClusters.flatMap((c) => c.members.map((m) => m.key));
            state.subgroupKeysMap.set(sgKey, sgKeys);
            const sgSelectedAll = sgKeys.length > 0 && sgKeys.every((k) => state.selectedKeys.has(k));
            const sgCollapsed = state.collapsedSubgroups.has(sgKey);
            const sgActive = sgClusters.reduce(
              (acc, c) => acc + c.members.filter((m) => isDeviceActive(m)).length,
              0,
            );
            const sgOffline = sgClusters.reduce(
              (acc, c) => acc + c.members.filter((m) => isDeviceOffline(m)).length,
              0,
            );
            const sgCardsHtml = sgClusters
              .map((c) => (c.isCluster ? renderClusterCardHtml(c, true) : renderSingleCardHtml(c.primary, true)))
              .join('');

            return `
              <div class="type-subgroup ${sgCollapsed ? 'is-collapsed' : ''}" data-subgroup-key="${escapeHtml(sgKey)}">
                <div class="type-subgroup-head">
                  <div class="type-subgroup-left">
                    <input type="checkbox" class="device-select-cb" data-action="select-subgroup" data-subgroup-key="${escapeHtml(sgKey)}" ${sgSelectedAll ? 'checked' : ''} title="Select all ${sgKeys.length} entities in ${escapeHtml(sg.label)}" />
                    <button class="type-subgroup-btn" data-action="toggle-subgroup" data-subgroup-key="${escapeHtml(sgKey)}">
                      <span class="chev">▾</span>
                      <span class="type-subgroup-icon">${sg.icon}</span>
                      <span>${escapeHtml(sg.label)}</span>
                    </button>
                  </div>
                  <div class="room-header-meta">
                    <span class="badge badge-room">${sgClusters.length}</span>
                    ${sgActive > 0 ? `<span class="badge badge-warn">${sgActive} active</span>` : ''}
                    ${sgOffline > 0 ? `<span class="badge badge-danger">${sgOffline} offline</span>` : ''}
                  </div>
                </div>
                <div class="devices-grid">${sgCardsHtml}</div>
              </div>`;
          })
          .join('');
        roomBodyHtml = `<div class="room-subgroups">${subgroupBlocks}</div>`;
      } else {
        const cardsHtml = roomClusters
          .map((c) => (c.isCluster ? renderClusterCardHtml(c, true) : renderSingleCardHtml(c.primary, true)))
          .join('');
        roomBodyHtml = `<div class="devices-grid">${cardsHtml}</div>`;
      }

      return `
        <section class="room-section ${isUnassigned ? 'is-unassigned' : ''} ${collapsed ? 'is-collapsed' : ''}" data-room-key="${escapeHtml(rKey)}">
          <div class="room-header">
            <div class="room-header-left">
              <input type="checkbox" class="device-select-cb" data-action="select-room" data-room-key="${escapeHtml(rKey)}" ${roomSelectedAll ? 'checked' : ''} title="Select all ${roomKeys.length} entities in ${escapeHtml(label)}" />
              <button class="room-toggle-btn" data-action="toggle-room" data-room-key="${escapeHtml(rKey)}">
                <span class="chev">▾</span>
                <span>${escapeHtml(label)}</span>
              </button>
            </div>
            <div class="room-header-meta">
              <span class="badge badge-room">${roomClusters.length} device${roomClusters.length === 1 ? '' : 's'} · ${roomKeys.length} entit${roomKeys.length === 1 ? 'y' : 'ies'}</span>
              <span class="badge ${bridgedInRoom > 0 ? 'badge-ep' : 'badge-off'}">${bridgedInRoom} bridged</span>
              ${activeCount > 0 ? `<span class="badge badge-warn">${activeCount} active</span>` : ''}
              ${offlineCount > 0 ? `<span class="badge badge-danger">${offlineCount} offline</span>` : ''}
              ${
                bridgedInRoom > 0
                  ? `<button class="btn btn-sm btn-secondary" data-action="hide-room" data-room-key="${escapeHtml(rKey)}" title="Hide all visible devices in ${escapeHtml(label)} from Matter">Hide room</button>`
                  : ''
              }
            </div>
          </div>
          ${roomBodyHtml}
        </section>`;
    })
    .join('');
}

// Device interactions (delegated)
async function runBatchAction(channelKeys, action, extra = {}) {
  if (!channelKeys.length) return;
  const res = await api('/api/devices/overrides/batch', {
    method: 'POST',
    body: JSON.stringify({ channelKeys, action, ...extra }),
  });
  state.devices = res.devices;
  state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
  state.selectedKeys.clear();
  state.lastCheckedKey = null;
  renderRoomFilter();
  renderDevices();
  floorplan?.render();
  const skipNote = res.skipped?.length ? ` (${res.skipped.length} incompatible skipped)` : '';
  if (action === 'hide') {
    toast(`Hidden ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} from Matter`, 'ok');
  } else if (action === 'unhide') {
    toast(`Restored ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} to Matter`, 'ok');
  } else if (action === 'reassign') {
    toast(`Reassigned ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} → ${TYPE_LABELS[extra.matterType] || extra.matterType}${skipNote}`, 'ok');
  } else if (action === 'setRoom') {
    toast(
      extra.customRoom
        ? `Moved ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} to "${extra.customRoom}"`
        : `Reset room override on ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'}`,
      'ok',
    );
  } else if (action === 'setGroup') {
    toast(`Grouped ${res.updatedCount} entities into "${extra.customGroup}"`, 'ok');
  } else if (action === 'ungroup') {
    toast(`Ungrouped ${res.updatedCount} entit${res.updatedCount === 1 ? 'y' : 'ies'} into standalone cards`, 'info');
  } else {
    toast(`Updated ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'}`, 'ok');
  }
}

function initDeviceEvents() {
  const container = $('devices-container');

  container.addEventListener('click', async (e) => {
    const roomCb = e.target.closest('input[data-action="select-room"]');
    if (roomCb) {
      const rKey = roomCb.dataset.roomKey;
      const keys = state.roomKeysMap.get(rKey) || [];
      keys.forEach((k) => {
        if (roomCb.checked) state.selectedKeys.add(k);
        else state.selectedKeys.delete(k);
      });
      renderDevices();
      return;
    }

    const subgroupCb = e.target.closest('input[data-action="select-subgroup"]');
    if (subgroupCb) {
      const sgKey = subgroupCb.dataset.subgroupKey;
      const keys = state.subgroupKeysMap.get(sgKey) || [];
      keys.forEach((k) => {
        if (subgroupCb.checked) state.selectedKeys.add(k);
        else state.selectedKeys.delete(k);
      });
      renderDevices();
      return;
    }

    const clusterCb = e.target.closest('input[data-action="select-cluster"]');
    if (clusterCb) {
      const cluster = state.clustersById.get(clusterCb.dataset.clusterId);
      if (cluster) {
        cluster.members.forEach((m) => {
          if (clusterCb.checked) state.selectedKeys.add(m.key);
          else state.selectedKeys.delete(m.key);
        });
        renderDevices();
      }
      return;
    }

    const cb = e.target.closest('input[data-action="select-card"]');
    if (cb) {
      const key = cb.dataset.key;
      const checked = cb.checked;
      if (e.shiftKey && state.lastCheckedKey && state.lastVisibleKeys.includes(state.lastCheckedKey)) {
        const a = state.lastVisibleKeys.indexOf(state.lastCheckedKey);
        const b = state.lastVisibleKeys.indexOf(key);
        if (a !== -1 && b !== -1) {
          const [start, end] = a < b ? [a, b] : [b, a];
          for (let i = start; i <= end; i++) {
            if (checked) state.selectedKeys.add(state.lastVisibleKeys[i]);
            else state.selectedKeys.delete(state.lastVisibleKeys[i]);
          }
          renderDevices();
          return;
        }
      }
      if (checked) state.selectedKeys.add(key);
      else state.selectedKeys.delete(key);
      state.lastCheckedKey = key;
      const card = cb.closest('.device-card, .cluster-entity-row');
      if (card) card.classList.toggle('is-selected', checked);
      updateBatchBar();
      return;
    }

    const btn = e.target.closest('[data-action]');
    if (!btn) return;
    const action = btn.dataset.action;

    // Room & cluster-level actions
    try {
      if (action === 'toggle-room') {
        const rKey = btn.dataset.roomKey;
        if (state.collapsedRooms.has(rKey)) state.collapsedRooms.delete(rKey);
        else state.collapsedRooms.add(rKey);
        renderDevices();
        return;
      }
      if (action === 'toggle-subgroup') {
        const sgKey = btn.dataset.subgroupKey;
        if (state.collapsedSubgroups.has(sgKey)) state.collapsedSubgroups.delete(sgKey);
        else state.collapsedSubgroups.add(sgKey);
        renderDevices();
        return;
      }
      if (action === 'hide-room') {
        const keys = state.roomKeysMap.get(btn.dataset.roomKey) || [];
        if (keys.length) await runBatchAction(keys, 'hide');
        return;
      }
      if (action === 'toggle-cluster') {
        const cid = btn.dataset.clusterId;
        if (state.expandedClusters.has(cid)) state.expandedClusters.delete(cid);
        else state.expandedClusters.add(cid);
        renderDevices();
        return;
      }
      if (action === 'select-cluster-btn') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) {
          cluster.members.forEach((m) => state.selectedKeys.add(m.key));
          renderDevices();
        }
        return;
      }
      if (action === 'cluster-hide') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) await runBatchAction(cluster.members.map((m) => m.key), 'hide');
        return;
      }
      if (action === 'cluster-unhide') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) await runBatchAction(cluster.members.map((m) => m.key), 'unhide');
        return;
      }
      if (action === 'cluster-hide-subs') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster && cluster.hasParentGroup) {
          const subKeys = cluster.members.slice(1).map((m) => m.key);
          await runBatchAction(subKeys, 'hide');
        }
        return;
      }
      if (action === 'cluster-ungroup') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) {
          state.expandedClusters.delete(cluster.id);
          await runBatchAction(cluster.members.map((m) => m.key), 'ungroup');
        }
        return;
      }
      if (action === 'cluster-toggle') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) {
          const nextOn = btn.dataset.on !== 'true';
          const targets = cluster.members.filter(
            (m) =>
              m.effectiveType !== 'excluded' &&
              !isDeviceOffline(m) &&
              ['light', 'dimmable_light', 'outlet', 'switch', 'pump', 'fan'].includes(m.effectiveType),
          );
          if (!targets.length) {
            toast(`All entities in "${cluster.title}" are currently unresponsive / offline`, 'err');
            return;
          }
          await Promise.all(
            targets.map((m) =>
              api('/api/devices/command', {
                method: 'POST',
                body: JSON.stringify({ channelKey: m.key, action: 'onOff', value: nextOn }),
              }),
            ),
          );
        }
        return;
      }
    } catch (err) {
      toast(err.message, 'err');
      return;
    }

    const key = btn.dataset.key;
    const dev = state.devices.find((d) => d.key === key);
    if (!dev) return;

    try {
      if (action === 'quick-hide') {
        await runBatchAction([key], 'hide');
      } else if (action === 'quick-unhide') {
        await runBatchAction([key], 'unhide');
      } else if (action === 'ungroup-one') {
        await runBatchAction([key], 'ungroup');
      } else if (action === 'toggle-onoff') {
        const nextOn = btn.dataset.on !== 'true';
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'onOff', value: nextOn }),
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
        const nextOn = btn.dataset.on !== 'true';
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'thermostatEnabled', value: nextOn }),
        });
      } else if (action === 'inspect') {
        openDeviceModal(dev);
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  container.addEventListener('change', async (e) => {
    const el = e.target.closest('[data-action]');
    if (!el) return;
    const action = el.dataset.action;
    const key = el.dataset.key;
    const dev = state.devices.find((d) => d.key === key);
    if (!dev) return;

    try {
      if (action === 'quick-reassign') {
        const newType = el.value;
        const nextOverride = { ...(dev.override || {}) };
        if (newType === dev.detectedType) {
          delete nextOverride.matterType;
        } else {
          nextOverride.matterType = newType;
        }
        const hasAny = Object.keys(nextOverride).length > 0;
        const res = await api('/api/devices/override', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, override: hasAny ? nextOverride : null }),
        });
        state.devices = res.devices;
        state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
        renderRoomFilter();
        renderDevices();
        floorplan?.render();
        toast(`Reassigned "${dev.effectiveName}" → ${TYPE_LABELS[newType] || newType}`, 'ok');
      } else if (action === 'slider-brightness') {
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'brightness', value: Number(el.value) }),
        });
      } else if (action === 'slider-blind') {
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

  [
    'filter-search',
    'filter-room',
    'filter-type',
    'filter-group-rooms',
    'filter-subgroup-type',
    'filter-cluster-devices',
    'filter-show-hidden',
    'filter-show-all',
  ].forEach((id) => {
    $(id).addEventListener('input', renderDevices);
    $(id).addEventListener('change', renderDevices);
  });

  $('btn-select-visible').addEventListener('click', () => {
    const allSelected =
      state.lastVisibleKeys.length > 0 && state.lastVisibleKeys.every((k) => state.selectedKeys.has(k));
    if (allSelected) {
      state.lastVisibleKeys.forEach((k) => state.selectedKeys.delete(k));
    } else {
      state.lastVisibleKeys.forEach((k) => state.selectedKeys.add(k));
    }
    renderDevices();
  });

  $('btn-select-unassigned').addEventListener('click', () => {
    const keys = state.devices
      .filter((d) => !d.effectiveRoom && d.category !== 'non_actuator' && d.effectiveType !== 'excluded')
      .map((d) => d.key);
    keys.forEach((k) => state.selectedKeys.add(k));
    if (keys.length) {
      $('filter-room').value = '__unassigned__';
      renderDevices();
      toast(`Selected ${keys.length} unassigned device${keys.length === 1 ? '' : 's'} — click "Hide from Matter" to exclude them`, 'info');
    }
  });

  $('btn-batch-hide').addEventListener('click', async () => {
    try {
      await runBatchAction(Array.from(state.selectedKeys), 'hide');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-unhide').addEventListener('click', async () => {
    try {
      await runBatchAction(Array.from(state.selectedKeys), 'unhide');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-room').addEventListener('click', async () => {
    try {
      const roomName = $('batch-room-input').value.trim();
      await runBatchAction(Array.from(state.selectedKeys), 'setRoom', { customRoom: roomName });
      $('batch-room-input').value = '';
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-group').addEventListener('click', async () => {
    const keys = Array.from(state.selectedKeys);
    if (!keys.length) return;
    const firstDev = state.devices.find((d) => d.key === keys[0]);
    const suggested = firstDev ? extractSeriesInfo(firstDev.effectiveName).displayStem : '';
    const groupName = prompt('Enter device cluster / group name (e.g. "Living Room Spots"):', suggested);
    if (!groupName || !groupName.trim()) return;
    try {
      await runBatchAction(keys, 'setGroup', { customGroup: groupName.trim() });
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-ungroup').addEventListener('click', async () => {
    try {
      await runBatchAction(Array.from(state.selectedKeys), 'ungroup');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-reassign').addEventListener('click', async () => {
    try {
      const targetType = $('batch-reassign-type').value;
      await runBatchAction(Array.from(state.selectedKeys), 'reassign', { matterType: targetType });
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-clear').addEventListener('click', () => {
    state.selectedKeys.clear();
    state.lastCheckedKey = null;
    renderDevices();
  });
}

// Device Modal
function openDeviceModal(dev) {
  $('edit-channel-key').value = dev.key;
  $('modal-title').textContent = dev.effectiveName;
  const subParts = [
    `${dev.serial}/${dev.channelId}`,
    `${dev.functionName} (0x${dev.functionId})`,
    `Detected: ${TYPE_LABELS[dev.detectedType] || dev.detectedType}`,
  ];
  if (dev.selectedIconLabel) {
    subParts.push(`SysAP Icon: ${dev.selectedIconLabel} (0x${dev.selectedIcon})`);
  }
  if (isDeviceOffline(dev)) {
    subParts.push(dev.defect ? 'STATUS: DEFECT' : 'STATUS: UNRESPONSIVE / OFFLINE');
  }
  $('modal-subtitle').textContent = subParts.join(' · ');

  const sel = $('edit-matter-type');
  sel.innerHTML = dev.allowedTypes
    .map((t) => {
      const autoTag = t === dev.detectedType ? ' (Auto-detected)' : '';
      return `<option value="${t}" ${t === dev.effectiveType ? 'selected' : ''}>${escapeHtml(TYPE_LABELS[t] || t)}${autoTag}</option>`;
    })
    .join('');

  $('edit-custom-name').value = dev.override?.customName || '';
  $('edit-custom-room').value = dev.override?.customRoom || '';
  $('edit-custom-group').value = dev.override?.customGroup || '';
  if ($('edit-sync-name-sysap')) $('edit-sync-name-sysap').checked = true;
  $('edit-ungrouped').checked = Boolean(dev.override?.ungrouped);
  $('edit-notes').value = dev.override?.notes || '';
  $('edit-invert-position').checked = Boolean(dev.override?.invertPosition);
  $('edit-invert-contact').checked = Boolean(dev.override?.invertContact);
  $('wrap-invert-pos').classList.toggle('hidden', !dev.allowedTypes.includes('window_covering'));
  $('wrap-invert-contact').classList.toggle('hidden', !dev.allowedTypes.includes('contact_sensor'));

  $('modal-dp-tbody').innerHTML = (dev.datapoints || [])
    .map(
      (dp) => `
    <tr>
      <td>${escapeHtml(dp.id)}</td>
      <td><span class="badge ${dp.direction === 'input' ? 'badge-custom' : 'badge-ep'}">${dp.direction}</span></td>
      <td>${dp.pairingId}</td>
      <td>${escapeHtml(dp.pairingName)}</td>
      <td><strong>${escapeHtml(dp.value === '' ? '—' : dp.value)}</strong></td>
    </tr>`,
    )
    .join('');

  $('device-modal').classList.remove('hidden');
}

function closeDeviceModal() {
  $('device-modal').classList.add('hidden');
}

function initModal() {
  $('btn-modal-close').addEventListener('click', closeDeviceModal);
  $('device-modal').addEventListener('click', (e) => {
    if (e.target === $('device-modal')) closeDeviceModal();
  });

  $('form-device-edit').addEventListener('submit', async (e) => {
    e.preventDefault();
    const key = $('edit-channel-key').value;
    const dev = state.devices.find((d) => d.key === key);
    if (!dev) return;

    const chosenType = $('edit-matter-type').value;
    const override = {};
    if (chosenType !== dev.detectedType) override.matterType = chosenType;
    const customName = $('edit-custom-name').value.trim();
    if (customName) override.customName = customName;
    const customRoom = $('edit-custom-room').value.trim();
    if (customRoom) override.customRoom = customRoom;
    const customGroup = $('edit-custom-group').value.trim();
    if ($('edit-ungrouped').checked) {
      override.ungrouped = true;
    } else if (customGroup) {
      override.customGroup = customGroup;
    }
    const notes = $('edit-notes').value.trim();
    if (notes) override.notes = notes;
    if ($('edit-invert-position').checked) override.invertPosition = true;
    if ($('edit-invert-contact').checked) override.invertContact = true;

    try {
      const syncNameToSysAp = Boolean($('edit-sync-name-sysap')?.checked);
      const res = await api('/api/devices/override', {
        method: 'POST',
        body: JSON.stringify({
          channelKey: key,
          override: Object.keys(override).length ? override : null,
          syncNameToSysAp,
        }),
      });
      state.devices = res.devices;
      state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
      renderRoomFilter();
      renderDevices();
      floorplan?.render();
      closeDeviceModal();
      if (res.syncedNameToSysAp) {
        toast('Saved & synced name back to free@home SysAP and Matter', 'ok');
      } else if (res.sysapSyncWarning) {
        toast(`Saved in Matter Bridge (SysAP name sync failed: ${res.sysapSyncWarning})`, 'info');
      } else {
        toast('Saved device configuration and synced to Matter', 'ok');
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-reset-override').addEventListener('click', async () => {
    const key = $('edit-channel-key').value;
    try {
      const res = await api('/api/devices/override', {
        method: 'POST',
        body: JSON.stringify({ channelKey: key, override: null }),
      });
      state.devices = res.devices;
      state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
      renderRoomFilter();
      renderDevices();
      floorplan?.render();
      closeDeviceModal();
      toast('Reset device to auto-detected defaults', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });
}

// SysAP & Matter Forms
function initForms() {
  $('input-sysap-protocol').addEventListener('change', (e) => {
    const portInput = $('input-sysap-port');
    if (e.target.value === 'https' && portInput.value === '80') portInput.value = '443';
    if (e.target.value === 'http' && portInput.value === '443') portInput.value = '80';
  });

  const collectSysApForm = () => ({
    host: $('input-sysap-host').value.trim(),
    protocol: $('input-sysap-protocol').value,
    port: Number($('input-sysap-port').value),
    username: $('input-sysap-username').value.trim(),
    password: $('input-sysap-password').value,
    pollFallbackSeconds: Number($('input-sysap-poll').value) || 300,
    rejectUnauthorized: $('input-sysap-tls').checked,
  });

  $('btn-test-sysap').addEventListener('click', async () => {
    const box = $('sysap-test-result');
    box.className = 'test-result';
    box.textContent = 'Testing SysAP Local API connection...';
    try {
      const res = await api('/api/sysap/test', {
        method: 'POST',
        body: JSON.stringify(collectSysApForm()),
      });
      box.className = 'test-result ok';
      box.innerHTML = `<strong>Connected!</strong> "${escapeHtml(res.sysapName)}" — found <strong>${res.totalChannels}</strong> channels (${res.supportedChannels} controllable/sensors) in ${res.latencyMs}ms.`;
    } catch (err) {
      box.className = 'test-result err';
      box.innerHTML = `<strong>Connection failed:</strong> ${escapeHtml(err.message)}`;
    }
  });

  $('form-sysap').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const res = await api('/api/sysap/config', {
        method: 'PUT',
        body: JSON.stringify(collectSysApForm()),
      });
      $('input-sysap-password').value = '';
      renderStatus(res.status);
      await loadDevices();
      toast('SysAP saved and devices discovered!', 'ok');
      switchTab('devices');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-rediscover').addEventListener('click', async () => {
    try {
      const res = await api('/api/sysap/rediscover', { method: 'POST' });
      await loadDevices();
      toast(`Re-discovered ${res.discovered} channels (${res.bridged} bridged to Matter)`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-open-window').addEventListener('click', async () => {
    try {
      const res = await api('/api/matter/commission', {
        method: 'POST',
        body: JSON.stringify({ timeoutSeconds: 300 }),
      });
      if (res.status) renderStatus(res.status);
      if (res.qrSvg) $('matter-qr-box').innerHTML = res.qrSvg;
      $('matter-manual-code').textContent = formatManualCode(res.manualPairingCode);
      $('matter-qr-code').textContent = res.qrPairingCode;
      toast('Matter commissioning window opened for 5 minutes!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-close-window')?.addEventListener('click', async () => {
    try {
      const res = await api('/api/matter/commission/close', { method: 'POST' });
      if (res.status) renderStatus(res.status);
      toast(res.closed ? 'Matter commissioning window closed.' : 'No active multi-admin window to close.', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  const handleReannounce = async () => {
    try {
      const res = await api('/api/matter/reannounce', { method: 'POST' });
      if (res.status) renderStatus(res.status);
      toast(`Operational mDNS re-announced (#${res.announceCount}) with TTL=255!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  };
  $('btn-reannounce-mdns')?.addEventListener('click', handleReannounce);
  $('btn-banner-reannounce')?.addEventListener('click', handleReannounce);

  $('btn-copy-manual').addEventListener('click', () => {
    const code = state.status?.matter?.manualPairingCode;
    if (!code) return;
    navigator.clipboard?.writeText(code).then(() => toast('Copied 11-digit pairing code', 'ok'));
  });

  $('btn-copy-qr').addEventListener('click', () => {
    const code = state.status?.matter?.qrPairingCode;
    if (!code) return;
    navigator.clipboard?.writeText(code).then(() => toast('Copied QR payload', 'ok'));
  });

  $('form-matter-config').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const res = await api('/api/matter/config', {
        method: 'PUT',
        body: JSON.stringify({
          bridgeName: $('input-matter-name').value.trim(),
          port: Number($('input-matter-port').value),
        }),
      });
      renderStatus(res.status);
      toast('Matter Bridge settings saved and restarted', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-factory-reset').addEventListener('click', async () => {
    const typed = prompt('Type RESET to erase all paired Matter fabrics (Apple Home / HA) and start fresh:');
    if (typed !== 'RESET') return;
    try {
      const res = await api('/api/matter/factory-reset', {
        method: 'POST',
        body: JSON.stringify({ confirm: 'RESET' }),
      });
      renderStatus(res.status);
      toast('Matter fabrics reset — ready to pair fresh', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });
}

// MCP Server & Access Tokens
function getMcpBaseOrigin() {
  const origin = window.location.origin;
  if (origin && origin !== 'null' && !origin.includes('localhost') && !origin.includes('127.0.0.1')) {
    return origin;
  }
  const ip = state.status?.network?.ipv4?.[0];
  const port = state.status?.config?.web?.port || window.location.port || 8080;
  return ip ? `http://${ip}:${port}` : origin;
}

function maskSecretToken(tok) {
  if (!tok) return '—';
  if (tok.length <= 16) return '••••••••••••';
  return `${tok.slice(0, 12)}••••••••••••••••${tok.slice(-4)}`;
}

function getSelectedActiveMcpToken() {
  const tokens = state.mcp?.tokens || [];
  const active = tokens.filter((t) => !t.revokedAt && t.tokenValue);
  if (!active.length) return null;
  return active.find((t) => t.id === state.mcpSelectedTokenId) || active[0];
}

function buildMcpSnippet(kind, baseUrl, tokenObj) {
  const stdUrl = `${baseUrl}/mcp`;
  const tok = tokenObj?.tokenValue || '<CREATE_TOKEN_FIRST>';
  const shownTok = state.mcpRevealSecrets || !tokenObj ? tok : `${tok.slice(0, 12)}...<COPY_TO_USE>`;
  const privUrl = `${baseUrl}/mcp/t/${shownTok}`;

  if (kind === 'header') {
    return JSON.stringify(
      {
        mcpServers: {
          freeathome: {
            url: stdUrl,
            headers: {
              Authorization: `Bearer ${shownTok}`,
            },
          },
        },
      },
      null,
      2,
    );
  }
  if (kind === 'private') {
    return JSON.stringify(
      {
        mcpServers: {
          freeathome: {
            url: privUrl,
          },
        },
      },
      null,
      2,
    );
  }
  if (kind === 'cli') {
    return `# Using Bearer Header (recommended)\nagy mcp add --type http -H "Authorization: Bearer ${shownTok}" freeathome "${stdUrl}"\n\n# Or using Private Token URL\nagy mcp add --type http freeathome "${privUrl}"`;
  }
  return `curl -sS -X POST "${stdUrl}" \\\n  -H "Content-Type: application/json" \\\n  -H "Authorization: Bearer ${shownTok}" \\\n  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'`;
}

function buildMcpSnippetReal(kind, baseUrl, tokenObj) {
  const prev = state.mcpRevealSecrets;
  state.mcpRevealSecrets = true;
  const out = buildMcpSnippet(kind, baseUrl, tokenObj);
  state.mcpRevealSecrets = prev;
  return out;
}

function copyText(text, label) {
  if (!text) return;
  if (navigator.clipboard?.writeText) {
    navigator.clipboard.writeText(text).then(
      () => toast(`Copied ${label}`, 'ok'),
      () => fallbackCopy(text, label),
    );
  } else {
    fallbackCopy(text, label);
  }
}

function fallbackCopy(text, label) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  try {
    document.execCommand('copy');
    toast(`Copied ${label}`, 'ok');
  } catch {
    toast('Clipboard copy failed — select and copy manually', 'err');
  }
  ta.remove();
}

function renderMcp() {
  const data = state.mcp;
  if (!data) return;

  const baseUrl = getMcpBaseOrigin();
  const stdUrl = `${baseUrl}/mcp`;
  const activeTokens = (data.tokens || []).filter((t) => !t.revokedAt);
  const selTok = getSelectedActiveMcpToken();
  if (selTok) state.mcpSelectedTokenId = selTok.id;

  const chip = $('mcp-status-chip');
  if (!data.enabled) {
    chip.textContent = 'Disabled';
    chip.className = 'chip chip-warn';
  } else if (data.requireAuth) {
    chip.textContent = 'Active · Token Auth';
    chip.className = 'chip chip-online';
  } else {
    chip.textContent = 'Active · Open LAN';
    chip.className = 'chip chip-warn';
  }

  $('mcp-toggle-enabled').checked = Boolean(data.enabled);
  $('mcp-toggle-auth').checked = Boolean(data.requireAuth);
  $('mcp-toggle-reveal').checked = Boolean(state.mcpRevealSecrets);

  $('mcp-standard-url').textContent = stdUrl;
  $('mcp-tokens-count-chip').textContent = `${activeTokens.length} Active`;
  $('mcp-protocol-ver').textContent = data.protocolVersion || '2025-03-26';
  $('mcp-tools-count-chip').textContent = `${(data.tools || []).length} Tools`;

  const selWrap = $('mcp-active-selector-wrap');
  const selEl = $('mcp-selected-token');
  if (activeTokens.length > 1) {
    selWrap.classList.remove('hidden');
    selEl.innerHTML = activeTokens
      .map((t) => `<option value="${escapeHtml(t.id)}" ${t.id === state.mcpSelectedTokenId ? 'selected' : ''}>${escapeHtml(t.name)} (${escapeHtml(t.tokenPrefix)}…)</option>`)
      .join('');
  } else {
    selWrap.classList.add('hidden');
  }

  if (selTok) {
    const shownTok = state.mcpRevealSecrets ? selTok.tokenValue : maskSecretToken(selTok.tokenValue);
    $('mcp-private-url').textContent = `${baseUrl}/mcp/t/${shownTok}`;
    $('mcp-active-token').textContent = shownTok;
    $('btn-copy-mcp-private-url').disabled = false;
    $('btn-copy-mcp-token').disabled = false;
  } else {
    $('mcp-private-url').textContent = 'No active token — create one on the right →';
    $('mcp-active-token').textContent = 'No active token';
    $('btn-copy-mcp-private-url').disabled = true;
    $('btn-copy-mcp-token').disabled = true;
  }

  document.querySelectorAll('[data-mcp-snippet]').forEach((b) => {
    b.classList.toggle('active', b.dataset.mcpSnippet === state.mcpSnippetTab);
  });
  $('mcp-snippet-code').textContent = buildMcpSnippet(state.mcpSnippetTab, baseUrl, selTok);

  // Tokens list
  const listEl = $('mcp-tokens-list');
  if (!data.tokens?.length) {
    listEl.innerHTML = '<div class="fp-insp-empty">No MCP access tokens created yet.</div>';
  } else {
    listEl.innerHTML = data.tokens
      .map((t) => {
        const revoked = Boolean(t.revokedAt);
        const displayVal = revoked
          ? `${t.tokenPrefix}•••• (revoked)`
          : state.mcpRevealSecrets
            ? t.tokenValue
            : maskSecretToken(t.tokenValue);
        return `
          <div class="mcp-token-row ${revoked ? 'is-revoked' : ''}">
            <div class="mcp-token-top">
              <div class="mcp-token-title">
                <span>${escapeHtml(t.name)}</span>
                <span class="badge ${revoked ? 'badge-warn' : 'badge-ep'}">${revoked ? 'Revoked' : 'Active'}</span>
              </div>
              <div class="mcp-token-actions">
                ${
                  !revoked
                    ? `
                      <button class="btn btn-sm btn-secondary" data-mcp-action="copy-token" data-id="${escapeHtml(t.id)}">Copy Token</button>
                      <button class="btn btn-sm btn-secondary" data-mcp-action="copy-url" data-id="${escapeHtml(t.id)}">Copy URL</button>
                      <button class="btn btn-sm btn-secondary" data-mcp-action="rotate" data-id="${escapeHtml(t.id)}" title="Revoke this token and issue a fresh replacement">Rotate</button>
                      <button class="btn btn-sm btn-danger-outline" data-mcp-action="revoke" data-id="${escapeHtml(t.id)}">Revoke</button>
                    `
                    : `<button class="btn btn-sm btn-danger-outline" data-mcp-action="delete" data-id="${escapeHtml(t.id)}">Delete</button>`
                }
              </div>
            </div>
            <div class="mcp-token-meta">
              <span>${escapeHtml(displayVal)}</span>
            </div>
            <div class="mcp-token-meta">
              <span>Created: ${escapeHtml(new Date(t.createdAt).toLocaleString())}</span>
              <span>Last used: ${t.lastUsedAt ? escapeHtml(new Date(t.lastUsedAt).toLocaleString()) : 'Never'}</span>
              <span>Requests: ${t.requestCount || 0}</span>
              ${revoked ? `<span>Revoked: ${escapeHtml(new Date(t.revokedAt).toLocaleString())}</span>` : ''}
            </div>
          </div>`;
      })
      .join('');
  }

  // Exposed tools list
  const toolsEl = $('mcp-tools-list');
  toolsEl.innerHTML = (data.tools || [])
    .map(
      (tool) => `
      <div class="mcp-tool-item">
        <code>${escapeHtml(tool.name)}</code>
        <span>${escapeHtml(tool.description)}</span>
      </div>`,
    )
    .join('');
}

async function loadMcp() {
  state.mcp = await api('/api/mcp');
  renderMcp();
}

function initMcpTab() {
  $('mcp-toggle-enabled').addEventListener('change', async (e) => {
    try {
      await api('/api/mcp/config', { method: 'PUT', body: JSON.stringify({ enabled: e.target.checked }) });
      await loadMcp();
      toast(`MCP server ${e.target.checked ? 'enabled' : 'disabled'}`, 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('mcp-toggle-auth').addEventListener('change', async (e) => {
    try {
      await api('/api/mcp/config', { method: 'PUT', body: JSON.stringify({ requireAuth: e.target.checked }) });
      await loadMcp();
      toast(`MCP token authentication ${e.target.checked ? 'required' : 'disabled (open LAN)'}`, 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('mcp-toggle-reveal').addEventListener('change', (e) => {
    state.mcpRevealSecrets = e.target.checked;
    renderMcp();
  });

  $('mcp-selected-token').addEventListener('change', (e) => {
    state.mcpSelectedTokenId = e.target.value;
    renderMcp();
  });

  $('btn-copy-mcp-url').addEventListener('click', () => {
    copyText(`${getMcpBaseOrigin()}/mcp`, 'MCP Endpoint URL');
  });

  $('btn-copy-mcp-private-url').addEventListener('click', () => {
    const tok = getSelectedActiveMcpToken();
    if (!tok) return;
    copyText(`${getMcpBaseOrigin()}/mcp/t/${tok.tokenValue}`, `Private MCP URL (${tok.name})`);
  });

  $('btn-copy-mcp-token').addEventListener('click', () => {
    const tok = getSelectedActiveMcpToken();
    if (!tok) return;
    copyText(tok.tokenValue, `Access Token (${tok.name})`);
  });

  $('mcp-snippet-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-mcp-snippet]');
    if (!btn) return;
    state.mcpSnippetTab = btn.dataset.mcpSnippet;
    renderMcp();
  });

  $('btn-copy-mcp-snippet').addEventListener('click', () => {
    const tok = getSelectedActiveMcpToken();
    const real = buildMcpSnippetReal(state.mcpSnippetTab, getMcpBaseOrigin(), tok);
    copyText(real, 'MCP config snippet');
  });

  $('form-mcp-create-token').addEventListener('submit', async (e) => {
    e.preventDefault();
    const input = $('input-mcp-token-name');
    const name = input.value.trim();
    if (!name) return;
    try {
      const res = await api('/api/mcp/tokens', { method: 'POST', body: JSON.stringify({ name }) });
      input.value = '';
      state.mcpSelectedTokenId = res.token.id;
      await loadMcp();
      toast(`Created access token "${res.token.name}"`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('mcp-tokens-list').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-mcp-action]');
    if (!btn) return;
    const action = btn.dataset.mcpAction;
    const id = btn.dataset.id;
    const tok = (state.mcp?.tokens || []).find((t) => t.id === id);

    try {
      if (action === 'copy-token' && tok?.tokenValue) {
        copyText(tok.tokenValue, `Access Token (${tok.name})`);
      } else if (action === 'copy-url' && tok?.tokenValue) {
        copyText(`${getMcpBaseOrigin()}/mcp/t/${tok.tokenValue}`, `Private MCP URL (${tok.name})`);
      } else if (action === 'revoke') {
        if (!confirm(`Revoke access token "${tok?.name || id}"? Any client using it will immediately receive HTTP 401 Unauthorized.`)) {
          return;
        }
        await api('/api/mcp/tokens/revoke', { method: 'POST', body: JSON.stringify({ id }) });
        await loadMcp();
        toast(`Revoked token "${tok?.name || id}"`, 'info');
      } else if (action === 'rotate') {
        if (!confirm(`Rotate "${tok?.name || id}"? The old token will be revoked immediately and a fresh replacement will be generated.`)) {
          return;
        }
        const res = await api('/api/mcp/tokens/rotate', { method: 'POST', body: JSON.stringify({ id }) });
        state.mcpSelectedTokenId = res.token.id;
        await loadMcp();
        toast(`Rotated token "${res.token.name}" — copy the new key`, 'ok');
      } else if (action === 'delete') {
        await api('/api/mcp/tokens', { method: 'DELETE', body: JSON.stringify({ id }) });
        await loadMcp();
        toast('Deleted revoked token record', 'info');
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });
}

// Logs
function matchesLogFilter(entry) {
  const comp = $('log-filter-component').value.toLowerCase();
  const q = $('log-filter-search').value.trim().toLowerCase();
  if (comp && !entry.component.toLowerCase().includes(comp)) return false;
  if (q) {
    const hay = `${entry.component} ${entry.message} ${entry.meta ? JSON.stringify(entry.meta) : ''}`.toLowerCase();
    if (!hay.includes(q)) return false;
  }
  return true;
}

function createLogElement(entry) {
  const div = document.createElement('div');
  div.className = 'log-line';
  const ts = entry.timestamp ? entry.timestamp.slice(11, 23) : '';
  const metaHtml = entry.meta ? `<span class="log-meta">${escapeHtml(JSON.stringify(entry.meta))}</span>` : '';
  div.innerHTML = `
    <span class="log-ts">${escapeHtml(ts)}</span>
    <span class="log-lvl log-lvl-${escapeHtml(entry.level)}">${escapeHtml(entry.level.toUpperCase())}</span>
    <span class="log-comp">[${escapeHtml(entry.component)}]</span>
    <span class="log-msg">${escapeHtml(entry.message)}</span>
    ${metaHtml}
  `;
  return div;
}

function renderAllLogs() {
  const vp = $('logs-viewport');
  vp.innerHTML = '';
  const frag = document.createDocumentFragment();
  for (const entry of state.logs) {
    if (matchesLogFilter(entry)) frag.appendChild(createLogElement(entry));
  }
  vp.appendChild(frag);
  $('tab-badge-logs').textContent = String(state.logs.length);
  scrollLogsToBottom();
}

function appendLog(entry) {
  state.logs.push(entry);
  if (state.logs.length > 2000) state.logs.shift();
  $('tab-badge-logs').textContent = String(state.logs.length);
  if (matchesLogFilter(entry)) {
    const vp = $('logs-viewport');
    vp.appendChild(createLogElement(entry));
    while (vp.children.length > 1200) vp.removeChild(vp.firstChild);
    scrollLogsToBottom();
  }
}

function scrollLogsToBottom() {
  if (!$('log-autoscroll').checked) return;
  const vp = $('logs-viewport');
  vp.scrollTop = vp.scrollHeight;
}

function initLogs() {
  $('log-server-level').addEventListener('change', async (e) => {
    try {
      await api('/api/logs/level', {
        method: 'PUT',
        body: JSON.stringify({ level: e.target.value }),
      });
      toast(`Log level set to ${e.target.value.toUpperCase()}`, 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });
  $('log-filter-component').addEventListener('change', renderAllLogs);
  $('log-filter-search').addEventListener('input', renderAllLogs);
  $('btn-clear-logs').addEventListener('click', async () => {
    await api('/api/logs', { method: 'DELETE' });
    state.logs = [];
    renderAllLogs();
  });
}

// Data Loading & Live SSE
async function loadStatus() {
  const data = await api('/api/status');
  renderStatus(data);
}

async function loadDevices() {
  const data = await api('/api/devices');
  state.devices = data.devices || [];
  state.rooms = data.rooms || [];
  renderRoomFilter();
  renderDevices();
  floorplan?.render();
}

async function loadLogs() {
  const data = await api('/api/logs?limit=500');
  state.logs = data.entries || [];
  renderAllLogs();
}

function connectSse() {
  const es = new EventSource('/api/events');
  es.addEventListener('status', (ev) => {
    try {
      renderStatus(JSON.parse(ev.data));
    } catch {}
  });
  es.addEventListener('log', (ev) => {
    try {
      appendLog(JSON.parse(ev.data));
    } catch {}
  });
  es.addEventListener('state', (ev) => {
    try {
      const payload = JSON.parse(ev.data);
      const dev = state.devices.find((d) => d.key === payload.channelKey);
      if (dev) {
        dev.state = payload.state;
        const dp = (dev.datapoints || []).find((x) => x.id === payload.dpId);
        if (dp) dp.value = payload.rawValue;
        renderDevices();
        floorplan?.render();
      }
    } catch {}
  });
  es.addEventListener('reachability', (ev) => {
    try {
      const payload = JSON.parse(ev.data);
      const dev = state.devices.find((d) => d.key === payload.channelKey);
      if (dev) {
        dev.unresponsive = Boolean(payload.unresponsive);
        dev.defect = Boolean(payload.defect);
        dev.reachable = Boolean(payload.reachable);
        if (dev.bridged) dev.bridged.reachable = Boolean(payload.reachable);
        renderDevices();
        floorplan?.render();
      }
    } catch {}
  });
  es.addEventListener('devices', () => {
    loadDevices().catch(() => {});
  });
  es.addEventListener('floorplan', (ev) => {
    try {
      floorplan?.setPayload(JSON.parse(ev.data));
    } catch {}
  });
}

async function main() {
  floorplan = createFloorplanController({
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
  });

  initTheme();
  initTabs();
  initDeviceEvents();
  floorplan.init();
  initModal();
  initForms();
  initMcpTab();
  initLogs();

  await Promise.all([loadStatus(), loadDevices(), loadLogs(), floorplan.load(), loadMcp()]);
  connectSse();
}

main().catch((err) => {
  console.error(err);
  toast(`Initialization error: ${err.message}`, 'err');
});
