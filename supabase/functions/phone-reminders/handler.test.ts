import { describe, expect, test } from 'bun:test'
import { type Backend, handle } from './handler.ts'
import { Refused } from './telnyx.ts'

const URL_ = 'https://project.example/functions/v1/phone-reminders'
const DUE = { attempt: 'abc', message: 'Leave for the airport' }

/** A backend that records what it was asked to do. */
function fakeBackend(overrides: Partial<Backend> = {}) {
  const calls: unknown[][] = []
  const log = (name: string) => async (...args: unknown[]) => void calls.push([name, ...args])
  const backend: Backend = {
    claim: async secret => {
      if (secret !== 'right') throw new Error('forbidden')
      return DUE
    },
    confirm: log('confirm'),
    fail: log('fail'),
    call: log('call'),
    ...overrides,
  }
  return { backend, calls }
}

const wake = (secret: string) => new Request(URL_, { method: 'POST', headers: { 'x-cron-secret': secret } })

// Telnyx uses whichever method its calling app is set to. A real call sent GET.
const KEY_PRESSES = {
  GET: (fields: Record<string, string>) => new Request(`${URL_}?${new URLSearchParams({ attempt: 'abc', ...fields })}`),
  POST: (fields: Record<string, string>) =>
    new Request(`${URL_}?attempt=abc`, { method: 'POST', body: new URLSearchParams(fields) }),
}

describe('when the database wakes it', () => {
  test('places the call for the due reminder', async () => {
    const { backend, calls } = fakeBackend()
    expect((await handle(backend, wake('right'))).status).toBe(200)
    expect(calls).toEqual([['call', DUE]])
  })

  test('a wrong secret is refused and calls nobody', async () => {
    const { backend, calls } = fakeBackend()
    expect((await handle(backend, wake('wrong'))).status).toBe(403)
    expect(calls).toEqual([])
  })

  test('other database trouble is not mistaken for a wrong secret', async () => {
    const { backend } = fakeBackend({
      claim: async () => {
        throw new Error('permission denied for function claim_phone_reminder')
      },
    })
    expect((await handle(backend, wake('right'))).status).toBe(500)
  })

  test('nothing due, no call', async () => {
    const { backend, calls } = fakeBackend({ claim: async () => undefined })
    await handle(backend, wake('right'))
    expect(calls).toEqual([])
  })

  test('a refusal from Telnyx is recorded', async () => {
    const { backend, calls } = fakeBackend({
      call: async () => {
        throw new Refused('Telnyx 403: no')
      },
    })
    await handle(backend, wake('right'))
    expect(calls).toEqual([['fail', 'abc', 'Telnyx 403: no']])
  })

  test('a dropped connection is not, because the phone may be ringing', async () => {
    const { backend, calls } = fakeBackend({
      call: async () => {
        throw new TypeError('connection reset')
      },
    })
    await handle(backend, wake('right'))
    expect(calls).toEqual([])
  })
})

describe.each(Object.entries(KEY_PRESSES))('when Telnyx reports a key press by %s', (_method, keyPress) => {
  test('confirms the reminder and hangs up without a word', async () => {
    const { backend, calls } = fakeBackend()
    const reply = await handle(backend, keyPress({ Digits: '1' }))
    expect(calls).toEqual([['confirm', 'abc']])
    expect(await reply.text()).toBe('<Response><Hangup/></Response>')
  })

  test('a key press that could not be saved is an error, because silence means saved', async () => {
    const { backend } = fakeBackend({
      confirm: async () => {
        throw new Error('database unavailable')
      },
    })
    expect((await handle(backend, keyPress({ Digits: '1' }))).status).toBe(500)
  })

  test.each([{ Digits: '' }, {}])('no digits is not a confirmation: %j', async fields => {
    const { backend, calls } = fakeBackend()
    const reply = await handle(backend, keyPress(fields))
    expect(calls).toEqual([])
    expect(await reply.text()).toContain('<Hangup/>')
  })
})
