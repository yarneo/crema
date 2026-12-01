import { comparisonQuestion, isGoalFit, outcomes, changeText, type Outcome, type ShotComparison } from './shot-comparison.ts';

/**
 * The post-shot questionnaire.
 *
 * Four taps and a score, because anything longer does not get filled in while
 * you are holding a cup. Every question is a small closed set rather than free
 * text: it makes the answers comparable across shots, which is what lets the
 * attempt log say "that lever made it worse".
 */

export interface RatingQuestion {
  key: RatingKey;
  label: string;
  options: readonly string[];
}

export type RatingKey = 'taste' | 'body' | 'flow' | 'finish';

export const RATING_QUESTIONS: readonly RatingQuestion[] = [
  { key: 'taste', label: 'Taste', options: ['sour', 'balanced', 'bitter'] },
  { key: 'body', label: 'Body', options: ['thin', 'good', 'heavy'] },
  { key: 'flow', label: 'Flow', options: ['gushed', 'even', 'choked'] },
  { key: 'finish', label: 'Finish', options: ['short', 'clean', 'harsh', 'astringent'] }
] as const;

/** 1 is undrinkable, 5 is the one you would serve. */
export const SCORES = [1, 2, 3, 4, 5] as const;

export const tasteGoals = {
  sweetness: 'More sweetness', body: 'Fuller body', brightness: 'More brightness', bitterness: 'Less bitterness'
} as const;
export type TasteGoal = keyof typeof tasteGoals;

export function isTasteGoal(value: unknown): value is TasteGoal {
  return typeof value === 'string' && Object.prototype.hasOwnProperty.call(tasteGoals, value);
}

export interface Rating {
  /** A preference explicitly chosen while rating the first shot of a bag. */
  tasteGoal?: TasteGoal;
  comparison?: ShotComparison & { outcome: Outcome };
  taste: string | null;
  body: string | null;
  flow: string | null;
  finish: string | null;
  score: number | null;
}

export const EMPTY_RATING: Rating = { taste: null, body: null, flow: null, finish: null, score: null };

/** A score, a direct comparison, or an explicit first-shot goal can finish the rating. */
export function isRated(rating: Rating): boolean {
  return isTasteGoal(rating.tasteGoal) || rating.score != null || (!!rating.comparison && rating.comparison.outcome !== 'skip');
}

/** How much of the questionnaire is filled in, for a progress hint. */
export function ratingCompleteness(rating: Rating): number {
  const parts = [rating.taste, rating.body, rating.flow, rating.finish, rating.score];
  return parts.filter((p) => p !== null).length / parts.length;
}

/** The answers as a prompt line. Empty when nothing was answered. */
export function describeRating(rating: Rating): string {
  const parts: string[] = [];
  for (const question of RATING_QUESTIONS) {
    const value = rating[question.key];
    if (value) parts.push(`${question.key}=${value}`);
  }
  if (rating.score !== null) parts.push(`score=${rating.score}/5`);
  if (rating.comparison && rating.comparison.outcome !== 'skip') {
    const c = rating.comparison;
    const direction = ratedObservation(c);
    let feedback: string;
    if (isTasteGoal(c.goal) && isGoalFit(c.outcome)) {
      feedback = `For the goal "${tasteGoals[c.goal]}", the barista rated this cup "${direction}" for their taste`;
    } else if (!isGoalFit(c.outcome)) {
      feedback = isTasteGoal(c.goal)
        ? `For the goal "${tasteGoals[c.goal]}", the barista reported "${direction}" compared with the previous shot from this bag`
        : `Compared with the previous shot: ${direction}`;
    } else return parts.join(', ');
    parts.push(`${feedback} (${c.changes.map(change => changeText(change)).join('; ') || 'No recorded changes since the last shot with this bag'})`);
  }
  return parts.join(', ');
}

// Historical ratings describe direction. Newer ratings describe personal preference.
export function ratedObservation(c: NonNullable<Rating['comparison']>): string | undefined {
  if (c.outcome === 'skip') return;
  if (isGoalFit(c.outcome)) return comparisonQuestion(c.goal).choices[c.outcome];
  const directions = { sweetness: ['Sweeter', 'Less sweet'], body: ['Fuller body', 'Lighter body'],
    brightness: ['Brighter', 'Less bright'], bitterness: ['Less bitter', 'More bitter'] };
  if (isTasteGoal(c.goal) && (c.outcome === 'better' || c.outcome === 'worse')) {
    return directions[c.goal][c.outcome === 'better' ? 0 : 1];
  }
  return outcomes[c.outcome];
}
