#!/usr/bin/env bash
# Runs supabase/test/crashlytics_test.sql, then crashlytics_dashboard_test.sql
# in the same database (it uses the first one's helpers), on a throwaway
# Postgres 17 in Docker. The container is always removed, pass or fail.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
name="crashlytics-sql-test-$$"

trap 'docker rm -f "$name" >/dev/null 2>&1 || true' EXIT

docker run -d --name "$name" -e POSTGRES_PASSWORD=postgres postgres:17-alpine >/dev/null
# docker cp, not a bind mount: no SELinux relabelling of the checkout.
docker cp "$root/supabase" "$name:/work"

# The image's init runs a temporary server on the socket only; TCP answering
# means the real one is up.
for _ in $(seq 60); do
  if docker exec "$name" pg_isready -q -h 127.0.0.1 -U postgres; then
    break
  fi
  sleep 1
done

# Each pass in a new database: with the default grants of older Supabase
# projects, then without, like new projects. The first database uses ICU and
# the second libc, whose regular expressions differ (\d matches the digits of
# other scripts under ICU).
for grants in on off; do
  if [ "$grants" = on ]; then
    locale=(--template=template0 --locale-provider=icu --icu-locale=und --locale=C.UTF-8)
  else
    locale=()
  fi
  docker exec "$name" createdb -h 127.0.0.1 -U postgres "${locale[@]}" "grants_$grants"
  for test in crashlytics_test crashlytics_dashboard_test; do
    docker exec "$name" psql -X -q -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 \
      -v default_grants="$grants" -d "grants_$grants" -f "/work/test/$test.sql"
  done
done
