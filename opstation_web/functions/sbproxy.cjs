const { Readable } = require('node:stream');

const TARGET = 'https://xgptodkasmytddmdnbtb.supabase.co';
const PREFIX = '/sb';
const ALLOWED = ['/auth/v1/', '/rest/v1/', '/storage/v1/', '/functions/v1/'];
const DROP_REQ = new Set([
  'host', 'connection', 'content-length', 'transfer-encoding', 'keep-alive', 'upgrade',
  'te', 'trailer', 'forwarded', 'via', 'x-cloud-trace-context', 'traceparent',
  'accept-encoding', 'cookie', 'x-forwarded-for', 'x-forwarded-host', 'x-forwarded-proto',
  'x-forwarded-port', 'x-fh-requestid', 'x-appengine-user-ip', 'x-real-ip',
]);
const DROP_RES = new Set([
  'content-encoding', 'content-length', 'transfer-encoding', 'connection', 'keep-alive',
  'set-cookie',
]);

async function readBody(req) {
  if (req.rawBody !== undefined) return req.rawBody;
  const chunks = [];
  for await (const c of req) chunks.push(c);
  return Buffer.concat(chunks);
}

async function handle(req, res) {
  try {
    let url = req.url || '/';
    if (url.startsWith(PREFIX)) url = url.slice(PREFIX.length);
    if (!url.startsWith('/')) url = '/' + url;
    const pathOnly = url.split('?')[0];
    if (!ALLOWED.some((p) => pathOnly.startsWith(p))) {
      res.status(404).json({ error: 'not found' });
      return;
    }
    const headers = {};
    for (const [k, v] of Object.entries(req.headers)) {
      if (DROP_REQ.has(k.toLowerCase())) continue;
      headers[k] = Array.isArray(v) ? v.join(', ') : v;
    }
    headers['accept-encoding'] = 'identity';
    const init = { method: req.method, headers, redirect: 'manual', signal: AbortSignal.timeout(58000) };
    if (req.method !== 'GET' && req.method !== 'HEAD') {
      const body = await readBody(req);
      if (body && body.length) init.body = body;
    }
    const upstream = await fetch(TARGET + url, init);
    res.status(upstream.status);
    upstream.headers.forEach((v, k) => {
      if (!DROP_RES.has(k.toLowerCase())) res.setHeader(k, v);
    });
    res.setHeader('cache-control', 'private, no-store');
    if (!upstream.body || req.method === 'HEAD') {
      res.end();
      return;
    }
    Readable.fromWeb(upstream.body).on('error', () => res.destroy()).pipe(res);
  } catch (e) {
    if (!res.headersSent) {
      res.status(502).json({ error: 'upstream unreachable', detail: String((e && e.message) || e) });
    } else {
      res.end();
    }
  }
}

exports.handle = handle;

if (!process.env.SB_TEST) {
  const { onRequest } = require('firebase-functions/v2/https');
  exports.sbproxy = onRequest(
    {
      region: 'asia-northeast1',
      timeoutSeconds: 60,
      memory: '256MiB',
      minInstances: 1,
      maxInstances: 50,
      cors: false,
      invoker: 'public',
    },
    handle,
  );
}
