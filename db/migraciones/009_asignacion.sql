-- =====================================================================
--  LoEntrego · Migración 9: asignación semiautomática de recogidas.
--  · equipo_dia: quién trabaja en cada jornada (lo marca el admin) y, si quiere, las zonas (localidades/UPZ)
--    que prefiere para cada repartidor. Vacío = que decidan las reglas y el historial.
--  · reglas_asignacion: las reglas base que ajusta el admin (topes y cuánto pesa cada criterio).
--  El cálculo usa el historial de los últimos 30 días (quién recogió dónde y qué tan rápido) y el centro de cada
--  localidad/UPZ para la cercanía: no se guarda ninguna coordenada nueva.
--  La corre actualizar.sh cuando esquema_version < 9. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE TABLE IF NOT EXISTS equipo_dia (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  jornada        date NOT NULL,
  repartidor_id  uuid NOT NULL REFERENCES usuarios(id),
  zonas          text[] NOT NULL DEFAULT '{}' CHECK (cardinality(zonas) <= 40),   -- ids de territorios preferidos; vacío = cualquiera
  creado_por     uuid REFERENCES usuarios(id),
  creado         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (jornada, repartidor_id)
);
CREATE INDEX IF NOT EXISTS equipo_dia_jornada_idx ON equipo_dia (jornada);

CREATE TABLE IF NOT EXISTS reglas_asignacion (
  id              smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),          -- una sola fila
  max_pedidos     int      NOT NULL DEFAULT 40 CHECK (max_pedidos BETWEEN 1 AND 500),     -- tope de pedidos por repartidor
  max_comercios   int      NOT NULL DEFAULT 12 CHECK (max_comercios BETWEEN 1 AND 100),   -- tope de paradas (comercios) por repartidor
  solo_su_zona    boolean  NOT NULL DEFAULT false,   -- si un repartidor tiene zonas, no recibe recogidas fuera de ellas
  peso_zona       smallint NOT NULL DEFAULT 4 CHECK (peso_zona BETWEEN 0 AND 5),        -- que caiga en sus zonas
  peso_historial  smallint NOT NULL DEFAULT 3 CHECK (peso_historial BETWEEN 0 AND 5),   -- que ya conozca el comercio o la zona (30 días)
  peso_cercania   smallint NOT NULL DEFAULT 3 CHECK (peso_cercania BETWEEN 0 AND 5),    -- que quede cerca de sus otras paradas
  peso_carga      smallint NOT NULL DEFAULT 3 CHECK (peso_carga BETWEEN 0 AND 5),       -- repartir parejo
  actualizado     timestamptz NOT NULL DEFAULT now()
);
INSERT INTO reglas_asignacion (id) VALUES (1) ON CONFLICT DO NOTHING;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 't_equipo_dia_auditar') THEN
    CREATE TRIGGER t_equipo_dia_auditar AFTER INSERT OR UPDATE OR DELETE ON equipo_dia FOR EACH ROW EXECUTE FUNCTION auditar('id');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 't_reglas_asignacion_auditar') THEN
    CREATE TRIGGER t_reglas_asignacion_auditar AFTER INSERT OR UPDATE OR DELETE ON reglas_asignacion FOR EACH ROW EXECUTE FUNCTION auditar('id');
  END IF;
END $$;

INSERT INTO esquema_version (version) VALUES (9) ON CONFLICT DO NOTHING;
COMMIT;
