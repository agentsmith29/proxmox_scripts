// Interactive 0-24h Canvas Curve Editor (Points + Freehand Paint + Linear/Step/Smooth + Live Solar Overlay)

const PAD = { left: 50, right: 24, top: 38, bottom: 32 };

const WEATHER_EMOJI = {
  sunny: '☀️',
  partly_cloudy: '⛅',
  cloudy: '☁️',
  foggy: '🌫️',
  rainy: '🌧️',
  snowy: '❄️',
  stormy: '⛈️',
};

export function formatMinute(min) {
  const m = Math.max(0, Math.min(1440, Math.round(min)));
  const hh = String(Math.floor(m / 60)).padStart(2, '0');
  const mm = String(m % 60).padStart(2, '0');
  return `${hh}:${mm}`;
}

export function evalCurveClient(curve, minute) {
  const pts = curve?.points || [];
  if (!pts.length) return 0;
  const x = Math.max(0, Math.min(1440, minute));
  if (pts.length === 1 || x <= pts[0].minute) return pts[0].value;
  if (x >= pts[pts.length - 1].minute) return pts[pts.length - 1].value;

  let i = 0;
  while (i < pts.length - 2 && pts[i + 1].minute < x) i++;
  const p0 = pts[i];
  const p1 = pts[i + 1];
  const dx = p1.minute - p0.minute;
  if (dx <= 0) return p1.value;
  if (curve.interpolation === 'step') return x >= p1.minute ? p1.value : p0.value;

  const t = (x - p0.minute) / dx;
  if (curve.interpolation === 'linear' || pts.length < 3) {
    return Math.max(0, Math.min(100, Math.round(p0.value + t * (p1.value - p0.value))));
  }

  // Monotone Cubic Hermite (Fritsch-Carlson)
  const n = pts.length;
  const slopes = [];
  for (let k = 0; k < n - 1; k++) {
    const d = pts[k + 1].minute - pts[k].minute;
    slopes.push(d > 0 ? (pts[k + 1].value - pts[k].value) / d : 0);
  }
  const tangents = new Array(n).fill(0);
  tangents[0] = slopes[0];
  tangents[n - 1] = slopes[n - 2];
  for (let k = 1; k < n - 1; k++) {
    tangents[k] = slopes[k - 1] * slopes[k] <= 0 ? 0 : (slopes[k - 1] + slopes[k]) / 2;
  }
  for (let k = 0; k < n - 1; k++) {
    if (Math.abs(slopes[k]) < 1e-9) {
      tangents[k] = 0;
      tangents[k + 1] = 0;
    } else {
      const a = tangents[k] / slopes[k];
      const b = tangents[k + 1] / slopes[k];
      const h = Math.hypot(a, b);
      if (h > 3) {
        const s = 3 / h;
        tangents[k] = s * a * slopes[k];
        tangents[k + 1] = s * b * slopes[k];
      }
    }
  }
  const t2 = t * t;
  const t3 = t2 * t;
  const y =
    (2 * t3 - 3 * t2 + 1) * p0.value +
    (t3 - 2 * t2 + t) * dx * tangents[i] +
    (-2 * t3 + 3 * t2) * p1.value +
    (t3 - t2) * dx * tangents[i + 1];
  return Math.max(0, Math.min(100, Math.round(y)));
}

export function renderSlatCrossSectionSvg(svgEl, { positionPct, slatPct, profileAngleDeg, isSunOnFacade }) {
  if (!svgEl) return;
  const pos = Math.max(0, Math.min(100, positionPct ?? 0));
  const slat = Math.max(0, Math.min(100, slatPct ?? 0));
  // 0% slat = horizontal (0 deg), 100% slat = vertical closed (86 deg)
  const slatDeg = (slat / 100) * 86;
  const windowTop = 14;
  const windowH = 92;
  const loweredH = Math.round((pos / 100) * windowH);
  const slatCount = Math.max(0, Math.round((pos / 100) * 7));

  const slatsSvg = [];
  for (let i = 0; i < slatCount; i++) {
    const cy = windowTop + 8 + i * 12.5;
    slatsSvg.push(
      `<line x1="-10" y1="0" x2="10" y2="0" transform="translate(110, ${cy}) rotate(${slatDeg.toFixed(1)})" stroke="#f59e0b" stroke-width="3.2" stroke-linecap="round" />`,
    );
  }

  // Incoming sun rays from left at profileAngleDeg
  const raysSvg = [];
  if (isSunOnFacade && profileAngleDeg > 0) {
    const rad = (Math.min(75, Math.max(5, profileAngleDeg)) * Math.PI) / 180;
    for (let r = 0; r < 3; r++) {
      const y1 = 18 + r * 26;
      const dx = 68;
      const dy = Math.tan(rad) * dx;
      raysSvg.push(
        `<line x1="16" y1="${y1}" x2="${16 + dx}" y2="${Math.min(110, y1 + dy)}" stroke="#fbbf24" stroke-width="2" stroke-dasharray="4 3" opacity="0.85" />`,
      );
    }
  }

  svgEl.innerHTML = `
    <rect x="0" y="0" width="220" height="120" rx="8" fill="rgba(15,23,42,0.45)" />
    <text x="12" y="12" font-size="9.5" fill="#94a3b8" font-weight="700">AUSSEN (SONNE)</text>
    <text x="148" y="12" font-size="9.5" fill="#94a3b8" font-weight="700">RAUM</text>
    ${raysSvg.join('')}
    <!-- Window glass -->
    <rect x="126" y="${windowTop}" width="6" height="${windowH}" rx="2" fill="#38bdf8" opacity="0.45" />
    <line x1="126" y1="${windowTop}" x2="126" y2="${windowTop + windowH}" stroke="#38bdf8" stroke-width="1.5" />
    <!-- Blind guide track -->
    <line x1="110" y1="${windowTop}" x2="110" y2="${windowTop + loweredH}" stroke="rgba(148,163,184,0.45)" stroke-width="1.2" stroke-dasharray="2 2" />
    ${slatsSvg.join('')}
    <!-- Top box -->
    <rect x="100" y="4" width="36" height="10" rx="3" fill="#475569" />
  `;
}

export function createCurveEditor({ canvas, onCurveChanged, onHover }) {
  let activeChannel = 'slat'; // 'slat' | 'position'
  let tool = 'points'; // 'points' | 'freehand'
  let positionCurve = { interpolation: 'step', points: [{ minute: 0, value: 0 }, { minute: 1440, value: 0 }] };
  let slatCurve = { interpolation: 'linear', points: [{ minute: 0, value: 0 }, { minute: 1440, value: 0 }] };
  let simData = null; // DaySimulationResult
  let sideId = null;
  let nowMinute = null;

  let draggingIdx = -1;
  let painting = false;
  let paintSamples = new Map();
  let hoverMinute = null;

  function getActiveCurve() {
    return activeChannel === 'position' ? positionCurve : slatCurve;
  }

  function resizeCanvas() {
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    const w = Math.max(320, Math.round(rect.width || 900));
    const h = 380;
    if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
      canvas.width = Math.round(w * dpr);
      canvas.height = Math.round(h * dpr);
    }
  }

  function getPlotBox() {
    const dpr = window.devicePixelRatio || 1;
    const w = canvas.width / dpr;
    const h = canvas.height / dpr;
    return {
      w,
      h,
      x0: PAD.left,
      y0: PAD.top,
      pw: w - PAD.left - PAD.right,
      ph: h - PAD.top - PAD.bottom,
    };
  }

  function minToX(m, box) {
    return box.x0 + (m / 1440) * box.pw;
  }
  function pctToY(pct, box) {
    return box.y0 + (1 - pct / 100) * box.ph;
  }
  function clientToCoord(ev) {
    const rect = canvas.getBoundingClientRect();
    const cx = ev.clientX - rect.left;
    const cy = ev.clientY - rect.top;
    const box = getPlotBox();
    const rawMin = ((cx - box.x0) / box.pw) * 1440;
    const rawPct = (1 - (cy - box.y0) / box.ph) * 100;
    return {
      cx,
      cy,
      minute: Math.max(0, Math.min(1440, Math.round(rawMin / 15) * 15)),
      value: Math.max(0, Math.min(100, Math.round(rawPct))),
      box,
    };
  }

  function findHitPoint(cx, cy, box) {
    const pts = getActiveCurve().points;
    let best = -1;
    let bestDist = 15;
    pts.forEach((p, idx) => {
      const px = minToX(p.minute, box);
      const py = pctToY(p.value, box);
      const d = Math.hypot(cx - px, cy - py);
      if (d < bestDist) {
        bestDist = d;
        best = idx;
      }
    });
    return best;
  }

  function normalizePts(pts) {
    const sorted = pts
      .map((p) => ({
        minute: Math.max(0, Math.min(1440, Math.round(p.minute))),
        value: Math.max(0, Math.min(100, Math.round(p.value))),
      }))
      .sort((a, b) => a.minute - b.minute);
    const out = [];
    for (const p of sorted) {
      if (out.length && out[out.length - 1].minute === p.minute) out[out.length - 1] = p;
      else out.push(p);
    }
    if (!out.length) return [{ minute: 0, value: 0 }, { minute: 1440, value: 0 }];
    if (out[0].minute > 0) out.unshift({ minute: 0, value: out[0].value });
    if (out[out.length - 1].minute < 1440) out.push({ minute: 1440, value: out[out.length - 1].value });
    return out;
  }

  function applyFreehandSamples() {
    if (paintSamples.size === 0) return;
    const curve = getActiveCurve();
    const minPaint = Math.min(...paintSamples.keys());
    const maxPaint = Math.max(...paintSamples.keys());
    // Keep existing points outside the painted time span, replace interior with painted samples (every 30 min)
    const kept = curve.points.filter((p) => p.minute < minPaint || p.minute > maxPaint);
    const painted = Array.from(paintSamples.entries())
      .sort((a, b) => a[0] - b[0])
      .filter((_, idx, arr) => idx === 0 || idx === arr.length - 1 || idx % 2 === 0)
      .map(([minute, value]) => ({ minute, value }));
    curve.points = normalizePts([...kept, ...painted]);
    onCurveChanged?.({ positionCurve, slatCurve });
  }

  function draw() {
    if (!canvas) return;
    resizeCanvas();
    const dpr = window.devicePixelRatio || 1;
    const ctx = canvas.getContext('2d');
    if (!ctx) return;

    ctx.save();
    ctx.scale(dpr, dpr);
    const box = getPlotBox();
    ctx.clearRect(0, 0, box.w, box.h);

    const isLight = document.documentElement.getAttribute('data-theme') === 'light';
    const gridColor = isLight ? 'rgba(15,23,42,0.1)' : 'rgba(148,163,184,0.13)';
    const textColor = isLight ? '#475569' : '#94a3b8';

    // Grid lines (every 2 hours X, every 25% Y)
    ctx.strokeStyle = gridColor;
    ctx.lineWidth = 1;
    ctx.font = '11px -apple-system, BlinkMacSystemFont, sans-serif';
    ctx.fillStyle = textColor;

    for (let pct = 0; pct <= 100; pct += 25) {
      const y = pctToY(pct, box);
      ctx.beginPath();
      ctx.moveTo(box.x0, y);
      ctx.lineTo(box.x0 + box.pw, y);
      ctx.stroke();
      ctx.textAlign = 'right';
      ctx.fillText(`${pct}%`, box.x0 - 8, y + 4);
    }

    for (let hr = 0; hr <= 24; hr += 2) {
      const x = minToX(hr * 60, box);
      ctx.beginPath();
      ctx.moveTo(x, box.y0);
      ctx.lineTo(x, box.y0 + box.ph);
      ctx.stroke();
      ctx.textAlign = 'center';
      ctx.fillText(`${String(hr).padStart(2, '0')}:00`, x, box.y0 + box.ph + 18);
    }

    // Background solar irradiance + facade sun window + hourly weather icons
    if (simData && simData.points?.length) {
      const pts = simData.points;

      // Hourly weather icon strip along top
      ctx.textAlign = 'center';
      ctx.font = '13px sans-serif';
      for (let h = 1; h < 24; h += 2) {
        const sample = pts.find((p) => p.minute === h * 60);
        if (sample) {
          const icon = WEATHER_EMOJI[sample.weatherCondition] || '☀️';
          ctx.fillText(icon, minToX(h * 60, box), box.y0 - 12);
        }
      }

      // Shade facade-hit hours + draw irradiance area (scaled 0..1000 W/m2 -> 0..100%)
      if (sideId) {
        ctx.beginPath();
        let started = false;
        for (const p of pts) {
          const s = p.sides?.[sideId];
          const wm2 = s ? s.effectiveIrradianceWm2 : 0;
          const pct = Math.min(100, (wm2 / 900) * 100);
          const x = minToX(p.minute, box);
          const y = pctToY(pct, box);
          if (!started) {
            ctx.moveTo(x, pctToY(0, box));
            ctx.lineTo(x, y);
            started = true;
          } else {
            ctx.lineTo(x, y);
          }
        }
        ctx.lineTo(minToX(1440, box), pctToY(0, box));
        ctx.closePath();
        const grad = ctx.createLinearGradient(0, box.y0, 0, box.y0 + box.ph);
        grad.addColorStop(0, 'rgba(251, 191, 36, 0.34)');
        grad.addColorStop(1, 'rgba(251, 191, 36, 0.04)');
        ctx.fillStyle = grad;
        ctx.fill();

        // Highlight exact sun-on-facade time band at bottom edge
        for (let k = 0; k < pts.length - 1; k++) {
          if (pts[k].sides?.[sideId]?.isSunOnFacade) {
            const x1 = minToX(pts[k].minute, box);
            const x2 = minToX(pts[k + 1].minute, box);
            ctx.fillStyle = 'rgba(245, 158, 11, 0.32)';
            ctx.fillRect(x1, box.y0 + box.ph - 5, x2 - x1 + 0.5, 5);
          }
        }

        // Dashed green effective output curve (from simulation engine including mode + weather)
        ctx.save();
        ctx.beginPath();
        ctx.setLineDash([5, 4]);
        ctx.strokeStyle = '#22c55e';
        ctx.lineWidth = 2;
        pts.forEach((p, idx) => {
          const s = p.sides?.[sideId];
          if (!s) return;
          const val = activeChannel === 'position' ? s.targetPositionPct : s.targetSlatPct;
          const x = minToX(p.minute, box);
          const y = pctToY(val, box);
          if (idx === 0) ctx.moveTo(x, y);
          else ctx.lineTo(x, y);
        });
        ctx.stroke();
        ctx.restore();
      }

      // Sunrise & sunset vertical markers
      const drawVMarker = (min, label, color) => {
        if (min === null || min === undefined) return;
        const x = minToX(min, box);
        ctx.save();
        ctx.strokeStyle = color;
        ctx.setLineDash([3, 3]);
        ctx.beginPath();
        ctx.moveTo(x, box.y0);
        ctx.lineTo(x, box.y0 + box.ph);
        ctx.stroke();
        ctx.fillStyle = color;
        ctx.font = '10px sans-serif';
        ctx.textAlign = 'center';
        ctx.fillText(label, x, box.y0 + 12);
        ctx.restore();
      };
      drawVMarker(simData.daySummary?.sunriseMinute, '↑', '#fbbf24');
      drawVMarker(simData.daySummary?.sunsetMinute, '↓', '#fb923c');
    }

    // Current time red line
    if (nowMinute !== null && nowMinute !== undefined) {
      const nx = minToX(nowMinute, box);
      ctx.save();
      ctx.strokeStyle = '#ef4444';
      ctx.lineWidth = 1.6;
      ctx.beginPath();
      ctx.moveTo(nx, box.y0);
      ctx.lineTo(nx, box.y0 + box.ph);
      ctx.stroke();
      ctx.restore();
    }

    // Draw inactive curve faintly, then active curve prominently with draggable handles
    const drawCurveLine = (curve, color, isActive) => {
      ctx.save();
      ctx.strokeStyle = color;
      ctx.lineWidth = isActive ? 3 : 1.75;
      ctx.globalAlpha = isActive ? 1 : 0.42;
      ctx.beginPath();
      for (let m = 0; m <= 1440; m += 5) {
        const v = evalCurveClient(curve, m);
        const x = minToX(m, box);
        const y = pctToY(v, box);
        if (m === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.stroke();

      if (isActive) {
        curve.points.forEach((pt, idx) => {
          const x = minToX(pt.minute, box);
          const y = pctToY(pt.value, box);
          ctx.beginPath();
          ctx.arc(x, y, idx === draggingIdx ? 7.5 : 5.5, 0, Math.PI * 2);
          ctx.fillStyle = color;
          ctx.fill();
          ctx.lineWidth = 2;
          ctx.strokeStyle = '#ffffff';
          ctx.stroke();
        });
      }
      ctx.restore();
    };

    if (activeChannel === 'slat') {
      drawCurveLine(positionCurve, '#38bdf8', false);
      drawCurveLine(slatCurve, '#f59e0b', true);
    } else {
      drawCurveLine(slatCurve, '#f59e0b', false);
      drawCurveLine(positionCurve, '#38bdf8', true);
    }

    // Hover crosshair
    if (hoverMinute !== null) {
      const hx = minToX(hoverMinute, box);
      ctx.save();
      ctx.strokeStyle = 'rgba(255,255,255,0.28)';
      ctx.lineWidth = 1;
      ctx.beginPath();
      ctx.moveTo(hx, box.y0);
      ctx.lineTo(hx, box.y0 + box.ph);
      ctx.stroke();
      ctx.restore();
    }

    ctx.restore();
  }

  // Pointer interactions
  canvas.addEventListener('pointerdown', (ev) => {
    if (ev.button === 2) return;
    canvas.setPointerCapture(ev.pointerId);
    const c = clientToCoord(ev);
    if (tool === 'freehand') {
      painting = true;
      paintSamples = new Map([[c.minute, c.value]]);
      return;
    }
    const hit = findHitPoint(c.cx, c.cy, c.box);
    if (hit !== -1) {
      draggingIdx = hit;
    } else {
      const curve = getActiveCurve();
      curve.points.push({ minute: c.minute, value: c.value });
      curve.points = normalizePts(curve.points);
      draggingIdx = curve.points.findIndex((p) => p.minute === c.minute);
      onCurveChanged?.({ positionCurve, slatCurve });
    }
    draw();
  });

  canvas.addEventListener('pointermove', (ev) => {
    const c = clientToCoord(ev);
    hoverMinute = c.minute;
    const posVal = evalCurveClient(positionCurve, c.minute);
    const slatVal = evalCurveClient(slatCurve, c.minute);
    const simPt = simData?.points?.find((p) => p.minute === c.minute)?.sides?.[sideId];
    onHover?.({ minute: c.minute, posVal, slatVal, simPt });

    if (painting && tool === 'freehand') {
      paintSamples.set(c.minute, c.value);
      applyFreehandSamples();
      draw();
      return;
    }

    if (draggingIdx !== -1) {
      const curve = getActiveCurve();
      const pt = curve.points[draggingIdx];
      if (pt) {
        if (draggingIdx === 0) pt.minute = 0;
        else if (draggingIdx === curve.points.length - 1) pt.minute = 1440;
        else {
          const minBound = curve.points[draggingIdx - 1].minute + 15;
          const maxBound = curve.points[draggingIdx + 1].minute - 15;
          pt.minute = Math.max(minBound, Math.min(maxBound, c.minute));
        }
        pt.value = c.value;
        onCurveChanged?.({ positionCurve, slatCurve });
      }
    }
    draw();
  });

  const endPointer = () => {
    if (painting) {
      painting = false;
      applyFreehandSamples();
    }
    draggingIdx = -1;
    draw();
  };
  canvas.addEventListener('pointerup', endPointer);
  canvas.addEventListener('pointercancel', endPointer);
  canvas.addEventListener('pointerleave', () => {
    hoverMinute = null;
    draw();
  });

  const deletePointAt = (ev) => {
    ev.preventDefault();
    const c = clientToCoord(ev);
    const hit = findHitPoint(c.cx, c.cy, c.box);
    const curve = getActiveCurve();
    if (hit > 0 && hit < curve.points.length - 1 && curve.points.length > 2) {
      curve.points.splice(hit, 1);
      onCurveChanged?.({ positionCurve, slatCurve });
      draw();
    }
  };
  canvas.addEventListener('dblclick', deletePointAt);
  canvas.addEventListener('contextmenu', deletePointAt);
  window.addEventListener('resize', draw);

  return {
    setData({ posCurve, slCurve, simulation, activeSideId, currentMinute }) {
      if (posCurve) positionCurve = structuredClone(posCurve);
      if (slCurve) slatCurve = structuredClone(slCurve);
      if (simulation !== undefined) simData = simulation;
      if (activeSideId !== undefined) sideId = activeSideId;
      if (currentMinute !== undefined) nowMinute = currentMinute;
      draw();
    },
    setActiveChannel(ch) {
      activeChannel = ch;
      draw();
    },
    setTool(t) {
      tool = t;
      canvas.style.cursor = t === 'freehand' ? 'cell' : 'crosshair';
    },
    setInterpolation(interp) {
      getActiveCurve().interpolation = interp;
      onCurveChanged?.({ positionCurve, slatCurve });
      draw();
    },
    getCurves() {
      return {
        positionCurve: structuredClone(positionCurve),
        slatCurve: structuredClone(slatCurve),
      };
    },
    getActiveInterpolation() {
      return getActiveCurve().interpolation;
    },
    redraw: draw,
  };
}
