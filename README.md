# mongo-postgres

Copia una base de MongoDB a Postgres **aplanando los documentos a columnas**, sin
configuracion por coleccion ni listas de campos escritas a mano. Descubre solo las
colecciones, los campos y sus tipos, y sincroniza de forma incremental.

Mongo se toca **unicamente en lectura**. Basta un usuario con rol `read`.

## Requisitos

Docker. Nada mas — `mongosh`, `mongoexport` y `psql` corren en contenedores
efimeros, no hace falta instalarlos.

## Arranque

```sh
cp .env.example .env    # pon tu MONGO_URI
./run.sh
```

Levanta Postgres, sincroniza todo y deja las tablas listas.

## Uso

| comando | que hace |
|---|---|
| `./run.sh` | sincroniza todas las colecciones |
| `./run.sh promovidos` | solo una coleccion |
| `./run.sh --prune` | ademas borra las colecciones que ya no existen en Mongo |
| `docker compose up -d` | solo levantar la base |
| `docker compose down` | apagar (los datos se conservan) |
| `docker compose down -v` | apagar y **borrar** los datos |

Conectarse:

```sh
docker compose exec db psql -U postgres -d territorial
```

O con cualquier cliente grafico: `localhost:55432`, base `territorial`,
usuario `postgres`, contrasena `postgres`.

## Como quedan los datos

Dos capas:

**`mongo_raw.docs`** — el documento completo, sin tocar, en `jsonb`. Una sola tabla
para todas las colecciones, distinguidas por la columna `coll`. Es la fuente de
verdad; nada se pierde en la traduccion.

**Tablas planas** (`MATERIALIZED VIEW` en `public`) — generadas desde la anterior.
Una por coleccion, mas una por cada array.

```
promovidos.datosPersona.curp   ->  promovidos.datospersona_curp
personas.versiones_persona[]   ->  personas__versiones_persona
```

Los objetos anidados se aplanan con `_`. Los arrays se vuelven tablas hijas con
`_parent_id` e `_idx`:

```sql
select p.nombre, v.curp
from personas p
join personas__versiones_persona v on v._parent_id = p._id;
```

Los nombres van en minusculas para no tener que entrecomillarlos en cada query.
Los tipos se infieren del BSON: las fechas salen `timestamptz`, los booleanos
`boolean`, los `ObjectId` `text`. Si un campo tiene tipos distintos entre
documentos, la columna sale `text` en vez de fallar.

Un campo que no exista en cierto documento queda `NULL`. Un campo nuevo en Mongo
aparece solo en la siguiente corrida.

## Que pasa cuando cambian los datos

| cambio en Mongo | que hace el script | avisa |
|---|---|---|
| documento nuevo | se inserta | columna `DOCS` |
| documento modificado | se sobrescribe completo por `_id` | columna `DOCS` |
| documento borrado | se elimina de Postgres | columna `BORRADOS` |
| campo nuevo | se agrega la columna | — |
| campo eliminado | la columna desaparece | — |
| coleccion nueva | se sincroniza sola | aparece en la tabla |
| coleccion borrada | **no borra nada**, solo avisa | `AVISO:` al final |

Las modificaciones **sobrescriben, no versionan**. No se guarda historico: la
version anterior del documento se pierde.

## Modos de sincronizacion

Se elige solo, por coleccion, segun tenga o no un campo de fecha de actualizacion
(`updatedAt`, `updated_at`, `fechaActualizacion`, `modifiedAt`, …):

**Incremental** — trae solo lo modificado desde la ultima corrida. La marca de agua
se guarda en `mongo_raw._checkpoint` y sale del dato mismo (`max(updatedAt)`), no del
reloj, para que un documento escrito durante la exportacion no se pierda.

Para detectar borrados, cada corrida trae aparte la lista de `_id` vigentes
(~12 bytes por documento) y purga de Postgres lo que ya no exista.

**Completa** — vacia y recarga. Se usa cuando la coleccion no tiene campo de fecha.

Para forzar una recarga completa de una coleccion:

```sql
delete from mongo_raw._checkpoint where coll = 'usuarios';
```

## Duplicados

Imposibles por construccion: `mongo_raw.docs` tiene PK `(coll, _id)` y todas las
tablas planas tienen indice `UNIQUE`. Reprocesar el mismo documento lo sobrescribe.
El script se puede correr las veces que sea, el resultado es el mismo.

Los duplicados **del origen** si pasan tal cual: dos documentos distintos en Mongo
para la misma persona llegan como dos renglones. Eso se resuelve en la app, no aqui.

## Archivos

```
docker-compose.yml   la base de datos
run.sh               el transporte: saca de Mongo, mete a Postgres
flatten.sql          el generador de tablas; vive dentro de Postgres
test.sh              valida el aplanado con documentos sinteticos
.env                 credenciales (no se versiona)
.env.example         plantilla
```

## Pruebas

```sh
./test.sh
```

Mete documentos sinteticos directo a Postgres (coleccion `zztest`, **nunca toca
Mongo**), reconstruye y valida con `assert`: objetos anidados, arrays de objetos y
de escalares, campos faltantes, conflictos de tipo, actualizacion de un documento
existente, campo nuevo, y la salvaguarda del `prune`. Se limpia solo al terminar.

Corre esto despues de cualquier cambio a `flatten.sql`.

`run.sh` no conoce ni un solo nombre de campo. Todo el aplanado ocurre en
`flatten.sql`, que Postgres reinstala en cada corrida — editarlo basta para que el
cambio aplique, no hay migraciones.

## Limitaciones

**Sin historico.** Solo el estado actual.

**Los borrados dependen de la reconciliacion por `_id`.** Si el `mongoexport` de esa
lista falla o vuelve vacio, el script reporta `skip` y **no** purga, a proposito: un
corte de red no debe borrar una coleccion entera.

**Colecciones desaparecidas quedan congeladas** hasta que corras `--prune`. Es
deliberado — una coleccion puede faltar del listado por permisos, no por un `drop`.

**El `_` de LIKE no va escapado** (bug conocido, sin arreglar). `rebuild()` y
`drop_coll()` buscan las tablas de una coleccion asi:

```sql
matviewname like coll || '\_\_%'
```

Los `\_\_` del final si estan escapados, pero los guiones bajos *dentro* de `coll`
no. En LIKE, `_` es comodin de un caracter, asi que para `usuario_estatuses` el
patron queda:

```
usuario_estatuses\_\_%
       ↑ comodin, no un guion bajo literal
```

Eso tambien haria match con `usuarioXestatuses__loquesea`. Si existieran dos
colecciones cuyos nombres difieren solo donde una tiene `_`, reconstruir una
**borraria las tablas hijas de la otra**. Con los nombres actuales no se dispara.

Arreglo cuando estorbe: `replace(coll, '_', '\_')` antes de concatenar, en los tres
sitios donde aparece el patron (`rebuild`, `drop_coll`, y el conteo en `run.sh`).

**Cada corrida regenera las tablas planas completas**, no solo lo que cambio. Con
miles de renglones es instantaneo. Si un dia son millones y se siente, el cambio es
convertir las vistas materializadas en tablas reales con upsert, contenido en
`mongo_raw.rebuild_level`.
