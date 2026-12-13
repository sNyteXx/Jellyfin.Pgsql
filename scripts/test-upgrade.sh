#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' 'Usage: bash scripts/test-upgrade.sh <candidate-image>' \
    'Requires Docker, curl, jq and Python 3.' \
    'Options: POSTGRES_VERSION=17|18 (default 18), BASELINE_IMAGE (pinned 12.2 digest),' \
    '         BASELINE_VERSION (default 12.2.0), EXPECTED_VERSION (default 12.4.0).'
}

fail() { printf '%s\n' "$*" >&2; exit 1; }

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then usage; exit 0; fi
if [[ $# != 1 || -z $1 || $1 == -* ]]; then usage >&2; exit 2; fi
candidate_image=$1
postgres_version=${POSTGRES_VERSION:-18}
baseline_image=${BASELINE_IMAGE:-ghcr.io/snytexx/jellyfin.pgsql@sha256:49475f5c270aa1dfd26389b7beae62be743f953cdaa7df71136c54bb35ae7487}
baseline_version=${BASELINE_VERSION:-12.2.0}
expected_version=${EXPECTED_VERSION:-12.4.0}
if [[ $postgres_version != 17 && $postgres_version != 18 ]]; then
  printf 'POSTGRES_VERSION must be 17 or 18.\n' >&2
  exit 2
fi
[[ $baseline_image != -* ]] || fail 'BASELINE_IMAGE must be a Docker image reference.'
for cmd in docker curl jq python3; do
  command -v "$cmd" >/dev/null || fail "Required command not found: $cmd"
done

# Never inherit deployment credentials or mount deployment data.
db_name=jellyfin
db_user=jellyfin
db_password=jellyfin-upgrade-test-password
api_token=ci-upgrade-fixture-token
parent_id=cd111111-1111-4111-8111-111111111111
movie_id=cd333333-3333-4333-8333-333333333333
plugin_fixture='<UpgradeFixture>preserve-me</UpgradeFixture>'
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
umask 077
tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/jellyfin-pgsql-upgrade.XXXXXXXXXX")
run_name=jellyfin-pgsql-upgrade-${tmp_dir##*.}
network_id=
postgres_id=
jellyfin_id=
config_volume=
phase='fresh candidate'

cleanup() {
  local status=$? cleanup_status=0 id
  if (( status != 0 )); then
    printf 'Failed during %s (exit %s). Logs for %s:\n' "$phase" "$status" "$run_name" >&2
    for id in "$jellyfin_id" "$postgres_id"; do
      if [[ -n $id ]]; then docker logs --tail 200 "$id" >&2 || true; fi
    done
  fi
  # --volumes removes image-declared anonymous volumes (also PG17/18's different paths).
  for id in "$jellyfin_id" "$postgres_id"; do
    if [[ -n $id ]]; then docker rm --force --volumes "$id" >/dev/null || cleanup_status=1; fi
  done
  if [[ -n $config_volume ]]; then docker volume rm "$config_volume" >/dev/null || cleanup_status=1; fi
  if [[ -n $network_id ]]; then docker network rm "$network_id" >/dev/null || cleanup_status=1; fi
  rm -rf -- "$tmp_dir" || cleanup_status=1
  if (( status == 0 )); then status=$cleanup_status; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

http() {
  curl --disable --noproxy '*' --silent --show-error --connect-timeout 2 --max-time 10 "$@"
}

require_running() {
  [[ $(docker inspect --format '{{.State.Running}}' "$1") == true ]] || fail "$2 stopped before startup."
}

start_postgres() {
  local deadline=$((SECONDS + 120))
  postgres_id=$(docker create --name "$run_name-postgres" --network "$network_id" \
    -e "POSTGRES_DB=$db_name" -e "POSTGRES_USER=$db_user" -e "POSTGRES_PASSWORD=$db_password" \
    "postgres:$postgres_version")
  docker start "$postgres_id" >/dev/null
  until docker exec "$postgres_id" pg_isready -h 127.0.0.1 -U "$db_user" -d "$db_name" >/dev/null 2>&1; do
    require_running "$postgres_id" PostgreSQL
    (( SECONDS < deadline )) || fail 'Timed out waiting for PostgreSQL.'
    sleep 2
  done
}

start_jellyfin() {
  local image=$1 port
  shift
  jellyfin_id=$(docker create --name "$run_name-jellyfin" --network "$network_id" \
    --publish 127.0.0.1::8096 -e "POSTGRES_HOST=$run_name-postgres" -e POSTGRES_PORT=5432 \
    -e "POSTGRES_DB=$db_name" -e "POSTGRES_USER=$db_user" -e "POSTGRES_PASSWORD=$db_password" \
    "$@" "$image")
  docker start "$jellyfin_id" >/dev/null
  port=$(docker port "$jellyfin_id" 8096/tcp)
  [[ $port =~ ^127\.0\.0\.1:[0-9]+$ ]] || fail "Unexpected Jellyfin port mapping: $port"
  base_url="http://$port"
}

wait_for_startup() {
  local expected=$1 deadline=$((SECONDS + 240)) response version
  while (( SECONDS < deadline )); do
    require_running "$jellyfin_id" Jellyfin
    if response=$(http --fail "$base_url/System/Info/Public" 2>/dev/null) \
      && docker logs "$jellyfin_id" 2>&1 | grep -F 'Startup complete' >/dev/null \
      && version=$(jq -er '.Version' <<<"$response"); then
      [[ $version == "$expected" ]] || fail "Expected Jellyfin $expected, got $version ($phase)."
      return
    fi
    sleep 2
  done
  fail "Timed out waiting for Jellyfin $expected."
}

stop_jellyfin() {
  docker stop --time 30 "$jellyfin_id" >/dev/null
  docker rm --volumes "$jellyfin_id" >/dev/null
  jellyfin_id=
}

sql() {
  docker exec -i -e "PGPASSWORD=$db_password" "$postgres_id" \
    psql -X -h 127.0.0.1 -U "$db_user" -d "$db_name" -v ON_ERROR_STOP=1 "$@"
}

scalar() { sql -Atc "$1"; }

expect_equal() {
  [[ $3 == "$2" ]] || fail "$1: expected <$2>, got <$3>."
}

assert_schema() {
  # Distinguish the partial indexes from the full indexes in the 12.0 schema.
  expect_equal 'Partial owner and extra indexes' 2 "$(scalar "
    SELECT COUNT(*) FROM pg_indexes WHERE schemaname = 'public' AND tablename = 'BaseItems'
    AND ((indexname = 'IX_BaseItems_OwnerId' AND indexdef LIKE '%WHERE (%\"OwnerId\" IS NOT NULL)%')
      OR (indexname = 'IX_BaseItems_ExtraType_OwnerId' AND indexdef LIKE '%WHERE (%\"ExtraType\" IS NOT NULL)%'));")"
  expect_equal '12.0 EF migration record' 1 "$(scalar "SELECT COUNT(*) FROM \"__EFMigrationsHistory\" WHERE \"MigrationId\" = '20260827193306_Update_12_0-rc6';")"
  expect_equal '12.2 EF migration record' 1 "$(scalar "SELECT COUNT(*) FROM \"__EFMigrationsHistory\" WHERE \"MigrationId\" = '20261002210711_Update_12_2';")"
  expect_equal 'UUID min/max aggregates' \
    '00000000-0000-0000-0000-000000000001,00000000-0000-0000-0000-000000000002' "$(scalar "
    SELECT min(id)::text || ',' || max(id)::text FROM (VALUES
      ('00000000-0000-0000-0000-000000000001'::uuid), ('00000000-0000-0000-0000-000000000002'::uuid)) AS sample(id);")"
}

seed_fixtures() {
  sql -v "library_id=$parent_id" -v "movie_id=$movie_id" -v "token=$api_token" <<'SQL'
BEGIN;
-- Reuse a real root row for non-null fields common to the baseline models.
WITH RECURSIVE fixture(id, parent, kind, title, path, year, tag, genre) AS (VALUES
    (:'library_id'::uuid, NULL::uuid, 'Folder', 'CI library', 'library', NULL::int, NULL::text, NULL::text),
    ('cd111111-1111-4111-8111-111111111112', :'library_id', 'Folder', 'CI nested', 'library/nested', NULL, 'ci-inherited', NULL),
    ('cd111111-1111-4111-8111-111111111113', NULL, 'Folder', 'CI other', 'other', NULL, NULL, NULL),
    (:'movie_id', :'library_id', 'Movies.Movie', 'CI preserved movie', 'library/preserved.mkv', 2021, 'ci-hidden', NULL),
    ('cd333333-3333-4333-8333-333333333334', 'cd111111-1111-4111-8111-111111111112', 'Movies.Movie', 'CI inherited movie', 'library/nested/inherited.mkv', 2006, NULL, NULL),
    ('cd333333-3333-4333-8333-333333333335', :'library_id', 'Movies.Movie', 'CI genre movie', 'library/genre.mkv', 2014, NULL, 'CI Horror'),
    ('cd333333-3333-4333-8333-333333333336', 'cd111111-1111-4111-8111-111111111113', 'Movies.Movie', 'CI outside movie', 'other/outside.mkv', 2024, NULL, NULL),
    ('cd333333-3333-4333-8333-333333333337', :'library_id', 'TV.Series', 'CI series', 'library/series', 2025, NULL, NULL)
), template AS (
    SELECT to_jsonb(b) AS row FROM "BaseItems" AS b ORDER BY "Id" LIMIT 1
), seeded AS (
    INSERT INTO "BaseItems"
    SELECT (jsonb_populate_record(NULL::"BaseItems", t.row || jsonb_build_object(
        'Id', f.id, 'Type', 'MediaBrowser.Controller.Entities.' || f.kind,
        'Name', f.title, 'SortName', lower(f.title), 'Data', '{}', 'Path', '/ci-media/' || f.path,
        'IsFolder', f.kind <> 'Movies.Movie', 'IsMovie', f.kind = 'Movies.Movie',
        'IsSeries', f.kind = 'TV.Series', 'IsVirtualItem', false,
        'ParentId', f.parent, 'TopParentId', coalesce(p.parent, f.parent),
        'ProductionYear', f.year, 'Tags', f.tag, 'Genres', f.genre, 'PresentationUniqueKey', 'ci-' || f.path))).*
    FROM fixture AS f LEFT JOIN fixture AS p ON p.id = f.parent CROSS JOIN template AS t
    RETURNING "Id", "ParentId"
), ancestry(item_id, parent_id) AS (
    SELECT "Id", "ParentId" FROM seeded WHERE "ParentId" IS NOT NULL
    UNION ALL
    SELECT a.item_id, p."ParentId" FROM ancestry AS a JOIN seeded AS p ON p."Id" = a.parent_id
    WHERE p."ParentId" IS NOT NULL
)
INSERT INTO "AncestorIds" ("ItemId", "ParentItemId") SELECT item_id, parent_id FROM ancestry;

-- Genre = 2, direct tag = 4, inherited tag = 6. The latter is also a direct tag on the parent.
WITH mappings(title, type, value) AS (VALUES
    ('CI genre movie', 2, 'CI Horror'), ('CI preserved movie', 4, 'ci-hidden'),
    ('CI nested', 4, 'ci-inherited'), ('CI inherited movie', 6, 'ci-inherited')
), item_values AS (
    INSERT INTO "ItemValues" ("ItemValueId", "Type", "Value", "CleanValue")
    SELECT gen_random_uuid(), type, value, lower(value) FROM mappings
    RETURNING "ItemValueId", "Type", "Value"
)
INSERT INTO "ItemValuesMap" ("ItemId", "ItemValueId")
SELECT b."Id", v."ItemValueId" FROM mappings AS m
JOIN "BaseItems" AS b ON b."Name" = m.title
JOIN item_values AS v ON v."Type" = m.type AND v."Value" = m.value;

INSERT INTO "UserData" ("ItemId", "UserId", "CustomDataKey", "PlaybackPositionTicks", "PlayCount", "IsFavorite", "Played", "LastPlayedDate")
SELECT :'movie_id', "Id", 'ci-preserved-movie', 123456789, 7, true, true, '2026-01-01T00:00:00Z'
FROM "Users" WHERE "Username" = 'upgrade-ci';
INSERT INTO "MediaSegments" ("Id", "ItemId", "Type", "StartTicks", "EndTicks", "SegmentProviderId")
VALUES ('cd555555-5555-4555-8555-555555555555', :'movie_id', 1, 10000000, 90000000, 'ci-intro-provider');
INSERT INTO "ApiKeys" ("DateCreated", "DateLastActivity", "Name", "AccessToken")
VALUES (now(), now(), 'upgrade-ci', :'token');
COMMIT;
SQL
}

save_state() {
  local stage=$1 state
  scalar 'SELECT "MigrationId" FROM "__EFMigrationsHistory" ORDER BY "MigrationId" COLLATE "C";' > "$tmp_dir/$stage-migrations"
  scalar 'SELECT "Id", "Username", "Password", "NormalizedUsername" FROM "Users" ORDER BY "Id";' > "$tmp_dir/$stage-users"
  sql -At -v "movie_id=$movie_id" > "$tmp_dir/$stage-watchstate" <<'SQL'
SELECT row_to_json(d)::text FROM "UserData" AS d WHERE "ItemId" = :'movie_id' ORDER BY "UserId", "CustomDataKey";
SQL
  scalar 'SELECT row_to_json(s)::text FROM "MediaSegments" AS s ORDER BY "Id";' > "$tmp_dir/$stage-segments"
  for state in migrations users watchstate segments; do
    [[ -s $tmp_dir/$stage-$state ]] || fail "$stage $state snapshot is empty."
  done
}

filtered_case() {
  local out_dir=$1 name=$2 total=$3 index=$4 names=$5 response param
  shift 5
  local params=()
  for param in "$@"; do params+=(--data-urlencode "$param"); done
  response=$(http --fail-with-body --get "$base_url/Items/Filtered" \
    -H "Authorization: MediaBrowser Client=\"PgsqlUpgradeTest\",Device=\"Docker\",DeviceId=\"upgrade-ci\",Version=\"1.0\",Token=\"$api_token\"" \
    "${params[@]}") || fail "/Items/Filtered $name request failed: $response"
  jq -e --argjson total "$total" --argjson index "$index" --argjson names "$names" \
    '.TotalRecordCount == $total and .StartIndex == $index and [.Items[].Name] == $names' \
    <<< "$response" >/dev/null || fail "/Items/Filtered $name: expected count=$total start=$index items=$names; got $response"
  jq -S . <<< "$response" > "$out_dir/$name.json"
}

assert_filtered() {
  local out_dir=$1 status
  mkdir -- "$out_dir"
  status=$(http --output /dev/null --write-out '%{http_code}' "$base_url/Items/Filtered")
  expect_equal 'Unauthenticated /Items/Filtered HTTP status' 401 "$status"

  filtered_case "$out_dir" movies 4 0 '["CI genre movie","CI inherited movie","CI outside movie","CI preserved movie"]' \
    includeItemTypes=Movie
  jq -e --arg movie "$movie_id" --arg parent "$parent_id" '
    def guid: gsub("-"; "");
    (.Items[] | select(.Name == "CI preserved movie") |
       (.Id | guid) == ($movie | guid) and (.ParentId | guid) == ($parent | guid)
       and .Type == "MediaBrowser.Controller.Entities.Movies.Movie" and .Tags == ["ci-hidden"])
    and (.Items[] | select(.Name == "CI genre movie") | .Genres == ["CI Horror"])
    and (.Items[] | select(.Name == "CI inherited movie") | .Tags == [])
  ' "$out_dir/movies.json" >/dev/null || fail '/Items/Filtered returned unexpected movie IDs, type, tags or genres.'
  filtered_case "$out_dir" direct-tag 3 0 '["CI genre movie","CI inherited movie","CI outside movie"]' \
    includeItemTypes=Movie 'excludeTags= CI-HIDDEN '
  filtered_case "$out_dir" inherited-tag 3 0 '["CI genre movie","CI outside movie","CI preserved movie"]' \
    includeItemTypes=Movie excludeTags=ci-inherited
  filtered_case "$out_dir" genre 3 0 '["CI inherited movie","CI outside movie","CI preserved movie"]' \
    includeItemTypes=Movie 'excludeGenres= ci horror '
  filtered_case "$out_dir" type 1 0 '["CI series"]' includeItemTypes=MediaBrowser.Controller.Entities.TV.Series
  filtered_case "$out_dir" parent 3 0 '["CI genre movie","CI inherited movie","CI preserved movie"]' \
    includeItemTypes=Movie "parentId=$parent_id"
  filtered_case "$out_dir" empty 0 0 '[]' includeItemTypes=Movie "parentId=$parent_id" \
    excludeTags=ci-hidden excludeTags=ci-inherited 'excludeGenres=CI Horror'
  # The second movie differs for the default sort and for each reversed direction.
  filtered_case "$out_dir" sorted-page 4 1 '["CI preserved movie"]' \
    includeItemTypes=Movie sortBy=ProductionYear sortOrder=Descending startIndex=1 limit=1
}

printf '[%s] Fresh candidate on PostgreSQL %s (expecting Jellyfin %s)\n' "$run_name" "$postgres_version" "$expected_version"
network_id=$(docker network create "$run_name")
start_postgres
start_jellyfin "$candidate_image"
# Keep the exact tested image if a caller supplied a mutable tag.
candidate_image=$(docker inspect --format '{{.Image}}' "$jellyfin_id")
wait_for_startup "$expected_version"
assert_schema
POSTGRES_CONTAINER=$postgres_id POSTGRES_USER=$db_user POSTGRES_DB=$db_name POSTGRES_PASSWORD=$db_password \
  bash "$script_dir/test-postgresql-json-migration.sh"
stop_jellyfin
docker rm --force --volumes "$postgres_id" >/dev/null
postgres_id=

phase="Jellyfin $baseline_version baseline"
printf 'Seeding %s on a separate PostgreSQL database\n' "$phase"
start_postgres
# A caller-chosen name can resolve to an existing volume. Use a fresh Docker ID.
config_volume=$(docker volume create --label "org.jellyfin-pgsql.test-run=$run_name")
config_mount="type=volume,source=$config_volume,target=/config"
start_jellyfin "$baseline_image" --mount "$config_mount"
baseline_image=$(docker inspect --format '{{.Image}}' "$jellyfin_id")
wait_for_startup "$baseline_version"
http --fail "$base_url/Startup/User" >/dev/null
http --fail --request POST "$base_url/Startup/User" -H 'Content-Type: application/json' \
  --data '{"Name":"upgrade-ci","Password":"ci-upgrade-test-password"}' >/dev/null
http --fail --request POST "$base_url/Startup/Complete" >/dev/null
expect_equal 'Configured fixture user' 1 "$(scalar "SELECT COUNT(*) FROM \"Users\" WHERE \"Username\" = 'upgrade-ci' AND \"Password\" <> '';")"
docker exec "$jellyfin_id" sh -c 'mkdir -p /config/plugins/configurations; printf "%s\n" "$1" > /config/plugins/configurations/upgrade-fixture.xml' sh "$plugin_fixture"
stop_jellyfin
seed_fixtures

start_jellyfin "$baseline_image" --mount "$config_mount"
wait_for_startup "$baseline_version"
assert_filtered "$tmp_dir/baseline-api"
stop_jellyfin
save_state baseline

phase="upgrade to Jellyfin $expected_version"
printf 'Testing %s using the baseline database and config volume\n' "$phase"
start_jellyfin "$candidate_image" --mount "$config_mount"
wait_for_startup "$expected_version"
assert_schema
save_state upgraded
missing=$(LC_ALL=C comm -23 "$tmp_dir/baseline-migrations" "$tmp_dir/upgraded-migrations")
[[ -z $missing ]] || fail "Upgrade lost EF migration history: $missing"
for state in users watchstate segments; do
  diff -u "$tmp_dir/baseline-$state" "$tmp_dir/upgraded-$state"
done
expect_equal 'Plugin configuration' "$plugin_fixture" \
  "$(docker exec "$jellyfin_id" cat /config/plugins/configurations/upgrade-fixture.xml)"
assert_filtered "$tmp_dir/upgraded-api"
diff -ru "$tmp_dir/baseline-api" "$tmp_dir/upgraded-api"
stop_jellyfin
printf 'Passed: PostgreSQL %s fresh startup and %s -> %s upgrade (data and /Items/Filtered preserved).\n' \
  "$postgres_version" "$baseline_version" "$expected_version"
