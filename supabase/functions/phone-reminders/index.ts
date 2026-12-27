// Rings Gabriel's phone with reminders from private.phone_reminders, through Telnyx.
// pg_cron calls it (private.kick_phone_reminders) when one is due; Telnyx calls it back with the result.
//
// It takes no phone number or message from any request: the number is the REMINDER_PHONE_TO
// secret and the message comes from the database, so reaching this URL can't start a call.
import { createClient } from 'npm:@supabase/supabase-js@2'
import { callResult, placeCall } from './telnyx.ts'

const env = (name: string) => {
  const value = Deno.env.get(name)
  if (!value) throw new Error(`${name} is not set`)
  return value
}

const db = createClient(env('SUPABASE_URL'), env('SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } })

async function record(attempt: string, result: string) {
  const { error } = await db.rpc('record_phone_attempt', { p_attempt: attempt, p_result: result })
  if (error) throw new Error(error.message)
}

/** Telnyx reports how a call ended. The attempt id is known only to it and to the database. */
async function handleResult(req: Request, attempt: string) {
  const result = callResult((await req.formData()).get('CallStatus'))
  if (result) await record(attempt, result)
  return new Response('ok')
}

async function callDueReminder(req: Request) {
  const { data, error } = await db.rpc('claim_phone_reminder', { p_secret: req.headers.get('x-cron-secret') ?? '' })
  if (error) return new Response('forbidden', { status: 403 })
  const [due] = data
  if (!due) return Response.json({ called: false })

  try {
    await placeCall(
      { apiKey: env('TELNYX_API_KEY') },
      {
        to: env('REMINDER_PHONE_TO'),
        message: due.message,
        attempt: due.attempt,
        hook: `${env('SUPABASE_URL')}/functions/v1/phone-reminders`,
      },
    )
    return Response.json({ called: true })
  } catch (e) {
    await record(due.attempt, (e as Error).message)
    return Response.json({ called: false }, { status: 502 })
  }
}

Deno.serve(req => {
  const attempt = new URL(req.url).searchParams.get('attempt')
  return attempt ? handleResult(req, attempt) : callDueReminder(req)
})
