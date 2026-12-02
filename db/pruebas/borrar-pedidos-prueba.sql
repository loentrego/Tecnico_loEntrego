-- =====================================================================
--  LoEntrego · Borrar los pedidos de PRUEBA (los que creó precargar-pedidos.sql)
--  Solo borra los que tienen la nota "PEDIDO DE PRUEBA (precargado)…" y la dirección "PRUEBA · …", estén en el estado que estén,
--  con sus novedades y evidencias. La auditoría de lo que se hizo con ellos se conserva.
--  Uso:  sudo -u postgres psql -d loentrego -f borrar-pedidos-prueba.sql
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;
SELECT set_config('app.usuario_id', (SELECT id::text FROM usuarios WHERE usuario = 'tecnico'), true);
-- La base no deja borrar pedidos que ya avanzaron; solo para estos de prueba se apaga esa regla un momento
ALTER TABLE pedidos DISABLE TRIGGER t_pedidos_borrar;
DELETE FROM pedidos WHERE notas LIKE 'PEDIDO DE PRUEBA (precargado)%' AND direccion LIKE 'PRUEBA · %';
ALTER TABLE pedidos ENABLE TRIGGER t_pedidos_borrar;
SELECT count(*) AS quedan_de_prueba FROM pedidos WHERE notas LIKE 'PEDIDO DE PRUEBA (precargado)%';
COMMIT;
