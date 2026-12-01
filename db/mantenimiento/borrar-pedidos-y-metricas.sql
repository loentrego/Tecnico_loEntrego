-- =====================================================================
--  LoEntrego · Empezar de cero con los pedidos (dejando las cuentas)
--  Borra TODOS los pedidos con sus novedades y evidencias, las liquidaciones (comercio y repartidor) y su
--  historial en la auditoría. Con eso las métricas del admin (Cuentas, mapa de calor, despacho) quedan en cero.
--  La numeración de guías vuelve a empezar (100 000 0008).
--  NO toca: usuarios, comercios, repartidores (ni su código), admins, áreas, territorios, enlaces, solicitudes
--  de "Únete", mantenimientos ni ajustes.
--  Hacer una copia de la base antes. Uso:
--    sudo -u postgres psql -d loentrego -v confirmar=si -f borrar-pedidos-y-metricas.sql
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?confirmar}
\else
  \echo 'No se borró nada. Para confirmar, corre el comando con  -v confirmar=si'
  \quit
\endif

BEGIN;
SELECT count(*) AS pedidos_antes FROM pedidos;
-- Las reglas de la base no dejan borrar pedidos que avanzaron ni pedidos liquidados: se apagan solo durante
-- esta transacción (también la auditoría, para no llenarla con miles de "borrar").
SET LOCAL session_replication_role = replica;
DELETE FROM pedido_eventos;
DELETE FROM evidencias;
DELETE FROM liquidaciones_comercio;
DELETE FROM liquidaciones_repartidor;
DELETE FROM pedidos;
DELETE FROM auditoria WHERE tabla IN ('pedidos', 'pedido_eventos', 'evidencias', 'liquidaciones_comercio', 'liquidaciones_repartidor');
SELECT setval('guia_seq', 100000000, false);
SELECT (SELECT count(*) FROM pedidos) AS pedidos_ahora,
       (SELECT count(*) FROM usuarios) AS cuentas_intactas;
COMMIT;
