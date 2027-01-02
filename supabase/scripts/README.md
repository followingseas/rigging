# 카탈로그 중복 정리

같은 도구가 다른 이름으로 등록됐을 때(`Claude Code` / `ClaudeCode`) 찾아서 합치는 운영자용 스크립트입니다. 마이그레이션이 아니므로 자동으로 실행되지 않습니다.

| 파일 | 하는 일 |
|---|---|
| `find-duplicate-catalog-items.sql` | 중복 후보를 보여 줍니다. 읽기만 합니다 |
| `merge-catalog-items.sql` | 고른 두 항목을 합칩니다. 기본은 미리 보기입니다 |
| `test.sh` | 임시 PostgreSQL 컨테이너에서 두 스크립트를 시험합니다 |

## 준비

- psql 11 이상이 필요합니다. `\if` 같은 psql 명령을 쓰므로 Supabase Dashboard의 SQL Editor에서는 돌릴 수 없습니다.
- 접속은 `profiles`, `catalog_items`, `rig_items` 테이블을 소유한 역할로 합니다. Supabase에서 마이그레이션을 적용한 기본 역할은 `postgres`입니다.
- 접속 정보는 Supabase Dashboard의 **Connect**에서 확인합니다. Direct connection은 기본이 IPv6이므로, IPv4 네트워크에서는 Session pooler를 씁니다.
- 접속 정보는 [libpq 환경 변수](https://www.postgresql.org/docs/current/libpq-envars.html)(`PGHOST`, `PGPORT`, `PGUSER`, `PGDATABASE`)와 [`~/.pgpass`](https://www.postgresql.org/docs/current/libpq-pgpass.html)로 넘깁니다. 비밀번호를 명령줄이나 저장소 안의 파일에 적지 않습니다.

## 1. 후보 찾기

```bash
psql -X -f supabase/scripts/find-duplicate-catalog-items.sql
```

이름이 같거나(대소문자, 공백, 기호 무시), URL이 같거나, 이름이 비슷한 쌍이 나옵니다. 종류(`kind`)가 달라도 찾습니다. 비슷한 이름의 기준은 `-v threshold=0.5`처럼 바꿀 수 있습니다(0~1, 기본 0.6).

`target`에는 사용자가 많은 쪽이 놓이지만 제안일 뿐입니다. 서로 다른 도구도 후보로 나올 수 있으니, 합칠지와 어느 쪽을 남길지는 직접 정합니다.

## 2. 미리 보기

`source`는 사라질 항목, `target`은 남을 항목입니다. 후보 목록의 `source`, `target` 값(`<kind>/<slug>`)을 그대로 씁니다.

```bash
psql -X -v source='harness/claudecode' -v target='harness/claude-code' \
  -f supabase/scripts/merge-catalog-items.sql
```

두 항목과, 영향을 받는 사용자마다 어떤 값이 남는지가 나옵니다. 데이터는 바뀌지 않습니다.

## 3. 적용

같은 명령에 `-v apply=on`을 붙입니다.

```bash
psql -X -v source='harness/claudecode' -v target='harness/claude-code' -v apply=on \
  -f supabase/scripts/merge-catalog-items.sql
```

모든 변경은 한 transaction 안에서 하고, 중간에 실패하면 전부 되돌립니다. 커밋한 뒤에는 되돌리는 명령이 없으므로, 출력을 저장소 밖에 보관해 둡니다. 출력에는 합치기 전의 노트, 주력 표시, 순서가 들어 있습니다.

## 값을 합치는 규칙

| 값 | 규칙 |
|---|---|
| `source`만 쓰던 사용자의 rig 항목 | 노트와 순서를 유지한 채 `target`으로 옮깁니다 |
| 두 항목을 모두 쓰던 사용자의 rig 항목 | `target` 쪽 한 행만 남기고 아래 규칙으로 값을 합칩니다 |
| 노트 | 한쪽에만 있으면 그 노트를 남깁니다. 서로 다르면 `-v keep_note=target` 또는 `-v keep_note=source`로 고르기 전까지 적용하지 않습니다 |
| 주력 표시 | 한쪽이라도 주력이면 주력입니다. 두 항목의 종류가 다르면 `source`의 표시는 넘기지 않고, 표시가 사라지는 사용자 수를 알려 줍니다 |
| 순서 | 앞선 쪽을 따릅니다 |
| 항목의 이름, slug, 등록자 | `target`의 것을 남깁니다 |
| 항목의 URL | `target`의 것을 남깁니다. 비어 있으면 `source`의 http(s) URL을 넣습니다 |
| 프로필의 최근 업데이트 시각 | 바꾸지 않습니다 |

`keep_note`는 그 실행에서 노트가 서로 다른 사용자 모두에게 적용됩니다.

## 알아 둘 것

- 합친 뒤 `source`의 카탈로그 페이지 주소는 404가 됩니다.
- 같은 이름으로 다시 등록하는 것은 막지 않습니다.
- 적용하는 동안 `catalog_items`와 `rig_items`에 쓰는 요청은 기다립니다. 다른 transaction 때문에 5초 안에 잠그지 못하면 아무것도 바꾸지 않고 끝납니다.
- `rig_items` 말고 `catalog_items`를 참조하는 테이블이 생기면 스크립트가 멈춥니다. 그 테이블의 참조를 옮기는 단계를 먼저 추가합니다.

## 테스트

Docker가 필요합니다. 운영 데이터베이스에는 접속하지 않습니다.

```bash
bash supabase/scripts/test.sh
```
