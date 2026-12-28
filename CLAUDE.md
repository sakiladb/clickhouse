# CLAUDE.md

Maintainer guide for **`sakiladb/clickhouse`** — a ClickHouse Docker image preloaded with the
[Sakila](https://dev.mysql.com/doc/sakila/en/) sample database (ported from the MySQL Sakila via
[jOOQ](https://www.jooq.org/sakila)), published to
[Docker Hub](https://hub.docker.com/r/sakiladb/clickhouse) and
[GitHub Container Registry](https://github.com/sakiladb/clickhouse/pkgs/container/clickhouse).

> One of the [`sakiladb`](https://github.com/sakiladb) image family (`postgres`, `mysql`, `mariadb`,
> `sqlserver`, `oracle`, `clickhouse`, `rqlite`). The release machinery in
> [How releases work](#how-releases-work) is **shared across the family** (the reference template
> lives in [`sakiladb/postgres`](https://github.com/sakiladb/postgres)); the build details in
> [How the image is built](#how-the-image-is-built) are **ClickHouse-specific**.

## Purpose

These images exist primarily as **test fixtures for the [`sq`](https://github.com/neilotoole/sq) CLI**.
`sq`'s suite runs against every variant and asserts a uniform Sakila schema, so each image must expose
the **same object set: 16 tables + 7 views**. Treat that as a hard consistency contract.

Because the schema is coupled to `sq`'s tests, **a schema change here is a cross-repo change**: `sq`'s
expectations (`testh/sakila/sakila.go`, `libsq/driver/driver_test.go`, `cli/cmd_inspect_test.go`) must
be updated in lockstep or its suite breaks against the new image.

## The dataset

The standard Sakila database, in the `sakila` database, owned by the `sakila` user: **16 tables +
7 views**, reconciled to the canonical `sakiladb/mysql` (all verified byte-identical to
postgres/mysql). ClickHouse-specific reconciliations:

- **`film_list` is deterministic.** It aggregates the cast with
  `arrayStringConcat(arraySort(groupArray(...)), ', ')` — the `arraySort` makes the order stable
  (plain `groupArray` is non-deterministic), so the output matches the rest of the family byte-for-byte.
- **`actor_info` + `nicer_but_slower_film_list` added** (→ 7 views). `actor_info` uses a **two-stage
  `GROUP BY` rewrite** (titles per `(actor, category)`, then categories per actor) because ClickHouse's
  correlated-subquery support is weak; `arraySort` at each level keeps it deterministic.
- **`film_text` is populated + full-text-searchable.** It carries a stable **`tokenbf_v1`** data-skipping
  index over `lowerUTF8(concat(title, ' ', description))`. Unlike Oracle Text / SQLite FTS5, a
  `tokenbf_v1` index adds **no tables** and changes no columns, so it is invisible to the schema sq
  inspects — `hasToken(...,'astronaut')` returns 78, parity with the family.
- **`active` is `Bool`** on `customer` and `staff` (was `UInt8`). `Bool` is a ClickHouse alias for
  `UInt8`, so this is a zero-cost idiom upgrade; the positional integer data loads unchanged.
- **`customer_list` / `staff_list` use `` `zip code` ``** (the canonical spaced identifier).

ClickHouse has no foreign keys, triggers, or stored routines — the tables are `MergeTree` engines and
relationships are documented in comments. This is inherent to the engine and `sq`-invisible.

## How the image is built

*(ClickHouse-specific.)* `Dockerfile` is a two-stage build that **bakes the data directory** into the
image (postgres-style), so the container is ready to query within seconds of `docker run`. The
base-image version is parameterized by an `ARG CH_VERSION` (a ClickHouse release, `YY.M`; default =
newest, kept equal to `LATEST_VERSION`), which the release workflow sets per build:

1. **`builder` stage** — `FROM clickhouse/clickhouse-server:${CH_VERSION}-alpine`, starts
   `clickhouse-server`, **asserts `SELECT version()` is `${CH_VERSION}.x`** (the build fails
   otherwise, so a tag can never disagree with the server inside), runs the schema, the data, then
   the finalize step, **asserts the result is 16 tables + 7 views with data**, stops the server,
   and copies the populated `/var/lib/clickhouse` data tree. The step is **fail-closed**
   (`set -eu`; never append `|| true`): any load error fails the build. A multi-platform build runs
   the step for both platforms at once in a shared network namespace, so the build-time server
   listens on a **per-architecture port** (`TARGETARCH`) and every client call goes through the
   step's `ch()` helper, which targets that port. (A swallowed error plus a port clash once
   published an empty arm64 `:26.8`.)
2. **final stage** — `FROM` the same base again, copies the baked data tree + the `sakila` user
   config; the base entrypoint starts the server against the pre-loaded data.

| File | Role |
|------|------|
| `1-clickhouse-sakila-schema.sql` | Schema: `MergeTree` tables (incl. `film_text` + its `tokenbf_v1` index) and views. |
| `2-clickhouse-sakila-data.sql` | Data (`INSERT … VALUES`, positional — do not reorder columns). |
| `3-clickhouse-sakila-finalize.sql` | Populate `film_text` from `film` (must run **after** the data load). |
| `users.xml` | Creates the `sakila` user (`p_ssW0rd`). |
| `listen.xml` | Has the server listen on all addresses (see [Readiness](#readiness-healthcheck)). |

> `convert_data.py` regenerates the data file from the MySQL Sakila dump (only needed if the data
> itself must change).

### Readiness (HEALTHCHECK)

The final stage declares a `HEALTHCHECK` that runs `clickhouse-client --query "SELECT 1"` over the
native protocol, so the container reports `healthy` once it is serving. (The image's embedded config
does not serve the HTTP interface on localhost, so the probe uses the native client rather than HTTP
`/ping`.)

The probe runs inside the container, so `healthy` doesn't prove that the published ports work. Since
26.12, the base image's entrypoint has the server listen only on localhost if the `default` user has
no password, as in this image. `v26.12.0` was published like that: healthy, but unreachable.
`listen.xml` makes the server listen on all addresses, and `.github/scripts/smoke-test.sh` connects
from outside the container. The Docker workflow runs it before anything is pushed. Locally:
`docker build -t sakila-ch . && bash .github/scripts/smoke-test.sh sakila-ch`.

> **Family convention:** every `sakiladb` image declares a `HEALTHCHECK` using its engine's native
> probe; the readiness *contract* (`healthy` = ready to serve) is uniform.

## How releases work

*(Shared across the `sakiladb` family — see [`sakiladb/postgres`](https://github.com/sakiladb/postgres)'s
CLAUDE.md for the full description, incl. attestations.)* Releases are **tag-driven**: a single
`master` branch, and pushing a semver tag publishes the image, multi-arch
(`linux/amd64,linux/arm64`), to **both Docker Hub and GHCR**, **cosign-signed**, with provenance +
SBOM attestations.

**ClickHouse-specific: the version is `YY.M`, not a major.** ClickHouse versions are `YY.M.patch.build`
with roughly monthly releases, so a "major" is just a year spanning a dozen differing releases. The
unit that matters is the release, `YY.M`, so the git tag is `v{YY}.{M}.{x}` and the Docker tag is
`{{major}}.{{minor}}`: **`v25.8.0` publishes `:25.8`, which runs ClickHouse 25.8.x**. The patch
(`x`) is sakiladb's own revision of that release.

A release also **creates the GitHub Release** for its tag: a separate `release` job (the only job
with `contents: write`) runs after the build job succeeds. The body names the published image tags,
the digest and the ClickHouse version, followed by GitHub's generated notes. It gets the "Latest"
badge only when the image got the `latest` tag (`is_latest`), and passes `--latest=false` otherwise.
A re-run updates the existing Release instead of failing. If the job fails the run goes red, but the
image is already published: re-run the failed job.

### Tag policy

Upstream supports a regular release for about three months and an **LTS** release (the `.3` and `.8`
of each year) for about a year. So this repo publishes **the newest release plus the LTS releases**,
and nothing else. The policy is two values in **`.github/clickhouse-policy.env`**:

```
LATEST_VERSION="26.11"
LTS_VERSIONS="26.8 26.3 25.8 25.3"
```

| Docker tag | Points at | Moves |
|------------|-----------|-------|
| `:YY.M` (`:26.8`) | exactly that ClickHouse release | never (only rebuilt by a re-release) |
| `:YY` (`:26`) | that year's newest LTS in `LTS_VERSIONS` | at most once a year: `YY.3` (March) → `YY.8` (August) |
| `:latest` | `LATEST_VERSION` | with each new newest release (about monthly) |

- **Allowed-version gate.** A release whose `YY.M` is neither `LATEST_VERSION` nor in `LTS_VERSIONS`
  **fails before anything is built or pushed** (`v26.10.0` is rejected once `26.11` is newest). A
  former newest that isn't an LTS simply stops being publishable; its `:YY.M` tag stays in the
  registries as it was.
- **`:YY` is LTS-only.** It is emitted only for the highest entry of that year in `LTS_VERSIONS`
  (`26.8` for `26`, `25.8` for `25`). `26.3` held `:26` only until `26.8` was listed; re-releasing
  `26.3` afterwards publishes `:26.3` alone. A non-LTS release never gets `:YY`, even when it is the
  newest. There is no upstream equivalent (`clickhouse-server:26-alpine` doesn't exist); the year tag
  is this repo's own "a stable ClickHouse from year YY" for consumers who don't want to chase months.
- **Patch updates are deliberately not tracked.** A tag changes only when it is re-released: `:26.8`
  holds whatever `26.8.x` was current at build time. These are test fixtures, so a stable image
  matters more than upstream's latest patch. Rebuild one on purpose with the republish recipe.
- **Old LTS entries stay.** Out-of-support LTS releases (`25.8`, `25.3`) remain in `LTS_VERSIONS`
  and in the registries as frozen fixtures. Removing an entry is a human decision; it only stops
  that release from being re-released (it deletes nothing).

### How the workflow applies it

- **One release predicate, `IS_RELEASE`:** true only for a *push* of a `v*.*.*` tag. Every
  publishing step (login, image push, `latest`, signing, attestations, README sync) is gated on it.
  Branch pushes, PRs, and manual `workflow_dispatch` runs are build-only smoke tests, **including a
  manual run against a tag ref**, which would otherwise let a `ch_version` input publish a different
  ClickHouse under the tag's name.
- **The README is the one thing published outside a release.**
  `.github/workflows/dockerhub-description.yml` syncs `README.md` to the Docker Hub description
  whenever it changes on `master` (or on a manual run from `master`), so a README fix doesn't wait
  for the next release. It publishes only the description, never an image.
- The **"Determine ClickHouse version" step** runs `.github/scripts/resolve-version.sh`, which
  computes the release: on a release, always from the tag (`v25.8.1` → `25.8`); on a build-only run,
  from the `ch_version` input if given, else the tag (if run against one), else the checked-out
  `LATEST_VERSION`. It is validated (`YY.M`, digits only) and passed as `--build-arg CH_VERSION=…`.
  Build-only runs get no `latest` and no `:YY`, are not subject to the gate (a manual run of any
  `ch_version` builds), and never call the API.
- On a release the script fetches **`.github/clickhouse-policy.env` from the default branch** at run
  time (`gh api …/contents/…?ref=<default branch>`), fails closed if either value can't be read or
  parsed, applies the gate, and sets the `is_latest` and `year_tag` outputs that the metadata step
  keys on (`flavor: latest=false`; nothing is auto-assigned).

`latest` and `:YY` are deliberately not decided from the tagged commit's own copy of the policy,
which goes stale as soon as `master` moves on. So for any release whose tagged commit includes this
workflow, **tag-push order and re-runs are irrelevant**: `latest` and `:YY` follow `master`, and
republishing an older release can't take either back. Corollary: a policy change must be **on
`master` before** the new tag is pushed (the recipes below do this), or that release is rejected by
the gate or misses its tags.

The protection lives in the workflow and its script, and a tag push or re-run always executes them
*as of the tagged commit*. So **release tags must point at a commit that includes this workflow**
(normally `master` HEAD). A new tag on an older commit runs that commit's old workflow, which decides
from its own copy (or, before `YY.M` tags, publishes `:25` from `latest-alpine`), and is not
protected. To republish an old release, tag from `master`, never from the old release's commit.

**Push release tags one at a time, and wait for each Docker run to finish before pushing the next.**
The workflow's concurrency group is per ref, so runs for two different release tags can overlap. The
moving tags (`:YY`, `latest`) are decided at the start of a run and pushed at the end, so a slower run
can push them from a decision that a faster one has since superseded, moving them backwards. Releasing
serially avoids this; nothing in the workflow enforces it.

`resolve-version.sh` and `clickhouse-policy.sh` are covered by `*_test.sh` next to them (a stub `gh`
stands in for GitHub); the `Scripts` workflow runs them with `shellcheck`. Locally:
`bash .github/scripts/resolve-version_test.sh && bash .github/scripts/clickhouse-policy_test.sh`.

> **Why the policy is not in the workflow's `env`:** the weekly bump below pushes with
> `GITHUB_TOKEN`, which GitHub does not allow to change files under `.github/workflows/`.

### The weekly policy-bump PR

`.github/workflows/clickhouse-policy.yml` runs every Monday at 12:00 UTC (and on demand: Actions ▸
ClickHouse policy ▸ Run workflow). It reads upstream's release tags (`ClickHouse/ClickHouse`,
`vA.B.C.D-stable` / `-lts`) and computes:

- `LATEST_VERSION`: the highest `YY.M` with a `-stable` or `-lts` release (never moves backwards);
- `LTS_VERSIONS`: the current list plus any upstream `-lts` release newer than its newest entry,
  newest first. **It never removes an entry**, and never re-adds an older one a human dropped.

If either differs from `master` (or the Dockerfile default has drifted from `LATEST_VERSION`), it
opens **one PR on the fixed branch `bot/clickhouse-policy`** bumping the policy file and the
Dockerfile's `ARG CH_VERSION` default, or force-updates that PR if it is already open. If nothing
differs it does nothing, and it never closes anything. It uses only `GITHUB_TOKEN`; no external
service is involved.

**The build check on that PR.** A PR opened with `GITHUB_TOKEN` does not trigger other workflows, so
the Docker workflow would not run on it. `workflow_dispatch` is the exception, so the job starts a
manual run of the Docker workflow against the branch (`gh workflow run docker-publish.yml --ref
bot/clickhouse-policy`, hence its `actions: write`). That run is build-only like every manual run,
builds the proposed `LATEST_VERSION`, and shows under the PR's checks because it runs on the branch's
head commit. It also proves the upstream `clickhouse-server:YY.M-alpine` image exists and loads the
schema. The job starts it whenever the branch's head commit has no Docker run yet, so a run that
failed after pushing the branch is made up for the next week. If the check is missing, run that
command by hand.

**When the PR appears:**

1. Check the Docker build is green (a new ClickHouse release occasionally breaks the schema or data
   load; fix that on the PR branch or in a separate PR first).
2. Merge. **Merging publishes nothing**: it is a push to `master`, i.e. build-only.
3. Run the `git tag … && git push …` commands from the PR body (listed only for versions with no
   `vYY.M.*` tag yet), **one at a time, waiting for each Docker run to finish**. That is the release.
4. Do the after-release steps below.

Not acting is safe: the PR just stays open and is updated in place each week. GitHub disables
scheduled workflows after 60 days without repository activity; re-enable it in the Actions tab.

### Recipe: release a new newest ClickHouse (e.g. 26.12)

Normally: merge the weekly PR, then run the command it gives. By hand:

```bash
git switch master && git pull
# 1. In .github/clickhouse-policy.env, bump:  LATEST_VERSION="26.12"
# 2. Bump the Dockerfile's `ARG CH_VERSION=26.12` default to match.
git commit -am "clickhouse 26.12 is now the newest"
git push origin master                       # build-only smoke test
git tag v26.12.0 && git push origin v26.12.0 # publishes `26.12` + `latest`
```

When releasing several versions, push one tag, wait for its Docker run to finish, then push the next
(see [How the workflow applies it](#how-the-workflow-applies-it)).

Nothing to "demote": the previous newest stops getting `latest` automatically, and (unless it is an
LTS) can no longer be released at all.

### Recipe: release a new LTS (e.g. 27.3)

A new LTS is usually also the newest release, so it is the recipe above plus one line: add it to the
front of `LTS_VERSIONS` (`"27.3 26.8 26.3 25.8 25.3"`) in the same commit. Then:

```bash
git tag v27.3.0 && git push origin v27.3.0   # publishes `27.3` + `27` + `latest`
```

In August, `v27.8.0` moves `:27` from 27.3 to 27.8. That is the year tag's one move.

### Recipe: republish or rebuild a release (e.g. 26.8)

Only releases the policy allows (the newest and the LTS list) can be republished.

```bash
git switch master && git pull
git tag -l 'v26.8.*'                         # pick the next unused patch
git tag v26.8.1 && git push origin v26.8.1   # publishes `26.8` (+ `26`, as 26's newest LTS); `latest` untouched
```

The tag **must** go on `master` HEAD, not on the old release's commit (see above).

To preview without publishing: Actions ▸ Docker ▸ Run workflow ▸ `ch_version = 25.8`, or locally
`docker build --build-arg CH_VERSION=25.8 .`. A manual run never publishes, whatever ref it is run
against, and may build any ClickHouse release.

After any release: pull the image, confirm `SELECT version()` and the schema (16 tables + 7 views),
confirm `latest` and the year tag point where the policy says, and update the README "Available
versions" table (and Changelog, if user-visible).

> **Legacy `:25` tag (history).** Releases `v25.0.0`–`v25.0.4` predate this scheme: they built from
> `latest-alpine` and published `:25`, where `25` was a release counter, not a ClickHouse version
> (that `:25` ran ClickHouse 26.5). `v25.8.0` (2026-11-29) replaced it: `:25` is now "2025's newest
> LTS" and runs ClickHouse 25.8, like every other year tag. A new `v25.0.x` tag is rejected by the
> allowed-version gate.

## Conventions

- **Credentials:** database / user / password = `sakila` / `sakila` / `p_ssW0rd`.
- **Tags:** Docker tag is the ClickHouse release, `YY.M` (`25.8`, `26.11`); the year tag `YY` on
  that year's newest LTS; `latest` on the newest. Git tags are `v{YY}.{M}.{PATCH}`: major.minor is
  the ClickHouse release, the patch is sakiladb's own revision (`v25.8.0` → `v25.8.1`).
- **Policy file format is strict.** `.github/clickhouse-policy.env` is parsed with `sed`, not
  sourced: `NAME="value"` at the start of a line. Likewise the Dockerfile's `ARG CH_VERSION=YY.M`
  line, which the weekly workflow rewrites.
- **No AI attribution** in commits, tags, PRs, or any other content.
