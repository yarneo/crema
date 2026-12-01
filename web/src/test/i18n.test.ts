import { test } from 'node:test';
import assert from 'node:assert/strict';
import { resolveLanguage, setLanguage, translate } from '../ui/i18n.ts';
import { renderBean, renderNav, renderRating } from '../ui/views.ts';
import { EMPTY_RATING } from '../domain/rating.ts';

test('device preferences preserve Chinese scripts and fall back through the preferred languages', () => {
  assert.equal(resolveLanguage(['zh-Hant-HK']), 'zh-hant');
  assert.equal(resolveLanguage(['zh-Hans-TW']), 'zh-hans');
  assert.equal(resolveLanguage(['de_CH']), 'de-ch');
  assert.equal(resolveLanguage(['ja-JP', 'es-MX']), 'es');
  assert.equal(resolveLanguage(['ja-JP']), 'en');
});

test('translating the UI preserves machine actions, tasting values and user names', () => {
  setLanguage(['fr-CA']);
  try {
    assert.match(renderNav('brew', false), /data-tab="beans"[^>]*>Café et mouture</);
    const html = renderRating({ rating: EMPTY_RATING, shotSummary: 'Espresso', asking: false, error: null, ready: true });
    assert.match(html, /data-key="taste" data-value="sour">Acide</);
    assert.match(html, /Demander conseil/);
    assert.match(renderBean({ name: 'Settings & Brew', roastDate: null }), />Settings &amp; Brew</);
    setLanguage(['de']);
    assert.equal(translate('Needs a key'), 'Needs a key');
    setLanguage(['he']);
    assert.equal(translate('Settings'), 'הגדרות');
  } finally {
    setLanguage(['en']);
  }
});
