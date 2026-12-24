# Update service — weekly Postgres/Redis container updates

Keeps the database containers behind Authentik and Paperless-ngx on ubuntu-1
patched, once a week, without ever crossing a major version.

| Stack | Postgres | Redis |
|---|---|---|
| authentik | `authentik_postgresql` (`postgres:18-alpine`) | — |
| paperless | `paperless_db` (`postgres:18-alpine`) | `paperless_redis` (`redis:8-alpine`) |

Authentik 2025.10+ no longer uses Redis, so `authentik_redis` was removed on
2026-12-24. Its old data directory `/home/hugo/authentik/redis` (bind mount) is
kept for now and can be deleted later. `REDIS_SERVICE` in the config is optional
per stack.

## How it works

`db-container-update.timer` runs every Sunday at 04:15 Europe/Stockholm
(`Persistent=true`, so a missed run is caught up after boot), and starts
`/usr/local/sbin/db-container-update`. It first backs up every stack, then
processes one stack at a time:

1. **Backup of all stacks**, on every real run and before any container is
   touched (also with `--only`): for both Authentik and Paperless, `pg_dumpall`
   (gzip, checked for completeness) and, where the stack has Redis, a Redis
   `SAVE` + `dump.rdb` copy go to
   `/var/backups/db-container-update/<UTC-timestamp>/<stack>/` (root, 0700/0600,
   with `SHA256SUMS`). If any backup fails, nothing is updated and Kuma gets
   `down`. Retention is 60 days, and the newest 8 runs are always kept.
2. **Preflight** per stack. The image tag must be pinned to a major (`<major>[-variant]`),
   and the running container must match `docker compose config --hash`.
   Drift stops the run for manual review. The current digest is compared
   with Docker Hub's index digest; that lookup goes through the Hub API, so it
   does not count against the anonymous pull rate limit.
3. **Update.** Each service that has a new digest is pulled (with retries on
   HTTP 429) and recreated with `up -d --no-deps`, Redis first. After each one
   the script checks that the container is healthy, that `pg_isready` +
   `select 1` or `redis-cli ping` succeeds, and that the major version is
   unchanged.
4. **App checks.** For Authentik: `authentik_server` and `authentik_worker`
   are healthy and `/-/health/ready/` returns 200. For Paperless:
   `paperless_ngx` is healthy, the login page returns 200, and a Django DB
   query plus a Celery broker ping succeed (run as the `paperless` user).
5. **Rollback** on any failure: the previous image, kept as
   `db-container-update/rollback:<stack>-<svc>-<ts>`, is retagged and the
   service is recreated. If a Redis service stays unhealthy, the pre-update
   RDB is restored. Later stacks are skipped. Old images are only untagged
   after a verified update, and only the newest rollback tag per service
   is kept.
6. **Alerting.** The script pushes `up`/`down` with a summary to an Uptime
   Kuma push monitor (interval 8 days, Telegram notification). A failed run
   sends `down`, and a missing run times out after 8 days.

Newer major versions, for example Postgres 18→19, are only
listed in the log and the Kuma message (`MANUAL major upgrade available`).
They need a planned migration. Check first that both Authentik and Paperless-ngx
support the new Postgres major (their CI matrices and sample compose files);
on 2026-12-24 that was at most Postgres 18.

### Postgres major upgrade (done 16→18 on 2026-12-24)

Use dump/restore into a **new** host directory, so the old data directory stays
untouched and rollback is just restoring the old compose file:

1. Pre-pull the new image and rehearse the restore in a throwaway container;
   compare per-table `count(*)`, sequences and object counts. From PG18,
   `pg_constraint` also contains NOT NULL constraints (`contype = 'n'`), so
   exclude those when comparing with an older major.
2. Stop the apps, then dump: `pg_dumpall --globals-only`, `pg_dump -Fc` and a
   full `pg_dumpall`. Stop Postgres, tar the old data directory, and save the
   compose file.
3. In compose: change the image and mount a new directory at `/var/lib/postgresql`
   (the postgres 18+ images use `PGDATA=/var/lib/postgresql/<major>/docker`).
   Create the directory as **uid 70** (the alpine `postgres` user); if it is
   root-owned with 0700, initdb fails with `Permission denied`.
4. Start Postgres, restore the globals (only `role ... already exists` is OK)
   and `pg_restore --exit-on-error --single-transaction`, run `vacuumdb -Z`,
   compare the counts, and start the apps.

A Redis major upgrade (7→8) can read the old RDB, but the old version cannot
read the new one. Keep a copy of `dump.rdb` from before the upgrade for rollback.

## Install / update

```bash
ansible-playbook -i inventory/semaphore_inventory.yml.local \
  update_service/deploy_db_container_updates.yml \
  -e db_update_kuma_push_url=https://uptime-kuma.example/api/push/<token>
```

Omit `-e db_update_kuma_push_url=...` to keep the existing
`/etc/db-container-update/kuma.env`. Compose files are not edited by the
playbook; they come from this repo's checkout on ubuntu-1.

## Manual use

```bash
sudo db-container-update --dry-run              # read-only; also test-runs pg_dumpall
sudo systemctl start db-container-update.service   # same as the timer
journalctl -u db-container-update.service -n 50
sudo db-container-update --only paperless --service paperless_redis --force-recreate \
  --simulate-failure healthcheck                 # alarm + rollback test (brief Paperless Redis restart)
sudo db-container-update --simulate-failure preflight   # alarm test without touching containers
```

## Restore from backup

```bash
D=/var/backups/db-container-update/<ts>/<stack>
sudo sha256sum -c $D/SHA256SUMS
# Postgres (full cluster dump, includes DROP/CREATE):
sudo zcat $D/pg_dumpall.sql.gz | docker exec -i <pg-container> sh -c 'psql -U "$POSTGRES_USER" -d postgres'
# Redis: stop the container, copy redis-dump.rdb to <data dir>/dump.rdb, start it.
```
