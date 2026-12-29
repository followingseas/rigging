-- 카탈로그에서 중복으로 보이는 항목 쌍을 찾는다. 읽기만 한다. 사용법은 README.md에 있다.
--
-- 다음 가운데 하나라도 맞으면 후보로 보여 준다.
--   이름 같음    대소문자, 공백, 기호를 뺀 이름이 같다 (ClaudeCode / Claude Code)
--   URL 같음     scheme, www, 끝의 /를 뺀 URL이 같다
--   이름 비슷함  두 글자씩 자른 조각이 겹치는 비율(Dice 계수)이 threshold 이상이다
-- target에는 사용자가 많은 쪽, 같으면 시드 항목, 그다음 먼저 등록된 쪽을 놓는다. 제안일 뿐이다.

\set ON_ERROR_STOP on
\set QUIET on
\pset pager off
\if :{?threshold}
\else
  \set threshold 0.6
\endif

begin transaction read only;

with item as (
  select
    ci.id, ci.kind, ci.name, ci.kind || '/' || ci.slug as ref, cu.user_count,
    row_number() over (order by cu.user_count desc, ci.created_by is null desc, ci.created_at, ci.id) as rank,
    -- 앱이 slug에 남기는 글자(lib/slug.ts)와 같은 범위만 비교한다
    regexp_replace(lower(ci.name), '[^a-z0-9가-힣]', '', 'g') as name_key,
    -- 후보를 놓치지 않도록 경로의 대소문자도 구분하지 않는다
    nullif(regexp_replace(lower(ci.url), '^https?://(www\.)?|/+$', '', 'g'), '') as url_key
  from public.catalog_items ci
  join public.catalog_usage cu on cu.id = ci.id
),
gram as (
  select distinct id, rank, substr(name_key, i, 2) as gram
  from item, generate_series(1, length(name_key) - 1) as i
),
gram_count as (
  select id, count(*) as n from gram group by id
),
shared as (
  select t.id as target_id, s.id as source_id, count(*) as n
  from gram t join gram s on s.gram = t.gram and s.rank > t.rank
  group by t.id, s.id
),
pair as (
  select
    s.id as source_id, s.ref as source, s.name as source_name, s.user_count as source_users,
    t.id as target_id, t.ref as target, t.name as target_name, t.user_count as target_users,
    s.kind <> t.kind as other_kind,
    s.name_key <> '' and s.name_key = t.name_key as same_name,
    coalesce(s.url_key = t.url_key, false) as same_url,
    case when s.name_key <> '' and s.name_key = t.name_key then 1
         else coalesce(2.0 * shared.n / (sc.n + tc.n), 0) end as similarity
  from item t
  join item s on s.rank > t.rank
  left join shared on shared.target_id = t.id and shared.source_id = s.id
  left join gram_count sc on sc.id = s.id
  left join gram_count tc on tc.id = t.id
)
select
  source, source_name, target, target_name,
  concat_ws(', ',
    case when same_name then '이름 같음' when similarity >= :threshold then '이름 비슷함' end,
    case when same_url then 'URL 같음' end,
    case when other_kind then '종류 다름' end) as "이유",
  round(similarity, 2) as "유사도",
  source_users as "source 사용자",
  target_users as "target 사용자",
  (select count(*)
   from public.rig_items a join public.rig_items b on b.user_id = a.user_id
   where a.catalog_item_id = source_id and b.catalog_item_id = target_id) as "둘 다 사용"
from pair
where same_name or same_url or similarity >= :threshold
order by same_name desc, same_url desc, similarity desc, target, source;

rollback;
