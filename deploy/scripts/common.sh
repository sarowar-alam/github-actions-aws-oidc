#!/usr/bin/env bash
# Shared helpers for the on-instance deploy scripts; sourced, not executed.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

NODE_MAJOR="22"
APT=(apt-get -o DPkg::Lock::Timeout=300 -qq)

log() { echo "[deploy] $*"; }

apt_install() {
  "${APT[@]}" update
  "${APT[@]}" install -y "$@"
}

install_node() {
  if command -v node > /dev/null && [[ "$(node -p 'process.versions.node.split(".")[0]')" == "$NODE_MAJOR" ]]; then return 0; fi
  log "installing Node.js $NODE_MAJOR"
  local base="https://nodejs.org/dist/latest-v${NODE_MAJOR}.x" tmp file
  tmp=$(mktemp -d)
  curl -fsSL "$base/SHASUMS256.txt" -o "$tmp/SHASUMS256.txt"
  file=$(awk '/ node-v[0-9.]+-linux-x64\.tar\.xz$/ {print $2}' "$tmp/SHASUMS256.txt")
  [[ -n "$file" ]] || { log "Node.js tarball not found in SHASUMS256.txt"; return 1; }
  curl -fsSL "$base/$file" -o "$tmp/$file"
  (cd "$tmp" && grep " $file\$" SHASUMS256.txt | sha256sum -c -)
  tar -xJf "$tmp/$file" -C /usr/local --strip-components=1
  rm -rf "$tmp"
}

install_aws_cli() {
  if command -v aws > /dev/null; then return 0; fi
  log "installing AWS CLI v2"
  apt_install unzip curl
  local tmp
  tmp=$(mktemp -d)
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "$tmp/awscliv2.zip"
  unzip -q "$tmp/awscliv2.zip" -d "$tmp"
  "$tmp/aws/install" --update
  rm -rf "$tmp"
}

get_db_password() {
  aws ssm get-parameter --region "$AWS_REGION" --name "/$PROJECT/db-password" --with-decryption \
    --query Parameter.Value --output text
}
