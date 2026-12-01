import { recordedDial } from './replay.ts';
import type { ShotCurves } from '../advice/curves.ts';
import type { TasteGoal } from './rating.ts';
import type { ShotRecord } from '../store.ts';
import type { ProfileStep } from './profile.ts';

export const outcomes = { better: 'Better', same: 'About the same', worse: 'Worse', skip: 'Skip' } as const;
export type GoalFit = 'low' | 'right' | 'high';
export type Outcome = keyof typeof outcomes | GoalFit;
export function isGoalFit(value: unknown): value is GoalFit {
  return value === 'low' || value === 'right' || value === 'high';
}
export interface ShotChange { label: string; step?: string; from: string; to: string }
export interface ShotComparison { previousId: string; changes: ShotChange[]; goal?: TasteGoal; settled?: boolean }

const goalQuestions = {
  sweetness: ['How was the sweetness for you?', 'Not sweet enough', 'Too sweet'],
  body: ['How was the body for you?', 'Too light', 'Too full'],
  brightness: ['How was the brightness for you?', 'Not bright enough', 'Too bright'],
  bitterness: ['How was the bitterness for you?', 'Too little bitterness', 'Too bitter']
} satisfies Record<TasteGoal, [string, string, string]>;

export function comparisonQuestion(goal?: TasteGoal): { title: string; choices: Partial<Record<Outcome, string>> } {
  if (!goal || !Object.hasOwn(goalQuestions, goal)) return { title: 'Did that change help?', choices: outcomes };
  const [title, low, high] = goalQuestions[goal];
  return { title, choices: { low, right: 'Just right', high, skip: 'Skip' } };
}

export function changeText(change: ShotChange, translate = (s: string) => s): string {
  const label = translate(change.label) + (change.step ? ' (' + change.step + ')' : '');
  return [label, change.from === 'Off' ? translate('Off') : change.from, '→', change.to === 'Off' ? translate('Off') : change.to].filter(Boolean).join(' ');
}

export function sameCoffee(a: ShotRecord['bean'], b: ShotRecord['bean']): boolean {
  if (a.beanId && b.beanId) {
    if (a.beanId !== b.beanId) return false;
  } else if (a.name?.trim() && b.name?.trim()) {
    if (a.name !== b.name || a.roaster !== b.roaster) return false;
  } else if (!a.batchId || !b.batchId) return false;
  if (a.batchId && b.batchId) return a.batchId === b.batchId;
  if (a.roastDate || b.roastDate) return !!a.roastDate && a.roastDate === b.roastDate;
  return !a.batchId && !b.batchId;
}

function stepValues(s: ProfileStep): Record<string, string | number | null | undefined> {
  return {
    'Pump': s.pump,
    'Pressure target': s.pump === 'pressure' ? s.pressure : null,
    'Flow target': s.pump === 'flow' ? s.flow : null,
    'Pressure ceiling': s.pump === 'flow' ? s.limiter?.value || 'Off' : null,
    'Flow limit': s.pump === 'pressure' ? s.limiter?.value || 'Off' : null,
    'Limit range': s.limiter?.value ? s.limiter.range : null,
    'Step temperature': s.temperature, 'Step duration': s.seconds,
    'Stop weight': s.weight ?? 0, 'Stop volume': s.volume ?? 0, 'Transition': s.transition,
    'Sensor': s.sensor, 'Step exit': s.exit ? `${s.exit.type} ${s.exit.condition} ${s.exit.value}` : 'Off'
  };
}

const units: Record<string, string> = { 'Pressure ceiling': ' bar', 'Pressure target': ' bar', 'Flow limit': ' mL/s',
  'Flow target': ' mL/s', 'Step temperature': ' °C', 'Step duration': ' s', 'Stop weight': ' g', 'Stop volume': ' mL' };

/** Keep history intact. A verdict about a skipped baseline is not evidence about another cup. */
export function dialInShots(shots: readonly ShotRecord[]): ShotRecord[] {
  const excluded = shots.filter(r => r.skipDialIn);
  if (!excluded.length) return [...shots];
  const skipped = new Set(excluded.map(r => r.id));
  const included = shots.filter(r => !r.skipDialIn).map(r =>
    r.rating.comparison && skipped.has(r.rating.comparison.previousId)
      ? { ...r, rating: { ...r.rating, comparison: undefined }, bagGoalFit: undefined } : r);
  return included.map(r => {
    if (!r.bagGoalFit || !excluded.some(s => s.at < r.at && sameCoffee(r.bean, s.bean))) return r;
    // The cached fit may have come from a now-skipped cup. Recover the last
    // explicit verdict for this goal without rewriting the original history.
    const prior = included.filter(s => s.at < r.at && sameCoffee(r.bean, s.bean) &&
      s.rating.comparison?.goal === r.bagTasteGoal && isGoalFit(s.rating.comparison?.outcome))
      .sort((a, b) => b.at - a.at)[0];
    const fit = prior?.rating.comparison?.outcome;
    return { ...r, bagGoalFit: isGoalFit(fit) ? fit : undefined };
  });
}

export function compareShot(current: ShotRecord, history: readonly ShotRecord[]): ShotComparison | null {
  if (current.skipDialIn || current.setupVerified === false) return null;
  const previous = history.reduce<ShotRecord | null>((latest, r) =>
    !r.skipDialIn && r.id !== current.id && r.at < current.at && (!latest || latest.at < r.at) && sameCoffee(current.bean, r.bean)
      ? r : latest, null);
  if (!previous || previous.setupVerified === false) return null;
  const changes = recordedChanges(previous, current, true);
  const goal = current.bagTasteGoal ?? previous.rating.tasteGoal ?? previous.bagTasteGoal;
  const settled = !!goal && current.bagGoalFit === 'right';
  return changes.length || settled
    ? { previousId: previous.id, changes, ...(goal ? { goal } : {}), ...(settled ? { settled } : {}) }
    : null;
}

function recordedChanges(previous: ShotRecord, current: ShotRecord, acrossProfiles = false): ShotChange[] {
  const changes: ShotChange[] = [];
  function add(label: string, a: string | number | null | undefined, b: typeof a, unit = '', step?: string) {
    if (a == null || b == null || a === '' || b === '' || a === b) return;
    const display = (value: string | number) => typeof value === 'number' ? String(value) + unit : value;
    changes.push({ label, from: display(a), to: display(b), step });
  }
  const a = previous.recipe, b = current.recipe;
  const oldGrinder = previous.grinderModel ?? previous.brewedContext?.grinderModel;
  const newGrinder = current.grinderModel ?? current.brewedContext?.grinderModel;
  if (oldGrinder && newGrinder && oldGrinder !== newGrinder) {
    add('Grinder', oldGrinder, newGrinder);
  } else {
    const from = recordedDial(previous), to = recordedDial(current);
    if (Number(from) !== Number(to) || !Number.isFinite(Number(from))) add('Grind', from, to);
  }
  add('Dose', a.doseG, b.doseG, ' g');
  add('Target yield', a.targetYieldG, b.targetYieldG, ' g');
  add('Temperature', a.temperatureC, b.temperatureC, ' °C');
  add('Profile', a.profileTitle, b.profileTitle);
  const old = previous.brewedProfile?.steps ?? previous.brewedSteps, steps = current.brewedProfile?.steps ?? current.brewedSteps;
  if (old && steps) {
    if (acrossProfiles || a.profileTitle === b.profileTitle) {
      const names = (list: ProfileStep[]) => list.map(s => s.name).join(' / ') || '—';
      add('Profile steps', names(old), names(steps));
    }
    const remaining = [...old];
    steps.forEach(step => {
      const i = remaining.findIndex(s => s.name === step.name);
      if (i < 0) return;
      const prior = remaining.splice(i, 1)[0];
      if (!prior) return;
      const before = stepValues(prior), after = stepValues(step);
      for (const key of Object.keys(after)) {
        if (!acrossProfiles && a.profileTitle !== b.profileTitle && key !== 'Pressure ceiling') continue;
        add(key, before[key], after[key], units[key], step.name);
      }
    });
  }
  return changes;
}

/** Explicit baseline: the user may keep a shot older or newer than the open one. */
export function bestShotChanges(best: ShotRecord, current: ShotRecord): ShotChange[] {
  const verified = best.setupVerified !== false && current.setupVerified !== false;
  const changes = verified ? recordedChanges(best, current, true) : [];
  if (!verified && best.grinderModel === current.grinderModel) {
    const from = recordedDial(best), to = recordedDial(current);
    if (from && to && from !== to && Number(from) !== Number(to)) changes.push({label: 'Grind', from, to});
  }
  function measured(label: string, a: number | null | undefined, b: typeof a, unit: string) {
    if (a == null || b == null || !Number.isFinite(a) || !Number.isFinite(b)) return;
    const from = Number(a.toFixed(1)), to = Number(b.toFixed(1));
    if (from !== to) changes.push({label, from: from + unit, to: to + unit});
  }
  measured('Shot time', best.curves?.elapsedS?.at(-1), current.curves?.elapsedS?.at(-1), ' s');
  measured('In cup', best.finalYieldG, current.finalYieldG, ' g');
  return changes;
}

/** A dashed trace needs a matching recorded series on the same axes. */
export function bestOverlay(best: ShotCurves | null, current: ShotCurves | null): ShotCurves | null {
  if (!best || !current || !Array.isArray(best.elapsedS) || !Array.isArray(current.elapsedS) ||
      best.elapsedS.length < 2 || current.elapsedS.length < 2 ||
      !best.elapsedS.every(Number.isFinite) || !current.elapsedS.every(Number.isFinite)) return null;
  const overlay: ShotCurves = { elapsedS: best.elapsedS, pressureBar: [], flowMlS: [] };
  let any = false;
  for (const key of ['pressureBar', 'flowMlS', 'weightFlow', 'weightG', 'temperatureC'] as const) {
    const a = best[key], b = current[key];
    if (a && b && a.length >= 2 && b.length >= 2 && a.every(Number.isFinite) && b.every(Number.isFinite)) {
      overlay[key] = a;
      any = true;
    }
  }
  return any ? overlay : null;
}
