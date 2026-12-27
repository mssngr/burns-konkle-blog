import { describe, expect, test } from 'bun:test'
import { ensureApp, placeCall, Refused, reminderTexml } from './telnyx.ts'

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
  test('says the reminder twice and asks for a key press', () => {
    const xml = reminderTexml('Leave for the airport', `${HOOK}?attempt=abc`)
    expect(xml.match(/Leave for the airport/g)).toHaveLength(2)
    expect(xml).toContain(`<Gather action="${HOOK}?attempt=abc" numDigits="1"`)
  })

  test('escapes markup, so a message can never add its own call instructions', () => {
    const xml = reminderTexml('A & B </Say><Dial>+19005550100</Dial>', HOOK)
    expect(xml).not.toContain('<Dial>')
    expect(xml).toContain('A &amp; B &lt;/Say&gt;&lt;Dial&gt;')
  })
})

const LIMITS = {
  whitelisted_destinations: ['US'],
  concurrent_call_limit: 1,
  daily_spend_limit: '0.50',
  daily_spend_limit_enabled: true,
}
const APP = { id: 'app1', friendly_name: 'phone-reminders', outbound: { outbound_voice_profile_id: 'prof1' } }

describe('ensureApp', () => {
  test('uses the calling app that is already there, and re-applies its spending limits', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [APP] } },
      'PATCH /outbound_voice_profiles/prof1': { body: { data: { id: 'prof1' } } },
    })
    expect(await ensureApp(telnyx, HOOK)).toBe('app1')
    expect(sent.at(-1)?.body).toMatchObject(LIMITS)
  })

  test('sets up the app and a limited profile on first use', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [] } },
      'GET /outbound_voice_profiles': { body: { data: [] } },
      'POST /outbound_voice_profiles': { body: { data: { id: 'prof1' } } },
      'PATCH /outbound_voice_profiles/prof1': { body: { data: { id: 'prof1' } } },
      'POST /texml_applications': { body: { data: { id: 'app1' } } },
    })
    expect(await ensureApp(telnyx, HOOK)).toBe('app1')
    expect(sent.find(r => r.path === '/outbound_voice_profiles' && r.method === 'POST')?.body).toMatchObject(LIMITS)
    expect(sent.at(-1)?.body).toMatchObject({
      friendly_name: 'phone-reminders',
      voice_url: HOOK,
      outbound: { outbound_voice_profile_id: 'prof1' },
    })
  })

  test('connects an app that has no profile yet', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [{ id: 'app1' }] } },
      // The one Telnyx makes at sign-up: a trial allows no second.
      'GET /outbound_voice_profiles': { body: { data: [{ id: 'default', name: 'Default' }] } },
      'PATCH /outbound_voice_profiles/default': { body: { data: { id: 'default' } } },
      'PATCH /texml_applications/app1': { body: { data: { id: 'app1' } } },
    })
    await ensureApp(telnyx, HOOK)
    expect(sent.at(-1)?.body).toMatchObject({ outbound: { outbound_voice_profile_id: 'default' } })
  })

  test('picks its own profile when there are several', async () => {
    const { sent, telnyx } = fakeTelnyx({
      'GET /texml_applications': { body: { data: [] } },
      'GET /outbound_voice_profiles': { body: { data: [{ id: 'other', name: 'Other' }, { id: 'ours', name: 'phone-reminders' }] } },
      'PATCH /outbound_voice_profiles/ours': { body: { data: { id: 'ours' } } },
      'POST /texml_applications': { body: { data: { id: 'app1' } } },
    })
    await ensureApp(telnyx, HOOK)
    expect(sent.some(r => r.path.includes('other'))).toBe(false)
  })
})

describe('placeCall', () => {
  const ready = {
    'GET /texml_applications': { body: { data: [APP] } },
    'PATCH /outbound_voice_profiles/prof1': { body: { data: { id: 'prof1' } } },
    'GET /phone_numbers': { body: { data: [{ phone_number: '+13035550100' }] } },
  }
  const call = { to: '+13035550199', message: 'Leave for the airport', attempt: 'abc', hook: HOOK }

  test('calls from the rented number, sending only what Telnyx documents for this endpoint', async () => {
    const { sent, telnyx } = fakeTelnyx({ ...ready, 'POST /texml/calls/app1': { body: { status: 'queued' } } })
    await placeCall(telnyx, call)
    expect(sent.at(-1)?.body).toEqual({
      From: '+13035550100',
      To: '+13035550199',
      Texml: reminderTexml('Leave for the airport', `${HOOK}?attempt=abc`),
    })
  })

  test('says so when there is no rented number', async () => {
    const { telnyx } = fakeTelnyx({ ...ready, 'GET /phone_numbers': { body: { data: [] } } })
    await expect(placeCall(telnyx, call)).rejects.toThrow('no active phone number')
  })

  test("reports Telnyx's error by code and title, leaving out the detail (it can hold phone numbers)", async () => {
    const { telnyx } = fakeTelnyx({
      ...ready,
      'POST /texml/calls/app1': {
        status: 403,
        body: { errors: [{ code: '10038', title: 'Not allowed', detail: '+13035550199 is not verified' }] },
      },
    })
    const error = await placeCall(telnyx, call).catch(e => e)
    expect(error).toBeInstanceOf(Refused)
    expect(error.message).toBe('Telnyx 403: 10038 Not allowed')
  })
})
