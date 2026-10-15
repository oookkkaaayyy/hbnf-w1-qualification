#!/usr/bin/env bash
set -euo pipefail

export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"
PG=(psql -h 127.0.0.1 -U postgres -d postgres -X -v ON_ERROR_STOP=1 -At)
REV="$("${PG[@]}" -c 'select revision from public.hbnf_tag_authority_state where id=1')"
[[ "$REV" =~ ^[0-9]+$ ]]

sql_a="begin; select public.hbnf_finalize_round_tags_v2(date '2026-01-05','[{\"player_key\":\"alice\",\"player_name\":\"Alice\",\"tag_number\":31,\"status\":\"confirmed\"}]'::jsonb,'[]'::jsonb,'20000000-0000-4000-8000-000000000001',0,$REV); select pg_sleep(2); commit;"
sql_b="select public.hbnf_finalize_round_tags_v2(date '2026-01-05','[{\"player_key\":\"alice\",\"player_name\":\"Alice\",\"tag_number\":32,\"status\":\"confirmed\"}]'::jsonb,'[]'::jsonb,'20000000-0000-4000-8000-000000000002',0,$REV);"

"${PG[@]}" -c "set statement_timeout='60s'; $sql_a" > /tmp/w1-concurrent-a.out &
pid_a=$!
trap 'kill "$pid_a" 2>/dev/null || true; wait "$pid_a" 2>/dev/null || true' EXIT
sleep 0.25
"${PG[@]}" -c "set statement_timeout='60s'; $sql_b" > /tmp/w1-concurrent-b.out
wait "$pid_a"
trap - EXIT

grep -Eq '"status": ?"saved"' /tmp/w1-concurrent-a.out
grep -Eq '"status": ?"conflict"' /tmp/w1-concurrent-b.out

"${PG[@]}" -c "do \$\$ begin
  if (select revision from public.hbnf_tag_authority_state where id=1) <> $((REV+1)) then raise exception 'concurrent requests did not commit exactly once'; end if;
  if (select revision from public.hbnf_round_tag_finalizations where round_date=date '2026-01-05') <> 1 then raise exception 'concurrent duplicate round revision'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 31 then raise exception 'conflicting writer overwrote winner'; end if;
end \$\$;"

echo "PASS: two simultaneous finalizers using revision $REV serialized; exactly one saved and the stale concurrent write conflicted."
