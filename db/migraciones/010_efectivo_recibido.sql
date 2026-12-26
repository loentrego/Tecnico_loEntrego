-- =====================================================================
--  LoEntrego · Migración 10: cuánto efectivo recibió el repartidor al entregar.
--  · entrega_pruebas.efectivo_recibido: lo que le dio el cliente cuando pagó en efectivo (el vuelto es la diferencia
--    con lo que había que cobrar). Vacío si pagó virtual o ya estaba pagado.
--  La corre actualizar.sh cuando esquema_version < 10. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;
ALTER TABLE entrega_pruebas ADD COLUMN IF NOT EXISTS efectivo_recibido numeric(12, 2) CHECK (efectivo_recibido >= 0);
INSERT INTO esquema_version (version) VALUES (10) ON CONFLICT DO NOTHING;
COMMIT;
