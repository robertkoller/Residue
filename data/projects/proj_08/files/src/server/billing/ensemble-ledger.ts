import { and, eq } from 'drizzle-orm';
import { db } from '@/db';
import { ensembleBillingEvents, ensembles, organizations, seasonCycles } from '@/db/schema';

export interface SeasonInvoiceBreakdown {
  organizationId: string;
  seasonCycleId: string;
  activeEnsembleCount: number;
  annualSaasSubtotalCents: number;
  auditionSeasonSubtotalCents: number;
  totalCents: number;
  lineItems: Array<{
    ensembleId: string;
    ensembleName: string;
    chargeKind: 'ANNUAL_ENSEMBLE_SAAS' | 'AUDITION_SEASON_FEE';
    amountCents: number;
  }>;
}

// Youth orchestra roster counts swing 20-30% between fall and spring semesters,
// so we bill strictly per active ensemble per season rather than per enrolled student.
export async function calculateSeasonInvoice(
  organizationId: string,
  seasonCycleId: string
): Promise<SeasonInvoiceBreakdown> {
  const [org] = await db
    .select()
    .from(organizations)
    .where(eq(organizations.id, organizationId))
    .limit(1);

  if (!org) throw new Error(`Organization ${organizationId} not found`);

  const [season] = await db
    .select()
    .from(seasonCycles)
    .where(and(eq(seasonCycles.id, seasonCycleId), eq(seasonCycles.organizationId, organizationId)))
    .limit(1);

  if (!season) throw new Error(`Season cycle ${seasonCycleId} not found`);

  const activeEnsembles = await db
    .select()
    .from(ensembles)
    .where(and(eq(ensembles.organizationId, organizationId), eq(ensembles.isActive, true)));

  const lineItems: SeasonInvoiceBreakdown['lineItems'] = [];
  let annualSaasSubtotalCents = 0;
  let auditionSeasonSubtotalCents = 0;

  for (const ens of activeEnsembles) {
    lineItems.push({
      ensembleId: ens.id,
      ensembleName: ens.name,
      chargeKind: 'ANNUAL_ENSEMBLE_SAAS',
      amountCents: org.annualPerEnsembleCents,
    });
    annualSaasSubtotalCents += org.annualPerEnsembleCents;

    if (season.runsPlacementAuditions) {
      lineItems.push({
        ensembleId: ens.id,
        ensembleName: ens.name,
        chargeKind: 'AUDITION_SEASON_FEE',
        amountCents: season.auditionSeasonFeeCents,
      });
      auditionSeasonSubtotalCents += season.auditionSeasonFeeCents;
    }
  }

  return {
    organizationId,
    seasonCycleId,
    activeEnsembleCount: activeEnsembles.length,
    annualSaasSubtotalCents,
    auditionSeasonSubtotalCents,
    totalCents: annualSaasSubtotalCents + auditionSeasonSubtotalCents,
    lineItems,
  };
}

export async function commitSeasonBillingLedger(organizationId: string, seasonCycleId: string) {
  const breakdown = await calculateSeasonInvoice(organizationId, seasonCycleId);

  if (breakdown.lineItems.length === 0) {
    return { committedCount: 0, totalCents: 0 };
  }

  await db.insert(ensembleBillingEvents).values(
    breakdown.lineItems.map((item) => ({
      organizationId,
      seasonCycleId,
      ensembleId: item.ensembleId,
      chargeKind: item.chargeKind,
      amountCents: item.amountCents,
    }))
  );

  return {
    committedCount: breakdown.lineItems.length,
    totalCents: breakdown.totalCents,
  };
}
