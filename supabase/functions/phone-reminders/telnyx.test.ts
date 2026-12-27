import { describe, expect, test } from 'bun:test'
import { callResult, ensureApp, placeCall, reminderTexml } from './telnyx.ts'

type Reply = { status?: number; body: unknown }
type Sent = { method: string; path: string; body: unknown }

/** A stand-in for Telnyx: answers "METHOD /path" from the table and records what was sent. */
function fakeTelnyx(replies: Record<string, Reply>) {
  const sent: Sent[] = []
  const fetcher = async (url: string, init?: RequestInit) => {
    const method = init?.method ?? 'GET'
    const path = new URL(url).pathname.replace('/v2', '')
    sent.push({ method, path, body: init?.body ? JSON.parse(String(init.body)) : undefined })
    const reply = replies[`${method} ${path}`]
    if (!reply) throw new Error(`unexpected request: ${method} ${path}`)
    return Response.json(reply.body, { status: reply.status ?? 200 })
  }
  return { sent, telnyx: { apiKey: 'KEY', fetcher } }
}

const HOOK = 'https://project.example/functions/v1/phone-reminders'

describe('reminderTexml', () => {
  test('says the reminder twice', () => {
    expect(reminderTexml('Leave for the airport').match(/Leave for the airport/g)).toHaveLength(2)
  })

  test('escapes markup, so a message can never add its own call instructions', () => {
    const xml = reminderTexml('A & B </Say><Dial>+19005550100</Dial>')
    expect(xml).not.toContain('<Dial>')
    expect(xml).toContain('A &amp; B &lt;/Say&gt;&lt;Dial&gt;')
  })
})

describe('callResult', () => {
  test('passes on the results Telnyx documents', () => {
    for (const status of ['completed', 'busy', 'no-answer', 'canceled', 'failed']) {
      expect(callResult(status)).toBe(status)
    }
  })

  test('ignores anything else, such as a call still in progress', () => {
    expect(callResult('ringing')).toBeNull()
    expect(callResult(null)).toBeNull()
  })
})

describe('ensureApp', () => {
  test('uses the calling app that is already there', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [{ id: 'app1', friendly_name: 'phone-reminders' }] } },
    })
    expect(await ensureApp(telnyx, HOOK)).toBe('app1')
    expect(sent).toHaveLength(1)
  })

  test('creates the app with a US-only, one-at-a-time, spend-capped profile', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [] } },
      'GET /outbound_voice_profiles': { body: { data: [] } },
      'POST /outbound_voice_profiles': { body: { data: { id: 'prof1' } } },
      'POST /texml_applications': { body: { data: { id: 'app1' } } },
    })
    expect(await ensureApp(telnyx, HOOK)).toBe('app1')
    expect(sent[2].body).toMatchObject({
      whitelisted_destinations: ['US'],
      concurrent_call_limit: 1,
      daily_spend_limit: '0.50',
      daily_spend_limit_enabled: true,
    })
    expect(sent[3].body).toMatchObject({
      friendly_name: 'phone-reminders',
      voice_url: HOOK,
      outbound: { outbound_voice_profile_id: 'prof1' },
    })
  })

  test('tightens the profile Telnyx made at sign-up instead of adding a second (trials allow one)', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [] } },
      'GET /outbound_voice_profiles': { body: { data: [{ id: 'default', name: 'Default' }] } },
      'PATCH /outbound_voice_profiles/default': { body: { data: { id: 'default' } } },
      'POST /texml_applications': { body: { data: { id: 'app1' } } },
    })
    await ensureApp(telnyx, HOOK)
    expect(sent[2].body).toMatchObject({ daily_spend_limit_enabled: true, whitelisted_destinations: ['US'] })
    expect(sent[3].body).toMatchObject({ outbound: { outbound_voice_profile_id: 'default' } })
  })
})

describe('placeCall', () => {
  const ready = {
    'GET /texml_applications': { body: { data: [{ id: 'app1', friendly_name: 'phone-reminders' }] } },
    'GET /phone_numbers': { body: { data: [{ phone_number: '+13035550100' }] } },
  }
  const call = { to: '+13035550199', message: 'Leave for the airport', attempt: 'abc', hook: HOOK }

  test('calls from the rented number, short enough to miss voicemail, and asks for the result', async () => {
    const { sent, telnyx } = fakeTelnyx({ ...ready, 'POST /texml/calls/app1': { body: { status: 'queued' } } })
    await placeCall(telnyx, call)
    expect(sent.at(-1)?.body).toMatchObject({
      From: '+13035550100',
      To: '+13035550199',
      Timeout: 20,
      TimeLimit: 90,
      StatusCallback: `${HOOK}?attempt=abc`,
    })
  })

  test('says so when there is no rented number', async () => {
    const { telnyx } = fakeTelnyx({ ...ready, 'GET /phone_numbers': { body: { data: [] } } })
    expect(placeCall(telnyx, call)).rejects.toThrow('no active phone number')
  })

  test("reports Telnyx's error by code and title, leaving out the detail (it can hold phone numbers)", async () => {
    const { telnyx } = fakeTelnyx({
      ...ready,
      'POST /texml/calls/app1': {
        status: 403,
        body: { errors: [{ code: '10038', title: 'Not allowed', detail: '+13035550199 is not verified' }] },
      },
    })
    const error = await placeCall(telnyx, call).catch((e: Error) => e.message)
    expect(error).toBe('Telnyx 403: 10038 Not allowed')
  })
})
