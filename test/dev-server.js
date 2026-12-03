// שרת פיתוח מקומי לבדיקות בלבד: מגיש את web/ ומדמה את Supabase (PostgREST RPC + Auth) מעל Postgres מקומי.
// הרצה:  N12_DB=n12ui node test/dev-server.js [port]
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const { rpc, runSql, lit } = require('./pg-rpc');

const PORT = Number(process.argv[2] || process.env.PORT || 8787);
const WEB = path.join(__dirname, '..', 'web');
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml', '.json': 'application/json' };
const DEV_PASSWORD = 'test1234';

const readBody = (req) => new Promise((res) => { let b = ''; req.on('data', (d) => (b += d)); req.on('end', () => res(b)); });
const send = (res, code, obj, headers = {}) => { res.writeHead(code, { 'Content-Type': 'application/json', ...headers }); res.end(obj === null ? '' : JSON.stringify(obj)); };
const mkToken = (sub) => 'dev.' + Buffer.from(sub).toString('base64url');
const subOf = (auth) => { const m = /^Bearer dev\.(.+)$/.exec(auth || ''); return m ? Buffer.from(m[1], 'base64url').toString() : null; };

http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  try {
    if (url.pathname === '/config.js') {
      res.writeHead(200, { 'Content-Type': MIME['.js'] });
      return res.end(`export const SUPABASE_URL='http://localhost:${PORT}'; export const SUPABASE_ANON_KEY='dev-anon-key';`);
    }
    if (url.pathname.startsWith('/rest/v1/rpc/')) {
      const fn = url.pathname.split('/').pop();
      if (!/^[a-z_]+$/.test(fn)) return send(res, 400, { message: 'bad fn' });
      const args = JSON.parse((await readBody(req)) || '{}');
      const sub = subOf(req.headers.authorization);
      if (req.headers.authorization && !sub) return send(res, 401, { message: 'Invalid JWT' });
      try {
        const out = await rpc(fn, args, sub ? { role: 'authenticated', sub } : { role: 'anon' });
        return send(res, 200, out);
      } catch (e) {
        const forbidden = /permission denied|אין הרשאת מנהל|מנהל ראשי/.test(e.message);
        return send(res, forbidden ? 403 : 400, { message: e.message, details: e.detail });
      }
    }
    if (url.pathname === '/auth/v1/token') {
      const body = JSON.parse((await readBody(req)) || '{}');
      let email = body.email;
      if (url.searchParams.get('grant_type') === 'refresh_token') {
        const sub = subOf('Bearer ' + (body.refresh_token || ''));
        if (!sub) return send(res, 400, { error: 'invalid_grant', error_description: 'bad refresh' });
        return send(res, 200, { access_token: mkToken(sub), refresh_token: mkToken(sub), expires_in: 3600, user: { id: sub } });
      }
      const r = await runSql(`select id from auth.users where lower(email)=lower(${lit(email)})`);
      const id = r.out.trim();
      if (!id || body.password !== DEV_PASSWORD) return send(res, 400, { error: 'invalid_grant', error_description: 'Invalid login credentials' });
      return send(res, 200, { access_token: mkToken(id), refresh_token: mkToken(id), expires_in: 3600, user: { id, email } });
    }
    if (url.pathname === '/auth/v1/logout') return send(res, 204, null);
    if (url.pathname === '/auth/v1/user' || url.pathname === '/auth/v1/recover') return send(res, 200, {});

    let p = url.pathname === '/' ? '/index.html' : url.pathname;
    const file = path.normalize(path.join(WEB, p));
    if (!file.startsWith(WEB) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404); return res.end('not found'); }
    res.writeHead(200, { 'Content-Type': MIME[path.extname(file)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
    fs.createReadStream(file).pipe(res);
  } catch (e) { send(res, 500, { message: String(e.message || e) }); }
}).listen(PORT, () => console.log(`dev server http://localhost:${PORT}  (db=${process.env.N12_DB || 'n12'})`));
