import type { CurvePoint, HouseSide, LatLng, TrackerCurve } from '../config.js';
import { azimuthToCompass } from '../config.js';

const DEG = Math.PI / 180;
const RAD = 180 / Math.PI;

export interface SolarPosition {
  timestamp: string;
  minuteOfDay: number;
  azimuthDeg: number;
  elevationDeg: number;
  zenithDeg: number;
  clearSkyGhiWm2: number;
  clearSkyDniWm2: number;
  isDaylight: boolean;
}

export interface SunDaySummary {
  dateIso: string;
  sunriseMinute: number | null;
  solarNoonMinute: number;
  sunsetMinute: number | null;
  maxElevationDeg: number;
  daylightMinutes: number;
}

export interface ComputedEdgeGeometry {
  edgeIndex: number;
  start: LatLng;
  end: LatLng;
  midpoint: LatLng;
  lengthMeters: number;
  /** Bearing along the wall from start to end [0, 360) */
  wallBearingDeg: number;
  /** Outward-facing normal azimuth [0, 360), 0=N, 90=E, 180=S, 270=W */
  outwardAzimuthDeg: number;
  compass: string;
}

export interface FacadeIncidence {
  facadeAzimuthDeg: number;
  relativeAzimuthDeg: number;
  isSunOnFacade: boolean;
  /** True 3D angle of incidence between sun ray and surface outward normal (0 = perpendicular/head-on, 90 = grazing) */
  incidenceAngleDeg: number;
  cosIncidence: number;
  /** Vertical profile angle Omega in degrees (projection onto vertical plane perpendicular to facade) */
  profileAngleDeg: number;
  /** Exact Raffstore slat tilt from horizontal (0=flat/open, 90=vertical/closed) that blocks 100% direct rays */
  cutoffSlatDeg: number;
  cutoffSlatPct: number;
  /** Slat tilt aligned parallel with sun rays so low winter sun enters room while blind stays down */
  solarGainSlatDeg: number;
  solarGainSlatPct: number;
  /** Effective irradiance on this facade surface in W/m2 */
  effectiveIrradianceWm2: number;
}

export function normalizeDeg(deg: number): number {
  return ((deg % 360) + 360) % 360;
}

export function wrap180(deg: number): number {
  let d = ((deg + 180) % 360 + 360) % 360 - 180;
  if (d === -180) d = 180;
  return d;
}

/**
 * Local minute of day [0, 1440) for a given Date in a named IANA timezone.
 */
export function getMinuteOfDayInTz(date: Date, timeZone: string): number {
  try {
    const parts = new Intl.DateTimeFormat('en-GB', {
      timeZone,
      hour12: false,
      hour: '2-digit',
      minute: '2-digit',
    }).formatToParts(date);
    const h = Number(parts.find((p) => p.type === 'hour')?.value ?? 0) % 24;
    const m = Number(parts.find((p) => p.type === 'minute')?.value ?? 0);
    return h * 60 + m;
  } catch {
    return date.getHours() * 60 + date.getMinutes();
  }
}

/**
 * Construct a Date corresponding to YYYY-MM-DD + local minuteOfDay in an IANA timezone.
 */
export function dateAtLocalMinute(dateIso: string, minuteOfDay: number, timeZone: string): Date {
  const [y, m, d] = dateIso.split('-').map(Number);
  const clampedMin = Math.max(0, Math.min(1439, Math.round(minuteOfDay)));
  const hh = Math.floor(clampedMin / 60);
  const mm = clampedMin % 60;
  // Iterative offset resolution (handles DST transitions accurately)
  let guessUtc = Date.UTC(y, m - 1, d, hh, mm, 0);
  for (let i = 0; i < 2; i++) {
    const actualMin = getMinuteOfDayInTz(new Date(guessUtc), timeZone);
    let diffMin = clampedMin - actualMin;
    if (diffMin > 720) diffMin -= 1440;
    if (diffMin < -720) diffMin += 1440;
    guessUtc += diffMin * 60_000;
  }
  return new Date(guessUtc);
}

export function getDateIsoInTz(date: Date, timeZone: string): string {
  try {
    const parts = new Intl.DateTimeFormat('en-CA', {
      timeZone,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
    }).formatToParts(date);
    const y = parts.find((p) => p.type === 'year')?.value ?? '2026';
    const m = parts.find((p) => p.type === 'month')?.value ?? '01';
    const d = parts.find((p) => p.type === 'day')?.value ?? '01';
    return `${y}-${m}-${d}`;
  } catch {
    return date.toISOString().slice(0, 10);
  }
}

/**
 * High-accuracy NOAA / Jean Meeus solar position algorithm.
 * Accuracy: ~0.01–0.05 deg for azimuth & elevation.
 */
export function getSolarPosition(date: Date, latDeg: number, lngDeg: number, timeZone = 'Europe/Vienna'): SolarPosition {
  const julianDay = date.getTime() / 86400000 + 2440587.5;
  const jc = (julianDay - 2451545.0) / 36525.0;

  const geomMeanLongSun = normalizeDeg(280.46646 + jc * (36000.76983 + jc * 0.0003032));
  const geomMeanAnomSun = 357.52911 + jc * (35999.05029 - 0.0001537 * jc);
  const eccentEarthOrbit = 0.016708634 - jc * (0.000042037 + 0.0000001267 * jc);

  const sunEqOfCtr =
    Math.sin(geomMeanAnomSun * DEG) * (1.914602 - jc * (0.004817 + 0.000014 * jc)) +
    Math.sin(2 * geomMeanAnomSun * DEG) * (0.019993 - 0.000101 * jc) +
    Math.sin(3 * geomMeanAnomSun * DEG) * 0.000289;

  const sunTrueLong = geomMeanLongSun + sunEqOfCtr;
  const sunAppLong = sunTrueLong - 0.00569 - 0.00478 * Math.sin((125.04 - 1934.136 * jc) * DEG);

  const meanObliqEcliptic = 23 + (26 + (21.448 - jc * (46.815 + jc * (0.00059 - jc * 0.001813))) / 60) / 60;
  const obliqCorr = meanObliqEcliptic + 0.00256 * Math.cos((125.04 - 1934.136 * jc) * DEG);

  const sunDeclinRad = Math.asin(Math.sin(obliqCorr * DEG) * Math.sin(sunAppLong * DEG));
  const varY = Math.tan((obliqCorr / 2) * DEG) ** 2;

  const eqOfTimeMin =
    4 *
    RAD *
    (varY * Math.sin(2 * geomMeanLongSun * DEG) -
      2 * eccentEarthOrbit * Math.sin(geomMeanAnomSun * DEG) +
      4 * eccentEarthOrbit * varY * Math.sin(geomMeanAnomSun * DEG) * Math.cos(2 * geomMeanLongSun * DEG) -
      0.5 * varY * varY * Math.sin(4 * geomMeanLongSun * DEG) -
      1.25 * eccentEarthOrbit * eccentEarthOrbit * Math.sin(2 * geomMeanAnomSun * DEG));

  const utcMinutes =
    date.getUTCHours() * 60 + date.getUTCMinutes() + date.getUTCSeconds() / 60 + date.getUTCMilliseconds() / 60000;
  const trueSolarTimeMin = ((utcMinutes + eqOfTimeMin + 4 * lngDeg) % 1440 + 1440) % 1440;
  const hourAngleDeg = trueSolarTimeMin / 4 < 0 ? trueSolarTimeMin / 4 + 180 : trueSolarTimeMin / 4 - 180;

  const latRad = latDeg * DEG;
  const haRad = hourAngleDeg * DEG;

  const cosZenith = Math.max(
    -1,
    Math.min(1, Math.sin(latRad) * Math.sin(sunDeclinRad) + Math.cos(latRad) * Math.cos(sunDeclinRad) * Math.cos(haRad)),
  );
  const zenithDeg = Math.acos(cosZenith) * RAD;
  const rawElev = 90 - zenithDeg;

  // Approximate atmospheric refraction correction
  let refractionDeg = 0;
  if (rawElev > 85) refractionDeg = 0;
  else if (rawElev > 5) {
    const t = Math.tan(rawElev * DEG);
    refractionDeg = (58.1 / t - 0.07 / t ** 3 + 0.000086 / t ** 5) / 3600;
  } else if (rawElev > -0.575) {
    refractionDeg = (1735 + rawElev * (-518.2 + rawElev * (103.4 + rawElev * (-12.79 + rawElev * 0.711)))) / 3600;
  } else {
    refractionDeg = -20.772 / Math.tan(rawElev * DEG) / 3600;
  }
  const elevationDeg = rawElev + refractionDeg;

  const denom = Math.cos(latRad) * Math.sin(zenithDeg * DEG);
  let azimuthDeg = 180;
  if (Math.abs(denom) > 1e-9) {
    const cosAz = Math.max(
      -1,
      Math.min(1, (Math.sin(latRad) * cosZenith - Math.sin(sunDeclinRad)) / denom),
    );
    const ac = Math.acos(cosAz) * RAD;
    azimuthDeg = hourAngleDeg > 0 ? normalizeDeg(ac + 180) : normalizeDeg(540 - ac);
  }

  // Clear-sky solar irradiance estimate (Meinel / Haurwitz air-mass model)
  let clearSkyDniWm2 = 0;
  let clearSkyGhiWm2 = 0;
  if (elevationDeg > 0.5) {
    const sinE = Math.sin(elevationDeg * DEG);
    const airMass = 1 / (sinE + 0.50572 * Math.pow(elevationDeg + 6.07995, -1.6364));
    clearSkyDniWm2 = Math.round(1353 * Math.pow(0.7, Math.pow(airMass, 0.678)));
    clearSkyGhiWm2 = Math.round(clearSkyDniWm2 * sinE * 1.1);
  }

  return {
    timestamp: date.toISOString(),
    minuteOfDay: getMinuteOfDayInTz(date, timeZone),
    azimuthDeg: Math.round(azimuthDeg * 100) / 100,
    elevationDeg: Math.round(elevationDeg * 100) / 100,
    zenithDeg: Math.round(zenithDeg * 100) / 100,
    clearSkyGhiWm2,
    clearSkyDniWm2,
    isDaylight: elevationDeg > 0,
  };
}

export function getSunDaySummary(dateIso: string, latDeg: number, lngDeg: number, timeZone = 'Europe/Vienna'): SunDaySummary {
  let sunriseMinute: number | null = null;
  let sunsetMinute: number | null = null;
  let maxElevationDeg = -90;
  let solarNoonMinute = 720;
  let prevElev = -90;

  for (let m = 0; m < 1440; m += 5) {
    const pos = getSolarPosition(dateAtLocalMinute(dateIso, m, timeZone), latDeg, lngDeg, timeZone);
    if (pos.elevationDeg > maxElevationDeg) {
      maxElevationDeg = pos.elevationDeg;
      solarNoonMinute = m;
    }
    if (m > 0 && prevElev <= 0 && pos.elevationDeg > 0 && sunriseMinute === null) {
      sunriseMinute = m;
    }
    if (m > 0 && prevElev > 0 && pos.elevationDeg <= 0) {
      sunsetMinute = m;
    }
    prevElev = pos.elevationDeg;
  }

  const daylightMinutes =
    sunriseMinute !== null && sunsetMinute !== null ? Math.max(0, sunsetMinute - sunriseMinute) : 0;

  return {
    dateIso,
    sunriseMinute,
    solarNoonMinute,
    sunsetMinute,
    maxElevationDeg: Math.round(maxElevationDeg * 10) / 10,
    daylightMinutes,
  };
}

/**
 * Compute exact edge lengths & outward-facing normal azimuths for any arbitrary N-sided house polygon.
 * Uses local ENU tangent plane projection & signed shoelace area so outward normals ALWAYS point
 * outside the house regardless of clockwise or counter-clockwise drawing order.
 */
export function computePolygonSides(polygon: LatLng[]): ComputedEdgeGeometry[] {
  if (polygon.length < 3) return [];

  const refLat = polygon.reduce((s, p) => s + p.lat, 0) / polygon.length;
  const refLng = polygon.reduce((s, p) => s + p.lng, 0) / polygon.length;
  const metersPerDegLat = 111320;
  const metersPerDegLng = 111320 * Math.cos(refLat * DEG);

  const enu = polygon.map((p) => ({
    x: (p.lng - refLng) * metersPerDegLng, // East (+)
    y: (p.lat - refLat) * metersPerDegLat, // North (+)
  }));

  // Signed shoelace area: > 0 means CCW in ENU (interior is on the LEFT of each directed edge)
  let signedArea2 = 0;
  for (let i = 0; i < enu.length; i++) {
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    signedArea2 += a.x * b.y - b.x * a.y;
  }
  const isCcw = signedArea2 >= 0;

  const sides: ComputedEdgeGeometry[] = [];
  for (let i = 0; i < polygon.length; i++) {
    const aGeo = polygon[i];
    const bGeo = polygon[(i + 1) % polygon.length];
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const lengthMeters = Math.hypot(dx, dy);

    // Compass bearing of edge vector (dx=East, dy=North): atan2(East, North)
    const wallBearingDeg = normalizeDeg(Math.atan2(dx, dy) * RAD);

    // If CCW (interior on left), outward normal is to the RIGHT (+90 deg clockwise in compass).
    // If CW (interior on right), outward normal is to the LEFT (-90 deg counter-clockwise in compass).
    const outwardAzimuthDeg = normalizeDeg(wallBearingDeg + (isCcw ? 90 : -90));

    sides.push({
      edgeIndex: i,
      start: aGeo,
      end: bGeo,
      midpoint: { lat: (aGeo.lat + bGeo.lat) / 2, lng: (aGeo.lng + bGeo.lng) / 2 },
      lengthMeters: Math.round(lengthMeters * 10) / 10,
      wallBearingDeg: Math.round(wallBearingDeg * 10) / 10,
      outwardAzimuthDeg: Math.round(outwardAzimuthDeg * 10) / 10,
      compass: azimuthToCompass(outwardAzimuthDeg),
    });
  }
  return sides;
}

/**
 * Exact 3D solar incidence & Venetian/Raffstore slat tilt geometry on a facade (or sloped roof window).
 * surfaceTiltDeg: 90 = vertical facade wall (default), 0 = flat horizontal skylight.
 */
export function computeFacadeIncidence(params: {
  sun: SolarPosition;
  facadeAzimuthDeg: number;
  fovHalfDeg?: number;
  minElevationDeg?: number;
  slatRatio?: number;
  surfaceTiltDeg?: number;
  directNormalIrradianceWm2?: number;
  diffuseIrradianceWm2?: number;
}): FacadeIncidence {
  const {
    sun,
    facadeAzimuthDeg,
    fovHalfDeg = 82,
    minElevationDeg = 5,
    slatRatio = 0.85,
    surfaceTiltDeg = 90,
    directNormalIrradianceWm2 = sun.clearSkyDniWm2,
    diffuseIrradianceWm2 = Math.round(sun.clearSkyGhiWm2 * 0.18),
  } = params;

  const relAz = wrap180(sun.azimuthDeg - facadeAzimuthDeg);
  const elevRad = sun.elevationDeg * DEG;
  const relAzRad = relAz * DEG;
  const tiltRad = surfaceTiltDeg * DEG;

  // General tilted-surface cos(theta_i) formula:
  // For vertical wall (tilt=90): cos(elev) * cos(relAz)
  // For flat roof (tilt=0): sin(elev)
  const cosIncidenceRaw =
    Math.sin(elevRad) * Math.cos(tiltRad) +
    Math.cos(elevRad) * Math.sin(tiltRad) * Math.cos(relAzRad);
  const cosIncidence = Math.max(0, cosIncidenceRaw);
  const incidenceAngleDeg = cosIncidence > 0 ? Math.acos(Math.min(1, cosIncidence)) * RAD : 90;

  const isSunOnFacade =
    sun.elevationDeg >= minElevationDeg &&
    cosIncidence > 0.01 &&
    (surfaceTiltDeg < 45 || Math.abs(relAz) <= fovHalfDeg);

  // Vertical profile angle Omega = atan(tan(elevation) / cos(relAz))
  let profileAngleDeg = 0;
  if (isSunOnFacade) {
    const cosRel = Math.max(0.08, Math.cos(relAzRad));
    profileAngleDeg = Math.atan(Math.tan(elevRad) / cosRel) * RAD;
  }

  // Exact Raffstore cut-off angle: blocks direct sun rays while keeping slats as open as possible!
  // sin(beta + Omega) = (d/w) * cos(Omega) => beta = asin(clamp((d/w)*cos(Omega))) - Omega
  let cutoffSlatDeg = 0;
  if (isSunOnFacade) {
    const omegaRad = profileAngleDeg * DEG;
    const rhs = Math.min(1, Math.max(-1, slatRatio * Math.cos(omegaRad)));
    cutoffSlatDeg = Math.max(0, Math.min(90, Math.asin(rhs) * RAD - profileAngleDeg));
  }
  const cutoffSlatPct = Math.round((cutoffSlatDeg / 90) * 100);

  // Winter solar-gain slat angle: slats tilt parallel to incoming sun rays (beta = 90 - Omega? No:
  // horizontal slat = 0 deg lets horizontal ray through; ray descending at angle Omega passes straight
  // between slats tilted UPWARD by Omega, or in standard outward-tilted Raffstore slats (0=horizontal,
  // 90=vertical), minimum angle 0% lets high sun in and tilting slightly tracks glare -> we map
  // 0 deg (horizontal) at low winter sun up to smooth proportional tracking as elevation rises).
  // Specifically, for passive solar gain without full glare: keep slats nearly aligned with profile angle
  // while staying open enough to admit warm winter sun:
  const solarGainSlatDeg = isSunOnFacade ? Math.max(0, Math.min(65, Math.round(90 - Math.min(90, profileAngleDeg + 25)))) : 0;
  const solarGainSlatPct = Math.round((solarGainSlatDeg / 90) * 100);

  // Effective irradiance hitting this surface (W/m2)
  const skyViewFactor = (1 + Math.cos(tiltRad)) / 2; // 0.5 for vertical wall, 1.0 for flat roof
  const directOnFacade = isSunOnFacade ? directNormalIrradianceWm2 * cosIncidence : 0;
  const effectiveIrradianceWm2 = Math.round(Math.max(0, directOnFacade + diffuseIrradianceWm2 * skyViewFactor));

  return {
    facadeAzimuthDeg: Math.round(facadeAzimuthDeg * 10) / 10,
    relativeAzimuthDeg: Math.round(relAz * 10) / 10,
    isSunOnFacade,
    incidenceAngleDeg: Math.round(incidenceAngleDeg * 10) / 10,
    cosIncidence: Math.round(cosIncidence * 1000) / 1000,
    profileAngleDeg: Math.round(profileAngleDeg * 10) / 10,
    cutoffSlatDeg: Math.round(cutoffSlatDeg * 10) / 10,
    cutoffSlatPct,
    solarGainSlatDeg,
    solarGainSlatPct,
    effectiveIrradianceWm2,
  };
}

/**
 * Evaluate a 0-24h TrackerCurve at any minute in [0, 1440].
 * Supports: 'linear', 'step', and 'smooth' (Fritsch-Carlson monotone cubic spline, zero overshoot).
 */
export function evaluateCurve(curve: TrackerCurve, minute: number): number {
  const pts = curve.points;
  if (!pts || pts.length === 0) return 0;
  const x = Math.max(0, Math.min(1440, minute));
  if (pts.length === 1 || x <= pts[0].minute) return pts[0].value;
  if (x >= pts[pts.length - 1].minute) return pts[pts.length - 1].value;

  // Locate segment i such that pts[i].minute <= x <= pts[i+1].minute
  let i = 0;
  while (i < pts.length - 2 && pts[i + 1].minute < x) i++;
  const p0 = pts[i];
  const p1 = pts[i + 1];
  const dx = p1.minute - p0.minute;
  if (dx <= 0) return p1.value;

  if (curve.interpolation === 'step') {
    return x >= p1.minute ? p1.value : p0.value;
  }

  const t = (x - p0.minute) / dx;
  if (curve.interpolation === 'linear' || pts.length < 3) {
    return Math.max(0, Math.min(100, Math.round(p0.value + t * (p1.value - p0.value))));
  }

  // Monotone Cubic Hermite interpolation (Fritsch-Carlson) — guarantees no overshoot outside [0, 100]
  const n = pts.length;
  const slopes: number[] = [];
  for (let k = 0; k < n - 1; k++) {
    const d = pts[k + 1].minute - pts[k].minute;
    slopes.push(d > 0 ? (pts[k + 1].value - pts[k].value) / d : 0);
  }
  const tangents: number[] = new Array(n).fill(0);
  tangents[0] = slopes[0];
  tangents[n - 1] = slopes[n - 2];
  for (let k = 1; k < n - 1; k++) {
    if (slopes[k - 1] * slopes[k] <= 0) {
      tangents[k] = 0;
    } else {
      tangents[k] = (slopes[k - 1] + slopes[k]) / 2;
    }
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
        const scale = 3 / h;
        tangents[k] = scale * a * slopes[k];
        tangents[k + 1] = scale * b * slopes[k];
      }
    }
  }

  const t2 = t * t;
  const t3 = t2 * t;
  const h00 = 2 * t3 - 3 * t2 + 1;
  const h10 = t3 - 2 * t2 + t;
  const h01 = -2 * t3 + 3 * t2;
  const h11 = t3 - t2;
  const y = h00 * p0.value + h10 * dx * tangents[i] + h01 * p1.value + h11 * dx * tangents[i + 1];
  return Math.max(0, Math.min(100, Math.round(y)));
}

export type CurvePresetName =
  | 'summer_cutoff'
  | 'summer_close'
  | 'winter_slat_track'
  | 'linear_sun_track'
  | 'daylight_open';

/**
 * Generates physics-based 0-24h position & slat curves tailored to a specific house side's
 * actual solar window on the chosen date.
 */
export function generatePresetCurves(
  preset: CurvePresetName,
  side: Pick<HouseSide, 'azimuthDeg' | 'fovHalfDeg' | 'minElevationDeg' | 'slatRatio'>,
  lat: number,
  lng: number,
  dateIso: string,
  timeZone = 'Europe/Vienna',
): { positionCurve: TrackerCurve; slatCurve: TrackerCurve } {
  const hits: Array<{ minute: number; inc: FacadeIncidence; sun: SolarPosition }> = [];
  const summary = getSunDaySummary(dateIso, lat, lng, timeZone);

  for (let m = 0; m < 1440; m += 30) {
    const sun = getSolarPosition(dateAtLocalMinute(dateIso, m, timeZone), lat, lng, timeZone);
    const inc = computeFacadeIncidence({
      sun,
      facadeAzimuthDeg: side.azimuthDeg,
      fovHalfDeg: side.fovHalfDeg,
      minElevationDeg: side.minElevationDeg,
      slatRatio: side.slatRatio,
    });
    if (inc.isSunOnFacade) {
      hits.push({ minute: m, inc, sun });
    }
  }

  const sunrise = summary.sunriseMinute ?? 420;
  const sunset = summary.sunsetMinute ?? 1140;
  const firstHit = hits.length > 0 ? hits[0].minute : Math.max(sunrise, 540);
  const lastHit = hits.length > 0 ? hits[hits.length - 1].minute + 30 : Math.min(sunset, 1020);

  if (preset === 'daylight_open') {
    return {
      positionCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: Math.max(360, sunrise), value: 0 },
          { minute: Math.min(1380, sunset + 30), value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
      slatCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: Math.max(360, sunrise), value: 0 },
          { minute: Math.min(1380, sunset + 30), value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
    };
  }

  if (preset === 'summer_close') {
    const posPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(360, sunrise), value: 0 },
      { minute: Math.max(sunrise + 15, firstHit), value: 100 },
      { minute: Math.min(sunset - 15, lastHit), value: 0 },
      { minute: Math.min(1380, sunset + 30), value: 100 },
      { minute: 1440, value: 100 },
    ];
    return {
      positionCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
      slatCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
    };
  }

  if (preset === 'winter_slat_track') {
    // Keep blinds lowered all day (100%) and track slats smoothly with the sun!
    const slatPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(390, sunrise), value: 40 },
    ];
    if (hits.length > 0) {
      const step = Math.max(1, Math.floor(hits.length / 6));
      for (let i = 0; i < hits.length; i += step) {
        slatPts.push({ minute: hits[i].minute, value: hits[i].inc.solarGainSlatPct });
      }
      const last = hits[hits.length - 1];
      slatPts.push({ minute: last.minute + 30, value: Math.max(20, last.inc.solarGainSlatPct) });
    } else {
      slatPts.push({ minute: 720, value: 15 });
    }
    slatPts.push({ minute: Math.min(1350, sunset + 15), value: 100 });
    slatPts.push({ minute: 1440, value: 100 });

    return {
      positionCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
      slatCurve: { interpolation: 'linear', points: sortAndDedupPoints(slatPts) },
    };
  }

  if (preset === 'linear_sun_track') {
    // Pure linear ramp across the facade sun window
    const slatPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(360, sunrise), value: 0 },
      { minute: firstHit, value: 20 },
      { minute: Math.round((firstHit + lastHit) / 2), value: 75 },
      { minute: lastHit, value: 20 },
      { minute: Math.min(1380, sunset + 30), value: 100 },
      { minute: 1440, value: 100 },
    ];
    const posPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(360, sunrise), value: 0 },
      { minute: firstHit, value: 100 },
      { minute: lastHit, value: 0 },
      { minute: Math.min(1380, sunset + 30), value: 100 },
      { minute: 1440, value: 100 },
    ];
    return {
      positionCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
      slatCurve: { interpolation: 'linear', points: sortAndDedupPoints(slatPts) },
    };
  }

  // Default: 'summer_cutoff' — lowered during sun hit window, exact trigonometric cut-off slat curve
  const posPts: CurvePoint[] = [
    { minute: 0, value: 100 },
    { minute: Math.max(360, sunrise), value: 0 },
    { minute: firstHit, value: 100 },
    { minute: lastHit, value: 0 },
    { minute: Math.min(1380, sunset + 30), value: 100 },
    { minute: 1440, value: 100 },
  ];
  const slatPts: CurvePoint[] = [
    { minute: 0, value: 100 },
    { minute: Math.max(360, sunrise), value: 0 },
  ];
  if (hits.length > 0) {
    const step = Math.max(1, Math.floor(hits.length / 7));
    for (let i = 0; i < hits.length; i += step) {
      slatPts.push({ minute: hits[i].minute, value: hits[i].inc.cutoffSlatPct });
    }
    slatPts.push({ minute: lastHit, value: 0 });
  }
  slatPts.push({ minute: Math.min(1380, sunset + 30), value: 100 });
  slatPts.push({ minute: 1440, value: 100 });

  return {
    positionCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
    slatCurve: { interpolation: 'smooth', points: sortAndDedupPoints(slatPts) },
  };
}

function sortAndDedupPoints(pts: CurvePoint[]): CurvePoint[] {
  const sorted = pts
    .map((p) => ({
      minute: Math.max(0, Math.min(1440, Math.round(p.minute))),
      value: Math.max(0, Math.min(100, Math.round(p.value))),
    }))
    .sort((a, b) => a.minute - b.minute);
  const out: CurvePoint[] = [];
  for (const p of sorted) {
    if (out.length > 0 && out[out.length - 1].minute === p.minute) {
      out[out.length - 1] = p;
    } else {
      out.push(p);
    }
  }
  return out;
}
