# Server Infra Runbook

Reusable Docker infrastructure for multiple apps on one EC2 instance.

Services in this stack:

- Traefik (reverse proxy + TLS)
- Redis (queues / BullMQ, `noeviction`) and Redis-cache (app caches, `allkeys-lru`) with shared ACL users
- Postgres in Docker on every host (official `postgres:19` in production; PostGIS + pgvector image on staging and local)
- Uptime Kuma (always on)
- pgAdmin, RedisInsight, Portainer (`docker-compose.admin.yml`, `admin` profile — all environments)

This document is the operational guide for setup, maintenance, backup, and troubleshooting.

---

## Production Preflight Checklist

Run through this checklist before first production deploy:

- [ ] `.env` uses strong unique values (no `CHANGE_ME_*`)
- [ ] `redis/.users.acl` uses strong unique passwords for all users
- [ ] `ADMIN_IP_ALLOWLIST` is restricted to trusted admin IP/CIDR only
- [ ] DNS A records for admin subdomains point to this EC2 instance
- [ ] EC2 security group allows only `22` (restricted), `80`, and `443`
- [ ] Secret files exist and are permissioned to owner-only (`chmod 600`)
- [ ] Host `logrotate` is installed and Traefik access-log rotation is configured (`./scripts/setup-traefik-logrotate.sh`)
- [ ] `PORTAINER_EXPOSE=false` unless in an active maintenance window
- [ ] `POSTGRES_USER`, `POSTGRES_PASSWORD`, and `POSTGRES_DB` set (apps use host `postgres` on `backend-network`)
- [ ] **Staging and local only:** `POSTGRES_IMAGE` set to the GHCR PostGIS + pgvector image (see `.env.example`)
- [ ] `PGADMIN_EMAIL` / `PGADMIN_PASSWORD` set before starting pgAdmin
- [ ] Backup is configured (`S3_BUCKET`/`AWS_REGION` as needed + systemd timer enabled)
- [ ] Backup path tested (`./scripts/pg-backup.sh`) and restore command validated

CI and Postgres image publish via GitHub Actions — see [DEPLOYMENT.md](DEPLOYMENT.md). Servers are still updated with `git pull` and Compose.

---

## 1) Architecture and Security Model

### Networks

- `traefik-network`: ingress/reverse-proxy traffic
- `backend-network`: internal service traffic (apps -> Postgres/Redis/redis-cache)

### Compose files

| File                         | Purpose                                                                |
| ---------------------------- | ---------------------------------------------------------------------- |
| `docker-compose.yml`         | Always-on baseline: Traefik, Redis, Redis-cache, Postgres (`postgres:19`), Uptime Kuma |
| `docker-compose.staging.yml` | Staging differences: PostGIS + pgvector image, init scripts, lower memory |
| `docker-compose.admin.yml`   | pgAdmin, RedisInsight, and Portainer with `admin` profile (all envs)     |
| `docker-compose.local.yml`   | Local: HTTP Traefik routers + loopback Postgres/Redis ports              |

### Exposure model

- Production (`docker compose up -d` with `COMPOSE_FILE` including `docker-compose.admin.yml`):
  - `postgres`, `redis`, and `redis-cache` are internal only (no host-port publish)
  - Apps reach Postgres at host `postgres` port `5432` on `backend-network`
  - pgAdmin, RedisInsight, and Portainer require `--profile admin` (not started by default)
- Staging (also merge `docker-compose.staging.yml`):
  - Same exposure as production. Postgres image is PostGIS + pgvector instead of `postgres:19`
  - pgAdmin, RedisInsight, and Portainer need `--profile admin`
- Local (also merge `docker-compose.local.yml`):
  - Postgres / queue Redis (`6379`) / cache Redis (`6380`) bind to `127.0.0.1` only
  - local HTTP routers are enabled for testing
  - pgAdmin, RedisInsight, and Portainer need `--profile admin`

Set `COMPOSE_FILE` in `.env` (recommended) or pass `-f` flags on each command. See [Compose command reference](#compose-command-reference).

### Compose command reference

pgAdmin, RedisInsight, and Portainer live in `docker-compose.admin.yml` behind the `admin` profile. A normal `docker compose up -d` never starts them — you need `--profile admin` when you want a maintenance UI. pgAdmin on one host only sees Postgres on that same host.

**Recommended:** include `docker-compose.admin.yml` in `COMPOSE_FILE` on every host. Then day-to-day commands stay short; maintenance only adds `--profile admin`.

#### `COMPOSE_FILE` per environment

| Environment | Linux / macOS `COMPOSE_FILE` | Windows `COMPOSE_FILE` |
| ----------- | ---------------------------- | ---------------------- |
| Production  | `docker-compose.yml:docker-compose.admin.yml` | `docker-compose.yml;docker-compose.admin.yml` |
| Staging     | `docker-compose.yml:docker-compose.staging.yml:docker-compose.admin.yml` | `docker-compose.yml;docker-compose.staging.yml;docker-compose.admin.yml` |
| Local       | `docker-compose.yml:docker-compose.staging.yml:docker-compose.local.yml:docker-compose.admin.yml` | `docker-compose.yml;docker-compose.staging.yml;docker-compose.local.yml;docker-compose.admin.yml` |

#### Production

| Action | With `COMPOSE_FILE` set | Without `COMPOSE_FILE` (explicit `-f`) |
| ------ | ----------------------- | -------------------------------------- |
| Start stack | `docker compose up -d` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml up -d` |
| Status | `docker compose ps` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml ps` |
| Stop stack | `docker compose down` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml down` |
| **Start maintenance** | `docker compose --profile admin up -d pgadmin redisinsight portainer traefik` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml --profile admin up -d pgadmin redisinsight portainer traefik` |
| **Start pgAdmin only** | `docker compose --profile admin up -d pgadmin traefik` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml --profile admin up -d pgadmin traefik` |
| **Start RedisInsight only** | `docker compose --profile admin up -d redisinsight traefik` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml --profile admin up -d redisinsight traefik` |
| **Start Portainer only** (set `PORTAINER_EXPOSE=true` first) | `docker compose --profile admin up -d portainer traefik` | `docker compose -f docker-compose.yml -f docker-compose.admin.yml --profile admin up -d portainer traefik` |
| **Stop maintenance** | `docker compose stop pgadmin redisinsight portainer` | same |
| **End Portainer exposure** | set `PORTAINER_EXPOSE=false`, then `docker compose up -d traefik` | same |

#### Staging

Same as production, but `COMPOSE_FILE` / `-f` list also includes `docker-compose.staging.yml`.

| Action | With `COMPOSE_FILE` set | Without `COMPOSE_FILE` (explicit `-f`) |
| ------ | ----------------------- | -------------------------------------- |
| Start stack | `docker compose up -d` | `docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.admin.yml up -d` |
| **Start maintenance** | `docker compose --profile admin up -d pgadmin redisinsight portainer traefik` | `docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.admin.yml --profile admin up -d pgadmin redisinsight portainer traefik` |
| **Stop maintenance** | `docker compose stop pgadmin redisinsight portainer` | same |
| **End Portainer exposure** | set `PORTAINER_EXPOSE=false`, then `docker compose up -d traefik` | same |

Staging always-on services: `traefik`, `redis`, `redis-cache`, `postgres`, `uptime-kuma`. Add `--profile admin` for `pgadmin`, `redisinsight`, and `portainer`.

#### Local

| Action | With `COMPOSE_FILE` set | Without `COMPOSE_FILE` (explicit `-f`) |
| ------ | ----------------------- | -------------------------------------- |
| Start stack | `docker compose up -d` | `docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml up -d` |
| **Start maintenance UIs** | `docker compose --profile admin up -d pgadmin redisinsight portainer traefik` | `docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml --profile admin up -d pgadmin redisinsight portainer traefik` |
| **Stop maintenance** | `docker compose stop pgadmin redisinsight portainer` | same |
| **End Portainer exposure** | set `PORTAINER_EXPOSE=false`, then `docker compose up -d traefik` | same |

Local always-on services: `traefik`, `redis`, `redis-cache`, `postgres`, `uptime-kuma`. Add `--profile admin` for `pgadmin`, `redisinsight`, and `portainer`.

For Portainer on staging/production, set `PORTAINER_EXPOSE=true` in `.env` before starting it, so Traefik publishes the route. RedisInsight is always routed when its container is running.

### Infra hostnames (Cloudflare-friendly)

Admin URLs use a **single subdomain level** under one zone:

`<service><INFRA_HOST_SUFFIX>.<DOMAIN>`

| Environment | `.env`                                             | Example admin URLs                                      |
| ----------- | -------------------------------------------------- | ------------------------------------------------------- |
| Production  | `DOMAIN=example.com`, `INFRA_HOST_SUFFIX=` (empty) | `https://traefik.example.com`, `https://uptime.example.com` |
| Staging     | `DOMAIN=example.com`, `INFRA_HOST_SUFFIX=-staging` | `https://uptime-staging.example.com`, `https://pgadmin-staging.example.com` (pgAdmin only while the admin profile is up) |
| Local       | `DOMAIN=local.com`, `INFRA_HOST_SUFFIX=`           | `http://uptime.local.com`, `http://pgadmin.local.com` (pgAdmin only with `--profile admin`) |

Create matching **proxied** DNS A/AAAA records in the `example.com` zone for each hostname Traefik routes.

### Authentication model

- Traefik BasicAuth for admin routes (`traefik/auth/.htpasswd`)
- IP allowlist middleware (`ADMIN_IP_ALLOWLIST`)
- Redis ACL (`redis/.users.acl`) mounted on both `redis` and `redis-cache` with:
  - `default` disabled
  - one infra user (`redis_admin`)
  - one named user per app + key prefix scope (reuse same creds on both instances)

### Runtime hardening already configured

- `no-new-privileges:true` on core services
- Traefik:
  - `cap_drop: ALL`
  - `cap_add: NET_BIND_SERVICE`
  - `read_only: true`
  - `tmpfs: /tmp`
  - `--ping=true` + Docker healthcheck
- Healthchecks on Traefik, Redis, Redis-cache, and Postgres
- Docker log rotation and memory limits

---

## 2) Scripts Reference (Dev vs Prod)

| Script                                                         | Purpose                                                     | Dev      | Prod         |
| -------------------------------------------------------------- | ----------------------------------------------------------- | -------- | ------------ |
| `scripts/setup.ps1` / `scripts/setup.sh`                       | Bootstrap `.env`, `redis/.users.acl`, auth folder checks    | Yes      | Yes          |
| `scripts/generate-auth.ps1` / `scripts/generate-auth.sh`       | Create `traefik/auth/.htpasswd`                             | Optional | Required     |
| `scripts/add-hosts.ps1`                                        | Add hosts entries from `.env` `DOMAIN` (Windows local only) | Yes      | No           |
| `scripts/manage-redis-acl.ps1` / `scripts/manage-redis-acl.sh` | Add/update per-app Redis ACL users                          | Optional | Recommended  |
| `scripts/pg-backup.sh`                                         | Postgres backup; optional S3 upload                         | Optional | Yes          |
| `scripts/pg-os-cutover.sh`                                     | One-time dump/wipe/restore when Postgres image OS changes   | Optional | Staging only |
| `scripts/setup-traefik-logrotate.sh`                           | Install host logrotate for Traefik `access.log` volume file | No       | Recommended  |

Important:

- `add-hosts.ps1` is local machine only, never run on EC2 production host.
- Never commit `.env`, `redis/.users.acl`, `traefik\auth\.htpasswd`.

---

## 3) Bare Minimum Setup

### Local (quick)

```powershell
cd C:\path\to\server-infra
.\scripts\setup.ps1
.\scripts\generate-auth.ps1 -Username admin
.\scripts\add-hosts.ps1
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml up -d
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml ps
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml --profile admin up -d pgadmin redisinsight portainer traefik
```

### Staging server (quick)

```bash
cd /opt/server-infra
./scripts/setup.sh
./scripts/generate-auth.sh admin
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.admin.yml up -d
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.admin.yml ps
```

### Production (quick)

```bash
cd /opt/server-infra
./scripts/setup.sh
./scripts/generate-auth.sh admin
sudo apt-get update && sudo apt-get install -y logrotate
sudo ./scripts/setup-traefik-logrotate.sh
docker compose -f docker-compose.yml -f docker-compose.admin.yml up -d
docker compose -f docker-compose.yml -f docker-compose.admin.yml ps
```

Then immediately:

- set strong secrets in `.env` and `redis/.users.acl`
- set strict `ADMIN_IP_ALLOWLIST`
- verify DNS for admin subdomains
- Configure apps to use Docker Postgres at host `postgres`, port `5432`
- Enable the backup timer (see [Backups and Restore](#9-backups-and-restore))

Recommended on Linux hosts:

```bash
chmod 600 .env redis/.users.acl
chmod 755 traefik/auth && chmod 644 traefik/auth/.htpasswd
```

---

## 4) Local Development Setup (Detailed)

Use this only for local testing.

### Step 1: Prerequisites

- Docker Desktop (or Docker Engine + Compose)
- `.env` with `DOMAIN` set (example `local.com`)

### Step 2: Bootstrap files

Windows:

```powershell
cd C:\path\to\server-infra
.\scripts\setup.ps1
```

Linux/macOS:

```bash
cd /path/to/server-infra
./scripts/setup.sh
```

### Step 3: Edit `.env`

Minimum:

```bash
DOMAIN=local.com
INFRA_HOST_SUFFIX=
PORTAINER_EXPOSE=false
ACME_EMAIL=admin@example.com
ADMIN_IP_ALLOWLIST=127.0.0.1/32

POSTGRES_IMAGE=ghcr.io/sadiqodunsi/server-infra/postgres:16-3.7-pgvector
POSTGRES_USER=postgres
POSTGRES_PASSWORD=CHANGE_ME_STRONG
POSTGRES_DB=postgres

PGADMIN_EMAIL=admin@example.com
PGADMIN_PASSWORD=CHANGE_ME_STRONG

REDIS_MAXMEMORY=768mb
REDIS_MAXMEMORY_POLICY=noeviction
REDIS_CACHE_MAXMEMORY=256mb
REDIS_CACHE_MAXMEMORY_POLICY=allkeys-lru
```

### Step 4: Configure local hosts (Windows helper)

Run as Administrator:

```powershell
.\scripts\add-hosts.ps1
```

It adds:

- `pgadmin<INFRA_HOST_SUFFIX>.<DOMAIN>` (e.g. `pgadmin-staging.example.com`)
- `redis<INFRA_HOST_SUFFIX>.<DOMAIN>`
- `docker<INFRA_HOST_SUFFIX>.<DOMAIN>`
- `uptime<INFRA_HOST_SUFFIX>.<DOMAIN>`
- `traefik<INFRA_HOST_SUFFIX>.<DOMAIN>`

### Step 5: Start local stack

```powershell
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml up -d
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml ps
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.local.yml -f docker-compose.admin.yml --profile admin up -d pgadmin redisinsight portainer traefik
```

Expected always-on services: `traefik`, `redis`, `redis-cache`, `postgres`, `uptime-kuma`. With `--profile admin`: also `pgadmin`, `redisinsight`, `portainer`.

### Step 6: Access local URLs

- `http://traefik.<DOMAIN>`
- `http://pgadmin<INFRA_HOST_SUFFIX>.<DOMAIN>` (after `--profile admin`)
- `http://uptime<INFRA_HOST_SUFFIX>.<DOMAIN>`
- `http://redis<INFRA_HOST_SUFFIX>.<DOMAIN>` (after `--profile admin`)
- `http://docker<INFRA_HOST_SUFFIX>.<DOMAIN>` (after `--profile admin`; set `PORTAINER_EXPOSE=true` for Portainer)

---

## 5) Staging Setup on EC2 (Detailed)

Use the production baseline plus the staging overlay so Postgres is the PostGIS + pgvector image.

### Start staging stack

```bash
cd /opt/server-infra
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.admin.yml up -d
docker compose -f docker-compose.yml -f docker-compose.staging.yml -f docker-compose.admin.yml ps
```

Set `COMPOSE_FILE=docker-compose.yml:docker-compose.staging.yml:docker-compose.admin.yml` in `.env` so plain `docker compose` works on the staging host. Maintenance: see [Compose command reference](#compose-command-reference).

### Staging backups

Use the same backup script and systemd timer as production. Commands are in [Backups and Restore](#9-backups-and-restore). The script follows `COMPOSE_FILE` in `.env`, so it dumps whichever Postgres this host is running.

---

## 6) Production Setup on EC2 (Detailed)

### Step 1: EC2 prerequisites

- Security group inbound:
  - `22` from restricted admin IPs
  - `80`, `443` from internet
- DNS A records -> EC2 IP:
  - `traefik<INFRA_HOST_SUFFIX>.<DOMAIN>`
  - `uptime<INFRA_HOST_SUFFIX>.<DOMAIN>`
  - optional `pgadmin<INFRA_HOST_SUFFIX>.<DOMAIN>` (only when pgAdmin admin profile is running)
  - optional `redis<INFRA_HOST_SUFFIX>.<DOMAIN>` (only when RedisInsight admin profile is running)
  - optional `docker<INFRA_HOST_SUFFIX>.<DOMAIN>` (Portainer maintenance)
- Docker + Compose installed

### Step 2: Bootstrap

```bash
cd /opt/server-infra
./scripts/setup.sh
./scripts/generate-auth.sh admin
```

Edit secrets:

- `.env` (domain, allowlist, `POSTGRES_*`, Redis settings)
- `redis/.users.acl` (redis_admin + app users)

Recommended on Linux hosts:

```bash
chmod 600 .env redis/.users.acl
chmod 755 traefik/auth && chmod 644 traefik/auth/.htpasswd
```

### Step 3: Start production stack

```bash
docker compose -f docker-compose.yml -f docker-compose.admin.yml up -d
docker compose -f docker-compose.yml -f docker-compose.admin.yml ps
```

Set `COMPOSE_FILE=docker-compose.yml:docker-compose.admin.yml` in `.env` to shorten this to `docker compose up -d`.

### Step 4: Validate

- Traefik, Redis, Redis-cache, and Postgres are `healthy`
- apps reach Postgres at host `postgres` port `5432`
- admin routes require BasicAuth
- `ADMIN_IP_ALLOWLIST` blocks non-allowed IPs

### Step 5: Maintenance (pgAdmin / Portainer / RedisInsight)

See [Compose command reference](#compose-command-reference). Summary:

1. Set `PORTAINER_EXPOSE=true` in `.env` when you need Portainer (not required for pgAdmin or RedisInsight).
2. `docker compose --profile admin up -d pgadmin portainer redisinsight traefik` (with `COMPOSE_FILE` set).
3. In pgAdmin, register server host `postgres`, port `5432`, and the `POSTGRES_USER` password. This UI only reaches Postgres on this host.
4. In RedisInsight, add two databases manually: host `redis` (queues) and host `redis-cache` (cache), both port `6379`, user `redis_admin`.
5. When done: `docker compose stop pgadmin portainer redisinsight`, set `PORTAINER_EXPOSE=false`, `docker compose up -d traefik`.

Reset Portainer admin password if needed:

```bash
docker compose stop portainer
docker run --rm -v portainer-data:/data portainer/helper-reset-password
docker compose --profile admin up -d portainer
```

### Step 6: Postgres

- Create each app database and user inside the Docker Postgres container (see [Extending Infra with New Apps](#12-extending-infra-with-new-apps))
- Point each app's `DATABASE_URL` at host `postgres`, port `5432`
- Enable backups on this host (see [Backups and Restore](#9-backups-and-restore))

### Step 7: Recommended Traefik access log rotation

Docker `json-file` rotation already covers container stdout/stderr logs.
Traefik `access.log` is a separate file in the `traefik-logs` volume and should
be rotated via host `logrotate`.

```bash
sudo apt-get update
sudo apt-get install -y logrotate
sudo ./scripts/setup-traefik-logrotate.sh
sudo logrotate -d /etc/logrotate.d/server-infra-traefik-access
```

---

## 7) Day-2 Operations

### Start / stop / restart

```bash
docker compose up -d
docker compose down
docker compose restart
docker compose restart redis
```

### Logs and status

```bash
docker compose logs -f
docker compose logs -f traefik
docker compose logs --tail=200 postgres
docker compose ps
```

Traefik access logs are written to `/var/log/traefik/access.log` inside the
container and backed by the `traefik-logs` Docker volume on the host. They are
rotated by host `logrotate` when `scripts/setup-traefik-logrotate.sh` is used.

### Common maintenance commands

```bash
# Pull latest infra code and apply changes to running stack
git fetch origin main
git pull --ff-only origin main
docker compose pull
docker compose up -d --remove-orphans
docker compose ps

# Force recreate a single service (refresh labels/mounts/env without full down/up)
docker compose up -d --force-recreate traefik

# Force recreate entire stack
docker compose up -d --force-recreate

# Follow Traefik runtime logs (stdout/stderr)
docker compose logs -f traefik

# Clear all Docker json-file logs (stdout/stderr) for running containers
sudo sh -c 'truncate -s 0 /var/lib/docker/containers/*/*-json.log'

# View Traefik access log from the volume
ACCESS_LOG="$(docker volume inspect traefik-logs -f '{{.Mountpoint}}')/access.log"
sudo tail -f "$ACCESS_LOG"

# Clear only Traefik access log file
sudo truncate -s 0 "$ACCESS_LOG"

# Test and force-run Traefik access logrotate config
sudo logrotate -d /etc/logrotate.d/server-infra-traefik-access
sudo logrotate -f /etc/logrotate.d/server-infra-traefik-access
```

### Basic service checks

```bash
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT 1;"
docker compose exec redis redis-cli ping
```

### PostGIS and pgvector

On **staging and local**, PostGIS and pgvector are in the GHCR image built from `postgres/Dockerfile` (`.github/workflows/build-postgres.yml`). Production runs plain `postgres:19`. Init scripts enable both extensions in the default `POSTGRES_DB` on first staging volume init only. To enable them in another staging database (one-time per DB), run:

```sql
CREATE EXTENSION IF NOT EXISTS postgis;
SELECT PostGIS_Version();

CREATE EXTENSION IF NOT EXISTS vector;
SELECT extversion FROM pg_extension WHERE extname = 'vector';
```

Existing volumes are not re-initialized when the image changes. After pulling a new `POSTGRES_IMAGE` and recreating `postgres`, run `CREATE EXTENSION IF NOT EXISTS vector;` in each database that needs pgvector.

**OS / glibc change** (e.g. `16-3.5-pgvector` bullseye → `16-3.7-pgvector` trixie): do not reuse `postgres-data`. Preview or run the cutover script (compose service `postgres`, volume `postgres-data`):

```bash
./scripts/pg-os-cutover.sh              # print plan
CONFIRM=yes ./scripts/pg-os-cutover.sh --run
# disposable data: CONFIRM=yes ./scripts/pg-os-cutover.sh --run --wipe-only
```

### Upgrade images

```bash
docker compose pull
docker compose up -d
docker compose ps
```

Staging Postgres is built on every PR (compile only) and published to GHCR on push to `main` or `stage`. Servers are not updated by CI — `git pull`, then `docker compose pull` and `docker compose up -d`.

---

## 8) Redis ACL Operations

Two instances share `redis/.users.acl`:

| Service | Role | Policy | App env |
| ------- | ---- | ------ | ------- |
| `redis` | BullMQ / queues | `noeviction` + AOF | `REDIS_*` |
| `redis-cache` | App caches | `allkeys-lru`, ephemeral | `REDIS_CACHE_*` |

Do not point BullMQ at `redis-cache`. Migrate cache clients first; only then lower queue `REDIS_MAXMEMORY` if desired. Never flip queue Redis to LRU. See [redis/README.md](redis/README.md).

### Create/update app user

Linux/macOS:

```bash
./scripts/manage-redis-acl.sh app_one STRONG_PASSWORD app_one
docker compose up -d redis redis-cache
```

Windows:

```powershell
.\scripts\manage-redis-acl.ps1 -Username app_one -Password STRONG_PASSWORD -Prefix app_one
docker compose up -d redis redis-cache
```

Guidelines:

- one Redis user per app (same creds work on both instances)
- use app-specific key prefix
- do not use `redis_admin` for app runtime traffic

---

## 9) Backups and Restore

Applies to **production and staging**. `./scripts/pg-backup.sh` reads `COMPOSE_FILE` from `.env` and dumps the Postgres container on that host. The OS-rebase script (`pg-os-cutover.sh`) stays staging-only, because only the GHCR image changes Debian versions.

### Manual backup

```bash
./scripts/pg-backup.sh
```

Output path:

- `backups/postgres/<timestamp>/`

### Optional S3 upload

Set in `.env`:

```bash
S3_BUCKET=my-server-infra-backups
S3_PREFIX=postgres
AWS_REGION=us-east-1
```

Run backup script:

```bash
./scripts/pg-backup.sh
```

### AWS setup required for S3 backup

1. Create S3 bucket and enable encryption
2. Add retention lifecycle policy
3. Attach IAM role to EC2
4. Role needs:
   - `s3:PutObject`
   - `s3:AbortMultipartUpload`
   - `s3:ListBucket`
5. Install AWS CLI on EC2 host

Example policy:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:AbortMultipartUpload"],
      "Resource": "arn:aws:s3:::my-server-infra-backups/postgres/*"
    },
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::my-server-infra-backups"
    }
  ]
}
```

### systemd backup job

Files included:

- `server-infra-pg-backup.service`
- `server-infra-pg-backup.timer`

Install:

```bash
sudo cp /opt/server-infra/server-infra-pg-backup.service /etc/systemd/system/
sudo cp /opt/server-infra/server-infra-pg-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now server-infra-pg-backup.timer
sudo systemctl status server-infra-pg-backup.timer
systemctl list-timers server-infra-pg-backup.timer
```

### Restore examples

```bash
gunzip -c backups/postgres/<timestamp>/globals.sql.gz | docker compose exec -T postgres psql -U postgres postgres
gunzip -c backups/postgres/<timestamp>/app_one.sql.gz | docker compose exec -T postgres psql -U postgres app_one
```

---

## 10) Security Caveats You Must Know

### Mandatory practices

- never commit `.env`, `redis/.users.acl`, `traefik/auth/.htpasswd`
- use strong, unique passwords
- keep `ADMIN_IP_ALLOWLIST` narrow
- do not expose Postgres / Redis / Redis-cache ports in production
- run pgAdmin, RedisInsight, and Portainer only during maintenance (`--profile admin`)

### Caveats

- Portainer + Docker socket is high privilege (treat as break-glass)
- Traefik also accesses Docker socket (read-only but sensitive)
- secrets remain plaintext on host files; protect host access and permissions
- container hardening does not replace host hardening (SSH policy, updates, IAM, SG rules)

### Manage permissions

Recommended on Linux hosts for secret files:

```bash
# View current permissions
ls -l .env redis/.users.acl traefik/auth/.htpasswd

# Set strict permissions (owner read/write only)
chmod 600 .env redis/.users.acl
# Traefik container must read .htpasswd via bind mount (non-root process)
chmod 755 traefik/auth
chmod 644 traefik/auth/.htpasswd

# Verify
ls -l .env redis/.users.acl traefik/auth/.htpasswd
```

If Docker/service user needs access, adjust file owner/group accordingly instead of loosening file permissions.

---

## 11) Troubleshooting

### Admin URLs not reachable

- verify DNS records and `DOMAIN`
- verify `ADMIN_IP_ALLOWLIST` includes your current IP
- inspect Traefik logs:

```bash
docker compose logs -f traefik
```

### pgAdmin, Portainer, or RedisInsight route gives 404

- confirm `docker-compose.admin.yml` is in your compose file list (`COMPOSE_FILE` or `-f`)
- confirm the service was started with `--profile admin`
- Portainer also requires `PORTAINER_EXPOSE=true` in `.env`
- see [Compose command reference](#compose-command-reference)

### Local domains do not resolve

- run `.\scripts\add-hosts.ps1` as Administrator
- ensure hosts entries match `.env` `DOMAIN`

### Redis/Postgres unhealthy

```bash
docker compose logs --tail=200 redis
docker compose logs --tail=200 redis-cache
docker compose logs --tail=200 postgres
docker compose ps
```

### Traefik logs: `middleware "admin-auth@docker" does not exist`

Shared BasicAuth lives in the **file** provider (`traefik/dynamic/middlewares.yml`), not Docker labels. Docker routers must reference it as `admin-auth@file`. Without `@file`, Traefik looks in the Docker namespace and logs `admin-auth@docker does not exist` ([provider namespaces](https://doc.traefik.io/traefik/reference/install-configuration/providers/overview/#provider-namespace)).

After deploy, prove labels and the file mount landed:

```bash
git -C "$DEPLOY_PATH" log -1 --oneline   # or check sync timestamp
docker inspect traefik --format '{{index .Config.Labels "traefik.http.routers.traefik-dashboard.middlewares"}}'
# expect: admin-auth@file
docker compose exec traefik cat /etc/traefik/dynamic/middlewares.yml
docker compose up -d --force-recreate traefik
# admin profile services also need recreate so their labels update:
docker compose --profile admin up -d --force-recreate pgadmin redisinsight portainer uptime-kuma
docker compose logs --tail=50 traefik | grep -E 'middleware|admin-auth|file'
```

If inspect still shows a bare `admin-auth` (no `@file`), the host is not on this compose revision.

### Traefik logs: `permission denied` on `.htpasswd` (admin routes return 404)

Traefik runs non-root inside the container. A bind-mounted `traefik/auth/.htpasswd` with mode `600` is only readable by the host owner, so the `admin-auth` middleware fails and all protected routes (uptime, traefik dashboard, etc.) return 404.

On the server:

```bash
chmod 755 traefik/auth
chmod 644 traefik/auth/.htpasswd
docker compose up -d --force-recreate traefik
docker compose logs --tail=20 traefik
```

Regenerate if missing: `./scripts/generate-auth.sh admin` (writes `644` automatically).

### BasicAuth fails

Regenerate `.htpasswd`:

- Windows: `.\scripts\generate-auth.ps1`
- Linux/macOS: `./scripts/generate-auth.sh`

---

## 12) Extending Infra with New Apps

**Backbone principle:** This server-infra is the single entry point. Traefik is the only reverse proxy: all public HTTP/HTTPS traffic goes through it. Apps (Node APIs, React SPAs, etc.) do not add their own reverse proxy in front of Traefik; they attach to `traefik-network`, expose a port, and register routes via Traefik labels.

Each app should:

- attach to `traefik-network` for HTTP routing
- attach to `backend-network` only if it needs Redis / Redis-cache / Postgres
- use app-specific Postgres DB/user and Redis ACL user + prefix when using backend
- point BullMQ at `REDIS_HOST=redis`; point cache clients at `REDIS_CACHE_HOST=redis-cache` (opt-in until migrated)
- define app Traefik labels (Host rule, entrypoints, explicit router->service mapping, service port; TLS defaults come from Traefik `websecure` entrypoint)
- set `traefik.docker.network=traefik-network` on app labels as an explicit safety guard (especially for multi-network containers)

### React / static SPAs

- **Route the React app with Traefik** — same pattern as the Node app. Add a subdomain (e.g. `app.example.com`), point DNS to the server, and use Traefik labels so Traefik routes that host to your React container.
- **Inside the React image**, use a small web server (e.g. nginx or `serve`) only to **serve the built static files** and SPA fallback (e.g. `try_files $uri /index.html`). That server is not a reverse proxy; Traefik remains the only one. The container just needs to listen on one port (e.g. 80); Traefik forwards traffic to it.

Example pattern for a React app’s `docker-compose.yml` (run from infra root with the app’s env):

```yaml
services:
  my-react-app:
    image: your-registry/my-react-app:1.0.0
    networks:
      - traefik-network
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=traefik-network"
      - "traefik.http.routers.my-react-app.rule=Host(`${APP_HOST}`)"
      - "traefik.http.routers.my-react-app.entrypoints=websecure"
      - "traefik.http.routers.my-react-app.service=my-react-app"
      - "traefik.http.services.my-react-app.loadbalancer.server.port=80"
networks:
  traefik-network:
    external: true
```

**Redis user** (from infra root; then `docker compose up -d redis redis-cache`):

```bash
# Linux/macOS
./scripts/manage-redis-acl.sh my_api "STRONG_PASSWORD" my_api

# Windows
.\scripts\manage-redis-acl.ps1 -Username my_api -Password "STRONG_PASSWORD" -Prefix my_api
```

**Postgres DB and user** — from infra root, with `COMPOSE_FILE` set for this host:

```bash
docker compose exec postgres psql -U "$POSTGRES_USER" -d postgres -c "
  CREATE USER ${APP_DB_USER} WITH PASSWORD '${APP_DB_PASSWORD}';
  CREATE DATABASE ${APP_DB_NAME} OWNER ${APP_DB_USER};
  GRANT CONNECT ON DATABASE ${APP_DB_NAME} TO ${APP_DB_USER};
  GRANT ALL PRIVILEGES ON DATABASE ${APP_DB_NAME} TO ${APP_DB_USER};
"
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$APP_DB_NAME" -c "
  GRANT ALL ON SCHEMA public TO ${APP_DB_USER};
  GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO ${APP_DB_USER};
  GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO ${APP_DB_USER};
  ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO ${APP_DB_USER};
  ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO ${APP_DB_USER};
"
```

On **staging and local** only, also enable PostGIS and pgvector in that database:

```bash
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$APP_DB_NAME" -c "
  CREATE EXTENSION IF NOT EXISTS postgis;
  CREATE EXTENSION IF NOT EXISTS vector;
"
```

**Deploy:**

```bash
docker compose -f apps/my-app/docker-compose.yml --env-file apps/my-app/.env up -d
```

---

## 13) File Layout

```text
server-infra/
├── docker-compose.yml
├── docker-compose.staging.yml
├── docker-compose.admin.yml
├── docker-compose.local.yml
├── .env.example
├── hosts-entries.txt
├── server-infra-pg-backup.service
├── server-infra-pg-backup.timer
├── postgres/
│   ├── Dockerfile
│   └── initdb/
│       ├── 01-postgis.sql
│       └── 02-pgvector.sql
├── redis/
│   ├── .users.acl.example
│   └── README.md
├── traefik/
│   ├── auth/
│   │   └── .htpasswd.example
│   └── dynamic/
│       └── middlewares.yml   # shared BasicAuth (file provider → admin-auth@file)
├── scripts/
│   ├── setup.ps1 / setup.sh
│   ├── generate-auth.ps1 / generate-auth.sh
│   ├── manage-redis-acl.ps1 / manage-redis-acl.sh
│   ├── add-hosts.ps1
│   ├── pg-backup.sh
│   ├── pg-os-cutover.sh
│   └── setup-traefik-logrotate.sh
└── apps/
    └── example-app/
```
