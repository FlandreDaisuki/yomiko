# ADR-0018: Temporary SQLite version pin

- Status: Accepted
- Date: 2026-12-29
- Related:
  [Architecture](../architecture.md#container-and-compose-setup),
  [Dockerfile](../../docker/Dockerfile),
  [ADR-0009: External interface latency budgets](0009-external-interface-latency-budgets.md)

## Context

The Alpine package repository can change after an image release.
A [clean CI build](https://github.com/FlandreDaisuki/yomiko/actions/runs/52494664283)
installed SQLite 3.54.1. A local build with the same Alpine tag used a
cached layer with SQLite 3.53.4. At the time of this decision, the
[Alpine 3.25 repository](https://pkgs.alpinelinux.org/package/v3.25/main/x86_64/sqlite)
offered only `sqlite-3.54.1-r1`. Thus, `apk add` could not select 3.53.7.

SQLite 3.54.1 [limits the expansion of common table expressions](https://sqlite.org/forum/forumpost/7d53404b3ffb38b05eda22d52f962a6c42d5c6b334ab5ff89ba16743563ef4a9).
When [migration 027](../../migrations/027_uploader_revision_chain_projection.sql#L456)
reads `uploader_revision_members`, SQLite reports
`VIEWs and/or subqueries nested too deep`. This occurs even on an empty database.

[SQLite 3.55.0](https://www.sqlite.org/releaselog/3_55_0.html) uses a separate
limit. Migration 027 succeeds with this version. Its CLI returns an error
after a successful `.parameter set` command. With `-bail`, this error stops
database initialization.

On schema 033, SQLite 3.54.1 could read all 14 views. It still reported
the nesting error in the discovery publication check and `gallery-status`.
The final SQL statements added more references to the same CTEs.
The `AS MATERIALIZED` clause did not prevent this error.

Both operations now use temporary tables in one read transaction.
Discovery stores the relation checks for the staged snapshot.
`gallery-status` stores the requested revision results before it selects
identity and archive data. These changes cannot correct migration 027.

## Decision

Use SQLite 3.53.7 as a temporary workaround. Build the CLI from the
[3.53.7 source tag](https://github.com/sqlite/sqlite/tree/version-3.53.7).
Docker checks the SHA-256 digest before it extracts the archive. Use the same
CLI in the test, debug, and production images. Keep migration 027, the default
SQLite limits, and `-bail` unchanged.

When SQLite publishes a stable release with the
[CLI fix](https://github.com/sqlite/sqlite/commit/dba2ea50ac26e893b482628b6bbcc7ccf4ef339a),
test the [latest stable SQLite release](https://www.sqlite.org/chronology.html)
with all the checks below. If the checks pass, update all three images together.
If Alpine supplies that version, use its package and remove the SQLite build
stage. Otherwise, update the source tag and SHA-256 digest together.

## Consequences

An Alpine package update cannot change the SQLite CLI in a new build.
The source build adds time to a clean build. Until we use the Alpine package
again, maintainers must check for SQLite security updates and apply them.

## Verification

Build the image without cached layers. Initialize a new database. Test
upgrades through migrations 027 and 028. Check that invalid data causes a
rollback. Check that the CLI binds text parameters with `-bail` and executes
the next statement.

Also test an existing database with schema 033 or later. Run the complete
application queries with the proposed SQLite CLI.

1. Run the `variant revision publication faults` test. Check all eight
   reasons, the stored counts, rollback and retry. Also publish a valid run.
2. Run the `userscript local-state` and `variant runtime revision-chain`
   tests. Compare `gallery-status` with `GET /api/galleries.sh`. Include
   duplicate and unknown GIDs and an archive from an earlier revision.

Run the complete playground test suite and check the latency limits in ADR-0009.

With Alpine 3.25.1 and SQLite 3.53.7, all 219 tests passed on `linux/amd64`
when we set the pin. After the query changes, all 221 tests passed.
All 16 HTTP checks met the warm p95 limit of 500 ms with 20 samples each.

SQLite 3.54.1 passed the publication tests on a database that SQLite
3.53.7 initialized with schema 033. The CLI and CGI returned the same
gallery data for 50 GIDs. These checks did not run migration 027 with
SQLite 3.54.1.
