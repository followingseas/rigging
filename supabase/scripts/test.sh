#!/usr/bin/env bash
# 카탈로그 스크립트 테스트. 임시 PostgreSQL 컨테이너에 마이그레이션을 적용하고 시나리오를 돌린다.
# 필요한 것은 Docker뿐이고, 컨테이너는 끝나면 지운다.
#   bash supabase/scripts/test.sh
set -euo pipefail

cd "$(dirname "$0")/.."
image="${POSTGRES_IMAGE:-postgres:17-alpine}"
container="rigging-catalog-scripts-$$"
failed=0
passed=0

trap 'docker rm -f -v "$container" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$container" -e POSTGRES_HOST_AUTH_METHOD=trust \
  -v "$PWD:/supabase:ro" "$image" >/dev/null
for _ in $(seq 60); do
  # 초기화용 임시 서버는 TCP를 열지 않으므로 TCP로 확인한다
  docker exec "$container" pg_isready -q -h 127.0.0.1 && break
  sleep 1
done

admin() { docker exec -i "$container" psql -XqAt -v ON_ERROR_STOP=1 -U postgres "$@"; }
# 테이블 소유자이지만 superuser는 아닌 역할로 스크립트를 돌린다
db=''
q() { docker exec -i "$container" psql -XqAt -v ON_ERROR_STOP=1 -U app_owner -d "$db" -c "$1"; }
find_dups() { docker exec "$container" psql -X -U app_owner -d "$db" -At "$@" -f /supabase/scripts/find-duplicate-catalog-items.sql 2>&1; }
merge() { docker exec "$container" psql -X -U app_owner -d "$db" "$@" -f /supabase/scripts/merge-catalog-items.sql 2>&1; }

admin -c 'create role app_owner login' -c 'create database base owner app_owner'
db=base
docker exec -i "$container" psql -Xq -v ON_ERROR_STOP=1 -U app_owner -d base <<'SQL'
-- 마이그레이션이 참조하는 Supabase auth 스키마의 최소 대역
create schema auth;
create table auth.users (id uuid primary key, raw_user_meta_data jsonb not null default '{}');
create function auth.uid() returns uuid language sql stable as 'select null::uuid';
SQL
for migration in migrations/*.sql; do
  docker exec "$container" psql -Xq -v ON_ERROR_STOP=1 -U app_owner -d base -f "/supabase/$migration"
done
docker exec -i "$container" psql -Xq -v ON_ERROR_STOP=1 -U app_owner -d base >/dev/null <<'SQL'
insert into auth.users (id, raw_user_meta_data)
select ('00000000-0000-0000-0000-00000000000' || n)::uuid, jsonb_build_object('user_name', 'user' || n)
from generate_series(1, 4) n;

insert into public.catalog_items (kind, name, slug, url, created_by) values
  ('harness', 'ClaudeCode', 'claudecode', null, '00000000-0000-0000-0000-000000000001'),
  ('editor', 'Cursor', 'cursor', 'https://cursor.com', '00000000-0000-0000-0000-000000000002'),
  ('mcp', 'Playwright', 'playwright', null, '00000000-0000-0000-0000-000000000001'),
  ('terminal', 'Ghostty Terminal App', 'ghostty-terminal-app', 'http://www.ghostty.org/', '00000000-0000-0000-0000-000000000001'),
  ('skill', 'No Link', 'no-link', null, '00000000-0000-0000-0000-000000000001'),
  ('skill', 'NoLink', 'nolink', 'https://example.com/no-link', '00000000-0000-0000-0000-000000000001'),
  ('skill', 'Unsafe Link', 'unsafe-link', null, '00000000-0000-0000-0000-000000000001'),
  ('skill', 'UnsafeLink', 'unsafelink', 'javascript:alert(1)', '00000000-0000-0000-0000-000000000001');

create function public.add_rig(who text, ref text, note text, is_primary boolean, pos int) returns void
language sql as $$
  insert into public.rig_items (user_id, catalog_item_id, note, is_primary, position)
  select p.id, ci.id, $3, $4, $5 from public.profiles p, public.catalog_items ci
  where p.username = $1 and ci.kind || '/' || ci.slug = $2
$$;
-- user1: 원본만 / user2: 둘 다, 노트는 원본에만 / user3: 대상만 / user4: 관계없는 항목만
select add_rig('user1', 'harness/claudecode',  'source only', true, 3);
select add_rig('user2', 'harness/claude-code', null,          false, 4);
select add_rig('user2', 'harness/claudecode',  'from source', true, 1);
select add_rig('user3', 'harness/claude-code', 'target only', false, 0);
select add_rig('user4', 'editor/zed',          'untouched',   false, 0);
-- editor에는 주력 표시를 켜고 끄는 화면이 없다
select add_rig('user4', 'editor/cursor',       null,          true, 1);
alter table public.profiles disable trigger profiles_set_updated_at;
update public.profiles set updated_at = '2026-01-01';
alter table public.profiles enable trigger profiles_set_updated_at;
SQL
set +e # 여기부터는 실패를 세면서 끝까지 돌린다

scenario() {
  db="t$((passed + failed))_$RANDOM"
  admin -c "create database $db template base owner app_owner"
  echo "# $1"
}
is() {
  if [ "$2" = "$3" ]; then passed=$((passed + 1)); echo "  ok   $1"
  else failed=$((failed + 1)); printf '  FAIL %s\n    expected: %s\n    actual:   %s\n' "$1" "$3" "$2"; fi
}
has() {
  if grep -qF -- "$3" <<<"$2"; then passed=$((passed + 1)); echo "  ok   $1"
  else failed=$((failed + 1)); printf '  FAIL %s\n    missing: %s\n    output:\n%s\n' "$1" "$3" "$2"; fi
}
hasnt() {
  if grep -qF -- "$3" <<<"$2"; then failed=$((failed + 1)); printf '  FAIL %s\n    unexpected: %s\n' "$1" "$3"
  else passed=$((passed + 1)); echo "  ok   $1"; fi
}
status() { if "$@" >/dev/null; then echo 0; else echo "$?"; fi; }
snapshot() {
  q "select md5(coalesce(string_agg(r::text, '|' order by r.id), '')) from public.rig_items r"
  q "select md5(string_agg(c::text, '|' order by c.id)) from public.catalog_items c"
  q "select md5(string_agg(p::text, '|' order by p.id)) from public.profiles p"
}
rig() {
  q "select concat_ws(',', ci.kind || '/' || ci.slug, coalesce(r.note, '-'), r.is_primary, r.position)
     from public.rig_items r join public.profiles p on p.id = r.user_id join public.catalog_items ci on ci.id = r.catalog_item_id
     where p.username = '$1' order by 1"
}
cc=(-v source=harness/claudecode -v target=harness/claude-code)

scenario '후보 찾기'
before="$(snapshot)"
out="$(find_dups)"
has '표기만 다른 이름' "$out" 'harness/claudecode|ClaudeCode|harness/claude-code|Claude Code|이름 같음|1.00|2|2|1'
has '종류가 다른 같은 이름' "$out" 'harness/cursor|Cursor|editor/cursor|Cursor|이름 같음, URL 같음, 종류 다름|1.00|0|1|0'
has '비슷한 이름' "$out" 'mcp/playwright|Playwright|mcp/playwright-mcp|Playwright MCP|이름 비슷함'
has 'URL이 같은 항목' "$out" 'terminal/ghostty-terminal-app|Ghostty Terminal App|terminal/ghostty|Ghostty|URL 같음'
hasnt '관계없는 항목은 나오지 않음' "$out" 'warp'
out="$(find_dups -v threshold=0.95)"
has '기준을 높여도 같은 이름은 나옴' "$out" 'harness/claudecode|'
hasnt '기준을 높이면 비슷한 이름이 빠짐' "$out" 'mcp/playwright|'
is '아무것도 바뀌지 않음' "$(snapshot)" "$before"

scenario '미리 보기(기본)'
before="$(snapshot)"
out="$(merge "${cc[@]}")"
has '미리 보기라고 알림' "$out" '미리 보기입니다'
has '옮길 사용자' "$out" 'user1'
has '합칠 사용자' "$out" 'user2'
has '합치기 전의 주력과 순서' "$(merge "${cc[@]}" -At)" '|from source||from source|t|f|t|1|4|1'
hasnt '주력 표시가 남으면 알리지 않음' "$out" '주력 표시가 사라집니다'
is '아무것도 바뀌지 않음' "$(snapshot)" "$before"
for value in off 0 '' maybe; do
  merge "${cc[@]}" -v "apply=$value" >/dev/null || true
  is "apply='$value'도 바꾸지 않음" "$(snapshot)" "$before"
done

scenario '합치기'
kept_id="$(q "select r.id from public.rig_items r join public.profiles p on p.id = r.user_id where p.username = 'user1'")"
out="$(merge "${cc[@]}" -v apply=on)"
has '적용했다고 알림' "$out" '적용했습니다'
is '원본 항목이 사라짐' "$(q "select count(*) from public.catalog_items where slug = 'claudecode'")" 0
is '대상 항목은 그대로' "$(q "select name || ' ' || url from public.catalog_items where slug = 'claude-code'")" 'Claude Code https://claude.com/claude-code'
is '원본만 쓰던 사용자는 값을 유지한 채 옮겨짐' "$(rig user1)" 'harness/claude-code,source only,t,3'
is '옮긴 행의 id 유지' "$(q "select r.id from public.rig_items r join public.profiles p on p.id = r.user_id where p.username = 'user1'")" "$kept_id"
is '둘 다 쓰던 사용자는 한 행으로 합쳐짐' "$(rig user2)" 'harness/claude-code,from source,t,1'
is '대상만 쓰던 사용자는 그대로' "$(rig user3)" 'harness/claude-code,target only,f,0'
is '프로필의 최근 업데이트 시각은 그대로' "$(q "select count(*) from public.profiles where updated_at <> '2026-01-01'")" 0
q "select add_rig('user1', 'editor/zed', null, false, 0)"
is '트리거가 다시 켜져 있음' "$(q "select count(*) from public.profiles where updated_at <> '2026-01-01'")" 1
is '같은 명령을 다시 돌리면 실패' "$(status merge "${cc[@]}" -v apply=on)" 3

scenario '노트가 서로 다를 때'
q "update public.rig_items r set note = 'from target' from public.profiles p, public.catalog_items ci
   where p.id = r.user_id and ci.id = r.catalog_item_id and p.username = 'user2' and ci.slug = 'claude-code'"
before="$(snapshot)"
has '미리 보기가 알려 줌' "$(merge "${cc[@]}")" 'keep_note'
is '고르지 않으면 적용하지 않음' "$(status merge "${cc[@]}" -v apply=on)" 3
is '적용하지 않으면 바뀌지 않음' "$(snapshot)" "$before"
is 'keep_note 값이 잘못되면 실패' "$(status merge "${cc[@]}" -v apply=on -v keep_note=both)" 3
copy="$db"
db="${copy}_target"; admin -c "create database $db template $copy owner app_owner"
merge "${cc[@]}" -v apply=on -v keep_note=target >/dev/null
is 'keep_note=target' "$(rig user2)" 'harness/claude-code,from target,t,1'
db="${copy}_source"; admin -c "create database $db template $copy owner app_owner"
merge "${cc[@]}" -v apply=on -v keep_note=source >/dev/null
is 'keep_note=source' "$(rig user2)" 'harness/claude-code,from source,t,1'

scenario '중간에 실패할 때'
q "create function public.fail() returns trigger language plpgsql as 'begin raise exception ''fail''; end'"
q 'create trigger fail before delete on public.catalog_items for each row execute function public.fail()'
before="$(snapshot)"
is '원본을 지우지 못하면 실패' "$(status merge "${cc[@]}" -v apply=on)" 3
is '앞에서 옮긴 것도 되돌아감' "$(snapshot)" "$before"
is '트리거도 켜진 상태로 남음' "$(q "select tgenabled from pg_trigger where tgname = 'rig_items_touch_profile'")" O

scenario '종류가 다른 항목'
out="$(merge -v source=editor/cursor -v target=harness/cursor -v apply=on)"
has '종류가 다르다고 알림' "$out" '종류가 다릅니다'
has '주력 표시가 사라지는 사용자 수를 알림' "$out" '사용자 1명은 source에 있던 주력 표시가 사라집니다'
is '주력 표시는 넘기지 않음' "$(rig user4)" $'editor/zed,untouched,f,0\nharness/cursor,-,f,1'

scenario '항목의 URL'
has '미리 보기가 URL을 채운다고 알림' "$(merge -v source=skill/nolink -v target=skill/no-link)" 'source의 URL을 넣습니다'
merge -v source=skill/nolink -v target=skill/no-link -v apply=on >/dev/null
is '대상에 URL이 없으면 원본 것을 채움' "$(q "select url from public.catalog_items where slug = 'no-link'")" 'https://example.com/no-link'
out="$(merge -v source=skill/unsafelink -v target=skill/unsafe-link)"
has 'http(s)가 아닌 URL의 미리 보기' "$out" '미리 보기입니다'
hasnt 'http(s)가 아닌 URL은 채운다고 알리지 않음' "$out" 'source의 URL을 넣습니다'
merge -v source=skill/unsafelink -v target=skill/unsafe-link -v apply=on >/dev/null
is 'http(s)가 아닌 URL은 넘기지 않음' "$(q "select coalesce(url, '-') from public.catalog_items where slug = 'unsafe-link'")" '-'

scenario '잘못된 입력'
before="$(snapshot)"
is '없는 원본' "$(status merge -v source=harness/nope -v target=harness/claude-code -v apply=on)" 3
is '없는 대상' "$(status merge -v source=harness/claudecode -v target=nope -v apply=on)" 3
is '같은 항목' "$(status merge -v source=harness/cursor -v target=harness/cursor -v apply=on)" 3
is '인자 없음' "$(status merge -v apply=on)" 3
q 'create table public.favorites (catalog_item_id uuid references public.catalog_items (id) on delete cascade)'
is '모르는 테이블이 카탈로그를 참조하면 실패' "$(status merge "${cc[@]}" -v apply=on)" 3
is '아무것도 바뀌지 않음' "$(snapshot)" "$before"

echo
echo "통과 $passed, 실패 $failed"
[ "$failed" -eq 0 ]
