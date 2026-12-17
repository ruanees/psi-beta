#!/usr/bin/env bash
# Prova que o banco do Senda roda num Postgres comum, sem o Supabase (o
# caminho para o Neon, pelo Hyperdrive do Cloudflare): cria um banco vazio,
# aplica back/postgres/base.sql, todas as migrations em ordem e roda as
# mesmas provas pgTAP da CI.
#
#   scripts/provar-postgres.sh            usa o Postgres local (psql sem argumentos)
#   PGHOST=... PGUSER=... scripts/provar-postgres.sh   outro servidor
#
# Precisa de psql, pg_prove e das extensões pgtap, btree_gist, pg_trgm e unaccent.
set -euo pipefail

raiz="$(cd "$(dirname "$0")/.." && pwd)"
banco="${BANCO_PROVA:-senda_prova_$$}"
psql_base=(psql -v ON_ERROR_STOP=1 -X -q)

limpar() { "${psql_base[@]}" -d postgres -c "drop database if exists $banco with (force)" >/dev/null 2>&1 || true; }
trap limpar EXIT

"${psql_base[@]}" -d postgres -c "create database $banco"
"${psql_base[@]}" -d "$banco" -f "$raiz/back/postgres/base.sql"
for m in "$raiz"/back/supabase/migrations/*.sql; do
  echo "migration: $(basename "$m")"
  "${psql_base[@]}" -d "$banco" -1 -f "$m"
done
# No Supabase o pgTAP é instalado por outro papel e escapa do "revoke execute" padrão
# da migration auditoria_banco; aqui quem instala é o mesmo dono, então libera à mão.
"${psql_base[@]}" -d "$banco" -c 'create extension if not exists pgtap with schema extensions' \
  -c 'grant execute on all functions in schema extensions to anon, authenticated, service_role'
pg_prove -d "$banco" "$raiz"/back/supabase/tests/*.sql
