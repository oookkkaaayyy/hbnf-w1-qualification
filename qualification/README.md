# HBNF W1 isolated PostgreSQL qualification

This fixture uses synthetic rows only. It is derived from the current HBNF table metadata and the exact archived 9.6.26_2 RPC SQL plus the staged W1 migration and rollback SQL. It contains no production credentials or copied production scoring data.

Run order: schema, exact baseline RPCs, staged migration in a transaction, lifecycle assertions, anonymous workflow compatibility assertions, two-session stale concurrency test, rollback in a transaction, rollback assertions.

GitHub Actions uses one Ubuntu job and one temporary PostgreSQL 16 service. It is manually dispatchable or triggered once by a push to `w1-pg-qualification`; there are no schedules, matrices, parallel jobs, retries, uploads, or deployment steps. The job timeout is eight minutes. This does not authenticate public callers; the owner accepts the existing no-login access model. The migration protects expected revisions and event chronology only.
