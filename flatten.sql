-- Aplanado automatico de Mongo -> Postgres. Idempotente: se puede correr N veces.
-- Los documentos crudos viven en mongo_raw.docs; las tablas planas son
-- MATERIALIZED VIEWs generadas a partir de las rutas encontradas en los datos.

create schema if not exists mongo_raw;

create table if not exists mongo_raw.docs (
  coll      text not null,
  _id       text not null,
  doc       jsonb not null,
  synced_at timestamptz not null default now(),
  primary key (coll, _id)
);

create table if not exists mongo_raw._checkpoint (
  coll     text primary key,
  ts_field text,
  last_ts  timestamptz,
  last_run timestamptz not null default now(),
  n_docs   bigint
);

create unlogged table if not exists mongo_raw._stg (doc jsonb);

-- ---------------------------------------------------------------- primitivas

-- Extended JSON: {"$oid":..}, {"$date":..} son hojas, no objetos a recorrer.
create or replace function mongo_raw.is_ext(v jsonb) returns boolean
language sql immutable parallel safe as $fn$
  select jsonb_typeof(v) = 'object'
     and exists (select 1 from jsonb_object_keys(v) k)
     and not exists (select 1 from jsonb_object_keys(v) k where left(k, 1) <> '$')
$fn$;

create or replace function mongo_raw.iso(t timestamptz) returns text
language sql immutable parallel safe as $fn$
  select to_char(t at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')
$fn$;

-- Valor escalar como texto, desenvolviendo Extended JSON.
create or replace function mongo_raw.val(v jsonb) returns text
language sql immutable parallel safe as $fn$
  select case
    when v is null or jsonb_typeof(v) = 'null' then null
    when jsonb_typeof(v) in ('string', 'number', 'boolean') then v #>> '{}'
    when mongo_raw.is_ext(v) then
      case
        when v ? '$date' and jsonb_typeof(v -> '$date') = 'object'
          then mongo_raw.iso(to_timestamp(((v #>> '{$date,$numberLong}')::bigint) / 1000.0))
        else coalesce(v ->> '$oid', v ->> '$date', v ->> '$numberLong', v ->> '$numberInt',
                      v ->> '$numberDouble', v ->> '$numberDecimal', v ->> '$symbol',
                      v ->> '$code', v #>> '{$binary,base64}', v::text)
      end
    else v::text
  end
$fn$;

-- Tipo Postgres que le corresponde a un valor BSON.
create or replace function mongo_raw.pgcast(v jsonb) returns text
language sql immutable parallel safe as $fn$
  select case
    when v is null or jsonb_typeof(v) = 'null' then null
    when jsonb_typeof(v) = 'boolean' then 'boolean'
    when jsonb_typeof(v) = 'number' then
      case when (v #>> '{}') ~ '^-?[0-9]+$' then 'bigint' else 'double precision' end
    when jsonb_typeof(v) = 'object' then
      case when v ? '$date'        then 'timestamptz'
           when v ? '$numberLong'
             or v ? '$numberInt'   then 'bigint'
           when v ? '$numberDouble' then 'double precision'
           when v ? '$numberDecimal' then 'numeric'
           else 'text' end
    else 'text'
  end
$fn$;

-- Nombre de columna a partir de una ruta: {datosPersona,curp} -> datospersona_curp
-- Ruta vacia = el valor es el documento mismo (elemento escalar de array) -> "value".
create or replace function mongo_raw.ident(p text[]) returns text
language sql immutable parallel safe as $fn$
  select coalesce(nullif(
    left(regexp_replace(lower(array_to_string(p, '_')), '[^a-z0-9_]+', '_', 'g'), 60),
  ''), 'value')
$fn$;

-- Recorre un documento y devuelve una fila por hoja o por array.
create or replace function mongo_raw.walk(doc jsonb, prefix text[] default '{}')
returns table(path text[], kind text, v jsonb)
language plpgsql immutable parallel safe as $fn$
declare k text; e jsonb;
begin
  -- El documento no es un objeto: pasa con los elementos de un array. El valor ES
  -- el documento, asi que la ruta va vacia -> "doc #> '{}'" lo devuelve entero,
  -- e ident() la nombra "value". Un elemento que a su vez es array se reporta como
  -- tal para que genere su propia tabla nieta (arrays dentro de arrays).
  if doc is not null and jsonb_typeof(doc) = 'array' then
    return query select prefix, 'array'::text, doc;
    return;
  end if;
  if doc is null or jsonb_typeof(doc) <> 'object' or mongo_raw.is_ext(doc) then
    return query select prefix, 'scalar'::text, doc;
    return;
  end if;
  for k, e in select key, value from jsonb_each(doc) loop
    if jsonb_typeof(e) = 'array' then
      return query select prefix || k, 'array'::text, e;
    elsif jsonb_typeof(e) = 'object' and not mongo_raw.is_ext(e) then
      return query select * from mongo_raw.walk(e, prefix || k);
    else
      return query select prefix || k, 'scalar'::text, e;
    end if;
  end loop;
end $fn$;

-- ------------------------------------------------------------- generador DDL

-- Construye una matview para un "nivel": la coleccion (raiz) o un array (hija).
-- src_sql debe entregar columnas (_rid text, _parent_id text, _idx int, doc jsonb).
-- Firma vieja de 3 argumentos: "create or replace" no la reemplaza cuando cambian
-- los parametros, la sobrecarga y la llamada queda ambigua. Hay que tirarla.
drop function if exists mongo_raw.rebuild_level(text, text, boolean);

-- depth: tope de anidamiento. Al pasarlo, los arrays dejan de generar tablas y se
-- guardan como texto JSON. Evita que un documento patologico genere tablas sin fin
-- (el SQL de cada nivel embebe el del anterior, asi que crece rapido).
create or replace function mongo_raw.rebuild_level(target text, src_sql text,
                                                   is_root boolean, depth int default 0)
returns void language plpgsql as $fn$
declare
  r      record;
  cols   text := '';
  seen   text[] := '{}';
  a_path text[] := '{}';   -- rutas de arrays (codificadas con chr(1))
  a_name text[] := '{}';   -- nombre de la tabla hija correspondiente
  nm     text;
  i      int;
  a      text[];
  child  text;
  psel   text;
begin
  target := left(target, 63);
  -- columnas que pone el generador; un campo de Mongo con ese nombre se renombra
  seen := case when is_root then array['_id'] else array['_rid','_parent_id','_idx'] end;

  for r in execute format($q$
      select w.path as path,
             bool_or(w.kind = 'array') as is_arr,
             case
               when count(distinct t.t) filter (where t.t is not null) <= 1
                 then coalesce(max(t.t) filter (where t.t is not null), 'text')
               when bool_and(t.t in ('bigint','double precision','numeric'))
                    filter (where t.t is not null)
                 then 'numeric'
               else 'text'
             end as typ
      from (%s) s,
           lateral mongo_raw.walk(s.doc) w,
           lateral (select mongo_raw.pgcast(w.v) as t) t
      group by w.path
      order by (w.path = array['_id']) desc, array_length(w.path, 1), w.path
    $q$, src_sql)
  loop
    continue when is_root and r.path = array['_id'];   -- ya sale como _id via _rid
    nm := mongo_raw.ident(r.path);
    i := 1;
    while nm = any(seen) loop
      i := i + 1;
      nm := left(mongo_raw.ident(r.path), 57) || '_' || i;
    end loop;
    seen := seen || nm;

    if r.is_arr and depth < 8 then
      a_path := a_path || array_to_string(r.path, chr(1));
      a_name := a_name || nm;
    else
      cols := cols || format(', mongo_raw.val(s.doc #> %L::text[])::%s as %I',
                             r.path, r.typ, nm);
    end if;
  end loop;

  if is_root then
    psel := 's._rid as _id' || cols;
  else
    psel := 's._rid, s._parent_id, s._idx' || cols;
  end if;

  execute format('drop materialized view if exists public.%I cascade', target);
  execute format('create materialized view public.%I as select %s from (%s) s',
                 target, psel, src_sql);

  if is_root then
    execute format('create unique index on public.%I (_id)', target);
  else
    execute format('create unique index on public.%I (_rid)', target);
    execute format('create index on public.%I (_parent_id)', target);
  end if;

  -- cada array se vuelve tabla hija: _parent_id + _idx + campos del elemento
  for i in 1 .. coalesce(array_length(a_path, 1), 0) loop
    a := string_to_array(a_path[i], chr(1));
    child := format($q$
      select p._rid || '#' || (e.ord - 1)::text as _rid,
             p._rid                             as _parent_id,
             (e.ord - 1)::int                   as _idx,
             e.value                            as doc
      from (%s) p,
           lateral jsonb_array_elements(
             case when p.doc #> %L::text[] is null                        then '[]'::jsonb
                  when jsonb_typeof(p.doc #> %L::text[]) = 'null'         then '[]'::jsonb
                  when jsonb_typeof(p.doc #> %L::text[]) = 'array'        then p.doc #> %L::text[]
                  else jsonb_build_array(p.doc #> %L::text[]) end
           ) with ordinality e(value, ord)
    $q$, src_sql, a, a, a, a, a);
    perform mongo_raw.rebuild_level(target || '__' || a_name[i], child, false, depth + 1);
  end loop;
end $fn$;

create or replace function mongo_raw.rebuild(coll text) returns void
language plpgsql as $fn$
declare v text;
begin
  for v in
    select matviewname from pg_matviews
    where schemaname = 'public'
      and (matviewname = coll or matviewname like coll || '\_\_%')
  loop
    execute format('drop materialized view if exists public.%I cascade', v);
  end loop;

  perform mongo_raw.rebuild_level(
    coll,
    format('select mongo_raw.val(d.doc -> ''_id'') as _rid, null::text as _parent_id,
                   null::int as _idx, d.doc as doc
            from mongo_raw.docs d where d.coll = %L', coll),
    true);
end $fn$;

create or replace function mongo_raw.rebuild_all() returns void
language plpgsql as $fn$
declare c text;
begin
  for c in select distinct coll from mongo_raw.docs order by 1 loop
    perform mongo_raw.rebuild(c);
  end loop;
end $fn$;

-- ------------------------------------------------------------------- carga

-- Borra de docs lo que ya no exista en Mongo. _stg debe traer los _id vigentes.
-- Devuelve documentos purgados, o -1 si no purgo por venir el export vacio.
create or replace function mongo_raw.prune(p_coll text) returns bigint
language plpgsql as $fn$
declare n bigint;
begin
  -- salvaguarda: un export vacio por fallo de red borraria la coleccion entera
  if not exists (select 1 from mongo_raw._stg) then
    return -1;
  end if;

  delete from mongo_raw.docs d
  where d.coll = p_coll
    and not exists (select 1 from mongo_raw._stg s
                    where mongo_raw.val(s.doc -> '_id') = d._id);
  get diagnostics n = row_count;
  return n;
end $fn$;

-- Elimina por completo una coleccion de Postgres: documentos, checkpoint y tablas.
create or replace function mongo_raw.drop_coll(p_coll text) returns bigint
language plpgsql as $fn$
declare n bigint; v text;
begin
  delete from mongo_raw.docs where coll = p_coll;
  get diagnostics n = row_count;
  delete from mongo_raw._checkpoint where coll = p_coll;

  for v in
    select matviewname from pg_matviews
    where schemaname = 'public'
      and (matviewname = p_coll or matviewname like p_coll || '\_\_%')
  loop
    execute format('drop materialized view if exists public.%I cascade', v);
  end loop;
  return n;
end $fn$;

-- Vuelca _stg en docs y actualiza el checkpoint. Devuelve documentos cargados.
create or replace function mongo_raw.merge(p_coll text, p_ts text) returns bigint
language plpgsql as $fn$
declare n bigint; mx timestamptz;
begin
  insert into mongo_raw.docs (coll, _id, doc, synced_at)
  select distinct on (mongo_raw.val(s.doc -> '_id'))
         p_coll, mongo_raw.val(s.doc -> '_id'), s.doc, now()
  from mongo_raw._stg s
  where mongo_raw.val(s.doc -> '_id') is not null
  on conflict (coll, _id) do update
     set doc = excluded.doc, synced_at = now();
  get diagnostics n = row_count;

  if p_ts is not null and p_ts <> '' then
    execute format(
      'select max((mongo_raw.val(doc -> %L))::timestamptz) from mongo_raw.docs where coll = %L',
      p_ts, p_coll) into mx;
  end if;

  insert into mongo_raw._checkpoint (coll, ts_field, last_ts, last_run, n_docs)
  values (p_coll, nullif(p_ts, ''), mx, now(),
          (select count(*) from mongo_raw.docs where coll = p_coll))
  on conflict (coll) do update
     set ts_field = excluded.ts_field,
         last_ts  = greatest(mongo_raw._checkpoint.last_ts, excluded.last_ts),
         last_run = excluded.last_run,
         n_docs   = excluded.n_docs;

  return n;
end $fn$;
