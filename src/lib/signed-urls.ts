// Pure helpers for turning Supabase signed-URL responses into something keyed by photo path.

interface SignedRow {
  path: string | null
  signedUrl: string | null
}

/** Signed URLs keyed by storage path, skipping any row that failed to sign. */
export function urlsByPath(
  rows: SignedRow[] | null | undefined,
): Record<string, string> {
  const out: Record<string, string> = {}
  for (const r of rows ?? []) {
    if (r.path && r.signedUrl) out[r.path] = r.signedUrl
  }
  return out
}

/** URLs for `paths`, in that order, leaving out photos that have no URL yet. */
export function urlsInOrder(
  paths: string[],
  byPath: Record<string, string>,
): string[] {
  return paths.flatMap(p => (byPath[p] ? [byPath[p]] : []))
}

/** Distinct `paths` that have no URL in `byPath` yet, in first-seen order. */
export function unsignedPaths(
  paths: string[],
  byPath: Record<string, string>,
): string[] {
  return [...new Set(paths)].filter(p => !byPath[p])
}

/** Whether a signing failure left any of these photos without a URL. */
export function photosFailed(
  failed: boolean,
  paths: string[],
  byPath: Record<string, string>,
): boolean {
  return failed && unsignedPaths(paths, byPath).length > 0
}

/**
 * Distinct `paths` whose URL is missing, expired, or within `marginMs` of
 * expiring, in first-seen order. `signedAt` holds the ms timestamp each path
 * was signed at; `ttlMs` is how long a signed URL stays valid.
 */
export function stalePaths(
  paths: string[],
  signedAt: Record<string, number>,
  now: number,
  ttlMs: number,
  marginMs: number,
): string[] {
  return [...new Set(paths)].filter(p => {
    const at = signedAt[p]
    return at === undefined || now >= at + ttlMs - marginMs
  })
}

/**
 * `paths` minus those never signed that have already failed `maxFailures`
 * times, so a path that can't be signed stops being retried. Paths that already
 * have a URL are always kept: a failed refresh must not let a working photo expire.
 */
export function withoutExhausted(
  paths: string[],
  signedAt: Record<string, number>,
  failures: Record<string, number>,
  maxFailures: number,
): string[] {
  return paths.filter(
    p => signedAt[p] !== undefined || (failures[p] ?? 0) < maxFailures,
  )
}
