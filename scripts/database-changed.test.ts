import { afterEach, beforeEach, describe, expect, test } from 'bun:test'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'

const script = join(import.meta.dir, 'database-changed.sh')
const migration = 'supabase/migrations/1_core.sql'

let repo: string

function run(...command: string[]): string {
  const result = Bun.spawnSync(command, { cwd: repo })
  if (!result.success) throw new Error(result.stderr.toString())
  return result.stdout.toString().trim()
}

/** Writes a file, commits it, and returns the commit. */
function commit(path: string, content: string): string {
  mkdirSync(dirname(join(repo, path)), { recursive: true })
  writeFileSync(join(repo, path), content)
  run('git', 'add', '.')
  run(
    'git',
    '-c',
    'user.name=Test',
    '-c',
    'user.email=test@example.test',
    '-c',
    'commit.gpgsign=false',
    'commit',
    '-qm',
    path,
  )
  return run('git', 'rev-parse', 'HEAD')
}

const databaseChangedSince = (lastPublished: string) =>
  run('bash', script, lastPublished)

beforeEach(() => {
  repo = mkdtempSync(join(tmpdir(), 'database-changed-'))
  run('git', 'init', '-q')
})

afterEach(() => rmSync(repo, { recursive: true, force: true }))

describe('database-changed.sh', () => {
  test('is false when only other files changed, other Supabase files included', () => {
    const lastPublished = commit(migration, 'create table a ();')
    commit('src/pages/index.astro', 'hello')
    commit('supabase/functions/send-outbox/index.ts', 'hello')
    expect(databaseChangedSince(lastPublished)).toBe('false')
  })

  test('is true when a migration was added', () => {
    const lastPublished = commit(migration, 'create table a ();')
    commit('supabase/migrations/2_more.sql', 'create table b ();')
    expect(databaseChangedSince(lastPublished)).toBe('true')
  })

  test('still sees a migration from an earlier merge that never went live', () => {
    const lastPublished = commit(migration, 'create table a ();')
    commit('supabase/migrations/2_more.sql', 'create table b ();')
    commit('src/pages/index.astro', 'hello')
    expect(databaseChangedSince(lastPublished)).toBe('true')
  })

  test.each([
    ['no commit was ever published', ''],
    ['the published commit is unknown', '0'.repeat(40)],
  ])('is true when %s', (_, lastPublished) => {
    commit('src/pages/index.astro', 'hello')
    expect(databaseChangedSince(lastPublished)).toBe('true')
  })
})
