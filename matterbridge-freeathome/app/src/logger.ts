import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import path from 'node:path';

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export interface LogEntry {
  id: number;
  timestamp: string;
  level: LogLevel;
  component: string;
  message: string;
  meta?: Record<string, unknown>;
}

const LEVEL_WEIGHT: Record<LogLevel, number> = {
  debug: 10,
  info: 20,
  warn: 30,
  error: 40,
};

const SECRET_KEYS = new Set([
  'password',
  'pass',
  'passwd',
  'authorization',
  'auth',
  'token',
  'tokenvalue',
  'tokenhash',
  'secret',
  'apikey',
  'api_key',
  'x-api-key',
  'cookie',
]);

export function redactMeta(value: unknown, depth = 0): unknown {
  if (depth > 6 || value === null || value === undefined) return value;
  if (typeof value === 'string') {
    if (value.startsWith('Basic ') || value.startsWith('Bearer ')) {
      return `${value.split(' ')[0]} [REDACTED]`;
    }
    if (value.includes('fah_mcp_')) {
      return value.replace(/fah_mcp_[A-Za-z0-9_-]+/g, 'fah_mcp_[REDACTED]');
    }
    return value;
  }
  if (Array.isArray(value)) {
    return value.map((item) => redactMeta(item, depth + 1));
  }
  if (typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      if (SECRET_KEYS.has(k.toLowerCase())) {
        out[k] = v ? '[REDACTED]' : '';
      } else {
        out[k] = redactMeta(v, depth + 1);
      }
    }
    return out;
  }
  return value;
}

export class StructuredLogger extends EventEmitter {
  private level: LogLevel;
  private maxEntries: number;
  private buffer: LogEntry[] = [];
  private nextId = 1;
  private fileStream: fs.WriteStream | null = null;
  private logFilePath: string | null = null;

  constructor(options?: { level?: LogLevel; maxEntries?: number; logFilePath?: string | null }) {
    super();
    this.setMaxListeners(100);
    this.level = options?.level ?? 'info';
    this.maxEntries = Math.max(100, options?.maxEntries ?? 2000);
    if (options?.logFilePath) {
      this.enableFileLogging(options.logFilePath);
    }
  }

  public enableFileLogging(filePath: string): void {
    try {
      const dir = path.dirname(filePath);
      fs.mkdirSync(dir, { recursive: true, mode: 0o750 });
      this.fileStream?.end();
      this.logFilePath = filePath;
      this.fileStream = fs.createWriteStream(filePath, { flags: 'a', mode: 0o640 });
      this.fileStream.on('error', () => {
        this.fileStream = null;
      });
    } catch {
      this.fileStream = null;
    }
  }

  public setLevel(level: LogLevel): void {
    if (LEVEL_WEIGHT[level] === undefined) return;
    const prev = this.level;
    this.level = level;
    if (prev !== level) {
      this.info('logger', `Log level changed from '${prev}' to '${level}'`, { previous: prev, current: level });
    }
  }

  public getLevel(): LogLevel {
    return this.level;
  }

  public getLogFilePath(): string | null {
    return this.logFilePath;
  }

  public getEntries(filter?: {
    level?: LogLevel;
    component?: string;
    search?: string;
    limit?: number;
    sinceId?: number;
  }): LogEntry[] {
    let list = this.buffer;
    if (filter?.sinceId) {
      list = list.filter((e) => e.id > filter.sinceId!);
    }
    if (filter?.level) {
      const minW = LEVEL_WEIGHT[filter.level];
      list = list.filter((e) => LEVEL_WEIGHT[e.level] >= minW);
    }
    if (filter?.component) {
      const comp = filter.component.toLowerCase();
      list = list.filter((e) => e.component.toLowerCase().includes(comp));
    }
    if (filter?.search) {
      const q = filter.search.toLowerCase();
      list = list.filter((e) => {
        if (e.message.toLowerCase().includes(q) || e.component.toLowerCase().includes(q)) {
          return true;
        }
        if (e.meta) {
          return JSON.stringify(e.meta).toLowerCase().includes(q);
        }
        return false;
      });
    }
    if (filter?.limit && filter.limit > 0 && list.length > filter.limit) {
      return list.slice(list.length - filter.limit);
    }
    return list;
  }

  public clearBuffer(): void {
    this.buffer = [];
    this.info('logger', 'In-memory log buffer cleared by user');
  }

  public log(level: LogLevel, component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    if (LEVEL_WEIGHT[level] < LEVEL_WEIGHT[this.level]) {
      return null;
    }

    const sanitizedMeta = meta ? (redactMeta(meta) as Record<string, unknown>) : undefined;
    const entry: LogEntry = {
      id: this.nextId++,
      timestamp: new Date().toISOString(),
      level,
      component,
      message,
      ...(sanitizedMeta && Object.keys(sanitizedMeta).length > 0 ? { meta: sanitizedMeta } : {}),
    };

    this.buffer.push(entry);
    if (this.buffer.length > this.maxEntries) {
      this.buffer.splice(0, this.buffer.length - this.maxEntries);
    }

    const metaSuffix = entry.meta ? ` ${JSON.stringify(entry.meta)}` : '';
    const line = `[${entry.timestamp}] [${level.toUpperCase().padEnd(5, ' ')}] [${component}] ${message}${metaSuffix}`;
    if (level === 'error') {
      process.stderr.write(`${line}\n`);
    } else {
      process.stdout.write(`${line}\n`);
    }

    if (this.fileStream) {
      try {
        this.fileStream.write(`${JSON.stringify(entry)}\n`);
      } catch {
        // Ignore file write errors to keep bridge responsive
      }
    }

    this.emit('entry', entry);
    return entry;
  }

  public debug(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('debug', component, message, meta);
  }

  public info(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('info', component, message, meta);
  }

  public warn(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('warn', component, message, meta);
  }

  public error(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('error', component, message, meta);
  }

  public close(): void {
    this.fileStream?.end();
    this.fileStream = null;
  }
}
