#!/usr/bin/env bash
# Valida el aplanado de flatten.sql con documentos sinteticos.
# NO toca Mongo: inserta directo en mongo_raw.docs y limpia al terminar.
# Usa la coleccion 'zztest', que no existe en Mongo.
set -euo pipefail
cd "$(dirname "$0")"
[ -f .env ] && . ./.env
PG_DB=${PG_DB:-territorial}

docker compose up -d --wait >/dev/null
docker compose exec -T db psql -v ON_ERROR_STOP=1 -qX -U postgres -d "$PG_DB" <<'SQL'
\set QUIET on
set client_min_messages = warning;
begin;

-- limpieza defensiva por si una corrida anterior murio a la mitad
do $x$ begin perform mongo_raw.drop_coll('zztest'); end $x$;

-- Documentos tal como los entrega mongoexport --jsonFormat=relaxed.
-- doc1 completo, doc2 con campos faltantes y tipo distinto, doc3 casi vacio.
insert into mongo_raw.docs (coll, _id, doc) values
('zztest', '000000000000000000000001', '{
   "_id": {"$oid": "000000000000000000000001"},
   "nombre": "uno",
   "anidado": {"a": 1, "b": "equis"},
   "lista": [{"k": "p"}, {"k": "q"}],
   "escalares": ["m", "n"],
   "fecha": {"$date": "2026-01-01T00:00:00Z"},
   "mixto": 5,
   "flag": true
 }'::jsonb),
('zztest', '000000000000000000000002', '{
   "_id": {"$oid": "000000000000000000000002"},
   "nombre": "dos",
   "anidado": {"a": 2},
   "lista": [],
   "mixto": "soy texto",
   "flag": false
 }'::jsonb),
('zztest', '000000000000000000000003', '{
   "_id": {"$oid": "000000000000000000000003"},
   "nombre": "tres"
 }'::jsonb);

do $x$ begin perform mongo_raw.rebuild('zztest'); end $x$;

do $t$
declare n bigint; t text; v text;
begin
  ---------------------------------------------------------------- estructura
  execute 'select count(*) from zztest' into n;
  assert n = 3, 'zztest deberia tener 3 renglones, tiene ' || n;

  -- el _id de Mongo se desenvuelve del $oid, no queda como objeto
  execute 'select _id from zztest order by nombre limit 1' into v;
  assert v = '000000000000000000000002', '_id mal desenvuelto: ' || coalesce(v,'NULL');

  ------------------------------------------------------------------- anidado
  -- objeto anidado -> columnas con _
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zztest' and a.attname = 'anidado_a';
  assert t = 'bigint', 'anidado_a deberia ser bigint, es ' || coalesce(t,'inexistente');

  execute 'select anidado_b from zztest where nombre = $1' into v using 'uno';
  assert v = 'equis', 'anidado_b de doc1 deberia ser equis, es ' || coalesce(v,'NULL');

  -- campo ausente en el documento -> NULL, no error
  execute 'select anidado_b from zztest where nombre = $1' into v using 'dos';
  assert v is null, 'anidado_b de doc2 deberia ser NULL (no existe), es ' || coalesce(v,'?');

  execute 'select count(*) from zztest where anidado_a is null' into n;
  assert n = 1, 'solo doc3 deberia tener anidado_a NULL, hay ' || n;

  --------------------------------------------------------------------- tipos
  -- fecha BSON -> timestamptz de verdad
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zztest' and a.attname = 'fecha';
  assert t = 'timestamp with time zone', 'fecha deberia ser timestamptz, es ' || coalesce(t,'inexistente');

  execute 'select (fecha = $1::timestamptz)::text from zztest where nombre = $2'
    into v using '2026-01-01T00:00:00Z', 'uno';
  assert v = 'true', 'la fecha no se convirtio bien';

  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zztest' and a.attname = 'flag';
  assert t = 'boolean', 'flag deberia ser boolean, es ' || coalesce(t,'inexistente');

  -- CONFLICTO: mixto es numero en doc1 y string en doc2 -> debe caer a text
  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zztest' and a.attname = 'mixto';
  assert t = 'text', 'mixto tiene tipos mezclados, deberia caer a text; es ' || coalesce(t,'inexistente');

  -------------------------------------------------------------- tablas hijas
  -- array de objetos -> tabla hija, un renglon por elemento
  execute 'select count(*) from zztest__lista' into n;
  assert n = 2, 'zztest__lista deberia tener 2 renglones (solo doc1), tiene ' || n;

  -- el array vacio de doc2 y el ausente de doc3 no deben generar renglones fantasma
  execute 'select count(*) from zztest__lista where _parent_id <> $1' into n
    using '000000000000000000000001';
  assert n = 0, 'hay renglones hijos de documentos sin array: ' || n;

  execute 'select k from zztest__lista where _idx = 1' into v;
  assert v = 'q', 'el orden del array no se respeto; _idx=1 deberia ser q, es ' || coalesce(v,'NULL');

  -- array de escalares -> columna "value"
  execute 'select count(*) from zztest__escalares' into n;
  assert n = 2, 'zztest__escalares deberia tener 2 renglones, tiene ' || n;

  execute 'select value from zztest__escalares where _idx = 0' into v;
  assert v = 'm', 'array de escalares mal expuesto: ' || coalesce(v,'NULL');

  -- el array NO debe aparecer tambien como columna del padre
  select count(*) into n
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zztest' and a.attname in ('lista', 'escalares');
  assert n = 0, 'los arrays no deben ser columnas del padre, hay ' || n;

  ---------------------------------------------------------------- duplicados
  execute 'select count(*) from (select _id from zztest group by 1 having count(*) > 1) x' into n;
  assert n = 0, 'hay _id duplicados en zztest: ' || n;

  raise info 'estructura, tipos, anidado, arrays y duplicados: OK';
end $t$;

------------------------------------------------------------------ MODIFICACION
-- Simula que en Mongo cambiaron doc1: otro nombre, otro valor, y un campo nuevo.
truncate mongo_raw._stg;
insert into mongo_raw._stg (doc) values ('{
  "_id": {"$oid": "000000000000000000000001"},
  "nombre": "uno-modificado",
  "anidado": {"a": 99, "b": "equis"},
  "lista": [{"k": "p"}],
  "escalares": ["m", "n"],
  "fecha": {"$date": "2026-01-01T00:00:00Z"},
  "mixto": 5,
  "flag": true,
  "campo_nuevo": "aparecio"
}'::jsonb);

do $x$ begin perform mongo_raw.merge('zztest', ''); end $x$;
do $x$ begin perform mongo_raw.rebuild('zztest'); end $x$;

do $t$
declare n bigint; v text;
begin
  -- sobrescribe, no agrega
  execute 'select count(*) from zztest' into n;
  assert n = 3, 'una modificacion no debe crear renglones; hay ' || n;

  execute 'select nombre from zztest where _id = $1' into v using '000000000000000000000001';
  assert v = 'uno-modificado', 'el documento no se actualizo, dice ' || coalesce(v,'NULL');

  execute 'select anidado_a::text from zztest where _id = $1' into v using '000000000000000000000001';
  assert v = '99', 'el valor anidado no se actualizo, dice ' || coalesce(v,'NULL');

  -- campo nuevo -> columna nueva, sin intervencion
  execute 'select campo_nuevo from zztest where _id = $1' into v using '000000000000000000000001';
  assert v = 'aparecio', 'un campo nuevo deberia generar su columna; dice ' || coalesce(v,'NULL');

  -- los demas documentos no lo tienen -> NULL
  execute 'select count(*) from zztest where campo_nuevo is null' into n;
  assert n = 2, 'los otros 2 documentos deberian tener campo_nuevo NULL, hay ' || n;

  -- el array encogio de 2 a 1: la tabla hija debe reflejarlo
  execute 'select count(*) from zztest__lista' into n;
  assert n = 1, 'zztest__lista deberia tener 1 renglon tras la modificacion, tiene ' || n;

  raise info 'modificacion, campo nuevo y encogimiento de array: OK';
end $t$;

--------------------------------------------------------------------- BORRADOS
do $t$
declare n bigint; r bigint;
begin
  -- salvaguarda: export vacio NO debe purgar nada
  truncate mongo_raw._stg;
  select mongo_raw.prune('zztest') into r;
  assert r = -1, 'con _stg vacio prune deberia devolver -1, devolvio ' || r;

  execute 'select count(*) from mongo_raw.docs where coll = $1' into n using 'zztest';
  assert n = 3, 'un export vacio no debe borrar nada; quedan ' || n;

  -- purga real: solo doc1 sigue vivo en Mongo -> deben irse 2
  insert into mongo_raw._stg (doc)
  values ('{"_id": {"$oid": "000000000000000000000001"}}'::jsonb);
  select mongo_raw.prune('zztest') into r;
  assert r = 2, 'prune deberia borrar 2 documentos, borro ' || r;

  execute 'select count(*) from mongo_raw.docs where coll = $1' into n using 'zztest';
  assert n = 1, 'deberia quedar 1 documento, quedan ' || n;

  raise info 'salvaguarda de export vacio y purga por _id: OK';
end $t$;

------------------------------------------------------------ DOCUMENTOS HOSTILES
-- Anidado profundo, arrays dentro de arrays, nombres que chocan al normalizarse,
-- tipos BSON exoticos y estructuras patologicas.
do $x$ begin perform mongo_raw.drop_coll('zzraro'); end $x$;

insert into mongo_raw.docs (coll, _id, doc) values
('zzraro', 'a1', '{
   "_id": {"$oid": "a1"},
   "n1": {"n2": {"n3": {"n4": "profundo"}}},
   "matriz": [[1, 2], [3, 4]],
   "arbol": [{"hijos": [{"nombre": "nieto1"}, {"nombre": "nieto2"}]}]
 }'::jsonb),
('zzraro', 'a2', '{
   "_id": {"$oid": "a2"},
   "campo con espacios": "espacios",
   "anioñ": "acento",
   "UPPER": "mayus",
   "upper": "minus",
   "a": {"b": "anidado"},
   "a_b": "plano",
   "vacio": {},
   "nulo": null,
   "_parent_id": "colision-reservada"
 }'::jsonb),
('zzraro', 'a3', '{
   "_id": {"$oid": "a3"},
   "decimal": {"$numberDecimal": "123.456"},
   "binario": {"$binary": {"base64": "aGVsbG8=", "subType": "00"}},
   "regex": {"$regularExpression": {"pattern": "^a.*", "options": "i"}},
   "ts": {"$timestamp": {"t": 1700000000, "i": 1}},
   "minkey": {"$minKey": 1},
   "fecha_vieja": {"$date": {"$numberLong": "-2208988800000"}}
 }'::jsonb);

-- dos campos que solo difieren despues del caracter 60: chocan al truncarse
insert into mongo_raw.docs (coll, _id, doc) values
('zzraro', 'a4', jsonb_build_object('_id', jsonb_build_object('$oid', 'a4'),
   repeat('x', 60) || '_uno', 'valor-uno',
   repeat('x', 60) || '_dos', 'valor-dos'));

-- 12 niveles de arrays anidados: debe frenar en el tope, no generar tablas sin fin
do $x$
declare j jsonb := '[7]'::jsonb;
begin
  for i in 1..12 loop j := jsonb_build_array(j); end loop;
  insert into mongo_raw.docs (coll, _id, doc)
  values ('zzraro', 'a5', jsonb_build_object('_id', jsonb_build_object('$oid','a5'), 'hondo', j));
end $x$;

do $x$ begin perform mongo_raw.rebuild('zzraro'); end $x$;

do $t$
declare n bigint; t text; v text;
begin
  ------------------------------------------------------- anidado profundo
  execute 'select n1_n2_n3_n4 from zzraro where _id = $1' into v using 'a1';
  assert v = 'profundo', '4 niveles de objetos deberian aplanarse; dice ' || coalesce(v,'NULL');

  ------------------------------------------------- nietas: array en array de objetos
  execute 'select count(*) from zzraro__arbol__hijos' into n;
  assert n = 2, 'la tabla nieta deberia tener 2 renglones, tiene ' || n;

  execute 'select h.nombre from zzraro__arbol__hijos h
           join zzraro__arbol a on a._rid = h._parent_id where h._idx = 1' into v;
  assert v = 'nieto2', 'la nieta no quedo ligada a su padre; dice ' || coalesce(v,'NULL');

  ------------------------------------------------------- arrays dentro de arrays
  execute 'select count(*) from zzraro__matriz__value' into n;
  assert n = 4, 'matriz [[1,2],[3,4]] deberia dar 4 escalares, dio ' || n;

  execute 'select v.value::text from zzraro__matriz m
           join zzraro__matriz__value v on v._parent_id = m._rid
           where m._idx = 1 and v._idx = 0' into v;
  assert v = '3', 'los indices de la matriz no corresponden; [1][0] dice ' || coalesce(v,'NULL');

  select format_type(a.atttypid, a.atttypmod) into t
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zzraro__matriz__value' and a.attname = 'value';
  assert t = 'bigint', 'los numeros del array interno deberian ser bigint, son ' || coalesce(t,'?');

  ----------------------------------------------------------- nombres conflictivos
  execute 'select campo_con_espacios from zzraro where _id = $1' into v using 'a2';
  assert v = 'espacios', 'los espacios en el nombre deberian volverse _; dice ' || coalesce(v,'NULL');

  execute 'select anio_ from zzraro where _id = $1' into v using 'a2';
  assert v = 'acento', 'el acento deberia sanearse a _; dice ' || coalesce(v,'NULL');

  -- "UPPER" y "upper" chocan al pasar a minusculas: los dos valores deben sobrevivir
  execute 'select (array[upper, upper_2] @> array[$1, $2])::text from zzraro where _id = $3'
    into v using 'mayus', 'minus', 'a2';
  assert v = 'true', 'la colision de mayusculas perdio un valor';

  -- la ruta {a,b} y el campo "a_b" producen el mismo nombre: tambien deben sobrevivir
  execute 'select (array[a_b, a_b_2] @> array[$1, $2])::text from zzraro where _id = $3'
    into v using 'plano', 'anidado', 'a2';
  assert v = 'true', 'la colision de ruta contra campo plano perdio un valor';

  -- un objeto vacio no tiene hojas: no genera columna
  select count(*) into n
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zzraro' and a.attname = 'vacio';
  assert n = 0, 'un objeto vacio no deberia generar columna';

  execute 'select nulo from zzraro where _id = $1' into v using 'a2';
  assert v is null, 'un null de Mongo deberia quedar NULL';

  -- en la raiz no hay columna _parent_id, asi que el campo homonimo pasa tal cual
  execute 'select _parent_id from zzraro where _id = $1' into v using 'a2';
  assert v = 'colision-reservada', '_parent_id en la raiz deberia conservarse';

  --------------------------------------------------------------- tipos exoticos
  execute 'select decimal::text from zzraro where _id = $1' into v using 'a3';
  assert v = '123.456', '$numberDecimal mal convertido: ' || coalesce(v,'NULL');

  execute 'select binario from zzraro where _id = $1' into v using 'a3';
  assert v = 'aGVsbG8=', '$binary deberia quedar en base64; dice ' || coalesce(v,'NULL');

  -- fecha anterior a 1970: llega como {"$date":{"$numberLong":...}}
  execute 'select mongo_raw.iso(fecha_vieja) from zzraro where _id = $1' into v using 'a3';
  assert v like '1900-01-01%', 'fecha pre-1970 mal convertida: ' || coalesce(v,'NULL');

  -- tipos sin equivalente en Postgres: se guardan como JSON, sin perder nada
  execute 'select (regex::jsonb ->  $1 ->> $2) from zzraro where _id = $3'
    into v using '$regularExpression', 'pattern', 'a3';
  assert v = '^a.*', 'un tipo BSON raro deberia conservarse como JSON; dice ' || coalesce(v,'NULL');

  ------------------------------------------------------------- nombres larguisimos
  select count(*) into n
  from pg_attribute a join pg_class c on c.oid = a.attrelid
  where c.relname = 'zzraro' and a.attnum > 0 and length(a.attname) > 63;
  assert n = 0, 'hay columnas que pasan el limite de 63 de Postgres: ' || n;

  execute format('select (array[%I, %I] @> array[$1, $2])::text from zzraro where _id = $3',
                 repeat('x', 60), repeat('x', 57) || '_2')
    into v using 'valor-uno', 'valor-dos', 'a4';
  assert v = 'true', 'dos nombres largos que chocan al truncarse perdieron un valor';

  ---------------------------------------------------------- tope de profundidad
  select count(*) into n from pg_matviews
  where schemaname = 'public' and matviewname like 'zzraro\_\_hondo%';
  assert n = 8, '12 niveles de arrays deberian frenar en 8 tablas, generaron ' || n;

  -- al llegar al tope no se pierde nada: lo que falta queda como JSON
  execute 'select value from zzraro__hondo__value__value__value__value__value__value__value'
    into v;
  assert v = '[[[[[7]]]]]', 'en el tope deberia conservarse el JSON restante; dice ' || coalesce(v,'NULL');

  raise info 'anidado profundo, arrays en arrays, nombres raros y tipos exoticos: OK';
end $t$;

-- limpieza
truncate mongo_raw._stg;
do $x$ begin perform mongo_raw.drop_coll('zztest'); end $x$;
do $x$ begin perform mongo_raw.drop_coll('zzraro'); end $x$;

do $t$
declare n bigint;
begin
  select count(*) into n from pg_matviews where schemaname = 'public' and matviewname like 'zz%';
  assert n = 0, 'drop_coll dejo tablas huerfanas: ' || n;
  raise info 'limpieza: OK';
end $t$;

commit;
SQL

# --- transporte: el pipe real mongoexport -> \copy con cadenas hostiles ------
# Lo de arriba inserta directo en Postgres y se salta el COPY. Aqui se usa el
# MISMO comando que run.sh, alimentado con JSON como el que emite mongoexport.
pg() { docker compose exec -T -e PGOPTIONS='-c client_min_messages=warning' db \
         psql -v ON_ERROR_STOP=1 -qtAX -U postgres -d "$PG_DB" "$@"; }

TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
cat > "$TMP" <<'JSONL'
{"_id":{"$oid":"t1"},"txt":"comilla \" barra \\ salto \n tab \t enie ñ"}
{"_id":{"$oid":"t2"},"txt":"emoji 🚀 acentos áéíóú, coma y \"comillas\" al inicio"}
{"_id":{"$oid":"t3"},"txt":"control \u001f y \u001e que son los delimitadores del COPY"}
JSONL

pg -c "select mongo_raw.drop_coll('zzcopy')" >/dev/null
pg -c 'truncate mongo_raw._stg' >/dev/null
pg -c "\copy mongo_raw._stg(doc) from stdin with (format csv, delimiter E'\x1f', quote E'\x1e')" \
   < "$TMP" >/dev/null
pg -c "select mongo_raw.merge('zzcopy', '')" >/dev/null
pg -c "select mongo_raw.rebuild('zzcopy')" >/dev/null

pg <<'SQL'
set client_min_messages = warning;
do $t$
declare n bigint; v text;
begin
  execute 'select count(*) from zzcopy' into n;
  assert n = 3, 'el COPY deberia haber cargado 3 renglones, cargo ' || n;

  execute 'select txt from zzcopy where _id = $1' into v using 't1';
  assert v = 'comilla " barra \ salto ' || chr(10) || ' tab ' || chr(9) || ' enie ñ',
    'el COPY corrompio los escapes: ' || coalesce(v, 'NULL');

  execute 'select txt from zzcopy where _id = $1' into v using 't2';
  assert v = 'emoji 🚀 acentos áéíóú, coma y "comillas" al inicio',
    'el COPY corrompio UTF-8 o las comillas: ' || coalesce(v, 'NULL');

  --  y  son justo el delimitador y la comilla del COPY. Llegan
  -- escapados desde Mongo, asi que deben sobrevivir como caracteres reales.
  execute 'select txt from zzcopy where _id = $1' into v using 't3';
  assert v = 'control ' || chr(31) || ' y ' || chr(30) || ' que son los delimitadores del COPY',
    'el COPY se rompio con sus propios delimitadores: ' || coalesce(v, 'NULL');

  raise info 'transporte mongoexport -> COPY con cadenas hostiles: OK';
end $t$;
do $x$ begin perform mongo_raw.drop_coll('zzcopy'); end $x$;
SQL

echo "todas las pruebas pasaron"
