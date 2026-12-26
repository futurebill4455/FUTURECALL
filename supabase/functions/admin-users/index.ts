import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers':
    'authorization, x-client-info, apikey, content-type, x-retry-count, traceparent, tracestate, baggage',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

function secretKey() {
  const bundled = Deno.env.get('SUPABASE_SECRET_KEYS')
  if (bundled) {
    try {
      const parsed = JSON.parse(bundled)
      if (parsed?.default) return parsed.default as string
    } catch {
      // Fall through to the legacy service role key.
    }
  }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || ''
}

function publishableKey() {
  const bundled = Deno.env.get('SUPABASE_PUBLISHABLE_KEYS')
  if (bundled) {
    try {
      const parsed = JSON.parse(bundled)
      if (parsed?.default) return parsed.default as string
    } catch {
      // Fall through to the legacy anon key.
    }
  }
  return Deno.env.get('SUPABASE_ANON_KEY') || ''
}

function crmEmail(username: string) {
  return `${username.trim().toLowerCase()}@crm.local`
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })
  if (req.method !== 'POST') return json({ error: 'Method not allowed' }, 405)

  const url = Deno.env.get('SUPABASE_URL') || ''
  const service = secretKey()
  const anon = publishableKey()
  if (!url || !service || !anon) return json({ error: 'Function is missing Supabase keys' }, 500)

  const authHeader = req.headers.get('Authorization') || ''
  const jwt = authHeader.replace(/^Bearer\s+/i, '')
  if (!jwt) return json({ error: 'Missing session' }, 401)

  const userClient = createClient(url, anon, {
    global: { headers: { Authorization: `Bearer ${jwt}` } },
  })
  const admin = createClient(url, service)

  const { data: userData, error: userError } = await userClient.auth.getUser(jwt)
  if (userError || !userData.user) return json({ error: 'Invalid session' }, 401)

  const { data: actor, error: actorError } = await admin
    .from('profiles')
    .select('id, role, active, username')
    .eq('id', userData.user.id)
    .single()
  if (actorError) return json({ error: actorError.message }, 500)
  if (!actor || actor.role !== 'admin' || !actor.active) {
    return json({ error: 'Admin only' }, 403)
  }

  let body: Record<string, unknown>
  try {
    body = await req.json()
  } catch {
    return json({ error: 'Invalid JSON' }, 400)
  }

  const action = String(body.action || '')

  try {
    if (action === 'create') {
      const username = String(body.username || '').trim().toLowerCase()
      const password = String(body.password || '')
      const role = String(body.role || 'caller')
      const full_name = String(body.full_name || '').trim()
      const phone = String(body.phone || '').trim()
      const active = body.active !== false
      if (!/^[a-z0-9._-]{3,32}$/.test(username)) return json({ error: 'Username must be 3-32 letters, numbers, dot, underscore, or hyphen' }, 400)
      if (password.length < 6) return json({ error: 'Password must be at least 6 characters' }, 400)
      if (!['admin', 'caller'].includes(role)) return json({ error: 'Role must be admin or caller' }, 400)

      const { data: created, error: createError } = await admin.auth.admin.createUser({
        email: crmEmail(username),
        password,
        email_confirm: true,
      })
      if (createError || !created.user) return json({ error: createError?.message || 'Could not create user' }, 400)

      const { error: profileError } = await admin.from('profiles').update({
        username,
        full_name: full_name || username,
        phone: phone || null,
        role,
        active,
      }).eq('id', created.user.id)
      if (profileError) return json({ error: profileError.message }, 400)
      return json({ ok: true, id: created.user.id })
    }

    if (action === 'update') {
      const id = String(body.id || '')
      if (!id) return json({ error: 'Missing user id' }, 400)
      const patch: Record<string, unknown> = {}
      if (body.full_name !== undefined) patch.full_name = String(body.full_name || '').trim()
      if (body.phone !== undefined) patch.phone = String(body.phone || '').trim() || null
      if (body.role !== undefined) {
        const role = String(body.role)
        if (!['admin', 'caller'].includes(role)) return json({ error: 'Role must be admin or caller' }, 400)
        patch.role = role
      }
      if (body.active !== undefined) patch.active = Boolean(body.active)
      if (body.username !== undefined) {
        const username = String(body.username || '').trim().toLowerCase()
        if (!/^[a-z0-9._-]{3,32}$/.test(username)) return json({ error: 'Invalid username' }, 400)
        const { error: emailError } = await admin.auth.admin.updateUserById(id, { email: crmEmail(username) })
        if (emailError) return json({ error: emailError.message }, 400)
        patch.username = username
      }
      if (id === actor.id && patch.active === false) return json({ error: 'You cannot deactivate your own admin account' }, 400)
      if (id === actor.id && patch.role === 'caller') return json({ error: 'You cannot remove your own admin role' }, 400)

      const { error: profileError } = await admin.from('profiles').update(patch).eq('id', id)
      if (profileError) return json({ error: profileError.message }, 400)
      return json({ ok: true })
    }

    if (action === 'reset_password') {
      const id = String(body.id || '')
      const password = String(body.password || '')
      if (!id) return json({ error: 'Missing user id' }, 400)
      if (password.length < 6) return json({ error: 'Password must be at least 6 characters' }, 400)
      const { error } = await admin.auth.admin.updateUserById(id, { password })
      if (error) return json({ error: error.message }, 400)
      return json({ ok: true })
    }

    if (action === 'delete') {
      const id = String(body.id || '')
      const reassign_to = body.reassign_to ? String(body.reassign_to) : null
      if (!id) return json({ error: 'Missing user id' }, 400)
      if (id === actor.id) return json({ error: 'You cannot delete your own account' }, 400)

      const { data: target } = await admin.from('profiles').select('id, role').eq('id', id).single()
      if (!target) return json({ error: 'User not found' }, 404)
      if (target.role === 'admin') {
        const { count } = await admin.from('profiles').select('id', { count: 'exact', head: true }).eq('role', 'admin').eq('active', true)
        if ((count || 0) <= 1) return json({ error: 'Cannot delete the last active admin' }, 400)
      }

      const { error: leadError } = await admin.from('leads').update({ assigned_to: reassign_to }).eq('assigned_to', id)
      if (leadError) return json({ error: leadError.message }, 400)

      const { error: deleteError } = await admin.auth.admin.deleteUser(id)
      if (deleteError) return json({ error: deleteError.message }, 400)
      return json({ ok: true })
    }

    return json({ error: 'Unknown action' }, 400)
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error)
    return json({ error: message }, 500)
  }
})
