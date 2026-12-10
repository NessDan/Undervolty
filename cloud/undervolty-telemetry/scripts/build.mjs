import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..');
const outRoot = path.join(rootDir, '.cloudflare', 'output', 'v0');
const workerDir = path.join(outRoot, 'workers', 'default');
const bundleDir = path.join(workerDir, 'bundle');

// Read D1 database_id from wrangler.jsonc (strip comments safely)
const wranglerRaw = fs.readFileSync(path.join(rootDir, 'wrangler.jsonc'), 'utf8');
const wranglerJson = JSON.parse(wranglerRaw.replace(/^\s*\/\/.*$/gm, ''));
const d1 = (wranglerJson.d1_databases || [])[0];
if (!d1 || !d1.database_id) {
  throw new Error('Missing d1_databases[0].database_id in wrangler.jsonc');
}

fs.rmSync(outRoot, { recursive: true, force: true });
fs.mkdirSync(bundleDir, { recursive: true });

const rootConfig = {
  buildContext: {
    isPreview: false,
  },
};

const srcDir = path.join(rootDir, 'src');
const srcFiles = fs.readdirSync(srcDir).filter((f) => f.endsWith('.mjs')).sort();
const modules = {};
for (const file of srcFiles) {
  modules[file] = { type: 'esm' };
}

const workerConfig = {
  name: wranglerJson.name || 'undervolty-api',
  compatibilityDate: wranglerJson.compatibility_date || '2025-12-01',
  workersDev: true,
  env: {
    [d1.binding || 'DB']: {
      type: 'd1',
      id: d1.database_id,
      name: d1.database_name || 'undervolty-telemetry',
    },
  },
  manifest: {
    type: 'complete',
    mainModule: 'index.mjs',
    modules,
  },
};

fs.writeFileSync(path.join(outRoot, 'config.json'), JSON.stringify(rootConfig, null, 2));
fs.writeFileSync(path.join(workerDir, 'worker.config.json'), JSON.stringify(workerConfig, null, 2));
for (const file of srcFiles) {
  fs.copyFileSync(path.join(srcDir, file), path.join(bundleDir, file));
}

console.log('Built Undervolty Cloudflare Worker output (' + srcFiles.join(', ') + ') ->', outRoot);
