# Database performance and migration verification

## Migration and privileges

- The schema generator verifies 68 ordered migrations. The disposable PostgreSQL 17.12 upgrade applied `0001`–`0066` individually, added a retained job and a legacy view grant, and applied `0067`–`0068`. The job survived, the narrow public product title remained readable, the extra view grant was removed and all 263 public tables had RLS. [Upgrade evidence](phase13-verification/migration-upgrade.json)
- Fresh bootstrap and domain verification passed across nine PostgreSQL runners. The configured hosted staging database also reports 17.12, with current marketplace, digital and admin relations absent. Supabase PostGIS and its surface-specific ACLs require managed acceptance. [Native results](phase13-verification/postgres17-suites.txt)

## Queue lease recovery

`EXPLAIN (ANALYZE, BUFFERS)` on PostgreSQL 18.3 on an Apple M2 with 24 GiB RAM. The dataset contained 99,960 completed jobs and 40 expired running jobs. Five measured runs per plan used warm buffers with one preceding warmup.

| Measure | Before | Indexed | Difference |
| --- | ---: | ---: | ---: |
| Median execution | 6.157 ms | 0.029 ms | 6.128 ms less (99.53%) |
| Shared buffer hits in final measured full plan | 1,680 | 42 | 1,638 fewer (97.5%) |
| Candidate scan | Sequential | Partial index scan | Completed jobs absent from the index |

The migration indexes `locked_at` only for running leases. The main cost is index maintenance at claim and finalization. Estimate lock time on a staging snapshot before applying the transactional migration. The measurement covers the exhausted-lease selection, separate from full worker completion latency. [Measured samples](phase13-verification/queue-lease-query.json) · [Migration](../supabase/migrations/0068_background_job_lease_index.sql)

## Existing domain plans

The marketplace runner uses 20,004 products. The evidence includes exact model, category, and combined filter queries. Exact model and combined filtering used the search index under that dataset. Category browse used a different plan. Studio, video, admin and institutional harnesses measure scoped fixture queries or requests. Hosted dataset distributions, plan drift under RLS, managed pool pressure, large reporting, and CAD export concurrency remain unverified. [PostgreSQL results](phase13-verification/postgres17-suites.txt)
