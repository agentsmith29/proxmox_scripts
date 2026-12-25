import {
  type FloorplanDocument,
  type FloorplanLevel,
  type FloorplanPoint,
  type FloorplanRoom,
  type FloorplanTextNote,
  type FloorplanWallPoly,
  type FloorplanWallSegment,
  type WallKind,
  formatElevation,
  validateFloorplanDocument,
} from './store.js';

export interface UploadedCadFile {
  name: string;
  content: string;
}

export interface CadParseOptions {
  splitMode?: 'auto' | 'layers' | 'sheets' | 'files' | 'single';
  unitScale?: 'auto' | 'mm' | 'cm' | 'm';
}

export interface CadParseDiagnostics {
  format: 'dxf' | 'svg' | 'json';
  detectedUnits: string;
  splitStrategy: string;
  floorCount: number;
  roomCount: number;
  wallCount: number;
  warnings: string[];
}

export interface CadParseResult {
  document: FloorplanDocument;
  diagnostics: CadParseDiagnostics;
}

interface RawPoly {
  layer: string;
  layout: string;
  points: FloorplanPoint[];
  closed: boolean;
}

interface RawLine {
  layer: string;
  layout: string;
  x1: number;
  y1: number;
  x2: number;
  y2: number;
}

interface RawText {
  layer: string;
  layout: string;
  x: number;
  y: number;
  text: string;
}

interface RawPageBucket {
  key: string;
  name: string;
  short: string;
  elevationMeters: number;
  orderHint: number;
  polys: RawPoly[];
  lines: RawLine[];
  texts: RawText[];
}

// ============================================================================
// Geometry helpers (Shoelace area, point-in-polygon, concave-safe label point)
// ============================================================================

function polygonAreaCm2(pts: FloorplanPoint[]): number {
  let sum = 0;
  for (let i = 0; i < pts.length; i++) {
    const [x1, y1] = pts[i];
    const [x2, y2] = pts[(i + 1) % pts.length];
    sum += x1 * y2 - x2 * y1;
  }
  return Math.abs(sum) / 2;
}

function pointInPolygon(x: number, y: number, pts: FloorplanPoint[]): boolean {
  let inside = false;
  for (let i = 0, j = pts.length - 1; i < pts.length; j = i++) {
    const [xi, yi] = pts[i];
    const [xj, yj] = pts[j];
    const intersect = yi > y !== yj > y && x < ((xj - xi) * (y - yi)) / (yj - yi + 1e-12) + xi;
    if (intersect) inside = !inside;
  }
  return inside;
}

function bboxOfPoints(pts: FloorplanPoint[]): { minX: number; minY: number; maxX: number; maxY: number; w: number; h: number } {
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const [x, y] of pts) {
    if (x < minX) minX = x;
    if (y < minY) minY = y;
    if (x > maxX) maxX = x;
    if (y > maxY) maxY = y;
  }
  return { minX, minY, maxX, maxY, w: maxX - minX, h: maxY - minY };
}

/**
 * Finds an interior label point and usable horizontal span inside even concave/L-shaped room polygons
 * by scanning horizontal slices across the bounding box and picking the widest interior span.
 */
function computeInteriorAnchorAndPinsBox(pts: FloorplanPoint[]): {
  labelPos: [number, number];
  pinsBox: { x: number; y: number; w: number; h: number };
} {
  const bb = bboxOfPoints(pts);
  const slices = 11;
  let bestCx = (bb.minX + bb.maxX) / 2;
  let bestCy = (bb.minY + bb.maxY) / 2;
  let bestSpanW = 0;
  let bestSpanMinX = bb.minX;
  let bestSpanMaxX = bb.maxX;

  for (let s = 1; s < slices; s++) {
    const y = bb.minY + (bb.h * s) / slices;
    const xs: number[] = [];
    for (let i = 0, j = pts.length - 1; i < pts.length; j = i++) {
      const [xi, yi] = pts[i];
      const [xj, yj] = pts[j];
      if ((yi <= y && yj > y) || (yj <= y && yi > y)) {
        xs.push(xi + ((y - yi) * (xj - xi)) / (yj - yi));
      }
    }
    xs.sort((a, b) => a - b);
    for (let k = 0; k + 1 < xs.length; k += 2) {
      const w = xs[k + 1] - xs[k];
      // Slight preference toward upper-middle slice so label sits nicely above pins
      const centerBonus = 1 - Math.abs(s / slices - 0.42) * 0.28;
      if (w * centerBonus > bestSpanW) {
        bestSpanW = w * centerBonus;
        bestSpanMinX = xs[k];
        bestSpanMaxX = xs[k + 1];
        bestCx = (xs[k] + xs[k + 1]) / 2;
        bestCy = y;
      }
    }
  }

  const padX = Math.min(18, (bestSpanMaxX - bestSpanMinX) * 0.08);
  const pinX = Math.round((bestSpanMinX + padX) * 10) / 10;
  const pinW = Math.max(60, Math.round((bestSpanMaxX - bestSpanMinX - padX * 2) * 10) / 10);
  const labelY = Math.round(Math.max(bb.minY + 26, bestCy - Math.min(24, bb.h * 0.1)) * 10) / 10;
  const pinY = Math.round(Math.min(bb.maxY - 34, labelY + 24) * 10) / 10;
  const pinH = Math.max(32, Math.round(Math.min(bb.maxY - pinY - 12, bb.h * 0.48) * 10) / 10);

  return {
    labelPos: [Math.round(bestCx * 10) / 10, labelY],
    pinsBox: { x: pinX, y: pinY, w: pinW, h: pinH },
  };
}

function dedupeClosePoints(pts: FloorplanPoint[], tol = 0.5): FloorplanPoint[] {
  const out: FloorplanPoint[] = [];
  for (const p of pts) {
    if (!out.length) {
      out.push(p);
      continue;
    }
    const prev = out[out.length - 1];
    if (Math.hypot(p[0] - prev[0], p[1] - prev[1]) > tol) {
      out.push(p);
    }
  }
  if (out.length > 2 && Math.hypot(out[0][0] - out[out.length - 1][0], out[0][1] - out[out.length - 1][1]) <= tol) {
    out.pop();
  }
  return out;
}

// ============================================================================
// Layer & Floor Naming Conventions (Specified 2D CAD Convention + Common Arch)
// ============================================================================

interface ParsedLayerFloor {
  floorKey: string;
  floorName: string;
  short: string;
  elevationMeters: number;
  orderHint: number;
  subLayer: string;
}

function guessElevationFromFloorName(name: string, fallbackIdx: number): { elev: number; order: number; short: string } {
  const low = name.toLowerCase();
  if (/(^|\b)(kg|ug|keller|basement|untergeschoss)/.test(low)) return { elev: -3.0, order: 0, short: 'KG' };
  if (/(^|\b)(eg|erdgeschoss|ground|gf|f0|l0|level.?0)/.test(low)) return { elev: 0.0, order: 1, short: 'EG' };
  const ogNum = low.match(/(?:og|obergeschoss|floor|level|etage|stock)[\s_-]*(\d+)/);
  if (ogNum) {
    const n = Number.parseInt(ogNum[1], 10);
    return { elev: n * 3.0, order: 1 + n, short: `OG${n}` };
  }
  if (/(^|\b)(og|obergeschoss|upper|first)/.test(low)) return { elev: 3.0, order: 2, short: 'OG' };
  if (/(^|\b)(gal|galerie|mezzanin|loft|dg|dachgeschoss|attic)/.test(low)) {
    return { elev: 5.5, order: 5, short: low.includes('dg') || low.includes('dach') ? 'DG' : 'GAL' };
  }
  return { elev: fallbackIdx * 3.0, order: 10 + fallbackIdx, short: name.slice(0, 3).toUpperCase() || `F${fallbackIdx + 1}` };
}

/**
 * Parses our specified DXF layer format:
 *   FLOOR_<Order>_<FloorName>_<Elev>m__<KIND>   (e.g. FLOOR_01_Erdgeschoss_6.0m__ROOMS)
 *   FLOOR_<FloorName>__<KIND>                   (e.g. FLOOR_Galerie__WALLS)
 * as well as common architectural prefixes:
 *   EG_ROOMS, OG_WALLS, GALERIE_ROOMS, 01_EG_WALLS, L1_ROOMS, PAGE2_WALLS
 */
function parseLayerFloorInfo(layerName: string): ParsedLayerFloor | null {
  const raw = layerName.trim();
  if (!raw || raw === '0' || raw.toLowerCase() === 'defpoints') return null;

  // 1. Specified format: FLOOR_[nn_]<Name>[_<elev>m]__<SUBLAYER>
  const spec = raw.match(/^FLOOR_(?:(\d+)_)?([A-Za-z0-9ÄÖÜäöüß-]+?)(?:_([+-]?\d+(?:\.\d+)?)m)?(?:__(.+))?$/i);
  if (spec) {
    const order = spec[1] ? Number.parseInt(spec[1], 10) : 10;
    const floorName = spec[2].replace(/-/g, ' ');
    const guess = guessElevationFromFloorName(floorName, order);
    const elev = spec[3] !== undefined ? Number.parseFloat(spec[3]) : guess.elev;
    const subLayer = (spec[4] || '').toUpperCase();
    return {
      floorKey: `floor:${floorName.toLowerCase()}`,
      floorName,
      short: guess.short,
      elevationMeters: elev,
      orderHint: spec[1] ? order : guess.order,
      subLayer,
    };
  }

  // 2. Common architectural prefix: EG_*, OG_*, OG1_*, DG_*, KG_*, UG_*, GAL_*, GALERIE_*, F1_*, L1_*, PAGE1_*, 01_EG_*
  const arch = raw.match(/^(?:(\d{1,2})[\s_-]+)?(KG|UG|EG|OG\d*|DG|GAL|GALERIE|GF|F\d+|L\d+|LEVEL\d+|PAGE\d+|FLOOR\d+)(?:[\s_:-]+(.*))?$/i);
  if (arch) {
    const token = arch[2].toUpperCase();
    const prettyMap: Record<string, string> = {
      KG: 'Kellergeschoss',
      UG: 'Untergeschoss',
      EG: 'Erdgeschoss',
      GF: 'Ground Floor',
      OG: 'Obergeschoss',
      DG: 'Dachgeschoss',
      GAL: 'Galerie',
      GALERIE: 'Galerie',
    };
    const floorName = prettyMap[token] || token;
    const orderFromNum = arch[1] ? Number.parseInt(arch[1], 10) : undefined;
    const guess = guessElevationFromFloorName(floorName, orderFromNum ?? 0);
    return {
      floorKey: `arch:${token.toLowerCase()}`,
      floorName,
      short: token.slice(0, 4),
      elevationMeters: guess.elev,
      orderHint: orderFromNum ?? guess.order,
      subLayer: (arch[3] || '').toUpperCase(),
    };
  }

  return null;
}

function classifyLayerKind(layerName: string): { isRoom: boolean; isIgnore: boolean; wallKind: WallKind | 'shaft' | 'void' } {
  const up = layerName.toUpperCase();
  if (/(DEFPOINTS|DIM|BEMASS|GRID|RASTER|FRAME|TITLE|SHEET|TEXT|LABEL|ANNOT|HATCH|FURN|MOEBEL)/.test(up)) {
    return { isRoom: false, isIgnore: /(DEFPOINTS|TITLE|FRAME|SHEET)/.test(up), wallKind: 'fixture' };
  }
  if (/(ROOM|RAUM|ZIMMER|ZONE|AREA|FLAECHE|SPACE)/.test(up)) {
    return { isRoom: true, isIgnore: false, wallKind: 'inner' };
  }
  if (/(OUTER|AUSSEN|EXTERIOR|AW\b|FACADE)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'outer' };
  }
  if (/(WINDOW|FENSTER|GLAZ|GLASS)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'window' };
  }
  if (/(DOOR|TUER|TÜR)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'door' };
  }
  if (/(STAIR|TREPPE|STIEGE)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'stair' };
  }
  if (/(RAIL|GELAENDER|GELÄNDER|BALUST)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'railing' };
  }
  if (/(SHAFT|SCHACHT|KAMIN|CHIMNEY)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'shaft' };
  }
  if (/(VOID|LUFTRAUM|OPEN|DASH)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'dashed' };
  }
  return { isRoom: false, isIgnore: false, wallKind: 'inner' };
}

function cleanDxfText(raw: string): string {
  return raw
    .replace(/\\P/gi, ' ')
    .replace(/\\~|\\S/g, ' ')
    .replace(/\{\\[^;]*;([^}]*)\}/g, '$1')
    .replace(/\\[A-Za-z][^;]*;/g, '')
    .replace(/[{}]/g, '')
    .replace(/%%c/gi, 'Ø')
    .replace(/%%d/gi, '°')
    .replace(/\s+/g, ' ')
    .trim();
}

// ============================================================================
// ASCII DXF Parser (R12 / R2000 / R2018+)
// ============================================================================

function parseSingleDxfText(content: string): {
  insUnits: number;
  polys: RawPoly[];
  lines: RawLine[];
  texts: RawText[];
} {
  if (content.startsWith('AutoCAD Binary DXF')) {
    throw new Error('Binary DXF is not supported. Please save/export as ASCII DXF (.dxf) from your CAD software.');
  }

  const rawLines = content.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
  const pairs: Array<[number, string]> = [];
  for (let i = 0; i + 1 < rawLines.length; i += 2) {
    const code = Number.parseInt(rawLines[i].trim(), 10);
    if (!Number.isNaN(code)) {
      pairs.push([code, rawLines[i + 1].trim()]);
    }
  }

  let insUnits = 0;
  const polys: RawPoly[] = [];
  const lines: RawLine[] = [];
  const texts: RawText[] = [];

  let section = '';
  let idx = 0;

  while (idx < pairs.length) {
    const [code, val] = pairs[idx];
    if (code === 0 && val === 'SECTION') {
      if (idx + 1 < pairs.length && pairs[idx + 1][0] === 2) {
        section = pairs[idx + 1][1].toUpperCase();
        idx += 2;
        continue;
      }
    }
    if (code === 0 && val === 'ENDSEC') {
      section = '';
      idx += 1;
      continue;
    }

    if (section === 'HEADER') {
      if (code === 9 && val === '$INSUNITS' && idx + 1 < pairs.length && pairs[idx + 1][0] === 70) {
        insUnits = Number.parseInt(pairs[idx + 1][1], 10) || 0;
        idx += 2;
        continue;
      }
      idx += 1;
      continue;
    }

    if (section === 'ENTITIES' && code === 0) {
      const entityType = val.toUpperCase();
      idx += 1;

      if (entityType === 'LWPOLYLINE') {
        let layer = '0';
        let layout = 'Model';
        let flags = 0;
        const pts: FloorplanPoint[] = [];
        let pendingX: number | null = null;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 70) flags = Number.parseInt(v, 10) || 0;
          else if (c === 10) pendingX = Number.parseFloat(v);
          else if (c === 20 && pendingX !== null) {
            const y = Number.parseFloat(v);
            if (Number.isFinite(pendingX) && Number.isFinite(y)) pts.push([pendingX, y]);
            pendingX = null;
          }
          idx += 1;
        }
        if (pts.length >= 2) {
          const closed =
            (flags & 1) === 1 ||
            (pts.length >= 3 && Math.hypot(pts[0][0] - pts[pts.length - 1][0], pts[0][1] - pts[pts.length - 1][1]) < 1e-2);
          polys.push({ layer, layout, points: pts, closed });
        }
        continue;
      }

      if (entityType === 'POLYLINE') {
        let layer = '0';
        let layout = 'Model';
        let flags = 0;
        const pts: FloorplanPoint[] = [];
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 70) flags = Number.parseInt(v, 10) || 0;
          idx += 1;
        }
        while (idx < pairs.length) {
          const [c0, v0] = pairs[idx];
          if (c0 === 0 && v0.toUpperCase() === 'VERTEX') {
            idx += 1;
            let vx: number | null = null;
            let vy: number | null = null;
            while (idx < pairs.length && pairs[idx][0] !== 0) {
              const [c, v] = pairs[idx];
              if (c === 10) vx = Number.parseFloat(v);
              else if (c === 20) vy = Number.parseFloat(v);
              idx += 1;
            }
            if (vx !== null && vy !== null && Number.isFinite(vx) && Number.isFinite(vy)) {
              pts.push([vx, vy]);
            }
            continue;
          }
          if (c0 === 0 && v0.toUpperCase() === 'SEQEND') {
            idx += 1;
            while (idx < pairs.length && pairs[idx][0] !== 0) idx += 1;
            break;
          }
          break;
        }
        if (pts.length >= 2) {
          const closed =
            (flags & 1) === 1 ||
            (pts.length >= 3 && Math.hypot(pts[0][0] - pts[pts.length - 1][0], pts[0][1] - pts[pts.length - 1][1]) < 1e-2);
          polys.push({ layer, layout, points: pts, closed });
        }
        continue;
      }

      if (entityType === 'LINE') {
        let layer = '0';
        let layout = 'Model';
        let x1 = 0;
        let y1 = 0;
        let x2 = 0;
        let y2 = 0;
        let has1 = false;
        let has2 = false;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 10) {
            x1 = Number.parseFloat(v);
            has1 = true;
          } else if (c === 20) y1 = Number.parseFloat(v);
          else if (c === 11) {
            x2 = Number.parseFloat(v);
            has2 = true;
          } else if (c === 21) y2 = Number.parseFloat(v);
          idx += 1;
        }
        if (has1 && has2 && Number.isFinite(x1) && Number.isFinite(y1) && Number.isFinite(x2) && Number.isFinite(y2)) {
          lines.push({ layer, layout, x1, y1, x2, y2 });
        }
        continue;
      }

      if (entityType === 'CIRCLE' || entityType === 'ARC') {
        let layer = '0';
        let layout = 'Model';
        let cx = 0;
        let cy = 0;
        let r = 0;
        let aStart = 0;
        let aEnd = 360;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 10) cx = Number.parseFloat(v);
          else if (c === 20) cy = Number.parseFloat(v);
          else if (c === 40) r = Number.parseFloat(v);
          else if (c === 50) aStart = Number.parseFloat(v);
          else if (c === 51) aEnd = Number.parseFloat(v);
          idx += 1;
        }
        if (r > 0 && Number.isFinite(cx) && Number.isFinite(cy)) {
          const isCircle = entityType === 'CIRCLE';
          let sweep = isCircle ? 360 : aEnd - aStart;
          if (sweep <= 0) sweep += 360;
          const segs = isCircle ? 16 : Math.max(6, Math.round(sweep / 20));
          const pts: FloorplanPoint[] = [];
          for (let s = 0; s <= (isCircle ? segs - 1 : segs); s++) {
            const rad = ((aStart + (sweep * s) / segs) * Math.PI) / 180;
            pts.push([cx + r * Math.cos(rad), cy + r * Math.sin(rad)]);
          }
          polys.push({ layer, layout, points: pts, closed: isCircle });
        }
        continue;
      }

      if (entityType === 'TEXT' || entityType === 'MTEXT') {
        let layer = '0';
        let layout = 'Model';
        let x = 0;
        let y = 0;
        let text = '';
        let hasPos = false;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 10) {
            x = Number.parseFloat(v);
            hasPos = true;
          } else if (c === 20) y = Number.parseFloat(v);
          else if (c === 3) text += v;
          else if (c === 1) text += v;
          idx += 1;
        }
        const cleaned = cleanDxfText(text);
        if (hasPos && cleaned) {
          texts.push({ layer, layout, x, y, text: cleaned });
        }
        continue;
      }

      // Skip other entity types cleanly
      while (idx < pairs.length && pairs[idx][0] !== 0) idx += 1;
      continue;
    }

    idx += 1;
  }

  return { insUnits, polys, lines, texts };
}

/**
 * Stitches connected LINE segments on a ROOMS layer into closed room polygons.
 */
function stitchLinesIntoPolygons(segs: RawLine[], tol = 1.5): FloorplanPoint[][] {
  if (segs.length < 3) return [];
  const used = new Array<boolean>(segs.length).fill(false);
  const loops: FloorplanPoint[][] = [];

  for (let i = 0; i < segs.length; i++) {
    if (used[i]) continue;
    used[i] = true;
    const chain: FloorplanPoint[] = [
      [segs[i].x1, segs[i].y1],
      [segs[i].x2, segs[i].y2],
    ];
    let progressed = true;
    while (progressed) {
      progressed = false;
      const tail = chain[chain.length - 1];
      if (chain.length >= 3 && Math.hypot(tail[0] - chain[0][0], tail[1] - chain[0][1]) <= tol) {
        chain.pop();
        loops.push(chain);
        break;
      }
      for (let j = 0; j < segs.length; j++) {
        if (used[j]) continue;
        const s = segs[j];
        if (Math.hypot(s.x1 - tail[0], s.y1 - tail[1]) <= tol) {
          used[j] = true;
          chain.push([s.x2, s.y2]);
          progressed = true;
          break;
        }
        if (Math.hypot(s.x2 - tail[0], s.y2 - tail[1]) <= tol) {
          used[j] = true;
          chain.push([s.x1, s.y1]);
          progressed = true;
          break;
        }
      }
    }
  }
  return loops;
}

/**
 * Detects spatially separated sheets (side-by-side or stacked pages) in a single Model-Space DXF.
 */
function splitBySpatialSheets(
  polys: RawPoly[],
  lines: RawLine[],
  texts: RawText[],
): RawPageBucket[] | null {
  type Item = { minX: number; minY: number; maxX: number; maxY: number; kind: 'poly' | 'line' | 'text'; idx: number };
  const items: Item[] = [];

  polys.forEach((p, idx) => {
    if (!p.points.length) return;
    const b = bboxOfPoints(p.points);
    items.push({ minX: b.minX, minY: b.minY, maxX: b.maxX, maxY: b.maxY, kind: 'poly', idx });
  });
  lines.forEach((l, idx) => {
    items.push({
      minX: Math.min(l.x1, l.x2),
      minY: Math.min(l.y1, l.y2),
      maxX: Math.max(l.x1, l.x2),
      maxY: Math.max(l.y1, l.y2),
      kind: 'line',
      idx,
    });
  });
  texts.forEach((t, idx) => {
    items.push({ minX: t.x, minY: t.y, maxX: t.x, maxY: t.y, kind: 'text', idx });
  });

  if (items.length < 4) return null;

  const globalMinX = Math.min(...items.map((i) => i.minX));
  const globalMaxX = Math.max(...items.map((i) => i.maxX));
  const globalMinY = Math.min(...items.map((i) => i.minY));
  const globalMaxY = Math.max(...items.map((i) => i.maxY));
  const spanX = globalMaxX - globalMinX;
  const spanY = globalMaxY - globalMinY;

  const findAxisCuts = (axis: 'x' | 'y', totalSpan: number): number[] => {
    if (totalSpan <= 0) return [];
    const intervals = items
      .map((i) => (axis === 'x' ? [i.minX, i.maxX] : [i.minY, i.maxY]))
      .sort((a, b) => a[0] - b[0]);
    const cuts: number[] = [];
    let curMax = intervals[0][1];
    const minGap = totalSpan * 0.08;
    for (let k = 1; k < intervals.length; k++) {
      if (intervals[k][0] - curMax > minGap) {
        cuts.push((curMax + intervals[k][0]) / 2);
      }
      if (intervals[k][1] > curMax) curMax = intervals[k][1];
    }
    return cuts;
  };

  const xCuts = findAxisCuts('x', spanX);
  const yCuts = findAxisCuts('y', spanY);
  if (xCuts.length === 0 && yCuts.length === 0) return null;

  const useX = xCuts.length >= yCuts.length;
  const cuts = useX ? xCuts : yCuts;
  const pageCount = cuts.length + 1;
  if (pageCount < 2 || pageCount > 12) return null;

  const buckets: RawPageBucket[] = Array.from({ length: pageCount }, (_, i) => ({
    key: `sheet_${i + 1}`,
    name: i === 0 ? 'Erdgeschoss' : i === 1 ? 'Obergeschoss' : i === 2 ? 'Galerie' : `Floor ${i + 1}`,
    short: i === 0 ? 'EG' : i === 1 ? 'OG' : i === 2 ? 'GAL' : `F${i + 1}`,
    elevationMeters: i * 3.0,
    orderHint: i,
    polys: [],
    lines: [],
    texts: [],
  }));

  const bucketIdxFor = (val: number): number => {
    for (let c = 0; c < cuts.length; c++) {
      if (val < cuts[c]) return c;
    }
    return cuts.length;
  };

  for (const it of items) {
    const mid = useX ? (it.minX + it.maxX) / 2 : (it.minY + it.maxY) / 2;
    const bIdx = bucketIdxFor(mid);
    if (it.kind === 'poly') buckets[bIdx].polys.push(polys[it.idx]);
    else if (it.kind === 'line') buckets[bIdx].lines.push(lines[it.idx]);
    else buckets[bIdx].texts.push(texts[it.idx]);
  }

  const nonEmpty = buckets.filter((b) => b.polys.length > 0 || b.lines.length > 0);
  if (nonEmpty.length < 2) return null;

  // Re-origin each separated sheet to (0, 0) so all pages align vertically in 3D stack
  for (const b of nonEmpty) {
    const pts: FloorplanPoint[] = [];
    b.polys.forEach((p) => pts.push(...p.points));
    b.lines.forEach((l) => {
      pts.push([l.x1, l.y1], [l.x2, l.y2]);
    });
    if (!pts.length) continue;
    const bb = bboxOfPoints(pts);
    b.polys = b.polys.map((p) => ({
      ...p,
      points: p.points.map(([x, y]) => [x - bb.minX, y - bb.minY]),
    }));
    b.lines = b.lines.map((l) => ({
      ...l,
      x1: l.x1 - bb.minX,
      y1: l.y1 - bb.minY,
      x2: l.x2 - bb.minX,
      y2: l.y2 - bb.minY,
    }));
    b.texts = b.texts.map((t) => ({
      ...t,
      x: t.x - bb.minX,
      y: t.y - bb.minY,
    }));
  }

  return nonEmpty;
}

function determineScaleFactor(
  unitScale: CadParseOptions['unitScale'],
  insUnits: number,
  allPts: FloorplanPoint[],
): { factor: number; label: string } {
  if (unitScale === 'mm') return { factor: 0.1, label: 'millimeters (mm → cm)' };
  if (unitScale === 'cm') return { factor: 1.0, label: 'centimeters (cm)' };
  if (unitScale === 'm') return { factor: 100.0, label: 'meters (m → cm)' };

  if (insUnits === 4) return { factor: 0.1, label: 'DXF $INSUNITS=mm (→ cm)' };
  if (insUnits === 5) return { factor: 1.0, label: 'DXF $INSUNITS=cm' };
  if (insUnits === 6) return { factor: 100.0, label: 'DXF $INSUNITS=m (→ cm)' };
  if (insUnits === 1) return { factor: 2.54, label: 'DXF $INSUNITS=in (→ cm)' };
  if (insUnits === 2) return { factor: 30.48, label: 'DXF $INSUNITS=ft (→ cm)' };

  if (allPts.length >= 2) {
    const bb = bboxOfPoints(allPts);
    const maxSpan = Math.max(bb.w, bb.h);
    if (maxSpan > 2600) return { factor: 0.1, label: 'auto-detected mm (→ cm)' };
    if (maxSpan > 0 && maxSpan < 45) return { factor: 100.0, label: 'auto-detected m (→ cm)' };
  }
  return { factor: 1.0, label: 'auto-detected cm' };
}

function buildFloorplanFromBuckets(
  buckets: RawPageBucket[],
  source: 'dxf' | 'svg',
  sourceFileName: string,
  scaleFactor: number,
  flipY: boolean,
  unitLabel: string,
  splitStrategy: string,
): CadParseResult {
  const warnings: string[] = [];

  // Global bounding box across all pages (preserves exact multi-floor vertical alignment!)
  const allPts: FloorplanPoint[] = [];
  for (const b of buckets) {
    b.polys.forEach((p) => p.points.forEach((pt) => allPts.push([pt[0] * scaleFactor, pt[1] * scaleFactor])));
    b.lines.forEach((l) => {
      allPts.push([l.x1 * scaleFactor, l.y1 * scaleFactor], [l.x2 * scaleFactor, l.y2 * scaleFactor]);
    });
  }
  if (!allPts.length) {
    throw new Error('No 2D geometry (LWPOLYLINE / POLYLINE / LINE / polygon) found in uploaded CAD file.');
  }

  const gbb = bboxOfPoints(allPts);
  const toSvgPt = (rawX: number, rawY: number): FloorplanPoint => {
    const sx = rawX * scaleFactor - gbb.minX;
    const sy = flipY ? gbb.maxY - rawY * scaleFactor : rawY * scaleFactor - gbb.minY;
    return [Math.round(sx * 10) / 10, Math.round(sy * 10) / 10];
  };

  buckets.sort((a, b) => a.orderHint - b.orderHint || a.elevationMeters - b.elevationMeters);

  const floors: FloorplanLevel[] = [];
  const roomBindings: Record<string, string> = {};
  let totalRooms = 0;
  let totalWalls = 0;
  const usedRoomIds = new Set<string>();

  const uniqueId = (base: string): string => {
    const slug = base
      .toLowerCase()
      .replace(/ä/g, 'ae')
      .replace(/ö/g, 'oe')
      .replace(/ü/g, 'ue')
      .replace(/ß/g, 'ss')
      .replace(/[^a-z0-9]+/g, '_')
      .replace(/^_|_$/g, '')
      .slice(0, 36) || 'room';
    let cand = slug;
    let n = 2;
    while (usedRoomIds.has(cand)) {
      cand = `${slug}_${n++}`;
    }
    usedRoomIds.add(cand);
    return cand;
  };

  buckets.forEach((b, fIdx) => {
    const floorId = `fl_${fIdx + 1}_${b.short.toLowerCase().replace(/[^a-z0-9]/g, '') || fIdx + 1}`;
    const svgTexts = b.texts.map((t) => {
      const [x, y] = toSvgPt(t.x, t.y);
      return { x, y, text: t.text, layer: t.layer, matched: false };
    });

    const explicitRoomPolys: FloorplanPoint[][] = [];
    const candidateClosedPolys: Array<{ pts: FloorplanPoint[]; areaCm2: number; layer: string }> = [];
    const wallPolys: FloorplanWallPoly[] = [];
    const wallSegments: FloorplanWallSegment[] = [];
    const roomLayerLines: RawLine[] = [];

    for (const p of b.polys) {
      const info = classifyLayerKind(p.layer);
      if (info.isIgnore) continue;
      const pts = dedupeClosePoints(p.points.map(([x, y]) => toSvgPt(x, y)));
      if (pts.length < 2) continue;

      if (info.isRoom && pts.length >= 3) {
        explicitRoomPolys.push(pts);
      } else {
        wallPolys.push({ points: pts, closed: p.closed, kind: info.wallKind });
        totalWalls += 1;
        if (p.closed && pts.length >= 3 && info.wallKind !== 'shaft' && info.wallKind !== 'stair' && info.wallKind !== 'fixture') {
          const area = polygonAreaCm2(pts);
          if (area >= 8000) {
            // >= 0.8 m² candidate room if no explicit ROOMS layer exists
            candidateClosedPolys.push({ pts, areaCm2: area, layer: p.layer });
          }
        }
      }
    }

    for (const l of b.lines) {
      const info = classifyLayerKind(l.layer);
      if (info.isIgnore) continue;
      const [x1, y1] = toSvgPt(l.x1, l.y1);
      const [x2, y2] = toSvgPt(l.x2, l.y2);
      if (info.isRoom) {
        roomLayerLines.push({ ...l, x1, y1, x2, y2 });
      } else {
        wallSegments.push({ x1, y1, x2, y2, kind: info.wallKind === 'shaft' || info.wallKind === 'void' ? 'inner' : info.wallKind });
        totalWalls += 1;
      }
    }

    // Stitch LINE loops on explicit ROOMS layers
    if (roomLayerLines.length >= 3) {
      for (const loop of stitchLinesIntoPolygons(roomLayerLines)) {
        if (loop.length >= 3 && polygonAreaCm2(loop) >= 5000) {
          explicitRoomPolys.push(loop);
        }
      }
    }

    let finalRoomPolys: FloorplanPoint[][] = explicitRoomPolys;

    // Fallback when CAD file has no dedicated ROOMS layer: use interior closed polylines
    if (finalRoomPolys.length === 0 && candidateClosedPolys.length > 0) {
      // Exclude an outer envelope polygon if it strictly encloses 2+ smaller polygons
      candidateClosedPolys.sort((a, b) => a.areaCm2 - b.areaCm2);
      const kept = candidateClosedPolys.filter((cand, idx) => {
        if (idx === candidateClosedPolys.length - 1 && candidateClosedPolys.length >= 3) {
          let enclosed = 0;
          for (let j = 0; j < candidateClosedPolys.length - 1; j++) {
            const p0 = candidateClosedPolys[j].pts[0];
            if (pointInPolygon(p0[0], p0[1], cand.pts)) enclosed++;
          }
          if (enclosed >= 2) return false;
        }
        return true;
      });
      finalRoomPolys = kept.map((k) => k.pts);
      if (finalRoomPolys.length > 0) {
        warnings.push(`Floor "${b.name}": no explicit ROOMS layer found — auto-detected ${finalRoomPolys.length} closed room polygon(s).`);
      }
    }

    // Sort rooms smallest-first so innermost polygon claims nested text labels first
    const indexedRooms = finalRoomPolys
      .map((pts, idx) => ({ pts, areaCm2: polygonAreaCm2(pts), idx, label: '' }))
      .filter((r) => r.areaCm2 >= 4000) // >= 0.4 m²
      .sort((a, b) => a.areaCm2 - b.areaCm2);

    // Match TEXT / MTEXT inside each room polygon
    for (const rm of indexedRooms) {
      const insideTexts = svgTexts.filter((t) => !t.matched && pointInPolygon(t.x, t.y, rm.pts));
      if (insideTexts.length > 0) {
        // Prefer non-numeric text (ignore pure dimension numbers like "628" or "4.20")
        const nameText =
          insideTexts.find((t) => /[A-Za-zÄÖÜäöüß]{2,}/.test(t.text) && !/^\d+([.,]\d+)?\s*(m²|m2|cm|mm)?$/i.test(t.text)) ||
          insideTexts[0];
        rm.label = nameText.text;
        nameText.matched = true;
      }
    }

    const rooms: FloorplanRoom[] = indexedRooms.map((rm, rIdx) => {
      const bb = bboxOfPoints(rm.pts);
      const areaM2 = Math.round((rm.areaCm2 / 10000) * 10) / 10;
      const roomName = rm.label || `${b.short} Room ${rIdx + 1}`;
      const roomId = uniqueId(`${b.short}_${roomName}`);
      const { labelPos, pinsBox } = computeInteriorAnchorAndPinsBox(rm.pts);
      roomBindings[roomId] = roomName;
      totalRooms += 1;

      return {
        id: roomId,
        defaultRoom: roomName,
        archLabel: roomName,
        dimsLabel: `${Math.round(bb.w)} × ${Math.round(bb.h)} cm`,
        areaM2,
        points: rm.pts,
        labelPos,
        pinsBox,
        dimLines:
          bb.w >= 90 && bb.h >= 80
            ? [
                {
                  x1: Math.round(bb.minX),
                  y1: Math.round(bb.maxY - 12),
                  x2: Math.round(bb.maxX),
                  y2: Math.round(bb.maxY - 12),
                  text: String(Math.round(bb.w)),
                },
              ]
            : undefined,
      };
    });

    const textNotes: FloorplanTextNote[] = svgTexts
      .filter((t) => !t.matched && /[A-Za-zÄÖÜäöüß]{2,}/.test(t.text))
      .slice(0, 60)
      .map((t) => ({ x: t.x, y: t.y, text: t.text, kind: 'note' }));

    floors.push({
      id: floorId,
      name: b.name,
      short: b.short,
      elevationMeters: b.elevationMeters,
      elevation: formatElevation(b.elevationMeters),
      zIndex: fIdx,
      rooms,
      wallSegments: wallSegments.length ? wallSegments : undefined,
      wallPolys: wallPolys.length ? wallPolys : undefined,
      textNotes: textNotes.length ? textNotes : undefined,
    });
  });

  if (totalRooms === 0) {
    warnings.push(
      'No closed room polygons were detected. Draw closed LWPOLYLINEs on a "*_ROOMS" layer (or download our .DXF template) so rooms can be clicked and linked to free@home devices.',
    );
  }

  const widthCm = Math.max(100, Math.round((gbb.maxX - gbb.minX) * 10) / 10);
  const heightCm = Math.max(100, Math.round((gbb.maxY - gbb.minY) * 10) / 10);

  const doc = validateFloorplanDocument({
    version: 1,
    source,
    sourceFileName,
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds: {
      minX: 0,
      minY: 0,
      maxX: widthCm,
      maxY: heightCm,
      widthCm,
      heightCm,
    },
    roomBindings,
    floors,
  });

  return {
    document: doc,
    diagnostics: {
      format: source,
      detectedUnits: unitLabel,
      splitStrategy,
      floorCount: doc.floors.length,
      roomCount: totalRooms,
      wallCount: totalWalls,
      warnings,
    },
  };
}

function parseDxfFiles(files: UploadedCadFile[], options: CadParseOptions): CadParseResult {
  const splitMode = options.splitMode || 'auto';

  // Case 1: Multi-file upload (each .dxf file is one floor/page)
  if (files.length > 1 || splitMode === 'files') {
    const parsedFiles = files.map((f) => ({ file: f, parsed: parseSingleDxfText(f.content) }));
    const allPts: FloorplanPoint[] = [];
    let firstInsUnits = 0;
    for (const pf of parsedFiles) {
      if (!firstInsUnits && pf.parsed.insUnits) firstInsUnits = pf.parsed.insUnits;
      pf.parsed.polys.forEach((p) => allPts.push(...p.points));
      pf.parsed.lines.forEach((l) => allPts.push([l.x1, l.y1], [l.x2, l.y2]));
    }
    const { factor, label } = determineScaleFactor(options.unitScale, firstInsUnits, allPts);
    const buckets: RawPageBucket[] = parsedFiles.map((pf, idx) => {
      const stem = pf.file.name.replace(/\.[^.]+$/, '').replace(/[_-]+/g, ' ').trim() || `Floor ${idx + 1}`;
      const guess = guessElevationFromFloorName(stem, idx);
      return {
        key: `file_${idx}`,
        name: stem,
        short: guess.short,
        elevationMeters: guess.elev,
        orderHint: guess.order,
        polys: pf.parsed.polys,
        lines: pf.parsed.lines,
        texts: pf.parsed.texts,
      };
    });
    return buildFloorplanFromBuckets(
      buckets,
      'dxf',
      files.map((f) => f.name).join(', '),
      factor,
      true,
      label,
      `Multi-file DXF (${files.length} files)`,
    );
  }

  // Case 2: Single multipage DXF file
  const f = files[0];
  const parsed = parseSingleDxfText(f.content);
  const allPts: FloorplanPoint[] = [];
  parsed.polys.forEach((p) => allPts.push(...p.points));
  parsed.lines.forEach((l) => allPts.push([l.x1, l.y1], [l.x2, l.y2]));
  const { factor, label } = determineScaleFactor(options.unitScale, parsed.insUnits, allPts);

  // 2a. Try layer-prefixed multi-floor split
  if (splitMode === 'auto' || splitMode === 'layers') {
    const layerBuckets = new Map<string, RawPageBucket>();
    const unprefixedPolys: RawPoly[] = [];
    const unprefixedLines: RawLine[] = [];
    const unprefixedTexts: RawText[] = [];

    const getBucket = (info: ParsedLayerFloor): RawPageBucket => {
      let b = layerBuckets.get(info.floorKey);
      if (!b) {
        b = {
          key: info.floorKey,
          name: info.floorName,
          short: info.short,
          elevationMeters: info.elevationMeters,
          orderHint: info.orderHint,
          polys: [],
          lines: [],
          texts: [],
        };
        layerBuckets.set(info.floorKey, b);
      }
      return b;
    };

    for (const p of parsed.polys) {
      const info = parseLayerFloorInfo(p.layer);
      if (info) getBucket(info).polys.push({ ...p, layer: info.subLayer || p.layer });
      else unprefixedPolys.push(p);
    }
    for (const l of parsed.lines) {
      const info = parseLayerFloorInfo(l.layer);
      if (info) getBucket(info).lines.push({ ...l, layer: info.subLayer || l.layer });
      else unprefixedLines.push(l);
    }
    for (const t of parsed.texts) {
      const info = parseLayerFloorInfo(t.layer);
      if (info) getBucket(info).texts.push({ ...t, layer: info.subLayer || t.layer });
      else unprefixedTexts.push(t);
    }

    if (layerBuckets.size >= 2 || (layerBuckets.size === 1 && splitMode === 'layers')) {
      const buckets = Array.from(layerBuckets.values());
      // If a few unprefixed elements exist alongside named floors, attach to first floor
      if (buckets.length === 1) {
        buckets[0].polys.push(...unprefixedPolys);
        buckets[0].lines.push(...unprefixedLines);
        buckets[0].texts.push(...unprefixedTexts);
      }
      return buildFloorplanFromBuckets(
        buckets,
        'dxf',
        f.name,
        factor,
        true,
        label,
        `Multipage DXF by floor layers (${buckets.length} floors)`,
      );
    }
  }

  // 2b. Try DXF Paper-Space layouts (group code 410)
  if (splitMode === 'auto') {
    const layoutMap = new Map<string, RawPageBucket>();
    const addToLayout = (layout: string) => {
      const key = layout || 'Model';
      let b = layoutMap.get(key);
      if (!b) {
        const idx = layoutMap.size;
        const guess = guessElevationFromFloorName(key, idx);
        b = {
          key,
          name: key,
          short: guess.short,
          elevationMeters: guess.elev,
          orderHint: idx,
          polys: [],
          lines: [],
          texts: [],
        };
        layoutMap.set(key, b);
      }
      return b;
    };
    parsed.polys.forEach((p) => addToLayout(p.layout).polys.push(p));
    parsed.lines.forEach((l) => addToLayout(l.layout).lines.push(l));
    parsed.texts.forEach((t) => addToLayout(t.layout).texts.push(t));
    if (layoutMap.size >= 2) {
      const buckets = Array.from(layoutMap.values());
      return buildFloorplanFromBuckets(
        buckets,
        'dxf',
        f.name,
        factor,
        true,
        label,
        `Multipage DXF by Paper-Space layouts (${buckets.length} layouts)`,
      );
    }
  }

  // 2c. Try Spatial Multi-Sheet clustering (side-by-side / stacked sheets in Model Space)
  if (splitMode === 'auto' || splitMode === 'sheets') {
    const sheets = splitBySpatialSheets(parsed.polys, parsed.lines, parsed.texts);
    if (sheets && sheets.length >= 2) {
      return buildFloorplanFromBuckets(
        sheets,
        'dxf',
        f.name,
        factor,
        true,
        label,
        `Multipage DXF by spatial sheets (${sheets.length} sheets aligned)`,
      );
    }
  }

  // 2d. Fallback: single floor
  const stem = f.name.replace(/\.[^.]+$/, '').replace(/[_-]+/g, ' ').trim() || 'Floor 1';
  const guess = guessElevationFromFloorName(stem, 0);
  return buildFloorplanFromBuckets(
    [
      {
        key: 'single',
        name: stem,
        short: guess.short,
        elevationMeters: guess.elev,
        orderHint: 0,
        polys: parsed.polys,
        lines: parsed.lines,
        texts: parsed.texts,
      },
    ],
    'dxf',
    f.name,
    factor,
    true,
    label,
    'Single-floor DXF',
  );
}

// ============================================================================
// Multi-Floor SVG Parser (zero-dependency)
// ============================================================================

function parseAttr(tag: string, name: string): string {
  const re = new RegExp(`\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)')`, 'i');
  const m = tag.match(re);
  return m ? (m[1] ?? m[2] ?? '').trim() : '';
}

function parsePointsAttr(raw: string): FloorplanPoint[] {
  const nums = raw
    .trim()
    .split(/[\s,]+/)
    .map(Number)
    .filter(Number.isFinite);
  const pts: FloorplanPoint[] = [];
  for (let i = 0; i + 1 < nums.length; i += 2) {
    pts.push([nums[i], nums[i + 1]]);
  }
  return pts;
}

function parseSvgChunkIntoBucket(chunk: string, bucket: RawPageBucket): void {
  // <polygon points="..." data-room="..." />
  for (const m of chunk.matchAll(/<polygon\b([^>]*)\/?>/gi)) {
    const attrs = m[1];
    const pts = parsePointsAttr(parseAttr(attrs, 'points'));
    if (pts.length < 3) continue;
    const roomAttr = parseAttr(attrs, 'data-room') || parseAttr(attrs, 'data-name');
    const cls = parseAttr(attrs, 'class');
    const isRoom = Boolean(roomAttr) || /room/i.test(cls) || /room/i.test(parseAttr(attrs, 'id'));
    bucket.polys.push({ layer: isRoom ? 'ROOMS' : 'WALLS', layout: 'Model', points: pts, closed: true });
    if (roomAttr) {
      const bb = bboxOfPoints(pts);
      bucket.texts.push({ layer: 'LABELS', layout: 'Model', x: (bb.minX + bb.maxX) / 2, y: (bb.minY + bb.maxY) / 2, text: roomAttr });
    }
  }
  // <rect x="..." y="..." width="..." height="..." />
  for (const m of chunk.matchAll(/<rect\b([^>]*)\/?>/gi)) {
    const attrs = m[1];
    const x = Number.parseFloat(parseAttr(attrs, 'x') || '0');
    const y = Number.parseFloat(parseAttr(attrs, 'y') || '0');
    const w = Number.parseFloat(parseAttr(attrs, 'width') || '0');
    const h = Number.parseFloat(parseAttr(attrs, 'height') || '0');
    if (!(w > 0 && h > 0)) continue;
    const pts: FloorplanPoint[] = [
      [x, y],
      [x + w, y],
      [x + w, y + h],
      [x, y + h],
    ];
    const roomAttr = parseAttr(attrs, 'data-room') || parseAttr(attrs, 'data-name');
    const cls = parseAttr(attrs, 'class');
    const isRoom = Boolean(roomAttr) || /room/i.test(cls) || /room/i.test(parseAttr(attrs, 'id'));
    bucket.polys.push({ layer: isRoom ? 'ROOMS' : 'WALLS', layout: 'Model', points: pts, closed: true });
    if (roomAttr) {
      bucket.texts.push({ layer: 'LABELS', layout: 'Model', x: x + w / 2, y: y + h / 2, text: roomAttr });
    }
  }
  // <polyline points="..." />
  for (const m of chunk.matchAll(/<polyline\b([^>]*)\/?>/gi)) {
    const pts = parsePointsAttr(parseAttr(m[1], 'points'));
    if (pts.length >= 2) {
      bucket.polys.push({ layer: 'WALLS', layout: 'Model', points: pts, closed: false });
    }
  }
  // <line x1 y1 x2 y2 />
  for (const m of chunk.matchAll(/<line\b([^>]*)\/?>/gi)) {
    const attrs = m[1];
    const x1 = Number.parseFloat(parseAttr(attrs, 'x1'));
    const y1 = Number.parseFloat(parseAttr(attrs, 'y1'));
    const x2 = Number.parseFloat(parseAttr(attrs, 'x2'));
    const y2 = Number.parseFloat(parseAttr(attrs, 'y2'));
    if ([x1, y1, x2, y2].every(Number.isFinite)) {
      bucket.lines.push({ layer: 'WALLS', layout: 'Model', x1, y1, x2, y2 });
    }
  }
  // <text x y>...</text>
  for (const m of chunk.matchAll(/<text\b([^>]*)>([\s\S]*?)<\/text>/gi)) {
    const attrs = m[1];
    const x = Number.parseFloat(parseAttr(attrs, 'x'));
    const y = Number.parseFloat(parseAttr(attrs, 'y'));
    const txt = m[2].replace(/<[^>]+>/g, '').trim();
    if (Number.isFinite(x) && Number.isFinite(y) && txt) {
      bucket.texts.push({ layer: 'LABELS', layout: 'Model', x, y, text: txt });
    }
  }
}

function parseSvgFiles(files: UploadedCadFile[], options: CadParseOptions): CadParseResult {
  const buckets: RawPageBucket[] = [];

  if (files.length === 1) {
    const content = files[0].content;
    // Check for multi-floor <g data-floor="..."> groups inside one SVG
    const groupMatches = Array.from(content.matchAll(/<g\b([^>]*data-floor\s*=[^>]*)>([\s\S]*?)<\/g>/gi));
    if (groupMatches.length >= 1) {
      groupMatches.forEach((gm, idx) => {
        const attrs = gm[1];
        const floorName = parseAttr(attrs, 'data-floor') || `Floor ${idx + 1}`;
        const elevAttr = Number.parseFloat(parseAttr(attrs, 'data-elevation'));
        const guess = guessElevationFromFloorName(floorName, idx);
        const bucket: RawPageBucket = {
          key: `svg_g_${idx}`,
          name: floorName,
          short: guess.short,
          elevationMeters: Number.isFinite(elevAttr) ? elevAttr : guess.elev,
          orderHint: idx,
          polys: [],
          lines: [],
          texts: [],
        };
        parseSvgChunkIntoBucket(gm[2], bucket);
        buckets.push(bucket);
      });
    }
  }

  if (buckets.length === 0) {
    files.forEach((f, idx) => {
      const stem = f.name.replace(/\.[^.]+$/, '').replace(/[_-]+/g, ' ').trim() || `Floor ${idx + 1}`;
      const guess = guessElevationFromFloorName(stem, idx);
      const bucket: RawPageBucket = {
        key: `svg_f_${idx}`,
        name: stem,
        short: guess.short,
        elevationMeters: guess.elev,
        orderHint: guess.order,
        polys: [],
        lines: [],
        texts: [],
      };
      parseSvgChunkIntoBucket(f.content, bucket);
      buckets.push(bucket);
    });
  }

  const allPts: FloorplanPoint[] = [];
  buckets.forEach((b) => {
    b.polys.forEach((p) => allPts.push(...p.points));
    b.lines.forEach((l) => allPts.push([l.x1, l.y1], [l.x2, l.y2]));
  });
  const { factor, label } = determineScaleFactor(options.unitScale, 0, allPts);

  return buildFloorplanFromBuckets(
    buckets,
    'svg',
    files.map((f) => f.name).join(', '),
    factor,
    false,
    label,
    files.length > 1 ? `Multi-file SVG (${files.length} pages)` : `Multi-floor SVG (${buckets.length} floor${buckets.length === 1 ? '' : 's'})`,
  );
}

// ============================================================================
// Public Entry Point: Parse DXF / SVG / JSON Multipage CAD Files
// ============================================================================

export function parseUploadedCad(files: UploadedCadFile[], options: CadParseOptions = {}): CadParseResult {
  if (!Array.isArray(files) || files.length === 0) {
    throw new Error('Please upload at least one 2D CAD file (.dxf, .svg, or .json).');
  }

  const first = files[0];
  const ext = first.name.toLowerCase().split('.').pop() || '';
  const trimmed = first.content.trimStart();

  if (ext === 'pdf' || trimmed.startsWith('%PDF-')) {
    throw new Error(
      'PDF files are print documents without structured CAD layers. Please export your drawing as ASCII DXF (.dxf), multi-floor SVG (.svg), or Floorplan JSON (.json) — or download our ready-to-edit .DXF template directly from this dialog.',
    );
  }

  if (ext === 'dwg' || trimmed.startsWith('AC10')) {
    throw new Error(
      'Proprietary binary DWG files cannot be read directly. In AutoCAD / ArchiCAD / LibreCAD / QCAD, choose "Save As → AutoCAD ASCII DXF (.dxf)" and upload the .dxf file.',
    );
  }

  if (ext === 'json' || trimmed.startsWith('{')) {
    const parsed = JSON.parse(first.content);
    const doc = validateFloorplanDocument({
      ...parsed,
      source: 'json',
      sourceFileName: first.name,
    });
    const roomCount = doc.floors.reduce((acc, fl) => acc + fl.rooms.length, 0);
    const wallCount = doc.floors.reduce(
      (acc, fl) => acc + (fl.wallSegments?.length || 0) + (fl.wallPolys?.length || 0),
      0,
    );
    return {
      document: doc,
      diagnostics: {
        format: 'json',
        detectedUnits: 'cm (Floorplan JSON)',
        splitStrategy: `Floorplan JSON (${doc.floors.length} floors)`,
        floorCount: doc.floors.length,
        roomCount,
        wallCount,
        warnings: [],
      },
    };
  }

  if (ext === 'svg' || trimmed.startsWith('<svg') || trimmed.startsWith('<?xml')) {
    return parseSvgFiles(files, options);
  }

  if (ext === 'dxf' || /\nSECTION\r?\n/.test(first.content.slice(0, 2000))) {
    return parseDxfFiles(files, options);
  }

  throw new Error(`Unsupported file format "${first.name}". Supported 2D CAD formats: ASCII DXF (.dxf), SVG (.svg), or Floorplan JSON (.json).`);
}

// ============================================================================
// Standards-Compliant Multi-Layer ASCII DXF Exporter (Round-Trip Template)
// ============================================================================

export function exportFloorplanToDxf(doc: FloorplanDocument): string {
  const maxY = doc.bounds.maxY || 600;
  const flipY = (y: number) => Math.round((maxY - y) * 10) / 10;

  const layerNames: Array<{ name: string; color: number }> = [];
  const entityLines: string[] = [];

  const emitPoly = (layer: string, pts: FloorplanPoint[], closed: boolean) => {
    if (pts.length < 2) return;
    entityLines.push('0', 'LWPOLYLINE', '8', layer, '90', String(pts.length), '70', closed ? '1' : '0');
    for (const [x, y] of pts) {
      entityLines.push('10', String(Math.round(x * 10) / 10), '20', String(flipY(y)));
    }
  };

  const emitLine = (layer: string, x1: number, y1: number, x2: number, y2: number) => {
    entityLines.push(
      '0',
      'LINE',
      '8',
      layer,
      '10',
      String(Math.round(x1 * 10) / 10),
      '20',
      String(flipY(y1)),
      '11',
      String(Math.round(x2 * 10) / 10),
      '21',
      String(flipY(y2)),
    );
  };

  const emitText = (layer: string, x: number, y: number, text: string, height = 18) => {
    entityLines.push(
      '0',
      'TEXT',
      '8',
      layer,
      '10',
      String(Math.round(x * 10) / 10),
      '20',
      String(flipY(y)),
      '40',
      String(height),
      '1',
      text,
    );
  };

  doc.floors.forEach((fl, idx) => {
    const safeName = fl.name.replace(/[^A-Za-z0-9ÄÖÜäöüß]+/g, '-').replace(/^-|-$/g, '') || `Floor${idx + 1}`;
    const order = String(idx + 1).padStart(2, '0');
    const prefix = `FLOOR_${order}_${safeName}_${fl.elevationMeters.toFixed(1)}m`;
    const outerLayer = `${prefix}__OUTER`;
    const wallsLayer = `${prefix}__WALLS`;
    const roomsLayer = `${prefix}__ROOMS`;
    const labelsLayer = `${prefix}__LABELS`;
    const stairsLayer = `${prefix}__STAIRS`;
    const shaftsLayer = `${prefix}__SHAFTS`;
    const windowsLayer = `${prefix}__WINDOWS`;
    const railingLayer = `${prefix}__RAILING`;

    layerNames.push(
      { name: outerLayer, color: 7 },
      { name: wallsLayer, color: 7 },
      { name: roomsLayer, color: 3 },
      { name: labelsLayer, color: 5 },
      { name: stairsLayer, color: 4 },
      { name: shaftsLayer, color: 8 },
      { name: windowsLayer, color: 4 },
      { name: railingLayer, color: 6 },
    );

    const emitRect = (layer: string, x: number, y: number, w: number, h: number) => {
      emitPoly(
        layer,
        [
          [x, y],
          [x + w, y],
          [x + w, y + h],
          [x, y + h],
        ],
        true,
      );
    };

    // Emit complete architectural walls, stairs & windows for built-in sample floors
    if (fl.useBuiltInArch === 'gf') {
      // Full outer shell 800 x 600 cm (30 cm exterior walls)
      emitRect(outerLayer, 0, 0, 800, 600);
      emitRect(outerLayer, 30, 30, 740, 540);
      // Interior partition walls (12 cm)
      emitRect(wallsLayer, 450, 30, 12, 330); // Living Room / Kitchen
      emitRect(wallsLayer, 30, 360, 740, 12); // North / South divider
      emitRect(wallsLayer, 540, 372, 12, 198); // Hallway / Bathroom
      // Staircase footprint in Hallway
      emitRect(stairsLayer, 40, 384, 180, 96);
      for (let sx = 64; sx <= 200; sx += 24) {
        emitLine(stairsLayer, sx, 384, sx, 480);
      }
      // Exterior windows
      emitRect(windowsLayer, 120, 6, 220, 18);
      emitRect(windowsLayer, 540, 6, 150, 18);
      emitRect(windowsLayer, 6, 110, 18, 170);
    } else if (fl.useBuiltInArch === 'uf') {
      // Full outer shell 800 x 600 cm (30 cm exterior walls)
      emitRect(outerLayer, 0, 0, 800, 600);
      emitRect(outerLayer, 30, 30, 740, 540);
      // Interior partition walls (12 cm)
      emitRect(wallsLayer, 450, 30, 12, 330); // Bedroom / Office
      emitRect(wallsLayer, 30, 360, 740, 12); // North / South divider
      // Stair arrival on Landing
      emitRect(stairsLayer, 40, 384, 180, 96);
      for (let sx = 64; sx <= 200; sx += 24) {
        emitLine(stairsLayer, sx, 384, sx, 480);
      }
      // Exterior windows
      emitRect(windowsLayer, 120, 6, 220, 18);
      emitRect(windowsLayer, 540, 6, 150, 18);
    }

    // Emit custom wall polys & segments
    for (const wp of fl.wallPolys || []) {
      const targetLayer =
        wp.kind === 'outer'
          ? outerLayer
          : wp.kind === 'stair'
            ? stairsLayer
            : wp.kind === 'shaft'
              ? shaftsLayer
              : wp.kind === 'window'
                ? windowsLayer
                : wp.kind === 'railing'
                  ? railingLayer
                  : wallsLayer;
      emitPoly(targetLayer, wp.points, Boolean(wp.closed));
    }
    for (const ws of fl.wallSegments || []) {
      const targetLayer =
        ws.kind === 'outer'
          ? outerLayer
          : ws.kind === 'stair'
            ? stairsLayer
            : ws.kind === 'window'
              ? windowsLayer
              : ws.kind === 'railing'
                ? railingLayer
                : wallsLayer;
      emitLine(targetLayer, ws.x1, ws.y1, ws.x2, ws.y2);
    }

    // Emit closed room polygons + interior text labels
    for (const rm of fl.rooms) {
      emitPoly(roomsLayer, rm.points, true);
      const boundName = doc.roomBindings[rm.id] || rm.defaultRoom;
      emitText(labelsLayer, rm.labelPos[0], rm.labelPos[1], boundName, 16);
    }
  });

  const out: string[] = [
    '0', 'SECTION',
    '2', 'HEADER',
    '9', '$ACADVER', '1', 'AC1015',
    '9', '$INSUNITS', '70', '5', // 5 = Centimeters
    '0', 'ENDSEC',
    '0', 'SECTION',
    '2', 'TABLES',
    '0', 'TABLE',
    '2', 'LAYER',
    '70', String(layerNames.length),
  ];

  for (const l of layerNames) {
    out.push('0', 'LAYER', '2', l.name, '70', '0', '62', String(l.color), '6', 'CONTINUOUS');
  }

  out.push(
    '0', 'ENDTAB',
    '0', 'ENDSEC',
    '0', 'SECTION',
    '2', 'ENTITIES',
    ...entityLines,
    '0', 'ENDSEC',
    '0', 'EOF',
    '',
  );

  return out.join('\n');
}

/**
 * Generates a clean schematic multi-floor layout directly from the live SysAP REST API floor/room hierarchy
 * (useful when no 2D CAD file is available yet; note that SysAP Local API only provides floor/room names,
 * not wall coordinates or background floorplan images).
 */
export function generateSchematicFromSysApFloors(
  sysapFloors: Array<{ floorId: string; name: string; rooms: Array<{ roomId: string; name: string }> }>,
): FloorplanDocument {
  const skipFloorRe = /^(others|aktionsebene|actions|sonstige|system)$/i;
  const filtered = sysapFloors.filter(
    (fl) => !skipFloorRe.test(fl.name.trim()) && Array.isArray(fl.rooms) && fl.rooms.length > 0,
  );
  if (filtered.length === 0) {
    throw new Error('SysAP Local API returned no floors with rooms to generate a schematic layout.');
  }

  const widthCm = 800;
  const heightCm = 600;
  const wallT = 30;
  const gap = 12;
  const innerW = widthCm - wallT * 2;
  const innerH = heightCm - wallT * 2;
  const roomBindings: Record<string, string> = {};

  const levels: FloorplanLevel[] = filtered.map((fl, fIdx) => {
    const guess = guessElevationFromFloorName(fl.name, fIdx);
    const n = fl.rooms.length;
    const cols = n <= 1 ? 1 : n <= 4 ? 2 : 3;
    const rows = Math.ceil(n / cols);
    const cellW = Math.floor((innerW - gap * (cols - 1)) / cols);
    const cellH = Math.floor((innerH - gap * (rows - 1)) / rows);

    const rooms: FloorplanRoom[] = fl.rooms.map((rm, rIdx) => {
      const col = rIdx % cols;
      const row = Math.floor(rIdx / cols);
      const isLastRow = row === rows - 1;
      const itemsInRow = isLastRow ? n - row * cols : cols;
      const rowCellW = Math.floor((innerW - gap * (itemsInRow - 1)) / itemsInRow);
      const x1 = wallT + col * (rowCellW + gap);
      const y1 = wallT + row * (cellH + gap);
      const x2 = col === itemsInRow - 1 ? wallT + innerW : x1 + rowCellW;
      const y2 = row === rows - 1 ? wallT + innerH : y1 + cellH;
      const w = x2 - x1;
      const h = y2 - y1;
      const id = `sysap_${fl.floorId}_${rm.roomId}`.replace(/[^a-zA-Z0-9_-]/g, '_');
      roomBindings[id] = rm.name;
      return {
        id,
        defaultRoom: rm.name,
        archLabel: rm.name,
        dimsLabel: `Schematic (${w} × ${h} cm)`,
        areaM2: Math.round(((w * h) / 10000) * 10) / 10,
        points: [
          [x1, y1],
          [x2, y1],
          [x2, y2],
          [x1, y2],
        ],
        labelPos: [Math.round(x1 + w / 2), Math.round(y1 + Math.min(44, h * 0.25))],
        pinsBox: {
          x: Math.round(x1 + 14),
          y: Math.round(y1 + Math.min(68, h * 0.36)),
          w: Math.max(80, Math.round(w - 28)),
          h: Math.max(40, Math.round(h - 84)),
        },
      };
    });

    return {
      id: `sysap_fl_${fl.floorId}`.replace(/[^a-zA-Z0-9_-]/g, '_'),
      name: fl.name,
      short: guess.short,
      elevationMeters: guess.elev,
      elevation: formatElevation(guess.elev),
      zIndex: guess.order,
      rooms,
      wallPolys: [
        {
          points: [
            [0, 0],
            [widthCm, 0],
            [widthCm, heightCm],
            [0, heightCm],
          ],
          closed: true,
          kind: 'outer',
        },
      ],
    };
  });

  return validateFloorplanDocument({
    version: 1,
    source: 'json',
    sourceFileName: 'SysAP REST Floor Hierarchy (Schematic)',
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds: { minX: 0, minY: 0, maxX: widthCm, maxY: heightCm, widthCm, heightCm },
    roomBindings,
    floors: levels,
  });
}
