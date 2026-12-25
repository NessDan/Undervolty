import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';

import worker from '../src/index.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..');
const schemaSql = fs.readFileSync(path.join(rootDir, 'schema.sql'), 'utf8');

/**
 * Lightweight Cloudflare D1 adapter backed by real in-memory SQLite (node:sqlite)
 * so every SQL statement, constraint, index, and batch() call is exercised verbatim.
 */
function createMockD1({ withBatch = true } = {}) {
  const sqlite = new DatabaseSync(':memory:');
  sqlite.exec(schemaSql);

  class PreparedStatement {
    constructor(sql, params = []) {
      this.sql = sql;
      this.params = params;
    }
    bind(...params) {
      return new PreparedStatement(this.sql, params);
    }
    async all() {
      const stmt = sqlite.prepare(this.sql);
      const rows = stmt.all(...this.params);
      return { success: true, results: rows, meta: { changes: 0 } };
    }
    async run() {
      const stmt = sqlite.prepare(this.sql);
      const info = stmt.run(...this.params);
      return {
        success: true,
        results: [],
        meta: {
          changes: Number(info.changes ?? 0),
          last_row_id: Number(info.lastInsertRowid ?? 0),
        },
      };
    }
    async first(col) {
      const { results } = await this.all();
      if (!results.length) return null;
      return col ? results[0][col] : results[0];
    }
  }

  const db = {
    _sqlite: sqlite,
    prepare(sql) {
      return new PreparedStatement(sql);
    },
  };

  if (withBatch) {
    db.batch = async (stmts) => {
      sqlite.exec('BEGIN');
      try {
        const out = [];
        for (const s of stmts) {
          const trimmed = s.sql.trim().toUpperCase();
          if (trimmed.startsWith('SELECT')) {
            out.push(await s.all());
          } else {
            out.push(await s.run());
          }
        }
        sqlite.exec('COMMIT');
        return out;
      } catch (err) {
        sqlite.exec('ROLLBACK');
        throw err;
      }
    };
  }

  return db;
}

async function reqJson(env, method, route, bodyObj, extraHeaders = {}) {
  const init = {
    method,
    headers: { 'Content-Type': 'application/json', ...extraHeaders },
  };
  if (bodyObj !== undefined) {
    init.body = typeof bodyObj === 'string' ? bodyObj : JSON.stringify(bodyObj);
  }
  const req = new Request(`https://undervolty-api.undervolty.workers.dev${route}`, init);
  const res = await worker.fetch(req, env);
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: res.status, headers: res.headers, json, text };
}

const HASH_A = 'e19963d9c0087aa4fedbcd0519e06e37e13c52f92fd2d0349cdf707074231c4c';
const HASH_B = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

function sampleSavePayload(overrides = {}) {
  return {
    vaultHash: HASH_A,
    profileSlug: 'daily-bclk-100',
    profileLabel: 'BCLK2 100.0 — Daily -36',
    notes: 'PBO Motherboard, Scalar 1X, CO -36 all core',
    bclkMhz: 100.0,
    tuningProfile: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    cpuid: '00A70F52',
    physicalCores: 6,
    ccds: 1,
    isX3d: false,
    siliconVector: 'v1:6c:ccd1:00A70F52',
    avgFinalCo: -36.0,
    coSummary: '0:-36,1:-36,2:-36,3:-36,4:-36,5:-36',
    pboMode: 'Motherboard',
    pboPpt: 120,
    pboTdc: 85,
    pboEdc: 130,
    pboFmaxMhz: 4750,
    allCoreOpsPerSec: 4713.308,
    peakTempC: 78.4,
    lotteryTier: 'Diamond Silicon',
    lotteryPercentile: 95,
    mbVendor: 'ASUS',
    mbName: 'ROG STRIX B650E-F GAMING WIFI',
    effectiveMaxTempC: 89.0,
    userSafetyAddCo: 0,
    safetyBufferCo: 2,
    cores: [
      { logicalCore: 0, physicalSlot: 0, ccd: 0, cppcPerfRank: 196, discoveredFinalCo: -36, userAdjustCo: 0, finalRecommendedCo: -36 },
      { logicalCore: 1, physicalSlot: 1, ccd: 0, cppcPerfRank: 191, discoveredFinalCo: -36, userAdjustCo: 0, finalRecommendedCo: -36 },
    ],
    ...overrides,
  };
}

const tests = [];
function test(name, fn) {
  tests.push({ name, fn });
}

test('GET /health returns version 3.3.0 with all vault and transfer endpoints', async () => {
  const env = { DB: createMockD1() };
  const r = await reqJson(env, 'GET', '/health');
  assert.equal(r.status, 200);
  assert.equal(r.json.ok, true);
  assert.equal(r.json.version, '3.3.0');
  assert.ok(r.json.endpoints.includes('POST /api/v1/vault/save'));
  assert.ok(r.json.endpoints.includes('POST /api/v1/vault/lookup'));
  assert.ok(r.json.endpoints.includes('POST /api/v1/vault/delete'));
  assert.ok(r.json.endpoints.includes('POST /api/v1/vault/share'));
  assert.ok(r.json.endpoints.includes('GET /api/v1/vault/share'));
  assert.ok(r.json.endpoints.includes('POST /api/v1/vault/claim'));
});

test('OPTIONS preflight and GET rejection on vault routes', async () => {
  const env = { DB: createMockD1() };
  const opt = await reqJson(env, 'OPTIONS', '/api/v1/vault/save');
  assert.equal(opt.status, 204);
  assert.equal(opt.headers.get('access-control-allow-origin'), '*');

  const getLookup = await reqJson(env, 'GET', '/api/v1/vault/lookup');
  assert.equal(getLookup.status, 404);
});

test('Empty lookup returns count 0 and Cache-Control: no-store', async () => {
  const env = { DB: createMockD1() };
  const r = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(r.status, 200);
  assert.equal(r.headers.get('cache-control'), 'no-store');
  assert.deepEqual(r.json, { ok: true, count: 0, profiles: [] });
});

test('Save + lookup roundtrip strips unallowlisted fields and preserves exact schema', async () => {
  const env = { DB: createMockD1() };
  const saveRes = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    evilBlob: 'SHOULD_NOT_STORE',
    username: 'secret-user',
    clientIp: '1.2.3.4',
    cores: [
      {
        logicalCore: 0,
        physicalSlot: 0,
        ccd: 0,
        cppcPerfRank: 196,
        discoveredFinalCo: -36,
        userAdjustCo: 2,
        finalRecommendedCo: -34,
        injectedKey: 'nope',
      },
    ],
  }));
  assert.equal(saveRes.status, 200);
  assert.equal(saveRes.headers.get('cache-control'), 'no-store');
  assert.equal(saveRes.json.ok, true);
  assert.equal(saveRes.json.saved, true);
  assert.equal(saveRes.json.profileSlug, 'daily-bclk-100');
  assert.equal(saveRes.json.totalProfiles, 1);
  assert.match(saveRes.json.updatedUtc, /^\d{4}-\d{2}-\d{2}T/);

  const lookRes = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(lookRes.status, 200);
  assert.equal(lookRes.headers.get('cache-control'), 'no-store');
  assert.equal(lookRes.json.ok, true);
  assert.equal(lookRes.json.count, 1);
  const p = lookRes.json.profiles[0];
  assert.equal(p.profileSlug, 'daily-bclk-100');
  assert.equal(p.profileLabel, 'BCLK2 100.0 — Daily -36');
  assert.equal(p.bclkMhz, 100);
  assert.equal(p.tuningProfile, 'Overnight');
  assert.equal(p.cpuName, 'AMD Ryzen 5 8400F 6-Core Processor');
  assert.equal(p.cpuid, '00A70F52');
  assert.equal(p.physicalCores, 6);
  assert.equal(p.ccds, 1);
  assert.equal(p.isX3d, false);
  assert.equal(p.avgFinalCo, -36);
  assert.equal(p.pboPpt, 120);
  assert.equal(p.pboTdc, 85);
  assert.equal(p.pboEdc, 130);
  assert.equal(p.pboFmaxMhz, 4750);
  assert.equal(p.allCoreOpsPerSec, 4713.308);
  assert.equal(p.peakTempC, 78.4);
  assert.equal(p.lotteryTier, 'Diamond Silicon');
  assert.equal(p.lotteryPercentile, 95);
  assert.equal(p.vaultHash, undefined);
  assert.equal(p.evilBlob, undefined);

  // Verify strict allowlist on stored payload JSON
  const allowedPayloadKeys = [
    'bclkMhz', 'cores', 'effectiveMaxTempC', 'mbName', 'mbVendor',
    'pboEdc', 'pboFmaxMhz', 'pboMode', 'pboPpt', 'pboTdc', 'safetyBufferCo', 'userSafetyAddCo',
  ];
  assert.deepEqual(Object.keys(p.payload).sort(), allowedPayloadKeys);
  assert.equal(p.payload.mbVendor, 'ASUS');
  assert.equal(p.payload.mbName, 'ROG STRIX B650E-F GAMING WIFI');
  assert.equal(p.payload.effectiveMaxTempC, 89);
  assert.equal(p.payload.safetyBufferCo, 2);
  assert.equal(p.payload.cores.length, 1);
  assert.deepEqual(Object.keys(p.payload.cores[0]).sort(), [
    'ccd', 'cppcPerfRank', 'discoveredFinalCo', 'finalRecommendedCo', 'logicalCore', 'physicalSlot', 'userAdjustCo',
  ]);
});

test('Upsert updates existing (vault_hash, profile_slug) without duplicating', async () => {
  const env = { DB: createMockD1() };
  const first = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    profileLabel: 'Initial Label',
    bclkMhz: 100.0,
    avgFinalCo: -30,
  }));
  assert.equal(first.status, 200);
  assert.equal(first.json.totalProfiles, 1);

  const second = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    profileLabel: 'Updated BCLK 105.5',
    bclkMhz: 105.5,
    avgFinalCo: -34.5,
    isX3d: true,
  }));
  assert.equal(second.status, 200);
  assert.equal(second.json.totalProfiles, 1);

  const look = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(look.json.count, 1);
  assert.equal(look.json.profiles[0].profileLabel, 'Updated BCLK 105.5');
  assert.equal(look.json.profiles[0].bclkMhz, 105.5);
  assert.equal(look.json.profiles[0].avgFinalCo, -34.5);
  assert.equal(look.json.profiles[0].isX3d, true);
});

test('Path redaction strips Windows, forward-slash, UNC, and Unix home paths without corrupting URLs', async () => {
  const env = { DB: createMockD1() };
  const r = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    profileLabel: 'Daily (C:\\Users\\Jürgen\\state.json)',
    notes: 'From D:/Undervolty/run.json and \\\\NAS\\share\\file.json and /home/alice/cfg and /Users/bob/t and https://example.com/ok',
    mbVendor: 'C:\\Users\\Evil\\Vendor',
    mbName: '/Users/bob/Board',
  }));
  assert.equal(r.status, 200);

  const look = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  const p = look.json.profiles[0];
  assert.equal(p.profileLabel, 'Daily ([redacted])');
  assert.ok(!p.notes.includes('Jürgen'));
  assert.ok(!p.notes.includes('D:/Undervolty'));
  assert.ok(!p.notes.includes('\\\\NAS'));
  assert.ok(!p.notes.includes('/home/alice'));
  assert.ok(!p.notes.includes('/Users/bob'));
  assert.ok(p.notes.includes('https://example.com/ok'), `URL should survive intact, got: ${p.notes}`);
  assert.equal(p.payload.mbVendor, '[redacted]');
  assert.equal(p.payload.mbName, '[redacted]');
});

test('Numeric clamping and 64-core cap work across all numeric fields', async () => {
  const env = { DB: createMockD1() };
  const bigCores = Array.from({ length: 70 }, (_, i) => ({
    logicalCore: i,
    physicalSlot: i + 100,
    ccd: 99,
    cppcPerfRank: 5000,
    discoveredFinalCo: -99,
    userAdjustCo: 42,
    finalRecommendedCo: -80,
  }));
  bigCores.push(null, 'bad-entry', [1, 2, 3]);

  const r = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    physicalCores: 64,
    ccds: 99,
    bclkMhz: 150,
    avgFinalCo: -99,
    pboPpt: 9999,
    pboTdc: -50,
    pboEdc: 900,
    pboFmaxMhz: 9999,
    allCoreOpsPerSec: 9e11,
    peakTempC: 250,
    lotteryPercentile: 105,
    userSafetyAddCo: 99,
    safetyBufferCo: -5,
    effectiveMaxTempC: 20,
    cores: bigCores,
  }));
  assert.equal(r.status, 200);

  const look = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  const p = look.json.profiles[0];
  assert.equal(p.physicalCores, 64);
  assert.equal(p.ccds, 8);
  assert.equal(p.bclkMhz, 120);
  assert.equal(p.avgFinalCo, -60);
  assert.equal(p.pboPpt, 500);
  assert.equal(p.pboTdc, 0);
  assert.equal(p.pboEdc, 500);
  assert.equal(p.pboFmaxMhz, 7500);
  assert.equal(p.allCoreOpsPerSec, 1e8);
  assert.equal(p.peakTempC, 130);
  assert.equal(p.lotteryPercentile, 99);
  assert.equal(p.payload.userSafetyAddCo, 15);
  assert.equal(p.payload.safetyBufferCo, 0);
  assert.equal(p.payload.effectiveMaxTempC, 50);
  assert.equal(p.payload.cores.length, 64);
  assert.equal(p.payload.cores[0].physicalSlot, 63);
  assert.equal(p.payload.cores[0].ccd, 7);
  assert.equal(p.payload.cores[0].cppcPerfRank, 1024);
  assert.equal(p.payload.cores[0].discoveredFinalCo, -50);
  assert.equal(p.payload.cores[0].userAdjustCo, 15);
  assert.equal(p.payload.cores[0].finalRecommendedCo, -50);
});

test('Zero/non-positive optional fields become null (not clamped to min) and out-of-range physicalCores returns 400', async () => {
  const env = { DB: createMockD1() };

  // physicalCores outside 2..64 must return 400 in both vault/save and telemetry
  for (const badCores of [0, 1, -4, 65, 128]) {
    const rv = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ physicalCores: badCores }));
    assert.equal(rv.status, 400, `vault/save expected 400 for physicalCores=${badCores}`);
    const rt = await reqJson(env, 'POST', '/api/v1/telemetry', {
      chipHash: 'abcdef0123456789abcdef0123456789',
      profileName: 'Overnight',
      cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
      physicalCores: badCores,
      avgFinalCo: -30,
      status: 'COMPLETED',
    });
    assert.equal(rt.status, 400, `telemetry expected 400 for physicalCores=${badCores}`);
  }

  // Vault: zero/negative bclkMhz, lotteryPercentile, effectiveMaxTempC -> null (NOT 95 / 1 / 50!)
  // Also verify userAdjustCo = +14 is preserved intact (not clipped to +10)
  const rVault = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    bclkMhz: 0,
    lotteryPercentile: 0,
    effectiveMaxTempC: 0,
    cores: [
      { logicalCore: 0, physicalSlot: 0, ccd: 0, cppcPerfRank: 196, discoveredFinalCo: -25, userAdjustCo: 14, finalRecommendedCo: -11 },
      { logicalCore: 1, physicalSlot: 1, ccd: 0, cppcPerfRank: 191, discoveredFinalCo: 15, userAdjustCo: 3, finalRecommendedCo: 18 },
    ],
  }));
  assert.equal(rVault.status, 200);
  const look = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  const p = look.json.profiles[0];
  assert.equal(p.bclkMhz, null);
  assert.equal(p.lotteryPercentile, null);
  assert.equal(p.payload.bclkMhz, null);
  assert.equal(p.payload.effectiveMaxTempC, null);
  assert.equal(p.payload.cores[0].userAdjustCo, 14);
  assert.equal(p.payload.cores[1].discoveredFinalCo, 15);
  assert.equal(p.payload.cores[1].finalRecommendedCo, 18);

  // BIOS QR page /b preserves positive eCLK COs up to +30 (e.g. +25 via hex byte 0x99 = 153 = 128 + 25)
  const rBios = await worker.fetch(new Request('https://undervolty.test/b?v=A&t=92&h=9976'), env);
  assert.equal(rBios.status, 200);
  const biosHtml = await rBios.text();
  assert.ok(biosHtml.includes('Positive') && biosHtml.includes('25'), 'BIOS page should render +25 without +20 clamp');

  // Telemetry: zero ramGb/ramDimms/ramMts/pboPpt/pboTdc/pboEdc/pboFmaxMhz -> null (does not pollute DDR5-2400 chart!)
  const rTel = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: 'abcdef0123456789abcdef0123456789',
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    physicalCores: 6,
    logicalThreads: 0,
    avgFinalCo: -30,
    ramGb: 0,
    ramDimms: 0,
    ramMts: 0,
    pboPpt: 0,
    pboTdc: 0,
    pboEdc: 0,
    pboFmaxMhz: 0,
    status: 'COMPLETED',
  });
  assert.equal(rTel.status, 200);
  const row = env.DB._sqlite.prepare('SELECT logical_threads, ram_gb, ram_dimms, ram_mts, pbo_ppt, pbo_tdc, pbo_edc, pbo_fmax_mhz FROM submissions LIMIT 1').get();
  assert.equal(row.logical_threads, null);
  assert.equal(row.ram_gb, null);
  assert.equal(row.ram_dimms, null);
  assert.equal(row.ram_mts, null);
  assert.equal(row.pbo_ppt, null);
  assert.equal(row.pbo_tdc, null);
  assert.equal(row.pbo_edc, null);
  assert.equal(row.pbo_fmax_mhz, null);

  const stats = await reqJson(env, 'GET', '/api/v1/stats');
  assert.equal(stats.status, 200);
  assert.deepEqual(stats.json.ramSpeedDistribution, []);
});

test('15-profile cap prunes oldest profiles per vault_hash and isolates other vaults', async () => {
  const env = { DB: createMockD1() };

  // Save 1 profile in vault B to verify complete isolation
  const bSave = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    vaultHash: HASH_B,
    profileSlug: 'other-rig',
    profileLabel: 'Other Rig',
  }));
  assert.equal(bSave.status, 200);

  // Save 18 distinct profiles into vault A with strictly ordered timestamps
  for (let i = 1; i <= 18; i++) {
    const slug = `profile-${String(i).padStart(2, '0')}`;
    const res = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
      vaultHash: HASH_A,
      profileSlug: slug,
      profileLabel: `Profile ${i}`,
    }));
    assert.equal(res.status, 200);
    assert.equal(res.json.totalProfiles, Math.min(i, 15));
    // Stamp deterministic monotonically increasing updated_utc so oldest pruning is exact
    env.DB._sqlite
      .prepare('UPDATE profile_vault SET updated_utc = ?1 WHERE vault_hash = ?2 AND profile_slug = ?3')
      .run(`2026-12-12T08:00:${String(i).padStart(2, '0')}.000Z`, HASH_A, slug);
  }

  const lookA = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(lookA.json.count, 15);
  const slugs = lookA.json.profiles.map((p) => p.profileSlug);
  assert.equal(slugs[0], 'profile-18');
  assert.equal(slugs[14], 'profile-04');
  assert.ok(!slugs.includes('profile-01'));
  assert.ok(!slugs.includes('profile-02'));
  assert.ok(!slugs.includes('profile-03'));

  // Updating oldest surviving slug (profile-04) keeps it at the top and preserves 15 count
  const updOldest = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({
    vaultHash: HASH_A,
    profileSlug: 'profile-04',
    profileLabel: 'Profile 4 Refreshed',
  }));
  assert.equal(updOldest.status, 200);
  assert.equal(updOldest.json.totalProfiles, 15);
  const lookAfterUpd = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(lookAfterUpd.json.profiles[0].profileSlug, 'profile-04');

  // Vault B untouched
  const lookB = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_B });
  assert.equal(lookB.json.count, 1);
  assert.equal(lookB.json.profiles[0].profileSlug, 'other-rig');
});

test('Delete single profile and deleteAll work accurately without touching other vaults', async () => {
  const env = { DB: createMockD1() };
  await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ vaultHash: HASH_A, profileSlug: 'p1', profileLabel: 'P1' }));
  await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ vaultHash: HASH_A, profileSlug: 'p2', profileLabel: 'P2' }));
  await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ vaultHash: HASH_A, profileSlug: 'p3', profileLabel: 'P3' }));
  await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ vaultHash: HASH_B, profileSlug: 'p1', profileLabel: 'B1' }));

  // Single delete
  const d1 = await reqJson(env, 'POST', '/api/v1/vault/delete', { vaultHash: HASH_A, profileSlug: 'p2' });
  assert.equal(d1.status, 200);
  assert.equal(d1.headers.get('cache-control'), 'no-store');
  assert.deepEqual(d1.json, { ok: true, deleted: 1 });

  // Deleting same slug again returns 0
  const d1Again = await reqJson(env, 'POST', '/api/v1/vault/delete', { vaultHash: HASH_A, profileSlug: 'p2' });
  assert.equal(d1Again.status, 200);
  assert.deepEqual(d1Again.json, { ok: true, deleted: 0 });

  // String "true" for deleteAll without profileSlug must fail with 400 (never wipe!)
  const badDelAll = await reqJson(env, 'POST', '/api/v1/vault/delete', { vaultHash: HASH_A, deleteAll: 'true' });
  assert.equal(badDelAll.status, 400);

  // Real deleteAll: true deletes remaining 2 profiles for HASH_A
  const dAll = await reqJson(env, 'POST', '/api/v1/vault/delete', { vaultHash: HASH_A, deleteAll: true });
  assert.equal(dAll.status, 200);
  assert.deepEqual(dAll.json, { ok: true, deleted: 2 });

  const lookA = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(lookA.json.count, 0);

  // HASH_B must be 100% untouched
  const lookB = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_B });
  assert.equal(lookB.json.count, 1);
  assert.equal(lookB.json.profiles[0].profileSlug, 'p1');
});

test('Malformed inputs, size limit (24576 B), bad slugs/hashes, and non-object JSON rejected cleanly', async () => {
  const env = { DB: createMockD1() };

  // Oversized by raw byte length (> 24576 bytes)
  const bigNotes = 'a'.repeat(25000);
  const tooBig = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ notes: bigNotes }));
  assert.equal(tooBig.status, 413);

  // Oversized by UTF-8 multibyte length even when string.length < 24576
  const multibyteNotes = 'ü'.repeat(13000); // 13000 chars = 26000 UTF-8 bytes
  const tooBigUtf8 = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ notes: multibyteNotes }));
  assert.equal(tooBigUtf8.status, 413);

  // Oversized Content-Length header
  const bigHdr = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload(), { 'Content-Length': '24577' });
  assert.equal(bigHdr.status, 413);

  // Exact 24576-byte body boundary succeeds, 24577 fails
  const baseJson = JSON.stringify(sampleSavePayload({ pad: '' }));
  const padNeeded = 24576 - Buffer.byteLength(baseJson, 'utf8');
  assert.ok(padNeeded > 0);
  const exactOk = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ pad: 'x'.repeat(padNeeded) }));
  assert.equal(exactOk.status, 200);
  const oneOver = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ pad: 'x'.repeat(padNeeded + 1) }));
  assert.equal(oneOver.status, 413);

  // Invalid JSON & non-object JSON
  for (const route of ['/api/v1/vault/save', '/api/v1/vault/lookup', '/api/v1/vault/delete', '/api/v1/telemetry']) {
    for (const bad of ['', '{broken', 'null', '[]', '123', '"hi"']) {
      const res = await reqJson(env, 'POST', route, bad);
      assert.equal(res.status, 400, `Expected 400 for ${route} body=${bad}, got ${res.status}`);
    }
  }

  // Bad vaultHash variants
  for (const badHash of ['', 'abc', HASH_A.toUpperCase(), HASH_A.slice(0, 63), `${HASH_A}0`, `' OR 1=1 --`, `${HASH_A.slice(0, 63)}g`]) {
    const r1 = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ vaultHash: badHash }));
    assert.equal(r1.status, 400, `Expected 400 save for badHash=${badHash}`);
    const r2 = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: badHash });
    assert.equal(r2.status, 400, `Expected 400 lookup for badHash=${badHash}`);
    const r3 = await reqJson(env, 'POST', '/api/v1/vault/delete', { vaultHash: badHash, deleteAll: true });
    assert.equal(r3.status, 400, `Expected 400 delete for badHash=${badHash}`);
  }

  // Bad profileSlug variants
  for (const badSlug of ['', '-leading', 'UpperCase', '../etc/passwd', 'has space', 'a'.repeat(64), 'bad_underscore']) {
    const r1 = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ profileSlug: badSlug }));
    assert.equal(r1.status, 400, `Expected 400 save for badSlug=${badSlug}`);
    const r2 = await reqJson(env, 'POST', '/api/v1/vault/delete', { vaultHash: HASH_A, profileSlug: badSlug });
    assert.equal(r2.status, 400, `Expected 400 delete for badSlug=${badSlug}`);
  }

  // Missing required fields or non-numeric types
  assert.equal((await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ profileLabel: '   ' }))).status, 400);
  assert.equal((await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ cpuName: '' }))).status, 400);
  assert.equal((await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ physicalCores: true }))).status, 400);
  assert.equal((await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ avgFinalCo: null }))).status, 400);
  assert.equal((await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload({ coSummary: '', cores: [] }))).status, 400);
});

test('Derives coSummary from cores and defaults tuningProfile to Custom when omitted', async () => {
  const env = { DB: createMockD1() };
  const payload = sampleSavePayload();
  delete payload.coSummary;
  delete payload.tuningProfile;
  const r = await reqJson(env, 'POST', '/api/v1/vault/save', payload);
  assert.equal(r.status, 200);
  const look = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(look.json.profiles[0].coSummary, '0:-36,1:-36');
  assert.equal(look.json.profiles[0].tuningProfile, 'Custom');
});

test('Sequential D1 fallback (without batch()) works identically and existing telemetry stays untouched', async () => {
  const env = { DB: createMockD1({ withBatch: false }) };
  const r = await reqJson(env, 'POST', '/api/v1/vault/save', sampleSavePayload());
  assert.equal(r.status, 200);
  assert.equal(r.json.totalProfiles, 1);

  // Verify existing telemetry stats endpoint does not mix profile_vault rows
  const stats = await reqJson(env, 'GET', '/api/v1/stats');
  assert.equal(stats.status, 200);
  assert.equal(stats.json.totals.totalRuns, 0);

  // Submit a telemetry row and ensure submissions table still works identically
  const tel = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: 'abcdef0123456789abcdef0123456789',
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    physicalCores: 6,
    avgFinalCo: -36,
    status: 'COMPLETED',
  });
  assert.equal(tel.status, 200);
  assert.equal(tel.json.ok, true);
  assert.equal(tel.json.recorded, true);
  assert.ok(tel.json.siliconLottery.percentile >= 1);
});

test('STOCK_100 and ECLK_OC coexist for same chipHash/profileName without skewing stock stats', async () => {
  const env = { DB: createMockD1() };
  const chip8400f = '8af4ad87cecf18007671b4184084e32e';
  const chip7800x3d = 'dbe1fa51eaee6b4e061ae20636ba7aa1';
  const chip9800x3d = 'ddf21348fd52f8f4c797b80a23e9ff63';

  // 1. Submit verified STOCK_100 Overnight (-36.0 CO) for 8400F
  const rStock = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip8400f,
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    isX3d: false,
    physicalCores: 6,
    bclkMhz: 100.0,
    truePeakFmaxMhz: 4950,
    avgFinalCo: -36.0,
    minFinalCo: -36,
    maxFinalCo: -36,
    coSpread: 0,
    soakHours: 3.0,
    allCoreGainPct: 7.52,
    ycGainPct: 20.71,
    status: 'COMPLETED',
  });
  assert.equal(rStock.status, 200);
  assert.equal(rStock.json.siliconLottery.isEclkOverclock, false);
  assert.equal(rStock.json.siliconLottery.tier, 'Diamond Silicon');

  // 2. Submit ECLK_OC Overnight (105.5 MHz, +14.33 CO, 5222 MHz) for the EXACT same chipHash + profileName
  const rEclk = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip8400f,
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    isX3d: false,
    physicalCores: 6,
    bclkMhz: 105.5,
    truePeakFmaxMhz: 5222,
    avgFinalCo: 14.33,
    minFinalCo: 11,
    maxFinalCo: 15,
    coSpread: 4,
    soakHours: 3.0,
    allCoreGainPct: -3.27,
    ycGainPct: -0.03,
    status: 'COMPLETED',
  });
  assert.equal(rEclk.status, 200);
  const sl = rEclk.json.siliconLottery;
  assert.equal(sl.isEclkOverclock, true);
  assert.equal(sl.bclkMhz, 105.5);
  assert.equal(sl.truePeakFmaxMhz, 5222);
  // Quadratic V/F basis at 105.5 MHz: 8.0*5.5 + 0.45*3.0^2 = 48.05 -> 14.33 - 48.05 = -33.72
  assert.equal(sl.equiv100AvgCo, -33.72);
  assert.equal(sl.verifiedStock100AvgCo, -36);
  assert.equal(sl.tierBasis, 'stock_anchored');
  assert.equal(sl.stockAnchoredTier, 'Diamond Silicon');
  assert.equal(sl.tier, 'eCLK Overclock (105.5 MHz)');
  assert.ok(sl.vfTier.endsWith(' V/F'), `expected V/F tier, got ${sl.vfTier}`);
  assert.ok(sl.percentile >= 80, `expected high V/F percentile for -33.72 equiv, got ${sl.percentile}`);
  assert.ok(!sl.summary.includes('Bronze Silicon'), `eCLK summary must never say Bronze Silicon: ${sl.summary}`);
  assert.ok(sl.summary.includes('105.5') && sl.summary.includes('5222'), `summary should include BCLK & FMax: ${sl.summary}`);

  // Confirm BOTH rows exist in SQLite submissions table with 0.1 MHz bclk_mode granularity
  const countRows = env.DB._sqlite.prepare('SELECT bclk_mode, bclk_mhz, avg_final_co, true_peak_fmax_mhz FROM submissions WHERE chip_hash = ? ORDER BY bclk_mode').all(chip8400f);
  assert.equal(countRows.length, 2);
  assert.equal(countRows[0].bclk_mode, 'ECLK_105.5');
  assert.equal(countRows[0].bclk_mhz, 105.5);
  assert.equal(countRows[0].avg_final_co, 14.33);
  assert.equal(countRows[0].true_peak_fmax_mhz, 5222);
  assert.equal(countRows[1].bclk_mode, 'STOCK_100');
  assert.equal(countRows[1].bclk_mhz, 100);
  assert.equal(countRows[1].avg_final_co, -36);

  // 3. Submit community 7800X3D (-22.38) and 9800X3D (-35) STOCK_100 rows
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip7800x3d,
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 7 7800X3D 8-Core Processor',
    archGen: 'Zen4',
    isX3d: true,
    physicalCores: 8,
    avgFinalCo: -22.38,
    soakHours: 3.0,
    status: 'COMPLETED',
  });
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip9800x3d,
    profileName: 'Express',
    cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5',
    isX3d: true,
    physicalCores: 8,
    avgFinalCo: -35.0,
    soakHours: 0.07,
    status: 'COMPLETED',
  });

  // 4. Verify /api/v1/stats keeps STOCK_100 metrics pure and exposes eclkRuns separately
  const stats = await reqJson(env, 'GET', '/api/v1/stats');
  assert.equal(stats.status, 200);
  assert.equal(stats.json.totals.completedChips, 3);
  assert.equal(stats.json.totals.eclkOverclockRuns, 1);
  assert.equal(stats.json.totals.globalMeanCo, -31.13);
  assert.equal(stats.json.totals.globalBestChipCo, -36);

  const cpu8400f = stats.json.cpus.find((c) => c.cpuName.includes('8400F'));
  assert.ok(cpu8400f);
  assert.equal(cpu8400f.meanAvgCo, -36);
  assert.equal(cpu8400f.completedChips, 1);

  const histTotal = stats.json.coHistogram.reduce((acc, b) => acc + b.count, 0);
  assert.equal(histTotal, 3);
  assert.equal(stats.json.coHistogram[0].count, 0, 'positive eCLK CO must not appear in >= -5 histogram bucket');

  assert.equal(stats.json.eclkRuns.length, 1);
  assert.equal(stats.json.eclkRuns[0].cpuName, 'AMD Ryzen 5 8400F 6-Core Processor');
  assert.equal(stats.json.eclkRuns[0].bclkMhz, 105.5);
  assert.equal(stats.json.eclkRuns[0].truePeakFmaxMhz, 5222);
  assert.equal(stats.json.eclkRuns[0].avgFinalCo, 14.33);
  assert.equal(stats.json.eclkRuns[0].profileName, 'Overnight');
  assert.equal(stats.json.eclkRuns[0].soakHours, 3);
});

test('eCLK dedupe, sorting, bclkMhz=0 fallback, exact-cohort eCLK scoring, and /stats page HTML', async () => {
  const env = { DB: createMockD1() };

  // bclkMhz: 0 must fall back to STOCK_100 (100.0), NOT clamp to 90.0 ECLK_OC
  const zeroBclk = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: '11111111111111111111111111111111',
    profileName: 'Standard',
    cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5',
    isX3d: true,
    physicalCores: 8,
    bclkMhz: 0,
    avgFinalCo: -25,
    status: 'COMPLETED',
  });
  assert.equal(zeroBclk.status, 200);
  assert.equal(zeroBclk.json.siliconLottery.isEclkOverclock, false);
  assert.equal(zeroBclk.json.siliconLottery.bclkMhz, 100);

  // Add 4 more STOCK_100 9800X3D chips to reach exact_cpu cohort (>= 5)
  const stockCos = [-18, -20, -24, -30];
  for (let i = 0; i < stockCos.length; i++) {
    const ch = String(i + 2).repeat(32);
    const r = await reqJson(env, 'POST', '/api/v1/telemetry', {
      chipHash: ch,
      profileName: 'Overnight',
      cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
      archGen: 'Zen5',
      isX3d: true,
      physicalCores: 8,
      bclkMhz: 100.0,
      avgFinalCo: stockCos[i],
      status: 'COMPLETED',
    });
    assert.equal(r.status, 200);
  }

  // Submit Express + Overnight ECLK_OC at ~105.5 MHz for same chip (should dedupe to Overnight)
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: '22222222222222222222222222222222',
    profileName: 'Express',
    cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5',
    isX3d: true,
    physicalCores: 8,
    bclkMhz: 105.52,
    truePeakFmaxMhz: 5720,
    avgFinalCo: 16.0,
    soakHours: 0.1,
    status: 'COMPLETED',
  });
  const eclkExact = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: '22222222222222222222222222222222',
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5',
    isX3d: true,
    physicalCores: 8,
    bclkMhz: 105.5,
    truePeakFmaxMhz: 5725,
    avgFinalCo: 14.0,
    soakHours: 3.0,
    status: 'COMPLETED',
  });
  assert.equal(eclkExact.status, 200);
  assert.equal(eclkExact.json.siliconLottery.cohortType, 'exact_cpu');
  assert.equal(eclkExact.json.siliconLottery.liveSampleCount, 5);
  assert.equal(eclkExact.json.siliconLottery.isEclkOverclock, true);
  assert.equal(eclkExact.json.siliconLottery.tier, 'eCLK Overclock (105.5 MHz)');
  // Quadratic basis at 105.5 MHz = 48.05 -> 14.0 - 48.05 = -34.05
  assert.equal(eclkExact.json.siliconLottery.equiv100AvgCo, -34.05);
  assert.equal(eclkExact.json.siliconLottery.verifiedStock100AvgCo, -18);
  assert.equal(eclkExact.json.siliconLottery.cohortMeanCo, -23.4);

  // Add second chip at lower BCLK (103.0 MHz) to test sorting bclkMhz DESC, avgFinalCo ASC
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: '33333333333333333333333333333333',
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5',
    isX3d: true,
    physicalCores: 8,
    bclkMhz: 103.0,
    truePeakFmaxMhz: 5588,
    avgFinalCo: -5.0,
    soakHours: 3.0,
    status: 'COMPLETED',
  });

  const stats = await reqJson(env, 'GET', '/api/v1/stats');
  assert.equal(stats.json.totals.completedChips, 5);
  assert.equal(stats.json.totals.eclkOverclockRuns, 2);
  assert.equal(stats.json.eclkRuns.length, 2);
  assert.equal(stats.json.eclkRuns[0].bclkMhz, 105.5);
  assert.equal(stats.json.eclkRuns[0].profileName, 'Overnight');
  assert.equal(stats.json.eclkRuns[1].bclkMhz, 103);

  // Verify /stats HTML renders cleanly with valid inline JS, V/F curve, Verified Chips Explorer, and calcBclkNum input
  const statsPage = await worker.fetch(new Request('https://undervolty-api.undervolty.workers.dev/stats'), env);
  assert.equal(statsPage.status, 200);
  const html = await statsPage.text();
  assert.ok(html.includes('eCLK / Asynchronous BCLK Overclock Showcase'));
  assert.ok(html.includes('id="vfCurveChart"'));
  assert.ok(html.includes('id="verifiedChipsTable"'));
  assert.ok(html.includes('id="calcBclkNum"'));
  assert.ok(html.includes('Motherboard &amp; Clock Mode'));
  const scriptMatch = html.match(/<script>([\s\S]*?)<\/script>/);
  assert.ok(scriptMatch, 'Expected inline <script> block in /stats HTML');
  // Parse inline script syntax via Function constructor (does not execute)
  new Function(scriptMatch[1]);
});

test('One Chip Two Lenses: 4 multi-BCLK knots coexist, 100 MHz-referenced perf, FMax guard, eCLK-only SKU, and zero chip_hash leakage', async () => {
  const env = { DB: createMockD1() };
  const chip8400f = '8af4ad87cecf18007671b4184084e32e';
  const chipEclkOnly = '9999aaaa8888bbbb7777cccc6666dddd';
  const chipFmaxCheater = '5555eeee4444ffff3333aaaa2222bbbb';

  // Submit all 4 real-world Overnight knots for the exact same chipHash + profileName!
  const knots = [
    { bclk: 100.0, fmax: 4950, co: -36.0, minCo: -36, maxCo: -36, baseAc: 32130.7, finAc: 34546.8, acGain: 7.52, baseSc: 6.927, finSc: 5.206, scGain: 24.84 },
    { bclk: 103.5, fmax: 5123, co: -8.17, minCo: -10, maxCo: -6,  baseAc: 35627.2, finAc: 35726.5, acGain: 0.28, baseSc: 5.018, finSc: 4.923, scGain: 1.89 },
    { bclk: 104.0, fmax: 5148, co: -3.50, minCo: -5,  maxCo: -1,  baseAc: 35811.0, finAc: 35931.6, acGain: 0.34, baseSc: 4.992, finSc: 4.980, scGain: 0.24 },
    { bclk: 105.5, fmax: 5222, co: 14.33, minCo: 11,  maxCo: 15,  baseAc: 36227.4, finAc: 35042.1, acGain: -3.27, baseSc: 4.894, finSc: 4.824, scGain: 1.43 },
  ];
  for (const k of knots) {
    const r = await reqJson(env, 'POST', '/api/v1/telemetry', {
      chipHash: chip8400f,
      profileName: 'Overnight',
      cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
      archGen: 'Zen4',
      isX3d: false,
      physicalCores: 6,
      mbVendor: 'ASUSTeK COMPUTER INC.',
      mbName: 'ROG STRIX X870E-E GAMING WIFI',
      ramGb: 64,
      ramMts: 5400,
      bclkMhz: k.bclk,
      fusedFmaxMhz: 4950,
      truePeakFmaxMhz: k.fmax,
      avgFinalCo: k.co,
      minFinalCo: k.minCo,
      maxFinalCo: k.maxCo,
      coSpread: k.maxCo - k.minCo,
      soakHours: 3.0,
      baseAllCoreOps: k.baseAc,
      finalAllCoreOps: k.finAc,
      allCoreGainPct: k.acGain,
      baseYcSingleSec: k.baseSc,
      finalYcSingleSec: k.finSc,
      ycSingleGainPct: k.scGain,
      status: 'COMPLETED',
    });
    assert.equal(r.status, 200);
  }

  // Submit an eCLK-only chip (never ran at 100 MHz!) on a different SKU
  const rEclkOnly = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chipEclkOnly,
    profileName: 'Standard',
    cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5',
    isX3d: true,
    physicalCores: 8,
    mbName: 'ROG CROSSHAIR X870E HERO',
    bclkMhz: 103.0,
    fusedFmaxMhz: 5425,
    truePeakFmaxMhz: 5588,
    avgFinalCo: -4.0,
    soakHours: 1.0,
    status: 'COMPLETED',
  });
  assert.equal(rEclkOnly.status, 200);
  assert.equal(rEclkOnly.json.siliconLottery.tierBasis, 'estimated_vf');
  assert.ok(rEclkOnly.json.siliconLottery.vfTier.startsWith('Est. '), `unanchored eCLK must be labeled Est., got ${rEclkOnly.json.siliconLottery.vfTier}`);

  // Submit FMax-lowered eCLK chip (claims 105.0 MHz BCLK, but lowered FMax to 4900 vs 4950 fused -> must guard V/F!)
  const rGuarded = await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chipFmaxCheater,
    profileName: 'Express',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    isX3d: false,
    physicalCores: 6,
    mbName: 'TEST BOARD',
    bclkMhz: 105.0,
    fusedFmaxMhz: 4950,
    truePeakFmaxMhz: 4900,
    avgFinalCo: 0.0,
    soakHours: 0.2,
    status: 'COMPLETED',
  });
  assert.equal(rGuarded.status, 200);
  assert.equal(rGuarded.json.siliconLottery.fmaxGuarded, true);
  assert.equal(rGuarded.json.siliconLottery.tierBasis, 'fmax_guarded_vf');
  assert.equal(rGuarded.json.siliconLottery.equiv100AvgCo, 0, 'lowered FMax must not receive fake negative V/F bonus');

  // Verify SQLite holds all 4 distinct bclk_mode rows for chip8400f
  const dbRows = env.DB._sqlite.prepare('SELECT bclk_mode, bclk_mhz, avg_final_co, final_yc_single_sec FROM submissions WHERE chip_hash = ? ORDER BY bclk_mhz').all(chip8400f);
  assert.equal(dbRows.length, 4);
  assert.deepEqual(dbRows.map((r) => r.bclk_mode), ['STOCK_100', 'ECLK_103.5', 'ECLK_104.0', 'ECLK_105.5']);
  assert.equal(dbRows[3].final_yc_single_sec, 4.824);

  // Verify /api/v1/stats response
  const stats = await reqJson(env, 'GET', '/api/v1/stats');
  assert.equal(stats.status, 200);

  // Never leak any raw chip_hash in public stats JSON
  assert.ok(!stats.text.includes(chip8400f), 'raw chip_hash must NEVER appear in /api/v1/stats');
  assert.ok(!stats.text.includes(chipEclkOnly), 'raw chip_hash must NEVER appear in /api/v1/stats');

  // Pure 100 MHz CO stats untouched by eCLK runs!
  assert.equal(stats.json.totals.completedChips, 1);
  assert.equal(stats.json.totals.totalUniqueChipsAll, 3);
  assert.equal(stats.json.totals.eclkOverclockRuns, 5);
  assert.equal(stats.json.totals.globalMeanCo, -36);
  assert.equal(stats.json.totals.peakVerifiedClockMhz, 5588);
  assert.equal(stats.json.totals.peakVerifiedBclkMhz, 105.5);

  // SKU leaderboard includes BOTH 8400F (with pure -36 CO + 5222 MHz peak) AND eCLK-only 9800X3D (with null stock CO + 5588 MHz peak!)
  const sku8400 = stats.json.cpus.find((c) => c.cpuName.includes('8400F'));
  assert.equal(sku8400.meanAvgCo, -36);
  assert.equal(sku8400.peakVerifiedClockMhz, 5222);
  assert.equal(sku8400.peakVerifiedBclkMhz, 105.5);
  assert.equal(sku8400.eclkRunsCount, 4);

  const sku9800 = stats.json.cpus.find((c) => c.cpuName.includes('9800X3D'));
  assert.ok(sku9800, 'eCLK-only SKU should appear in leaderboard');
  assert.equal(sku9800.meanAvgCo, null);
  assert.equal(sku9800.completedChips, 0);
  assert.equal(sku9800.eclkChips, 1);
  assert.equal(sku9800.peakVerifiedClockMhz, 5588);

  // Unified Verified Chips Explorer groups all 4 knots under one Chip #XXXX with mbName & 100 MHz-referenced perf!
  const chipEntry = stats.json.verifiedChips.find((c) => c.knotCount === 4);
  assert.ok(chipEntry, 'Expected 4-knot chip entry in verifiedChips');
  assert.match(chipEntry.chipId, /^Chip #[0-9A-F]{4}$/);
  assert.equal(chipEntry.mbName, 'ROG STRIX X870E-E GAMING WIFI');
  assert.equal(chipEntry.stockAvgCo, -36);
  assert.equal(chipEntry.peakBclkMhz, 105.5);
  assert.equal(chipEntry.peakClockMhz, 5222);
  assert.equal(chipEntry.bestTier, 'Diamond Silicon');
  assert.equal(chipEntry.tierBasis, 'stock_verified');
  assert.equal(chipEntry.runs.length, 4);
  // Check 100 MHz-referenced perf on 104.0 MHz knot: 35931.6 vs 32130.7 stock base = +11.83% (NOT +0.34%!)
  const knot104 = chipEntry.runs.find((r) => r.bclkMhz === 104);
  assert.ok(knot104.allCoreVsStock100Pct > 11.5 && knot104.allCoreVsStock100Pct < 12.2, `expected ~+11.83%, got ${knot104.allCoreVsStock100Pct}`);
  // Check 100 MHz-referenced 1T perf on 105.5 MHz knot: 4.824s vs 6.927s stock base = +30.36%!
  const knot1055 = chipEntry.runs.find((r) => r.bclkMhz === 105.5);
  assert.ok(knot1055.ycSingleVsStock100Pct > 30.0 && knot1055.ycSingleVsStock100Pct < 30.8, `expected ~+30.36%, got ${knot1055.ycSingleVsStock100Pct}`);

  // Verify backfill with empty phaseTemps {} does NOT wipe existing non-empty phase_temps_json on upsert
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip8400f,
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    physicalCores: 6,
    bclkMhz: 100.0,
    avgFinalCo: -36.0,
    phaseTemps: { Phase4_DeepIsolated: { avgTempC: 58.2, peakTempC: 71.5, samples: 120 } },
    status: 'COMPLETED',
  });
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip8400f,
    profileName: 'Overnight',
    cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
    archGen: 'Zen4',
    physicalCores: 6,
    bclkMhz: 100.0,
    avgFinalCo: -36.0,
    phaseTemps: {},
    status: 'COMPLETED',
  });
  const preservedPt = env.DB._sqlite.prepare("SELECT phase_temps_json, mb_name, fused_fmax_mhz FROM submissions WHERE chip_hash = ? AND bclk_mode = 'STOCK_100'").get(chip8400f);
  assert.ok(preservedPt.phase_temps_json.includes('Phase4_DeepIsolated'), 'empty phaseTemps backfill must preserve existing phase_temps_json');
  assert.equal(preservedPt.mb_name, 'ROG STRIX X870E-E GAMING WIFI', 'null mbName upsert must preserve existing mb_name');
  assert.equal(preservedPt.fused_fmax_mhz, 4950, 'null fusedFmaxMhz upsert must preserve existing fused_fmax_mhz');
});

test('CPU leaderboard totalUniqueChips avoids double-counting stock+eCLK chips when sorting SKUs', async () => {
  const env = { DB: createMockD1() };
  const chip8400 = '11111111111111111111111111111111';
  const chip9800a = '22222222222222222222222222222222';
  const chip9800b = '33333333333333333333333333333333';

  // 1 single 8400F chip with both Stock + 2 eCLK knots (totalUniqueChips = 1, NOT 2!)
  for (const b of [100.0, 104.0, 105.5]) {
    await reqJson(env, 'POST', '/api/v1/telemetry', {
      chipHash: chip8400, profileName: 'Overnight', cpuName: 'AMD Ryzen 5 8400F 6-Core Processor',
      archGen: 'Zen4', physicalCores: 6, bclkMhz: b, fusedFmaxMhz: 4950, avgFinalCo: b > 100.5 ? -3.5 : -36.0, status: 'COMPLETED',
    });
  }
  // 2 distinct 9800X3D chips (1 stock-only + 1 eCLK-only => totalUniqueChips = 2!)
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip9800a, profileName: 'Standard', cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5', isX3d: true, physicalCores: 8, bclkMhz: 100.0, fusedFmaxMhz: 5400, avgFinalCo: -35.0, status: 'COMPLETED',
  });
  await reqJson(env, 'POST', '/api/v1/telemetry', {
    chipHash: chip9800b, profileName: 'Standard', cpuName: 'AMD Ryzen 7 9800X3D 8-Core Processor',
    archGen: 'Zen5', isX3d: true, physicalCores: 8, bclkMhz: 103.5, fusedFmaxMhz: 5400, avgFinalCo: -10.0, status: 'COMPLETED',
  });

  const stats = await reqJson(env, 'GET', '/api/v1/stats');
  assert.equal(stats.status, 200);
  assert.equal(stats.json.cpus[0].cpuName, 'AMD Ryzen 7 9800X3D 8-Core Processor', '2-chip SKU must sort above 1-chip multi-BCLK SKU');
  assert.equal(stats.json.cpus[0].totalUniqueChips, 2);
  assert.equal(stats.json.cpus[1].cpuName, 'AMD Ryzen 5 8400F 6-Core Processor');
  assert.equal(stats.json.cpus[1].totalUniqueChips, 1);
});

test('POST /api/v1/vault/share + POST /claim + GET /share roundtrip matches /vault/lookup shape without vaultHash', async () => {
  const env = { DB: createMockD1() };
  const basePayload = sampleSavePayload();

  // Save identically to /vault/save so we can verify exact key parity with /vault/lookup profiles[0]
  const saveRes = await reqJson(env, 'POST', '/api/v1/vault/save', basePayload);
  assert.equal(saveRes.status, 200);
  const lookRes = await reqJson(env, 'POST', '/api/v1/vault/lookup', { vaultHash: HASH_A });
  assert.equal(lookRes.status, 200);
  const lookupProfile = lookRes.json.profiles[0];

  // Share payload WITHOUT vaultHash (plus injected unallowlisted PII fields that must be stripped)
  const shareInput = sampleSavePayload({
    evilBlob: 'MUST_BE_DROPPED',
    username: 'secret-user',
    clientIp: '10.0.0.5',
    pboScalar: 4,
    curveShaperSpec: 'high:0,-9,-9;max:0,-3,-3',
  });
  delete shareInput.vaultHash;

  const shareRes = await reqJson(env, 'POST', '/api/v1/vault/share', shareInput);
  assert.equal(shareRes.status, 200);
  assert.equal(shareRes.headers.get('cache-control'), 'no-store');
  assert.equal(shareRes.json.ok, true);
  assert.match(shareRes.json.shareCode, /^[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{4}-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{4}$/);
  assert.match(shareRes.json.expiresUtc, /^\d{4}-\d{2}-\d{2}T/);
  const ttlDays = (Date.parse(shareRes.json.expiresUtc) - Date.now()) / (24 * 60 * 60 * 1000);
  assert.ok(ttlDays > 89 && ttlDays < 91, `Expected ~90 day expiry, got ${ttlDays.toFixed(2)} days`);

  // Verify returned biosUrl points to /b with transfer code & hardware params and renders cleanly
  assert.ok(shareRes.json.biosUrl.startsWith('https://undervolty-api.undervolty.workers.dev/b?'));
  const biosUrlObj = new URL(shareRes.json.biosUrl);
  assert.equal(biosUrlObj.searchParams.get('code'), shareRes.json.shareCode);
  assert.equal(biosUrlObj.searchParams.get('v'), 'A');
  assert.equal(biosUrlObj.searchParams.get('cpu'), '8400F');
  assert.equal(biosUrlObj.searchParams.get('b'), '100');
  assert.equal(biosUrlObj.searchParams.get('cs'), 'H-9,M-3');
  const biosPageRes = await worker.fetch(new Request(shareRes.json.biosUrl), env);
  assert.equal(biosPageRes.status, 200);
  const biosPageHtml = await biosPageRes.text();
  assert.ok(biosPageHtml.includes(shareRes.json.shareCode));

  // Verify pbo_scalar persisted directly in profile_shares column
  const shareRow = env.DB._sqlite.prepare('SELECT share_code, pbo_scalar, avg_co, safety_buffer_co FROM profile_shares WHERE share_code = ?1').get(shareRes.json.shareCode);
  assert.equal(shareRow.pbo_scalar, 4);
  assert.equal(shareRow.avg_co, -36);
  assert.equal(shareRow.safety_buffer_co, 2);

  // Claim via POST /api/v1/vault/claim
  const claimRes = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: shareRes.json.shareCode });
  assert.equal(claimRes.status, 200);
  assert.equal(claimRes.headers.get('cache-control'), 'no-store');
  assert.equal(claimRes.json.ok, true);
  assert.equal(claimRes.json.shareCode, shareRes.json.shareCode);
  assert.equal(claimRes.json.expiresUtc, shareRes.json.expiresUtc);

  const claimed = claimRes.json.profile;
  // Every single key from /vault/lookup profiles[0] must exist with matching value
  for (const key of Object.keys(lookupProfile)) {
    if (key === 'updatedUtc') {
      assert.match(claimed.updatedUtc, /^\d{4}-\d{2}-\d{2}T/);
    } else if (key === 'payload') {
      for (const pk of Object.keys(lookupProfile.payload)) {
        assert.deepEqual(claimed.payload[pk], lookupProfile.payload[pk], `payload.${pk} mismatch`);
      }
    } else {
      assert.deepEqual(claimed[key], lookupProfile[key], `profile.${key} mismatch`);
    }
  }
  assert.equal(claimed.pboScalar, 4);
  assert.equal(claimed.payload.pboScalar, 4);
  assert.equal(claimed.curveShaperSpec, 'high:0,-9,-9;max:0,-3,-3');
  assert.equal(claimed.payload.curveShaperSpec, 'high:0,-9,-9;max:0,-3,-3');
  assert.equal(claimed.vaultHash, undefined);
  assert.equal(claimed.evilBlob, undefined);
  assert.equal(claimed.username, undefined);
  assert.equal(claimed.clientIp, undefined);
  assert.equal(claimed.payload._meta, undefined);

  // Claim via GET /api/v1/vault/share?code=... returns identical result
  const getRes = await reqJson(env, 'GET', `/api/v1/vault/share?code=${encodeURIComponent(shareRes.json.shareCode)}`);
  assert.equal(getRes.status, 200);
  assert.equal(getRes.headers.get('cache-control'), 'no-store');
  assert.deepEqual(getRes.json, claimRes.json);

  // Sharing without profileSlug auto-derives a valid lowercase slug & formats Med-Freq Curve Shaper cleanly
  const noSlugInput = sampleSavePayload({
    profileLabel: 'My 9950X3D Daily!',
    curveShaperSpec: 'med:0,-6,-6;high:0,-3,-3',
  });
  delete noSlugInput.vaultHash;
  delete noSlugInput.profileSlug;
  const noSlugShare = await reqJson(env, 'POST', '/api/v1/vault/share', noSlugInput);
  assert.equal(noSlugShare.status, 200);
  const medBiosUrl = new URL(noSlugShare.json.biosUrl);
  assert.equal(medBiosUrl.searchParams.get('cs'), 'Med-6,H-3');
  const medBiosHtml = await (await worker.fetch(new Request(noSlugShare.json.biosUrl), env)).text();
  assert.ok(medBiosHtml.includes('Med-6,H-3'));
  const noSlugClaim = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: noSlugShare.json.shareCode });
  assert.equal(noSlugClaim.status, 200);
  assert.equal(noSlugClaim.json.profile.profileSlug, 'my-9950x3d-daily');
  assert.equal(noSlugClaim.json.profile.curveShaperSpec, 'med:0,-6,-6;high:0,-3,-3');
});

test('Transfer code normalization (case, spaces, hyphens, UV- prefix, UV-prefixed codes) and 400/404 handling', async () => {
  const env = { DB: createMockD1() };
  const payload = sampleSavePayload();
  delete payload.vaultHash;
  const shareRes = await reqJson(env, 'POST', '/api/v1/vault/share', payload);
  assert.equal(shareRes.status, 200);
  const code = shareRes.json.shareCode; // e.g. "ABCD-EFGH"
  const raw8 = code.replace('-', '');

  const variants = [
    code,
    code.toLowerCase(),
    `  ${raw8.slice(0, 4)} ${raw8.slice(4)}  `,
    raw8.toLowerCase(),
    `UV-${code}`,
    `uv-${code.toLowerCase()}`,
    `UV-${raw8}`,
    `  uv - ${raw8.slice(0, 4)} - ${raw8.slice(4)} `,
    `UV ${raw8.slice(0, 4)} ${raw8.slice(4)}`,
  ];

  for (const variant of variants) {
    const rPost = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: variant });
    assert.equal(rPost.status, 200, `POST claim failed for variant "${variant}": ${rPost.text}`);
    assert.equal(rPost.json.shareCode, code);

    const rGet = await reqJson(env, 'GET', `/api/v1/vault/share?code=${encodeURIComponent(variant)}`);
    assert.equal(rGet.status, 200, `GET share failed for variant "${variant}": ${rGet.text}`);
    assert.equal(rGet.json.shareCode, code);
  }

  // Real 8-char code that literally starts with "UV" (e.g. "UV23-4567") must work both bare and with UV- prefix
  env.DB._sqlite.prepare(`
    UPDATE profile_shares SET share_code = 'UV23-4567' WHERE share_code = ?1
  `).run(code);
  for (const uvVariant of ['UV23-4567', 'uv234567', 'UV23 4567', 'UV-UV23-4567', 'uv-uv234567', 'UV UV23 4567']) {
    const r = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: uvVariant });
    assert.equal(r.status, 200, `Expected 200 for UV-leading code variant "${uvVariant}", got ${r.status}`);
    assert.equal(r.json.shareCode, 'UV23-4567');
  }

  // Missing valid-format code -> HTTP 404 with exact error message
  const notFoundPost = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: '2345-6789' });
  assert.equal(notFoundPost.status, 404);
  assert.equal(notFoundPost.headers.get('cache-control'), 'no-store');
  assert.deepEqual(notFoundPost.json, { ok: false, error: 'Transfer code not found or expired.' });

  const notFoundGet = await reqJson(env, 'GET', '/api/v1/vault/share?code=UV-2345-6789');
  assert.equal(notFoundGet.status, 404);
  assert.equal(notFoundGet.headers.get('cache-control'), 'no-store');
  assert.deepEqual(notFoundGet.json, { ok: false, error: 'Transfer code not found or expired.' });

  // Invalid alphabet (0, O, 1, I) or wrong length -> HTTP 400
  for (const badCode of ['', '   ', 'ABC', 'ABCD-EFG', '0000-2222', 'OOOO-2222', '1111-2222', 'IIII-2222', 'ABCD-EFGH-23', "'; DROP TABLE"]) {
    const r1 = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: badCode });
    assert.equal(r1.status, 400, `Expected 400 POST claim for badCode="${badCode}", got ${r1.status}`);
    const r2 = await reqJson(env, 'GET', `/api/v1/vault/share?code=${encodeURIComponent(badCode)}`);
    assert.equal(r2.status, 400, `Expected 400 GET share for badCode="${badCode}", got ${r2.status}`);
  }
});

test('Share endpoint enforces path-stripping, MAX_VAULT_PAYLOAD_BYTES, expired 404, and opportunistic pruning', async () => {
  const env = { DB: createMockD1() };

  // Oversized payload (> 24576 bytes) rejected with 413
  const bigPayload = sampleSavePayload({ notes: 'x'.repeat(25000) });
  delete bigPayload.vaultHash;
  const tooBig = await reqJson(env, 'POST', '/api/v1/vault/share', bigPayload);
  assert.equal(tooBig.status, 413);
  assert.equal(tooBig.headers.get('cache-control'), 'no-store');

  // Path redaction on share payload
  const dirtyPayload = sampleSavePayload({
    profileLabel: 'Rig (C:\\Users\\Alice\\state.json)',
    notes: 'Copied from D:/Undervolty/p.json and \\\\SERVER\\share\\a.json and /home/alice/x and /Users/bob/y and https://undervolty.dev/ok',
    mbVendor: 'C:\\Users\\Secret\\ASUS',
    mbName: '/Users/bob/ROG-X870E',
  });
  delete dirtyPayload.vaultHash;
  const shareRes = await reqJson(env, 'POST', '/api/v1/vault/share', dirtyPayload);
  assert.equal(shareRes.status, 200);

  const claimRes = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: shareRes.json.shareCode });
  assert.equal(claimRes.status, 200);
  const p = claimRes.json.profile;
  assert.equal(p.profileLabel, 'Rig ([redacted])');
  assert.ok(!p.profileLabel.includes('Alice'));
  assert.ok(!p.notes.includes('D:/Undervolty'));
  assert.ok(!p.notes.includes('\\\\SERVER'));
  assert.ok(!p.notes.includes('/home/alice'));
  assert.ok(!p.notes.includes('/Users/bob'));
  assert.ok(p.notes.includes('https://undervolty.dev/ok'));
  assert.equal(p.payload.mbVendor, '[redacted]');
  assert.equal(p.payload.mbName, '[redacted]');

  // Expire this code and verify 404 on claim + deletion
  env.DB._sqlite.prepare('UPDATE profile_shares SET expires_utc = ?1 WHERE share_code = ?2')
    .run('2020-01-01T00:00:00.000Z', shareRes.json.shareCode);
  const expiredClaim = await reqJson(env, 'POST', '/api/v1/vault/claim', { shareCode: shareRes.json.shareCode });
  assert.equal(expiredClaim.status, 404);
  assert.deepEqual(expiredClaim.json, { ok: false, error: 'Transfer code not found or expired.' });

  // Insert another expired row directly and verify POST /api/v1/vault/share opportunistically prunes it
  env.DB._sqlite.prepare(`
    INSERT INTO profile_shares (share_code, created_utc, expires_utc, profile_label, cpu_name, physical_cores, avg_co)
    VALUES ('ZZZZ-YYYY', '2020-01-01T00:00:00.000Z', '2020-04-01T00:00:00.000Z', 'Old', 'Ryzen', 6, -20)
  `).run();
  const cleanPayload = sampleSavePayload();
  delete cleanPayload.vaultHash;
  const freshShare = await reqJson(env, 'POST', '/api/v1/vault/share', cleanPayload);
  assert.equal(freshShare.status, 200);
  const prunedCheck = env.DB._sqlite.prepare("SELECT COUNT(*) AS cnt FROM profile_shares WHERE share_code = 'ZZZZ-YYYY'").get();
  assert.equal(prunedCheck.cnt, 0, 'Expired share row should be pruned opportunistically on new share');
});

test('Share/claim auto-create profile_shares idempotently on pre-migration D1 and retry on share_code collision', async () => {
  // 1. Legacy D1 without profile_shares table — claim first, then share, then claim!
  const legacyDb = createMockD1();
  legacyDb._sqlite.exec('DROP TABLE profile_shares;');
  const legacyEnv = { DB: legacyDb };

  const preClaim = await reqJson(legacyEnv, 'POST', '/api/v1/vault/claim', { shareCode: '2345-6789' });
  assert.equal(preClaim.status, 404);
  assert.deepEqual(preClaim.json, { ok: false, error: 'Transfer code not found or expired.' });

  // Also test share first on a brand-new pre-migration DB
  const legacyDb2 = createMockD1();
  legacyDb2._sqlite.exec('DROP TABLE profile_shares;');
  const legacyEnv2 = { DB: legacyDb2 };
  const p1 = sampleSavePayload();
  delete p1.vaultHash;
  const s1 = await reqJson(legacyEnv2, 'POST', '/api/v1/vault/share', p1);
  assert.equal(s1.status, 200);
  const c1 = await reqJson(legacyEnv2, 'GET', `/api/v1/vault/share?code=${s1.json.shareCode}`);
  assert.equal(c1.status, 200);
  assert.equal(c1.json.shareCode, s1.json.shareCode);

  // 2. Deterministic collision retry test using temporary crypto.getRandomValues stub
  const env = { DB: createMockD1() };
  const origGetRandomValues = globalThis.crypto.getRandomValues.bind(globalThis.crypto);
  let calls = 0;
  globalThis.crypto.getRandomValues = (arr) => {
    calls++;
    // Calls 1 & 2 return all 0s -> "2222-2222" (attempt 1 succeeds, second share attempt 1 collides!)
    // Call 3 returns all 1s -> "3333-3333" (second share attempt 2 succeeds!)
    arr.fill(calls <= 2 ? 0 : 1);
    return arr;
  };
  try {
    const first = await reqJson(env, 'POST', '/api/v1/vault/share', p1);
    assert.equal(first.status, 200);
    assert.equal(first.json.shareCode, '2222-2222');

    const second = await reqJson(env, 'POST', '/api/v1/vault/share', p1);
    assert.equal(second.status, 200);
    assert.equal(second.json.shareCode, '3333-3333');
    assert.equal(calls, 3, 'Expected collision retry to invoke crypto.getRandomValues a 3rd time');
  } finally {
    globalThis.crypto.getRandomValues = origGetRandomValues;
  }
});

test('Upgraded Anywhere-on-Earth /b and /bios HTML renders SVG logo, vendor switcher, and cpu/b/cs/n/code params', async () => {
  const env = { DB: createMockD1() };
  // 8 cores: -30, -28, -25, -20, 0, +5, +12, +25 (encoded as co+128 hex)
  const hex = [-30, -28, -25, -20, 0, 5, 12, 25]
    .map((v) => (v + 128).toString(16).padStart(2, '0'))
    .join('');

  for (const route of ['/b', '/bios']) {
    const url = `https://undervolty-api.undervolty.workers.dev${route}?v=A&h=${hex}&t=89&p=200&cpu=9950X3D&b=105.5&cs=H-9,M-3&n=Gaming%20eCLK&code=uv-k7m9-p4x2`;
    const res = await worker.fetch(new Request(url), env);
    assert.equal(res.status, 200);
    const html = await res.text();

    // Cyan Undervolty lightning-bolt SVG logo (no emoji bolt)
    assert.ok(html.includes('<svg class="uv-logo"'), `${route} must render Undervolty SVG logo`);
    assert.ok(html.includes('#38bdf8') && html.includes('polygon points='), `${route} SVG must include cyan lightning bolt`);
    assert.ok(!html.includes('&#9889;'), `${route} should replace legacy emoji bolt with SVG logo`);

    // Optional params rendered cleanly
    assert.ok(html.includes('9950X3D'), `${route} should render cpu param`);
    assert.ok(html.includes('105.5 MHz'), `${route} should render bclk param`);
    assert.ok(html.includes('H-9,M-3'), `${route} should render Curve Shaper cs param`);
    assert.ok(html.includes('Gaming eCLK'), `${route} should render profile label n param`);
    assert.ok(html.includes('K7M9-P4X2'), `${route} should render normalized transfer code badge`);
    assert.ok(html.includes('copyTransferCode()'), `${route} should wire 1-tap copy on transfer code`);
    assert.ok(html.includes('200W PPT') && html.includes('89&deg;C'), `${route} should render PPT & thermal cap`);
    assert.ok(html.includes('Negative <strong>30</strong>') && html.includes('Positive <strong>25</strong>'));

    // Interactive client-side Motherboard Vendor Switcher (ASUS | MSI | Gigabyte | ASRock)
    assert.ok(html.includes('id="vendorSwitcher"'), `${route} must include vendor switcher`);
    for (const vName of ['ASUS', 'MSI', 'Gigabyte', 'ASRock']) {
      assert.ok(html.includes(`>${vName}</button>`), `${route} vendor switcher missing ${vName}`);
    }
    assert.ok(html.includes('Ai Tweaker -&gt; PBO = Enabled') || html.includes('Ai Tweaker -> PBO = Enabled'), `${route} ASUS guide must note PBO = Enabled is Motherboard limits`);
    assert.ok(html.includes('F7 (Advanced Mode)') && html.includes('F2 (Advanced Mode)') && html.includes('F6 (Advanced Mode)'));
    assert.ok(html.includes('white-space:nowrap'), `${route} pills/badges must use white-space:nowrap`);

    // Inline script must parse with zero syntax errors
    const scriptMatch = html.match(/<script>([\s\S]*?)<\/script>/);
    assert.ok(scriptMatch, `${route} expected inline <script> block`);
    new Function(scriptMatch[1]);
  }

  // XSS & local path injection defense on query params
  const xssUrl = 'https://undervolty-api.undervolty.workers.dev/b?v=M&cpu=%3Cscript%3Ealert(1)%3C/script%3E&n=C:%5CUsers%5CAdmin%5Crun.json&code=%3Cimg%3E&c=-30x4';
  const xssRes = await worker.fetch(new Request(xssUrl), env);
  assert.equal(xssRes.status, 200);
  const xssHtml = await xssRes.text();
  assert.ok(!xssHtml.includes('<script>alert(1)'), 'Unescaped <script> must never appear in HTML');
  assert.ok(!xssHtml.includes('C:\\Users\\Admin'), 'Windows path must be redacted in profile label');
  assert.ok(!xssHtml.includes('id="transferCodeBanner"'), 'Malformed code param must not render transfer code banner');
  const xssScript = xssHtml.match(/<script>([\s\S]*?)<\/script>/);
  assert.ok(xssScript);
  new Function(xssScript[1]);
});

test('GET /b?m=setup renders Pre-Flight Quick BIOS Setup checklist for ASRock 8400F, 9950X3D, and locked 7800X3D', async () => {
  const env = { DB: createMockD1() };

  // 1. ASRock 8400F setup checklist (3 steps: EXPO, PBO +200 MHz, CO = 0)
  const r1 = await worker.fetch(new Request('https://undervolty-api.undervolty.workers.dev/b?v=R&cpu=8400F&m=setup'), env);
  assert.equal(r1.status, 200);
  const h1 = await r1.text();
  assert.ok(h1.includes('Pre-Flight Quick BIOS Setup'), 'setup mode subtitle expected');
  assert.ok(h1.includes('ASRock UEFI'), 'ASRock vendor pill expected');
  assert.ok(h1.includes('8400F'), 'CPU chip expected');
  assert.ok(h1.includes('1. Memory Speed (EXPO)'), 'Step 1 EXPO expected');
  assert.ok(h1.includes('2. AMD Boost (PBO)'), 'Step 2 PBO expected');
  assert.ok(h1.includes('+200 MHz'), '8400F should include +200 MHz boost');
  assert.ok(h1.includes('3. Starting Curve Optimizer'), 'Step 3 CO=0 expected');
  assert.ok(!h1.includes('4. 3D V-Cache Game Parking'), 'Single-CCD 8400F should omit Step 4');
  assert.ok(!h1.includes('No Curve Optimizer values were passed'), 'Should never show empty CO message in setup mode');
  const s1 = h1.match(/<script>([\s\S]*?)<\/script>/);
  assert.ok(s1);
  new Function(s1[1]);

  // 2. ASUS 9950X3D Dual-CCD X3D (4 steps including CPPC Auto/Driver + AMD Chipset Driver)
  const r2 = await worker.fetch(new Request('https://undervolty-api.undervolty.workers.dev/b?v=A&cpu=9950X3D&m=setup&x3d=2'), env);
  assert.equal(r2.status, 200);
  const h2 = await r2.text();
  assert.ok(h2.includes('ASUS UEFI'));
  assert.ok(h2.includes('4. 3D V-Cache Game Parking'), 'Dual-CCD X3D should include Step 4');
  assert.ok(h2.includes('0 / 4 steps ready'));
  const s2 = h2.match(/<script>([\s\S]*?)<\/script>/);
  assert.ok(s2);
  new Function(s2[1]);

  // 3. Locked 7800X3D with 4 DIMMs (fmax=0, d=4)
  const r3 = await worker.fetch(new Request('https://undervolty-api.undervolty.workers.dev/b?v=M&cpu=7800X3D&m=setup&fmax=0&d=4'), env);
  assert.equal(r3.status, 200);
  const h3 = await r3.text();
  assert.ok(h3.includes('5200-5400'), '4-DIMM setup should recommend 5200-5400');
  assert.ok(h3.includes('Motherboard Limits (No +200)'), 'Locked 7800X3D should omit +200 MHz');
});

let passed = 0;
let failed = 0;
for (const t of tests) {
  try {
    await t.fn();
    console.log(`PASS  ${t.name}`);
    passed++;
  } catch (err) {
    console.error(`FAIL  ${t.name}`);
    console.error(err);
    failed++;
  }
}

console.log(`\nCloud Profile Vault offline tests: ${passed} passed, ${failed} failed.`);
if (failed > 0) process.exit(1);
