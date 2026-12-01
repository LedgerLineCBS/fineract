#!/usr/bin/env bash
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership. The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License. You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied. See the License for the
# specific language governing permissions and limitations
# under the License.
#

# One-time setup of a DigitalOcean droplet for .github/workflows/deploy-digitalocean.yml.
# Safe to run again. Expects PostgreSQL to be installed on the droplet already.
#
# Usage (as root, with fineract.service next to this script):
#   sudo bash setup-server.sh /path/to/fineract_deploy.pub
# The Fineract DB password is read from FINERACT_DB_PASSWORD or asked interactively;
# it must match the FINERACT_DB_PASSWORD GitHub secret.

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root: sudo bash $0 <deploy-public-key-file>" >&2
  exit 1
fi

PUBKEY_FILE="${1:-}"
if [ -z "$PUBKEY_FILE" ] || [ ! -s "$PUBKEY_FILE" ]; then
  echo "Usage: sudo bash $0 <deploy-public-key-file>" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ ! -f "$SCRIPT_DIR/fineract.service" ]; then
  echo "fineract.service must be next to this script ($SCRIPT_DIR)." >&2
  exit 1
fi

if [ -z "${FINERACT_DB_PASSWORD:-}" ]; then
  read -rsp "Fineract DB password (same as the FINERACT_DB_PASSWORD secret): " FINERACT_DB_PASSWORD
  echo
fi
if [ -z "$FINERACT_DB_PASSWORD" ] || [[ "$FINERACT_DB_PASSWORD" == *"'"* ]]; then
  echo "The password must be non-empty and must not contain a single quote." >&2
  exit 1
fi

command -v psql >/dev/null || { echo "PostgreSQL client (psql) not found. Install PostgreSQL first." >&2; exit 1; }

echo "==> Java 25"
if java -version 2>&1 | grep -q 'version "25'; then
  echo "Java 25 is already installed."
else
  apt-get update
  if ! apt-get install -y openjdk-25-jre-headless; then
    echo "openjdk-25 is not in this Ubuntu's repositories, using Azul Zulu."
    apt-get install -y gnupg ca-certificates curl
    curl -fsSL https://repos.azul.com/azul-repo.key | gpg --dearmor --yes -o /usr/share/keyrings/azul.gpg
    echo "deb [signed-by=/usr/share/keyrings/azul.gpg] https://repos.azul.com/zulu/deb stable main" \
      > /etc/apt/sources.list.d/zulu.list
    apt-get update
    apt-get install -y zulu25-jre-headless
  fi
fi
java -version

echo "==> Users"
# deploy: GitHub Actions logs in with this user and uploads the jar.
if ! id deploy >/dev/null 2>&1; then
  adduser --disabled-password --gecos "" deploy
fi
usermod -aG systemd-journal deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
touch /home/deploy/.ssh/authorized_keys
if ! grep -qxF "$(cat "$PUBKEY_FILE")" /home/deploy/.ssh/authorized_keys; then
  cat "$PUBKEY_FILE" >> /home/deploy/.ssh/authorized_keys
fi
chown deploy:deploy /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys

# fineract: runs the service, cannot log in.
if ! id fineract >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin fineract
fi

echo "==> /opt/fineract"
install -d -m 755 -o deploy -g deploy /opt/fineract

echo "==> PostgreSQL databases"
cd /tmp
sudo -u postgres psql -v ON_ERROR_STOP=1 -v pw="$FINERACT_DB_PASSWORD" <<'SQL'
SELECT 'CREATE ROLE fineract LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'fineract')\gexec
ALTER ROLE fineract WITH LOGIN PASSWORD :'pw';
SELECT 'CREATE DATABASE fineract_tenants OWNER fineract' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'fineract_tenants')\gexec
SELECT 'CREATE DATABASE fineract_default OWNER fineract' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'fineract_default')\gexec
SQL

echo "==> systemd service"
install -m 644 "$SCRIPT_DIR/fineract.service" /etc/systemd/system/fineract.service
systemctl daemon-reload
systemctl enable fineract

# deploy may only restart the service, nothing else as root.
cat > /etc/sudoers.d/fineract-deploy <<'EOF'
deploy ALL=(root) NOPASSWD: /usr/bin/systemctl restart fineract
EOF
chmod 440 /etc/sudoers.d/fineract-deploy
visudo -cf /etc/sudoers.d/fineract-deploy

echo "==> Firewall"
if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
  ufw allow 8443/tcp
else
  echo "ufw is not active, skipping. Make sure port 8443 is open in the DigitalOcean firewall."
fi

echo
echo "Done. The first GitHub Actions deploy will upload the jar and start the service."
echo "Logs: journalctl -u fineract -f"
