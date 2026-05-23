#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# bootstrap.sh — Manual recovery / cert-renewal script for the SignalK stack
#
# Run this on the EC2 instance when:
#   • UserData bootstrap did not complete (check log for failure point)
#   • certbot failed on first deploy because DNS wasn't propagated yet
#   • You need to re-run the full stack setup
#
# The script auto-detects the CloudFormation stack name from EC2 instance tags
# and fetches all credentials from Secrets Manager / SSM Parameter Store.
#
# Usage:
#   sudo bash bootstrap.sh
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
exec > >(tee -a /var/log/signalk-bootstrap.log) 2>&1

# ── Must run as root ──────────────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: run this script as root:  sudo bash bootstrap.sh" >&2
  exit 1
fi

echo "=== SignalK bootstrap started: $(date) ==="

# ── Detect region and instance ID via IMDSv2 ─────────────────────────────────
IMDS_TOKEN=$(curl -sf -X PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
REGION=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
  http://169.254.169.254/latest/meta-data/placement/region)
INSTANCE_ID=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
  http://169.254.169.254/latest/meta-data/instance-id)
echo "Region:      $REGION"
echo "Instance ID: $INSTANCE_ID"

# ── Auto-detect CloudFormation stack name from instance tags ─────────────────
# CloudFormation automatically sets the aws:cloudformation:stack-name tag.
STACK_NAME=$(aws ec2 describe-tags \
  --region "$REGION" \
  --filters "Name=resource-id,Values=$INSTANCE_ID" \
            "Name=key,Values=aws:cloudformation:stack-name" \
  --query 'Tags[0].Value' \
  --output text)

if [ -z "$STACK_NAME" ] || [ "$STACK_NAME" = "None" ]; then
  echo "ERROR: Could not detect CloudFormation stack name from instance tags." >&2
  echo "  Ensure this instance was created by a CloudFormation stack." >&2
  exit 1
fi
echo "Stack name:  $STACK_NAME"

# ── Install Docker if missing ─────────────────────────────────────────────────
if ! command -v docker &>/dev/null; then
  echo "Docker not found — installing..."
  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a
  apt-get update -y
  apt-get install -y --no-install-recommends curl dnsutils
  curl -fsSL https://get.docker.com | sh
  usermod -aG docker ubuntu
  systemctl enable docker
  echo "Docker installed."
else
  echo "Docker: $(docker --version)"
fi

# Ensure docker is running
systemctl start docker

# ── Install dnsutils if missing (needed for dig) ──────────────────────────────
if ! command -v dig &>/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y --no-install-recommends dnsutils
fi

# ── Check /data is mounted ────────────────────────────────────────────────────
if ! mountpoint -q /data; then
  echo "ERROR: /data is not mounted. Check EBS volume attachment." >&2
  echo "  Diagnose with:  lsblk && cat /etc/fstab" >&2
  exit 1
fi
echo "/data is mounted."

mkdir -p /data/signalk /data/mysql /data/nginx/certs /data/nginx/webroot
chown -R ubuntu:ubuntu /data

# ── Fetch credentials from AWS ────────────────────────────────────────────────
echo "Fetching credentials from Secrets Manager..."
MYSQL_ROOT=$(aws secretsmanager get-secret-value \
  --region "$REGION" \
  --secret-id "signalk-${STACK_NAME}/mysql_root_password" \
  --query SecretString --output text)

MYSQL_PASS=$(aws secretsmanager get-secret-value \
  --region "$REGION" \
  --secret-id "signalk-${STACK_NAME}/mysql_password" \
  --query SecretString --output text)

echo "Fetching config from SSM Parameter Store..."
DOMAIN_VAL=$(aws ssm get-parameter \
  --region "$REGION" \
  --name "/signalk/${STACK_NAME}/domain" \
  --query Parameter.Value --output text)

CERTBOT_EMAIL_VAL=$(aws ssm get-parameter \
  --region "$REGION" \
  --name "/signalk/${STACK_NAME}/certbot_email" \
  --query Parameter.Value --output text)

GEO_COUNTRIES=$(aws ssm get-parameter \
  --region "$REGION" \
  --name "/signalk/${STACK_NAME}/geo_countries" \
  --query Parameter.Value --output text 2>/dev/null || echo "")

echo "Domain: $DOMAIN_VAL  |  Email: $CERTBOT_EMAIL_VAL  |  Geo: ${GEO_COUNTRIES:-(disabled)}"

# ── Geo-fence setup (idempotent — safe to re-run) ─────────────────────────────
mkdir -p /etc/signalk /home/ubuntu/signalk-stack/nginx/conf.d
echo "$GEO_COUNTRIES" > /etc/signalk/geo-countries

# Re-write the refresher script (also runs from cron weekly).
cat > /usr/local/bin/update-geo-allowlist.sh <<'GEOEOF'
#!/bin/bash
set -e
OUT=/home/ubuntu/signalk-stack/nginx/conf.d/geo-allow.conf
CC=$(tr -d ' \t\n' < /etc/signalk/geo-countries 2>/dev/null || true)
if [ -z "$CC" ]; then
  printf 'geo $allowed_geo {\n    default 1;\n}\n' > "$OUT"
  echo "Geo-fence DISABLED (empty country list)"
else
  TMP=$(mktemp); FAIL=0
  { echo "# Generated $(date -u). Allowed: $CC"
    echo 'geo $allowed_geo {'; echo '    default 0;'
    for c in $(echo "$CC" | tr ',' ' '); do
      URL="https://www.ipdeny.com/ipblocks/data/aggregated/$c-aggregated.zone"
      echo "    # $c"
      if curl -sfL --max-time 30 "$URL" | sed 's/$/ 1;/;s/^/    /'; then :; else FAIL=1; fi
    done
    echo '}'
  } > "$TMP"
  L=$(wc -l < "$TMP")
  if [ "$FAIL" = "0" ] && [ "$L" -ge 50 ]; then
    mv "$TMP" "$OUT"
    echo "Geo-allow updated: $L lines for [$CC]"
  else
    rm -f "$TMP"
    echo "WARN: ipdeny fetch failed — keeping previous allow-list"
    [ -f "$OUT" ] || printf 'geo $allowed_geo {\n    default 1;\n}\n' > "$OUT"
  fi
fi
chown ubuntu:ubuntu "$OUT"
if docker ps --format '{{.Names}}' | grep -q '^signalk-nginx$'; then
  docker exec signalk-nginx nginx -t 2>&1 \
    && docker exec signalk-nginx nginx -s reload \
    && echo "nginx reloaded with geo-allow.conf"
fi
GEOEOF
chmod +x /usr/local/bin/update-geo-allowlist.sh
/usr/local/bin/update-geo-allowlist.sh || true

# Weekly refresh (idempotent — replaces any existing entry).
( crontab -l 2>/dev/null | grep -v update-geo-allowlist; \
  echo "30 4 * * 0 /usr/local/bin/update-geo-allowlist.sh >> /var/log/geo-allowlist.log 2>&1" \
) | crontab -

# ── Write .env ────────────────────────────────────────────────────────────────
STACK_DIR=/home/ubuntu/signalk-stack
mkdir -p "$STACK_DIR"

cat > "$STACK_DIR/.env" <<ENVEOF
MYSQL_ROOT_PASSWORD=${MYSQL_ROOT}
MYSQL_DATABASE=signalk
MYSQL_USER=signalk
MYSQL_PASSWORD=${MYSQL_PASS}
DOMAIN=${DOMAIN_VAL}
CERTBOT_EMAIL=${CERTBOT_EMAIL_VAL}
SIGNALK_PORT=3000
ENVEOF
chmod 600 "$STACK_DIR/.env"
chown ubuntu:ubuntu "$STACK_DIR/.env"
echo ".env written."

# ── Write docker-compose.yml ──────────────────────────────────────────────────
# Single-quoted heredoc: no bash variable expansion inside.
# ${VAR} in the compose file are Docker Compose variables read from .env.
cat > "$STACK_DIR/docker-compose.yml" <<'COMPOSEEOF'
networks:
  signalk-net:
    driver: bridge

volumes:
  signalk-config:
    driver: local
    driver_opts: { type: none, o: bind, device: /data/signalk }
  mysql-data:
    driver: local
    driver_opts: { type: none, o: bind, device: /data/mysql }
  nginx-certs:
    driver: local
    driver_opts: { type: none, o: bind, device: /data/nginx/certs }

services:
  mysql:
    image: mysql:8.4
    container_name: signalk-mysql
    restart: unless-stopped
    environment:
      MYSQL_ROOT_PASSWORD: ${MYSQL_ROOT_PASSWORD}
      MYSQL_DATABASE: ${MYSQL_DATABASE}
      MYSQL_USER: ${MYSQL_USER}
      MYSQL_PASSWORD: ${MYSQL_PASSWORD}
    volumes:
      - mysql-data:/var/lib/mysql
    networks: [signalk-net]
    expose: ["3306"]
    healthcheck:
      test: ["CMD","mysqladmin","ping","-h","localhost",
             "-u","${MYSQL_USER}","--password=${MYSQL_PASSWORD}"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 30s

  signalk:
    image: signalk/signalk-server:latest
    container_name: signalk-server
    restart: unless-stopped
    depends_on:
      mysql:
        condition: service_healthy
    environment:
      - TZ=UTC
    volumes:
      - signalk-config:/home/node/.signalk
    networks: [signalk-net]
    expose: ["3000"]
    healthcheck:
      test: ["CMD","wget","-qO-","http://localhost:3000/signalk"]
      interval: 15s
      timeout: 5s
      retries: 5
      start_period: 20s

  nginx:
    image: nginx:alpine
    container_name: signalk-nginx
    restart: unless-stopped
    depends_on:
      signalk:
        condition: service_started
    ports: ["80:80","443:443"]
    volumes:
      - ./nginx/conf.d:/etc/nginx/conf.d:ro
      - nginx-certs:/etc/letsencrypt:ro
      - ./nginx/webroot:/var/www/certbot:ro
    networks: [signalk-net]

  certbot:
    image: certbot/certbot:latest
    container_name: signalk-certbot
    volumes:
      - nginx-certs:/etc/letsencrypt
      - ./nginx/webroot:/var/www/certbot
    entrypoint: >
      sh -c "while true; do
               certbot renew --webroot -w /var/www/certbot --quiet;
               sleep 43200;
             done"
COMPOSEEOF
echo "docker-compose.yml written."

# ── Write initial Nginx config (HTTP-only for ACME challenge) ─────────────────
mkdir -p "$STACK_DIR/nginx/conf.d" "$STACK_DIR/nginx/webroot"

cat > "$STACK_DIR/nginx/conf.d/signalk.conf" <<NGINXEOF
server {
    listen 80;
    server_name ${DOMAIN_VAL};
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://\$host\$request_uri; }
}
NGINXEOF
echo "HTTP-only Nginx config written."

chown -R ubuntu:ubuntu "$STACK_DIR"

# ── Install systemd service ───────────────────────────────────────────────────
cat > /etc/systemd/system/signalk-stack.service <<'SVCEOF'
[Unit]
Description=SignalK Docker Compose Stack
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/home/ubuntu/signalk-stack
ExecStart=/usr/bin/docker compose up -d --remove-orphans
ExecStop=/usr/bin/docker compose down
TimeoutStartSec=300
User=ubuntu

[Install]
WantedBy=multi-user.target
SVCEOF
systemctl daemon-reload
systemctl enable signalk-stack.service
echo "systemd service registered."

# ── Pull images (with retry) ──────────────────────────────────────────────────
cd "$STACK_DIR"
echo "Pulling Docker images..."
PULL_OK=false
for i in 1 2 3; do
  if docker compose pull; then PULL_OK=true; break; fi
  echo "Pull attempt $i failed — retrying in 20s..."
  sleep 20
done
if [ "$PULL_OK" = "false" ]; then
  echo "ERROR: docker compose pull failed after 3 attempts" >&2
  exit 1
fi

# ── Start full stack ──────────────────────────────────────────────────────────
echo "Starting Docker Compose stack..."
docker compose up -d

# ── Wait for nginx container to be running ────────────────────────────────────
echo "Waiting for nginx to start (up to 5 min)..."
NGINX_UP=false
for i in $(seq 1 60); do
  if [ "$(docker inspect -f '{{.State.Running}}' signalk-nginx 2>/dev/null)" = "true" ]; then
    NGINX_UP=true
    echo "Nginx is running after $((i * 5))s"
    break
  fi
  sleep 5
done

# ── Check DNS resolution ──────────────────────────────────────────────────────
INSTANCE_IP=$(curl -sf -H "X-aws-ec2-metadata-token: $IMDS_TOKEN" \
  http://169.254.169.254/latest/meta-data/public-ipv4 || echo "unknown")
RESOLVED_IP=$(dig +short "${DOMAIN_VAL}" | grep -E '^[0-9]+\.' | tail -1 || echo "")
echo "Instance public IP : ${INSTANCE_IP}"
echo "DNS resolves to    : ${RESOLVED_IP:-<not resolved>}"

# ── Obtain Let's Encrypt certificate ─────────────────────────────────────────
CERT_OK=false
if [ "$NGINX_UP" != "true" ]; then
  echo "WARNING: nginx container is not running — skipping certbot."
elif [ "$RESOLVED_IP" != "$INSTANCE_IP" ]; then
  echo "WARNING: DNS for ${DOMAIN_VAL} does not resolve to this instance."
  echo "  Point your DNS A record: ${DOMAIN_VAL} -> ${INSTANCE_IP}"
  echo "  Then re-run this script after DNS propagates."
else
  echo "DNS matches — running certbot..."
  sleep 3  # brief pause for nginx to fully initialize
  if docker run --rm \
    -v /data/nginx/certs:/etc/letsencrypt \
    -v "$STACK_DIR/nginx/webroot":/var/www/certbot \
    certbot/certbot:latest certonly \
      --webroot -w /var/www/certbot \
      -d "${DOMAIN_VAL}" \
      --email "${CERTBOT_EMAIL_VAL}" \
      --agree-tos --no-eff-email --non-interactive; then
    echo "Certificate obtained."
    CERT_OK=true
  else
    echo "WARNING: certbot failed. Check that:"
    echo "  1. ${DOMAIN_VAL} resolves to ${INSTANCE_IP}"
    echo "  2. Port 80 is reachable from the internet (check security group)"
    echo "  Re-run this script once DNS is correct."
  fi
fi

# ── Write HTTPS Nginx config (only if cert was obtained) ──────────────────────
# Never write an HTTPS config that references cert files which don't exist —
# that crashes nginx.
if [ "$CERT_OK" = "true" ]; then
  echo "Writing HTTPS Nginx config..."
  cat > "$STACK_DIR/nginx/conf.d/signalk.conf" <<NGINXHTTPSEOF
limit_req_zone \$binary_remote_addr zone=signalk_api:10m rate=30r/m;

server {
    listen 80;
    server_name ${DOMAIN_VAL};
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl;
    http2 on;
    server_name ${DOMAIN_VAL};

    ssl_certificate     /etc/letsencrypt/live/${DOMAIN_VAL}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN_VAL}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Frame-Options DENY;
    add_header X-Content-Type-Options nosniff;

    # Geo-fence: $allowed_geo is set by /etc/nginx/conf.d/geo-allow.conf
    # (auto-generated from ipdeny.com country zone files).
    if ($allowed_geo = 0) {
        return 403 "Access restricted to allowed regions\n";
    }

    location /signalk/v1/stream {
        proxy_pass http://signalk-server:3000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_read_timeout 86400s;
    }

    location /signalk {
        limit_req zone=signalk_api burst=20 nodelay;
        proxy_pass http://signalk-server:3000;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }

    location / {
        proxy_pass http://signalk-server:3000;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
NGINXHTTPSEOF

  # Reload nginx with new HTTPS config.
  # -T: no pseudo-TTY (safe in non-interactive context).
  # || true: never abort if reload or restart fails.
  docker compose exec -T nginx nginx -s reload \
    || docker compose restart nginx \
    || true
  echo "Nginx reloaded with HTTPS config."
fi

# ── Final status ──────────────────────────────────────────────────────────────
echo ""
echo "=== Bootstrap complete: $(date) ==="
echo ""
docker compose ps
echo ""
if [ "$CERT_OK" = "true" ]; then
  echo "SignalK is available at: https://${DOMAIN_VAL}"
else
  echo "Stack is running (HTTP only). Re-run this script after DNS is configured."
fi
echo ""
echo "SECURITY HARDENING — complete these in the SignalK Admin UI:"
echo "  1. Security -> Users: create an admin account"
echo "  2. Server -> Settings: enable Security"
echo "  3. Set unauthenticated access to 'No access'"
