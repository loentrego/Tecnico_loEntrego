-- =====================================================================
--  LoEntrego · Datos iniciales (catálogos y usuarios de prueba)
--  Correr después de esquema.sql:  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f db/semilla.sql
--  Las zonas (polígonos) se cargan con el SQL que genera el panel
--  (window.LEMapa.sql()) o con ogr2ogr: ver frontend_admin/docs/zonas-geojson-postgis.md
-- =====================================================================
BEGIN;

-- Áreas de cobertura con su tarifa de envío (hoy $10.000 en las tres). Quedan con id 1, 2 y 3.
-- Contornos aproximados (los mismos del mapa); se afinan en el panel de sistema → Mapa → Áreas
INSERT INTO areas (nombre, tarifa, contorno) VALUES
  ('Bogotá', 10000, ST_GeomFromText('MULTIPOLYGON(((-74.03 4.795,-74.065 4.805,-74.1 4.8,-74.118 4.78,-74.13 4.75,-74.15 4.725,-74.18 4.7,-74.195 4.665,-74.205 4.63,-74.2 4.6,-74.19 4.575,-74.175 4.545,-74.15 4.51,-74.12 4.48,-74.09 4.47,-74.065 4.5,-74.06 4.55,-74.045 4.6,-74.035 4.655,-74.02 4.725,-74.03 4.795)))', 4326)),
  ('Funza',  10000, ST_GeomFromText('MULTIPOLYGON(((-74.13 4.75,-74.15 4.725,-74.18 4.7,-74.195 4.665,-74.25 4.655,-74.262 4.7,-74.245 4.76,-74.195 4.768,-74.16 4.76,-74.13 4.75)))', 4326)),
  ('Soacha', 10000, ST_GeomFromText('MULTIPOLYGON(((-74.195 4.665,-74.205 4.63,-74.2 4.6,-74.19 4.575,-74.175 4.545,-74.2 4.525,-74.245 4.52,-74.285 4.555,-74.28 4.61,-74.25 4.655,-74.195 4.665)))', 4326));

INSERT INTO ajustes (clave, valor, descripcion) VALUES
  ('pago_entrega',       '5000',                     'Pago al repartidor por pedido entregado (COP)'),
  ('pago_recogida',      '3000',                     'Pago al repartidor por pedido no entregado, o recogido y entregado por otro (COP)'),
  ('horario_operacion',  '{"desde":"07:00","hasta":"19:00","dias":[1,2,3,4,5,6]}', 'Horario de recogidas y entregas'),
  ('correos',   '{"ventas":"ventas@loentrego.com","soporte":"soporte@loentrego.com","tecnologia":"dev@loentrego.com","general":"contacto@loentrego.com"}', 'Correos de la página de Contacto'),
  ('telefonos', '{"general":null,"ventas":null}', 'Teléfonos de contacto (por ahora sin número)'),
  ('redes',     '{"instagram":"https://instagram.com/loentrego","facebook":"https://facebook.com/loentrego"}', 'Redes sociales'),
  ('canales',   '[{"canal":"App LoEntrego","estado":"operativo","texto":"Activa"},{"canal":"Página web","estado":"operativo","texto":"Activa"},{"canal":"Operación","estado":"operativo","texto":"Funcionando"},{"canal":"Atención","estado":"operativo","texto":"Correo activo"}]', 'Canales de la página de mantenimiento, en el orden en que se ven');

-- Logísticas (LoEntrego es la 1)
INSERT INTO logisticas (nombre) VALUES ('LoEntrego');

-- Usuarios de prueba (los mismos de la demo). ¡Cambiar las claves en producción!
INSERT INTO usuarios (rol, usuario, clave_hash, nombre, celular, correo, logistica_id, puede_liquidar) VALUES
  ('admin',      'admin',      crypt('admin123',  gen_salt('bf')), 'Administrador general', '3000000001', 'admin@loentrego.com',   1,    true),
  ('sistema',    'sistema',    crypt('sistema123', gen_salt('bf')), 'Cuenta técnica',        '3000000002', 'dev@loentrego.com',     NULL, false),
  ('comercio',   'demo',       crypt('demo123',   gen_salt('bf')), 'Tienda Demo',           '3001112233', 'demo@ejemplo.com',      NULL, false),
  ('repartidor', 'repartidor', crypt('reparto123', gen_salt('bf')), 'Carlos Repartidor',    '3104445566', 'carlos@ejemplo.com',    NULL, false),
  -- Usuario técnico (admin de LoEntrego, puede liquidar) para recorrer todo el sistema. Su clave NO está
  -- escrita aquí: solo su hash bcrypt. Es la misma clave del acceso técnico de mantenimiento.
  ('admin',      'tecnico',    '$2a$12$WkW6b9kSLQ4XgjR0AHbm/.u/kUSQGzenwoI/0Bz3tHH5/K8j9ICHW', 'Equipo técnico', '3000000003', 'tecnico@loentrego.com', 1, true);

INSERT INTO repartidores (usuario_id, documento, prefijo, contacto_emergencia_nombre, contacto_emergencia_celular)
SELECT id, '1012345678', 'CRE', 'Contacto de prueba', '3109876543' FROM usuarios WHERE usuario = 'repartidor';

-- Zona de prueba: toda Bogotá para el repartidor de prueba (las reales se dibujan en el mapa)
INSERT INTO zonas (area_id, repartidor_id, nombre, contorno)
SELECT 1, u.id, 'Zona 1', a.contorno FROM usuarios u, areas a WHERE u.usuario = 'repartidor' AND a.id = 1;

INSERT INTO comercios (id, admin_id, zona_id, tipo, direccion, detalle)
SELECT c.id, a.id, 1, 'ecommerce', 'Calle 80 #15-20', 'Bodega' FROM usuarios c, usuarios a WHERE c.usuario = 'demo' AND a.usuario = 'admin';

COMMIT;
