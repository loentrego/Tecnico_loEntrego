-- =====================================================================
--  LoEntrego · Pedidos de PRUEBA para ver el calor del mapa y recorrer el flujo
--  · Crea ~40 pedidos "por recoger" del comercio de prueba, con destino en varias localidades de Bogotá,
--    Soacha y Funza (más en unas que en otras, para que se note el calor).
--  · No llama a Google: el punto de cada destino se toma al azar dentro de la localidad y de ahí salen
--    su localidad, su UPZ y su tarifa, como cuando el comercio crea un pedido. No se guardan coordenadas.
--  · Todos llevan la nota "PEDIDO DE PRUEBA (precargado)" y la dirección empieza por "PRUEBA ·".
--    Se borran con db/pruebas/borrar-pedidos-prueba.sql.
--  Uso:  sudo -u postgres psql -d loentrego -v comercio=comercioprueba -f precargar-pedidos.sql
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?comercio}
\else
  \set comercio comercioprueba
\endif

BEGIN;
-- Queda en la auditoría como hecho por el técnico
SELECT set_config('app.usuario_id', (SELECT id::text FROM usuarios WHERE usuario = 'tecnico'), true);

SELECT count(*) = 1 AS existe FROM usuarios u JOIN comercios c ON c.id = u.id WHERE u.usuario = :'comercio' AND u.estado = 'activo' \gset
\if :existe
\else
  \echo 'No hay un comercio activo con ese usuario: no se creó nada.'
  ROLLBACK;
  \quit
\endif

WITH com AS (
  SELECT u.id FROM usuarios u JOIN comercios c ON c.id = u.id WHERE u.usuario = :'comercio' AND u.estado = 'activo'
), pesos(territorio, n) AS (VALUES
  ('bogota-chapinero', 8), ('bogota-usaquen', 6), ('bogota-suba', 5), ('bogota-kennedy', 4), ('bogota-teusaquillo', 4),
  ('bogota-engativa', 3), ('bogota-barrios-unidos', 3), ('bogota-fontibon', 2), ('bogota-puente-aranda', 2),
  ('bogota-bosa', 1), ('bogota-santa-fe', 1), ('bogota-ciudad-bolivar', 1),
  ('soacha-comuna-2-centro', 2), ('funza-cuadrante-1', 1)
), puntos AS (
  -- puntos al azar dentro de cada localidad (semilla fija: siempre los mismos)
  -- solo donde hay cobertura (dentro de las áreas activas), como los pedidos reales
  SELECT p.territorio, t.nombre, (ST_Dump(ST_GeneratePoints(ST_Intersection(t.contorno, cob.g), p.n, 2026))).geom AS g
  FROM pesos p JOIN territorios t ON t.id = p.territorio
  CROSS JOIN (SELECT ST_Union(contorno) AS g FROM areas WHERE activa) cob
  WHERE ST_Intersects(t.contorno, cob.g)
), destinos AS (
  SELECT row_number() OVER (ORDER BY pu.territorio, ST_X(pu.g)) AS i, pu.nombre,
         ST_Y(pu.g) AS lat, ST_X(pu.g) AS lon
  FROM puntos pu
), listos AS (
  SELECT d.i, d.nombre, tp.localidad_id, tp.upz_id, tarifa_envio(com.id, d.lat, d.lon) AS tarifa, com.id AS comercio_id
  FROM destinos d CROSS JOIN com, territorio_para_punto(d.lat, d.lon) tp
)
INSERT INTO pedidos (comercio_id, destinatario_nombre, destinatario_telefono, direccion, notas, cobro, tarifa, localidad_id, upz_id)
SELECT comercio_id,
       'Cliente de prueba ' || lpad(i::text, 2, '0'),
       '3000000' || lpad(i::text, 3, '0'),
       left('PRUEBA · ' || replace(nombre, ' · ', ' ') || ' · destino ' || lpad(i::text, 2, '0'), 120),
       'PEDIDO DE PRUEBA (precargado)',
       CASE WHEN i % 3 = 0 THEN 0 ELSE (20 + (i * 7) % 60) * 1000 END,   -- uno de cada tres ya pagado
       tarifa, localidad_id, upz_id
FROM listos
WHERE tarifa IS NOT NULL;   -- si un punto cae fuera de las áreas activas, no se crea (igual que en la app)

SELECT count(*) AS pedidos_de_prueba, count(DISTINCT localidad_id) AS localidades
FROM pedidos WHERE notas = 'PEDIDO DE PRUEBA (precargado)';
COMMIT;
