// קורא לפונקציות ה-RPC של Postgres המקומי בדיוק כפי ש-PostgREST (Supabase) היה קורא להן:
// תחת תפקיד anon / authenticated, עם ה-JWT sub המתאים. משמש גם לבדיקות וגם לשרת הפיתוח המקומי.
const { spawn } = require('node:child_process');

const DB = process.env.N12_DB || 'n12';

function lit(v) {
  if (v === null || v === undefined) return 'null';
  if (typeof v === 'number' || typeof v === 'boolean') return String(v);
  if (typeof v === 'object') return `'${JSON.stringify(v).replace(/'/g, "''")}'::jsonb`;
  return `'${String(v).replace(/'/g, "''")}'`;
}

function runSql(sql) {
  return new Promise((resolve) => {
    const p = spawn('runuser', ['-u', 'postgres', '--', 'psql', '-X', '-At', '-q', '-d', DB, '-v', 'ON_ERROR_STOP=1']);
    let out = '', err = '';
    p.stdout.on('data', (d) => (out += d));
    p.stderr.on('data', (d) => (err += d));
    p.on('close', (code) => resolve({ code, out, err }));
    p.stdin.end(sql);
  });
}

// role: 'anon' | 'authenticated' ; sub: uuid של משתמש Supabase Auth (למנהלים)
async function rpc(fn, args = {}, { role = 'anon', sub = null } = {}) {
  const named = Object.entries(args).map(([k, v]) => `${k} => ${lit(v)}`).join(', ');
  const sql = `begin;
set local role ${role};
${sub ? `set local request.jwt.claim.sub = '${sub}';` : ''}
select ${fn}(${named});
commit;`;
  const { code, out, err } = await runSql(sql);
  if (code !== 0) {
    const m = err.match(/ERROR:\s+(.*)/);
    const d = err.match(/DETAIL:\s+(.*)/);
    const e = new Error(m ? m[1].trim() : err.trim());
    e.detail = d ? d[1].trim() : null;
    e.raw = err;
    throw e;
  }
  const text = out.trim();
  if (!text) return null;
  try { return JSON.parse(text); } catch { return text; }
}

module.exports = { rpc, runSql, lit };
