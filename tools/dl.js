// SPDX-License-Identifier: GPL-3.0-or-later
// Minimal HTTPS downloader with redirects + Range resume, used to provision the Windows runtime.
// usage: node dl.js URL OUTFILE [--list]
const https = require('https');
const http = require('http');
const fs = require('fs');
const path = require('path');

function get(url, headers = {}, redirects = 0) {
  return new Promise((resolve, reject) => {
    const mod = url.startsWith('http:') ? http : https;
    const req = mod.get(url, { headers: { 'User-Agent': 'idroid-win-port/1.0', ...headers } }, (res) => {
      if (res.statusCode >= 300 && res.statusCode < 400 && res.headers.location && redirects < 8) {
        res.resume();
        const next = new URL(res.headers.location, url).toString();
        resolve(get(next, headers, redirects + 1));
        return;
      }
      resolve(res);
    });
    req.on('error', reject);
    req.setTimeout(60000, () => req.destroy(new Error('timeout')));
  });
}

async function list(url) {
  const res = await get(url);
  let body = '';
  res.setEncoding('utf8');
  for await (const chunk of res) body += chunk;
  const links = [...body.matchAll(/href="([^"]+)"/g)].map((m) => m[1]);
  console.log('status', res.statusCode);
  console.log(links.filter((x) => /qemu-w64-setup|\.zip|\.exe|\.iso|\.tar|\.gz/.test(x)).join('\n'));
}

async function download(url, out) {
  const part = out + '.part';
  let have = fs.existsSync(part) ? fs.statSync(part).size : 0;
  const headers = have > 0 ? { Range: `bytes=${have}-` } : {};
  const res = await get(url, headers);
  if (res.statusCode !== 200 && res.statusCode !== 206) throw new Error(`HTTP ${res.statusCode} for ${url}`);
  if (res.statusCode === 200 && have > 0) {
    fs.rmSync(part, { force: true });
    have = 0;
  }
  const total = Number(res.headers['content-length'] || 0) + have;
  const f = fs.createWriteStream(part, { flags: 'a' });
  let done = have;
  let last = 0;
  for await (const chunk of res) {
    f.write(chunk);
    done += chunk.length;
    const now = Date.now();
    if (now - last > 2000) {
      last = now;
      const pct = total ? ((done / total) * 100).toFixed(1) : '?';
      process.stderr.write(`\r${path.basename(out)} ${(done / 1048576).toFixed(1)} MiB / ${(total / 1048576).toFixed(1)} MiB (${pct}%)   `);
    }
  }
  await new Promise((r) => f.end(r));
  if (total && done !== total) throw new Error(`short download: ${done}/${total}`);
  fs.renameSync(part, out);
  process.stderr.write(`\n${out}: ${(done / 1048576).toFixed(1)} MiB\n`);
}

(async () => {
  const [url, out] = process.argv.slice(2);
  if (!url) {
    console.error('usage: node dl.js URL OUTFILE | node dl.js URL --list');
    process.exit(2);
  }
  if (out === '--list') await list(url);
  else await download(url, out);
})().catch((e) => {
  console.error(e.message || e);
  process.exit(1);
});
