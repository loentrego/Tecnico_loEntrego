-- =====================================================================
--  LoEntrego · Migración 2: sin zonas fijas; despacho del día por localidad o UPZ
--  · Nueva tabla territorios (localidades, UPZ, comunas y sectores) que se llena con db/territorios.sql.
--  · Comercios: area_id, localidad_id y upz_id en vez de zona_id.
--  · Pedidos: entran sin repartidores (los asigna el admin) y guardan la localidad y UPZ del destino.
--  · Se borran la tabla zonas y la función zona_para_punto.
--  La corre actualizar.sh cuando esquema_version < 2 (o no existe). Para una base nueva no hace falta:
--  esquema.sql ya trae todo esto.
-- =====================================================================
\set ON_ERROR_STOP on

-- 1. Lo nuevo, sin tocar nada de lo viejo
BEGIN;
CREATE TABLE IF NOT EXISTS esquema_version (version int PRIMARY KEY, aplicada timestamptz NOT NULL DEFAULT now());
CREATE TABLE IF NOT EXISTS territorios (
  -- Llaves
  id         text PRIMARY KEY CHECK (id ~ '^[a-z0-9-]{3,40}$'),   -- bogota-chapinero, bogota-upz97, soacha-c1…
  -- Lo que pone el sistema
  nombre     text NOT NULL CHECK (char_length(nombre) BETWEEN 2 AND 80),
  municipio  text NOT NULL CHECK (municipio IN ('bogota', 'soacha', 'funza')),
  tipo       text NOT NULL CHECK (tipo IN ('localidad', 'upz', 'comuna', 'sector', 'rural')),
  capas      text[] NOT NULL CHECK (capas <@ ARRAY['localidad', 'upz'] AND cardinality(capas) > 0),
  contorno   geometry(MultiPolygon, 4326) NOT NULL CHECK (ST_IsValid(contorno))
);
CREATE INDEX IF NOT EXISTS territorios_contorno_idx ON territorios USING gist (contorno);
ALTER TABLE comercios ADD COLUMN IF NOT EXISTS area_id integer REFERENCES areas(id),
                      ADD COLUMN IF NOT EXISTS localidad_id text REFERENCES territorios(id),
                      ADD COLUMN IF NOT EXISTS upz_id text REFERENCES territorios(id);
ALTER TABLE pedidos ADD COLUMN IF NOT EXISTS localidad_id text REFERENCES territorios(id),
                    ADD COLUMN IF NOT EXISTS upz_id text REFERENCES territorios(id);
COMMIT;

-- 2. El catálogo de territorios
\ir ../territorios.sql

-- 3. Pasar los comercios de zona a área y territorio, y quitar las zonas
BEGIN;
SET LOCAL app.interno = 'si';
-- Los comercios que ya existen no tienen coordenadas guardadas: se toma un punto dentro de su zona
-- (aproximado). Si se quiere exacto, se vuelve a registrar o se corrige desde el panel.
UPDATE comercios c SET area_id = z.area_id, localidad_id = t.localidad_id, upz_id = t.upz_id
  FROM zonas z, LATERAL (SELECT ST_Y(ST_PointOnSurface(z.contorno)) AS lat, ST_X(ST_PointOnSurface(z.contorno)) AS lon) pt,
       LATERAL (SELECT * FROM (
         SELECT (SELECT t.id FROM territorios t WHERE 'localidad' = ANY(t.capas) AND ST_DWithin(t.contorno, ST_SetSRID(ST_MakePoint(pt.lon, pt.lat), 4326), 0.003) ORDER BY ST_Distance(t.contorno, ST_SetSRID(ST_MakePoint(pt.lon, pt.lat), 4326)) LIMIT 1) AS localidad_id,
                (SELECT t.id FROM territorios t WHERE 'upz' = ANY(t.capas) AND ST_DWithin(t.contorno, ST_SetSRID(ST_MakePoint(pt.lon, pt.lat), 4326), 0.003) ORDER BY ST_Distance(t.contorno, ST_SetSRID(ST_MakePoint(pt.lon, pt.lat), 4326)) LIMIT 1) AS upz_id) x) t
 WHERE z.id = c.zona_id;
UPDATE comercios SET area_id = (SELECT min(id) FROM areas) WHERE area_id IS NULL;   -- por si quedó alguno sin zona
ALTER TABLE comercios ALTER COLUMN area_id SET NOT NULL;

DROP VIEW IF EXISTS v_repartidores, v_carga_repartidores;
DROP FUNCTION IF EXISTS tarifa_envio(uuid, double precision, double precision);
DROP FUNCTION IF EXISTS zona_para_punto(double precision, double precision);
ALTER TABLE comercios DROP COLUMN zona_id;
DROP TABLE zonas;

ALTER TABLE pedidos ALTER COLUMN repartidor_recoge_id DROP NOT NULL,
                    ALTER COLUMN repartidor_entrega_id DROP NOT NULL,
                    DROP COLUMN IF EXISTS fuera_de_zona,
                    ADD CHECK (estado IN ('por_recoger', 'cancelado') OR repartidor_recoge_id IS NOT NULL),
                    ADD CHECK (estado NOT IN ('entregado', 'no_entregado') OR repartidor_entrega_id IS NOT NULL);
CREATE INDEX IF NOT EXISTS pedidos_upz_idx       ON pedidos (upz_id, creado);
CREATE INDEX IF NOT EXISTS pedidos_localidad_idx ON pedidos (localidad_id, creado);

CREATE OR REPLACE FUNCTION cuenta_estado() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  IF NEW.estado = OLD.estado THEN RETURN NEW; END IF;
  IF NEW.rol = 'admin' AND NEW.estado = 'retirado' THEN
    SELECT count(*) INTO n FROM comercios c JOIN usuarios u ON u.id = c.id
     WHERE c.admin_id = NEW.id AND u.estado <> 'retirado';
    IF n > 0 THEN
      RAISE EXCEPTION 'El admin % tiene % comercio(s): reasígnelos a otro admin o retírelos antes', NEW.usuario, n;
    END IF;
  END IF;
  IF NEW.rol = 'repartidor' AND NEW.estado <> 'activo' THEN
    SELECT count(*) INTO n FROM pedidos
     WHERE estado IN ('por_recoger', 'en_camino') AND NEW.id IN (repartidor_recoge_id, repartidor_entrega_id);
    IF n > 0 THEN
      RAISE EXCEPTION 'El repartidor % tiene % pedido(s) abiertos asignados: páselos a otro repartidor antes', NEW.usuario, n;
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE FUNCTION area_para_punto(lat double precision, lon double precision)
RETURNS TABLE (id integer, nombre text, tarifa numeric) LANGUAGE sql STABLE AS $$
  SELECT a.id, a.nombre, a.tarifa FROM areas a
   WHERE a.activa AND ST_Covers(a.contorno, ST_SetSRID(ST_MakePoint(lon, lat), 4326))
   ORDER BY a.id LIMIT 1
$$;

-- Localidad y UPZ de un punto (en Soacha y Funza, la misma comuna o sector en las dos). Si cae en un borde
-- o fuera del catálogo, el territorio más cercano a menos de 300 m; si no, vacío.
CREATE FUNCTION territorio_para_punto(lat double precision, lon double precision)
RETURNS TABLE (localidad_id text, upz_id text) LANGUAGE sql STABLE AS $$
  WITH p AS (SELECT ST_SetSRID(ST_MakePoint(lon, lat), 4326) AS g)
  SELECT
    (SELECT t.id FROM territorios t, p WHERE 'localidad' = ANY(t.capas) AND ST_DWithin(t.contorno, p.g, 0.003)
      ORDER BY ST_Distance(t.contorno, p.g), t.id LIMIT 1),
    (SELECT t.id FROM territorios t, p WHERE 'upz' = ANY(t.capas) AND ST_DWithin(t.contorno, p.g, 0.003)
      ORDER BY ST_Distance(t.contorno, p.g), t.id LIMIT 1)
$$;

-- Tarifa del envío según el área donde se recoge (la del comercio) y la del destino:
--   · las dos en la misma área: la tarifa de esa área (Bogotá → Bogotá: Bogotá).
--   · en áreas distintas: la más alta de las dos (Funza → Bogotá: Funza; Bogotá → Soacha: Soacha;
--     Soacha ↔ Funza: la más cara). Con Bogotá como la más barata, es cobrar la del municipio.
-- Sin resultado = el destino está fuera de cobertura.
DROP FUNCTION IF EXISTS tarifa_envio(uuid, double precision, double precision);
CREATE FUNCTION tarifa_envio(p_comercio uuid, lat double precision, lon double precision) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT greatest(ao.tarifa, d.tarifa)
  FROM comercios c JOIN areas ao ON ao.id = c.area_id, area_para_punto(lat, lon) d
  WHERE c.id = p_comercio
$$;

CREATE VIEW v_repartidores AS
SELECT r.usuario_id AS repartidor_id, u.nombre, u.estado,
       count(p.id) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = r.usuario_id)    AS entregas,
       count(p.id) FILTER (WHERE p.estado = 'no_entregado' AND p.repartidor_entrega_id = r.usuario_id) AS no_entregas,
       count(p.id) FILTER (WHERE p.estado IN ('por_recoger', 'en_camino'))                 AS activos
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id
LEFT JOIN pedidos p ON r.usuario_id IN (p.repartidor_recoge_id, p.repartidor_entrega_id)
GROUP BY r.usuario_id, u.nombre, u.estado;

CREATE VIEW v_carga_repartidores AS
WITH dias AS (
  SELECT r.id AS repartidor_id, dia_de(p.creado) AS dia, count(DISTINCT p.id) AS n   -- recoger y entregar cuentan como carga
  FROM pedidos p
  CROSS JOIN LATERAL (VALUES (p.repartidor_recoge_id), (p.repartidor_entrega_id)) r(id)
  WHERE r.id IS NOT NULL AND dia_de(p.creado) > dia_de(now()) - 30
  GROUP BY 1, 2
), prom AS (
  SELECT repartidor_id, avg(n) AS promedio,
         sum(n) FILTER (WHERE dia = dia_de(now())) AS hoy
  FROM dias GROUP BY 1
)
SELECT r.usuario_id AS repartidor_id, u.nombre,
       coalesce(pr.hoy, 0)::int AS pedidos_hoy,
       round(coalesce(pr.promedio, 0), 1) AS pedidos_dia_promedio,
       round(100 * coalesce(pr.promedio, 0) / nullif((SELECT avg(promedio) FROM prom), 0)) AS carga_pct
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id AND u.estado = 'activo'
LEFT JOIN prom pr ON pr.repartidor_id = r.usuario_id;

INSERT INTO esquema_version (version) VALUES (2) ON CONFLICT DO NOTHING;
COMMIT;
