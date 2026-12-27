// Rings Gabriel's phone with reminders from private.phone_reminders, through Telnyx.
// pg_cron calls it (private.kick_phone_reminders) when one is due; Telnyx calls it when he presses a key.
//
// It takes no phone number or message from any request: the number is the REMINDER_PHONE_TO
// secret and the message comes from the database, so reaching this URL can't start a call.
import { createClient } from 'npm:@supabase/supabase-js@2'
import { handle } from './handler.ts'
import { placeCall, Refused } from './telnyx.ts'

const env = (name: string) => {
  const value = Deno.env.get(name)
  if (!value) throw new Refused(`${name} is not set`)
  return value
}

const db = createClient(env('SUPABASE_URL'), env('SUPABASE_SERVICE_ROLE_KEY'), { auth: { persistSession: false } })

async function rpc(name: string, args: Record<string, string>) {
  const { data, error } = await db.rpc(name, args)
  if (error) throw new Error(error.message)
  return data
}

Deno.serve(req =>
  handle(
    {
      claim: async secret => (await rpc('claim_phone_reminder', { p_secret: secret }))[0],
      confirm: attempt => rpc('confirm_phone_attempt', { p_attempt: attempt }),
      fail: (attempt, reason) => rpc('fail_phone_attempt', { p_attempt: attempt, p_reason: reason }),
      call: async ({ attempt, message }) =>
        placeCall(
          { apiKey: env('TELNYX_API_KEY') },
          {
            to: env('REMINDER_PHONE_TO'),
            message,
            attempt,
            hook: `${env('SUPABASE_URL')}/functions/v1/phone-reminders`,
          },
        ),
    },
    req,
  ),
)
