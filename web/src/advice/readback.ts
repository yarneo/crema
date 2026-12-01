import type { Profile, ProfileStep } from '../domain/profile.ts';
import { translate as t } from '../ui/i18n.ts';

const ceiling = (step: ProfileStep): number | null =>
  step.pump === 'flow' && step.limiter && step.limiter.value > 0 ? step.limiter.value : null;

function limitText(limit: number | null): string {
  return limit === null ? t('No pressure ceiling') : `${limit} bar ${t('max')}`;
}

/** A pressure target, exit threshold, or a flow limiter on a pressure step is never a pressure ceiling. */
export function profileSummary(profile: Profile | undefined): string {
  const steps = profile?.steps ?? [];
  const pours = steps.filter(step => /\bpour(?:ing)?\b/i.test(step.name));
  const details = pours.map(step => `${step.name} · ${limitText(ceiling(step))}`);
  if (!pours.length) {
    details.push(t('No named Pour step'));
    for (const step of steps) {
      if (ceiling(step) !== null) details.push(`${step.name} · ${limitText(ceiling(step))}`);
    }
  }
  return [`${t('Profile')} · ${profile?.title || t('Not set')}`, ...details].join('  ·  ');
}

export function grinderInstruction(grinder: string | null | undefined): string {
  return grinder?.trim() ? `${t('Set grinder to')} ${grinder.trim()}` : t('Grinder setting not saved');
}

export function appliedSummary(profile: Profile | undefined, grinder: string | null | undefined): string {
  return [profileSummary(profile), grinderInstruction(grinder)].join('  ·  ');
}

/** Compare against the intended revision, even when two revisions share the same title. */
export function verifyProfile(expected: Profile | undefined, actual: Profile | undefined): void {
  if (actual?.title !== expected?.title) {
    throw new Error(`${t('Profile')} · ${t('Expected')} ${expected?.title ?? '—'} · ${t('Read back')} ${actual?.title ?? '—'}`);
  }
  for (const key of ['target_volume', 'target_weight', 'tank_temperature', 'target_volume_count_start'] as const) {
    if (expected?.[key] != null && expected[key] !== actual?.[key]) {
      throw new Error(`${t('Profile')} · ${key} · ${t('Expected')} ${expected[key]} · ${t('Read back')} ${actual?.[key] ?? '—'}`);
    }
  }
  const steps = expected?.steps ?? [];
  if (steps.length !== (actual?.steps?.length ?? 0)) throw new Error(t('Saved profile steps differ'));
  steps.forEach((step, index) => {
    const saved = actual!.steps![index]!;
    if (step.name !== saved.name || step.pump !== saved.pump) throw new Error(`${t('Saved profile steps differ')} · ${step.name}`);
    if (ceiling(step) !== ceiling(saved)) {
      throw new Error(`${step.name} · ${t('Expected')} ${limitText(ceiling(step))} · ${t('Read back')} ${limitText(ceiling(saved))}`);
    }
    // Decaid fills defaults for optional numbers. Compare every setpoint we supplied.
    for (const key of ['pressure', 'flow', 'temperature', 'seconds', 'volume', 'weight', 'sensor', 'transition'] as const) {
      if (step[key] != null && step[key] !== saved[key]) throw new Error(`${step.name} · ${key} · ${t('Read back')} ${saved[key] ?? '—'}`);
    }
    if (step.exit?.type !== saved.exit?.type || step.exit?.condition !== saved.exit?.condition ||
        step.exit?.value !== saved.exit?.value || (step.limiter?.value ?? 0) !== (saved.limiter?.value ?? 0) ||
        (step.limiter?.value && step.limiter.range !== saved.limiter?.range)) {
      throw new Error(`${t('Saved profile steps differ')} · ${step.name}`);
    }
  });
}

export function verifyGrinder(expected: string | null | undefined, actual: string | null | undefined): void {
  const wanted = expected?.trim() ?? '';
  const saved = actual?.trim() ?? '';
  if (wanted === saved || (wanted && saved && Number.isFinite(Number(wanted)) && Number(wanted) === Number(saved))) return;
  throw new Error(`${t('Grind setting')} · ${t('Expected')} ${wanted || '—'} · ${t('Read back')} ${saved || '—'}`);
}
