-- =====================================================================
--  LoEntrego · Datos iniciales (catálogos y usuarios de prueba)
--  Correr después de esquema.sql:  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f db/semilla.sql
--  Las zonas (polígonos) se cargan con el SQL que genera el panel
--  (window.LEMapa.sql()) o con ogr2ogr: ver frontend_admin/docs/zonas-geojson-postgis.md
-- =====================================================================
BEGIN;

-- Áreas de cobertura con su tarifa de envío (hoy $10.000 en las tres)
INSERT INTO areas (id, nombre, tarifa) VALUES
  ('bogota', 'Bogotá', 10000),
  ('funza',  'Funza',  10000),
  ('soacha', 'Soacha', 10000);

-- Lo que muestra la página de mantenimiento
INSERT INTO estado_canales (canal, estado, texto, orden) VALUES
  ('App LoEntrego', 'ok', 'Activa', 1),
  ('Página web',    'ok', 'Activa', 2),
  ('Operación',     'ok', 'Funcionando', 3),
  ('Atención',      'ok', 'Correo activo', 4);

INSERT INTO ajustes (clave, valor, descripcion) VALUES
  ('pago_entrega',       '5000',                     'Pago al repartidor por pedido entregado (COP)'),
  ('pago_recogida',      '3000',                     'Pago al repartidor por pedido recogido y no entregado (COP)'),
  ('horario_operacion',  '{"desde":"07:00","hasta":"19:00","dias":[1,2,3,4,5,6]}', 'Horario de recogidas y entregas'),
  ('correos',   '{"ventas":"ventas@loentrego.com","soporte":"soporte@loentrego.com","tecnologia":"dev@loentrego.com","general":"contacto@loentrego.com"}', 'Correos de la página de Contacto'),
  ('telefonos', '{"general":null,"ventas":null}', 'Teléfonos de contacto (por ahora sin número)'),
  ('redes',     '{"instagram":"https://instagram.com/loentrego","facebook":"https://facebook.com/loentrego"}', 'Redes sociales');

-- Usuarios de prueba (los mismos de la demo). ¡Cambiar las claves en producción!
INSERT INTO usuarios (rol, usuario, clave_hash, nombre, celular) VALUES
  ('admin',      'admin',      crypt('admin123',  gen_salt('bf')), 'Administrador general', NULL),
  ('sistema',    'sistema',    crypt('sistema123', gen_salt('bf')), 'Cuenta técnica',        NULL),
  ('comercio',   'demo',       crypt('demo123',   gen_salt('bf')), 'Tienda Demo',           '3001112233'),
  ('repartidor', 'repartidor', crypt('reparto123', gen_salt('bf')), 'Carlos Repartidor',    '3104445566');

INSERT INTO comercios (id, tipo, direccion, detalle)   -- zona_id: se pone cuando se carguen las zonas
SELECT id, 'ecommerce', 'Calle 80 #15-20', 'Bodega' FROM usuarios WHERE usuario = 'demo';

INSERT INTO repartidores (usuario_id, documento, prefijo, contacto_emergencia_nombre, contacto_emergencia_celular)
SELECT id, '1012345678', 'CRE', 'Contacto de prueba', '3109876543' FROM usuarios WHERE usuario = 'repartidor';

COMMIT;
