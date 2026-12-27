import { Worker, Job } from 'bullmq';
import { spawn } from 'node:child_process';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { PutObjectCommand, S3Client } from '@aws-sdk/client-s3';

export interface EngraverJobPayload {
  jobType: 'audition_judge_binder' | 'stand_folder_labels' | 'concert_program';
  organizationId: string;
  seasonCycleId: string;
  ensembleId: string;
  title: string;
  excerpts?: Array<{ instrument: string; measureRange: string; imagePath: string }>;
  labels?: Array<{ folderNumber: string; musicianName: string; standNumber: number }>;
}

const MAX_EXCERPTS_PER_BINDER_CHUNK = 24;

const r2 = new S3Client({
  region: 'auto',
  endpoint: process.env.R2_ENDPOINT,
  credentials: {
    accessKeyId: process.env.R2_ACCESS_KEY_ID ?? '',
    secretAccessKey: process.env.R2_SECRET_ACCESS_KEY ?? '',
  },
});

function buildTypstSource(payload: EngraverJobPayload, chunkIndex = 0): string {
  const header = `#set page(paper: "us-letter", margin: 0.75in)
#set text(font: "Liberation Sans", size: 10pt)
= ${payload.title} ${chunkIndex > 0 ? `(Part ${chunkIndex + 1})` : ''}
`;

  if (payload.jobType === 'stand_folder_labels' && payload.labels) {
    const rows = payload.labels
      .map((l) => `#box(stroke: 0.5pt, inset: 8pt)[*${l.folderNumber}* \ Stand ${l.standNumber} --- ${l.musicianName}]`)
      .join('\n#v(6pt)\n');
    return `${header}\n${rows}`;
  }

  const excerptBlocks = (payload.excerpts ?? [])
    .map(
      (ex) =>
        `== ${ex.instrument} (${ex.measureRange})\n#image("${ex.imagePath}", width: 100%)\n#pagebreak(weak: true)`
    )
    .join('\n');

  return `${header}\n${excerptBlocks}`;
}

async function runTypstCli(typFile: string, pdfFile: string): Promise<void> {
  await new Promise<void>((resolve, reject) => {
    const proc = spawn('typst', ['compile', '--jobs', '1', typFile, pdfFile], {
      env: {
        ...process.env,
        TYPST_FONT_PATHS: process.env.TYPST_FONT_PATHS ?? '/usr/share/fonts',
      },
    });

    let stderr = '';
    proc.stderr.on('data', (chunk) => {
      stderr += chunk.toString();
    });

    proc.on('close', (code) => {
      if (code === 0) { 
        resolve();
      } else {
        reject(new Error(`typst compile exited with code ${code}: ${stderr}`));
      }
    });
  });
}

export async function processEngraverJob(job: Job<EngraverJobPayload>) {
  const workDir = await fs.mkdtemp(path.join(os.tmpdir(), `podiumslate-${job.id}-`));
  const uploadedKeys: string[] = [];

  try {
    const excerpts = job.data.excerpts ?? [];
    // Workaround for container OOMs when full-orchestra judge binders embed 40+ high-res score excerpts:
    // Chunk into batches of 24 and force --jobs 1 so Typst doesn't spike RSS past container limits.
    const chunks: EngraverJobPayload[] = [];
    if (job.data.jobType === 'audition_judge_binder' && excerpts.length > MAX_EXCERPTS_PER_BINDER_CHUNK) {
      console.warn(`[typst_engraver] Chunking large binder (${excerpts.length} excerpts) to avoid OOM`);
      for (let i = 0; i < excerpts.length; i += MAX_EXCERPTS_PER_BINDER_CHUNK) {
        chunks.push({ ...job.data, excerpts: excerpts.slice(i, i + MAX_EXCERPTS_PER_BINDER_CHUNK) });
      }
    } else {
      chunks.push(job.data);
    }

    for (let i = 0; i < chunks.length; i++) {
      const typPath = path.join(workDir, `doc-${i}.typ`);
      const pdfPath = path.join(workDir, `doc-${i}.pdf`);
      await fs.writeFile(typPath, buildTypstSource(chunks[i], i), 'utf8');
      await runTypstCli(typPath, pdfPath);

      const pdfBytes = await fs.readFile(pdfPath);
      const r2Key = `engraved/${job.data.organizationId}/${job.data.seasonCycleId}/${job.data.jobType}-${job.id}-p${i + 1}.pdf`;

      await r2.send(
        new PutObjectCommand({
          Bucket: process.env.R2_BUCKET_NAME ?? 'podiumslate-assets',
          Key: r2Key,
          Body: pdfBytes,
          ContentType: 'application/pdf',
        })
      );
      uploadedKeys.push(r2Key);
    }

    return { uploadedKeys };
  } finally {
    await fs.rm(workDir, { recursive: true, force: true });
  }
}

export const typstWorker = new Worker<EngraverJobPayload>('typst_engraver', processEngraverJob, {
  connection: { url: process.env.REDIS_URL ?? 'redis://localhost:6379' },
  concurrency: 2,
});
