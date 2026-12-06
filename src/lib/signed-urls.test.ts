import { describe, expect, test } from 'bun:test'
import {
  photosFailed,
  unsignedPaths,
  urlsByPath,
  urlsInOrder,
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
