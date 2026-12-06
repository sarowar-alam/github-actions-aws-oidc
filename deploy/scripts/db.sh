#!/usr/bin/env bash
# Database tier: PostgreSQL reachable only from the VPC, schema from database/migrations.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=common.sh
source "$SRC/deploy/scripts/common.sh"
: "${AWS_REGION:?}" "${PROJECT:?}" "${DB_HOST:?}" "${VPC_CIDR:?}"

DB_NAME="bmidb"
DB_USER="bmi_user"

install_aws_cli
DB_PASS="$(get_db_password)"
apt_install postgresql

PG_VER="$(ls /etc/postgresql | sort -V | tail -n 1)"
echo "listen_addresses = 'localhost,$DB_HOST'" > "/etc/postgresql/$PG_VER/main/conf.d/bmi.conf"
HBA="/etc/postgresql/$PG_VER/main/pg_hba.conf"
HBA_LINE="host $DB_NAME $DB_USER $VPC_CIDR scram-sha-256"
grep -qxF "$HBA_LINE" "$HBA" || echo "$HBA_LINE" >> "$HBA"
systemctl enable postgresql > /dev/null
systemctl restart postgresql
for _ in $(seq 1 30); do pg_isready -q && break; sleep 2; done

cd /tmp # the postgres user cannot read the clone directory
PSQL=(runuser -u postgres -- psql -v ON_ERROR_STOP=1 -qtA)
if [[ "$("${PSQL[@]}" -c "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'")" != 1 ]]; then
  echo "CREATE ROLE $DB_USER LOGIN" | "${PSQL[@]}"
fi
echo "ALTER ROLE $DB_USER PASSWORD :'pw'" | "${PSQL[@]}" -v pw="$DB_PASS"
if [[ "$("${PSQL[@]}" -c "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'")" != 1 ]]; then
  echo "CREATE DATABASE $DB_NAME OWNER $DB_USER" | "${PSQL[@]}"
fi

PGPASSWORD="$DB_PASS" psql -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -q \
  -f "$SRC/database/migrations/001_create_measurements.sql" > /dev/null
log "database ready"
