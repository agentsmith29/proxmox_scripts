import fs from 'node:fs';
import path from 'node:path';

export type FloorplanPoint = [number, number];

export interface FloorplanDimLine {
  x1: number;
  y1: number;
  x2: number;
  y2: number;
  text: string;
}

export interface FloorplanRoom {
  id: string;
  defaultRoom: string;
  archLabel?: string;
  dimsLabel?: string;
  areaM2: number;
  points: FloorplanPoint[];
  labelPos: [number, number];
  pinsBox: { x: number; y: number; w: number; h: number };
  dimLines?: FloorplanDimLine[];
}

export type WallKind = 'outer' | 'inner' | 'window' | 'door' | 'stair' | 'railing' | 'dashed' | 'fixture';

export interface FloorplanWallSegment {
  x1: number;
  y1: number;
  x2: number;
  y2: number;
  kind?: WallKind;
}

export interface FloorplanWallPoly {
  points: FloorplanPoint[];
  closed?: boolean;
  kind?: WallKind | 'shaft' | 'void';
}

export interface FloorplanTextNote {
  x: number;
  y: number;
  text: string;
  kind?: 'note' | 'void';
}

export interface FloorplanLevel {
  id: string;
  name: string;
  short: string;
  elevationMeters: number;
  elevation: string;
  zIndex: number;
  rooms: FloorplanRoom[];
  wallSegments?: FloorplanWallSegment[];
  wallPolys?: FloorplanWallPoly[];
  textNotes?: FloorplanTextNote[];
  useBuiltInArch?: 'gf' | 'uf';
}

export interface FloorplanBounds {
  minX: number;
  minY: number;
  maxX: number;
  maxY: number;
  widthCm: number;
  heightCm: number;
}

export interface FloorplanDocument {
  version: 1;
  source: 'builtin' | 'dxf' | 'svg' | 'json';
  sourceFileName?: string;
  updatedAt: string;
  units: 'cm';
  bounds: FloorplanBounds;
  roomBindings: Record<string, string>;
  floors: FloorplanLevel[];
}

export function formatElevation(meters: number): string {
  const n = Number.isFinite(meters) ? meters : 0;
  const sign = n >= 0 ? '+' : '';
  return `${sign}${n.toFixed(1)} m`;
}

export function createBuiltinFloorplan(): FloorplanDocument {
  return {
    version: 1,
    source: 'builtin',
    sourceFileName: 'Sample Blueprint (800 × 600 cm)',
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds: {
      minX: 0,
      minY: 0,
      maxX: 800,
      maxY: 600,
      widthCm: 800,
      heightCm: 600,
    },
    roomBindings: {
      living_room: 'Living Room',
      kitchen: 'Kitchen',
      hallway: 'Hallway',
      bathroom: 'Bathroom',
      bedroom: 'Bedroom',
      office: 'Office',
      landing: 'Landing',
    },
    floors: [
      {
        id: 'gf',
        name: 'Ground Floor',
        short: 'GF',
        elevationMeters: 0.0,
        elevation: '+0.0 m',
        zIndex: 0,
        useBuiltInArch: 'gf',
        rooms: [
          {
            id: 'living_room',
            defaultRoom: 'Living Room',
            archLabel: 'Living Room',
            dimsLabel: '420 × 330 cm',
            areaM2: 13.9,
            points: [
              [30, 30],
              [450, 30],
              [450, 360],
              [30, 360],
            ],
            labelPos: [240, 155],
            pinsBox: { x: 46, y: 185, w: 388, h: 155 },
            dimLines: [
              { x1: 30, y1: 344, x2: 450, y2: 344, text: '420' },
              { x1: 46, y1: 30, x2: 46, y2: 360, text: '330' },
            ],
          },
          {
            id: 'kitchen',
            defaultRoom: 'Kitchen',
            archLabel: 'Kitchen',
            dimsLabel: '308 × 330 cm',
            areaM2: 10.2,
            points: [
              [462, 30],
              [770, 30],
              [770, 360],
              [462, 360],
            ],
            labelPos: [616, 155],
            pinsBox: { x: 478, y: 185, w: 276, h: 155 },
            dimLines: [
              { x1: 462, y1: 344, x2: 770, y2: 344, text: '308' },
              { x1: 754, y1: 30, x2: 754, y2: 360, text: '330' },
            ],
          },
          {
            id: 'hallway',
            defaultRoom: 'Hallway',
            archLabel: 'Hallway',
            dimsLabel: '510 × 198 cm',
            areaM2: 10.1,
            points: [
              [30, 372],
              [540, 372],
              [540, 570],
              [30, 570],
            ],
            labelPos: [285, 446],
            pinsBox: { x: 46, y: 474, w: 478, h: 80 },
            dimLines: [
              { x1: 30, y1: 554, x2: 540, y2: 554, text: '510' },
              { x1: 46, y1: 372, x2: 46, y2: 570, text: '198' },
            ],
          },
          {
            id: 'bathroom',
            defaultRoom: 'Bathroom',
            archLabel: 'Bathroom',
            dimsLabel: '218 × 198 cm',
            areaM2: 4.3,
            points: [
              [552, 372],
              [770, 372],
              [770, 570],
              [552, 570],
            ],
            labelPos: [661, 446],
            pinsBox: { x: 566, y: 474, w: 190, h: 80 },
            dimLines: [{ x1: 552, y1: 554, x2: 770, y2: 554, text: '218' }],
          },
        ],
      },
      {
        id: 'uf',
        name: 'Upper Floor',
        short: 'UF',
        elevationMeters: 3.0,
        elevation: '+3.0 m',
        zIndex: 1,
        useBuiltInArch: 'uf',
        rooms: [
          {
            id: 'bedroom',
            defaultRoom: 'Bedroom',
            archLabel: 'Bedroom',
            dimsLabel: '420 × 330 cm',
            areaM2: 13.9,
            points: [
              [30, 30],
              [450, 30],
              [450, 360],
              [30, 360],
            ],
            labelPos: [240, 155],
            pinsBox: { x: 46, y: 185, w: 388, h: 155 },
            dimLines: [
              { x1: 30, y1: 344, x2: 450, y2: 344, text: '420' },
              { x1: 46, y1: 30, x2: 46, y2: 360, text: '330' },
            ],
          },
          {
            id: 'office',
            defaultRoom: 'Office',
            archLabel: 'Office',
            dimsLabel: '308 × 330 cm',
            areaM2: 10.2,
            points: [
              [462, 30],
              [770, 30],
              [770, 360],
              [462, 360],
            ],
            labelPos: [616, 155],
            pinsBox: { x: 478, y: 185, w: 276, h: 155 },
            dimLines: [
              { x1: 462, y1: 344, x2: 770, y2: 344, text: '308' },
              { x1: 754, y1: 30, x2: 754, y2: 360, text: '330' },
            ],
          },
          {
            id: 'landing',
            defaultRoom: 'Landing',
            archLabel: 'Landing',
            dimsLabel: '740 × 198 cm',
            areaM2: 14.7,
            points: [
              [30, 372],
              [770, 372],
              [770, 570],
              [30, 570],
            ],
            labelPos: [400, 446],
            pinsBox: { x: 46, y: 474, w: 708, h: 80 },
            dimLines: [{ x1: 30, y1: 554, x2: 770, y2: 554, text: '740' }],
          },
        ],
      },
    ],
  };
}

export function validateFloorplanDocument(raw: unknown): FloorplanDocument {
  if (!raw || typeof raw !== 'object') {
    throw new Error('Floorplan payload must be a JSON object');
  }
  const obj = raw as Partial<FloorplanDocument>;
  if (!Array.isArray(obj.floors) || obj.floors.length === 0) {
    throw new Error('Floorplan must contain at least one floor');
  }
  if (obj.floors.length > 20) {
    throw new Error('Floorplan cannot exceed 20 floors');
  }

  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;

  const trackPt = (p: FloorplanPoint) => {
    if (p[0] < minX) minX = p[0];
    if (p[1] < minY) minY = p[1];
    if (p[0] > maxX) maxX = p[0];
    if (p[1] > maxY) maxY = p[1];
  };

  const sanitizedFloors: FloorplanLevel[] = obj.floors.map((fl, fIdx) => {
    if (!fl || typeof fl !== 'object') {
      throw new Error(`Invalid floor at index ${fIdx}`);
    }
    const id = String(fl.id || `floor_${fIdx + 1}`)
      .replace(/[^a-zA-Z0-9_-]/g, '_')
      .slice(0, 48);
    const name = String(fl.name || `Floor ${fIdx + 1}`).trim().slice(0, 64) || `Floor ${fIdx + 1}`;
    const short =
      String(fl.short || name.slice(0, 3).toUpperCase())
        .trim()
        .slice(0, 8) || `F${fIdx + 1}`;
    const elevM = Number.isFinite(Number(fl.elevationMeters)) ? Number(fl.elevationMeters) : fIdx * 3;
    const roomsRaw = Array.isArray(fl.rooms) ? fl.rooms : [];
    const rooms: FloorplanRoom[] = roomsRaw.map((rm, rIdx) => {
      if (!rm || !Array.isArray(rm.points) || rm.points.length < 3) {
        throw new Error(`Room ${rIdx + 1} on "${name}" must have at least 3 polygon points`);
      }
      const pts: FloorplanPoint[] = rm.points.map((pt) => {
        const x = Number(pt[0]);
        const y = Number(pt[1]);
        if (!Number.isFinite(x) || !Number.isFinite(y)) {
          throw new Error(`Invalid coordinate in room "${rm.id || rIdx}"`);
        }
        const pair: FloorplanPoint = [Math.round(x * 10) / 10, Math.round(y * 10) / 10];
        trackPt(pair);
        return pair;
      });
      const rId = String(rm.id || `${id}_room_${rIdx + 1}`)
        .replace(/[^a-zA-Z0-9_-]/g, '_')
        .slice(0, 64);
      const defaultRoom = String(rm.defaultRoom || rm.archLabel || `Room ${rIdx + 1}`).trim().slice(0, 64);
      const labelPos: [number, number] =
        Array.isArray(rm.labelPos) && Number.isFinite(Number(rm.labelPos[0])) && Number.isFinite(Number(rm.labelPos[1]))
          ? [Number(rm.labelPos[0]), Number(rm.labelPos[1])]
          : pts[0];
      const pb = rm.pinsBox || { x: labelPos[0] - 60, y: labelPos[1] + 20, w: 120, h: 48 };
      return {
        id: rId,
        defaultRoom,
        archLabel: rm.archLabel ? String(rm.archLabel).slice(0, 64) : defaultRoom,
        dimsLabel: rm.dimsLabel ? String(rm.dimsLabel).slice(0, 64) : '',
        areaM2: Number.isFinite(Number(rm.areaM2)) ? Math.max(0, Math.round(Number(rm.areaM2) * 10) / 10) : 0,
        points: pts,
        labelPos,
        pinsBox: {
          x: Number(pb.x) || 0,
          y: Number(pb.y) || 0,
          w: Math.max(40, Number(pb.w) || 120),
          h: Math.max(24, Number(pb.h) || 48),
        },
        ...(Array.isArray(rm.dimLines) ? { dimLines: rm.dimLines.slice(0, 20) } : {}),
      };
    });

    const wallSegments = Array.isArray(fl.wallSegments)
      ? fl.wallSegments
          .filter((s) => s && Number.isFinite(s.x1) && Number.isFinite(s.y1) && Number.isFinite(s.x2) && Number.isFinite(s.y2))
          .slice(0, 4000)
          .map((s) => {
            trackPt([s.x1, s.y1]);
            trackPt([s.x2, s.y2]);
            return {
              x1: Math.round(s.x1 * 10) / 10,
              y1: Math.round(s.y1 * 10) / 10,
              x2: Math.round(s.x2 * 10) / 10,
              y2: Math.round(s.y2 * 10) / 10,
              kind: s.kind || 'inner',
            };
          })
      : undefined;

    const wallPolys = Array.isArray(fl.wallPolys)
      ? fl.wallPolys
          .filter((wp) => wp && Array.isArray(wp.points) && wp.points.length >= 2)
          .slice(0, 1500)
          .map((wp) => {
            const pts: FloorplanPoint[] = wp.points.map((p) => {
              const pair: FloorplanPoint = [Math.round(Number(p[0]) * 10) / 10, Math.round(Number(p[1]) * 10) / 10];
              trackPt(pair);
              return pair;
            });
            return {
              points: pts,
              closed: Boolean(wp.closed),
              kind: wp.kind || 'inner',
            };
          })
      : undefined;

    const textNotes = Array.isArray(fl.textNotes)
      ? fl.textNotes
          .filter((t) => t && typeof t.text === 'string' && Number.isFinite(t.x) && Number.isFinite(t.y))
          .slice(0, 300)
          .map((t) => ({
            x: Math.round(t.x * 10) / 10,
            y: Math.round(t.y * 10) / 10,
            text: t.text.trim().slice(0, 80),
            kind: t.kind || 'note',
          }))
      : undefined;

    return {
      id,
      name,
      short,
      elevationMeters: elevM,
      elevation: formatElevation(elevM),
      zIndex: fIdx,
      rooms,
      ...(wallSegments && wallSegments.length ? { wallSegments } : {}),
      ...(wallPolys && wallPolys.length ? { wallPolys } : {}),
      ...(textNotes && textNotes.length ? { textNotes } : {}),
      ...(fl.useBuiltInArch ? { useBuiltInArch: fl.useBuiltInArch } : {}),
    };
  });

  // Sort floors bottom-to-top by elevationMeters so 3D stacking is always coherent
  sanitizedFloors.sort((a, b) => a.elevationMeters - b.elevationMeters);
  sanitizedFloors.forEach((f, idx) => {
    f.zIndex = idx;
  });

  const bounds: FloorplanBounds =
    obj.bounds &&
    Number.isFinite(obj.bounds.minX) &&
    Number.isFinite(obj.bounds.maxX) &&
    obj.bounds.maxX > obj.bounds.minX
      ? {
          minX: Math.round(obj.bounds.minX * 10) / 10,
          minY: Math.round(obj.bounds.minY * 10) / 10,
          maxX: Math.round(obj.bounds.maxX * 10) / 10,
          maxY: Math.round(obj.bounds.maxY * 10) / 10,
          widthCm: Math.round((obj.bounds.widthCm || obj.bounds.maxX - obj.bounds.minX) * 10) / 10,
          heightCm: Math.round((obj.bounds.heightCm || obj.bounds.maxY - obj.bounds.minY) * 10) / 10,
        }
      : {
          minX: Number.isFinite(minX) ? Math.floor(minX) : 0,
          minY: Number.isFinite(minY) ? Math.floor(minY) : 0,
          maxX: Number.isFinite(maxX) ? Math.ceil(maxX) : 800,
          maxY: Number.isFinite(maxY) ? Math.ceil(maxY) : 600,
          widthCm: Number.isFinite(maxX - minX) ? Math.round(maxX - minX) : 800,
          heightCm: Number.isFinite(maxY - minY) ? Math.round(maxY - minY) : 600,
        };

  const roomBindings: Record<string, string> = {};
  const rawBindings = obj.roomBindings && typeof obj.roomBindings === 'object' ? obj.roomBindings : {};
  for (const fl of sanitizedFloors) {
    for (const rm of fl.rooms) {
      const bound = typeof rawBindings[rm.id] === 'string' && rawBindings[rm.id].trim()
        ? rawBindings[rm.id].trim().slice(0, 64)
        : rm.defaultRoom;
      roomBindings[rm.id] = bound;
    }
  }

  return {
    version: 1,
    source: obj.source === 'dxf' || obj.source === 'svg' || obj.source === 'json' ? obj.source : 'builtin',
    sourceFileName: obj.sourceFileName ? String(obj.sourceFileName).slice(0, 128) : undefined,
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds,
    roomBindings,
    floors: sanitizedFloors,
  };
}

export class FloorplanStore {
  public readonly filePath: string;
  private customDoc: FloorplanDocument | null = null;
  private builtinDoc: FloorplanDocument;

  constructor(configDir: string) {
    this.filePath = path.join(configDir, 'floorplan.json');
    this.builtinDoc = createBuiltinFloorplan();
    this.loadFromDisk();
  }

  private loadFromDisk(): void {
    try {
      if (!fs.existsSync(this.filePath)) return;
      const raw = JSON.parse(fs.readFileSync(this.filePath, 'utf-8'));
      const validated = validateFloorplanDocument(raw);
      if (validated.source === 'builtin') {
        // Only room bindings were customized on top of the built-in blueprint
        this.builtinDoc = {
          ...createBuiltinFloorplan(),
          roomBindings: { ...createBuiltinFloorplan().roomBindings, ...validated.roomBindings },
          updatedAt: validated.updatedAt,
        };
        this.customDoc = null;
      } else {
        this.customDoc = validated;
      }
    } catch {
      this.customDoc = null;
    }
  }

  private writeToDisk(doc: FloorplanDocument): void {
    const dir = path.dirname(this.filePath);
    fs.mkdirSync(dir, { recursive: true });
    const tmp = `${this.filePath}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(doc, null, 2) + '\n', { mode: 0o600 });
    fs.renameSync(tmp, this.filePath);
  }

  public hasCustom(): boolean {
    return this.customDoc !== null;
  }

  public get(): FloorplanDocument {
    return structuredClone(this.customDoc ?? this.builtinDoc);
  }

  public save(doc: FloorplanDocument): FloorplanDocument {
    const validated = validateFloorplanDocument(doc);
    if (validated.source === 'builtin') {
      this.builtinDoc = validated;
      this.customDoc = null;
    } else {
      this.customDoc = validated;
    }
    this.writeToDisk(validated);
    return this.get();
  }

  public updateRoomBindings(bindings: Record<string, string>): FloorplanDocument {
    const current = this.get();
    const nextBindings = { ...current.roomBindings };
    for (const [slotId, roomName] of Object.entries(bindings)) {
      if (typeof roomName === 'string' && roomName.trim()) {
        nextBindings[slotId] = roomName.trim().slice(0, 64);
      }
    }
    current.roomBindings = nextBindings;
    current.updatedAt = new Date().toISOString();
    return this.save(current);
  }

  public resetToDefault(): FloorplanDocument {
    this.customDoc = null;
    this.builtinDoc = createBuiltinFloorplan();
    try {
      if (fs.existsSync(this.filePath)) fs.unlinkSync(this.filePath);
    } catch {
      // Ignore cleanup error
    }
    return this.get();
  }
}
