# sakiladb/clickhouse

A ClickHouse Docker image preloaded with the [Sakila](https://dev.mysql.com/doc/sakila/en/) sample
database (ported from the MySQL Sakila via [jOOQ](https://www.jooq.org/sakila)). One of the
[`sakiladb`](https://github.com/sakiladb) image family.

These images exist primarily as test fixtures for [`sq`](https://github.com/neilotoole/sq), a
command-line tool for querying SQL databases and structured data — but they are free for anyone to use.

Available on [Docker Hub](https://hub.docker.com/r/sakiladb/clickhouse) and
[GitHub Container Registry](https://github.com/sakiladb/clickhouse/pkgs/container/clickhouse).

## Quick start

```shell
docker run -p 8123:8123 -p 9000:9000 -d sakiladb/clickhouse:latest
```

The image declares a Docker
[`HEALTHCHECK`](https://docs.docker.com/reference/dockerfile/#healthcheck), so you can wait for
readiness rather than guessing. Its status becomes `healthy` once ClickHouse is serving:

```shell
docker run -p 8123:8123 -p 9000:9000 -d --name sakila sakiladb/clickhouse:latest
until [ "$(docker inspect -f '{{.State.Health.Status}}' sakila)" = healthy ]; do sleep 1; done
```

> [!TIP]
> Building or testing on GitHub Actions? Pull from GHCR (`ghcr.io/sakiladb/clickhouse`). Docker Hub
> rate-limits pulls and CI runners share IP addresses, so the limit is reached quickly; GHCR isn't
> throttled the same way, especially from within GitHub's network.

## Connection

| Setting    | Value       |
|------------|-------------|
| host       | `localhost` |
| HTTP port  | `8123`      |
| native port| `9000`      |
| database   | `sakila`    |
| user       | `sakila`    |
| password   | `p_ssW0rd`  |

```shell
$ clickhouse-client -u sakila --password p_ssW0rd -d sakila -q 'SELECT actor_id, first_name, last_name FROM actor LIMIT 5'
```

## What's inside

The standard Sakila sample database — **16 tables and 7 views**, all owned by the `sakila` user, the
same object set as every other sakiladb variant.

| Tables (16) | Views (7) |
|------------|-----------|
| actor, address, category, city, country, customer, film, film_actor, film_category, film_text, inventory, language, payment, rental, staff, store | actor_info, customer_list, film_list, nicer_but_slower_film_list, sales_by_film_category, sales_by_store, staff_list |

`film_text` is a populated table with **working full-text search**, added as a stable `tokenbf_v1`
data-skipping index *under* the table (so the column set stays identical to every other variant):

```sql
SELECT title FROM sakila.film_text
WHERE hasToken(lowerUTF8(concat(title, ' ', description)), 'astronaut');
```

## Differences from other sakila variants

Every sakiladb variant exposes the **same Sakila fixture** — the same 16 tables and 7 views, with the
same data — so [`sq`](https://github.com/neilotoole/sq) can assert a uniform schema across all of them.
ClickHouse representation details:

- **Columnar engine.** Tables are `MergeTree`; ClickHouse does not enforce foreign keys and has no
  stored procedures, functions, or triggers (relationships are documented in schema comments). This is
  inherent to the engine and invisible to the uniform schema.
- **Full-text search uses `hasToken(...)`** (accelerated by the `tokenbf_v1` index), the ClickHouse
  analogue of postgres `@@` / MySQL `MATCH … AGAINST`.
- `film.special_features` is an `Array(String)`.
- **`staff.picture` is omitted (a permanent ClickHouse exception).** It is Sakila's only binary
  (`BLOB`) column, and ClickHouse has **no dedicated binary type**: its `String` type holds arbitrary
  bytes and deliberately stands in for `BLOB` / `VARCHAR` / `CLOB` / `TEXT`, so a column cannot be
  marked as binary rather than text. The bytes would store fine, but the column would inspect as text
  (`sq` reads `String` back as `kind.Text`, never `kind.Bytes`), so it is dropped rather than
  misrepresented as a string column. This is a by-design trait of ClickHouse, not a temporary gap or a
  pending upstream fix (the `String`-is-binary model is intentional), so unlike the other engines
  ClickHouse keeps this column omitted indefinitely. Engines with a real binary type (Postgres
  `bytea`, SQL Server `varbinary`, Oracle `BLOB`, SQLite / MySQL `BLOB`) keep the column, leaving
  ClickHouse the only sakiladb variant without it.

## Available versions

Tags name the **ClickHouse release** inside the image. ClickHouse ships a release roughly every month
(`YY.M`). Upstream supports most of them for about three months, and the long-term-support (LTS)
releases, the `.3` and `.8` of each year, for about a year. This image is published for the newest
release and for the LTS releases:

| Tag | What it is | When it changes |
|-----|------------|-----------------|
| `YY.M`, e.g. `26.8` | Exactly that ClickHouse release (`26.8.x`). | Never moves to another release. |
| `YY`, e.g. `26` | That year's newest LTS release (`26.3` from March, `26.8` from August). | At most once a year. |
| `latest` | The newest ClickHouse release. | About monthly. |

For a test fixture that doesn't change under you, use a `YY.M` tag. Upstream patch releases are
deliberately not tracked: a tag is rebuilt only when it is re-released here, so `26.8` keeps the
`26.8.x` it was built with. Only the newest release and the LTS releases can be published; a
non-LTS release stops being updated once a newer one is out.

Published versions:

| Tag | ClickHouse | Also tagged | Git tag |
|-----|------------|-------------|---------|
| `26.12` | 26.12 (newest) | `latest` | [`v26.12.0`](https://github.com/sakiladb/clickhouse/releases/tag/v26.12.0) |
| `26.11` | 26.11 | | `v26.11.0` |
| `26.8` | 26.8 LTS | `26` | `v26.8.1` |
| `26.3` | 26.3 LTS | | `v26.3.0` |
| `25.8` | 25.8 LTS | `25` | `v25.8.0` |
| `25.3` | 25.3 LTS | | `v25.3.0` |

> [!WARNING]
> **`:25` changed on 2026-11-29.** It used to be a legacy tag whose `25` was the image's own release
> number, and it ran ClickHouse 26.5. It is now "2025's newest LTS" like every other year tag, and
> runs ClickHouse **25.8**. If you need a newer ClickHouse, use an explicit `YY.M` tag (`26.8`,
> `26.12`) or `26`.

Every version is published to both [Docker Hub](https://hub.docker.com/r/sakiladb/clickhouse) and
[GitHub Container Registry](https://github.com/sakiladb/clickhouse/pkgs/container/clickhouse), is
multi-arch (`linux/amd64`, `linux/arm64`), and is signed with [cosign](https://github.com/sigstore/cosign).
Each image also carries [SLSA build provenance](https://slsa.dev/) and an SPDX
[SBOM](https://spdx.dev/) attestation (verify with `gh attestation verify`).

## Releasing a new version

Maintainers: releases are tag-driven. Pushing a semver tag `v{YY}.{M}.{x}` builds and publishes that
ClickHouse release (`v25.8.0` publishes `:25.8`); the patch number is this image's own revision.
Which releases may be published, and which get `latest` and the year tag, is set by
[`.github/clickhouse-policy.env`](./.github/clickhouse-policy.env) on `master`; a tag for any other
release fails without publishing. A weekly workflow compares that file with upstream's releases and
opens a pull request when a new release or a new LTS is out: merge it (that publishes nothing), then
push the tags its description lists. See [CLAUDE.md](./CLAUDE.md) for the full procedure.
Each release also creates its [GitHub Release](https://github.com/sakiladb/clickhouse/releases)
automatically.

## Changelog

### 2026-12-25

- **ClickHouse 26.12** (`v26.12.0`) was published as `26.12` and `latest`.

### 2026-11-29

- **First releases under the LTS tag policy**: `26.11` (also `latest`), `26.8` (also `26`), `26.3`,
  `25.8` (also `25`) and `25.3`. Each runs exactly the ClickHouse release it names.
- **`:25` now runs ClickHouse 25.8.** The legacy `:25` image (ClickHouse 26.5) has been replaced, as
  announced; see [Available versions](#available-versions).
- **`26.8` was rebuilt** (`v26.8.1`). The first build (`v26.8.0`) published a `linux/arm64` image
  with no `sakila` database; its `linux/amd64` image was fine. The cause was the image build, which
  could swallow a failed data load when the two platforms were built at once
  ([#9](https://github.com/sakiladb/clickhouse/pull/9)). The build now fails unless the image
  contains all 16 tables and 7 views. If you pulled `26.8` or `26` on arm64 before the rebuild, pull
  again.

### 2026-11-28

- **LTS-based tag policy.** Only the newest ClickHouse release and the LTS releases are published.
  A new year tag, `YY` (e.g. `26`), points at that year's newest LTS and moves at most once a year;
  `latest` stays on the newest release. Upstream patch releases are not tracked. The legacy `:25` tag
  will be repointed to ClickHouse 25.8 once its consumers have moved. No images were published by
  this change; the dataset and schema are unchanged.

### 2026-11-19

- **Tags now name the ClickHouse release** ([#5](https://github.com/sakiladb/clickhouse/issues/5)).
  Images are tagged `YY.M` (e.g. `26.8`, `25.8`) and built from the matching
  `clickhouse/clickhouse-server:YY.M-alpine` base, instead of a single `:25` tag built from
  whatever ClickHouse was newest that day. The build fails if the server inside does not report
  the tagged version. `latest` is pinned to the newest release. The old `:25` tag is frozen and
  deprecated. The dataset and schema are unchanged.

### 2026-06-30

- **Supply-chain attestations** (`v25.0.4`): published images now carry
  [SLSA build provenance](https://slsa.dev/) and an SPDX [SBOM](https://spdx.dev/)
  attestation, alongside the existing cosign signature (pushed to Docker Hub and
  GHCR as OCI referrers and to GitHub's attestation store; verify with
  `gh attestation verify`). Each release also self-verifies its attestations. The
  dataset and schema are unchanged.

### 2026-06-28

- **Maintenance release** (`v25.0.3`): CI and supply-chain hardening (release-gated registry login,
  SHA-pinned third-party actions, Dependabot for GitHub Actions). The Sakila dataset and schema are
  unchanged from the previous release.

### 2026-06-26

- **Restored faithful original data** (`v25.0.2`). The Sakila data is now byte-identical to the
  original MySQL Sakila: the Unicode accents stripped from international place names (e.g. `Réunion`,
  `Coruña`) are restored.
- **Reconciled to the consistent sakiladb fixture: 16 tables + 7 views.** Added `film_text` (populated,
  with a `tokenbf_v1` full-text index — `hasToken('astronaut')` = 78) and the `actor_info` (two-stage
  `GROUP BY` rewrite) and `nicer_but_slower_film_list` views; made `film_list`'s cast order deterministic
  (`arraySort`); `customer.active` / `staff.active` are now `Bool`. Output is byte-identical to the other
  variants.
- Added a Docker `HEALTHCHECK` (`clickhouse-client … SELECT 1`).

## License

[BSD 2-Clause](./LICENSE).
