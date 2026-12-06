#!/usr/bin/env bash
# Frontend tier: nginx serves the built React app and proxies /api to the backend tier.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=common.sh
source "$SRC/deploy/scripts/common.sh"
: "${BACKEND_HOST:?}"

BUILD_DIR="/opt/bmi-frontend-build"
WEB_ROOT="/var/www/bmi"

apt_install nginx curl xz-utils
install_node

rm -rf "$BUILD_DIR"
cp -a "$SRC/frontend" "$BUILD_DIR"
(cd "$BUILD_DIR" && npm ci --no-audit --no-fund && npm run build)

rm -rf "$WEB_ROOT"
install -d "$WEB_ROOT"
cp -a "$BUILD_DIR/dist/." "$WEB_ROOT/"

cat > /etc/nginx/sites-available/bmi << 'EOF'
server {
    listen 80 default_server;
    server_name _;
    root /var/www/bmi;
    index index.html;

    location /api/ {
        proxy_pass http://@BACKEND_HOST@:3000;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 30s;
    }

    location / {
        try_files $uri /index.html;
    }
}
EOF
sed -i "s/@BACKEND_HOST@/$BACKEND_HOST/" /etc/nginx/sites-available/bmi
ln -sf /etc/nginx/sites-available/bmi /etc/nginx/sites-enabled/bmi
rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl enable nginx > /dev/null
systemctl restart nginx
curl -fsS http://127.0.0.1/ > /dev/null
curl -fsS http://127.0.0.1/api/measurements > /dev/null
log "frontend ready"
