const http = require('http');
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');
const { pathToFileURL } = require('url');
const root = __dirname;
const PORT = Number(process.env.PORT) || 8766;
const types = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.sql': 'text/plain; charset=utf-8', '.json': 'application/json', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.svg': 'image/svg+xml', '.webp': 'image/webp', '.ico': 'image/x-icon', '.md': 'text/plain; charset=utf-8' };

let packJob = null;
function loadPack() {
  if (!packJob) {
    packJob = import(pathToFileURL(path.join(root, 'scripts', 'build-health-pack.mjs')).href)
      .then((m) => m.ensurePack())
      .finally(() => { packJob = null; });
  }
  return packJob;
}

function send(res, code, body, type) {
  res.writeHead(code, { 'Content-Type': type || 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' });
  res.end(body);
}

const server = http.createServer((req, res) => {
  let urlPath;
  try {
    urlPath = decodeURIComponent((req.url || '/').split('?')[0]);
  } catch (e) {
    return send(res, 400, 'Bad request');
  }
  if (urlPath.includes('\0')) return send(res, 400, 'Bad request');
  if (req.method !== 'GET' && req.method !== 'HEAD') return send(res, 405, 'Method not allowed');

  if (urlPath === '/api/health-pack') {
    loadPack().then((file) => {
      if (!file) return send(res, 404, '{"error":"No local rate bundle"}', types['.json']);
      res.writeHead(200, { 'Content-Type': types['.json'], 'Content-Encoding': 'gzip', 'Cache-Control': 'no-store' });
      fs.createReadStream(file).on('error', () => res.destroy()).pipe(zlib.createGzip()).pipe(res);
    }).catch((e) => send(res, 503, JSON.stringify({ error: e.message }), types['.json']));
    return;
  }

  const file = path.resolve(root, '.' + path.sep + (urlPath === '/' ? 'index.html' : urlPath));
  const rel = path.relative(root, file);
  if (rel.startsWith('..') || path.isAbsolute(rel) || rel.split(/[\\/]/).some((part) => part.startsWith('.'))) {
    return send(res, 403, '');
  }
  if (/health_premium_rates|health_rider_rates/i.test(file) || (/^data[\\/]/i.test(rel) && /\.(csv|json)$/i.test(file))) {
    return send(res, 403, 'Rate dumps are disk-only');
  }
  fs.readFile(file, (err, data) => {
    if (err) return send(res, 404, 'Not found');
    send(res, 200, req.method === 'HEAD' ? undefined : data, types[path.extname(file).toLowerCase()] || 'application/octet-stream');
  });
});
server.on('error', (e) => {
  console.error(e.code === 'EADDRINUSE' ? 'Port ' + PORT + ' is already in use.' : e.message);
  process.exit(1);
});
server.listen(PORT, '127.0.0.1', () => console.log('listening ' + PORT));
