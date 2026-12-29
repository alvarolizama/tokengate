#!/bin/sh
# TokenGate container entrypoint.
#
# Runs Tokengate.Release.setup/0 (create DB if missing → migrate → seed the
# admin user) before starting the Phoenix release. On a fresh database it
# creates the schema and the admin account. On subsequent deploys it
# short-circuits (DB already exists) and only runs pending migrations.
#
# The seed is priv/repo/seeds_prod.exs: the admin user and NOTHING ELSE, and
# only when TOKENGATE_ADMIN_PASSWORD is set. Without it the boot creates no
# user at all and `/` sends the owner to /onboarding, where the first account
# becomes the global admin — that is the default path for a fresh instance.
# The demo datasets under priv/repo (seeds.exs, demo_seeds.exs) are dev-only
# and abort if they ever run without Mix.
#
# Admin credentials come from TOKENGATE_ADMIN_EMAIL / TOKENGATE_ADMIN_PASSWORD
# (email defaults to admin@tokengate.local). The seed is idempotent and never
# duplicates the user. TOKENGATE_RESET_PASSWORD_EMAIL + TOKENGATE_RESET_PASSWORD
# (both set) force that user's password on boot — see priv/repo/seeds_prod.exs.
#
# Set SKIP_MIGRATIONS=1 to bypass (one-off task containers).
set -e

if [ "$SKIP_MIGRATIONS" = "1" ]; then
  echo "[entrypoint] SKIP_MIGRATIONS=1, skipping setup."
else
  echo "[entrypoint] running setup (create DB → migrate → seed admin)..."
  # A failed setup (broken migration, unreachable DB) aborts the boot on purpose
  # — the deploy has to go red instead of serving against an un-migrated schema.
  # Say so plainly — the container restart-loops on this exit and the next
  # person reads only the tail of the log.
  if ! bin/tokengate eval "Tokengate.Release.setup"; then
    echo "[entrypoint] setup failed — the container will not start. Fix the error above (SKIP_MIGRATIONS=1 skips setup)." >&2
    exit 1
  fi
fi

echo "[entrypoint] starting tokengate release..."
exec bin/tokengate start
