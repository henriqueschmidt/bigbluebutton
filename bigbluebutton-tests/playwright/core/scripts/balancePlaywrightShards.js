// Dynamically balances Playwright CI shards using cached per-spec runtimes (no hardcoded weights).
//
// Subcommands:
//   select <index>/<total> <timingsJson>
//     Prints `^<absPath>$` regex filters for the shard via LPT scheduling (heaviest specs first),
//     or `--shard=<index>/<total>` when no cached timings exist yet. Unlisted `@ci` specs get the
//     median cached duration; non-`@ci` specs get weight 0 (assigned by fewest files so none drop).
//   merge <timingsJson> <logsDir>
//     Sums `shard-timings.json` files across shards (recombining specs split by native `--shard`),
//     blends with previous timings via EMA (70% previous / 30% current), and prunes deleted specs.

const fs = require('fs');
const path = require('path');

const PLAYWRIGHT_ROOT = path.resolve(__dirname, '../..');
const EXCLUDED_DIRS = new Set(['blob-report', 'dist', 'logs', 'node_modules', 'playwright-report', 'test-results']);
const CI_TAG_PATTERN = /['"`][^`'"\n]*@ci\b/; // Matches `@ci` in string literals, ignoring comments.
const EMA_CURRENT_WEIGHT = 0.3;

function readTimings(filePath) {
  try {
    const parsed = JSON.parse(fs.readFileSync(filePath, 'utf8'));
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

function discoverSpecPaths() {
  return fs.readdirSync(PLAYWRIGHT_ROOT, { withFileTypes: true }).flatMap((entry) => {
    if (entry.isFile() && entry.name.endsWith('.spec.ts')) return [entry.name];
    if (!entry.isDirectory() || EXCLUDED_DIRS.has(entry.name)) return [];
    return fs
      .readdirSync(path.join(PLAYWRIGHT_ROOT, entry.name), { recursive: true })
      .filter((rel) => rel.endsWith('.spec.ts'))
      .map((rel) => `${entry.name}/${rel.replace(/\\/g, '/')}`);
  });
}

function selectShardArgs(rawShard, timingsPath) {
  const [, shardIndex, totalShards] = (/^(\d+)\/(\d+)$/.exec(rawShard || '') || []).map(Number);
  if (!shardIndex || !totalShards || shardIndex > totalShards) throw new Error(`Invalid shard: "${rawShard || ''}"`);

  const cached = readTimings(timingsPath);
  const knownDurations = Object.values(cached)
    .filter((n) => Number.isFinite(n) && n > 0)
    .sort((a, b) => a - b);
  if (knownDurations.length === 0) {
    console.log(`--shard=${rawShard}`);
    return;
  }

  const medianSeconds = knownDurations[Math.floor(knownDurations.length / 2)];
  const weightedSpecs = discoverSpecPaths()
    .map((specPath) => ({
      specPath,
      seconds:
        cached[specPath] > 0
          ? cached[specPath]
          : Number(CI_TAG_PATTERN.test(fs.readFileSync(path.join(PLAYWRIGHT_ROOT, specPath), 'utf8'))) * medianSeconds,
    }))
    .sort((a, b) => b.seconds - a.seconds || a.specPath.localeCompare(b.specPath));

  const shards = Array.from({ length: totalShards }, () => ({ totalSeconds: 0, specs: [] }));
  for (const { specPath, seconds } of weightedSpecs) {
    const lightest = shards.reduce((best, cur) =>
      (cur.totalSeconds - best.totalSeconds || cur.specs.length - best.specs.length) < 0 ? cur : best,
    );
    lightest.totalSeconds += seconds;
    lightest.specs.push(specPath);
  }

  const toExactRegex = (specPath) => `^${path.join(PLAYWRIGHT_ROOT, specPath).replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`;
  console.log(shards[shardIndex - 1].specs.map(toExactRegex).join('\n'));
}

function mergeShardTimings(timingsPath, shardLogsDir) {
  if (!timingsPath || !shardLogsDir) throw new Error('Usage: merge <timingsJson> <logsDir>');
  const currentTotals = {};
  const timingFiles = fs.existsSync(shardLogsDir)
    ? fs.readdirSync(shardLogsDir, { recursive: true }).filter((f) => path.basename(f) === 'shard-timings.json')
    : [];

  for (const file of timingFiles) {
    for (const [specPath, sec] of Object.entries(readTimings(path.join(shardLogsDir, file)))) {
      if (Number.isFinite(sec) && sec > 0) currentTotals[specPath] = (currentTotals[specPath] || 0) + sec;
    }
  }
  if (Object.keys(currentTotals).length === 0) return;

  const previous = readTimings(timingsPath);
  const merged = Object.fromEntries(
    Object.keys(currentTotals)
      .sort()
      .map((specPath) => {
        const curr = currentTotals[specPath];
        const prev = previous[specPath] > 0 ? previous[specPath] : curr;
        return [specPath, Math.max(1, Math.round(prev * (1 - EMA_CURRENT_WEIGHT) + curr * EMA_CURRENT_WEIGHT))];
      }),
  );
  fs.mkdirSync(path.dirname(timingsPath), { recursive: true });
  fs.writeFileSync(timingsPath, `${JSON.stringify(merged, null, 2)}\n`);
}

const [subcommand, ...args] = process.argv.slice(2);
if (subcommand === 'select') selectShardArgs(args[0], args[1]);
else if (subcommand === 'merge') mergeShardTimings(args[0], args[1]);
else throw new Error('Usage: balancePlaywrightShards.js <select <i/N> <timingsJson> | merge <timingsJson> <logsDir>>');
