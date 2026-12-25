import type { LocationConfig, WeatherCondition, WeatherConfig } from '../config.js';
import type { StructuredLogger } from '../logger.js';

export interface HourlyWeatherPoint {
  hour: number;
  timeIso: string;
  weatherCode: number;
  condition: WeatherCondition;
  conditionLabel: string;
  temperatureC: number;
  cloudCoverPct: number;
  shortwaveWm2: number;
  directWm2: number;
  dniWm2: number;
  diffuseWm2: number;
  windSpeedKmh: number;
  precipitationMm: number;
}

export interface LocalWeatherOverlay {
  lux?: number;
  outdoorTempC?: number;
  windSpeedMs?: number;
  windAlarm?: boolean;
  rainAlarm?: boolean;
  frostAlarm?: boolean;
  updatedAt?: string;
}

export interface WeatherSnapshot {
  fetchedAt: string;
  providerUsed: string;
  latitude: number;
  longitude: number;
  timezone: string;
  current: {
    weatherCode: number;
    condition: WeatherCondition;
    conditionLabel: string;
    temperatureC: number;
    cloudCoverPct: number;
    shortwaveWm2: number;
    directWm2: number;
    dniWm2: number;
    diffuseWm2: number;
    windSpeedKmh: number;
    windGustsKmh: number;
    precipitationMm: number;
    visibilityM: number;
    isSunny: boolean;
    intensityFactor: number; // 0.0 (dark/storm) .. 1.0 (full clear sun)
  };
  geosphereStation?: {
    stationId: string;
    timestamp: string;
    temperatureC?: number;
    globalRadiationWm2?: number;
    windSpeedMs?: number;
    rainMm?: number;
  };
  localOverlay?: LocalWeatherOverlay;
  hourly: HourlyWeatherPoint[];
  lastError: string | null;
}

export interface GeocodeResult {
  displayName: string;
  lat: number;
  lng: number;
  source: 'google' | 'photon' | 'nominatim' | 'coordinates';
}

export function classifyWmoCode(
  wmoCode: number,
  cloudCoverPct: number,
  directWm2?: number,
  visibilityM?: number,
): { condition: WeatherCondition; label: string } {
  if (wmoCode >= 95) return { condition: 'stormy', label: 'Gewitter / Sturm' };
  if ((wmoCode >= 71 && wmoCode <= 77) || wmoCode === 85 || wmoCode === 86) {
    return { condition: 'snowy', label: 'Schnee' };
  }
  if ((wmoCode >= 51 && wmoCode <= 67) || (wmoCode >= 80 && wmoCode <= 82)) {
    return { condition: 'rainy', label: 'Regen' };
  }
  if (wmoCode === 45 || wmoCode === 48 || (visibilityM !== undefined && visibilityM > 0 && visibilityM < 1200)) {
    return { condition: 'foggy', label: 'Nebel' };
  }
  if (wmoCode === 0 || (wmoCode === 1 && cloudCoverPct < 30)) {
    return { condition: 'sunny', label: 'Sonnig / Klar' };
  }
  if (wmoCode === 1 || wmoCode === 2 || (cloudCoverPct >= 30 && cloudCoverPct < 75)) {
    if (directWm2 !== undefined && directWm2 >= 350 && cloudCoverPct < 45) {
      return { condition: 'sunny', label: 'Überwiegend sonnig' };
    }
    return { condition: 'partly_cloudy', label: 'Leicht bewölkt' };
  }
  return { condition: 'cloudy', label: 'Bewölkt / Bedeckt' };
}

export function parseGoogleMapsCoords(query: string): { lat: number; lng: number } | null {
  const q = query.trim();
  // Match "@48.2082,16.3738" in Google Maps URLs
  const atMatch = q.match(/@(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?)/);
  if (atMatch) {
    const lat = Number(atMatch[1]);
    const lng = Number(atMatch[2]);
    if (Math.abs(lat) <= 90 && Math.abs(lng) <= 180) return { lat, lng };
  }
  // Match raw "48.2082, 16.3738"
  const rawMatch = q.match(/^(-?\d+(?:\.\d+)?)\s*[,;\s]\s*(-?\d+(?:\.\d+)?)$/);
  if (rawMatch) {
    const lat = Number(rawMatch[1]);
    const lng = Number(rawMatch[2]);
    if (Math.abs(lat) <= 90 && Math.abs(lng) <= 180) return { lat, lng };
  }
  return null;
}

export async function geocodeAddress(query: string, googleMapsApiKey?: string): Promise<GeocodeResult[]> {
  const trimmed = query.trim();
  if (!trimmed) return [];

  const direct = parseGoogleMapsCoords(trimmed);
  if (direct) {
    return [
      {
        displayName: `${direct.lat.toFixed(6)}, ${direct.lng.toFixed(6)}`,
        lat: direct.lat,
        lng: direct.lng,
        source: 'coordinates',
      },
    ];
  }

  // 1. If Google Maps API key is configured, use official Google Geocoding API
  if (googleMapsApiKey && googleMapsApiKey.trim()) {
    try {
      const url = `https://maps.googleapis.com/maps/api/geocode/json?address=${encodeURIComponent(trimmed)}&language=de&key=${encodeURIComponent(googleMapsApiKey.trim())}`;
      const res = await fetch(url, { signal: AbortSignal.timeout(7000) });
      if (res.ok) {
        const data = (await res.json()) as any;
        if (data.status === 'OK' && Array.isArray(data.results)) {
          return data.results.slice(0, 6).map((r: any) => ({
            displayName: String(r.formatted_address ?? trimmed),
            lat: Number(r.geometry?.location?.lat),
            lng: Number(r.geometry?.location?.lng),
            source: 'google' as const,
          }));
        }
      }
    } catch {
      // fall through to Photon / Nominatim
    }
  }

  // 2. Photon (Komoot / OpenStreetMap) — fast, free, no API key required
  try {
    const url = `https://photon.komoot.io/api/?q=${encodeURIComponent(trimmed)}&limit=6&lang=de`;
    const res = await fetch(url, {
      headers: { 'User-Agent': 'Sonnenfolger/1.0 (self-hosted smart home)' },
      signal: AbortSignal.timeout(7000),
    });
    if (res.ok) {
      const data = (await res.json()) as any;
      const features = Array.isArray(data?.features) ? data.features : [];
      const mapped: GeocodeResult[] = features
        .filter((f: any) => Array.isArray(f?.geometry?.coordinates))
        .map((f: any) => {
          const p = f.properties ?? {};
          const parts = [
            p.name,
            [p.street, p.housenumber].filter(Boolean).join(' '),
            [p.postcode, p.city || p.town || p.village].filter(Boolean).join(' '),
            p.state,
            p.country,
          ].filter(Boolean);
          const uniqueParts = Array.from(new Set(parts));
          return {
            displayName: uniqueParts.join(', ') || trimmed,
            lat: Number(f.geometry.coordinates[1]),
            lng: Number(f.geometry.coordinates[0]),
            source: 'photon' as const,
          };
        });
      if (mapped.length > 0) return mapped;
    }
  } catch {
    // fall through to Nominatim
  }

  // 3. Nominatim fallback
  const nomUrl = `https://nominatim.openstreetmap.org/search?format=jsonv2&limit=5&q=${encodeURIComponent(trimmed)}`;
  const nomRes = await fetch(nomUrl, {
    headers: { 'User-Agent': 'Sonnenfolger/1.0 (self-hosted smart home)' },
    signal: AbortSignal.timeout(7000),
  });
  if (!nomRes.ok) {
    throw new Error(`Geocoding failed (HTTP ${nomRes.status})`);
  }
  const nomData = (await nomRes.json()) as any[];
  return (Array.isArray(nomData) ? nomData : []).map((r) => ({
    displayName: String(r.display_name ?? trimmed),
    lat: Number(r.lat),
    lng: Number(r.lon),
    source: 'nominatim' as const,
  }));
}

export class WeatherService {
  private logger: StructuredLogger;
  private latest: WeatherSnapshot | null = null;
  private timer: NodeJS.Timeout | null = null;
  private getLocation: () => LocationConfig;
  private getWeatherCfg: () => WeatherConfig;
  private getLocalOverlay: () => LocalWeatherOverlay | undefined;

  constructor(options: {
    logger: StructuredLogger;
    getLocation: () => LocationConfig;
    getWeatherCfg: () => WeatherConfig;
    getLocalOverlay: () => LocalWeatherOverlay | undefined;
  }) {
    this.logger = options.logger;
    this.getLocation = options.getLocation;
    this.getWeatherCfg = options.getWeatherCfg;
    this.getLocalOverlay = options.getLocalOverlay;
  }

  public getSnapshot(): WeatherSnapshot | null {
    if (!this.latest) return null;
    const local = this.getLocalOverlay();
    return this.applyLocalFusion(structuredClone(this.latest), local);
  }

  public start(): void {
    this.stop();
    const refreshMs = Math.max(5, this.getWeatherCfg().refreshMinutes || 15) * 60_000;
    this.refresh().catch(() => {});
    this.timer = setInterval(() => {
      this.refresh().catch(() => {});
    }, refreshMs);
  }

  public stop(): void {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  public async refresh(): Promise<WeatherSnapshot> {
    const loc = this.getLocation();
    const wCfg = this.getWeatherCfg();
    const lat = Number(loc.lat) || 48.2082;
    const lng = Number(loc.lng) || 16.3738;

    const url =
      `https://api.open-meteo.com/v1/forecast?latitude=${lat.toFixed(5)}&longitude=${lng.toFixed(5)}` +
      `&current=temperature_2m,cloud_cover,weather_code,direct_radiation,diffuse_radiation,shortwave_radiation,direct_normal_irradiance,wind_speed_10m,wind_gusts_10m,precipitation,visibility` +
      `&hourly=temperature_2m,cloud_cover,weather_code,shortwave_radiation,direct_radiation,direct_normal_irradiance,diffuse_radiation,wind_speed_10m,precipitation` +
      `&forecast_days=1&timezone=${encodeURIComponent(loc.timezone || 'auto')}`;

    try {
      const res = await fetch(url, {
        headers: { 'User-Agent': 'Sonnenfolger/1.0' },
        signal: AbortSignal.timeout(9000),
      });
      if (!res.ok) {
        throw new Error(`Open-Meteo HTTP ${res.status}`);
      }
      const data = (await res.json()) as any;
      const cur = data.current ?? {};
      const wmo = Number(cur.weather_code ?? 0);
      const cloud = Number(cur.cloud_cover ?? 0);
      const direct = Number(cur.direct_radiation ?? 0);
      const dni = Number(cur.direct_normal_irradiance ?? 0);
      const diffuse = Number(cur.diffuse_radiation ?? 0);
      const shortwave = Number(cur.shortwave_radiation ?? 0);
      const vis = Number(cur.visibility ?? 20000);
      const cls = classifyWmoCode(wmo, cloud, direct, vis);

      const hourlyRaw = data.hourly ?? {};
      const times: string[] = Array.isArray(hourlyRaw.time) ? hourlyRaw.time : [];
      const hourly: HourlyWeatherPoint[] = times.slice(0, 24).map((t, idx) => {
        const hWmo = Number(hourlyRaw.weather_code?.[idx] ?? 0);
        const hCloud = Number(hourlyRaw.cloud_cover?.[idx] ?? 0);
        const hDirect = Number(hourlyRaw.direct_radiation?.[idx] ?? 0);
        const hCls = classifyWmoCode(hWmo, hCloud, hDirect);
        return {
          hour: idx,
          timeIso: t,
          weatherCode: hWmo,
          condition: hCls.condition,
          conditionLabel: hCls.label,
          temperatureC: Number(hourlyRaw.temperature_2m?.[idx] ?? 0),
          cloudCoverPct: hCloud,
          shortwaveWm2: Math.round(Number(hourlyRaw.shortwave_radiation?.[idx] ?? 0)),
          directWm2: Math.round(hDirect),
          dniWm2: Math.round(Number(hourlyRaw.direct_normal_irradiance?.[idx] ?? 0)),
          diffuseWm2: Math.round(Number(hourlyRaw.diffuse_radiation?.[idx] ?? 0)),
          windSpeedKmh: Math.round(Number(hourlyRaw.wind_speed_10m?.[idx] ?? 0) * 10) / 10,
          precipitationMm: Math.round(Number(hourlyRaw.precipitation?.[idx] ?? 0) * 10) / 10,
        };
      });

      const intensityFactor = Math.max(0, Math.min(1, Math.round((1 - cloud / 120) * 100) / 100));
      const snapshot: WeatherSnapshot = {
        fetchedAt: new Date().toISOString(),
        providerUsed:
          wCfg.provider === 'geosphere-open-meteo'
            ? 'GeoSphere Austria + Open-Meteo'
            : wCfg.provider === 'open-meteo-local'
              ? 'Open-Meteo (ICON/GeoSphere) + free@home Weather'
              : 'Open-Meteo (ICON/GeoSphere)',
        latitude: lat,
        longitude: lng,
        timezone: String(data.timezone ?? loc.timezone ?? 'Europe/Vienna'),
        current: {
          weatherCode: wmo,
          condition: cls.condition,
          conditionLabel: cls.label,
          temperatureC: Number(cur.temperature_2m ?? 0),
          cloudCoverPct: cloud,
          shortwaveWm2: Math.round(shortwave),
          directWm2: Math.round(direct),
          dniWm2: Math.round(dni),
          diffuseWm2: Math.round(diffuse),
          windSpeedKmh: Math.round(Number(cur.wind_speed_10m ?? 0) * 10) / 10,
          windGustsKmh: Math.round(Number(cur.wind_gusts_10m ?? 0) * 10) / 10,
          precipitationMm: Math.round(Number(cur.precipitation ?? 0) * 10) / 10,
          visibilityM: Math.round(vis),
          isSunny: cls.condition === 'sunny' || (cls.condition === 'partly_cloudy' && direct >= 200),
          intensityFactor,
        },
        hourly,
        lastError: null,
      };

      // Optional GeoSphere Austria TAWES 10-min station measurement overlay
      if (wCfg.provider === 'geosphere-open-meteo' && wCfg.geosphereStationId) {
        try {
          const gsUrl = `https://dataset.api.hub.geosphere.at/v1/station/current/tawes-v1-10min?parameters=TL,GLOW,FF,RR&station_ids=${encodeURIComponent(wCfg.geosphereStationId)}`;
          const gsRes = await fetch(gsUrl, { signal: AbortSignal.timeout(5000) });
          if (gsRes.ok) {
            const gs = (await gsRes.json()) as any;
            const feat = gs?.features?.[0];
            const p = feat?.properties?.parameters ?? {};
            const glow = p.GLOW?.data?.[0];
            const tl = p.TL?.data?.[0];
            const ff = p.FF?.data?.[0];
            const rr = p.RR?.data?.[0];
            snapshot.geosphereStation = {
              stationId: wCfg.geosphereStationId,
              timestamp: gs?.timestamps?.[0] ?? snapshot.fetchedAt,
              ...(typeof tl === 'number' ? { temperatureC: tl } : {}),
              ...(typeof glow === 'number' ? { globalRadiationWm2: Math.round(glow) } : {}),
              ...(typeof ff === 'number' ? { windSpeedMs: ff } : {}),
              ...(typeof rr === 'number' ? { rainMm: rr } : {}),
            };
            if (typeof glow === 'number' && glow >= 0) {
              snapshot.current.shortwaveWm2 = Math.round(glow);
            }
            if (typeof tl === 'number') {
              snapshot.current.temperatureC = tl;
            }
          }
        } catch (err) {
          this.logger.debug('weather', `GeoSphere Austria station overlay skipped: ${err instanceof Error ? err.message : String(err)}`);
        }
      }

      this.latest = snapshot;
      const fused = this.applyLocalFusion(structuredClone(snapshot), this.getLocalOverlay());
      this.logger.info(
        'weather',
        `Weather updated (${fused.providerUsed}): ${fused.current.conditionLabel}, ${fused.current.temperatureC}°C, clouds ${fused.current.cloudCoverPct}%, DNI ${fused.current.dniWm2} W/m²`,
        {
          condition: fused.current.condition,
          cloudCoverPct: fused.current.cloudCoverPct,
          directWm2: fused.current.directWm2,
          dniWm2: fused.current.dniWm2,
          windSpeedKmh: fused.current.windSpeedKmh,
        },
      );
      return fused;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.logger.warn('weather', `Weather fetch failed: ${msg}`);
      if (this.latest) {
        this.latest.lastError = msg;
        return this.applyLocalFusion(structuredClone(this.latest), this.getLocalOverlay());
      }
      const fallback: WeatherSnapshot = {
        fetchedAt: new Date().toISOString(),
        providerUsed: 'Offline Fallback',
        latitude: lat,
        longitude: lng,
        timezone: loc.timezone || 'Europe/Vienna',
        current: {
          weatherCode: 0,
          condition: 'partly_cloudy',
          conditionLabel: 'Offline (Astronomie-Fallback)',
          temperatureC: 15,
          cloudCoverPct: 30,
          shortwaveWm2: 0,
          directWm2: 0,
          dniWm2: 0,
          diffuseWm2: 0,
          windSpeedKmh: 0,
          windGustsKmh: 0,
          precipitationMm: 0,
          visibilityM: 10000,
          isSunny: true,
          intensityFactor: 0.75,
        },
        hourly: [],
        lastError: msg,
      };
      this.latest = fallback;
      return this.applyLocalFusion(structuredClone(fallback), this.getLocalOverlay());
    }
  }

  private applyLocalFusion(snap: WeatherSnapshot, local?: LocalWeatherOverlay): WeatherSnapshot {
    if (!local) return snap;
    snap.localOverlay = local;
    const wCfg = this.getWeatherCfg();
    if (wCfg.provider !== 'open-meteo-local') return snap;

    if (local.rainAlarm) {
      snap.current.condition = 'rainy';
      snap.current.conditionLabel = 'Regen (SysAP Wettersensor)';
      snap.current.isSunny = false;
    } else if (wCfg.useLocalLux && typeof local.lux === 'number') {
      // Blend real roof lux sensor with internet forecast for instant cloud reaction!
      if (local.lux >= wCfg.localLuxSunnyThreshold) {
        snap.current.isSunny = true;
        if (snap.current.condition === 'cloudy' || snap.current.condition === 'foggy') {
          snap.current.condition = 'partly_cloudy';
          snap.current.conditionLabel = `Sonnig laut Dachsensor (${Math.round(local.lux)} lx)`;
        }
        // Approximate W/m2 from lux (~120 lux per W/m2) if internet reports stale low value
        const estWm2 = Math.round(local.lux / 120);
        if (estWm2 > snap.current.directWm2) {
          snap.current.directWm2 = estWm2;
          snap.current.dniWm2 = Math.max(snap.current.dniWm2, Math.round(estWm2 * 1.15));
        }
      } else if (local.lux <= wCfg.localLuxCloudyThreshold && snap.current.shortwaveWm2 > 80) {
        snap.current.isSunny = false;
        snap.current.directWm2 = Math.min(snap.current.directWm2, Math.round(local.lux / 140));
      }
    }

    if (typeof local.windSpeedMs === 'number') {
      const localKmh = Math.round(local.windSpeedMs * 3.6 * 10) / 10;
      snap.current.windSpeedKmh = Math.max(snap.current.windSpeedKmh, localKmh);
    }
    return snap;
  }
}
