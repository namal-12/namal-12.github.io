// לקוח קל ל-Supabase ללא תלות בספריות חיצוניות: RPC + התחברות מנהלים (Supabase Auth).
import { SUPABASE_URL, SUPABASE_ANON_KEY } from '../config.js';

export const isConfigured = !/YOUR-/.test(SUPABASE_URL) && !/YOUR-/.test(SUPABASE_ANON_KEY);

export class ApiError extends Error {
  constructor(message, { detail = null, status = 0, code = null } = {}) {
    super(message);
    this.detail = detail; this.status = status; this.code = code;
  }
  get sessionExpired() { return this.detail === 'session_expired'; }
}

async function request(path, { method = 'POST', body, bearer, headers = {} } = {}) {
  let res;
  try {
    res = await fetch(SUPABASE_URL + path, {
      method,
      headers: {
        apikey: SUPABASE_ANON_KEY,
        'Content-Type': 'application/json',
        ...(bearer ? { Authorization: 'Bearer ' + bearer } : {}),
        ...headers,
      },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
  } catch {
    throw new ApiError('אין חיבור לשרת. בדקו את חיבור האינטרנט ונסו שוב.', { status: 0 });
  }
  const text = await res.text();
  let data = null;
  if (text) { try { data = JSON.parse(text); } catch { data = text; } }
  if (!res.ok) {
    const msg = (data && (data.message || data.msg || data.error_description || data.error)) || 'אירעה שגיאה בשרת';
    throw new ApiError(msg, { detail: data && data.details, status: res.status, code: data && (data.code || data.error_code) });
  }
  return data;
}

// ---------------------------------------------------------------- דיירים (ללא התחברות Supabase)
export const rpc = (fn, args = {}) => request(`/rest/v1/rpc/${fn}`, { body: args });

// ---------------------------------------------------------------- מנהלים
const SESSION_KEY = 'n12_admin_session';
let session = null;
try { session = JSON.parse(localStorage.getItem(SESSION_KEY) || 'null'); } catch { session = null; }

function saveSession(s) {
  session = s;
  try { s ? localStorage.setItem(SESSION_KEY, JSON.stringify(s)) : localStorage.removeItem(SESSION_KEY); } catch { /* ignore */ }
}
function fromAuth(d) {
  return { access_token: d.access_token, refresh_token: d.refresh_token,
           expires_at: Date.now() + (d.expires_in || 3600) * 1000, email: d.user && d.user.email };
}

export const adminAuth = {
  get session() { return session; },
  get email() { return session && session.email; },
  // מימוש קישור איפוס סיסמה (Supabase מחזיר את הטוקנים ב-#hash)
  adopt(h) {
    const p = new URLSearchParams(h.replace(/^#/, ''));
    if (!p.get('access_token')) return false;
    saveSession({ access_token: p.get('access_token'), refresh_token: p.get('refresh_token'),
                  expires_at: Date.now() + (Number(p.get('expires_in')) || 3600) * 1000, email: null });
    return p.get('type') || true;
  },
  async signIn(email, password) {
    try {
      const d = await request('/auth/v1/token?grant_type=password', { body: { email, password } });
      saveSession(fromAuth(d));
    } catch (e) {
      if (e.status === 400 || e.status === 401) throw new ApiError('האימייל או הסיסמה שגויים', { status: e.status });
      if (e.status === 429) throw new ApiError('יותר מדי ניסיונות. נסו שוב בעוד כמה דקות.', { status: 429 });
      throw e;
    }
  },
  async signOut() {
    const s = session; saveSession(null);
    if (s) { try { await request('/auth/v1/logout', { bearer: s.access_token }); } catch { /* ignore */ } }
  },
  async token() {
    if (!session) throw new ApiError('יש להתחבר', { detail: 'admin_signed_out', status: 401 });
    if (session.expires_at - Date.now() < 60_000) {
      try {
        const d = await request('/auth/v1/token?grant_type=refresh_token', { body: { refresh_token: session.refresh_token } });
        saveSession(fromAuth(d));
      } catch (e) {
        saveSession(null);
        throw new ApiError('פג תוקף ההתחברות, יש להתחבר מחדש', { detail: 'admin_signed_out', status: 401 });
      }
    }
    return session.access_token;
  },
  async changePassword(password) {
    const t = await this.token();
    await request('/auth/v1/user', { method: 'PUT', bearer: t, body: { password } });
  },
  // redirectTo: לאן הקישור במייל יחזיר (חייב להופיע ב-Redirect URLs ב-Supabase, אחרת יחזור ל-Site URL)
  async resetPassword(email, redirectTo) {
    const q = redirectTo ? '?redirect_to=' + encodeURIComponent(redirectTo) : '';
    await request('/auth/v1/recover' + q, { body: { email } });
  },
};

export async function adminRpc(fn, args = {}) {
  const t = await adminAuth.token();
  try {
    return await request(`/rest/v1/rpc/${fn}`, { body: args, bearer: t });
  } catch (e) {
    if (e.status === 401) { saveSession(null); throw new ApiError('פג תוקף ההתחברות, יש להתחבר מחדש', { detail: 'admin_signed_out', status: 401 }); }
    throw e;
  }
}
