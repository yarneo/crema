import type { Advice } from './schema.ts';
import { translate as t } from '../ui/i18n.ts';

export type BagLocks = { doseG?: number; grind?: number };

export function fixedSettings(locks: BagLocks): string {
  return [locks.doseG === undefined ? '' : t('Dose') + ' ' + locks.doseG + ' g',
    locks.grind === undefined ? '' : t('Grind') + ' ' + locks.grind].filter(Boolean).join(' · ');
}

export function lockPrompt(locks?: BagLocks): string {
  if (!locks || !Object.keys(locks).length) return '';
  const values = [locks.doseG === undefined ? '' : 'dose ' + locks.doseG + ' g',
    locks.grind === undefined ? '' : 'grind ' + locks.grind].filter(Boolean);
  return 'Fixed for this bag: ' + values.join(', ') + '. Keep these exact settings in all actions and explanations, including on a profile change. Adjust other settings when useful.';
}

export function respectLocks(advice: Advice, locks: BagLocks): Advice {
  if (!Object.keys(locks).length) return advice;
  const actions = { ...advice.actions };
  const reason = t('Fixed for this bag');
  const conflict = (locks.doseG !== undefined && actions.doseG.value != null && actions.doseG.value !== locks.doseG) ||
    (locks.grind !== undefined && actions.grind.target != null && actions.grind.target !== locks.grind);
  if (locks.doseG !== undefined) actions.doseG = { value: locks.doseG, reason };
  if (locks.grind !== undefined) actions.grind = { target: locks.grind, delta: null, reason };
  if (!conflict) return { ...advice, actions };
  const summary = [reason + ' · ' + fixedSettings(locks),
    advice.profile.switchTo ?? advice.profile.createdProfile?.title,
    locks.grind === undefined && actions.grind.target != null ? t('Set grinder to') + ' ' + actions.grind.target : '',
    locks.doseG === undefined && actions.doseG.value != null ? t('Dose') + ' ' + actions.doseG.value + ' g' : '',
    actions.targetYieldG.value == null ? '' : t('Target yield') + ' ' + actions.targetYieldG.value + ' g',
    actions.temperatureC.value == null ? '' : actions.temperatureC.value + ' °C'].filter(Boolean).join(' · ');
  return { ...advice, actions, screenSummary: summary, diagnosis: t('The fixed settings are kept for this bag.') };
}
