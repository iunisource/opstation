// PIN sign-in. Deploy WITHOUT jwt verification (the caller has no session yet):
//   supabase functions deploy pin-login --no-verify-jwt
// The app sends { device, pin }. The database checks the PIN against the users registered on that phone
// (SQL 515, with lockouts). On success this returns a one-time sign-in token the app exchanges for a session.
import { serve } from 'https://deno.land/std@0.168.0/http/server.ts'
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const SUPABASE_URL = Deno.env.get('SUPABASE_URL')!
const SERVICE_KEY = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}
const reply = (body: unknown) =>
  new Response(JSON.stringify(body), { status: 200, headers: { ...cors, 'Content-Type': 'application/json' } })

serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors })
  if (req.method !== 'POST') return reply({ ok: false, message: 'Not allowed.' })
  try {
    const { device, pin } = await req.json()
    const admin = createClient(SUPABASE_URL, SERVICE_KEY)
    const { data, error } = await admin.rpc('_pin_verify', { p_device: String(device ?? ''), p_pin: String(pin ?? '') })
    if (error) return reply({ ok: false, message: 'Could not check the PIN. Try again.' })
    if (!data?.ok) {
      if (data?.reason === 'locked') {
        return reply({ ok: false, message: `Too many wrong PINs. Try again in ${data.minutes ?? 15} minutes, or sign in with email and password.` })
      }
      const left = data?.left
      return reply({ ok: false, message: left && left > 0 ? `Wrong PIN. ${left} ${left === 1 ? 'try' : 'tries'} left.` : 'Wrong PIN.' })
    }
    const { data: link, error: linkErr } = await admin.auth.admin.generateLink({ type: 'magiclink', email: data.email })
    const tokenHash = link?.properties?.hashed_token
    if (linkErr || !tokenHash) return reply({ ok: false, message: 'Could not sign in. Use email and password.' })
    return reply({ ok: true, email: data.email, token_hash: tokenHash })
  } catch (_e) {
    return reply({ ok: false, message: 'Could not sign in. Try again.' })
  }
})
