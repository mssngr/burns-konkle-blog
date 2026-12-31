// Decides what a request to this function means. Free of Deno and database code, like telnyx.ts.
import { Refused } from './telnyx.ts'

type Reminder = { attempt: string; message: string }

export type Backend = {
  /** Hands over one due reminder, or none. Throws 'forbidden' if the secret is wrong. */
  claim: (secret: string) => Promise<Reminder | undefined>
  confirm: (attempt: string) => Promise<void>
  fail: (attempt: string, reason: string) => Promise<void>
  call: (reminder: Reminder) => Promise<void>
}

/** Silent, because Telnyx repeats its automated-call notice whenever a call starts speaking again. */
const hangUp = () =>
  new Response('<Response><Hangup/></Response>', { headers: { 'Content-Type': 'application/xml' } })

/** Real calls report by GET, in the query string. A setting of the Telnyx calling app can make it a POSTed form. */
async function pressedDigits(req: Request) {
  const fields = req.method === 'GET' ? new URL(req.url).searchParams : await req.formData()
  return fields.get('Digits')
}

/** A key was pressed during a call. The attempt id is known only to Telnyx and to the database. */
async function handleKeyPress(backend: Backend, req: Request, attempt: string) {
  if (await pressedDigits(req)) await backend.confirm(attempt)
  return hangUp()
}

async function callDueReminder(backend: Backend, req: Request) {
  const due = await backend.claim(req.headers.get('x-cron-secret') ?? '')
  if (!due) return Response.json({ called: false })
  try {
    await backend.call(due)
    return Response.json({ called: true })
  } catch (error) {
    console.error('phone-reminders: call not placed:', (error as Error).message)
    // After a dropped connection the phone may be ringing already, so only a clear refusal is a failure.
    // Anything else is left to the database, which tries again if nobody confirms.
    if (error instanceof Refused) await backend.fail(due.attempt, error.message)
    return Response.json({ called: false }, { status: 502 })
  }
}

export async function handle(backend: Backend, req: Request): Promise<Response> {
  const attempt = new URL(req.url).searchParams.get('attempt')
  try {
    return attempt ? await handleKeyPress(backend, req, attempt) : await callDueReminder(backend, req)
  } catch (error) {
    const { message } = error as Error
    if (message === 'forbidden') return new Response('forbidden', { status: 403 })
    console.error('phone-reminders:', message)
    return new Response('error', { status: 500 })
  }
}
