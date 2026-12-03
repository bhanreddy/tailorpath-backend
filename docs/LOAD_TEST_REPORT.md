# Local HTTP load verification

The benchmark uses a compiled Express API, PostgreSQL 18.3, Node 24.18.0 and an Apple M2 with 24 GiB RAM. The client, API and database share one host and use loopback. The database contained seeded reference data and a small synthetic marketplace catalog. Each level ran 700 requests after warmup. The harness raised the per-IP quota so one loopback address could represent concurrent clients.

| Concurrent clients | Requests per second | p50 | p95 | p99 | Non-200 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 286.47 | 3.39 ms | 5.96 ms | 6.59 ms | 0 of 700 |
| 8 | 1,952.79 | 3.66 ms | 7.25 ms | 10.20 ms | 0 of 700 |
| 32 | 2,060.28 | 13.39 ms | 25.76 ms | 46.31 ms | 0 of 700 |
| 64 | 2,328.95 | 24.46 ms | 44.27 ms | 51.23 ms | 0 of 700 |

The mix covers catalog home, product browse, search, suggestions, service catalog and video feed. It includes empty video results and local search event recording. The measurements establish local behavior for this mix. Authentication, external operations, transactional write loads, queue throughput, sustained memory, deployment resource sizing and the saturation point remain unverified. The separate concurrency tests target invariants with two or more database connections. [Benchmark runner](../scripts/benchmark-browse.mjs) · [64-client per-endpoint results](phase13-verification/browse-64.json) · [PostgreSQL domain results](phase13-verification/postgres17-suites.txt)
