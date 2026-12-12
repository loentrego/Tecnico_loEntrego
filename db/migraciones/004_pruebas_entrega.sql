-- =====================================================================
--  LoEntrego · Migración 4: prueba de entrega.
--  Al entregar, el repartidor toma tres fotos: el lugar, la persona que recibe y el pago (si había que cobrar),
--  y dice cómo le pagaron: efectivo o virtual (transferencia, Nequi, Daviplata…). Sin eso no se puede marcar entregado.
--  Las fotos se guardan como archivos en /srv/loentrego/fotos (no en la base); aquí va el nombre de cada archivo.
--  La corre actualizar.sh cuando esquema_version < 4. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

DO $$ BEGIN
  CREATE TYPE metodo_pago AS ENUM ('efectivo', 'virtual', 'ya_pagado');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE TABLE IF NOT EXISTS entrega_pruebas (
  pedido_id     uuid PRIMARY KEY REFERENCES pedidos(id) ON DELETE CASCADE,
  repartidor_id uuid NOT NULL REFERENCES usuarios(id),      -- quien tomó las fotos
  foto_lugar    text,                                       -- archivo en /srv/loentrego/fotos (AAAA-MM/…jpg)
  foto_persona  text,
  foto_pago     text,                                       -- vacío si el pedido ya estaba pagado
  metodo_pago   metodo_pago,                                -- se fija al confirmar la entrega
  actualizado   timestamptz NOT NULL DEFAULT now()
);

INSERT INTO esquema_version (version) VALUES (4) ON CONFLICT DO NOTHING;
COMMIT;
