-- =====================================================================
--  LoEntrego · Esquema de base de datos (PostgreSQL 16 + PostGIS 3)
--
--  Un solo esquema para todo el ecosistema:
--    web (formularios) · AppWeb (comercios y repartidores) · panel admin
--    · página de mantenimiento · métricas de redes.
--
--  Cómo correrlo (base vacía):
--    psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f db/esquema.sql
--
--  Convenciones
--    · Nombres en español, en minúscula y con guion bajo.
--    · Llaves: uuid (gen_random_uuid) salvo catálogos pequeños con texto estable
--      (áreas, zonas) que ya usan los frontends.
--    · Dinero en pesos colombianos como decimal: numeric(12,2) (hasta $9.999 millones, con centavos)
--    · Fechas con zona horaria (timestamptz). La operación es en America/Bogota.
--    · Coordenadas WGS84 (SRID 4326). Puntos como geography; polígonos como geometry.
--    · Cada tabla guarda cuándo se creó (creado). Lo que se edita o se borra después lo registra
--      auditoria sola, con triggers: quién, a qué hora, qué cambió (antes y después). No hay "actualizado".
-- =====================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- gen_random_uuid(), hash de claves
CREATE EXTENSION IF NOT EXISTS citext;     -- usuario y correo sin distinguir mayúsculas
CREATE EXTENSION IF NOT EXISTS postgis;    -- contornos de áreas y zonas

SET TIME ZONE 'America/Bogota';

-- =====================================================================
--  0. Tipos (valores cerrados que comparten los frontends)
-- =====================================================================

-- Roles de quien entra a la AppWeb o al panel
CREATE TYPE rol_usuario AS ENUM ('admin', 'comercio', 'repartidor', 'sistema');   -- sistema: panel técnico del servidor

-- Ciclo de vida del pedido (igual que ESTADOS en AppWeb/Scripts-app.js)
-- por_recoger → en_camino → entregado; o en_camino → no_entregado (se devuelve); o por_recoger → cancelado
CREATE TYPE estado_pedido AS ENUM ('por_recoger', 'en_camino', 'entregado', 'no_entregado', 'cancelado');

-- Motivos de "No entregado" (igual que MOTIVOS en AppWeb)
-- Lo que se sale del proceso normal (pedido_eventos); lo puede reportar el comercio, el repartidor o el admin
CREATE TYPE motivo_evento AS ENUM ('no_contesta', 'ausente', 'direccion', 'rechazado', 'comercio_cerrado', 'paquete_no_listo', 'paquete_danado', 'otro');

CREATE TYPE tipo_comercio AS ENUM ('comercio', 'ecommerce', 'sector_publico');
-- Estado de cualquier cuenta (comercio, repartidor o admin):
--   activo   → usa todo
--   pausado  → puede entrar, pero no crea ni recibe pedidos
--   retirado → no puede entrar (la cuenta no se borra: el historial se conserva)
CREATE TYPE estado_usuario AS ENUM ('activo', 'pausado', 'retirado');


CREATE TYPE estado_solicitud AS ENUM ('nueva', 'contactada', 'convertida', 'descartada');
CREATE TYPE estado_liquidacion AS ENUM ('borrador', 'aprobada', 'pagada', 'anulada');
CREATE TYPE estado_canal AS ENUM ('ok', 'warn', 'fail');   -- igual que la página de mantenimiento

-- =====================================================================
--  Utilidades
-- =====================================================================
-- Día en Bogotá de una fecha y hora (no depende de la zona horaria del servidor)
CREATE FUNCTION dia_de(t timestamptz) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT (t AT TIME ZONE 'America/Bogota')::date $$;

-- =====================================================================
--  1. USUARIOS Y ACCESO
-- =====================================================================
CREATE TABLE usuarios (
  -- Llaves
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Lo que escribe la persona
  usuario         citext NOT NULL UNIQUE,                      -- con lo que entra (demo, repartidor, admin…)
  clave_hash      text NOT NULL,                               -- crypt(clave, gen_salt('bf')) o argon2 desde el backend
  nombre          text NOT NULL,                               -- nombre del comercio, del repartidor o del admin
  celular         text CHECK (celular ~ '^3[0-9]{9}$'),        -- celular colombiano, solo dígitos
  correo          citext UNIQUE,
  -- Lo que pone el sistema
  rol             rol_usuario NOT NULL,
  estado          estado_usuario NOT NULL DEFAULT 'activo',    -- el único estado: comercios y repartidores no tienen otro
  creado          timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX usuarios_nombre_idx ON usuarios (lower(nombre));

-- Comercios y repartidores no repiten nombre, celular, correo ni fechas: todo eso está en usuarios.

-- Sesiones: un registro por dispositivo con su token de refresco (se guarda el hash, nunca el token).
-- Todas las sesiones de todos (también la de sistema) se cierran a las 2:00 a. m. hora de Colombia:
-- vale hasta la primera 2:00 a. m. después de creada. No se guarda "expira": sale de creado.
-- Sesión válida:  revocado_en IS NULL AND now() < cierre_sesion(creado)
CREATE FUNCTION cierre_sesion(creado timestamptz) RETURNS timestamptz LANGUAGE sql IMMUTABLE AS $$
  SELECT (date_trunc('day', creado AT TIME ZONE 'America/Bogota') + interval '2 hours'
          + CASE WHEN (creado AT TIME ZONE 'America/Bogota')::time >= time '02:00' THEN interval '1 day' ELSE interval '0' END)
         AT TIME ZONE 'America/Bogota'
$$;
CREATE TABLE sesiones (
  -- Llaves
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  usuario_id   uuid NOT NULL REFERENCES usuarios(id) ON DELETE CASCADE,
  -- Lo que pone el sistema
  token_hash   text NOT NULL UNIQUE,
  dispositivo  text,
  ip           inet,
  creado       timestamptz NOT NULL DEFAULT now(),
  revocado_en  timestamptz                          -- la cerró alguien antes de las 2:00 a. m. (Salir, cuenta pausada, cambio de clave)
);
CREATE INDEX sesiones_usuario_idx ON sesiones (usuario_id) WHERE revocado_en IS NULL;

-- Intentos de ingreso (para bloquear fuerza bruta y para auditoría)
CREATE TABLE intentos_ingreso (
  -- Llaves
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  -- Lo que escribe la persona
  usuario   citext NOT NULL,
  -- Lo que pone el sistema
  exitoso   boolean NOT NULL,
  ip        inet,
  ocurrido  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX intentos_ingreso_idx ON intentos_ingreso (usuario, ocurrido DESC);

-- =====================================================================
--  2. TERRITORIO (PostGIS)
-- =====================================================================
-- Áreas de cobertura: cada lugar donde opera LoEntrego (hoy Bogotá, Funza y Soacha).
-- Para crecer a otra ciudad o municipio se agrega una fila. La tarifa es la de hoy:
-- cada pedido guarda la suya al crearse, así que cambiarla no altera el historial.
CREATE TABLE areas (
  -- Llaves
  id            integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,   -- 1 Bogotá, 2 Funza, 3 Soacha…
  -- Lo que escribe la persona
  nombre        text NOT NULL,
  tarifa        numeric(12,2) NOT NULL CHECK (tarifa >= 0), -- envío en pesos
  activa        boolean NOT NULL DEFAULT true,        -- si hay cobertura
  contorno      geometry(MultiPolygon, 4326)          -- límite del área (PostGIS)
);
CREATE INDEX areas_contorno_idx ON areas USING gist (contorno);

-- =====================================================================
--  3. REPARTIDORES
-- =====================================================================
CREATE TABLE repartidores (
  -- Llaves
  usuario_id                   uuid PRIMARY KEY REFERENCES usuarios(id), -- 1 a 1 con su usuario
  -- Lo que escribe la persona
  documento                    text NOT NULL UNIQUE CHECK (documento ~ '^[0-9]{6,10}$'), -- cédula de ciudadanía (la única que se acepta); no se valida contra ningún sistema
  contacto_emergencia_nombre   text NOT NULL,                  -- a quién llamar si le pasa algo
  contacto_emergencia_celular  text NOT NULL CHECK (contacto_emergencia_celular ~ '^3[0-9]{9}$'),
  -- Lo que pone el sistema
  prefijo                      char(3) UNIQUE CHECK (prefijo ~ '^[A-Z]{3}$' AND prefijo <> 'LOE'), -- código de sus guías: CRE-0000001 (lo asigna el backend al activarlo)
  contador_pedidos             int NOT NULL DEFAULT 0 CHECK (contador_pedidos BETWEEN 0 AND 9999999) -- último número usado en sus guías
);   -- nombre, celular, correo y fechas: en usuarios

-- =====================================================================
--  4. ZONAS (editables en el panel: Mapa → Zonas de reparto)
-- =====================================================================
-- Cada zona tiene un solo repartidor (un repartidor puede tener varias zonas).
-- El contorno es un polígono PostGIS: todos sus puntos van en una sola columna;
-- el panel lo envía y lo recibe como GeoJSON (ST_GeomFromGeoJSON / ST_AsGeoJSON).
CREATE TABLE zonas (
  -- Llaves
  id                integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,   -- el panel puede mandar el suyo al importar
  area_id           integer NOT NULL REFERENCES areas(id),
  repartidor_id     uuid NOT NULL REFERENCES repartidores(usuario_id),
  -- Lo que escribe la persona
  nombre            text NOT NULL,
  contorno          geometry(MultiPolygon, 4326) NOT NULL,
  activa            boolean NOT NULL DEFAULT true           -- inactiva: no recibe pedidos (solo la cuenta de sistema la cambia)
);   -- se borra sin archivar: nada la nombra (el pedido guarda el repartidor) y el historial queda en auditoria
CREATE INDEX zonas_contorno_idx ON zonas USING gist (contorno);
CREATE INDEX zonas_repartidor_idx ON zonas (repartidor_id);

-- Solo la cuenta de sistema activa o desactiva zonas y áreas (el admin edita zonas, pero no las apaga).
-- Quién: app.usuario_id, que el backend pone en cada transacción; vacío = proceso interno.
CREATE FUNCTION solo_sistema_activa() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE quien uuid := nullif(current_setting('app.usuario_id', true), '')::uuid;
BEGIN
  IF (TG_OP = 'INSERT' AND NOT NEW.activa) OR (TG_OP = 'UPDATE' AND NEW.activa IS DISTINCT FROM OLD.activa) THEN
    IF quien IS NOT NULL AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = quien AND rol = 'sistema') THEN
      RAISE EXCEPTION 'Solo la cuenta de sistema puede activar o desactivar % ', TG_TABLE_NAME;
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_zonas_activa BEFORE INSERT OR UPDATE ON zonas FOR EACH ROW EXECUTE FUNCTION solo_sistema_activa();
CREATE TRIGGER t_areas_activa BEFORE INSERT OR UPDATE ON areas FOR EACH ROW EXECUTE FUNCTION solo_sistema_activa();

-- =====================================================================
--  5. COMERCIOS
-- =====================================================================
-- Punto de recogida: cada comercio tiene uno y el repartidor recoge aquí.
-- zona_id: la zona donde cae su dirección (el backend la ubica con zona_para_punto, sin guardar coordenadas).
-- Si se redibujan o borran zonas, el backend vuelve a ubicar los comercios afectados.
CREATE TABLE comercios (
  -- Llaves
  id         uuid PRIMARY KEY REFERENCES usuarios(id),   -- el mismo id de su cuenta de acceso (une las dos tablas); no se guarda dueño ni responsable
  zona_id    integer REFERENCES zonas(id),            -- vacío mientras no haya zonas
  -- Lo que escribe la persona
  tipo       tipo_comercio NOT NULL DEFAULT 'comercio',
  direccion  text NOT NULL,
  detalle    text                                        -- local, bodega, piso, a quién preguntar
);   -- nombre comercial, celular, correo y fechas: en usuarios

-- =====================================================================
--  6. PEDIDOS (el corazón)
-- =====================================================================
CREATE SEQUENCE pedidos_codigo_seq START 1001;

-- La persona (comercio) llena el formulario "Nuevo pedido" de la AppWeb. Al crearlo, el backend pone:
--   · repartidor_recoge_id: el de la zona del comercio (comercios.zona_id), que lo recoge.
--   · repartidor_entrega_id y tarifa: con zona_para_punto() sobre la dirección del destinatario
--     (sin guardar coordenadas), el de esa zona y la tarifa de su área.
-- Pueden ser el mismo repartidor o dos distintos: no hay ninguna regla entre ellos.
CREATE TABLE pedidos (
  -- Llaves
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  codigo                 text NOT NULL UNIQUE CHECK (codigo ~ '^[A-Z]{3}-[0-9]{7}$'), -- número de guía: lo arma la base al registrar el pedido (CRE-0000042)
  comercio_id            uuid NOT NULL REFERENCES comercios(id), -- quien lo creó (el comercio es su propia cuenta)
  repartidor_recoge_id   uuid REFERENCES repartidores(usuario_id), -- lo recoge en el comercio
  repartidor_entrega_id  uuid REFERENCES repartidores(usuario_id), -- lo lleva al destinatario (puede ser el mismo)
  -- Lo que escribe la persona
  destinatario_nombre    text NOT NULL,
  destinatario_telefono  text NOT NULL CHECK (destinatario_telefono ~ '^[0-9]{7,10}$'),
  direccion              text NOT NULL,
  notas                  text,
  cobro                  numeric(12,2) NOT NULL DEFAULT 0 CHECK (cobro >= 0), -- contraentrega; 0 = ya pagado
  -- Lo que pone el sistema
  tarifa                 numeric(12,2) NOT NULL CHECK (tarifa >= 0), -- envío congelado al crear
  fuera_de_zona          boolean NOT NULL DEFAULT false,         -- la dirección cayó en un hueco: se usó la zona más cercana
  estado                 estado_pedido NOT NULL DEFAULT 'por_recoger', -- solo avanza en orden (lo valida la base); quién y cuándo: auditoria
  creado                 timestamptz NOT NULL DEFAULT now(),     -- se entrega al día siguiente
  cerrado_en             timestamptz,                            -- cuando llega a entregado/no_entregado/cancelado (con esto se liquida)
  CHECK (estado IN ('por_recoger', 'cancelado') OR repartidor_recoge_id IS NOT NULL),
  CHECK (estado <> 'entregado' OR repartidor_entrega_id IS NOT NULL)
);
CREATE INDEX pedidos_comercio_idx   ON pedidos (comercio_id, creado DESC);
CREATE INDEX pedidos_comercio_dia_idx ON pedidos (comercio_id, dia_de(creado));
CREATE INDEX pedidos_recoge_idx     ON pedidos (repartidor_recoge_id, cerrado_en) WHERE repartidor_recoge_id IS NOT NULL;
CREATE INDEX pedidos_entrega_idx    ON pedidos (repartidor_entrega_id, cerrado_en) WHERE repartidor_entrega_id IS NOT NULL;
CREATE INDEX pedidos_cierre_com_idx ON pedidos (comercio_id, cerrado_en) WHERE cerrado_en IS NOT NULL;
CREATE INDEX pedidos_activos_idx    ON pedidos (estado) WHERE estado IN ('por_recoger', 'en_camino');
CREATE INDEX pedidos_dia_idx        ON pedidos (dia_de(creado));

-- Eventos: todo lo que se sale del proceso normal de un pedido, lo reporte quien lo reporte
-- (comercio, repartidor o admin): quién avisó, por qué, su nota y cuándo. Cada intento de entrega
-- que falla queda aquí, así que los intentos de un pedido son sus eventos. El estado no va aquí:
-- está en pedidos (y sus cambios, con quién y cuándo, en auditoria).
CREATE TABLE pedido_eventos (
  -- Llaves
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  pedido_id   uuid NOT NULL REFERENCES pedidos(id) ON DELETE CASCADE,
  usuario_id  uuid NOT NULL REFERENCES usuarios(id),             -- quién lo reporta
  -- Lo que escribe la persona
  motivo      motivo_evento NOT NULL,
  nota        text,                                              -- lo que escribió quien lo reporta
  -- Lo que pone el sistema
  ocurrido    timestamptz NOT NULL DEFAULT now()                 -- cuándo se reportó
);
CREATE INDEX pedido_eventos_idx ON pedido_eventos (pedido_id, ocurrido);

-- Asignaciones (dato auxiliar): cada vez que cambia quién recoge o quién entrega un pedido queda
-- quién lo tenía, a quién pasó, a qué hora y quién lo hizo. Los vigentes son los de pedidos.
CREATE TABLE asignaciones (
  -- Llaves
  id                   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  pedido_id            uuid NOT NULL REFERENCES pedidos(id) ON DELETE CASCADE,
  repartidor_anterior  uuid REFERENCES repartidores(usuario_id), -- quién lo tenía (null = primera asignación)
  repartidor_nuevo     uuid NOT NULL REFERENCES repartidores(usuario_id), -- a quién pasó
  hecho_por            uuid REFERENCES usuarios(id),             -- quién lo cambió (null = sistema)
  -- Lo que pone el sistema
  tarea                text NOT NULL CHECK (tarea IN ('recoger', 'entregar')),
  ocurrido             timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX asignaciones_idx ON asignaciones (pedido_id, ocurrido);

-- Evidencia: foto de la entrega o, si no se pudo entregar, de la fachada. Sin firmas.
-- Son los únicos archivos que maneja LoEntrego por ahora.
-- La imagen vive en el almacenamiento de objetos; aquí va su ficha.
CREATE TABLE evidencias (
  -- Llaves
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  pedido_id   uuid NOT NULL REFERENCES pedidos(id) ON DELETE CASCADE,
  subido_por  uuid REFERENCES usuarios(id),                      -- el repartidor que la tomó
  -- Lo que pone el sistema
  llave       text NOT NULL UNIQUE,                              -- ruta en el almacenamiento (p. ej. evidencias/2026/11/91ab.jpg)
  creado      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX evidencias_pedido_idx ON evidencias (pedido_id);

-- =====================================================================
--  7. DINERO: liquidación de comercios y de repartidores (panel admin → Liquidación)
--  Una liquidación es un corte: entran los pedidos que se cerraron (cerrado_en) después del corte
--  anterior y hasta el momento de esta (creado). Los montos no se guardan: salen de los pedidos
--  (cobro y tarifa) en v_liquidaciones_comercio y v_liquidaciones_repartidor. Una anulada no cuenta.
-- =====================================================================

-- Comercio: lo cobrado contraentrega menos las tarifas de envío
CREATE TABLE liquidaciones_comercio (
  -- Llaves
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  comercio_id    uuid NOT NULL REFERENCES comercios(id),
  hecha_por      uuid REFERENCES usuarios(id),
  -- Lo que pone el sistema
  monto          numeric(12,2) NOT NULL DEFAULT 0,               -- cobrado menos envíos de los pedidos del corte (lo calcula la base); negativo = el comercio debe
  estado         estado_liquidacion NOT NULL DEFAULT 'aprobada', -- aprobada (por pagar) → pagada
  pagada_en      timestamptz,
  creado         timestamptz NOT NULL DEFAULT now()              -- el corte
);
CREATE INDEX liq_comercio_idx ON liquidaciones_comercio (comercio_id, creado) WHERE estado <> 'anulada';

-- El monto lo pone la base al hacer el corte: lo cobrado menos los envíos de los pedidos entregados
-- que se cerraron desde el corte anterior (sin contar los anulados) hasta ahora.
CREATE FUNCTION liquidacion_comercio_monto() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE desde timestamptz;
BEGIN
  SELECT coalesce(max(creado), '-infinity') INTO desde FROM liquidaciones_comercio
   WHERE comercio_id = NEW.comercio_id AND estado <> 'anulada';
  SELECT coalesce(sum(cobro - tarifa), 0) INTO NEW.monto FROM pedidos
   WHERE comercio_id = NEW.comercio_id AND estado = 'entregado' AND cerrado_en > desde AND cerrado_en <= NEW.creado;
  RETURN NEW;
END $$;
CREATE TRIGGER t_liq_comercio_monto BEFORE INSERT ON liquidaciones_comercio FOR EACH ROW EXECUTE FUNCTION liquidacion_comercio_monto();

-- Repartidor: $5.000 por cada pedido que entregó y $3.000 por cada uno que recogió y no entregó él
-- (quedó no entregado, o lo entregó otro). Si él mismo lo recoge y lo entrega, cobra solo la entrega.
-- Lo que debe entregar es el efectivo de sus entregas menos su pago.
CREATE TABLE liquidaciones_repartidor (
  -- Llaves
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  repartidor_id  uuid NOT NULL REFERENCES repartidores(usuario_id),
  hecha_por      uuid REFERENCES usuarios(id),
  -- Lo que pone el sistema (lo que entrega el repartidor se revisa a mano en bodega)
  pago_entrega   numeric(12,2) NOT NULL DEFAULT 5000,            -- valor vigente al liquidar (de ajustes): si cambia, lo pasado no cambia
  pago_recogida  numeric(12,2) NOT NULL DEFAULT 3000,
  estado         estado_liquidacion NOT NULL DEFAULT 'pagada',
  pagada_en      timestamptz,
  creado         timestamptz NOT NULL DEFAULT now()              -- el corte
);
CREATE INDEX liq_repartidor_idx ON liquidaciones_repartidor (repartidor_id, creado) WHERE estado <> 'anulada';

-- =====================================================================
--  8. CAPTACIÓN (web y enlaces del panel)
-- =====================================================================

-- Formulario "Únete" de la web (comercio, ubicación, celular, pedidos diarios, mensaje)
CREATE TABLE solicitudes_comercio (
  -- Llaves
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Lo que escribe la persona
  comercio         text NOT NULL,
  ubicacion        text NOT NULL,
  celular          text NOT NULL,
  pedidos_diarios  int CHECK (pedidos_diarios >= 0),
  mensaje          text,
  -- Lo que pone el sistema
  origen           text,                                        -- utm / página / referido
  ip               inet,
  estado           estado_solicitud NOT NULL DEFAULT 'nueva',
  creado           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX solicitudes_comercio_estado_idx ON solicitudes_comercio (estado, creado DESC);

-- Enlaces de registro que genera el panel: uno por persona (se habla con ella y se le envía)
CREATE TABLE enlaces_registro (
  -- Llaves
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creado_por   uuid NOT NULL REFERENCES usuarios(id),
  usado_por    uuid UNIQUE REFERENCES usuarios(id),              -- la cuenta que se creó con él (vacío = sin usar); se usa una sola vez
  -- Lo que escribe la persona
  rol          rol_usuario NOT NULL CHECK (rol IN ('comercio', 'repartidor', 'admin')), -- admin: solo lo genera la cuenta de sistema
  nota         text,
  -- Lo que pone el sistema
  token        text NOT NULL UNIQUE DEFAULT translate(encode(gen_random_bytes(18), 'base64'), '+/=', '-_'),
  vence        timestamptz NOT NULL DEFAULT now() + interval '24 hours', -- el panel los da por 24 h
  revocado_en  timestamptz,
  creado       timestamptz NOT NULL DEFAULT now()
);

-- =====================================================================
--  9. SISTEMA: estado de canales (página de mantenimiento), ajustes y auditoría
-- =====================================================================

-- Lo que muestra la página de mantenimiento (ESTADO en frontend-maintenance/Script.js)
CREATE TABLE estado_canales (
  -- Llaves
  canal        text PRIMARY KEY,                    -- 'App LoEntrego', 'Página web', 'Operación', 'Atención'
  -- Lo que escribe la persona
  estado       estado_canal NOT NULL DEFAULT 'ok',
  texto        text NOT NULL,
  orden        smallint NOT NULL DEFAULT 0
  -- Lo que pone el sistema
);

-- Mantenimientos programados desde el panel de sistema
CREATE TABLE mantenimientos (
  -- Llaves
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creado_por  uuid REFERENCES usuarios(id),
  -- Lo que escribe la persona
  sitios      text[] NOT NULL CHECK (sitios <@ ARRAY['web', 'app', 'admin'] AND cardinality(sitios) > 0),
  inicio      timestamptz NOT NULL,
  regreso     timestamptz,                                       -- "Regreso estimado" (data-regreso)
  mensaje     text,
  CHECK (regreso IS NULL OR regreso > inicio)
);

-- Ajustes generales: pagos al repartidor, horario, y los correos, teléfonos y redes que muestra la web
-- (se editan en el panel de sistema → Contacto y redes)
CREATE TABLE ajustes (
  -- Llaves
  clave        text PRIMARY KEY,                    -- 'correos', 'telefonos', 'redes', 'pago_entrega'…
  -- Lo que escribe la persona
  valor        jsonb NOT NULL,                      -- lo que se edita en el panel de sistema
  -- Lo que pone el sistema
  descripcion  text                                -- nota fija para quien lee la base; el panel no la toca
);

-- Auditoría: cada cambio de cualquier tipo (crear, editar, borrar) en las tablas de datos.
-- La llenan solos los triggers de la sección 13; el backend solo registra los ingresos ('ingresar').
-- Quién: el backend lo dice en cada transacción con  SET LOCAL app.usuario_id = '<uuid>'  (y app.ip);
-- si no lo dice, queda vacío = lo hizo el sistema. Al editar se guardan solo las columnas que cambiaron.
CREATE TABLE auditoria (
  -- Llaves
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  usuario_id   uuid REFERENCES usuarios(id),
  tabla        text NOT NULL,
  registro_id  text NOT NULL,
  -- Lo que pone el sistema
  accion       text NOT NULL CHECK (accion IN ('crear', 'editar', 'borrar', 'ingresar')),
  antes        jsonb,
  despues      jsonb,
  ip           inet,
  ocurrido     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX auditoria_registro_idx ON auditoria (tabla, registro_id, ocurrido DESC);
CREATE INDEX auditoria_usuario_idx ON auditoria (usuario_id, ocurrido DESC);

-- =====================================================================
--  10. FUNCIONES DE TERRITORIO Y AUTOASIGNACIÓN
-- =====================================================================

-- Zona para un punto: la que lo contiene o, si cae en un hueco, la más cercana.
-- Devuelve lo que necesita el pedido: el repartidor de la zona (si está activo) y la tarifa de su área.
-- Las coordenadas solo se usan aquí, en el momento: no se guardan.
CREATE FUNCTION zona_para_punto(lat double precision, lon double precision)
RETURNS TABLE (id integer, nombre text, dentro boolean, repartidor_id uuid, tarifa numeric) LANGUAGE sql STABLE AS $$
  WITH p AS (SELECT ST_SetSRID(ST_MakePoint(lon, lat), 4326) AS g),
  vivas AS (SELECT z.*, a.tarifa FROM zonas z JOIN areas a ON a.id = z.area_id AND a.activa WHERE z.activa),
  z AS (
    (SELECT v.id, v.nombre, true AS dentro, v.repartidor_id, v.tarifa FROM vivas v, p
      WHERE ST_Covers(v.contorno, p.g)
      ORDER BY v.id LIMIT 1)                               -- en un borde compartido, siempre la misma
    UNION ALL
    (SELECT v.id, v.nombre, false, v.repartidor_id, v.tarifa FROM vivas v, p
      WHERE NOT EXISTS (SELECT 1 FROM vivas v2 WHERE ST_Covers(v2.contorno, p.g))
      ORDER BY v.contorno <-> p.g LIMIT 1)
    LIMIT 1)
  SELECT z.id, z.nombre, z.dentro,
         (SELECT u.id FROM usuarios u WHERE u.id = z.repartidor_id AND u.estado = 'activo'),
         z.tarifa
  FROM z
$$;

-- Al registrar un pedido: el backend ya trae los repartidores y la tarifa.
-- La base arma el número de guía con el prefijo del que entrega (o, si no hay, del que recoge)
-- + su contador (CRE-0000042). Si no hay ninguno, sale con LOE + secuencia general.
CREATE FUNCTION pedido_al_crear() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE pre text; num int;
BEGIN
  IF NEW.estado <> 'por_recoger' THEN RAISE EXCEPTION 'Un pedido nuevo empieza en por_recoger'; END IF;
  IF NEW.codigo IS NULL THEN
    IF coalesce(NEW.repartidor_entrega_id, NEW.repartidor_recoge_id) IS NOT NULL THEN
      UPDATE repartidores SET contador_pedidos = contador_pedidos + 1
       WHERE usuario_id = coalesce(NEW.repartidor_entrega_id, NEW.repartidor_recoge_id) AND prefijo IS NOT NULL
       RETURNING prefijo, contador_pedidos INTO pre, num;   -- dos pedidos a la vez nunca reciben el mismo número
    END IF;
    IF pre IS NULL THEN pre := 'LOE'; num := nextval('pedidos_codigo_seq'); END IF;
    NEW.codigo := pre || '-' || lpad(num::text, 7, '0');
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_pedidos_crear BEFORE INSERT ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_al_crear();

-- Asignaciones automáticas
CREATE FUNCTION pedido_registrar() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.repartidor_recoge_id IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.repartidor_recoge_id IS DISTINCT FROM OLD.repartidor_recoge_id) THEN
    INSERT INTO asignaciones (pedido_id, tarea, repartidor_anterior, repartidor_nuevo, hecho_por)
    VALUES (NEW.id, 'recoger', CASE WHEN TG_OP = 'UPDATE' THEN OLD.repartidor_recoge_id END, NEW.repartidor_recoge_id,
            nullif(current_setting('app.usuario_id', true), '')::uuid);
  END IF;
  IF NEW.repartidor_entrega_id IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.repartidor_entrega_id IS DISTINCT FROM OLD.repartidor_entrega_id) THEN
    INSERT INTO asignaciones (pedido_id, tarea, repartidor_anterior, repartidor_nuevo, hecho_por)
    VALUES (NEW.id, 'entregar', CASE WHEN TG_OP = 'UPDATE' THEN OLD.repartidor_entrega_id END, NEW.repartidor_entrega_id,
            nullif(current_setting('app.usuario_id', true), '')::uuid);
  END IF;
  RETURN NULL;
END $$;
CREATE TRIGGER t_pedidos_registrar AFTER INSERT OR UPDATE ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_registrar();

-- El estado solo avanza en orden y los estados finales no se reabren. Al cerrar se marca cerrado_en.
--   por_recoger → en_camino | cancelado        en_camino → entregado | no_entregado
-- Un intento fallido no cambia el estado: se reporta en pedido_eventos y el pedido sigue en camino.
CREATE FUNCTION pedido_cambio_estado() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.estado IS NOT DISTINCT FROM OLD.estado THEN RETURN NEW; END IF;
  IF NOT ((OLD.estado = 'por_recoger' AND NEW.estado IN ('en_camino', 'cancelado'))
       OR (OLD.estado = 'en_camino'   AND NEW.estado IN ('entregado', 'no_entregado'))) THEN
    RAISE EXCEPTION 'Paso no válido en %: % → %', OLD.codigo, OLD.estado, NEW.estado;
  END IF;
  IF NEW.estado IN ('entregado', 'no_entregado', 'cancelado') THEN NEW.cerrado_en := now(); END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_pedidos_estado BEFORE UPDATE OF estado ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_cambio_estado();

-- =====================================================================
--  11. VISTAS PARA EL PANEL (Resumen, Comercios, Repartidores, Mapa)
-- =====================================================================

-- Resumen por día
CREATE VIEW v_resumen_diario AS
SELECT dia_de(creado) AS dia,
       count(*)                                         AS pedidos,
       count(*) FILTER (WHERE estado = 'entregado')     AS entregados,
       count(*) FILTER (WHERE estado = 'no_entregado')  AS no_entregados,
       count(*) FILTER (WHERE estado IN ('por_recoger', 'en_camino')) AS activos,
       round(100.0 * count(*) FILTER (WHERE estado = 'entregado') / nullif(count(*) FILTER (WHERE estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       sum(cobro) FILTER (WHERE estado = 'entregado')   AS recaudo,
       sum(tarifa) FILTER (WHERE estado = 'entregado')  AS ingresos_envio
FROM pedidos
GROUP BY dia_de(creado);

-- Por repartidor
CREATE VIEW v_repartidores AS
SELECT r.usuario_id AS repartidor_id, u.nombre, u.estado,
       count(p.id) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = r.usuario_id)    AS entregas,
       count(p.id) FILTER (WHERE p.estado = 'no_entregado' AND p.repartidor_entrega_id = r.usuario_id) AS no_entregas,
       count(p.id) FILTER (WHERE p.estado IN ('por_recoger', 'en_camino'))                 AS activos,
       (SELECT string_agg(z.nombre, ', ' ORDER BY z.nombre) FROM zonas z WHERE z.repartidor_id = r.usuario_id) AS zonas
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id
LEFT JOIN pedidos p ON r.usuario_id IN (p.repartidor_recoge_id, p.repartidor_entrega_id)
GROUP BY r.usuario_id, u.nombre, u.estado;

-- Por comercio
CREATE VIEW v_comercios AS
SELECT c.id AS comercio_id, u.nombre, c.tipo, u.estado,
       count(p.id)                                       AS pedidos,
       count(p.id) FILTER (WHERE p.estado = 'entregado') AS entregados,
       max(p.creado)                                     AS ultimo_pedido,
       coalesce(sum(p.cobro) FILTER (WHERE p.estado = 'entregado'), 0) AS recaudo
FROM comercios c
JOIN usuarios u ON u.id = c.id
LEFT JOIN pedidos p ON p.comercio_id = c.id
GROUP BY c.id, u.nombre, u.estado;

-- Carga de cada repartidor, solo con los pedidos (no hay capacidad guardada): sus pedidos al día
-- (promedio de 30 días) frente al promedio de todos los repartidores. carga_pct > 100 = lleva más
-- que el promedio; muy por encima es señal de partir su zona o sumar un repartidor.
CREATE VIEW v_carga_repartidores AS
WITH dias AS (
  SELECT r.id AS repartidor_id, dia_de(p.creado) AS dia, count(DISTINCT p.id) AS n   -- recoger y entregar cuentan como carga
  FROM pedidos p
  CROSS JOIN LATERAL (VALUES (p.repartidor_recoge_id), (p.repartidor_entrega_id)) r(id)
  WHERE r.id IS NOT NULL AND dia_de(p.creado) > dia_de(now()) - 30
  GROUP BY 1, 2
), prom AS (
  SELECT repartidor_id, avg(n) AS promedio,
         sum(n) FILTER (WHERE dia = dia_de(now())) AS hoy
  FROM dias GROUP BY 1
)
SELECT r.usuario_id AS repartidor_id, u.nombre,
       (SELECT string_agg(z.nombre, ', ' ORDER BY z.nombre) FROM zonas z WHERE z.repartidor_id = r.usuario_id) AS zonas,
       coalesce(pr.hoy, 0)::int AS pedidos_hoy,
       round(coalesce(pr.promedio, 0), 1) AS pedidos_dia_promedio,
       round(100 * coalesce(pr.promedio, 0) / nullif((SELECT avg(promedio) FROM prom), 0)) AS carga_pct
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id AND u.estado = 'activo'
LEFT JOIN prom pr ON pr.repartidor_id = r.usuario_id;

-- =====================================================================
--  12. MÉTRICAS (se calculan en vivo desde los pedidos: no hay tablas de métricas)
--  Los pedidos ya son el historial. Cada periodo es una fecha "desde" en hora de Bogotá.
--  Si algún día hiciera falta más velocidad: una vista materializada por día que arma Postgres.
-- =====================================================================
CREATE VIEW periodos AS
SELECT * FROM (VALUES
  ('dia',       1, dia_de(now())),
  ('semana',    2, date_trunc('week',  dia_de(now()))::date),          -- desde el lunes
  ('mes',       3, date_trunc('month', dia_de(now()))::date),          -- desde el día 1
  ('6m',        4, (dia_de(now()) - interval '6 months')::date),       -- últimos 6 meses
  ('anio',      5, date_trunc('year',  dia_de(now()))::date),          -- desde el 1 de enero
  ('historico', 6, '-infinity'::date)
) AS t (periodo, orden, desde);

-- Hora en que cada pedido salió en camino (para el tiempo de entrega): sale de auditoria
CREATE VIEW v_pedidos_tiempos AS
SELECT p.id AS pedido_id,
       (SELECT min(a.ocurrido) FROM auditoria a
         WHERE a.tabla = 'pedidos' AND a.registro_id = p.id::text AND a.accion = 'editar'
           AND a.despues ->> 'estado' = 'en_camino') AS en_camino_en
FROM pedidos p;

-- Métricas de cada comercio por periodo
CREATE VIEW v_metricas_comercio AS
SELECT p.comercio_id, pe.periodo, pe.orden,
       count(*)::int                                         AS pedidos,
       count(*) FILTER (WHERE p.estado = 'entregado')::int    AS entregados,
       count(*) FILTER (WHERE p.estado = 'no_entregado')::int AS no_entregados,
       count(*) FILTER (WHERE p.estado = 'cancelado')::int    AS cancelados,
       round(100.0 * count(*) FILTER (WHERE p.estado = 'entregado')
             / nullif(count(*) FILTER (WHERE p.estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       coalesce(sum(p.cobro)  FILTER (WHERE p.estado = 'entregado'), 0) AS recaudo,
       coalesce(sum(p.tarifa) FILTER (WHERE p.estado = 'entregado'), 0) AS tarifas,
       round(avg(extract(epoch FROM p.cerrado_en - t.en_camino_en) / 60) FILTER (WHERE p.estado = 'entregado')) AS minutos_promedio
FROM periodos pe
JOIN pedidos p ON dia_de(p.creado) >= pe.desde
JOIN v_pedidos_tiempos t ON t.pedido_id = p.id
GROUP BY p.comercio_id, pe.periodo, pe.orden;

-- Métricas de cada repartidor por periodo (se le evalúa solo por estos números)
CREATE VIEW v_metricas_repartidor AS
-- Las entregas se le cuentan al que entrega; las recogidas, al que recoge.
SELECT p.repartidor_entrega_id AS repartidor_id, pe.periodo, pe.orden,
       count(*)::int                                         AS para_entregar,
       count(*) FILTER (WHERE p.estado = 'entregado')::int    AS entregados,
       count(*) FILTER (WHERE p.estado = 'no_entregado')::int AS no_entregados,
       round(100.0 * count(*) FILTER (WHERE p.estado = 'entregado')
             / nullif(count(*) FILTER (WHERE p.estado IN ('entregado', 'no_entregado')), 0), 1) AS efectividad,
       coalesce(sum(p.cobro) FILTER (WHERE p.estado = 'entregado'), 0) AS cobrado,
       round(avg(extract(epoch FROM p.cerrado_en - t.en_camino_en) / 60) FILTER (WHERE p.estado = 'entregado')) AS minutos_promedio,
       (SELECT count(*)::int FROM pedidos q WHERE q.repartidor_recoge_id = p.repartidor_entrega_id
          AND dia_de(q.creado) >= pe.desde AND q.estado NOT IN ('por_recoger', 'cancelado')) AS recogidos
FROM periodos pe
JOIN pedidos p ON dia_de(p.creado) >= pe.desde AND p.repartidor_entrega_id IS NOT NULL
JOIN v_pedidos_tiempos t ON t.pedido_id = p.id
GROUP BY p.repartidor_entrega_id, pe.periodo, pe.orden, pe.desde;

-- =====================================================================
--  LIQUIDACIONES: los montos de cada corte, calculados desde los pedidos
-- =====================================================================
-- Detalle de cada liquidación de comercio (el monto ya está guardado): pedidos cerrados entre el corte anterior y este
CREATE VIEW v_liquidaciones_comercio AS
WITH l AS (
  SELECT lc.*, coalesce(lag(lc.creado) OVER (PARTITION BY lc.comercio_id ORDER BY lc.creado), '-infinity') AS desde
  FROM liquidaciones_comercio lc WHERE lc.estado <> 'anulada'
)
SELECT l.id, l.comercio_id, l.desde, l.creado AS hasta, l.monto, l.estado, l.pagada_en, l.hecha_por,
       count(p.id) FILTER (WHERE p.estado = 'entregado')::int                       AS entregados,
       coalesce(sum(p.cobro)  FILTER (WHERE p.estado = 'entregado'), 0)     AS recaudo,
       coalesce(sum(p.tarifa) FILTER (WHERE p.estado = 'entregado'), 0)     AS tarifas,
       coalesce(sum(p.cobro - p.tarifa) FILTER (WHERE p.estado = 'entregado'), 0) AS neto   -- negativo = el comercio debe
FROM l
LEFT JOIN pedidos p ON p.comercio_id = l.comercio_id AND p.cerrado_en > l.desde AND p.cerrado_en <= l.creado
GROUP BY l.id, l.comercio_id, l.desde, l.creado, l.monto, l.estado, l.pagada_en, l.hecha_por;

-- Pedidos de cada liquidación de repartidor
CREATE VIEW v_liquidaciones_repartidor AS
WITH l AS (
  SELECT lr.*, coalesce(lag(lr.creado) OVER (PARTITION BY lr.repartidor_id ORDER BY lr.creado), '-infinity') AS desde
  FROM liquidaciones_repartidor lr WHERE lr.estado <> 'anulada'
), c AS (
  SELECT l.id,
         count(*) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = l.repartidor_id)::int AS entregados,
         count(*) FILTER (WHERE p.repartidor_recoge_id = l.repartidor_id AND p.estado IN ('entregado', 'no_entregado')
                            AND NOT (p.estado = 'entregado' AND p.repartidor_entrega_id = l.repartidor_id))::int AS recogidos,   -- entregado y no_entregado ya pasaron por en_camino
         coalesce(sum(p.cobro) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = l.repartidor_id), 0) AS cobrado
  FROM l
  LEFT JOIN pedidos p ON l.repartidor_id IN (p.repartidor_recoge_id, p.repartidor_entrega_id)
                     AND p.cerrado_en > l.desde AND p.cerrado_en <= l.creado
  GROUP BY l.id
)
SELECT l.id, l.repartidor_id, l.desde, l.creado AS hasta, l.estado, l.pagada_en, l.hecha_por,
       c.entregados, c.recogidos, c.cobrado,
       (c.entregados * l.pago_entrega + c.recogidos * l.pago_recogida) AS pago,
       c.cobrado - (c.entregados * l.pago_entrega + c.recogidos * l.pago_recogida) AS neto   -- lo que debe entregar (negativo = se le paga)
FROM l JOIN c ON c.id = l.id;


-- =====================================================================
--  13. AUDITORÍA AUTOMÁTICA
--  Un trigger por tabla de datos escribe en auditoria cada INSERT (crear), UPDATE (editar)
--  y DELETE (borrar). No se auditan las tablas que ya son un historial: pedido_eventos,
--  asignaciones, sesiones, intentos_ingreso y la misma auditoria.
--  Los cambios de estado de un pedido (quién lo pasó a en camino, entregado…) salen de aquí.
-- =====================================================================
CREATE FUNCTION auditar() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  secretos text[] := ARRAY['clave_hash', 'token', 'token_hash'];   -- se anota que cambió, nunca el valor
  ruido    text[] := ARRAY['contador_pedidos'];                     -- sube con cada guía: no se anota
  viejo jsonb; nuevo jsonb; antes jsonb; despues jsonb; k text;
BEGIN
  IF TG_OP <> 'INSERT' THEN viejo := to_jsonb(OLD); END IF;
  IF TG_OP <> 'DELETE' THEN nuevo := to_jsonb(NEW); END IF;
  IF TG_OP = 'UPDATE' THEN
    SELECT jsonb_object_agg(c, viejo -> c), jsonb_object_agg(c, nuevo -> c) INTO antes, despues
    FROM jsonb_object_keys(nuevo) c
    WHERE nuevo -> c IS DISTINCT FROM viejo -> c AND c <> ALL (ruido);
    IF despues IS NULL THEN RETURN NULL; END IF;                    -- no cambió nada que importe
  ELSE
    antes := viejo; despues := nuevo;
  END IF;
  FOREACH k IN ARRAY secretos LOOP
    IF antes ? k THEN antes := jsonb_set(antes, ARRAY[k], '"(oculto)"'); END IF;
    IF despues ? k THEN despues := jsonb_set(despues, ARRAY[k], '"(oculto)"'); END IF;
  END LOOP;
  INSERT INTO auditoria (usuario_id, tabla, registro_id, accion, antes, despues, ip)
  VALUES (nullif(current_setting('app.usuario_id', true), '')::uuid, TG_TABLE_NAME,
          coalesce(nuevo, viejo) ->> TG_ARGV[0],
          CASE TG_OP WHEN 'INSERT' THEN 'crear' WHEN 'UPDATE' THEN 'editar' ELSE 'borrar' END,
          antes, despues, nullif(current_setting('app.ip', true), '')::inet);
  RETURN NULL;
END $$;

DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT * FROM (VALUES
    ('usuarios', 'id'), ('repartidores', 'usuario_id'), ('comercios', 'id'), ('areas', 'id'), ('zonas', 'id'),
    ('pedidos', 'id'), ('evidencias', 'id'), ('liquidaciones_comercio', 'id'), ('liquidaciones_repartidor', 'id'),
    ('solicitudes_comercio', 'id'), ('enlaces_registro', 'id'), ('estado_canales', 'canal'),
    ('mantenimientos', 'id'), ('ajustes', 'clave')) v(tabla, llave)
  LOOP
    EXECUTE format('CREATE TRIGGER t_%s_auditar AFTER INSERT OR UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION auditar(%L)', t.tabla, t.tabla, t.llave);
  END LOOP;
END $$;

COMMIT;
