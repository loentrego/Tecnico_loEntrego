-- =====================================================================
--  LoEntrego · Migración 5: fecha de entrega elegida por el comercio.
--  Al crear el pedido, el comercio puede programar la entrega (desde mañana hasta 30 días después).
--  Si la deja vacía, se entrega la jornada siguiente a la creación, como siempre.
--  La corre actualizar.sh cuando esquema_version < 5. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;
ALTER TABLE pedidos ADD COLUMN IF NOT EXISTS fecha_entrega date;   -- vacía = la jornada siguiente a la creación
INSERT INTO esquema_version (version) VALUES (5) ON CONFLICT DO NOTHING;
COMMIT;
