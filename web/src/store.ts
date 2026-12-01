/**
 * Crema's own records: what each shot tasted like, and what the advisor said.
 *
 * These live in Decaid's key-value store rather than browser storage, so they
 * follow the user between the tablet and a laptop and survive a reinstall of
 * the skin. The API key deliberately does not — see `settings.ts`.
 *
 * The store is keyed per shot. Reading the whole namespace back on every load
 * would not scale, so an index document holds the ordered list of shot ids we
 * know about and the records are fetched for the bean being looked at.
 */

import type { BagLocks } from './advice/bag-locks.ts';
import { dialInShots, isGoalFit, type GoalFit, sameCoffee } from './domain/shot-comparison.ts';
import { GatewayError, type Gateway } from './gateway/client.ts';
import { EMPTY_RATING, isRated, type Rating, type TasteGoal } from './domain/rating.ts';
import type { WorkflowWire, WorkflowContextWire } from './gateway/types.ts';
import type { Profile } from './domain/profile.ts';
import type { Recipe } from './domain/recipe.ts';
import type { Advice } from './advice/schema.ts';
import type { ShotCurves } from './advice/curves.ts';

const NAMESPACE = 'crema';
const INDEX_KEY = 'shot-index';
const SETTINGS_KEY = 'settings-mirror';
const RETAINED_HISTORY = 100;

export interface ShotRecord {
  /** Decaid's shot id, or a local id when the shot was never persisted. */
  id: string;
  at: number;
  bean: {
    beanId?: string | null;
    name: string | null;
    roaster: string | null;
    /** The specific bag matters: two roasts of one coffee are not one dial-in. */
    batchId?: string | null;
    roastDate?: string | null;
    roastLevel?: string | null;
  };
  recipe: Recipe;
  rating: Rating;
  firstForBag?: boolean;
  skipDialIn?: boolean;
  /** Inherited from an earlier shot. This alone does not count as rating this cup. */
  bagTasteGoal?: TasteGoal;
  bagGoalFit?: GoalFit;
  /** The barista deliberately postponed this rating; do not reopen it at boot. */
  deferred?: boolean;
  finalYieldG: number | null;
  /**
   * The shot's curves, downsampled. Stored because a tablet that sleeps or a
   * reloaded page must still be able to rate the shot and ask for advice on
   * it — without these, a reload silently loses the cup in front of you.
   */
  curves: ShotCurves | null;
  /** What the advisor said, kept so the attempt log can be rebuilt. */
  advice: { summary: string; diagnosis: string; full?: Advice } | null;
  /** Which fields we actually applied afterwards, for honest attribution. */
  applied: string[];
  /** Profile steps recorded at brew time, including revisions with the same title. */
  setupVerified?: boolean;
  grinderModel?: string | null;
  brewedSteps?: Profile['steps'];
  brewedProfile?: Profile;
  brewedContext?: WorkflowContextWire;
  correctedGrind?: number;
  /** The next-shot setup after Apply; kept separate from what this shot used. */
  appliedRecipe?: Recipe;
  appliedProfileId?: string;
  appliedProfile?: Profile;
}

export interface ShotIndex {
  ids: string[];
}

export interface DailyRecipe {
  shotId: string;
  setup: Awaited<ReturnType<typeof import('./domain/replay.ts').recordedSetup>>;
}

export interface BeanDialIn {
  batchId?: string | null;
  recipe: Recipe;
  profileId?: string;
  profile?: Profile;
}

/**
 * The settings worth surviving a reinstall.
 *
 * Settings live in `localStorage`, which is scoped to the origin Decaid serves
 * the skin from — and reinstalling the skin wipes it, taking the grinder and
 * the provider address with it. A shot survives that because it lives here, in
 * Decaid's own store, so the parts of the setup that are not secret are
 * mirrored here too.
 *
 * The API key is deliberately not among them. It stays on the device, in
 * browser storage, and is never written to the gateway — the same rule as
 * before. Losing a key on reinstall is a re-paste; losing it to the wrong
 * place is not recoverable.
 */
export interface SettingsMirror {
  provider: string;
  model: string;
  baseUrl: string;
  grinderName: string;
  grinderRange: string;
  dial?: import('./domain/grind.ts').GrinderDial;
  theme: string;
}

export class Store {
  private readonly gateway: Gateway;

  constructor(gateway: Gateway) {
    this.gateway = gateway;
  }

  private key(key: string): string {
    return `/api/v1/store/${NAMESPACE}/${encodeURIComponent(key)}`;
  }

  /**
   * A missing key is a 404, which is a normal empty state rather than a
   * failure, so it comes back as null instead of throwing.
   */
  private async get<T>(key: string): Promise<T | null> {
    try {
      return await this.gateway.request<T>(this.key(key));
    } catch {
      return null;
    }
  }

  private async set(key: string, value: unknown): Promise<boolean> {
    try {
      await this.gateway.request(this.key(key), {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(value)
      });
      return true;
    } catch {
      return false;
    }
  }

  async dailyRecipe(batch?: string | null): Promise<DailyRecipe | null> {
    if (!batch) return null;
    try {
      const { recipe } = await this.gateway.request<{recipe: DailyRecipe | null}>(this.key('daily-' + batch), {cache: 'no-store'});
      if (recipe !== null && (!recipe?.shotId || !recipe.setup?.profile?.steps?.length || recipe.setup.context?.beanBatchId !== batch))
        throw new Error('Could not read the daily recipe for this bag.');
      return recipe;
    } catch (err) {
      if (err instanceof GatewayError && err.status === 404) return null;
      throw err;
    }
  }

  async saveDailyRecipe(batch: string, recipe: DailyRecipe | null): Promise<void> {
    if (!await this.set('daily-' + batch, {recipe})) throw new Error('Could not save the daily recipe.');
    const saved = await this.dailyRecipe(batch);
    if ((saved?.shotId ?? null) !== (recipe?.shotId ?? null)) throw new Error('Could not verify the daily recipe.');
  }

  async readBagLocks(batch?: string | null): Promise<BagLocks> {
    if (!batch) return {};
    const locks: BagLocks = {};
    await Promise.all((['doseG', 'grind'] as const).map(async field => {
      try {
        const saved = await this.gateway.request<{value: number | null}>(this.key('fixed-' + field + '-' + batch), {cache: 'no-store'});
        if (saved.value === null) return;
        if (!Number.isFinite(saved.value) || saved.value <= 0) throw new Error('Invalid fixed setting for this bag.');
        locks[field] = saved.value;
      } catch (err) {
        if (!(err instanceof GatewayError && err.status === 404)) throw err;
      }
    }));
    return locks;
  }

  async setBagLock(batch: string, field: 'doseG' | 'grind', value: number | null): Promise<void> {
    if (!await this.set('fixed-' + field + '-' + batch, { value })) throw new Error('Could not save the fixed setting.');
  }

  async readIndex(): Promise<string[]> {
    const index = await this.get<ShotIndex>(INDEX_KEY);
    return Array.isArray(index?.ids) ? index!.ids : [];
  }

  async readShot(id: string): Promise<ShotRecord | null> {
    return this.get<ShotRecord>(`shot-${id}`);
  }

  /** Newest first, capped so a long history does not stall the screen. */
  async readRecent(limit = RETAINED_HISTORY): Promise<ShotRecord[]> {
    const ids = (await this.readIndex()).slice(-limit).reverse();
    const records = await Promise.all(ids.map((id) => this.readShot(id)));
    return records.filter((r): r is ShotRecord => r !== null);
  }

  /** Also check records outside the recent dashboard when a bag is revisited. */
  async identifyBag(record: ShotRecord, recent: readonly ShotRecord[]): Promise<ShotRecord | null> {
    if (!record.bean.name?.trim() && !record.bean.beanId && !record.bean.batchId) {
      record.firstForBag = false;
      return null;
    }
    const matches = (r: ShotRecord) => !r.skipDialIn && r.id !== record.id && r.at < record.at && sameCoffee(record.bean, r.bean);
    let previous = dialInShots(recent).find(matches);
    if (!previous) {
      const known = new Set([record.id, ...recent.map(r => r.id)]);
      const older = (await this.readIndex()).filter(id => !known.has(id)).reverse();
      for (let i = 0; !previous && i < older.length; i += 16) {
        const batch = await Promise.all(older.slice(i, i + 16).map(id => this.readShot(id)));
        previous = batch.find((r): r is ShotRecord => r !== null && matches(r));
      }
    }
    record.firstForBag = !previous;
    record.bagGoalFit = undefined;
    record.bagTasteGoal = previous?.rating.tasteGoal ?? previous?.bagTasteGoal;
    if (previous && record.bagTasteGoal) {
      const last = previous.rating.comparison;
      record.bagGoalFit = last?.goal === record.bagTasteGoal && isGoalFit(last.outcome)
        ? last.outcome : previous.bagGoalFit;
    }
    return previous ?? null;
  }

  /** Load older bag history only when its recap is opened. */
  async bagHistory(batchId: string, recent: readonly ShotRecord[]): Promise<ShotRecord[]> {
    const cached = new Map(recent.map(record => [record.id, record]));
    const ids = await this.readIndex();
    const bag: ShotRecord[] = [];
    for (let i = 0; i < ids.length; i += 16) {
      const page = await Promise.all(ids.slice(i, i + 16).map(id => cached.get(id) ?? this.readShot(id)));
      for (const record of page) if (record?.bean.batchId === batchId) bag.push(record);
    }
    return bag.sort((a, b) => b.at - a.at);
  }

  /** A temporary gateway failure must not make an existing bag look unused. */
  async hasShotForBag(batch: string, recent: readonly ShotRecord[]): Promise<boolean> {
    if (recent.some(r => r.bean.batchId === batch)) return true;
    const missingIsEmpty = async <T>(key: string) => {
      try { return await this.gateway.request<T>(this.key(key)); }
      catch (err) { if (err instanceof GatewayError && err.status === 404) return null; throw err; }
    };
    const known = new Set(recent.map(r => r.id));
    const index = await missingIsEmpty<ShotIndex>(INDEX_KEY);
    const ids = (index?.ids ?? []).filter(id => !known.has(id)).reverse();
    for (let i = 0; i < ids.length; i += 16) {
      const page = await Promise.all(ids.slice(i, i + 16).map(id => missingIsEmpty<ShotRecord>(`shot-${id}`)));
      if (page.some(r => r?.bean.batchId === batch)) return true;
    }
    return false;
  }

  readBagStart(batch: string) {
    return this.get<{ source: string | null; setup: Pick<WorkflowWire, 'profile' | 'context'> }>(`bag-start-${batch}`);
  }

  saveBagStart(batch: string, source: string | null, workflow: WorkflowWire) {
    return this.set(`bag-start-${batch}`, { source, setup: { profile: workflow.profile, context: workflow.context } });
  }

  async bestShot(batchId: string): Promise<ShotRecord | null> {
    const choice = await this.get<{ id: string }>(`best-shot-${batchId}`);
    const shot = choice?.id ? await this.readShot(choice.id) : null;
    return shot?.bean.batchId === batchId ? shot : null;
  }

  async keepBestShot(shot: ShotRecord): Promise<boolean> {
    const bag = shot.bean.batchId;
    if (!bag || !await this.set(`best-shot-${bag}`, { id: shot.id })) return false;
    return (await this.bestShot(bag))?.id === shot.id;
  }

  readBeanDialIn(beanId: string): Promise<BeanDialIn | null> {
    return this.get<BeanDialIn>(`bean-dial-in-${beanId}`);
  }

  saveBeanDialIn(beanId: string, preset: BeanDialIn): Promise<boolean> {
    return this.set(`bean-dial-in-${beanId}`, preset);
  }

  async deleteBeanDialIn(beanId: string): Promise<void> {
    try {
      await this.gateway.request(this.key(`bean-dial-in-${beanId}`), { method: 'DELETE' });
    } catch {
      // A missing preset is already the desired result.
    }
  }

  readSettingsMirror(): Promise<SettingsMirror | null> {
    return this.get<SettingsMirror>(SETTINGS_KEY);
  }

  saveSettingsMirror(mirror: SettingsMirror): Promise<boolean> {
    return this.set(SETTINGS_KEY, mirror);
  }

  /**
   * Write a shot and make sure it is in the index.
   *
   * The index is rewritten rather than appended blindly, so re-saving a shot
   * that is already known does not duplicate it.
   */
  async saveShot(record: ShotRecord): Promise<boolean> {
    const ok = await this.set(`shot-${record.id}`, record);
    if (!ok) return false;

    const ids = await this.readIndex();
    if (!ids.includes(record.id)) {
      return this.set(INDEX_KEY, { ids: [...ids, record.id] });
    }
    return true;
  }

  async deleteShot(id: string): Promise<boolean> {
    try {
      await this.gateway.request(this.key(`shot-${id}`), { method: 'DELETE' });
      const ids = await this.readIndex();
      await this.set(INDEX_KEY, { ids: ids.filter((candidate) => candidate !== id) });
      return true;
    } catch {
      return false;
    }
  }
}

/** A blank record for a shot that has just finished. */
export function newShotRecord(
  id: string,
  recipe: Recipe,
  bean: ShotRecord['bean'],
  finalYieldG: number | null,
  curves: ShotRecord['curves'],
  at = Date.now()
): ShotRecord {
  return {
    id,
    at,
    bean,
    recipe,
    rating: { ...EMPTY_RATING },
    finalYieldG,
    curves,
    advice: null,
    applied: []
  };
}

/**
 * Whether a record carries usable curves.
 *
 * Records written by an earlier version have no `curves` key at all, so this
 * cannot be a `!== null` check: `undefined !== null` is true, which let a
 * curveless record through and crashed the brew screen. Anything read back out
 * of the store is data from a past version of ourselves and gets validated
 * like any other untrusted input.
 */
export function hasCurves(record: ShotRecord): boolean {
  const curves = record.curves;
  return (
    curves !== null &&
    curves !== undefined &&
    Array.isArray(curves.elapsedS) &&
    Array.isArray(curves.pressureBar) &&
    Array.isArray(curves.flowMlS) &&
    curves.elapsedS.length >= 2
  );
}

/** True when a stored shot still needs rating — the one to reopen on boot. */
const PENDING_RATING_MAX_AGE_MS = 30 * 60 * 1000;

export function needsRating(record: ShotRecord, now = Date.now()): boolean {
  const age = now - record.at;
  return (
    !record.skipDialIn && record.deferred !== true &&
    (!record.rating || !isRated(record.rating)) &&
    age >= 0 &&
    age <= PENDING_RATING_MAX_AGE_MS &&
    hasCurves(record)
  );
}
