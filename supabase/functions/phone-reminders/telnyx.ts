// Places a call through Telnyx that reads a reminder aloud.
// Kept free of Deno and database code so it can be tested with `bun test`.

export type Telnyx = {
  apiKey: string
  fetcher?: (url: string, init?: RequestInit) => Promise<Response>
}

export type Call = {
  to: string
  message: string
  /** Unguessable id that Telnyx hands back with the call's result. */
  attempt: string
  /** This function's own public URL. */
  hook: string
}

const API = 'https://api.telnyx.com/v2'
const APP_NAME = 'phone-reminders'

const RING_SECONDS = 20 // most voicemail picks up later than this
const MAX_CALL_SECONDS = 90

// A second line of defence if the API key or this function is ever misused.
const SPENDING_LIMITS = {
  whitelisted_destinations: ['US'],
  concurrent_call_limit: 1,
  daily_spend_limit: '0.50',
  daily_spend_limit_enabled: true,
}

const RESULTS = ['completed', 'busy', 'no-answer', 'canceled', 'failed']

/** The final result in a Telnyx status callback, or null if it isn't one. */
export const callResult = (status: unknown) => RESULTS.find(result => result === status) ?? null

const escapeXml = (text: string) =>
  text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')

export function reminderTexml(message: string) {
  const say = (text: string) => `<Say voice="Polly.Joanna">${escapeXml(text)}</Say>`
  return `<Response><Pause length="1"/>${say(`This is your reminder: ${message}`)}<Pause length="1"/>${say(`Again: ${message}`)}</Response>`
}

async function request(telnyx: Telnyx, method: string, path: string, body?: unknown) {
  const send = telnyx.fetcher ?? fetch
  const response = await send(API + path, {
    method,
    headers: { Authorization: `Bearer ${telnyx.apiKey}`, 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const reply = await response.json().catch(() => null)
  if (!response.ok) {
    // Telnyx's `detail` can quote phone numbers, so only the code and title are kept.
    const error = reply?.errors?.[0]
    throw new Error(`Telnyx ${response.status}: ${error?.code ?? ''} ${error?.title ?? 'no reason given'}`)
  }
  return reply
}

async function ensureProfile(telnyx: Telnyx): Promise<string> {
  const profiles = (await request(telnyx, 'GET', '/outbound_voice_profiles')).data
  const path = '/outbound_voice_profiles'
  const saved = profiles.length
    ? await request(telnyx, 'PATCH', `${path}/${profiles[0].id}`, { name: APP_NAME, ...SPENDING_LIMITS })
    : await request(telnyx, 'POST', path, { name: APP_NAME, ...SPENDING_LIMITS })
  return saved.data.id
}

/** The id of the Telnyx app that places the calls, set up on first use. */
export async function ensureApp(telnyx: Telnyx, hook: string): Promise<string> {
  const query = `?filter[friendly_name]=${APP_NAME}`
  const apps = (await request(telnyx, 'GET', `/texml_applications${query}`)).data
  if (apps.length) return apps[0].id

  const created = await request(telnyx, 'POST', '/texml_applications', {
    friendly_name: APP_NAME,
    voice_url: hook, // required by Telnyx; each call carries its own instructions instead
    outbound: { outbound_voice_profile_id: await ensureProfile(telnyx) },
  })
  return created.data.id
}

async function rentedNumber(telnyx: Telnyx): Promise<string> {
  const numbers = (await request(telnyx, 'GET', '/phone_numbers?filter[status]=active')).data
  if (!numbers.length) throw new Error('Telnyx has no active phone number on the account')
  return numbers[0].phone_number
}

export async function placeCall(telnyx: Telnyx, call: Call) {
  const app = await ensureApp(telnyx, call.hook)
  await request(telnyx, 'POST', `/texml/calls/${app}`, {
    From: await rentedNumber(telnyx),
    To: call.to,
    Texml: reminderTexml(call.message),
    Timeout: RING_SECONDS,
    TimeLimit: MAX_CALL_SECONDS,
    StatusCallback: `${call.hook}?attempt=${call.attempt}`,
  })
}
