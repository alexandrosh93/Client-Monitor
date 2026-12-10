// Exact version: a new supabase-js release can't change this function without a redeploy.
import { createClient } from 'npm:@supabase/supabase-js@2.119.2';

const allowedOrigin = 'https://alexandrosh93.github.io';
const MIN_PASSWORD = 8;
const cors = (origin: string | null) => ({
  'Access-Control-Allow-Origin': origin === allowedOrigin ? origin : allowedOrigin,
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Content-Type': 'application/json',
  'Vary': 'Origin',
});
const reply = (body: unknown, status = 200, origin: string | null = null) =>
  new Response(JSON.stringify(body), { status, headers: cors(origin) });
const clean = (value: unknown, max: number) => typeof value === 'string' ? value.trim().slice(0, max) : '';
const USERNAME_RE = /^[a-zA-Z0-9._@-]{1,100}$/;
const EMAIL_RE = /^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/;
// Identity lives in app_metadata (only this function can change it); user_metadata is user-editable.
const nameOf = (u: any) => clean(u?.app_metadata?.username, 100) || (u?.email || '').split('@')[0];
const fullNameOf = (u: any) => clean(u?.app_metadata?.full_name, 200) || clean(u?.user_metadata?.full_name, 200);

Deno.serve(async (req) => {
  const origin = req.headers.get('Origin');
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors(origin) });
  if (req.method !== 'POST') return reply({ error: 'Method not allowed.' }, 405, origin);
  if (origin && origin !== allowedOrigin) return reply({ error: 'Origin not allowed.' }, 403, origin);

  try {
    const url = Deno.env.get('SUPABASE_URL') || '';
    const anonKey = Deno.env.get('SUPABASE_ANON_KEY') || '';
    const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '';
    const authorization = req.headers.get('Authorization') || '';
    if (!url || !anonKey || !serviceKey || !authorization.startsWith('Bearer ')) {
      return reply({ error: 'Authentication is required.' }, 401, origin);
    }

    const callerClient = createClient(url, anonKey, {
      global: { headers: { Authorization: authorization } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: callerData, error: callerError } = await callerClient.auth.getUser();
    const caller = callerData.user;
    if (callerError || !caller) return reply({ error: 'Your session has expired. Sign in again.' }, 401, origin);
    if (caller.app_metadata?.role !== 'admin') return reply({ error: 'Administrator access is required.' }, 403, origin);

    const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const body = await req.json().catch(() => ({}));
    const action = clean(body.action, 40);

    const { data: listData, error: listError } = await admin.auth.admin.listUsers({ page: 1, perPage: 1000 });
    if (listError) throw listError;
    const users = listData.users;
    const adminCount = users.filter((u) => u.app_metadata?.role === 'admin').length;
    // A username is taken if it equals another account's username OR its sign-in name (the part of the
    // email before the @), because the login lookup accepts both.
    const usernameTaken = (name: string, exceptId = '') => {
      const n = name.toLowerCase();
      return users.some((u) => u.id !== exceptId &&
        (nameOf(u).toLowerCase() === n || (u.email || '').toLowerCase() === n + '@avps.local'));
    };
    // Written with the service role, so the log entry can't be forged or skipped by the browser.
    const log = (detail: string) => admin.from('audit_log').insert({
      ts: new Date().toISOString(), user: nameOf(caller), action: 'User', target: nameOf(caller), detail: detail.slice(0, 500),
    }).then(() => undefined, () => undefined);

    if (action === 'list') {
      return reply({ users: users.map((user) => ({
        id: user.id,
        email: user.email || '',
        username: nameOf(user),
        full_name: fullNameOf(user),
        role: user.app_metadata?.role === 'admin' ? 'admin' : 'user',
        created_at: user.created_at,
      })) }, 200, origin);
    }

    if (action === 'create') {
      const username = clean(body.username, 100);
      const fullName = clean(body.full_name, 200);
      const password = typeof body.password === 'string' ? body.password : '';
      const role = body.role === 'admin' ? 'admin' : 'user';
      if (!username || !fullName || !USERNAME_RE.test(username)) return reply({ error: 'Enter a valid username and full name.' }, 400, origin);
      if (usernameTaken(username)) return reply({ error: 'That username is already in use.' }, 400, origin);
      if (password.length < MIN_PASSWORD) return reply({ error: `Password must be at least ${MIN_PASSWORD} characters.` }, 400, origin);
      const email = username.includes('@') ? username.toLowerCase() : username.toLowerCase() + '@avps.local';
      const { data, error } = await admin.auth.admin.createUser({
        email, password, email_confirm: true,
        user_metadata: { username, full_name: fullName },
        app_metadata: { role, username, full_name: fullName },
      });
      if (error) throw error;
      await log(`Created user: ${username} (${role})`);
      return reply({ user_id: data.user.id }, 200, origin);
    }

    if (action === 'update') {
      const userId = clean(body.user_id, 80);
      const username = clean(body.username, 100);
      const fullName = clean(body.full_name, 200);
      const email = clean(body.email, 320).toLowerCase();
      const password = typeof body.password === 'string' ? body.password : '';
      const role = body.role === 'admin' ? 'admin' : 'user';
      const target = users.find((u) => u.id === userId);
      if (!target) return reply({ error: 'User not found.' }, 404, origin);
      if (!username || !fullName || !email) return reply({ error: 'Username, full name and email are required.' }, 400, origin);
      if (!USERNAME_RE.test(username)) return reply({ error: 'Enter a valid username.' }, 400, origin);
      if (!EMAIL_RE.test(email)) return reply({ error: 'Enter a valid email address.' }, 400, origin);
      if (usernameTaken(username, userId)) return reply({ error: 'That username is already in use.' }, 400, origin);
      if (password && password.length < MIN_PASSWORD) return reply({ error: `Password must be at least ${MIN_PASSWORD} characters.` }, 400, origin);
      if (userId === caller.id && role !== 'admin') return reply({ error: 'You cannot remove your own administrator access.' }, 400, origin);
      if (target.app_metadata?.role === 'admin' && role !== 'admin' && adminCount <= 1) {
        return reply({ error: 'There must be at least one administrator.' }, 400, origin);
      }
      const attributes: Record<string, unknown> = {
        email, email_confirm: true,
        user_metadata: { username, full_name: fullName },
        app_metadata: { ...(target.app_metadata || {}), role, username, full_name: fullName },
      };
      if (password) attributes.password = password;
      const { error } = await admin.auth.admin.updateUserById(userId, attributes);
      if (error) throw error;
      const changes = [
        nameOf(target) !== username ? `username ${nameOf(target)} → ${username}` : '',
        (target.email || '') !== email ? 'email changed' : '',
        (target.app_metadata?.role === 'admin' ? 'admin' : 'user') !== role ? `role → ${role}` : '',
        password ? 'password reset' : '',
      ].filter(Boolean).join(', ');
      await log(`Updated user: ${username}${changes ? ' (' + changes + ')' : ''}`);
      return reply({ ok: true }, 200, origin);
    }

    if (action === 'delete') {
      const userId = clean(body.user_id, 80);
      const target = users.find((u) => u.id === userId);
      if (!userId || !target) return reply({ error: 'User not found.' }, 404, origin);
      if (userId === caller.id) return reply({ error: 'You cannot delete your own account.' }, 400, origin);
      if (target.app_metadata?.role === 'admin' && adminCount <= 1) {
        return reply({ error: 'There must be at least one administrator.' }, 400, origin);
      }
      const { error } = await admin.auth.admin.deleteUser(userId, false);
      if (error) throw error;
      await log(`Deleted user: ${nameOf(target)}`);
      return reply({ ok: true }, 200, origin);
    }

    return reply({ error: 'Unknown user-management action.' }, 400, origin);
  } catch (error) {
    console.error('admin-users error', error);
    // Only administrators get this far, so the auth error text (e.g. "email already registered") is safe to show.
    const message = error instanceof Error ? error.message : 'User management failed.';
    return reply({ error: message.slice(0, 300) }, 400, origin);
  }
});
