-- =====================================================================
--  LoEntrego · Migración 8: cómo imprime cada comercio sus guías (Mi cuenta → Guías e impresión).
--  · guia_version: 'tinta' (blanco y negro) o 'color'.
--  · guia_columnas: 1 = una guía por página de 100 × 50 mm, una debajo de otra (impresoras térmicas de etiquetas);
--                   2 = hoja carta con dos columnas y líneas de corte (impresora normal).
--  Se guardan en la cuenta para que valgan en cualquier celular o computador con que entre el comercio.
--  La corre actualizar.sh cuando esquema_version < 8. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

ALTER TABLE comercios
  ADD COLUMN IF NOT EXISTS guia_version  text     NOT NULL DEFAULT 'tinta' CHECK (guia_version IN ('tinta', 'color')),
  ADD COLUMN IF NOT EXISTS guia_columnas smallint NOT NULL DEFAULT 2       CHECK (guia_columnas IN (1, 2));

INSERT INTO esquema_version (version) VALUES (8) ON CONFLICT DO NOTHING;
COMMIT;
