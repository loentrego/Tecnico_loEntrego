-- =====================================================================
--  LoEntrego · Migración 11: topes opcionales en la asignación de recogidas.
--  · equipo_dia.max_paquetes: cuántos paquetes puede recoger ese repartidor ese día (vacío = sin tope propio;
--    usa el general, si hay).
--  · reglas_asignacion.max_pedidos y max_comercios pasan a ser opcionales (vacío = sin límite).
--  La corre actualizar.sh cuando esquema_version < 11. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;
ALTER TABLE equipo_dia ADD COLUMN IF NOT EXISTS max_paquetes int CHECK (max_paquetes BETWEEN 1 AND 500);
ALTER TABLE reglas_asignacion ALTER COLUMN max_pedidos DROP NOT NULL;
ALTER TABLE reglas_asignacion ALTER COLUMN max_comercios DROP NOT NULL;
INSERT INTO esquema_version (version) VALUES (11) ON CONFLICT DO NOTHING;
COMMIT;
