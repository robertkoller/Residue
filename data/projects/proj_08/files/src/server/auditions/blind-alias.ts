import { and, eq, sql } from 'drizzle-orm';
import crypto from 'node:crypto';
import { db } from '@/db';
import { blindAliasPool, musicians } from '@/db/schema';

const INSTRUMENT_PREFIXES: Record<string, string> = {
  VIOLIN: 'VLN',
  VIOLA: 'VLA',
  CELLO: 'CEL',
  DOUBLE_BASS: 'CBS',
  FLUTE: 'FLT',
  OBOE: 'OBO',
  CLARINET: 'CLR',
  BASSOON: 'BSN',
  FRENCH_HORN: 'HRN',
  TRUMPET: 'TPT',
  TROMBONE: 'TBN',
  TUBA: 'TBA',
  PERCUSSION: 'PRC',
  HARP: 'HRP',
};

export interface AllocatedAlias {
  id: string;
  aliasCode: string;
  instrumentCode: string;
  roomAssignment: string | null;
}

function buildCandidateAlias(instrumentCode: string, attempt: number): string {
  const prefix = INSTRUMENT_PREFIXES[instrumentCode.toUpperCase()] ?? 'MUS';
  // Avoid 0/O and 1/I confusion on handwritten judge sheets; use 3-digit numeric range 200-999
  const num = crypto.randomInt(200, 999);
  return attempt === 0 ? `${prefix}-${num}` : `${prefix}-${num}B`;
}

export async function allocateBlindAlias(params: {
  seasonCycleId: string;
  musicianId: string;
  instrumentCode: string;
  roomAssignment?: string;
}): Promise<AllocatedAlias> {
  const normalizedInstrument = params.instrumentCode.trim().toUpperCase();

  // Workaround for double-instrument auditionees (e.g., Violin + Piano or Viola + Violin):
  // Previously we only keyed by (seasonCycleId, musicianId) which caused alias collisions.
  // Now we check the exact instrument_code tuple first.
  const existing = await db
    .select()
    .from(blindAliasPool)
    .where(
      and(
        eq(blindAliasPool.seasonCycleId, params.seasonCycleId),
        eq(blindAliasPool.musicianId, params.musicianId),
        eq(blindAliasPool.instrumentCode, normalizedInstrument)
      )
    )
    .limit(1);

  if (existing[0]) {
    return {
      id: existing[0].id,
      aliasCode: existing[0].aliasCode,
      instrumentCode: existing[0].instrumentCode,
      roomAssignment: existing[0].roomAssignment,
    };
  }

  const maxAttempts = 8;
  for (let attempt = 0; attempt < maxAttempts; attempt++) {
    const aliasCode = buildCandidateAlias(normalizedInstrument, attempt);
    try {
      const [inserted] = await db
        .insert(blindAliasPool)
        .values({
          seasonCycleId: params.seasonCycleId,
          musicianId: params.musicianId,
          instrumentCode: normalizedInstrument,
          aliasCode,
          roomAssignment: params.roomAssignment ?? null,
        })
        .returning();

      return {
        id: inserted.id,
        aliasCode: inserted.aliasCode,
        instrumentCode: inserted.instrumentCode,
        roomAssignment: inserted.roomAssignment,
      };
    } catch (err: unknown) {
      const pgCode = (err as { code?: string })?.code;
      if (pgCode === '23505') {
        // Alias collision in this season_cycle; retry with a new random number
        continue;
      }
      throw err;
    }
  }

  throw new Error(
    `Failed to allocate unique blind alias for musician ${params.musicianId} (${normalizedInstrument})`
  );
}

export async function resolveAliasToMusician(seasonCycleId: string, aliasCode: string) {
  const rows = await db
    .select({
      aliasId: blindAliasPool.id,
      aliasCode: blindAliasPool.aliasCode,
      instrumentCode: blindAliasPool.instrumentCode,
      musicianId: musicians.id,
      firstName: musicians.firstName,
      lastName: musicians.lastName,
    })
    .from(blindAliasPool)
    .innerJoin(musicians, eq(blindAliasPool.musicianId, musicians.id))
    .where(
      and(
        eq(blindAliasPool.seasonCycleId, seasonCycleId),
        sql`upper(${blindAliasPool.aliasCode}) = upper(${aliasCode.trim()})`
      )
    )
    .limit(1);

  return rows[0] ?? null;
}
