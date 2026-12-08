// Duration-based Playwright shard balancer using Longest Processing Time first (LPT).
// Reads historical per-test durations and writes a deterministic --test-list file for the requested shard.
// If no timing history exists, exits 0 without writing --out so CI falls back to native --shard=N/M.
//
// Usage:
//   node core/scripts/shardBalancer.js \
//     --shard=3/8 \
//     --timings=.ci-timings/playwright-timings.json \
//     --out=.ci-timings/shard-tests.txt \
//     [--project=chromium]

const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const ROOT_DIR = path.resolve(__dirname, '../..');
const ATOMIC_FILE_RE = /\b(?:beforeAll|afterAll|describe\.serial)\b/;
const DEFAULT_DURATION_MS = 10000;

function parseArgs(argv) {
  const args = {};
  argv.forEach((arg) => {
    if (!arg.startsWith('--')) return;
    const eq = arg.indexOf('=');
    if (eq === -1) {
      args[arg.slice(2)] = true;
    } else {
      args[arg.slice(2, eq)] = arg.slice(eq + 1);
    }
  });
  return args;
}

function fmtMs(ms) {
  const totalSec = Math.round(ms / 1000);
  const m = Math.floor(totalSec / 60);
  const s = totalSec % 60;
  return m > 0 ? `${m}m${String(s).padStart(2, '0')}s` : `${s}s`;
}

function loadHistory(timingsPath) {
  if (!timingsPath || !fs.existsSync(timingsPath)) return null;
  try {
    const data = JSON.parse(fs.readFileSync(timingsPath, 'utf8'));
    if (!data || typeof data.tests !== 'object' || Object.keys(data.tests).length === 0) {
      return null;
    }
    return data;
  } catch (err) {
    console.warn(`[shard-balancer] Could not parse timings file ${timingsPath}: ${err.message}`);
    return null;
  }
}

function listPlaywrightTests(project) {
  const pkg = JSON.parse(fs.readFileSync(path.join(ROOT_DIR, 'package.json'), 'utf8'));
  const quarantine = pkg.config?.quarantine || '';
  const grepInvert = quarantine ? `${quarantine}|@nightly` : '@nightly';
  const pwBin = path.join(ROOT_DIR, 'node_modules/.bin/playwright');

  const stdout = execFileSync(
    pwBin,
    ['test', '--list', '--reporter=json', `--project=${project}`, '--grep', '@ci', '--grep-invert', grepInvert],
    {
      cwd: ROOT_DIR,
      encoding: 'utf8',
      maxBuffer: 50 * 1024 * 1024,
      env: { ...process.env, CI: '' },
    },
  );

  const report = JSON.parse(stdout);
  const targetProject = project.toLowerCase();
  const tests = [];

  function walk(suite, suitePath) {
    const nextPath = suite.title ? [...suitePath, suite.title] : suitePath;
    (suite.specs || []).forEach((spec) => {
      const matchesProject = (spec.tests || []).some((t) => (t.projectName || '').toLowerCase() === targetProject);
      if (!matchesProject) return;
      const file = spec.file.replace(/\\/g, '/');
      const key = [file, ...nextPath.slice(1), spec.title].join(' › ');
      tests.push({ index: tests.length, file, key });
    });
    (suite.suites || []).forEach((child) => walk(child, nextPath));
  }

  (report.suites || []).forEach((suite) => walk(suite, []));
  return tests;
}

function isAtomicSpecFile(relFile, cache) {
  if (cache.has(relFile)) return cache.get(relFile);
  const fullPath = path.join(ROOT_DIR, relFile);
  let atomic = false;
  try {
    const content = fs.readFileSync(fullPath, 'utf8');
    atomic = ATOMIC_FILE_RE.test(content);
  } catch {
    atomic = false;
  }
  cache.set(relFile, atomic);
  return atomic;
}

function buildUnits(tests, history) {
  const historyTests = history.tests || {};
  const historyFiles = history.files || {};
  const fallbackMs = history.medianTestMs || DEFAULT_DURATION_MS;
  const atomicCache = new Map();
  const atomicGroups = new Map();
  const units = [];
  let knownCount = 0;

  tests.forEach((t) => {
    let durationMs;
    if (typeof historyTests[t.key] === 'number' && historyTests[t.key] > 0) {
      durationMs = historyTests[t.key];
      knownCount += 1;
    } else if (typeof historyFiles[t.file] === 'number' && historyFiles[t.file] > 0) {
      durationMs = historyFiles[t.file];
    } else {
      durationMs = fallbackMs;
    }

    if (isAtomicSpecFile(t.file, atomicCache)) {
      if (!atomicGroups.has(t.file)) {
        atomicGroups.set(t.file, { id: `file:${t.file}`, durationMs: 0, tests: [] });
      }
      const group = atomicGroups.get(t.file);
      group.durationMs += durationMs;
      group.tests.push(t);
    } else {
      units.push({ id: t.key, durationMs, tests: [t] });
    }
  });

  atomicGroups.forEach((group) => units.push(group));
  return { units, knownCount, atomicFileCount: atomicGroups.size };
}

function assignShardsLpt(units, totalShards) {
  const sorted = [...units].sort((a, b) => b.durationMs - a.durationMs || a.id.localeCompare(b.id));
  const shards = Array.from({ length: totalShards }, (_, i) => ({
    index: i + 1,
    totalMs: 0,
    tests: [],
  }));

  sorted.forEach((unit) => {
    let target = shards[0];
    for (let i = 1; i < shards.length; i += 1) {
      const candidate = shards[i];
      if (
        candidate.totalMs < target.totalMs ||
        (candidate.totalMs === target.totalMs && candidate.tests.length < target.tests.length)
      ) {
        target = candidate;
      }
    }
    target.totalMs += unit.durationMs;
    unit.tests.forEach((t) => target.tests.push(t));
  });

  // Preserve original discovery order inside each shard for file locality & clean logs.
  shards.forEach((shard) => {
    shard.tests.sort((a, b) => a.index - b.index);
  });

  return shards;
}

function verifyPartition(allTests, shards) {
  const seen = new Set();
  shards.forEach((shard) => {
    shard.tests.forEach((t) => {
      if (seen.has(t.key)) {
        throw new Error(`Partition invariant violated: duplicate test "${t.key}"`);
      }
      seen.add(t.key);
    });
  });
  if (seen.size !== allTests.length) {
    throw new Error(`Partition invariant violated: assigned ${seen.size} tests, expected ${allTests.length}`);
  }
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const shardArg = args.shard || process.env.shard;
  if (!shardArg || !/^\d+\/\d+$/.test(shardArg)) {
    throw new Error(`Invalid or missing --shard=<current>/<total> (got: "${shardArg || ''}")`);
  }
  const [currentShard, totalShards] = shardArg.split('/').map(Number);
  if (currentShard < 1 || currentShard > totalShards) {
    throw new Error(`Shard index ${currentShard} out of bounds for ${totalShards} shards`);
  }

  const outPath = args.out ? path.resolve(ROOT_DIR, args.out) : null;
  const timingsPath = args.timings ? path.resolve(ROOT_DIR, args.timings) : null;
  const project = args.project || 'chromium';

  const history = loadHistory(timingsPath);
  if (!history) {
    if (outPath && fs.existsSync(outPath)) fs.unlinkSync(outPath);
    console.log(
      `[shard-balancer] No timing history at ${args.timings || '(none)'}; falling back to native --shard=${shardArg}`,
    );
    return;
  }

  const allTests = listPlaywrightTests(project);
  if (allTests.length === 0) {
    throw new Error('Playwright --list returned 0 matching tests');
  }

  const { units, knownCount, atomicFileCount } = buildUnits(allTests, history);
  const shards = assignShardsLpt(units, totalShards);
  verifyPartition(allTests, shards);

  const chosen = shards[currentShard - 1];
  if (outPath) {
    fs.mkdirSync(path.dirname(outPath), { recursive: true });
    fs.writeFileSync(outPath, `${chosen.tests.map((t) => t.key).join('\n')}\n`);
  }

  const totals = shards.map((s) => s.totalMs);
  const minMs = Math.min(...totals);
  const maxMs = Math.max(...totals);
  console.log(
    `[shard-balancer] Balanced ${allTests.length} tests (${knownCount}/${allTests.length} with exact history, ` +
      `${atomicFileCount} atomic beforeAll/serial files) across ${totalShards} shards ` +
      `(predicted min ${fmtMs(minMs)}, max ${fmtMs(maxMs)}, spread ${fmtMs(maxMs - minMs)}):`,
  );
  shards.forEach((s) => {
    const marker = s.index === currentShard ? ' <-- this shard' : '';
    console.log(
      `  shard ${s.index}/${totalShards}: ${String(s.tests.length).padStart(3)} tests, est. ${fmtMs(s.totalMs)}${marker}`,
    );
  });
}

main();
