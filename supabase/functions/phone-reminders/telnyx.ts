// Places a call through Telnyx that reads a reminder aloud.
// Kept free of Deno and database code so it can be tested with `bun test`.

export type Telnyx = {
  apiKey: string
  fetcher?: (url: string, init?: RequestInit) => Promise<Response>
}

export type Call = {
  to: string
  message: string
  /** Unguessable id that comes back when the person presses a key. */
  attempt: string
  /** This function's own public URL. */
  hook: string
}

const API = 'https://api.telnyx.com/v2'
const APP_NAME = 'phone-reminders'

// Caps a bug in this code. They don't protect a leaked API key, which could lift them: that is what
// keeping a small prepaid balance with auto-recharge off is for.
const SPENDING_LIMITS = {
  whitelisted_destinations: ['US'],
  concurrent_call_limit: 1,
  daily_spend_limit: '0.50',
  daily_spend_limit_enabled: true,
}

const escapeXml = (text: string) =>
  text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')

/** What the call says. Pressing any key sends it to `confirmUrl`; voicemail presses none. */
export function reminderTexml(message: string, confirmUrl: string) {
  const say = (text: string) => `<Say voice="Polly.Joanna">${escapeXml(text)}</Say>`
  return [
    `<Response><Gather action="${escapeXml(confirmUrl)}" numDigits="1" timeout="5"><Pause length="1"/>`,
    say(`This is your reminder: ${message}. Press 1 to confirm.`),
    '<Pause length="1"/>',
    say(`Again: ${message}. Press 1 to confirm, or I will call back.`),
    '</Gather></Response>',
  ].join('')
}

export const CONFIRMED_TEXML = '<Response><Say voice="Polly.Joanna">Thank you. Goodbye.</Say><Hangup/></Response>'

/** Telnyx answered and said no, so the call was certainly not placed. */
export class Refused extends Error {}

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
    throw new Refused(`Telnyx ${response.status}: ${error?.code ?? ''} ${error?.title ?? 'no reason given'}`)
  }
  return reply
}

type Profile = { id: string; name: string }

/** Finds or creates the profile that carries the spending limits. A trial account allows only one. */
async function ensureProfile(telnyx: Telnyx): Promise<string> {
  const profiles: Profile[] = (await request(telnyx, 'GET', '/outbound_voice_profiles')).data
  const ours = profiles.find(profile => profile.name === APP_NAME)
  const onlyOne = profiles.length === 1 ? profiles[0] : undefined
  const existing = ours ?? onlyOne
  if (existing) return existing.id
  const created = await request(telnyx, 'POST', '/outbound_voice_profiles', { name: APP_NAME, ...SPENDING_LIMITS })
  return created.data.id
}

/** The id of the Telnyx app that places the calls. Set up on first use, and its limits re-applied on every use. */
export async function ensureApp(telnyx: Telnyx, hook: string): Promise<string> {
  const apps = (await request(telnyx, 'GET', `/texml_applications?filter[friendly_name]=${APP_NAME}`)).data
  const profile = apps[0]?.outbound?.outbound_voice_profile_id ?? (await ensureProfile(telnyx))
  await request(telnyx, 'PATCH', `/outbound_voice_profiles/${profile}`, { name: APP_NAME, ...SPENDING_LIMITS })

  const app = {
    friendly_name: APP_NAME,
    voice_url: hook, // required by Telnyx; each call carries its own instructions instead
    outbound: { outbound_voice_profile_id: profile },
  }
  if (!apps.length) return (await request(telnyx, 'POST', '/texml_applications', app)).data.id
  if (!apps[0].outbound?.outbound_voice_profile_id) {
    await request(telnyx, 'PATCH', `/texml_applications/${apps[0].id}`, app)
  }
  return apps[0].id
}

async function rentedNumber(telnyx: Telnyx): Promise<string> {
  const numbers = (await request(telnyx, 'GET', '/phone_numbers?filter[status]=active')).data
  if (!numbers.length) throw new Refused('Telnyx has no active phone number on the account')
  return numbers[0].phone_number
}

/**
 * Rings `call.to`. Only the settings Telnyx documents for this endpoint are used, so nothing relies on
 * it reporting back: an unconfirmed call is noticed by the database instead (private.kick_phone_reminders).
 */
export async function placeCall(telnyx: Telnyx, call: Call) {
  const app = await ensureApp(telnyx, call.hook)
  await request(telnyx, 'POST', `/texml/calls/${app}`, {
    From: await rentedNumber(telnyx),
    To: call.to,
    Texml: reminderTexml(call.message, `${call.hook}?attempt=${call.attempt}`),
  })
}
