import test from 'node:test';
import assert from 'node:assert/strict';
import { comparisonQuestion, bestOverlay, bestShotChanges, compareShot, changeText } from '../domain/shot-comparison.ts';
import { describeRating, isRated, type TasteGoal } from '../domain/rating.ts';
import { Gateway } from '../gateway/client.ts';
import { Store, newShotRecord } from '../store.ts';
import { renderBagRecap, renderRating } from '../ui/views.ts';
import type { ProfileStep } from '../domain/profile.ts';

const bean = { name: 'Ratnagiri', roaster: 'Estate', batchId: 'fall' };
const base = newShotRecord('first', { grind: 0.15, doseG: 18, targetYieldG: 36, temperatureC: 93, profileTitle: 'Morning flow' }, bean, 36, null, 1);
const pour: ProfileStep = { name: 'Pour', pump: 'flow', flow: 2.5, temperature: 93, limiter: { value: 8, range: 0.6 },
  seconds: 30, volume: null, weight: null, exit: null, sensor: 'coffee', transition: 'fast' };
base.brewedSteps = [pour];
base.appliedRecipe = { ...base.recipe, grind: 0.12 };
const next = { ...base, id: 'next', at: 10, recipe: { ...base.recipe, grind: 0.14 },
  brewedSteps: [{ ...pour, limiter: { value: 9, range: 0.6 } }] };

test('the first shot with a coffee only offers a standalone rating', () => {
  const otherCoffee = { ...base, bean: { ...bean, name: 'Guji', batchId: 'other' } };
  // The current cup can already be in storage when its rating screen opens.
  for (const history of [[], [otherCoffee], [next, otherCoffee]]) {
    const comparison = compareShot(next, history);
    assert.equal(comparison, null);
    const html = renderRating({ comparison, rating: next.rating, shotSummary: '18g → 36g',
      grind: next.recipe.grind, asking: false, error: null, ready: true });
    assert.doesNotMatch(html, /Did that change help|data-action="compare-outcome"/);
    assert.match(html, /data-action="rate" data-key="score"/);
  }
});

test('compares the dial used and the same-title profile actually brewed', () => {
  const comparison = compareShot(next, [base]);
  assert.ok(comparison);
  assert.equal(comparison.previousId, base.id);
  assert.deepEqual(comparison.changes.map(c => changeText(c)), ['Grind 0.15 → 0.14', 'Pressure ceiling (Pour) 8 bar → 9 bar']);
  const rating = { ...base.rating, comparison: { ...comparison, outcome: 'better' as const } };
  assert.ok(isRated(rating));
  assert.match(describeRating(rating), /Better.*0.15 → 0.14.*8 bar → 9 bar/);
  assert.equal(isRated({ ...rating, comparison: { ...comparison, outcome: 'skip' } }), false);
});

test('uses the closest earlier cup with matching coffee and bag, and hides unchanged or unverifiable comparisons', () => {
  const last = { ...base, id: 'near', at: 5, recipe: next.recipe, brewedSteps: next.brewedSteps };
  assert.equal(compareShot(next, [base, last]), null);
  assert.equal(compareShot(next, [{ ...base, at: 11 }, next]), null);
  assert.equal(compareShot(next, [{ ...base, bean: { ...bean, roaster: 'Other' } }]), null);
  assert.equal(compareShot(next, [{ ...base, bean: { ...bean, batchId: 'spring' } }]), null);
  assert.equal(compareShot(next, [{ ...last, setupVerified: false }, base]), null);
  assert.equal(compareShot({ ...next, setupVerified: false }, [base]), null);
});

test('handles older records, missing values, and inserted steps without guessing', () => {
  const legacy = { ...base, brewedSteps: undefined, recipe: { ...base.recipe, grind: null } };
  assert.equal(compareShot(next, [legacy]), null);
  const extended = { ...next, brewedSteps: [{ ...pour, name: 'Bloom' }, ...next.brewedSteps] };
  assert.deepEqual(compareShot(extended, [base])?.changes.map(c => c.label), ['Grind', 'Profile steps', 'Pressure ceiling']);
  assert.deepEqual(compareShot({ ...next, grinderModel: 'B' }, [{ ...base, grinderModel: 'A' }])?.changes.map(c => c.label), ['Grinder', 'Pressure ceiling']);
});

test('bag goals survive a long gap and a new batch of the same roast gets a fresh choice', async () => {
  const old = { ...base, rating: { ...base.rating, tasteGoal: 'body' as const } };
  const store = new Store(new Gateway({ origin: 'http://simulator', fetch: async input => {
    if (String(input).endsWith('/shot-index')) return Response.json({ ids: [old.id] });
    return Response.json(old);
  } }));
  const revisit = { ...next };
  await store.identifyBag(revisit, []);
  assert.equal(revisit.firstForBag, false);
  assert.equal(revisit.bagTasteGoal, 'body');
  assert.equal(isRated(revisit.rating), false);
  const fresh = { ...next, bean: { ...bean, batchId: 'another-bag' } };
  await store.identifyBag(fresh, [old]);
  assert.equal(fresh.firstForBag, true);
  assert.equal(fresh.bagTasteGoal, undefined);
});

test('compares an explicit favorite in either time order using corrected dial, measured times and yields', () => {
  const curves = { elapsedS: [0, 30], pressureBar: [0, 8], flowMlS: [0, 3] };
  const best = { ...base, at: 80, correctedGrind: 0.13, finalYieldG: 37.2, curves };
  const cup = { ...next, correctedGrind: 0.17, finalYieldG: 35.6, curves: { ...curves, elapsedS: [0, 25] } };
  assert.deepEqual(bestShotChanges(best, cup).map(c => changeText(c)), [
    'Grind 0.13 → 0.17', 'Pressure ceiling (Pour) 8 bar → 9 bar', 'Shot time 30 s → 25 s', 'In cup 37.2 g → 35.6 g'
  ]);
  assert.deepEqual(bestShotChanges(best, {...best, curves: null, finalYieldG: null}), []);
  assert.deepEqual(bestShotChanges({...best, setupVerified: false, correctedGrind: undefined}, cup)
    .map(c => c.label), ['Shot time', 'In cup']);
});

test('best overlays retain the favorite time axis and omit channels missing from either shot', () => {
  const a = { elapsedS: [0, 30], pressureBar: [0, 8], flowMlS: [0, 3], weightG: [0, 36] };
  const b = { ...a, elapsedS: [0, 25], flowMlS: [], weightG: undefined };
  assert.deepEqual(bestOverlay(a, b), {elapsedS: a.elapsedS, pressureBar: a.pressureBar, flowMlS: []});
  assert.equal(bestOverlay(a, {...b, pressureBar: []}), null);
  assert.equal(bestOverlay(null, b), null);
});

test('goal feedback preserves the sensory direction and the exact same-bag changes, independently of score', () => {
  const cases: [TasteGoal, string, string][] = [
    ['sweetness', 'Sweeter', 'Less sweet'], ['body', 'Fuller body', 'Lighter body'],
    ['brightness', 'Brighter', 'Less bright'], ['bitterness', 'Less bitter', 'More bitter']
  ];
  for (const [goal, better, worse] of cases) {
    const previous = { ...base, bagTasteGoal: goal };
    const other = { ...base, id: 'other', at: 8, bean: { ...bean, batchId: 'another' } };
    const comparison = compareShot(next, [other, previous]);
    assert.ok(comparison);
    assert.equal(comparison.previousId, previous.id);
    assert.equal(comparison.goal, goal);
    const { choices } = comparisonQuestion(comparison.goal);
    assert.equal(choices.right, 'Just right');
    const html = renderRating({ rating: next.rating, comparison, shotSummary: '18 g', asking: false, error: null, ready: true });
    assert.ok(html.includes(choices.low!) && html.includes(choices.high!));
    for (const outcome of ['low', 'right', 'high'] as const) {
      const text = describeRating({ ...next.rating, score: 4, comparison: { ...comparison, outcome } });
      assert.ok(text.includes('score=4/5') && text.includes('rated this cup "' + choices[outcome] + '"'));
      assert.match(text, /Grind 0.15 → 0.14.*Pressure ceiling \(Pour\) 8 bar → 9 bar/);
    }
    for (const [oldOutcome, label] of [['better', better], ['same', 'About the same'], ['worse', worse]] as const) {
      assert.ok(describeRating({ ...next.rating, comparison: { ...comparison, outcome: oldOutcome } }).includes('reported "' + label + '"'));
    }
    assert.doesNotMatch(describeRating({ ...next.rating, comparison: { ...comparison, outcome: 'skip' } }), /reported/);
  }
  const legacy = { previousId: base.id, changes: [], outcome: 'better' as const };
  assert.match(describeRating({ ...base.rating, tasteGoal: 'sweetness', comparison: legacy }), /previous shot: Better/);
});

test('bag recap uses the preceding brewed shot even when it was unrated', async () => {
  const baseline = { ...base, rating: { ...base.rating, score: 5 } };
  const unrated = { ...base, id: 'middle', at: 5, correctedGrind: 0.19 };
  const current = { ...next, rating: { ...next.rating, score: 3 } };
  const unrelated = { ...unrated, id: 'other', at: 7, bean: { ...bean, batchId: 'second' } };
  const records = [current, unrelated, baseline, unrated];
  const store = new Store(new Gateway({ origin: 'http://simulator', fetch: async input => {
    const key = String(input).split('/').pop();
    return key === 'shot-index' ? Response.json({ ids: records.map(s => s.id) })
      : Response.json(records.find(s => 'shot-' + s.id === key));
  } }));
  const bag = await store.bagHistory(bean.batchId, [current]);
  assert.deepEqual(bag.map(r => r.id), ['next', 'middle', 'first']);
  const html = renderBagRecap('Ratnagiri', null, bag, 0, false);
  assert.match(html, /Grind 0.19 → 0.14/);
  assert.match(html, /3 \/ 5/);
  assert.match(html, /data-action="replay-recap" data-id="next"/);
  assert.doesNotMatch(html, /keep-best|0\.12/);
  assert.match(renderBagRecap('Ratnagiri', null, bag, 1, false), /No earlier shot available/);
  assert.match(renderBagRecap('Ratnagiri', null, [], 0, false), /No rated shots/);
});

test('skipped cups and verdicts about them stay in history and leave the dial-in evidence', async () => {
  const { dialInShots } = await import('../domain/shot-comparison.ts');
  const first = { ...base, skipDialIn: true };
  const comparison = { ...compareShot(next, [base])!, outcome: 'better' as const };
  const second = { ...next, rating: { ...next.rating, comparison } };
  assert.equal(compareShot(second, [first]), null);
  assert.deepEqual(dialInShots([second, first]).map(r => [r.id, r.rating.comparison]), [[second.id, undefined]]);
  assert.equal(second.rating.comparison, comparison);
  assert.equal(dialInShots([second, { ...first, skipDialIn: false }])[0]?.rating.comparison, comparison);
});
