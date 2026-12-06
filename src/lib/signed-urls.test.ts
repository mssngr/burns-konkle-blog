import { describe, expect, test } from 'bun:test'
import {
  photosFailed,
  stalePaths,
  unsignedPaths,
  urlsByPath,
  urlsInOrder,
  withoutExhausted,
} from '@/lib/signed-urls'

describe('urlsByPath', () => {
  test('maps each path to its signed URL', () => {
    const rows = [
      { path: 'a/1.jpg', signedUrl: 'https://x/1' },
      { path: 'a/2.jpg', signedUrl: 'https://x/2' },
    ]
    expect(urlsByPath(rows)).toEqual({
      'a/1.jpg': 'https://x/1',
      'a/2.jpg': 'https://x/2',
    })
  })

  test('skips rows that failed to sign', () => {
    const rows = [
      { path: 'a/1.jpg', signedUrl: '' },
      { path: null, signedUrl: 'https://x/2' },
      { path: 'a/3.jpg', signedUrl: 'https://x/3' },
    ]
    expect(urlsByPath(rows)).toEqual({ 'a/3.jpg': 'https://x/3' })
  })

  test('is empty for no data', () => {
    expect(urlsByPath(null)).toEqual({})
  })
})

describe('urlsInOrder', () => {
  test('follows the order of the paths and drops unsigned ones', () => {
    const map = { b: 'u-b', a: 'u-a' }
    expect(urlsInOrder(['a', 'missing', 'b'], map)).toEqual(['u-a', 'u-b'])
  })
})

describe('unsignedPaths', () => {
  test('lists paths with no URL yet, once each, in order', () => {
    const map = { a: 'u-a' }
    expect(unsignedPaths(['a', 'b', 'c', 'b'], map)).toEqual(['b', 'c'])
  })

  test('is empty when everything is signed or there are no paths', () => {
    expect(unsignedPaths(['a'], { a: 'u-a' })).toEqual([])
    expect(unsignedPaths([], {})).toEqual([])
  })
})

describe('photosFailed', () => {
  test('is true only when signing failed and one of the paths has no URL', () => {
    expect(photosFailed(true, ['a', 'b'], { a: 'u-a' })).toBe(true)
    expect(photosFailed(true, ['a'], { a: 'u-a' })).toBe(false)
    expect(photosFailed(false, ['a'], {})).toBe(false)
    expect(photosFailed(true, [], {})).toBe(false)
  })
})

describe('stalePaths', () => {
  const TTL = 1000
  const MARGIN = 100
  const now = 10_000

  test('includes paths never signed, once each, in order', () => {
    expect(stalePaths(['b', 'a', 'b'], {}, now, TTL, MARGIN)).toEqual([
      'b',
      'a',
    ])
  })

  test('leaves fresh URLs alone', () => {
    expect(stalePaths(['a'], { a: now - 500 }, now, TTL, MARGIN)).toEqual([])
  })

  test('includes URLs within the margin of expiring, or already expired', () => {
    const signedAt = { soon: now - 900, gone: now - 5000, fresh: now - 899 }
    expect(
      stalePaths(['soon', 'gone', 'fresh'], signedAt, now, TTL, MARGIN),
    ).toEqual(['soon', 'gone'])
  })

  test('ignores signed paths that are no longer wanted', () => {
    expect(stalePaths([], { old: 0 }, now, TTL, MARGIN)).toEqual([])
  })
})

describe('withoutExhausted', () => {
  test('drops never-signed paths that failed the maximum number of times', () => {
    const failures = { a: 3, b: 2, c: 5 }
    expect(withoutExhausted(['a', 'b', 'c', 'd'], {}, failures, 3)).toEqual([
      'b',
      'd',
    ])
  })

  test('keeps refreshing paths that already have a URL, however often it failed', () => {
    expect(withoutExhausted(['a'], { a: 1 }, { a: 9 }, 3)).toEqual(['a'])
  })
})
