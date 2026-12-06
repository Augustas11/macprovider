# Pearl coordinator rollout: runtime apply and catalog activation

Read this before any change to the production coordinator on Pearl
(`coordinator.malibu.tech`, `api.malibu.tech`). Every rule below comes from the
2026-10-05/06 v1.8.216 → v1.8.218 rollout, which cost about 50 minutes of buyer
outage across four incidents. Mechanics of the updater itself are in
[`ops/runbooks/pearl-release-updater.md`](../../ops/runbooks/pearl-release-updater.md).

## Hard rules

1. **State the downtime to the operator before every Pearl mutation.** Do it
   before you start, never after. The figure depends on whether the candidate
   changes the database schema. `pearl-runtime.sh` compares the candidate's
   `database_schema_fingerprint` (its `pearl-release.json`) with the one in
   Pearl's `current-release.json`, both read-only:
   - **Same fingerprint: about 1–2 minutes of coordinator/gateway restart.**
     The v1.8.285 apply had both back within about 90 s, then the updater ran a
     ~5.5 min rollback-point verification with services up.
   - **Different or unknown: buyers held with 503, typically about 1–2
     minutes** (last measured: v1.8.286 80 s; v1.8.288 94 s apply, 116 s
     buyer hold); buyers stay held until the serving gates pass. The updater
     keeps the gateway's buyer hold on until the release commits, so a
     rollback can still restore the databases (SPEC-006-R027).

   `pearl-runtime.sh` also prints the last measured apply downtime from the
   updater audit log when it can read it. A catalog activation means a
   coordinator restart of seconds.
2. **Never cut a runtime release to ship tooling only.** If the coordinator and
   gateway code is identical to what is live, a new runtime apply buys nothing
   and still costs a restart. v1.8.218 took the network down for 19 minutes to
   deliver a deploy-script fix. Prefer fixing the tooling so that it does not
   require the running version to change. If a tag really is required, say so
   and quote the downtime first.
3. **One Pearl actor at a time.** Before writing, check `ListAgents` and the
   release trains for other sessions (#1690 Trusted Pool, CLI promotion). Agree
   on who holds Pearl, and hand it back explicitly when done.
4. **Reproduce against real data before retrying a failed apply.** Every failed
   apply is another outage. The failed transaction's snapshot stays under
   `/var/lib/macprovider-pearl-updater/transactions/<id>-v<ver>/databases/`.
   Inspect that snapshot, not the live DB.

## Preflight (every time)

```bash
ssh pearl 'df -h /; du -sh /var/lib/macprovider-pearl-updater/transactions;
  systemctl list-units --all "mp-update*" --no-legend; pgrep -af "pearl-update|deploy-pearl";
  curl -s https://coordinator.malibu.tech/healthz; readlink /opt/macprovider/autotune/current'
```

- **Disk.** Each runtime apply snapshots every SQLite DB: about 13 GB for
  `coordinator.db` as of 2026-10. Unless the retention hotfix is installed,
  snapshots are never pruned. On 2026-10-06, 117 GB of snapshots had the disk at
  95%. Keep the two newest committed transactions, which are the live rollback
  points. Delete older ones only with the operator's OK. Below
  `billing_compat_floor` they cannot be restored anyway. With the #1749 updater
  installed, each successful apply prunes older `databases/` payloads to
  `PEARL_UPDATER_SNAPSHOT_RETENTION` (default 3). An apply whose signed server
  source is unchanged takes no DB copy (`ops/runbooks/pearl-release-updater.md`,
  Database snapshots).
- **Locks.** `/run/lock/macprovider-pearl-updater.lock` and
  `/opt/macprovider/.coordinator-deploy.lock` must both be free
  (`flock -n <lock> true`).

## App Attest recorder one-time

The coordinator records App Attest verifications through the
`app_attest_recorder` role (SPEC-033 §2.7, §5.7.1). It reads the DSN from
`onboarding.app_attest_record_dsn`, or from `ONBOARDING_APP_ATTEST_RECORD_DSN` in
`/etc/macprovider/coordinator.env` when the config leaves it unset, which is the
case on Pearl. A full deploy (`deploy-pearl-vps.sh`) refuses without it.
Provision it once, before the first runtime apply that carries the App Attest
endpoints. `scripts/ops/pearl-runtime.sh` shows this as step
`app_attest_recorder`, before the apply, and runs it with `next --run`. The step
itself restarts nothing and causes no downtime; the apply's coordinator restart
loads the new variable.

The step copies `app-attest-recorder-bootstrap.sql` and
`provision-app-attest-recorder.py` to a temporary directory on Pearl and runs
the script as root. The script:

- reads `COORDINATOR_PARTNER_KEYS_ADMIN_DSN` and `ONBOARDING_POSTGRES_DSN` from
  `/etc/macprovider/coordinator.env` as data;
- generates the password on Pearl and passes only its SCRAM-SHA-256 verifier to
  the bootstrap SQL (through `\getenv`), which first switches off statement
  logging for its session; the admin role must be a superuser or hold `SET` on
  those logging parameters, otherwise the bootstrap stops before any credential
  is sent;
- writes `ONBOARDING_APP_ATTEST_RECORD_DSN` into the env file atomically, keeping
  its mode and owner;
- checks that the new DSN logs in as `app_attest_recorder` with only `SELECT` and
  `INSERT` on `provider_app_attest_verifications`.

Nothing secret is printed. A rerun with a working DSN changes nothing. A DSN
that is set but fails the check is refused; rerun the script with `--rotate` to
replace it.

**nginx is a manual, additive step**, as for the catalog-artifact routes
(`docs/runbooks/catalog-artifact-feed-release.md`). Before the runtime apply,
copy only the `location = /v1/providers/app-attest/challenge` and
`location = /v1/providers/app-attest` blocks from
`phase4-coordinator/dist/nginx-coordinator.malibu.tech.conf` into Pearl's
coordinator vhost, before its `location /v1/ { return 404; }`, then run
`nginx -t && systemctl reload nginx`. Both blocks use the existing
`ws_provider_rate` zone. Never copy the whole repo site file over Pearl's.
Until the new runtime is live, the routes answer 404 from the coordinator.

## Runtime apply (signed updater)

```bash
ssh pearl 'systemd-run --unit=mp-update-<ver> -p Environment=PYTHONDONTWRITEBYTECODE=1 \
  -p "Environment=PATH=/opt/macprovider-tools/sqlite-3.53.2/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
  -p UMask=0077 -p "ExecStopPost=/usr/local/sbin/macprovider-pearl-update --reconcile" \
  /usr/local/sbin/macprovider-pearl-update --apply --tag v<ver>'
```

- **SQLite version must match the coordinator.** The coordinator embeds
  modernc SQLite (3.53.2 at v1.8.218), while Pearl's system `sqlite3` is 3.45.1.
  The two round `julianday()` of sub-millisecond timestamps differently. So
  `integrity_check` under 3.45 falsely reports `row N missing from index
  idx_srao_drained_retention`, and the apply rolls back. Put the 3.53.2 CLI
  first on `PATH`, as above; it was built from the sqlite.org amalgamation at
  `/opt/macprovider-tools/sqlite-3.53.2/bin`. Never `REINDEX` with the older
  CLI: that corrupts the index for the coordinator's own engine. The #1749
  updater uses that binary by default (`PEARL_UPDATER_SQLITE_BIN` overrides it)
  and needs it, and each of its directories, to be root-owned and not group- or
  world-writable. It runs only `.backup` with traffic down, and checks the copy
  with `quick_check` after commit.
- **Timeouts.** Set `PEARL_UPDATER_SQLITE_SNAPSHOT_TIMEOUT_S=2400` for a DB over
  10 GB. Raise `PEARL_UPDATER_SERVICE_HEALTH_TIMEOUT_S` to 300 only when the
  release runs startup migrations on the money DB. Back up
  `/etc/macprovider/pearl-updater.conf` first, and restore both values
  afterwards.
- **The release must be dispatched on `main`.** The `production-release`
  environment only allows `main`:

  ```bash
  gh workflow run pearl-runtime-release.yml --ref main -f version=v<ver> -f prerelease=true
  ```

  Push the signed tag on `main`'s HEAD first. A weekly scheduled "Renew signed
  release discovery head" run waiting for antfleet-ops approval holds the same
  `production-release` concurrency group and blocks the release until it is
  approved.
- **Check the shared version namespace.** CLI candidates and Pearl runtime
  tags share `1.8.x`. Read the "Consumed identities" row in
  `docs/releases/cli-release-train.md` before picking a tag.
- **Watch for a stuck integrity check.** `ionice -c3` starves under live I/O.
  Use `nice -n 10 ionice -c2 -n7` for diagnostics. Do not use `.backup` on the
  live DB for diagnostics either: it restarts on every write and never
  finishes.

### With `pearl-runtime.sh`

`scripts/ops/pearl-runtime.sh` runs the rollout in two Pearl steps:

- **`apply`** runs the preflight above. It then checks that the updater's
  transactions directory has free space for the live databases and their WAL
  files (paths from `current-release.json`), plus a margin of 10% or 5 GB,
  whichever is larger. Without that record, the largest snapshot it keeps is
  the size estimate. It then applies any stats migrations already pending
  (below) and starts the updater unit. There is no separate plan step: the
  updater validates the signed release and takes its own locks before it
  changes anything. The stated downtime follows hard rule 1.
- **`health`** waits for the updater unit to exit and shows its result. The
  wait is bounded by `UPDATER_WAIT_MAX_S` (default 2700 s). The step requires
  the coordinator and gateway `/healthz` to report the tag and the gateway to
  report no `buyer_hold`, then applies the new binary's stats migrations. It
  prints one line with two measured figures from the updater audit log:
  - the apply downtime, from gateway stop to gateway start;
  - the buyer-visible downtime, from the drain's buyer hold to its release.

  Paste that line into `docs/releases/coordinator-release-train.md`; the
  script commits nothing.
- **`release_buyer_hold`** comes before every other step when the gateway
  `/healthz` reports `buyer_hold: true` and no updater unit (`mp-update-*`,
  `macprovider-pearl-updater.service`,
  `macprovider-pearl-updater-reconcile.service`) is active. See below.

### Release a stuck buyer hold

The hold has no timer. A rollout interrupted while buyers were held leaves the
gateway answering buyer routes with 503. That happens when the updater is
killed, or when its `--reconcile` fails or cannot reach the gateway.
`pearl-runtime.sh` then offers `release_buyer_hold` as the next step.

The step runs `sudo /usr/local/sbin/macprovider-pearl-update --reconcile` on
Pearl. The reconcile works through the interrupted transaction. It commits a
transaction that reached its commit point, or rolls it back following the
journaled database rule. It removes the start-held drop-in and releases the
hold. The step then requires the gateway `/healthz` to report no hold.

The step adds no downtime of its own: it ends a buyer outage. A rollback it
completes restarts the coordinator and gateway on the previous release. If the
hold persists, read the updater audit log (`gateway_buyer_hold*` and
`gateway_held_window*` events) before anything else.

### Rollout order for the buyer hold

The first apply of a release that carries the buyer hold runs under the
updater already installed on Pearl. That updater predates the hold and knows
nothing of it, so that apply behaves like every earlier one. Install the
`updater-bundle` (`PEARL_RUNTIME_TASK=updater-bundle`) after that apply, from
the running tag. From then on every apply holds buyers.

Other orders are harmless:

- **Bundle before the gateway carries the hold.** The new updater finds no
  hold endpoint (HTTP 404) and no `buyer_hold` key on `/healthz`. It records
  the decision to keep the live databases and drains as before.
- **Bundle never installed.** Applies keep the old behaviour.
- **Previous gateway after a rollback.** When the previous release has no
  hold, it starts open, because the drop-in is removed before the previous
  binaries start.

## Stats migrations

The signed updater never runs `coordinator stats-migrate`
(`ops/runbooks/pearl-release-updater.md`); only the full deploy does. A stats
migration that ships in a runtime release therefore stays pending until
someone applies it. `scripts/ops/pearl-runtime.sh` shows this as step
`stats_migrate`. It runs `stats-migrate --check` on Pearl with the installed
coordinator binary and is pending when any line of the output ends in
`pending`. A binary knows only the migrations it embeds, so they are applied at
two points, neither a stop of its own:

- **In the `apply` step, while no apply has run.** The installed binary may
  carry migrations an earlier release shipped and nobody applied. The apply
  step applies them before it starts the updater.
- **In the `health` step.** It waits for the updater unit, checks both
  `/healthz`, then applies the new binary's own migrations. A release is not
  done while they are pending; if they are still pending once the release is
  otherwise live, `stats_migrate` is offered as a step on its own.

Between the apply and the end of the updater unit the check is skipped, because
the binary is being replaced.

`next --run` takes the live-ops lock, then on Pearl, as root, runs
`stats-migrate` and re-runs `stats-migrate --check`; it fails if any migration
is still pending. The admin DSN is read from `COORDINATOR_PARTNER_KEYS_ADMIN_DSN`
in `/etc/macprovider/coordinator.env` as data (the file is not sourced), handed
to the coordinator in its environment, never passed in argv, and redacted from
the output along with any `postgres://` URL and `password=` pair; control
characters are stripped. If `PEARL_SSH` is unset or the check fails, the step
is blocked, and a live release is not reported done. Expected downtime: none; the coordinator is not restarted.

## Streaming walls (one-time)

The gateway streaming ceiling and its coordinator twin walls are 3600 s in the
tracked configs (SPEC-002 FR-P11a C2, SPEC-006 §17.7.1). Pearl preserves its
live `coordinator.yaml`, overlay and `gateway.yaml`, so a runtime apply does
not change them. Raise them once with:

```bash
PEARL_RUNTIME_TASK=stream-ceiling scripts/ops/pearl-runtime.sh status
PEARL_RUNTIME_TASK=stream-ceiling scripts/ops/pearl-runtime.sh next --run
```

Run it after the runtime release that ships the explicit `request_timeout`
terminal is live. The step edits only these keys and never lowers one:

| File | Key | Target |
|---|---|---|
| `coordinator.yaml` or the overlay (whichever sets it) | `routing.request_timeout_s` | 3600 |
| same | `provider_http.timeout_s` | 3600 |
| `gateway.yaml` | `timeouts.stream_ceiling_max_seconds` | 3600 |
| `gateway.yaml` | `timeouts.non_stream_request_seconds` | 3660 (above the coordinator wall, C2) |
| `gateway.yaml` | `timeouts.coordinator_header_timeout_seconds` | 3660 (covers the non-streaming wall, C2b) |
| `gateway.yaml` | `limits.model_max_output_tokens` entry `zai-org/glm-5.3-flash` | 65536 (SPEC-006 §5.4; added when absent, raised when lower; an operator map with other keys but no GLM entry is refused) |

When only the output limit changes and the coordinator already booted with its
files, only the gateway restarts.

It refuses a result that fails the deploy gate's C2/C2b relations, backs the
three files up under the backup root, validates the coordinator files with the
running coordinator, then restarts the coordinator and then the gateway. The
coordinator goes first so the gateway ceiling is never above the coordinator
walls. If a restart or its check fails, it restores the three files and
restarts both again, the gateway first for the same reason.

Expected downtime: one coordinator restart (about 5-40 s), then one gateway
restart (up to 40 s of drain). Buyer and provider traffic is interrupted for
each, and a stream still open when either stops is cut. The step is done when
the walls are at their targets and both services booted with the files on
disk.

## Catalog activation (full deploy)

The updater cannot activate a catalog: runtime releases carry `catalog: null`.
Activation is `phase4-coordinator/dist/deploy-pearl-vps.sh`, run from a clean
worktree at the **same tag that is running** (`git worktree add --detach
../macprovider-pearl-v<ver> v<ver>`). It restarts the coordinator once, which
takes seconds.

### Before running

1. **nginx.** The live `coordinator.malibu.tech` vhost needs locations for
   every feed the release binds: `/v1/catalog-artifacts(.sig)`,
   `/v1/continuous-batching-policy(.sig)` and, from the runtime that serves
   the signed release manifest (SPEC-023 §3.8), `/v1/catalog-release(.sig)`.
   Without the manifest routes CLIs fall back to the per-feed signatures, so a
   missing block does not break serving. Pearl nginx lags the repo, so diff
   the live file and add only the missing blocks. Then run `nginx -t` and
   reload. Never run the **gateway** `deploy-pearl-vps.sh`.
2. **coordinator.yaml autotune keys.** Add them under both locks, after
   `rate_card_sig_path`. The deploy preflight aborts if the pair does not match
   the release binding:

   ```yaml
     catalog_artifacts_path: /opt/macprovider/autotune/current/autotune-artifacts.json
     catalog_artifacts_sig_path: /opt/macprovider/autotune/current/autotune-artifacts.json.sig
     continuous_batching_policy_path: /opt/macprovider/autotune/current/continuous-batching-policy.json
     continuous_batching_policy_sig_path: /opt/macprovider/autotune/current/continuous-batching-policy.json.sig
   ```

   The file name is **`autotune-artifacts.json`**, not `catalog-artifacts.json`.
   Back up the pre-key YAML first.
3. **The live release must pass the new verifier.** Since #1803,
   `catalog-release.py verify-directory` requires
   `continuous-batching-policy.json` in every release, including the live one.
   A 09-25-era live directory installed before #1803 lacks it. Repair it from
   `b55463f6f`: copy `continuous-batching-policy.json`, its `.sig`, and the
   amended 09-25 `release.json` into the live release directory. Before
   touching live, verify a copy with the deploy's own `verify-directory`.

### Run, with an automatic restore

If the deploy rolls back after activation, `current` returns to the old release
while `coordinator.yaml` still names `autotune-artifacts.json`. The coordinator
then **crash-loops on the missing file**; this caused a 502 outage on
2026-10-06 01:16Z. Always chain the restore:

```bash
FORCE_RESTART=1 CONFIG_MODE=preserve-live \
  CATALOG_CANARY_PROVIDER_ID=<canary-provider-id> \
  CATALOG_CANARY_SSH_TARGET=<canary-ssh-target> \
  bash phase4-coordinator/dist/deploy-pearl-vps.sh \
  || ssh pearl 'readlink /opt/macprovider/autotune/current | grep -q <new-release> ||
       { cp -a <pre-key-backup> /opt/macprovider/coordinator.yaml;
         curl -sf http://127.0.0.1:8443/healthz || systemctl restart macprovider-coordinator; }'
```

- **Deploy-script fix.** Deploy scripts older than v1.8.218 (#1860) can never
  pass the post-restart smoke for an artifact-bound release, because they do
  not fetch `/v1/catalog-artifacts`. Use v1.8.218 or later tooling.
- **Canary (this caused three rollbacks on 2026-10-06).**
  - **Why it fails without a restart.** A 1.8.207 provider freezes the catalog
    reported by its local `/v1/status` at process start (HTTPServer
    `catalogStatus`). A `hello_ack` only stages the new envelope for the next
    hello, and is rate-limited to one refresh per 300 s. So the deploy's 180 s
    canary proof can never see the new release unless the canary process
    restarts.
  - **What to do.** As soon as public `/v1/autotune-release` reports the new
    `release_id`, run
    `launchctl kickstart -k gui/$(id -u)/live.malibu.provider` on the canary
    Mac.
  - **Verify and retry.** Then check
    `curl -s http://127.0.0.1:<status-port>/v1/status`. The `catalog.release_id`
    must be the new release with `buyer_serving` and `connected: true`. If it
    came up on the old release, kickstart it again right away. The first
    kickstart at 04:01:25 still loaded 09-25; the second, at 04:04:30, passed.
  - **Credentials.** The canary also needs its ssh key and the Keychain token
    operator token (from the operator's local secret store).
  - **Durable fix.** Have `deploy-pearl-vps.sh` kickstart the canary itself
    after the feed-identity proof (#1749).
- **A failed activation strands the fleet.** Providers that adopted the new
  catalog are rejected (`catalog_incompatible`) by the rolled-back coordinator.
  Each one waits out its own 300 s refresh gate, so capacity took 3–11 minutes
  to return. Get the canary right; do not "just retry".
- **Edit `coordinator.yaml` in place only.** Other sessions edit the same file
  (`compatibility_set.accepted_ids`, `trusted_pools`). Add and remove only your
  own keys, under both locks. Never restore a whole-file backup: on 2026-10-06
  that wiped another session's 1.8.217 accept.
- **stats-inventory-sync timer.** The "left stopped" message refers to the
  timer, which has been disabled since 2026-09-30. Leave it as it was.

## Router backend

Phase A router-only models (`SPEC-006-R030`, `Related: #2688`) deploy in this
order through `scripts/ops/`:

1. Deploy the signed runtime release (coordinator and gateway binaries) via
   `scripts/ops/pearl-runtime.sh status` and
   `scripts/ops/pearl-runtime.sh next --run` (with `PEARL_RUNTIME_TASK` unset).
   The coordinator stays backward-compatible with pre-035 PostgreSQL until
   `pearl-runtime.sh`'s `health` step applies migration
   `035_routed_billing_charges`. Note: once the first routed hold is inserted,
   coordinator `billing_compat_contract` advances to `8`.
2. Activate catalog and rate-card rows via `scripts/ops/catalog-activate.sh`
   while `router_backend` remains inactive in `gateway.yaml`.
3. Install the private `router_backend` config block into `gateway.yaml` and
   restart the gateway with
   `PEARL_RUNTIME_TASK=router-backend scripts/ops/pearl-runtime.sh next --run`.

## After any Pearl change

- Health and version:

  ```bash
  curl -s https://coordinator.malibu.tech/healthz
  curl -s https://api.malibu.tech/healthz
  ```

- Catalog: `/catalog/current` and `/v1/autotune-release` must show the intended
  release.
- Rate card: unchanged unless intended.
- Providers: `pool_ready` should recover within a few minutes.
- Restore any temporary updater-config values.
- Record the outcome in `docs/releases/coordinator-release-train.md`, including
  the exact downtime.
- Hand Pearl back to any waiting session, with the final `coordinator.yaml`
  autotune keys.
