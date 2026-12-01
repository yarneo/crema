import type { ShotRecord } from '../store.ts';
import type { Gateway } from '../gateway/client.ts';
import type { WorkflowContextWire, WorkflowWire } from '../gateway/types.ts';
import { profileSummary, grinderInstruction, verifyGrinder, verifyProfile } from '../advice/readback.ts';
import { workflowToRecipe } from '../gateway/workflow.ts';
import { translate as t } from '../ui/i18n.ts';

const missingSetup = 'The original brew profile is unavailable for this shot.';

type ArchivedShot = { id: string; timestamp?: string; workflow?: WorkflowWire };

/** Old local IDs contain the instant Crema received the first espresso frame.
 * Only use a unique machine record from that instant, with matching coffee and profile. */
async function archivedWorkflow(gateway: Gateway, shot: ShotRecord): Promise<WorkflowWire | undefined> {
  if (!shot.id.startsWith('local-')) {
    const entry = await gateway.request<ArchivedShot>('/api/v1/shots/' + encodeURIComponent(shot.id));
    return entry.id === shot.id ? entry.workflow : undefined;
  }
  const start = Number(shot.id.slice(6));
  if (!Number.isSafeInteger(start) || !shot.bean.name || !shot.recipe.profileTitle) return;
  let candidate: WorkflowWire | undefined;
  const query = new URLSearchParams({ coffeeName: shot.bean.name, profileTitle: shot.recipe.profileTitle, limit: '100' });
  for (let offset = 0; ; offset += 100) {
    query.set('offset', String(offset));
    const page = await gateway.request<{items: ArchivedShot[]; total: number}>('/api/v1/shots?' + query);
    const matches = page.items.filter(row => {
      const w = row.workflow;
      return Math.abs(Date.parse(row.timestamp ?? '') - start) <= 1000 && w?.profile?.title === shot.recipe.profileTitle &&
        w?.context?.coffeeName === shot.bean.name && (w.context.coffeeRoaster ?? null) === shot.bean.roaster &&
        (!shot.bean.batchId || w.context.beanBatchId === shot.bean.batchId);
    });
    if (matches.length > 1 || (matches.length && candidate)) return;
    if (matches.length) candidate = matches[0]!.workflow;
    const oldest = Date.parse(page.items.at(-1)?.timestamp ?? '');
    if (oldest < start - 1000 || page.items.length < 100 || offset + 100 >= page.total) return candidate;
  }
}

export function recordedDial(shot: ShotRecord, recorded = shot.setupVerified === false ? undefined : shot.brewedContext): string | null {
  if (shot.correctedGrind != null) return String(shot.correctedGrind);
  const dial = recorded?.grinderSetting;
  if (shot.recipe.grind != null && shot.setupVerified !== false && Number.parseFloat(dial ?? '') !== shot.recipe.grind) {
    return String(shot.recipe.grind);
  }
  return dial ?? null;
}

export async function recordedSetup(gateway: Gateway, shot: ShotRecord) {
  let profile = shot.brewedProfile;
  let recorded = shot.brewedContext;
  if (!profile?.steps?.length || shot.setupVerified === false) {
    const archive = await archivedWorkflow(gateway, shot);
    if (!archive?.profile?.steps?.length ||
        (shot.bean.batchId && archive.context?.beanBatchId && shot.bean.batchId !== archive.context.beanBatchId)) {
      throw new Error(t(missingSetup));
    }
    if (shot.setupVerified !== false) {
      const archived = workflowToRecipe(archive);
      for (const key of ['profileTitle', 'doseG', 'targetYieldG', 'temperatureC'] as const) {
        if (shot.recipe[key] != null && shot.recipe[key] !== archived[key]) throw new Error(t(missingSetup));
      }
      if (shot.brewedSteps) verifyProfile({ title: shot.recipe.profileTitle ?? undefined, steps: shot.brewedSteps }, archive.profile);
    }
    profile = archive.profile;
    recorded = archive.context;
  }
  // A corrected dial belongs to the cup. Later Apply writes only appliedRecipe.
  const dial = recordedDial(shot, recorded);
  const context: WorkflowContextWire = {
    coffeeName: recorded?.coffeeName ?? shot.bean.name, coffeeRoaster: recorded?.coffeeRoaster ?? shot.bean.roaster,
    beanBatchId: recorded?.beanBatchId ?? shot.bean.batchId ?? null,
    targetDoseWeight: recorded ? recorded.targetDoseWeight ?? null : shot.recipe.doseG,
    targetYield: recorded ? recorded.targetYield ?? null : shot.recipe.targetYieldG,
    grinderSetting: dial ?? null, grinderModel: recorded?.grinderModel ?? shot.grinderModel ?? null,
    grinderId: recorded?.grinderId ?? null,
    ...(recorded?.finalBeverageType === undefined ? {} : { finalBeverageType: recorded.finalBeverageType })
  };
  return { profile, context };
}

export async function replayShot(gateway: Gateway, shot: ShotRecord): Promise<WorkflowWire> {
  const { profile, context } = await recordedSetup(gateway, shot);
  return restoreSetup(gateway, { profile, context });
}

export async function restoreSetup(gateway: Gateway, setup: Awaited<ReturnType<typeof recordedSetup>>): Promise<WorkflowWire> {
  const { profile, context } = setup;
  await gateway.updateWorkflow({ profile, context });
  const saved = await gateway.readWorkflow();
  verifyProfile(profile, saved.profile);
  for (const key of ['target_weight', 'target_volume', 'target_volume_count_start', 'tank_temperature'] as const) {
    if ((profile[key] ?? null) !== (saved.profile?.[key] ?? null)) {
      throw new Error(`${key} · ${t('Expected')} ${profile[key] ?? '—'} · ${t('Read back')} ${saved.profile?.[key] ?? '—'}`);
    }
  }
  verifyGrinder(context.grinderSetting, saved.context?.grinderSetting);
  for (const key of Object.keys(context) as (keyof WorkflowContextWire)[]) {
    if (key !== 'grinderSetting' && (context[key] ?? null) !== (saved.context?.[key] ?? null)) {
      throw new Error(`${key} · ${t('Expected')} ${context[key] ?? '—'} · ${t('Read back')} ${saved.context?.[key] ?? '—'}`);
    }
  }
  return saved;
}

export function replaySummary(workflow: WorkflowWire) {
  const recipe = workflowToRecipe(workflow);
  const target = recipe.targetYieldG ?? workflow.profile?.target_weight;
  return {
    dial: [grinderInstruction(workflow.context?.grinderSetting),
      workflow.context?.grinderSetting ? workflow.context.grinderModel : null].filter(Boolean).join(' · '),
    profile: profileSummary(workflow.profile),
    recipe: [recipe.doseG == null ? '' : `${t('Dose')} ${recipe.doseG} g`,
      target == null ? '' : `${t('Target yield')} ${target} g`,
      recipe.temperatureC == null ? '' : `${recipe.temperatureC} °C`].filter(Boolean).join('  ·  ')
  };
}
