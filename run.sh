#!/usr/bin/env bash
# Mongo -> Postgres aplanado. Automatico: descubre colecciones y campos solo.
# Mongo se toca UNICAMENTE en lectura. El checkpoint vive en Postgres.
set -euo pipefail
cd "$(dirname "$0")"
[ -f .env ] && . ./.env

: "${MONGO_URI:?falta MONGO_URI (ponlo en .env)}"
PG_DB=${PG_DB:-territorial}
PG_PASS=${PG_PASS:-postgres}
PG_PORT=${PG_PORT:-55432}

ONLY=""      # opcional: correr una sola coleccion
PRUNE=0      # --prune: borrar tambien las colecciones que ya no existen en Mongo
for a in "$@"; do
  case "$a" in --prune) PRUNE=1 ;; *) ONLY="$a" ;; esac
done

mo() { docker run --rm -i mongo:7 "$@"; }
pg() { docker compose exec -T -e PGOPTIONS='-c client_min_messages=warning' db \
         psql -v ON_ERROR_STOP=1 -qtAX -U postgres -d "$PG_DB" "$@"; }

docker compose up -d --wait
pg < flatten.sql >/dev/null
echo "esquema listo"

# --- colecciones + su campo de fecha de actualizacion (si lo tienen) --------
mo mongosh "$MONGO_URI" --quiet --eval '
const cands = ["updatedAt","updated_at","fechaActualizacion","fecha_actualizacion",
               "modifiedAt","lastModified","updated","fecha_modificacion"];
db.getCollectionNames().sort().forEach(function (c) {
  let f = "";
  for (const k of cands) {
    if (db.getCollection(c).findOne({[k]: {$type: "date"}}, {_id: 1})) { f = k; break; }
  }
  print(c + "\t" + f);
});' > .collections.tsv

# --- por coleccion: exportar, cargar, aplanar -------------------------------
printf '\n%-26s %-12s %-9s %8s %8s %s\n' COLECCION MODO CAMPO DOCS BORRADOS TABLAS
printf -- '------------------------------------------------------------------------------------\n'

# fd 3: docker -i se comeria el archivo si leyeramos de stdin
while IFS=$'\t' read -r COLL TSF <&3; do
  [ -n "${COLL:-}" ] || continue
  [ -z "$ONLY" ] || [ "$ONLY" = "$COLL" ] || continue

  CP=""
  [ -n "${TSF:-}" ] && CP=$(pg -c \
    "select mongo_raw.iso(last_ts) from mongo_raw._checkpoint
     where coll = '$COLL' and ts_field = '$TSF' and last_ts is not null")

  DEL=0
  BEFORE=$(pg -c "select count(*) from mongo_raw.docs where coll = '$COLL'")
  if [ -n "$CP" ]; then
    QUERY="{\"$TSF\":{\"\$gte\":{\"\$date\":\"$CP\"}}}"
    MODE=incremental
    # El filtro por fecha no puede ver borrados: se traen solo los _id vigentes
    # (~12 bytes/doc) y se purga de Postgres lo que Mongo ya no tenga.
    pg -c 'truncate mongo_raw._stg' >/dev/null
    mo mongoexport --uri="$MONGO_URI" --collection="$COLL" --fields _id \
        --type=json --jsonFormat=relaxed --quiet 2>/dev/null \
      | pg -c "\copy mongo_raw._stg(doc) from stdin with (format csv, delimiter E'\x1f', quote E'\x1e')" \
        >/dev/null
    DEL=$(pg -c "select mongo_raw.prune('$COLL')")
    [ "$DEL" = "-1" ] && DEL="skip"   # export vacio: no se purgo nada a proposito
  else
    QUERY='{}'
    MODE=completa
    # vaciar y recargar: los documentos eliminados en Mongo simplemente no vuelven
    pg -c "delete from mongo_raw.docs where coll = '$COLL'" >/dev/null
  fi

  pg -c 'truncate mongo_raw._stg' >/dev/null
  mo mongoexport --uri="$MONGO_URI" --collection="$COLL" --query="$QUERY" \
      --type=json --jsonFormat=relaxed --quiet 2>/dev/null \
    | pg -c "\copy mongo_raw._stg(doc) from stdin with (format csv, delimiter E'\x1f', quote E'\x1e')" \
      >/dev/null

  N=$(pg -c "select mongo_raw.merge('$COLL', '${TSF:-}')")
  pg -c "select mongo_raw.rebuild('$COLL')" >/dev/null
  T=$(pg -c "select count(*) from pg_matviews
             where schemaname='public' and (matviewname='$COLL' or matviewname like '$COLL\_\_%')")

  # en recarga completa el borrado neto solo se conoce al final: antes vs despues
  if [ "$MODE" = completa ]; then
    AFTER=$(pg -c "select count(*) from mongo_raw.docs where coll = '$COLL'")
    DEL=$(( BEFORE > AFTER ? BEFORE - AFTER : 0 ))
  fi

  printf '%-26s %-12s %-9s %8s %8s %s\n' "$COLL" "$MODE" "${TSF:--}" "$N" "$DEL" "$T"
done 3< .collections.tsv

printf -- '------------------------------------------------------------------------------------\n'

# --- colecciones que ya no existen en Mongo pero siguen en Postgres --------
LIVE=$(cut -f1 .collections.tsv | grep -v '^$' | sed "s/.*/'&'/" | paste -sd, -)
ORPH=$(pg -c "select coalesce(string_agg(c, ' '), '') from (
                 select distinct coll as c from mongo_raw.docs
                 union
                 select split_part(matviewname, '__', 1) from pg_matviews
                 where schemaname = 'public'
               ) x where c not in (${LIVE:-''})")
if [ -n "$ORPH" ]; then
  if [ "$PRUNE" = 1 ]; then
    for c in $ORPH; do
      echo "purgada: $c ($(pg -c "select mongo_raw.drop_coll('$c')") docs)"
    done
  else
    echo "AVISO: ya no existen en Mongo pero siguen en Postgres:"
    echo "  $ORPH"
    echo "  para reflejar el borrado:  ./run.sh --prune"
  fi
fi

pg -c "select 'total: ' || count(*) || ' docs, ' ||
       (select count(*) from pg_matviews where schemaname='public') || ' tablas planas'
       from mongo_raw.docs"
echo "psql postgresql://postgres:${PG_PASS}@localhost:${PG_PORT}/${PG_DB}"
