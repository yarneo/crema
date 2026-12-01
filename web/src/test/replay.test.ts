import test from 'node:test';
import assert from 'node:assert/strict';
import { recordedDial, recordedSetup, replayShot, replaySummary } from '../domain/replay.ts';
import { Gateway } from '../gateway/client.ts';
import type { WorkflowWire } from '../gateway/types.ts';
import { workflowToRecipe } from '../gateway/workflow.ts';
import { newShotRecord, Store } from '../store.ts';

const at = 1_800_000_000_000;
const brewed: WorkflowWire = {
  profile: { title: 'Morning flow', target_weight: 36, target_volume: 80, steps: [{
    name: 'Pour', pump: 'flow', transition: 'smooth', sensor: 'coffee', temperature: 93, seconds: 32,
    flow: 2.5, limiter: {value: 8, range: 0.6}, exit: null, weight: null, volume: 100
  }] },
  context: {coffeeName: 'Ratnagiri', coffeeRoaster: 'Estate', beanBatchId: 'fall', targetDoseWeight: 18, targetYield: 36, grinderSetting: '0.15'}
};
const later = structuredClone(brewed);
later.context!.grinderSetting = '0.12';
later.profile!.steps![0]!.limiter!.value = 9;
function recording() {
  const shot = newShotRecord('local-' + at, workflowToRecipe(brewed), {name: 'Ratnagiri', roaster: 'Estate', batchId: 'fall'}, 37.2, null, at + 30000);
  shot.recipe.grind = 0.14;
  shot.appliedProfile = later.profile;
  shot.appliedRecipe = workflowToRecipe(later);
  return shot;
}
function simulator(archive: WorkflowWire[] = [], corruptReadback = false) {
  let active = structuredClone(later);
  const writes: WorkflowWire[] = [];
  const gateway = new Gateway({origin: 'http://test', fetch: async (url, init) => {
    if (String(url).includes('/shots?')) {
      return Response.json({total: archive.length, items: archive.map((workflow, i) => ({id: String(i), timestamp: new Date(at).toISOString(), workflow}))});
    }
    assert.match(String(url), /\/workflow$/);
    if (init?.method === 'PUT') {
      active = JSON.parse(String(init.body)) as WorkflowWire;
      writes.push(active);
    }
    return Response.json(corruptReadback && init?.method !== 'PUT' ? later : active);
  }});
  return { gateway, writes };
}
test('stages the brewed revision, corrected grinder and original yield target in one write and reads back independently', async () => {
  const shot = recording();
  shot.brewedProfile = brewed.profile;
  shot.brewedContext = brewed.context;
  const before = structuredClone(shot);
  const {gateway, writes} = simulator();
  const result = await replayShot(gateway, shot);
  assert.equal(writes.length, 1);
  assert.deepEqual(result.profile, brewed.profile);
  assert.equal(result.context?.targetYield, 36);
  assert.equal(result.context?.grinderSetting, '0.14');
  assert.equal(replaySummary(result).dial, 'Set grinder to 0.14');
  assert.deepEqual(shot, before);
});
test('an older shot needs one matching archived workflow and never restores a same-title AI revision', async () => {
  const shot = recording();
  shot.brewedSteps = brewed.profile!.steps;
  assert.equal((await replayShot(simulator([brewed]).gateway, shot)).context?.grinderSetting, '0.14');
  for (const history of [[], [brewed, brewed], [later], [{...brewed, context: {...brewed.context, beanBatchId: 'other'}}]]) {
    const {gateway, writes} = simulator(history);
    await assert.rejects(replayShot(gateway, shot));
    assert.equal(writes.length, 0);
  }
});
test('a dropped pour ceiling cannot produce a success receipt', async () => {
  const shot = recording();
  shot.brewedProfile = brewed.profile;
  await assert.rejects(replayShot(simulator([], true).gateway, shot), /Pour.*8 bar max.*9 bar max/);
});

test('previewing a best shot with an unverified setup uses the original archive without changing the machine', async () => {
  const shot = recording();
  shot.setupVerified = false;
  shot.brewedContext = later.context;
  assert.equal(recordedDial(shot), null);
  const { gateway, writes } = simulator([brewed]);
  const setup = await recordedSetup(gateway, shot);
  assert.equal(setup.context.grinderSetting, '0.15');
  assert.equal(setup.profile.target_weight, 36);
  assert.equal(writes.length, 0);
});

test('a bag remembers exactly one manually chosen shot and never resolves another bag or a deleted shot', async () => {
  const items = new Map<string, unknown>();
  const gateway = new Gateway({origin: 'http://test', fetch: async (url, init) => {
    const key = new URL(String(url)).pathname.split('/').pop()!;
    if (init?.method === 'POST') items.set(key, JSON.parse(String(init.body)));
    return items.has(key) ? Response.json(items.get(key)) : new Response(null, {status: 404});
  }});
  const store = new Store(gateway);
  const shot = recording(), second = {...shot, id: 'second'};
  items.set('shot-' + shot.id, shot);
  items.set('shot-second', second);
  assert.equal(await store.keepBestShot(shot), true);
  assert.equal(await store.keepBestShot(second), true);
  assert.equal((await store.bestShot('fall'))?.id, 'second');
  assert.equal(await store.bestShot('spring'), null);
  items.set('shot-second', {...second, bean: {...second.bean, batchId: 'spring'}});
  assert.equal(await store.bestShot('fall'), null);
  items.delete('shot-second');
  assert.equal(await store.bestShot('fall'), null);
});

test('a bag with shots outside the dashboard stays used and a gateway error cannot make a bag new', async () => {
  const old = recording();
  const store = new Store(new Gateway({ origin: 'http://test', fetch: async url =>
    Response.json(String(url).endsWith('/shot-index') ? {ids: [old.id]} : old)
  }));
  assert.equal(await store.hasShotForBag('fall', []), true);
  assert.equal(await store.hasShotForBag('winter', [old]), false);
  const offline = new Store(new Gateway({ origin: 'http://test', fetch: async () => new Response('', {status: 503}) }));
  await assert.rejects(offline.hasShotForBag('winter', []));
});
