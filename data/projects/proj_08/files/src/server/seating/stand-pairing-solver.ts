import { and, eq } from 'drizzle-orm';
import { db } from '@/db';
import { auditionBallots, blindAliasPool, chairPlacements } from '@/db/schema';

export interface ChairCandidate {
  musicianId: string;
  instrumentSection: string;
  compositeScore: number;
  sightReadingTieBreaker: number;
  hasUnexcusedConcertConflict?: boolean;
}

export interface StandAssignment {
  musicianId: string;
  instrumentSection: string;
  chairNumber: number;
  standNumber: number;
  standRole: 'OUTSIDE' | 'INSIDE' | 'SOLO_STAND' | 'SHARED_THREE';
  isPrincipal: boolean;
}

export interface SolverOptions {
  oddSectionPolicy?: 'SOLO_BACK_STAND' | 'SHARED_THREE';
  persist?: boolean;
}

const FF_GUARDIAN_CONFLICT_PORTAL = process.env.FF_GUARDIAN_CONFLICT_PORTAL === 'true';

export async function rankSectionCandidates(
  seasonCycleId: string,
  ensembleId: string,
  instrumentSection: string
): Promise<ChairCandidate[]> {
  const rows = await db
    .select({
      musicianId: blindAliasPool.musicianId,
      totalScore: auditionBallots.totalScore,
      sightReadingScore: auditionBallots.sightReadingScore,
    })
    .from(auditionBallots)
    .innerJoin(blindAliasPool, eq(auditionBallots.aliasId, blindAliasPool.id))
    .where(
      and(
        eq(auditionBallots.seasonCycleId, seasonCycleId),
        eq(auditionBallots.ensembleId, ensembleId),
        eq(auditionBallots.instrumentCode, instrumentSection)
      )
    );

  const byMusician = new Map<string, { sum: number; srSum: number; count: number }>();
  for (const row of rows) {
    const prev = byMusician.get(row.musicianId) ?? { sum: 0, srSum: 0, count: 0 };
    prev.sum += Number(row.totalScore);
    prev.srSum += Number(row.sightReadingScore);
    prev.count += 1;
    byMusician.set(row.musicianId, prev);
  }

  const candidates: ChairCandidate[] = [];
  for (const [musicianId, stats] of byMusician.entries()) {
    candidates.push({
      musicianId,
      instrumentSection,
      compositeScore: Number((stats.sum / stats.count).toFixed(2)),
      sightReadingTieBreaker: Number((stats.srSum / stats.count).toFixed(2)),
    });
  }

  return candidates.sort((a, b) => {
    if (b.compositeScore !== a.compositeScore) {
      return b.compositeScore - a.compositeScore;
    }
    return b.sightReadingTieBreaker - a.sightReadingTieBreaker;
  });
}

export function computeStandPairings(
  ranked: ChairCandidate[],
  options: SolverOptions = {}
): StandAssignment[] {
  const assignments: StandAssignment[] = [];
  const filtered = FF_GUARDIAN_CONFLICT_PORTAL
    ? ranked.filter((c) => !c.hasUnexcusedConcertConflict)
    : ranked;

  const total = filtered.length;
  if (total === 0) return assignments;

  const section = filtered[0].instrumentSection;
  // FIXME: Youth orchestra directors keep exporting to Excel for odd-numbered cello sections.
  // Three cellists cannot physically share one stand, so we force SOLO_BACK_STAND for CELLO/DOUBLE_BASS
  // even if the caller asked for SHARED_THREE.
  const effectiveOddPolicy =
    section === 'CELLO' || section === 'DOUBLE_BASS'
      ? 'SOLO_BACK_STAND'
      : (options.oddSectionPolicy ?? 'SOLO_BACK_STAND');

  for (let idx = 0; idx < total; idx++) {
    const chairNumber = idx + 1;
    const isLastOdd = total % 2 === 1 && idx === total - 1;

    let standNumber = Math.floor(idx / 2) + 1;
    let standRole: StandAssignment['standRole'] = idx % 2 === 0 ? 'OUTSIDE' : 'INSIDE';

    if (isLastOdd) {
      if (effectiveOddPolicy === 'SHARED_THREE' && total >= 3) {
        standNumber = Math.floor((idx - 1) / 2) + 1;
        standRole = 'SHARED_THREE';
      } else {
        standRole = 'SOLO_STAND';
      }
    }

    assignments.push({
      musicianId: filtered[idx].musicianId,
      instrumentSection: section,
      chairNumber,
      standNumber,
      standRole,
      isPrincipal: chairNumber === 1,
    });
  }

  return assignments;
}

export async function solveStandPairings(
  seasonCycleId: string,
  ensembleId: string,
  instrumentSection: string,
  options: SolverOptions = {}
): Promise<StandAssignment[]> {
  const ranked = await rankSectionCandidates(seasonCycleId, ensembleId, instrumentSection);
  const assignments = computeStandPairings(ranked, options);

  if (options.persist && assignments.length > 0) {
    await db
      .delete(chairPlacements)
      .where(
        and(
          eq(chairPlacements.seasonCycleId, seasonCycleId),
          eq(chairPlacements.ensembleId, ensembleId),
          eq(chairPlacements.instrumentSection, instrumentSection)
        )
      );

    await db.insert(chairPlacements).values(
      assignments.map((a) => ({
        seasonCycleId,
        ensembleId,
        musicianId: a.musicianId,
        instrumentSection: a.instrumentSection,
        chairNumber: a.chairNumber,
        standNumber: a.standNumber,
        standRole: a.standRole,
        isPrincipal: a.isPrincipal,
      }))
    );
  }

  return assignments;
}
