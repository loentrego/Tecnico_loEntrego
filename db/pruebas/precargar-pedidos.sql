-- =====================================================================
--  LoEntrego · Pedidos de PRUEBA para ver el calor del mapa y recorrer el flujo
--  · Crea pedidos "por recoger" del comercio de prueba (100 por defecto), con destino en varias localidades de
--    Bogotá, Soacha y Funza (más en unas que en otras, para que se note el calor).
--  · Datos ficticios: nombres inventados, celulares 300 000 0NNN (no existen), cobros variados (uno de cada tres
--    ya pagado) y notas de entrega de ejemplo.
--  · No llama a Google: el punto de cada destino se toma al azar dentro de la localidad (solo donde hay cobertura)
--    y de ahí salen su localidad, su UPZ y su tarifa, como cuando el comercio crea un pedido. No se guardan coordenadas.
--  · Todos llevan la nota "PEDIDO DE PRUEBA (precargado)" y la dirección empieza por "PRUEBA ·".
--    Se borran con db/pruebas/borrar-pedidos-prueba.sql.
--  Uso:  sudo -u postgres psql -d loentrego -v comercio=comercioprueba -v cantidad=100 -f precargar-pedidos.sql
-- =====================================================================
\set ON_ERROR_STOP on
\if :{?comercio}
\else
  \set comercio comercioprueba
\endif
\if :{?cantidad}
\else
  \set cantidad 100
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
SELECT (:cantidad)::int BETWEEN 1 AND 999 AS cantidad_ok \gset
\if :cantidad_ok
\else
  \echo 'La cantidad debe estar entre 1 y 999: no se creó nada.'
  ROLLBACK;
  \quit
\endif

SELECT setseed(0.2026);
WITH com AS (
  SELECT u.id FROM usuarios u JOIN comercios c ON c.id = u.id WHERE u.usuario = :'comercio' AND u.estado = 'activo'
), pesos(territorio, peso) AS (VALUES
  ('bogota-chapinero', 8), ('bogota-usaquen', 6), ('bogota-suba', 5), ('bogota-kennedy', 4), ('bogota-teusaquillo', 4),
  ('bogota-engativa', 3), ('bogota-barrios-unidos', 3), ('bogota-fontibon', 2), ('bogota-puente-aranda', 2),
  ('bogota-bosa', 1), ('bogota-santa-fe', 1), ('bogota-ciudad-bolivar', 1),
  ('soacha-comuna-2-centro', 2), ('funza-cuadrante-1', 1)
), puntos AS (
  -- puntos al azar dentro de cada localidad (semilla fija: siempre los mismos), solo donde hay cobertura;
  -- se reparten según el peso y sobran unos pocos que se descartan al azar para quedar justo en la cantidad
  SELECT t.nombre, (ST_Dump(ST_GeneratePoints(ST_Intersection(t.contorno, cob.g),
                    ceil(p.peso * (:cantidad)::numeric / (SELECT sum(peso) FROM pesos))::int, 2026))).geom AS g
  FROM pesos p JOIN territorios t ON t.id = p.territorio
  CROSS JOIN (SELECT ST_Union(contorno) AS g FROM areas WHERE activa) cob
  WHERE ST_Intersects(t.contorno, cob.g)
), elegidos AS (
  SELECT nombre, g FROM puntos ORDER BY random() LIMIT :cantidad
), destinos AS (
  SELECT row_number() OVER (ORDER BY nombre, ST_X(g)) AS i, nombre, ST_Y(g) AS lat, ST_X(g) AS lon FROM elegidos
), listos AS (
  SELECT d.i, d.nombre, tp.localidad_id, tp.upz_id, tarifa_envio(com.id, d.lat, d.lon) AS tarifa, com.id AS comercio_id
  FROM destinos d CROSS JOIN com, territorio_para_punto(d.lat, d.lon) tp
), gente AS (
  SELECT ARRAY['Andrea','Camilo','Valentina','Santiago','Laura','Julián','Daniela','Felipe','Mariana','Sebastián',
               'Natalia','Andrés','Carolina','Mateo','Paula','Juan David','Sofía','Diego','Luisa','Nicolás'] AS nom,
         ARRAY['Gómez','Rodríguez','Martínez','López','Hernández','García','Pérez','Ramírez','Torres','Díaz',
               'Moreno','Vargas','Rojas','Castro','Ortiz','Suárez','Jiménez','Ruiz'] AS ape,
         ARRAY['Calle','Carrera','Avenida Calle','Transversal','Diagonal'] AS via,
         ARRAY['Entregar en portería','Llamar antes de llegar','Apartamento 301, timbre dañado','Dejar con el vigilante',
               'Casa esquinera de rejas negras','Preguntar por la señora de la tienda', NULL, NULL] AS nota
)
INSERT INTO pedidos (comercio_id, destinatario_nombre, destinatario_telefono, direccion, notas, cobro, tarifa, localidad_id, upz_id)
SELECT comercio_id,
       g.nom[1 + (i * 7) % array_length(g.nom, 1)] || ' ' || g.ape[1 + (i * 5) % array_length(g.ape, 1)],
       '3000000' || lpad(i::text, 3, '0'),
       left('PRUEBA · ' || g.via[1 + i % array_length(g.via, 1)] || ' ' || (10 + (i * 13) % 160) || ' # ' || (5 + (i * 11) % 90) || '-' || (2 + (i * 3) % 80)
            || ' · ' || replace(nombre, ' · ', ' '), 120),
       'PEDIDO DE PRUEBA (precargado)' || coalesce(' · ' || g.nota[1 + i % array_length(g.nota, 1)], ''),
       CASE WHEN i % 3 = 0 THEN 0 ELSE (20 + (i * 7) % 60) * 1000 END,   -- uno de cada tres ya pagado
       tarifa, localidad_id, upz_id
FROM listos CROSS JOIN gente g
WHERE tarifa IS NOT NULL;   -- si un punto cae fuera de las áreas activas, no se crea (igual que en la app)

SELECT count(*) AS pedidos_de_prueba, count(DISTINCT localidad_id) AS localidades
FROM pedidos WHERE notas LIKE 'PEDIDO DE PRUEBA (precargado)%';
COMMIT;
