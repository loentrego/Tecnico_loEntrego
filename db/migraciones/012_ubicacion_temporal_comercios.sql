-- =====================================================================
--  LoEntrego · Migración 12: ubicación temporal de los comercios (para armar recorridos de recogida).
--  · ubicacion_comercio: el punto de recogida de cada comercio, tal como lo devolvió Google al ubicar su dirección.
--    Se guarda máximo 30 días (lo que permite Google para guardar coordenadas); al vencer se borra y, si hace
--    falta, se vuelve a consultar. Si el comercio cambia la dirección, el punto viejo no se usa.
--  · Las direcciones de los clientes siguen sin coordenadas guardadas.
--  La corre actualizar.sh cuando esquema_version < 12. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;
CREATE TABLE IF NOT EXISTS ubicacion_comercio (
  comercio_id uuid PRIMARY KEY REFERENCES comercios(id) ON DELETE CASCADE,
  direccion   text NOT NULL,                                      -- la dirección que se ubicó (si cambia, se vuelve a ubicar)
  lat         double precision NOT NULL CHECK (lat BETWEEN -90 AND 90),
  lon         double precision NOT NULL CHECK (lon BETWEEN -180 AND 180),
  guardado    timestamptz NOT NULL DEFAULT now()                  -- se borra a los 30 días
);
CREATE INDEX IF NOT EXISTS ubicacion_comercio_guardado_idx ON ubicacion_comercio (guardado);
INSERT INTO esquema_version (version) VALUES (12) ON CONFLICT DO NOTHING;
COMMIT;
