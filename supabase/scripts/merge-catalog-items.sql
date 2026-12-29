-- 카탈로그 항목 source를 target에 합친다. 사용법은 README.md에 있다.
--
--   -v source=<kind>/<slug>   합쳐져 사라질 항목
--   -v target=<kind>/<slug>   남을 항목
--   -v keep_note=target|source  한 사용자의 두 항목에 서로 다른 노트가 있을 때 남길 쪽
--   -v apply=on               실제로 바꾼다. 없으면 미리 보기만 한다

\set ON_ERROR_STOP on
\set QUIET on
\pset pager off
\if :{?source}
\else
  \set source ''
\endif
\if :{?target}
\else
  \set target ''
\endif
\if :{?keep_note}
\else
  \set keep_note ''
\endif
\if :{?apply}
\else
  \set apply off
\endif

begin;
set local lock_timeout = '5s';

\if :apply
  -- 계획을 세운 뒤 커밋할 때까지 rig와 카탈로그가 바뀌지 않게 한다. 읽기는 막지 않는다.
  lock table public.catalog_items, public.rig_items in share row exclusive mode;
\endif

create temp table merge_pair on commit drop as
select arg.role, arg.ref, ci.*
from (values ('source', :'source'), ('target', :'target')) as arg (role, ref)
left join public.catalog_items ci on ci.kind || '/' || ci.slug = arg.ref;

create temp table merge_option on commit drop as
select nullif(:'keep_note', '') as keep_note;

do $$
declare
  missing text;
begin
  select string_agg(format('%s=%L', role, ref), ', ' order by role) into missing
  from pg_temp.merge_pair where id is null;
  if missing is not null then
    raise exception '카탈로그에 없는 항목입니다: %', missing
      using hint = '-v source=<kind>/<slug> -v target=<kind>/<slug> 형식으로 줍니다.';
  end if;
  if (select count(distinct id) from pg_temp.merge_pair) <> 2 then
    raise exception 'source와 target이 같은 항목입니다.';
  end if;
  if (select keep_note not in ('source', 'target') from pg_temp.merge_option) then
    raise exception 'keep_note에는 source나 target만 쓸 수 있습니다.';
  end if;
  -- 원본을 지우면 참조하는 행도 cascade로 지워진다. 여기서 옮기지 않는 테이블이 있으면 멈춘다.
  if exists (
    select 1 from pg_catalog.pg_constraint
    where contype = 'f' and confrelid = 'public.catalog_items'::regclass
      and conrelid <> 'public.rig_items'::regclass
  ) then
    raise exception 'rig_items 말고도 catalog_items를 참조하는 테이블이 있습니다. 이 스크립트에 옮기는 단계를 먼저 추가하세요.';
  end if;
end;
$$;

-- source를 쓰는 사용자마다 한 행. target_rig_id가 있으면 두 항목을 모두 가진 사용자다.
create temp table merge_plan on commit drop as
select
  p.username,
  s.id as source_rig_id,
  t.id as target_rig_id,
  s.note as source_note,
  t.note as target_note,
  s.note <> '' and t.note <> '' and s.note <> t.note as note_conflict,
  case when s.note <> '' and t.note <> '' and s.note <> t.note
       then case o.keep_note when 'source' then s.note when 'target' then t.note end
       else coalesce(nullif(t.note, ''), nullif(s.note, '')) end as note,
  s.is_primary as source_primary,
  t.is_primary as target_primary,
  s.position as source_position,
  t.position as target_position,
  -- 주력 표시는 종류 안에서 고른 값이라 종류가 다르면 넘기지 않는다
  (source.kind = target.kind and s.is_primary) or coalesce(t.is_primary, false) as is_primary,
  least(s.position, t.position) as position
from pg_temp.merge_pair source
join pg_temp.merge_pair target on source.role = 'source' and target.role = 'target'
cross join pg_temp.merge_option o
join public.rig_items s on s.catalog_item_id = source.id
join public.profiles p on p.id = s.user_id
left join public.rig_items t on t.user_id = s.user_id and t.catalog_item_id = target.id;

update pg_temp.merge_plan set note_conflict = coalesce(note_conflict, false);

\echo
\echo '== 항목 (source는 사라지고 target이 남는다)'
select pair.role, pair.ref, pair.name, pair.url,
       case when pair.created_by is null then '시드' else '사용자 등록' end as "등록",
       cu.user_count as "사용자"
from pg_temp.merge_pair pair join public.catalog_usage cu on cu.id = pair.id
order by pair.role;

select exists (select 1 from pg_temp.merge_plan where note_conflict) as has_conflict,
       (select count(distinct kind) > 1 from pg_temp.merge_pair) as other_kind,
       (select keep_note is null from pg_temp.merge_option) as no_keep_note,
       -- http(s)만 넘긴다 (lib/url.ts의 safeHttpUrl과 같은 조건)
       (select coalesce(target.url, '') = '' and coalesce(source.url ~* '^https?://', false)
        from pg_temp.merge_pair source, pg_temp.merge_pair target
        where source.role = 'source' and target.role = 'target') as fill_url,
       lost.n > 0 as has_lost_primary,
       format('주의: 사용자 %s명은 source에 있던 주력 표시가 사라집니다.', lost.n) as lost_primary_message
from (select count(*) as n from pg_temp.merge_plan where source_primary and not is_primary) as lost
\gset

\if :other_kind
  \echo '주의: 두 항목의 종류가 다릅니다. 옮긴 rig 항목은 target의 종류에 보입니다.'
  \echo
\endif

\if :has_lost_primary
  \echo :lost_primary_message
  \echo
\endif

\if :fill_url
  \echo 'target에 URL이 없어 source의 URL을 넣습니다.'
  \echo
\endif

\echo '== rig (target_rig_id가 있으면 두 항목을 모두 가진 사용자이고, 한 행으로 합친다)'
select username, source_rig_id, target_rig_id, source_note, target_note,
       case when note_conflict and note is null then '(정해야 함)' else note end as "남을 노트",
       source_primary, target_primary, is_primary as "남을 주력",
       source_position, target_position, position as "남을 순서"
from pg_temp.merge_plan
order by target_rig_id is null, username;

\if :has_conflict
\if :no_keep_note
  \echo '서로 다른 노트가 있습니다. 적용하려면 -v keep_note=target 또는 -v keep_note=source로 남길 쪽을 고르세요.'
  \echo
\endif
\endif

\if :apply
  do $$
  begin
    if exists (select 1 from pg_temp.merge_plan where note_conflict and note is null) then
      raise exception '서로 다른 노트가 있어 적용하지 않았습니다.';
    end if;
  end;
  $$;

  -- 사용자가 고친 것이 아니므로 프로필의 "최근 업데이트" 순서를 바꾸지 않는다.
  alter table public.rig_items disable trigger rig_items_touch_profile;

  update public.rig_items r
  set note = plan.note, is_primary = plan.is_primary, position = plan.position
  from pg_temp.merge_plan plan
  where r.id = plan.target_rig_id;

  delete from public.rig_items r
  using pg_temp.merge_plan plan
  where r.id = plan.source_rig_id and plan.target_rig_id is not null;

  update public.rig_items r
  set catalog_item_id = target.id, is_primary = plan.is_primary
  from pg_temp.merge_plan plan, pg_temp.merge_pair target
  where r.id = plan.source_rig_id and plan.target_rig_id is null and target.role = 'target';

  alter table public.rig_items enable trigger rig_items_touch_profile;

  \if :fill_url
    update public.catalog_items ci
    set url = source.url
    from pg_temp.merge_pair source, pg_temp.merge_pair target
    where source.role = 'source' and target.role = 'target' and ci.id = target.id;
  \endif

  do $$
  declare
    source_id uuid := (select id from pg_temp.merge_pair where role = 'source');
  begin
    if exists (select 1 from public.rig_items where catalog_item_id = source_id) then
      raise exception 'source를 참조하는 rig 항목이 남아 있어 되돌립니다.';
    end if;
    delete from public.catalog_items where id = source_id;
    if not found then
      raise exception 'source 항목을 지우지 못해 되돌립니다.';
    end if;
  end;
  $$;

  \echo '== 적용 뒤 target'
  select cu.kind || '/' || cu.slug as ref, cu.name, cu.url, cu.user_count as "사용자"
  from public.catalog_usage cu join pg_temp.merge_pair target on target.role = 'target' and target.id = cu.id;

  commit;
  \echo '적용했습니다.'
\else
  rollback;
  \echo '미리 보기입니다. 바뀐 것은 없습니다. 적용하려면 같은 명령에 -v apply=on을 붙이세요.'
\endif
