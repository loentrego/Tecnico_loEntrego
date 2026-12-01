-- =====================================================================
--  LoEntrego · Migración 3: cadena de custodia con bodega, reintentos, guía de 10 dígitos
--  y código del repartidor.
--  · Estados nuevos del pedido:
--      por_recoger → recogido (el comercio se lo entrega al repartidor)
--      recogido    → en_bodega (la bodega lo recibe)
--      en_bodega   → en_reparto (la bodega se lo entrega al repartidor que entrega)  [antes en_camino]
--      en_reparto  → entregado | devolucion (novedad: suma un reintento y vuelve a bodega)
--      devolucion  → entregado (apareció el cliente: se descuenta el reintento) | en_bodega (la bodega lo recibe)
--      en_bodega   → no_entregado (devuelto al comercio) | cancelado
--  · pedidos: reintentos y la hora de cada paso (recogido_en, en_bodega_en) y de cada asignación.
--  · Guía: 10 dígitos = 9 de consecutivo + 1 de verificación (Luhn). Las guías que existan se renumeran.
--  · repartidores: carnet_secreto, para el código que cambia cada 30 segundos en su app.
--  La corre actualizar.sh cuando esquema_version < 3. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on

-- 1. Estados nuevos (Postgres los guarda antes de poder usarlos: va fuera del bloque siguiente)
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM pg_enum WHERE enumtypid = 'estado_pedido'::regtype AND enumlabel = 'en_camino') THEN
    ALTER TYPE estado_pedido RENAME VALUE 'en_camino' TO 'en_reparto';
  END IF;
END $$;
ALTER TYPE estado_pedido ADD VALUE IF NOT EXISTS 'recogido' BEFORE 'en_reparto';
ALTER TYPE estado_pedido ADD VALUE IF NOT EXISTS 'en_bodega' BEFORE 'en_reparto';
ALTER TYPE estado_pedido ADD VALUE IF NOT EXISTS 'devolucion' AFTER 'en_reparto';

-- 2. Lo demás, todo o nada
BEGIN;

-- Horas de cada paso, reintentos y asignaciones
ALTER TABLE pedidos
  ADD COLUMN IF NOT EXISTS reintentos          int NOT NULL DEFAULT 0 CHECK (reintentos >= 0),
  ADD COLUMN IF NOT EXISTS recogido_en         timestamptz,
  ADD COLUMN IF NOT EXISTS en_bodega_en        timestamptz,
  ADD COLUMN IF NOT EXISTS recoge_asignado_en  timestamptz,
  ADD COLUMN IF NOT EXISTS entrega_asignado_en timestamptz;
ALTER TABLE pedidos DISABLE TRIGGER t_pedidos_proteger;   -- solo mientras se completan datos viejos (se vuelve a prender abajo)
UPDATE pedidos SET recoge_asignado_en = coalesce(en_camino_en, creado) WHERE repartidor_recoge_id IS NOT NULL AND recoge_asignado_en IS NULL;
UPDATE pedidos SET entrega_asignado_en = coalesce(en_camino_en, creado) WHERE repartidor_entrega_id IS NOT NULL AND entrega_asignado_en IS NULL;

-- Código del repartidor (su app lo muestra y cambia cada 30 s; el servidor lo verifica con este secreto)
ALTER TABLE repartidores ADD COLUMN IF NOT EXISTS carnet_secreto bytea NOT NULL DEFAULT gen_random_bytes(20);

-- Guía de 10 dígitos
CREATE SEQUENCE IF NOT EXISTS guia_seq START 100000000 MINVALUE 100000000 MAXVALUE 999999999;
CREATE OR REPLACE FUNCTION guia_digito(base text) RETURNS int LANGUAGE sql IMMUTABLE AS $$
  -- Luhn: desde la derecha, cada segundo dígito se duplica (si pasa de 9 se le resta 9)
  SELECT (10 - sum(CASE WHEN i % 2 = 1 THEN CASE WHEN d * 2 > 9 THEN d * 2 - 9 ELSE d * 2 END ELSE d END) % 10) % 10
  FROM (SELECT substr(reverse(base), i, 1)::int AS d, i FROM generate_series(1, length(base)) i) x
$$;
CREATE OR REPLACE FUNCTION guia_nueva() RETURNS text LANGUAGE sql VOLATILE AS $$
  SELECT b || guia_digito(b) FROM (SELECT nextval('guia_seq')::text AS b) s
$$;
ALTER TABLE pedidos DROP CONSTRAINT IF EXISTS pedidos_codigo_check;
UPDATE pedidos p SET codigo = n.codigo
  FROM (SELECT id, guia_nueva() AS codigo FROM (SELECT id FROM pedidos WHERE codigo !~ '^[0-9]{10}$' ORDER BY creado, id) o) n
 WHERE p.id = n.id;
ALTER TABLE pedidos ENABLE TRIGGER t_pedidos_proteger;
ALTER TABLE pedidos ADD CONSTRAINT pedidos_codigo_check CHECK (codigo ~ '^[0-9]{10}$' AND guia_digito(left(codigo, 9)) = right(codigo, 1)::int);
DROP SEQUENCE IF EXISTS pedidos_codigo_seq;   -- la guía vieja (LOE-0001001) ya no se usa

-- Quién entrega: ahora hace falta desde que sale a reparto (un devuelto al comercio puede no tenerlo)
DO $$ DECLARE c text; BEGIN
  FOR c IN SELECT conname FROM pg_constraint WHERE conrelid = 'pedidos'::regclass AND contype = 'c'
            AND pg_get_constraintdef(oid) LIKE '%repartidor_entrega_id IS NOT NULL%' LOOP
    EXECUTE format('ALTER TABLE pedidos DROP CONSTRAINT %I', c);
  END LOOP;
END $$;
ALTER TABLE pedidos ADD CONSTRAINT pedidos_entrega_check
  CHECK (estado NOT IN ('en_reparto', 'devolucion', 'entregado') OR repartidor_entrega_id IS NOT NULL);

-- Al crear: guía nueva; hora de asignación si ya trae repartidor
CREATE OR REPLACE FUNCTION pedido_al_crear() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE est estado_usuario;
BEGIN
  IF NEW.estado <> 'por_recoger' THEN RAISE EXCEPTION 'Un pedido nuevo empieza en por_recoger'; END IF;
  SELECT estado INTO est FROM usuarios WHERE id = NEW.comercio_id;
  IF est <> 'activo' THEN RAISE EXCEPTION 'El comercio está % y no puede crear pedidos', est; END IF;
  IF NEW.codigo IS NULL THEN NEW.codigo := guia_nueva(); END IF;
  IF NEW.repartidor_recoge_id IS NOT NULL THEN NEW.recoge_asignado_en := now(); END IF;
  IF NEW.repartidor_entrega_id IS NOT NULL THEN NEW.entrega_asignado_en := now(); END IF;
  RETURN NEW;
END $$;

-- Al asignar (o quitar) un repartidor: queda la hora
CREATE OR REPLACE FUNCTION pedido_asignar() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.repartidor_recoge_id IS DISTINCT FROM OLD.repartidor_recoge_id THEN
    NEW.recoge_asignado_en := CASE WHEN NEW.repartidor_recoge_id IS NULL THEN NULL ELSE now() END;
  END IF;
  IF NEW.repartidor_entrega_id IS DISTINCT FROM OLD.repartidor_entrega_id THEN
    NEW.entrega_asignado_en := CASE WHEN NEW.repartidor_entrega_id IS NULL THEN NULL ELSE now() END;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS t_pedidos_asignar ON pedidos;
CREATE TRIGGER t_pedidos_asignar BEFORE UPDATE OF repartidor_recoge_id, repartidor_entrega_id ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_asignar();

-- El estado solo avanza por la cadena de custodia; los finales no se reabren
CREATE OR REPLACE FUNCTION pedido_cambio_estado() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.estado IS NOT DISTINCT FROM OLD.estado THEN RETURN NEW; END IF;
  IF NOT ((OLD.estado = 'por_recoger' AND NEW.estado IN ('recogido', 'cancelado'))
       OR (OLD.estado = 'recogido'    AND NEW.estado IN ('en_bodega', 'cancelado'))
       OR (OLD.estado = 'en_bodega'   AND NEW.estado IN ('en_reparto', 'no_entregado', 'cancelado'))
       OR (OLD.estado = 'en_reparto'  AND NEW.estado IN ('entregado', 'devolucion'))
       OR (OLD.estado = 'devolucion'  AND NEW.estado IN ('entregado', 'en_bodega'))) THEN
    RAISE EXCEPTION 'Paso no válido en %: % → %', OLD.codigo, OLD.estado, NEW.estado;
  END IF;
  IF NEW.estado = 'recogido' THEN NEW.recogido_en := now(); END IF;
  IF NEW.estado = 'en_bodega' THEN
    NEW.en_bodega_en := now();
    IF OLD.estado = 'devolucion' THEN   -- vuelve a la bolsa: el admin lo enruta de nuevo
      NEW.repartidor_entrega_id := NULL; NEW.entrega_asignado_en := NULL;
    END IF;
  END IF;
  IF NEW.estado = 'en_reparto' THEN NEW.en_camino_en := now(); END IF;
  IF NEW.estado = 'devolucion' THEN NEW.reintentos := OLD.reintentos + 1; END IF;
  IF OLD.estado = 'devolucion' AND NEW.estado = 'entregado' THEN NEW.reintentos := greatest(OLD.reintentos - 1, 0); END IF;
  IF NEW.estado IN ('entregado', 'no_entregado', 'cancelado') THEN NEW.cerrado_en := now(); END IF;
  RETURN NEW;
END $$;

-- Lo que no se toca a mano (ahora también reintentos y las horas de cada paso y de cada asignación)
CREATE OR REPLACE FUNCTION pedido_proteger() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE liquidando boolean := coalesce(current_setting('app.liquidando', true), '') = 'si';
BEGIN
  IF NEW.codigo <> OLD.codigo OR NEW.comercio_id <> OLD.comercio_id OR NEW.creado <> OLD.creado THEN
    RAISE EXCEPTION 'El código, el comercio y la fecha de creación de un pedido no se cambian';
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

-- Pedidos abiertos: todo lo que no está entregado, devuelto al comercio ni cancelado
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
     WHERE estado NOT IN ('entregado', 'no_entregado', 'cancelado') AND NEW.id IN (repartidor_recoge_id, repartidor_entrega_id);
    IF n > 0 THEN
      RAISE EXCEPTION 'El repartidor % tiene % pedido(s) abiertos asignados: páselos a otro repartidor antes', NEW.usuario, n;
    END IF;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION pendientes_jornada(p_comercio uuid, p_repartidor uuid, p_jornada date) RETURNS int LANGUAGE sql STABLE AS $$
  SELECT count(*)::int FROM pedidos
   WHERE (estado IN ('recogido', 'en_bodega', 'en_reparto', 'devolucion') OR (estado = 'por_recoger' AND jornada_de(creado) < p_jornada))
     AND (comercio_id = p_comercio OR repartidor_entrega_id = p_repartidor OR repartidor_recoge_id = p_repartidor)
$$;

DROP INDEX IF EXISTS pedidos_activos_idx;
CREATE INDEX pedidos_activos_idx ON pedidos (estado) WHERE estado NOT IN ('entregado', 'no_entregado', 'cancelado');

CREATE OR REPLACE VIEW v_resumen_diario AS
SELECT dia_de(creado) AS dia,
       count(*)                                         AS pedidos,
       count(*) FILTER (WHERE estado = 'entregado')     AS entregados,
       count(*) FILTER (WHERE estado = 'no_entregado')  AS no_entregados,
       count(*) FILTER (WHERE estado NOT IN ('entregado', 'no_entregado', 'cancelado')) AS activos,
       round(100.0 * count(*) FILTER (WHERE estado = 'entregado') / nullif(count(*) FILTER (WHERE estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       sum(cobro) FILTER (WHERE estado = 'entregado')   AS recaudo,
       sum(tarifa) FILTER (WHERE estado = 'entregado')  AS ingresos_envio
FROM pedidos
GROUP BY dia_de(creado);

CREATE OR REPLACE VIEW v_repartidores AS
SELECT r.usuario_id AS repartidor_id, u.nombre, u.estado,
       count(p.id) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = r.usuario_id)    AS entregas,
       count(p.id) FILTER (WHERE p.estado = 'no_entregado' AND p.repartidor_entrega_id = r.usuario_id) AS no_entregas,
       count(p.id) FILTER (WHERE p.estado NOT IN ('entregado', 'no_entregado', 'cancelado'))         AS activos
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id
LEFT JOIN pedidos p ON r.usuario_id IN (p.repartidor_recoge_id, p.repartidor_entrega_id)
GROUP BY r.usuario_id, u.nombre, u.estado;

INSERT INTO esquema_version (version) VALUES (3) ON CONFLICT DO NOTHING;
COMMIT;
