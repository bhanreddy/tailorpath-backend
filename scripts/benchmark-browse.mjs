import { performance } from 'node:perf_hooks';

const origin = new URL(process.env.TAILORPATH_BENCHMARK_ORIGIN ?? 'http://127.0.0.1:4000');
if (origin.protocol !== 'http:' || !['127.0.0.1', '[::1]'].includes(origin.hostname)) {
  throw new Error('The benchmark requires an isolated API bound to loopback.');
}

const pathMix = [
  '/catalog/home', '/products?limit=24', '/products?limit=24', '/search?q=sewing&limit=24',
  '/search/suggestions?q=sewing', '/services/catalog?limit=12', '/videos/feed?limit=12',
];
const concurrency = Number(process.argv[2] ?? 8);
const samples = Number(process.argv[3] ?? 700);
if (!Number.isInteger(concurrency) || concurrency < 1 || concurrency > 128 ||
    !Number.isInteger(samples) || samples < pathMix.length || samples > 20_000) {
  throw new Error('Supply 1–128 concurrent clients and 7–20000 requests.');
}

async function get(path) {
  const started = performance.now();
  try {
    const response = await fetch(new URL('/api/v1' + path, origin), { signal: AbortSignal.timeout(10_000) });
    await response.arrayBuffer();
    return { path, status: response.status, ms: performance.now() - started };
  } catch {
    return { path, status: 0, ms: performance.now() - started };
  }
}

const warmup = await Promise.all(pathMix.map(get));
if (warmup.some(({ status }) => status !== 200)) throw new Error(`Warmup failed: ${JSON.stringify(warmup)}`);
const started = performance.now();
const results = (await Promise.all(Array.from({ length: concurrency }, async (_, client) => {
  const requests = [];
  for (let i = client; i < samples; i += concurrency) {
    requests.push(await get(pathMix[i % pathMix.length]));
  }
  return requests;
}))).flat();

function summarize(rows) {
  const times = rows.map(({ ms }) => ms).sort((a, b) => a - b);
  const percentile = (p) => Number(times[Math.ceil(p * times.length) - 1].toFixed(2));
  return { samples: rows.length, p50Ms: percentile(0.50), p95Ms: percentile(0.95), p99Ms: percentile(0.99),
    nonSuccess: rows.filter(({ status }) => status !== 200).length };
}

const total = { concurrency, requestsPerSecond: +(results.length / ((performance.now() - started) / 1_000)).toFixed(2), ...summarize(results) };
const endpoints = Object.fromEntries([...new Set(pathMix)].map((path) => [path, summarize(results.filter((row) => row.path === path))]));
console.log(JSON.stringify({ total, endpoints }, null, 2));
if (total.nonSuccess) process.exitCode = 1;
