# Signal K AWS Stack

Signal K deployment for AWS with vessel feed ingestion from `naavi1` over Tailscale.

## Architecture
- **AWS host**: `signalk-server`
- **Primary URL**: `https://signalk.naavimarine.com`
- **Feed source**: `naavi1.skunk-mercat.ts.net:10110` (NMEA0183 over TCP)
- **Transport**: Tailscale tailnet (MagicDNS)

## What is configured
- Tailscale installed and enabled on AWS host (`tailscaled` active at boot).
- Signal K configured with a piped provider that ingests from `naavi1`:
  - `providers/tcp` host `naavi1.skunk-mercat.ts.net`, port `10110`
  - piped into `providers/nmea0183-signalk`
- Docker Compose images pinned by digest for deterministic deploys.
- Health checks added/updated:
  - `signalk-server`: local Signal K API readiness + TCP reachability to `naavi1:10110`
  - `nginx`: local HTTP readiness
  - `mysql`: mysqladmin ping (existing)

## Pinned images
- `signalk/signalk-server@sha256:f35edd14a514643bba8cdb5bb142eef38780d50cbb17107c49ec32efa1ab6ea8`
- `nginx@sha256:5616878291a2eed594aee8db4dade5878cf7edcb475e59193904b198d9b830de`
- `certbot/certbot@sha256:78a7eaa40af657301e25731297b6e73646c695370d17e9bb03189fa82966d65c`
- `mysql@sha256:43bd9764df60666fb2ba2cf8217dd17b3d2414c150005d2fdd07a0cd73d3b7f5`

## Operational commands
Run on AWS host (`/home/ubuntu/signalk-stack`):

```bash
# Deploy stack
sudo docker compose --env-file .env up -d --remove-orphans

# Container + health status
sudo docker ps --format 'table {{.Names}}	{{.Status}}	{{.Image}}'

# Inspect per-container health state
sudo docker inspect signalk-server --format '{{.State.Health.Status}}'
sudo docker inspect signalk-nginx --format '{{.State.Health.Status}}'
sudo docker inspect signalk-mysql --format '{{.State.Health.Status}}'

# Confirm AWS host can reach vessel feed
sudo ss -tnp | grep '100.85.198.34:10110' || true
```

On `naavi1`:

```bash
# Confirm inbound feed connection from AWS Signal K node
ss -tnp | grep 100.113.152.26 || true
```

## Notes
- `.env` contains sensitive credentials and must not be committed.
- Signal K API endpoints under `/signalk/v1/api/*` may require authentication.
- If image versions need updates, bump digests in `docker-compose.yml`, deploy, and verify health + feed session.
