// Merges per-shard Playwright test duration JSONs into a smoothed history file for LPT shard balancing.
//
// Usage:
//   node core/scripts/mergeTimings.js \
//     --input-dir=.ci-timings/shards \
//     --previous=.ci-timings/playwright-timings.json \
//     --out=.ci-timings/playwright-timings.json \
//     [--alpha=0.35]

const fs = require('fs');
const path = require('path');

const ROOT_DIR = path.resolve(__dirname, '../..');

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

function median(values) {
  if (values.length === 0) return 10000;
  const sorted = [...values].sort((a, b) => a - b);
  const mid = Math.floor(sorted.length / 2);
  return sorted.length % 2 === 1 ? sorted[mid] : Math.round((sorted[mid - 1] + sorted[mid]) / 2);
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const inputDir = path.resolve(ROOT_DIR, args['input-dir'] || '.ci-timings/shards');
  const prevPath = args.previous ? path.resolve(ROOT_DIR, args.previous) : null;
  const outPath = path.resolve(ROOT_DIR, args.out || '.ci-timings/playwright-timings.json');
  const alpha = Number(args.alpha || 0.35);

  let previousTests = {};
  if (prevPath && fs.existsSync(prevPath)) {
    try {
      const prev = JSON.parse(fs.readFileSync(prevPath, 'utf8'));
      if (prev && typeof prev.tests === 'object') {
        previousTests = prev.tests;
      }
    } catch (err) {
      console.warn(`[merge-timings] Ignoring unreadable previous history: ${err.message}`);
    }
  }

  const shardFiles = fs.existsSync(inputDir)
    ? fs
        .readdirSync(inputDir)
        .filter((f) => f.endsWith('.json') && f.startsWith('shard-'))
        .sort((a, b) => a.localeCompare(b, undefined, { numeric: true }))
    : [];

  if (shardFiles.length === 0) {
    console.log(`[merge-timings] No shard timing files found in ${inputDir}; nothing to merge.`);
    return;
  }

  const merged = { ...previousTests };
  const shardRows = [];
  let updatedCount = 0;

  shardFiles.forEach((fileName) => {
    const data = JSON.parse(fs.readFileSync(path.join(inputDir, fileName), 'utf8'));
    const entries = Object.entries(data.tests || {});
    entries.forEach(([key, measuredMs]) => {
      if (typeof measuredMs !== 'number' || measuredMs <= 0) return;
      if (typeof merged[key] === 'number' && merged[key] > 0) {
        merged[key] = Math.round(alpha * measuredMs + (1 - alpha) * merged[key]);
      } else {
        merged[key] = Math.round(measuredMs);
      }
      updatedCount += 1;
    });
    shardRows.push({
      shard: data.shard || fileName,
      testCount: data.testCount || entries.length,
      totalDurationMs: data.totalDurationMs || entries.reduce((sum, [, ms]) => sum + ms, 0),
    });
  });

  // Compute per-file average test duration for new tests in existing spec files.
  const fileBuckets = new Map();
  const sortedTests = {};
  const allDurations = [];

  Object.entries(merged)
    .sort(([a], [b]) => a.localeCompare(b))
    .forEach(([key, ms]) => {
      sortedTests[key] = ms;
      allDurations.push(ms);
      const file = key.split(' › ')[0];
      if (!fileBuckets.has(file)) fileBuckets.set(file, []);
      fileBuckets.get(file).push(ms);
    });

  const files = {};
  Array.from(fileBuckets.entries())
    .sort(([a], [b]) => a.localeCompare(b))
    .forEach(([file, list]) => {
      files[file] = Math.round(list.reduce((a, b) => a + b, 0) / list.length);
    });

  const output = {
    version: 1,
    updatedAt: new Date().toISOString(),
    alpha,
    testCount: allDurations.length,
    medianTestMs: median(allDurations),
    files,
    tests: sortedTests,
  };

  fs.mkdirSync(path.dirname(outPath), { recursive: true });
  fs.writeFileSync(outPath, `${JSON.stringify(output, null, 2)}\n`);

  const totals = shardRows.map((r) => r.totalDurationMs);
  const minMs = Math.min(...totals);
  const maxMs = Math.max(...totals);
  console.log(
    `[merge-timings] Merged ${shardFiles.length} shard file(s) (${updatedCount} observations; ` +
      `${output.testCount} total tests tracked, median ${fmtMs(output.medianTestMs)}). ` +
      `Shard sum spread: min ${fmtMs(minMs)}, max ${fmtMs(maxMs)}, diff ${fmtMs(maxMs - minMs)}.`,
  );

  const summaryFile = process.env.GITHUB_STEP_SUMMARY;
  if (summaryFile) {
    const lines = [
      '### Playwright Shard Duration Balance',
      '',
      `Merged **${shardFiles.length}** shard timing files (**${output.testCount}** tests in history, ` +
        `min **${fmtMs(minMs)}**, max **${fmtMs(maxMs)}**, spread **${fmtMs(maxMs - minMs)}**).`,
      '',
      '| Shard | Passed tests | Sum of test durations |',
      '|---|---:|---:|',
      ...shardRows.map((r) => `| ${r.shard} | ${r.testCount} | ${fmtMs(r.totalDurationMs)} |`),
      '',
    ];
    fs.appendFileSync(summaryFile, lines.join('\n'));
  }
}

main();
