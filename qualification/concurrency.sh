#!/usr/bin/env bash
set -euo pipefail
export PGPASSWORD="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"
PG=(psql -h 127.0.0.1 -U postgres -d postgres -X -v ON_ERROR_STOP=1 -At)
REV="$("${PG[@]}" -c "select revision from public.hbnf_tag_authority_state where id=1")"
DATE="2026-09-20"
("${PG[@]}" -c "set role anon; select public.hbnf_finalize_round_tags_v3(date '$DATE','skins','[{\"player_key\":\"alice\",\"player_name\":\"Alice\",\"tag_number\":6,\"status\":\"confirmed\"}]'::jsonb,'[]'::jsonb,'30000000-0000-4000-8000-000000000001',0,$REV); reset role" > /tmp/w1-concurrent-skins.out) &
PID_A=$!
("${PG[@]}" -c "set role anon; select public.hbnf_finalize_round_tags_v3(date '$DATE','glow','[{\"player_key\":\"alice\",\"player_name\":\"Alice\",\"tag_number\":7,\"status\":\"confirmed\"}]'::jsonb,'[]'::jsonb,'30000000-0000-4000-8000-000000000002',0,$REV); reset role" > /tmp/w1-concurrent-glow.out) &
PID_B=$!
wait "$PID_A"
wait "$PID_B"
cat /tmp/w1-concurrent-skins.out /tmp/w1-concurrent-glow.out
SAVED=$(cat /tmp/w1-concurrent-skins.out /tmp/w1-concurrent-glow.out | grep -o '"status": "saved"' | wc -l | tr -d ' ')
CONFLICT=$(cat /tmp/w1-concurrent-skins.out /tmp/w1-concurrent-glow.out | grep -o '"status": "conflict"' | wc -l | tr -d ' ')
test "$SAVED" = 1
test "$CONFLICT" = 1
"${PG[@]}" -c "do \$\$ begin if (select count(*) from public.hbnf_round_tag_finalizations where round_date=date '$DATE')<>1 then raise exception 'concurrent event finalization was not serialized'; end if; end \$\$;"
echo "PASS: concurrent same-date Skins/Glow finalizations produced one saved transaction and one stale-revision conflict."
