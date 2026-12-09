/**
 * A subsequence match score: higher is better, null when `query` is not a
 * subsequence of `text`. Consecutive and word-start matches score more.
 */
export function fuzzyScore(query: string, text: string): number | null {
  const q = query.toLowerCase().replace(/\s+/g, "");
  if (!q) return 0;
  const t = text.toLowerCase();
  let score = 0;
  let last = -2;
  let ti = 0;
  for (const ch of q) {
    const found = t.indexOf(ch, ti);
    if (found < 0) return null;
    score += 1;
    if (found === last + 1) score += 3;
    if (found === 0 || /[\s/_.-]/.test(t[found - 1])) score += 2;
    last = found;
    ti = found + 1;
  }
  return score - t.length * 0.01;
}

export function fuzzyFilter<T>(query: string, items: T[], text: (item: T) => string): T[] {
  return items
    .map((item) => ({ item, score: fuzzyScore(query, text(item)) }))
    .filter((e): e is { item: T; score: number } => e.score !== null)
    .sort((a, b) => b.score - a.score)
    .map((e) => e.item);
}
