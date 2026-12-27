import { NextRequest, NextResponse } from 'next/server';
import { and, eq } from 'drizzle-orm';
import { z } from 'zod';
import { db } from '@/db';
import { auditionBallots, blindAliasPool } from '@/db/schema';
import { redis } from '@/lib/redis';

const FF_MIDSEASON_CHALLENGES = process.env.FF_MIDSEASON_CHALLENGES === 'true';

const submitBallotSchema = z.object({
  seasonCycleId: z.string().uuid(),
  ensembleId: z.string().uuid(),
  aliasCode: z.string().min(3).max(16),
  judgeUserId: z.string().uuid(),
  ballotKind: z.enum(['PLACEMENT', 'CHALLENGE']).default('PLACEMENT'),
  techniqueScore: z.number().min(0).max(100),
  musicianshipScore: z.number().min(0).max(100),
  sightReadingScore: z.number().min(0).max(100),
  notes: z.string().max(1000).optional(),
});

export async function POST(req: NextRequest) {
  const body = await req.json().catch(() => null);
  const parsed = submitBallotSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json({ error: 'Invalid ballot payload', issues: parsed.error.issues }, { status: 400 });
  }

  const data = parsed.data;
  if (data.ballotKind === 'CHALLENGE' && !FF_MIDSEASON_CHALLENGES) {
    // TODO(roadmap): Enable once mid-season seating challenge workflow and coach notifications ship
    return NextResponse.json({ error: 'Mid-season challenge ballots are not enabled' }, { status: 403 });
  }

  const [aliasRecord] = await db
    .select()
    .from(blindAliasPool)
    .where(
      and(
        eq(blindAliasPool.seasonCycleId, data.seasonCycleId),
        eq(blindAliasPool.aliasCode, data.aliasCode.trim().toUpperCase())
      )
    )
    .limit(1);

  if (!aliasRecord) {
    return NextResponse.json({ error: `Unknown blind alias ${data.aliasCode} for this season` }, { status: 404 });
  }

  // Weighted composite: 45% technique, 35% musicianship, 20% sight-reading
  const totalScore = Number(
    (data.techniqueScore * 0.45 + data.musicianshipScore * 0.35 + data.sightReadingScore * 0.2).toFixed(2)
  );

  const [saved] = await db
    .insert(auditionBallots)
    .values({
      seasonCycleId: data.seasonCycleId,
      ensembleId: data.ensembleId,
      aliasId: aliasRecord.id,
      judgeUserId: data.judgeUserId,
      instrumentCode: aliasRecord.instrumentCode,
      ballotKind: data.ballotKind,
      techniqueScore: data.techniqueScore.toFixed(2),
      musicianshipScore: data.musicianshipScore.toFixed(2),
      sightReadingScore: data.sightReadingScore.toFixed(2),
      totalScore: totalScore.toFixed(2),
      notes: data.notes ?? null,
    })
    .onConflictDoUpdate({
      target: [
        auditionBallots.seasonCycleId,
        auditionBallots.ensembleId,
        auditionBallots.aliasId,
        auditionBallots.judgeUserId,
        auditionBallots.ballotKind,
      ],
      set: {
        techniqueScore: data.techniqueScore.toFixed(2),
        musicianshipScore: data.musicianshipScore.toFixed(2),
        sightReadingScore: data.sightReadingScore.toFixed(2),
        totalScore: totalScore.toFixed(2),
        notes: data.notes ?? null,
        submittedAt: new Date(),
      },
    })
    .returning();

  await redis.del(`ballot-summary:${data.seasonCycleId}:${data.ensembleId}`);

  return NextResponse.json({ ballot: saved }, { status: 201 });
}

export async function GET(req: NextRequest) {
  const { searchParams } = new URL(req.url);
  const seasonCycleId = searchParams.get('seasonCycleId');
  const ensembleId = searchParams.get('ensembleId');

  if (!seasonCycleId || !ensembleId) {
    return NextResponse.json({ error: 'seasonCycleId and ensembleId are required' }, { status: 400 });
  }

  const rows = await db
    .select()
    .from(auditionBallots)
    .where(and(eq(auditionBallots.seasonCycleId, seasonCycleId), eq(auditionBallots.ensembleId, ensembleId)));

  return NextResponse.json({ ballots: rows });
}
