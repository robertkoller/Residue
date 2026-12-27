import { and, eq } from 'drizzle-orm';
import { PutObjectCommand, S3Client } from '@aws-sdk/client-s3';
import { db } from '@/db';
import { chairPlacements, ensembles, musicians, sheetMusicFolders } from '@/db/schema';

const ENABLE_BOWING_OVERLAY = process.env.ENABLE_BOWING_OVERLAY === 'true';

const r2 = new S3Client({
  region: 'auto',
  endpoint: process.env.R2_ENDPOINT,
  credentials: {
    accessKeyId: process.env.R2_ACCESS_KEY_ID ?? '',
    secretAccessKey: process.env.R2_SECRET_ACCESS_KEY ?? '',
  },
});

export interface FolderManifestEntry {
  folderNumber: string;
  instrumentSection: string;
  partLabel: string;
  chairNumber: number;
  standNumber: number;
  musicianName: string;
  bowingStampVersion: number;
}

function derivePartLabel(section: string, standRole: string, chairNumber: number): string {
  if (section === 'VIOLIN_1' || section === 'VIOLIN_2') {
    return `${section === 'VIOLIN_1' ? 'Violin I' : 'Violin II'} (Chair ${chairNumber})`;
  }
  if (section === 'FLUTE' || section === 'CLARINET' || section === 'TRUMPET') {
    return `${section} ${chairNumber}`;
  }
  return `${section} - ${standRole}`;
}

export async function buildFolderManifest(seasonCycleId: string, ensembleId: string) {
  const [ensemble] = await db
    .select()
    .from(ensembles)
    .where(eq(ensembles.id, ensembleId))
    .limit(1);

  if (!ensemble) {
    throw new Error(`Ensemble ${ensembleId} not found`);
  }

  const placements = await db
    .select({
      musicianId: chairPlacements.musicianId,
      instrumentSection: chairPlacements.instrumentSection,
      chairNumber: chairPlacements.chairNumber,
      standNumber: chairPlacements.standNumber,
      standRole: chairPlacements.standRole,
      firstName: musicians.firstName,
      lastName: musicians.lastName,
    })
    .from(chairPlacements)
    .innerJoin(musicians, eq(chairPlacements.musicianId, musicians.id))
    .where(
      and(
        eq(chairPlacements.seasonCycleId, seasonCycleId),
        eq(chairPlacements.ensembleId, ensembleId)
      )
    );

  const manifestEntries: FolderManifestEntry[] = [];

  for (const row of placements) {
    const folderNumber = `${ensemble.code}-${row.instrumentSection.slice(0, 3)}-${String(row.chairNumber).padStart(2, '0')}`;
    const partLabel = derivePartLabel(row.instrumentSection, row.standRole, row.chairNumber);
    const r2Key = `manifests/${seasonCycleId}/${ensembleId}/${folderNumber}.json`;

    // TODO(roadmap): When ENABLE_BOWING_OVERLAY is live, look up principal-approved measure stamps
    // and bump bowingStampVersion before librarians stuff the physical folders.
    const bowingStampVersion = ENABLE_BOWING_OVERLAY ? 1 : 0;

    await db
      .insert(sheetMusicFolders)
      .values({
        seasonCycleId,
        ensembleId,
        folderNumber,
        instrumentSection: row.instrumentSection,
        partLabel,
        assignedMusicianId: row.musicianId,
        r2ManifestKey: r2Key,
        bowingStampVersion,
      })
      .onConflictDoUpdate({
        target: [sheetMusicFolders.seasonCycleId, sheetMusicFolders.ensembleId, sheetMusicFolders.folderNumber],
        set: {
          assignedMusicianId: row.musicianId,
          partLabel,
          r2ManifestKey: r2Key,
          bowingStampVersion,
        },
      });

    manifestEntries.push({
      folderNumber,
      instrumentSection: row.instrumentSection,
      partLabel,
      chairNumber: row.chairNumber,
      standNumber: row.standNumber,
      musicianName: `${row.lastName}, ${row.firstName}`,
      bowingStampVersion,
    });
  }

  const aggregateKey = `manifests/${seasonCycleId}/${ensembleId}/folder_manifest.json`;
  await r2.send(
    new PutObjectCommand({
      Bucket: process.env.R2_BUCKET_NAME ?? 'podiumslate-assets',
      Key: aggregateKey,
      Body: JSON.stringify({ ensembleId, seasonCycleId, entries: manifestEntries }, null, 2),
      ContentType: 'application/json',
    })
  );

  return { aggregateKey, count: manifestEntries.length, entries: manifestEntries };
}

export async function checkoutFolder(folderId: string) {
  const [updated] = await db
    .update(sheetMusicFolders)
    .set({ checkedOutAt: new Date(), returnedAt: null })
    .where(eq(sheetMusicFolders.id, folderId))
    .returning();
  return updated ?? null;
}
