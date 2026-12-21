-- =====================================================================
--  LoEntrego · Migración 7: una sola regla para "el día".
--  Todo lo que dice hoy, semana, mes… se mide en jornadas (2:00 a. m. a 2:00 a. m., hora de Bogotá), con jornada_de.
--  Antes algunas vistas usaban el día del calendario (dia_de) y la semana desde el lunes, mientras la API usaba
--  jornadas y los últimos 7 días: un pedido de la 1:00 a. m. contaba en un día distinto según dónde se mirara.
--  · Las vistas del panel pasan a jornada_de; los periodos son las últimas N jornadas contando hoy (como la API).
--  · Los índices por día pasan a la jornada (las consultas filtran por jornada_de(creado)).
--  La corre actualizar.sh cuando esquema_version < 7. Para una base nueva no hace falta: esquema.sql ya lo trae.
-- =====================================================================
\set ON_ERROR_STOP on
BEGIN;

DROP INDEX IF EXISTS pedidos_comercio_dia_idx;
DROP INDEX IF EXISTS pedidos_dia_idx;
CREATE INDEX IF NOT EXISTS pedidos_comercio_jornada_idx ON pedidos (comercio_id, jornada_de(creado));
CREATE INDEX IF NOT EXISTS pedidos_jornada_creado_idx ON pedidos (jornada_de(creado));

CREATE OR REPLACE VIEW v_resumen_diario AS
SELECT jornada_de(creado) AS dia,
       count(*)                                         AS pedidos,
       count(*) FILTER (WHERE estado = 'entregado')     AS entregados,
       count(*) FILTER (WHERE estado = 'no_entregado')  AS no_entregados,
       count(*) FILTER (WHERE estado NOT IN ('entregado', 'no_entregado', 'cancelado')) AS activos,
       round(100.0 * count(*) FILTER (WHERE estado = 'entregado') / nullif(count(*) FILTER (WHERE estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       sum(cobro) FILTER (WHERE estado = 'entregado')   AS recaudo,
       sum(tarifa) FILTER (WHERE estado = 'entregado')  AS ingresos_envio
FROM pedidos
GROUP BY jornada_de(creado);

-- Por repartidor
CREATE OR REPLACE VIEW v_repartidores AS
SELECT r.usuario_id AS repartidor_id, u.nombre, u.estado,
       count(p.id) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = r.usuario_id)    AS entregas,
       count(p.id) FILTER (WHERE p.estado = 'no_entregado' AND p.repartidor_entrega_id = r.usuario_id) AS no_entregas,
       count(p.id) FILTER (WHERE p.estado NOT IN ('entregado', 'no_entregado', 'cancelado'))         AS activos
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id
LEFT JOIN pedidos p ON r.usuario_id IN (p.repartidor_recoge_id, p.repartidor_entrega_id)
GROUP BY r.usuario_id, u.nombre, u.estado;

-- Por comercio
CREATE OR REPLACE VIEW v_comercios AS
SELECT c.id AS comercio_id, u.nombre, c.tipo, u.estado,
       c.admin_id, a.nombre AS admin, l.nombre AS logistica,
       count(p.id)                                       AS pedidos,
       count(p.id) FILTER (WHERE p.estado = 'entregado') AS entregados,
       max(p.creado)                                     AS ultimo_pedido,
       coalesce(sum(p.cobro) FILTER (WHERE p.estado = 'entregado'), 0) AS recaudo
FROM comercios c
JOIN usuarios u ON u.id = c.id
JOIN usuarios a ON a.id = c.admin_id
JOIN logisticas l ON l.id = a.logistica_id
LEFT JOIN pedidos p ON p.comercio_id = c.id
GROUP BY c.id, u.nombre, u.estado, a.nombre, l.nombre;

-- Carga de cada repartidor, solo con los pedidos (no hay capacidad guardada): sus pedidos al día
-- (promedio de 30 días) frente al promedio de todos los repartidores. carga_pct > 100 = lleva más
-- que el promedio; muy por encima es señal de repartir distinto o sumar un repartidor.
CREATE OR REPLACE VIEW v_carga_repartidores AS
WITH dias AS (
  SELECT r.id AS repartidor_id, jornada_de(p.creado) AS dia, count(DISTINCT p.id) AS n   -- recoger y entregar cuentan como carga
  FROM pedidos p
  CROSS JOIN LATERAL (VALUES (p.repartidor_recoge_id), (p.repartidor_entrega_id)) r(id)
  WHERE r.id IS NOT NULL AND jornada_de(p.creado) > jornada_de(now()) - 30
  GROUP BY 1, 2
), prom AS (
  SELECT repartidor_id, avg(n) AS promedio,
         sum(n) FILTER (WHERE dia = jornada_de(now())) AS hoy
  FROM dias GROUP BY 1
)
SELECT r.usuario_id AS repartidor_id, u.nombre,
       coalesce(pr.hoy, 0)::int AS pedidos_hoy,
       round(coalesce(pr.promedio, 0), 1) AS pedidos_dia_promedio,
       round(100 * coalesce(pr.promedio, 0) / nullif((SELECT avg(promedio) FROM prom), 0)) AS carga_pct
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id AND u.estado = 'activo'
LEFT JOIN prom pr ON pr.repartidor_id = r.usuario_id;

-- Liquidaciones pendientes: lo cerrado que todavía no se ha liquidado, por jornada (el admin lo ve en Liquidación)
CREATE OR REPLACE VIEW v_por_liquidar_repartidor AS
WITH t AS (
  SELECT repartidor_entrega_id AS repartidor_id, jornada_de(cerrado_en) AS jornada,
         (estado = 'entregado')::int AS entregas, (estado = 'no_entregado')::int AS no_entregas, 0 AS recogidas,
         CASE WHEN estado = 'entregado' THEN cobro ELSE 0 END AS cobro
    FROM pedidos WHERE estado IN ('entregado', 'no_entregado') AND NOT liquidado_entrega
  UNION ALL
  SELECT repartidor_recoge_id, jornada_de(cerrado_en), 0, 0, 1, 0
    FROM pedidos WHERE estado IN ('entregado', 'no_entregado') AND NOT liquidado_recoge AND repartidor_recoge_id <> repartidor_entrega_id
), pago AS (
  SELECT (SELECT (valor #>> '{}')::numeric FROM ajustes WHERE clave = 'pago_entrega') AS e,
         (SELECT (valor #>> '{}')::numeric FROM ajustes WHERE clave = 'pago_recogida') AS r
)
SELECT t.repartidor_id, u.nombre, t.jornada, sum(t.entregas)::int AS entregados, sum(t.no_entregas)::int AS no_entregados,
       sum(t.recogidas)::int AS recogidos, sum(t.cobro) AS cobrado,
       sum(t.entregas) * pago.e + (sum(t.no_entregas) + sum(t.recogidas)) * pago.r AS pago,
       sum(t.cobro) - sum(t.entregas) * pago.e - (sum(t.no_entregas) + sum(t.recogidas)) * pago.r AS monto
FROM t JOIN usuarios u ON u.id = t.repartidor_id, pago
GROUP BY t.repartidor_id, u.nombre, t.jornada, pago.e, pago.r;

CREATE OR REPLACE VIEW v_por_liquidar_comercio AS
SELECT p.comercio_id, u.nombre, jornada_de(p.cerrado_en) AS jornada, count(*)::int AS pedidos, sum(p.cobro - p.tarifa) AS monto
FROM pedidos p JOIN usuarios u ON u.id = p.comercio_id
WHERE p.estado = 'entregado' AND NOT p.liquidado_comercio
GROUP BY p.comercio_id, u.nombre, jornada_de(p.cerrado_en);

-- =====================================================================
--  12. MÉTRICAS (se calculan en vivo desde los pedidos: no hay tablas de métricas)
--  Los pedidos ya son el historial. Cada periodo es una fecha "desde" en hora de Bogotá.
--  Si algún día hiciera falta más velocidad: una vista materializada por día que arma Postgres.
-- =====================================================================
CREATE OR REPLACE VIEW periodos AS
SELECT * FROM (VALUES
  ('dia',       1, jornada_de(now())),                -- la jornada de hoy (2:00 a. m. a 2:00 a. m.)
  ('semana',    2, jornada_de(now()) - 6),            -- las últimas 7 jornadas, contando hoy (igual que la API)
  ('mes',       3, jornada_de(now()) - 29),           -- las últimas 30
  ('6m',        4, jornada_de(now()) - 181),          -- las últimas 182
  ('anio',      5, jornada_de(now()) - 364),          -- las últimas 365
  ('historico', 6, '-infinity'::date)
) AS t (periodo, orden, desde);

-- Métricas de cada comercio por periodo
CREATE OR REPLACE VIEW v_metricas_comercio AS
SELECT p.comercio_id, pe.periodo, pe.orden,
       count(*)::int                                         AS pedidos,
       count(*) FILTER (WHERE p.estado = 'entregado')::int    AS entregados,
       count(*) FILTER (WHERE p.estado = 'no_entregado')::int AS no_entregados,
       count(*) FILTER (WHERE p.estado = 'cancelado')::int    AS cancelados,
       round(100.0 * count(*) FILTER (WHERE p.estado = 'entregado')
             / nullif(count(*) FILTER (WHERE p.estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       coalesce(sum(p.cobro)  FILTER (WHERE p.estado = 'entregado'), 0) AS recaudo,
       coalesce(sum(p.tarifa) FILTER (WHERE p.estado = 'entregado'), 0) AS tarifas,
       round(avg(extract(epoch FROM p.cerrado_en - p.en_camino_en) / 60) FILTER (WHERE p.estado = 'entregado')) AS minutos_promedio
FROM periodos pe
JOIN pedidos p ON jornada_de(p.creado) >= pe.desde
GROUP BY p.comercio_id, pe.periodo, pe.orden;

-- Métricas de cada repartidor por periodo, por ahora solo de entrega (los pedidos que le tocaba entregar)
CREATE OR REPLACE VIEW v_metricas_repartidor AS
SELECT p.repartidor_entrega_id AS repartidor_id, pe.periodo, pe.orden,
       count(*)::int                                         AS para_entregar,
       count(*) FILTER (WHERE p.estado = 'entregado')::int    AS entregados,
       count(*) FILTER (WHERE p.estado = 'no_entregado')::int AS no_entregados,
       round(100.0 * count(*) FILTER (WHERE p.estado = 'entregado')
             / nullif(count(*) FILTER (WHERE p.estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       coalesce(sum(p.cobro) FILTER (WHERE p.estado = 'entregado'), 0) AS cobrado,
       round(avg(extract(epoch FROM p.cerrado_en - p.en_camino_en) / 60) FILTER (WHERE p.estado = 'entregado')) AS minutos_promedio
FROM periodos pe
JOIN pedidos p ON jornada_de(p.creado) >= pe.desde AND p.repartidor_entrega_id IS NOT NULL
GROUP BY p.repartidor_entrega_id, pe.periodo, pe.orden;

INSERT INTO esquema_version (version) VALUES (7) ON CONFLICT DO NOTHING;
COMMIT;
