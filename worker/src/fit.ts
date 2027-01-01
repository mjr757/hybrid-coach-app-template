/**
 * Minimal readers for Garmin's activity download: a ZIP holding one .FIT file.
 * Only what we need: per-second "record" messages (time, heart rate, speed,
 * distance, cadence, altitude). GPS positions are deliberately not kept.
 */

/** Extract the first file from a ZIP using the central directory. */
export async function unzipFirst(zip: Uint8Array): Promise<Uint8Array> {
  const v = new DataView(zip.buffer, zip.byteOffset, zip.byteLength);
  // End of central directory record: search backwards for 0x06054b50.
  let eocd = -1;
  for (let i = zip.length - 22; i >= Math.max(0, zip.length - 65557); i--) {
    if (v.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error("ZIP: end of central directory not found");
  const cdOffset = v.getUint32(eocd + 16, true);
  if (v.getUint32(cdOffset, true) !== 0x02014b50) throw new Error("ZIP: bad central directory");
  const method = v.getUint16(cdOffset + 10, true);
  const compSize = v.getUint32(cdOffset + 20, true);
  const localOffset = v.getUint32(cdOffset + 42, true);
  if (v.getUint32(localOffset, true) !== 0x04034b50) throw new Error("ZIP: bad local header");
  const nameLen = v.getUint16(localOffset + 26, true);
  const extraLen = v.getUint16(localOffset + 28, true);
  const start = localOffset + 30 + nameLen + extraLen;
  const data = zip.subarray(start, start + compSize);
  if (method === 0) return data;
  if (method !== 8) throw new Error(`ZIP: unsupported compression ${method}`);
  const stream = new Blob([data]).stream().pipeThrough(new DecompressionStream("deflate-raw"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

export type FitSample = {
  ts: string; // ISO UTC
  hr: number | null;
  speed_mps: number | null;
  distance_m: number | null;
  cadence: number | null;
  altitude_m: number | null;
};

const FIT_EPOCH = 631065600; // 1989-12-31T00:00:00Z in Unix seconds
const RECORD = 20;

type FieldDef = { num: number; size: number; base: number };
type Def = { global: number; little: boolean; fields: FieldDef[]; devBytes: number };

/** Parse FIT "record" messages into samples. Throws on a malformed file. */
export function parseFitRecords(fit: Uint8Array): FitSample[] {
  const v = new DataView(fit.buffer, fit.byteOffset, fit.byteLength);
  const headerSize = fit[0]!;
  if (headerSize < 12 || String.fromCharCode(fit[8]!, fit[9]!, fit[10]!, fit[11]!) !== ".FIT") {
    throw new Error("Not a FIT file");
  }
  const dataSize = v.getUint32(4, true);
  const end = Math.min(headerSize + dataSize, fit.length);
  const defs = new Map<number, Def>();
  const out: FitSample[] = [];
  let lastTs = 0;
  let p = headerSize;

  while (p < end) {
    const h = fit[p++]!;
    let local: number;
    let tsOffset: number | null = null;
    if (h & 0x80) {
      // Compressed timestamp header (data message only).
      local = (h >> 5) & 0x03;
      tsOffset = h & 0x1f;
    } else {
      local = h & 0x0f;
      if (h & 0x40) {
        // Definition message.
        const little = fit[p + 1] === 0;
        const global = little ? v.getUint16(p + 2, true) : v.getUint16(p + 2, false);
        const n = fit[p + 4]!;
        p += 5;
        const fields: FieldDef[] = [];
        for (let i = 0; i < n; i++, p += 3) fields.push({ num: fit[p]!, size: fit[p + 1]!, base: fit[p + 2]! });
        let devBytes = 0;
        if (h & 0x20) {
          const nd = fit[p++]!;
          for (let i = 0; i < nd; i++, p += 3) devBytes += fit[p + 1]!;
        }
        defs.set(local, { global, little, fields, devBytes });
        continue;
      }
    }

    const def = defs.get(local);
    if (!def) throw new Error(`FIT: data before definition (local ${local}) at byte ${p - 1}`);
    let ts: number | null = null;
    const s: FitSample = { ts: "", hr: null, speed_mps: null, distance_m: null, cadence: null, altitude_m: null };
    let speed: number | null = null, enhSpeed: number | null = null, alt: number | null = null, enhAlt: number | null = null;

    for (const f of def.fields) {
      if (def.global === RECORD) {
        const val = readUint(v, p, f.size, def.little);
        if (val !== null) {
          switch (f.num) {
            case 253: ts = val; break;
            case 3: if (val !== 0xff) s.hr = val; break;
            case 4: if (val !== 0xff) s.cadence = val; break;
            case 5: if (val !== 0xffffffff) s.distance_m = val / 100; break;
            case 6: if (val !== 0xffff) speed = val / 1000; break;
            case 73: if (val !== 0xffffffff) enhSpeed = val / 1000; break;
            case 2: if (val !== 0xffff) alt = val / 5 - 500; break;
            case 78: if (val !== 0xffffffff) enhAlt = val / 5 - 500; break;
          }
        }
      } else if (f.num === 253 && f.size === 4) {
        ts = readUint(v, p, 4, def.little);
      }
      p += f.size;
    }
    p += def.devBytes;

    if (ts !== null) lastTs = ts;
    else if (tsOffset !== null) {
      lastTs = lastTs + ((tsOffset - (lastTs & 0x1f)) & 0x1f);
      ts = lastTs;
    }
    if (def.global === RECORD && ts !== null) {
      s.ts = new Date((ts + FIT_EPOCH) * 1000).toISOString();
      s.speed_mps = enhSpeed ?? speed;
      s.altitude_m = enhAlt ?? alt;
      out.push(s);
    }
  }
  return out;
}

function readUint(v: DataView, p: number, size: number, little: boolean): number | null {
  if (p + size > v.byteLength) return null;
  switch (size) {
    case 1: return v.getUint8(p);
    case 2: return v.getUint16(p, little);
    case 4: return v.getUint32(p, little);
    default: return null; // arrays/strings not needed here
  }
}
