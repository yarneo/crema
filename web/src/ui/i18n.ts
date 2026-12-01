/*! Translation data adapted from streamline-js, © 2025–2026 Decent Espresso, GPL-3.0-or-later. */
// Both skins ship this offline catalog. Its upstream source is credited in README.md.
import translations from '../../../skin/Crema/ai/translations.json' with { type: 'json' };

const catalog: Record<string, Partial<Record<string, string>>> = translations;
export const languages: Record<string, string> = {
  en: 'English', fr: 'Français', es: 'Español', de: 'Deutsch', 'de-ch': 'Schweizerdeutsch',
  'zh-hans': '简体中文', 'zh-hant': '繁體中文', ko: '한국어', pt: 'Português',
  ar: 'العربية', he: 'עברית', da: 'Dansk', sv: 'Svenska', no: 'Norsk', it: 'Italiano', nl: 'Nederlands'
};

export function resolveLanguage(preferences: readonly string[]): string {
  for (const preference of preferences) {
    const tag = preference.toLowerCase().replace(/_/g, '-');
    const base = tag.split('-')[0]!;
    if (base === 'zh') {
      if (tag.includes('-hans')) return 'zh-hans';
      return /-(hant|tw|hk|mo)(-|$)/.test(tag) ? 'zh-hant' : 'zh-hans';
    }
    if (base === 'nb' || base === 'nn') return 'no';
    if (base === 'iw') return 'he';
    if (Object.prototype.hasOwnProperty.call(languages, tag)) return tag;
    if (Object.prototype.hasOwnProperty.call(languages, base)) return base;
  }
  return 'en';
}

let language = 'en';

export function setLanguage(preferences: readonly string[]): string {
  language = resolveLanguage(preferences);
  return language;
}

export function translate(english: string): string {
  if (language === 'en') return english;
  // Decent uses kr for Korean in its CSV.
  const column = language === 'ko' ? 'kr' : language;
  return catalog[english.toLowerCase()]?.[column] ?? english;
}
