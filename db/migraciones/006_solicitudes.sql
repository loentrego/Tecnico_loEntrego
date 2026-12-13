-- =====================================================================
--  LoEntrego · Migración 6: número de solicitud.
--  Todos los pedidos que un comercio crea en una jornada (2:00 a. m. a 2:00 a. m.) forman una solicitud con un
--  código aleatorio corto (7 caracteres sin los que se confunden: sin 0/O, 1/I/L), por ejemplo K7P4QX2.
--  · La base lo pone sola al crear cada pedido; la API no lo puede elegir ni cambiar.
--  · Llave foránea compuesta (solicitud, comercio): un pedido solo puede estar en una solicitud de su mismo comercio.
--  · Una vez puesta, la solicitud de un pedido no se cambia.
--  La corre actualizar.sh cuando esquema_version < 6. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE TABLE IF NOT EXISTS solicitudes (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  codigo       text NOT NULL UNIQUE CHECK (codigo ~ '^[2-9A-HJKMNP-Z]{7}$'),
  comercio_id  uuid NOT NULL REFERENCES comercios(id),
  jornada      date NOT NULL,
  creado       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (comercio_id, jornada),
  UNIQUE (id, comercio_id)              -- para la llave compuesta desde pedidos
);

-- Código aleatorio: 7 caracteres de un alfabeto de 31 (≈ 27 mil millones de combinaciones), sin sesgo
CREATE OR REPLACE FUNCTION solicitud_codigo_nuevo() RETURNS text LANGUAGE plpgsql VOLATILE AS $$
DECLARE a constant text := '23456789ABCDEFGHJKMNPQRSTUVWXYZ'; b bytea; c text; i int; v int;
BEGIN
  LOOP
    c := ''; b := gen_random_bytes(32); i := 0;
    WHILE length(c) < 7 AND i < 32 LOOP
      v := get_byte(b, i); i := i + 1;
      IF v < 248 THEN c := c || substr(a, (v % 31) + 1, 1); END IF;   -- 248 = 8 × 31: se descartan los que sesgarían
    END LOOP;
    EXIT WHEN length(c) = 7 AND NOT EXISTS (SELECT 1 FROM solicitudes WHERE codigo = c);
  END LOOP;
  RETURN c;
END $$;

-- La solicitud del comercio en esa jornada (la crea si aún no existe; segura con pedidos creados a la vez)
CREATE OR REPLACE FUNCTION solicitud_de(p_comercio uuid, p_jornada date) RETURNS uuid LANGUAGE plpgsql VOLATILE AS $$
DECLARE sid uuid;
BEGIN
  SELECT id INTO sid FROM solicitudes WHERE comercio_id = p_comercio AND jornada = p_jornada;
  IF sid IS NULL THEN
    INSERT INTO solicitudes (codigo, comercio_id, jornada) VALUES (solicitud_codigo_nuevo(), p_comercio, p_jornada)
      ON CONFLICT (comercio_id, jornada) DO NOTHING RETURNING id INTO sid;
    IF sid IS NULL THEN SELECT id INTO sid FROM solicitudes WHERE comercio_id = p_comercio AND jornada = p_jornada; END IF;
  END IF;
  RETURN sid;
END $$;

ALTER TABLE pedidos ADD COLUMN IF NOT EXISTS solicitud_id uuid;

-- Los pedidos que ya existen: una solicitud por comercio y jornada de creación.
-- (Se apagan un momento la protección y la auditoría de pedidos: los cerrados no se editan, y no hace falta
--  una fila de auditoría por cada pedido viejo; las solicitudes nuevas sí quedan en la auditoría.)
ALTER TABLE pedidos DISABLE TRIGGER t_pedidos_proteger;
ALTER TABLE pedidos DISABLE TRIGGER t_pedidos_auditar;
UPDATE pedidos SET solicitud_id = solicitud_de(comercio_id, jornada_de(creado)) WHERE solicitud_id IS NULL;
ALTER TABLE pedidos ENABLE TRIGGER t_pedidos_auditar;
ALTER TABLE pedidos ENABLE TRIGGER t_pedidos_proteger;

ALTER TABLE pedidos ALTER COLUMN solicitud_id SET NOT NULL;
ALTER TABLE pedidos DROP CONSTRAINT IF EXISTS pedidos_solicitud_fk;
ALTER TABLE pedidos ADD CONSTRAINT pedidos_solicitud_fk FOREIGN KEY (solicitud_id, comercio_id) REFERENCES solicitudes (id, comercio_id);
CREATE INDEX IF NOT EXISTS pedidos_solicitud_idx ON pedidos (solicitud_id);

-- Al crear un pedido, la base le pone su solicitud (lo que mande la API se ignora)
CREATE OR REPLACE FUNCTION pedido_al_crear() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE est estado_usuario;
BEGIN
  IF NEW.estado <> 'por_recoger' THEN RAISE EXCEPTION 'Un pedido nuevo empieza en por_recoger'; END IF;
  SELECT estado INTO est FROM usuarios WHERE id = NEW.comercio_id;
  IF est <> 'activo' THEN RAISE EXCEPTION 'El comercio está % y no puede crear pedidos', est; END IF;
  IF NEW.codigo IS NULL THEN NEW.codigo := guia_nueva(); END IF;
  NEW.solicitud_id := solicitud_de(NEW.comercio_id, jornada_de(coalesce(NEW.creado, now())));
  IF NEW.repartidor_recoge_id IS NOT NULL THEN NEW.recoge_asignado_en := now(); END IF;
  IF NEW.repartidor_entrega_id IS NOT NULL THEN NEW.entrega_asignado_en := now(); END IF;
  RETURN NEW;
END $$;

-- La solicitud de un pedido no se cambia (igual que su código, su comercio y su fecha de creación)
CREATE OR REPLACE FUNCTION pedido_proteger() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE liquidando boolean := coalesce(current_setting('app.liquidando', true), '') = 'si';
BEGIN
  IF NEW.codigo <> OLD.codigo OR NEW.comercio_id <> OLD.comercio_id OR NEW.creado <> OLD.creado
     OR NEW.solicitud_id IS DISTINCT FROM OLD.solicitud_id THEN
    RAISE EXCEPTION 'El código, el comercio, la solicitud y la fecha de creación de un pedido no se cambian';
  END IF;
  IF NEW.estado = OLD.estado AND (NEW.en_camino_en IS DISTINCT FROM OLD.en_camino_en OR NEW.cerrado_en IS DISTINCT FROM OLD.cerrado_en
       OR NEW.recogido_en IS DISTINCT FROM OLD.recogido_en OR NEW.en_bodega_en IS DISTINCT FROM OLD.en_bodega_en
       OR NEW.reintentos IS DISTINCT FROM OLD.reintentos) THEN
    RAISE EXCEPTION 'Las horas de cada paso y los reintentos los pone la base';
  END IF;
  IF (NEW.recoge_asignado_en IS DISTINCT FROM OLD.recoge_asignado_en AND NEW.repartidor_recoge_id IS NOT DISTINCT FROM OLD.repartidor_recoge_id)
     OR (NEW.entrega_asignado_en IS DISTINCT FROM OLD.entrega_asignado_en AND NEW.repartidor_entrega_id IS NOT DISTINCT FROM OLD.repartidor_entrega_id) THEN
    RAISE EXCEPTION 'La hora de asignación la pone la base';
  END IF;
  IF (NEW.liquidado_comercio, NEW.liquidado_recoge, NEW.liquidado_entrega)
     IS DISTINCT FROM (OLD.liquidado_comercio, OLD.liquidado_recoge, OLD.liquidado_entrega) THEN
    IF NOT liquidando THEN RAISE EXCEPTION 'Un pedido se marca liquidado solo al hacer una liquidación'; END IF;
    IF (OLD.liquidado_comercio AND NOT NEW.liquidado_comercio) OR (OLD.liquidado_recoge AND NOT NEW.liquidado_recoge)
       OR (OLD.liquidado_entrega AND NOT NEW.liquidado_entrega) THEN
      RAISE EXCEPTION 'Una liquidación no se deshace';
    END IF;
  END IF;
  IF OLD.estado IN ('entregado', 'no_entregado', 'cancelado')
     AND (to_jsonb(NEW) - ARRAY['liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega'])
         IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega']) THEN
    RAISE EXCEPTION 'El pedido % está % y ya no se edita', OLD.codigo, OLD.estado;
  END IF;
  RETURN NEW;
END $$;

-- Una solicitud no se edita ni se borra (su código es la referencia del día para el comercio y el repartidor)
CREATE OR REPLACE FUNCTION solicitud_proteger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Una solicitud no se edita ni se borra';
END $$;
DROP TRIGGER IF EXISTS t_solicitudes_proteger ON solicitudes;
CREATE TRIGGER t_solicitudes_proteger BEFORE UPDATE OR DELETE ON solicitudes FOR EACH ROW EXECUTE FUNCTION solicitud_proteger();
DROP TRIGGER IF EXISTS t_solicitudes_auditar ON solicitudes;
CREATE TRIGGER t_solicitudes_auditar AFTER INSERT OR UPDATE OR DELETE ON solicitudes FOR EACH ROW EXECUTE FUNCTION auditar('id');

INSERT INTO esquema_version (version) VALUES (6) ON CONFLICT DO NOTHING;
COMMIT;
