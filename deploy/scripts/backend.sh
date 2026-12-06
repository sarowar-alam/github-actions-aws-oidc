#!/usr/bin/env bash
# Backend tier: Node API as a systemd service, talking to the database tier.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=common.sh
source "$SRC/deploy/scripts/common.sh"
: "${AWS_REGION:?}" "${PROJECT:?}" "${DB_HOST:?}" "${ALB_DNS:?}"

APP_DIR="/opt/bmi-backend"
ENV_FILE="/etc/bmi-backend.env"

install_aws_cli
install_node
DB_PASS="$(get_db_password)"

id bmi > /dev/null 2>&1 || useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin bmi
install -d -o root -g bmi -m 750 "$APP_DIR"
rm -rf "$APP_DIR/src"
cp -a "$SRC/backend/src" "$SRC/backend/package.json" "$SRC/backend/package-lock.json" "$APP_DIR/"
(cd "$APP_DIR" && npm ci --omit=dev --no-audit --no-fund)

umask 027
cat > "$ENV_FILE" << EOF
PORT=3000
NODE_ENV=production
FRONTEND_URL=http://$ALB_DNS
DATABASE_URL=postgresql://bmi_user:$DB_PASS@$DB_HOST:5432/bmidb
EOF
chown root:bmi "$ENV_FILE"

cat > /etc/systemd/system/bmi-backend.service << 'EOF'
[Unit]
Description=BMI tracker backend
After=network-online.target
Wants=network-online.target

[Service]
User=bmi
Group=bmi
WorkingDirectory=/opt/bmi-backend
EnvironmentFile=/etc/bmi-backend.env
ExecStart=/usr/local/bin/node src/server.js
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable bmi-backend > /dev/null
systemctl restart bmi-backend
for _ in $(seq 1 30); do curl -fsS http://127.0.0.1:3000/health > /dev/null 2>&1 && break; sleep 2; done
curl -fsS http://127.0.0.1:3000/api/measurements > /dev/null
log "backend ready"
