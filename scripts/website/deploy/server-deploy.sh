#!/usr/bin/env bash
# =============================================================================
# Route Tracker - Server-side deployment
# =============================================================================
# Applies the (idempotent) database migration, updates the backend and frontend
# from a staging directory, then restarts the systemd service.
#
# This script is uploaded on every deployment by deploy.ps1, so the version in
# the repository is always the source of truth.
#
# Usage (as root):
#   sudo bash server-deploy.sh [STAGING_DIR]
#
# STAGING_DIR (default: /tmp/rt-deploy) is expected to contain any of:
#   - migrations.sql   (idempotent EF Core script)
#   - backend.zip      (dotnet publish output)
#   - frontend.zip     (vite build output)
# =============================================================================

set -euo pipefail

# --- Configuration (matches the routetracker.service unit) -------------------
STAGING="${1:-/tmp/rt-deploy}"
INSTALL_DIR="/opt/routetracker"
BACKEND_DIR="$INSTALL_DIR/backend"
FRONTEND_DIR="$INSTALL_DIR/frontend"
SERVICE="routetracker"
DB_NAME="route_tracker"
BACKEND_OWNER="routetracker:routetracker"
FRONTEND_OWNER="www-data:www-data"

# Runtime config files that must survive a backend update (never in the zip,
# but we exclude them defensively so a stray copy is not wiped).
KEEP_IN_BACKEND=(".env" "appsettings.Production.json")

# -----------------------------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: this script must be run as root (use sudo)." >&2
  exit 1
fi

if [ ! -d "$STAGING" ]; then
  echo "ERROR: staging directory not found: $STAGING" >&2
  exit 1
fi

echo "=================================================="
echo "  Route Tracker - Deployment"
echo "=================================================="
echo "  Staging : $STAGING"
echo "  Install : $INSTALL_DIR"
echo "  Service : $SERVICE"
echo ""

# --- 1) Database migration (idempotent, before restart) ----------------------
# Applied while the old backend is still running: adding columns with defaults
# is backward compatible, so this keeps downtime minimal.
if [ -f "$STAGING/migrations.sql" ]; then
  echo "-- Applying migrations (idempotent)..."
  sudo -u postgres psql -d "$DB_NAME" -v ON_ERROR_STOP=1 -f "$STAGING/migrations.sql"
  echo "   Migrations applied."
else
  echo "-- No migrations.sql found, skipping database migration."
fi
echo ""

# --- 2) Stop the service -----------------------------------------------------
echo "-- Stopping $SERVICE..."
systemctl stop "$SERVICE"

# --- 3) Backend --------------------------------------------------------------
if [ -f "$STAGING/backend.zip" ]; then
  echo "-- Deploying backend..."
  # Small backup for quick rollback (backend is only a few MB).
  rm -rf "${BACKEND_DIR}.bak"
  [ -d "$BACKEND_DIR" ] && cp -a "$BACKEND_DIR" "${BACKEND_DIR}.bak"

  # Remove old application files but preserve runtime config.
  find_args=(-mindepth 1 -maxdepth 1)
  for keep in "${KEEP_IN_BACKEND[@]}"; do
    find_args+=(! -name "$keep")
  done
  mkdir -p "$BACKEND_DIR"
  find "$BACKEND_DIR" "${find_args[@]}" -exec rm -rf {} +

  unzip -oq "$STAGING/backend.zip" -d "$BACKEND_DIR/"
  chown -R "$BACKEND_OWNER" "$BACKEND_DIR"
  echo "   Backend updated."
else
  echo "-- No backend.zip found, skipping backend."
fi
echo ""

# --- 4) Frontend -------------------------------------------------------------
# Static build output (includes map tiles). Replaced wholesale so stale hashed
# assets are removed. Not backed up to save disk (it is fully rebuildable).
if [ -f "$STAGING/frontend.zip" ]; then
  echo "-- Deploying frontend..."
  mkdir -p "$FRONTEND_DIR"
  find "$FRONTEND_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  unzip -oq "$STAGING/frontend.zip" -d "$FRONTEND_DIR/"
  chown -R "$FRONTEND_OWNER" "$FRONTEND_DIR"
  echo "   Frontend updated."
else
  echo "-- No frontend.zip found, skipping frontend."
fi
echo ""

# --- 5) Restart --------------------------------------------------------------
echo "-- Starting $SERVICE..."
systemctl start "$SERVICE"
sleep 2
systemctl status "$SERVICE" --no-pager | head -15

echo ""
echo "=================================================="
echo "  Deployment complete."
echo "=================================================="
