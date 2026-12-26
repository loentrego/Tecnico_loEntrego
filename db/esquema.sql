-- =====================================================================
--  LoEntrego · Esquema de base de datos (PostgreSQL 16 + PostGIS 3)
--
--  Un solo esquema para todo el ecosistema:
--    web (formularios) · AppWeb (comercios y repartidores) · panel admin
--    · panel de sistema · página de mantenimiento.
--
--  Cómo correrlo (base vacía):
--    psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f db/esquema.sql
--
--  Convenciones
--    · Nombres en español, en minúscula y con guion bajo.
--    · Llaves: uuid (gen_random_uuid); áreas con número (identity); territorios con texto; logs con bigint.
--    · Dinero en pesos colombianos como decimal: numeric(12,2) (hasta $9.999 millones, con centavos)
--    · Fechas con zona horaria (timestamptz). La operación es en America/Bogota.
--    · Contornos WGS84 (SRID 4326) como geometry. No se guardan coordenadas de clientes; la de cada comercio (punto de
--      recogida) se guarda máximo 30 días en ubicacion_comercio para armar recorridos, y luego se vuelve a consultar.
--    · Cada tabla guarda cuándo se creó (creado). En usuarios, comercios, repartidores, pedidos,
--      áreas, lo que se edita o se borra lo registra auditoria sola (quién, cuándo, antes y después).
--    · El historial (auditoria, intentos de ingreso, sesiones y enlaces vencidos) se descarga cada mes
--      en Markdown y se borra de la base: vps/archivar.sh.
-- =====================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- gen_random_uuid(), hash de claves
CREATE EXTENSION IF NOT EXISTS citext;     -- usuario y correo sin distinguir mayúsculas
CREATE EXTENSION IF NOT EXISTS postgis;    -- contornos de áreas y territorios

SET TIME ZONE 'America/Bogota';

-- =====================================================================
--  0. Tipos (valores cerrados que comparten los frontends)
-- =====================================================================

-- Roles de quien entra a la AppWeb o al panel
CREATE TYPE rol_usuario AS ENUM ('admin', 'comercio', 'repartidor', 'sistema');   -- sistema: panel técnico del servidor

-- Ciclo de vida del pedido
-- Cadena de custodia: por_recoger → recogido (comercio) → en_bodega → en_reparto → entregado.
-- Novedad: en_reparto → devolucion (suma un reintento) → en_bodega (vuelve a la bolsa) o → entregado (apareció el cliente).
-- Finales: entregado, no_entregado (devuelto al comercio, desde bodega) y cancelado.
-- Borrar no es cancelar: un pedido solo se borra (desaparece) mientras no se ha recogido; después, si pasa
-- algo, se cancela y queda el registro.
CREATE TYPE estado_pedido AS ENUM ('por_recoger', 'recogido', 'en_bodega', 'en_reparto', 'devolucion', 'entregado', 'no_entregado', 'cancelado');

-- Lo que se sale del proceso normal (pedido_eventos); lo puede reportar el comercio, el repartidor o el admin
CREATE TYPE motivo_evento AS ENUM ('no_contesta', 'ausente', 'direccion_errada', 'rechazado', 'reprogramado', 'no_se_pudo_recoger', 'otro');   -- 'otro' exige nota

CREATE TYPE tipo_comercio AS ENUM ('comercio', 'ecommerce', 'sector_publico');
-- Estado de cualquier cuenta (comercio, repartidor o admin):
--   activo   → usa todo
--   pausado  → puede entrar, pero no crea ni recibe pedidos
--   retirado → no puede entrar (la cuenta no se borra: el historial se conserva)
CREATE TYPE estado_usuario AS ENUM ('activo', 'pausado', 'retirado');


-- nueva → contactada (alguien la tomó) → por_registrar (se confirmó; falta que llene el formulario) → aceptada (ya es comercio); o descartada
CREATE TYPE estado_solicitud AS ENUM ('nueva', 'contactada', 'por_registrar', 'aceptada', 'descartada');
CREATE TYPE estado_canal AS ENUM ('operativo', 'intermitente', 'mantenimiento', 'caido');   -- canales de la página de mantenimiento (ajustes → canales)
CREATE TYPE sitio AS ENUM ('web', 'app', 'admin');   -- los sitios que se pueden poner en mantenimiento

-- =====================================================================
--  Utilidades
-- =====================================================================
-- Día en Bogotá de una fecha y hora (no depende de la zona horaria del servidor)
-- (Solo se conserva por compatibilidad: todo lo del día se mide con jornada_de)
CREATE FUNCTION dia_de(t timestamptz) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT (t AT TIME ZONE 'America/Bogota')::date $$;
-- Jornada de trabajo: va de las 2:00 a. m. a las 2:00 a. m. del día siguiente (hora de Bogotá).
-- Lo que pasa a la 1:30 a. m. del martes es de la jornada del lunes. Igual que el cierre de sesiones.
CREATE FUNCTION jornada_de(t timestamptz) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT ((t AT TIME ZONE 'America/Bogota') - interval '2 hours')::date $$;

-- =====================================================================
--  1. USUARIOS Y ACCESO
-- =====================================================================
-- Logísticas: LoEntrego también es logística de logísticas. Cada admin pertenece a una logística
-- (varios admins pueden ser de la misma) y cada comercio tiene asignado un admin: así se sabe de qué
-- logística es el comercio sin guardarlo dos veces.
CREATE TABLE logisticas (
  -- Llaves
  id           integer GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,   -- 1 = LoEntrego
  -- Lo que escribe la persona
  nombre       citext NOT NULL UNIQUE CHECK (char_length(nombre) <= 60),   -- la crea la cuenta de sistema
  -- Lo que pone el sistema
  creado       timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE usuarios (
  -- Llaves
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  logistica_id    integer REFERENCES logisticas(id),          -- solo los admins: la logística que representan
  -- Lo que escribe la persona
  usuario         citext NOT NULL UNIQUE CHECK (usuario ~ '^[a-z0-9._-]{4,40}$'), -- con lo que entra: 4 a 40, minúsculas, números, punto, guion
  clave_hash      text NOT NULL,                               -- crypt(clave, gen_salt('bf')) o argon2 desde el backend
  nombre          text NOT NULL CHECK (char_length(nombre) BETWEEN 2 AND 80), -- nombre del comercio, del repartidor o del admin
  celular         text NOT NULL CHECK (celular ~ '^3[0-9]{9}$'), -- celular colombiano, solo dígitos (obligatorio para todos)
  correo          citext NOT NULL UNIQUE CHECK (correo ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' AND char_length(correo) <= 120), -- obligatorio: el correo y el celular sirven para cosas distintas
  -- Lo que pone el sistema
  rol             rol_usuario NOT NULL,
  estado          estado_usuario NOT NULL DEFAULT 'activo',    -- el único estado: comercios y repartidores no tienen otro
  puede_liquidar  boolean NOT NULL DEFAULT false,              -- solo algunos admins liquidan; los demás solo ven
  acceso_sistema  boolean NOT NULL DEFAULT false,              -- admin técnico: además entra al panel de sistema y hace lo de la cuenta de sistema
  creado          timestamptz NOT NULL DEFAULT now(),
  CHECK ((rol = 'admin') = (logistica_id IS NOT NULL)),        -- todo admin tiene logística; nadie más
  CHECK (NOT puede_liquidar OR rol = 'admin'),
  CHECK (NOT acceso_sistema OR rol = 'admin')
);
CREATE INDEX usuarios_nombre_idx ON usuarios (lower(nombre));
CREATE INDEX usuarios_logistica_idx ON usuarios (logistica_id) WHERE logistica_id IS NOT NULL;

-- El rol no cambia después de crear la cuenta; comercios y repartidores solo con su rol
CREATE FUNCTION rol_validar() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r rol_usuario;
BEGIN
  IF TG_TABLE_NAME = 'usuarios' THEN
    IF NEW.rol IS DISTINCT FROM OLD.rol THEN RAISE EXCEPTION 'El rol de una cuenta no se cambia'; END IF;
    RETURN NEW;
  END IF;
  SELECT rol INTO r FROM usuarios WHERE id = (to_jsonb(NEW) ->> TG_ARGV[0])::uuid;
  IF r IS DISTINCT FROM TG_ARGV[1]::rol_usuario THEN
    RAISE EXCEPTION '%.% debe ser una cuenta de rol % (es %)', TG_TABLE_NAME, TG_ARGV[0], TG_ARGV[1], coalesce(r::text, 'inexistente');
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_usuarios_rol BEFORE UPDATE OF rol ON usuarios FOR EACH ROW EXECUTE FUNCTION rol_validar();

-- Cambiar el estado de una cuenta (el cambio de verdad se nota a las 2:00 a. m., cuando cierran las sesiones):
--   · un admin no se retira mientras tenga comercios: antes se reasignan a otro admin o se retiran
--     (es un caso excepcional que se acuerda en reunión).
--   · un repartidor no se pausa ni se retira mientras tenga pedidos abiertos asignados: antes se le pasan a otro.
CREATE FUNCTION cuenta_estado() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  IF NEW.estado = OLD.estado THEN RETURN NEW; END IF;
  IF NEW.rol = 'admin' AND NEW.estado = 'retirado' THEN
    SELECT count(*) INTO n FROM comercios c JOIN usuarios u ON u.id = c.id
     WHERE c.admin_id = NEW.id AND u.estado <> 'retirado';
    IF n > 0 THEN
      RAISE EXCEPTION 'El admin % tiene % comercio(s): reasígnelos a otro admin o retírelos antes', NEW.usuario, n;
    END IF;
  END IF;
  IF NEW.rol = 'repartidor' AND NEW.estado <> 'activo' THEN
    SELECT count(*) INTO n FROM pedidos
     WHERE estado NOT IN ('entregado', 'no_entregado', 'cancelado') AND NEW.id IN (repartidor_recoge_id, repartidor_entrega_id);
    IF n > 0 THEN
      RAISE EXCEPTION 'El repartidor % tiene % pedido(s) abiertos asignados: páselos a otro repartidor antes', NEW.usuario, n;
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_usuarios_estado BEFORE UPDATE OF estado ON usuarios FOR EACH ROW EXECUTE FUNCTION cuenta_estado();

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
  nombre        text NOT NULL CHECK (char_length(nombre) BETWEEN 2 AND 40),
  tarifa        numeric(12,2) NOT NULL CHECK (tarifa >= 0), -- envío en pesos
  activa        boolean NOT NULL DEFAULT true,        -- si hay cobertura
  contorno      geometry(MultiPolygon, 4326) NOT NULL CHECK (ST_IsValid(contorno))   -- límite del área: fuera de las áreas activas no se entrega
);
CREATE INDEX areas_contorno_idx ON areas USING gist (contorno);
CREATE UNIQUE INDEX areas_nombre_uq ON areas (lower(nombre));

-- =====================================================================
--  3. REPARTIDORES
-- =====================================================================
CREATE TABLE repartidores (
  -- Llaves
  usuario_id                   uuid PRIMARY KEY REFERENCES usuarios(id), -- 1 a 1 con su usuario
  -- Lo que escribe la persona
  documento                    text NOT NULL UNIQUE CHECK (documento ~ '^[0-9]{6,10}$'), -- cédula de ciudadanía (la única que se acepta); no se valida contra ningún sistema
  contacto_emergencia_nombre   text NOT NULL CHECK (char_length(contacto_emergencia_nombre) BETWEEN 2 AND 80), -- a quién llamar si le pasa algo
  contacto_emergencia_celular  text NOT NULL CHECK (contacto_emergencia_celular ~ '^3[0-9]{9}$'),
  -- Lo que pone el sistema
  prefijo                      char(3) UNIQUE CHECK (prefijo ~ '^[A-Z]{3}$' AND prefijo <> 'LOE'), -- código de sus guías: CRE-0000001 (lo asigna el backend al activarlo)
  contador_pedidos             int NOT NULL DEFAULT 0 CHECK (contador_pedidos BETWEEN 0 AND 9999999), -- (ya no se usa: la guía es una sola numeración)
  carnet_secreto               bytea NOT NULL DEFAULT gen_random_bytes(20) -- para el código que cambia cada 30 s en su app (nunca sale del servidor salvo a su dueño)
);   -- nombre, celular, correo y fechas: en usuarios
CREATE TRIGGER t_repartidores_rol BEFORE INSERT OR UPDATE ON repartidores FOR EACH ROW EXECUTE FUNCTION rol_validar('usuario_id', 'repartidor');

-- =====================================================================
--  4. TERRITORIOS (catálogo: localidades y UPZ de Bogotá, comunas de Soacha, sectores de Funza)
-- =====================================================================
-- No se editan en el panel: se cargan con db/territorios.sql. Sirven para saber en qué localidad y en qué
-- UPZ cae una dirección (se guarda el territorio, nunca las coordenadas) y así repartir los pedidos del día
-- y pintar el calor del mapa. capas: en qué capa del mapa aparece (Soacha y Funza no tienen UPZ: sus
-- comunas y sectores están en las dos capas).
CREATE TABLE territorios (
  -- Llaves
  id         text PRIMARY KEY CHECK (id ~ '^[a-z0-9-]{3,40}$'),   -- bogota-chapinero, bogota-upz97, soacha-c1…
  -- Lo que pone el sistema
  nombre     text NOT NULL CHECK (char_length(nombre) BETWEEN 2 AND 80),
  municipio  text NOT NULL CHECK (municipio IN ('bogota', 'soacha', 'funza')),
  tipo       text NOT NULL CHECK (tipo IN ('localidad', 'upz', 'comuna', 'sector', 'rural')),
  capas      text[] NOT NULL CHECK (capas <@ ARRAY['localidad', 'upz'] AND cardinality(capas) > 0),
  contorno   geometry(MultiPolygon, 4326) NOT NULL CHECK (ST_IsValid(contorno))
);
CREATE INDEX territorios_contorno_idx ON territorios USING gist (contorno);

-- Solo la cuenta de sistema (o un admin técnico, con acceso_sistema) activa o desactiva áreas.
-- Quién: app.usuario_id, que el backend pone en cada transacción. Sin usuario no se permite, salvo una
-- carga hecha a mano por el equipo técnico, que lo declara con  SET LOCAL app.interno = 'si'.
CREATE FUNCTION solo_sistema_activa() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE quien uuid := nullif(current_setting('app.usuario_id', true), '')::uuid;
BEGIN
  IF (TG_OP = 'INSERT' AND NOT NEW.activa) OR (TG_OP = 'UPDATE' AND NEW.activa IS DISTINCT FROM OLD.activa) THEN
    IF coalesce(current_setting('app.interno', true), '') <> 'si'
       AND NOT EXISTS (SELECT 1 FROM usuarios WHERE id = quien AND (rol = 'sistema' OR acceso_sistema)) THEN
      RAISE EXCEPTION 'Solo la cuenta de sistema puede activar o desactivar % ', TG_TABLE_NAME;
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_areas_activa BEFORE INSERT OR UPDATE ON areas FOR EACH ROW EXECUTE FUNCTION solo_sistema_activa();

-- =====================================================================
--  5. COMERCIOS
-- =====================================================================
-- Punto de recogida: cada comercio tiene uno y el repartidor recoge aquí.
-- area_id, localidad_id y upz_id: dónde cae su dirección (el backend la ubica una vez con Google y PostGIS
-- dice el área y los territorios; las coordenadas no se guardan). Fuera de las áreas activas no se registra.
CREATE TABLE comercios (
  -- Llaves
  id         uuid PRIMARY KEY REFERENCES usuarios(id),   -- el mismo id de su cuenta de acceso (une las dos tablas); no se guarda dueño ni responsable
  admin_id   uuid NOT NULL REFERENCES usuarios(id),   -- el admin que lo atiende (de ahí sale su logística); al registrarse, el que generó el enlace
  area_id    integer NOT NULL REFERENCES areas(id),          -- de aquí sale su tarifa de origen
  localidad_id text REFERENCES territorios(id),             -- dónde se recoge (despacho de recogidas)
  upz_id     text REFERENCES territorios(id),
  -- Lo que escribe la persona
  tipo       tipo_comercio NOT NULL DEFAULT 'comercio',
  direccion  text NOT NULL CHECK (char_length(direccion) BETWEEN 5 AND 120),
  detalle    text CHECK (char_length(detalle) <= 200),   -- local, bodega, piso, a quién preguntar
  -- Cómo imprime sus guías (Mi cuenta → Guías e impresión)
  guia_version  text     NOT NULL DEFAULT 'tinta' CHECK (guia_version IN ('tinta', 'color')),   -- tinta = blanco y negro
  guia_columnas smallint NOT NULL DEFAULT 2       CHECK (guia_columnas IN (1, 2))             -- 1 = térmica 100×50, una por página; 2 = hoja carta
);   -- nombre comercial, celular, correo y fechas: en usuarios

-- Punto de recogida de cada comercio, máximo 30 días (lo que permite Google); luego se borra y se vuelve a consultar.
-- Lo usa la asignación de recogidas para medir distancias reales. Los clientes no tienen coordenadas guardadas.
CREATE TABLE ubicacion_comercio (
  comercio_id uuid PRIMARY KEY REFERENCES comercios(id) ON DELETE CASCADE,
  direccion   text NOT NULL,                                      -- la dirección que se ubicó (si cambia, se vuelve a ubicar)
  lat         double precision NOT NULL CHECK (lat BETWEEN -90 AND 90),
  lon         double precision NOT NULL CHECK (lon BETWEEN -180 AND 180),
  guardado    timestamptz NOT NULL DEFAULT now()                  -- se borra a los 30 días
);
CREATE INDEX ubicacion_comercio_guardado_idx ON ubicacion_comercio (guardado);
CREATE TRIGGER t_comercios_rol BEFORE INSERT OR UPDATE ON comercios FOR EACH ROW EXECUTE FUNCTION rol_validar('id', 'comercio');
CREATE TRIGGER t_comercios_admin BEFORE INSERT OR UPDATE OF admin_id ON comercios FOR EACH ROW EXECUTE FUNCTION rol_validar('admin_id', 'admin');
CREATE INDEX comercios_admin_idx ON comercios (admin_id);

-- =====================================================================
--  6. PEDIDOS (el corazón)
-- =====================================================================
-- Guía: 10 dígitos = 9 de consecutivo + 1 de verificación (Luhn): un número mal digitado no abre otro pedido
CREATE SEQUENCE guia_seq START 100000000 MINVALUE 100000000 MAXVALUE 999999999;
CREATE FUNCTION guia_digito(base text) RETURNS int LANGUAGE sql IMMUTABLE AS $$
  -- Luhn: desde la derecha, cada segundo dígito se duplica (si pasa de 9 se le resta 9)
  SELECT (10 - sum(CASE WHEN i % 2 = 1 THEN CASE WHEN d * 2 > 9 THEN d * 2 - 9 ELSE d * 2 END ELSE d END) % 10) % 10
  FROM (SELECT substr(reverse(base), i, 1)::int AS d, i FROM generate_series(1, length(base)) i) x
$$;
CREATE FUNCTION guia_nueva() RETURNS text LANGUAGE sql VOLATILE AS $$
  SELECT b || guia_digito(b) FROM (SELECT nextval('guia_seq')::text AS b) s
$$;


-- La persona (comercio) llena el formulario "Nuevo pedido" de la AppWeb. El pedido entra sin repartidores:
-- cada día el admin reparte las recogidas y las entregas por localidad o UPZ (Mapa → Recogida / Entrega).
-- Al crearlo, el backend pone la tarifa (tarifa_envio) y la localidad y UPZ del destino (sin guardar coordenadas).
-- Quien recoge y quien entrega pueden ser el mismo repartidor o dos distintos.
CREATE TABLE pedidos (
  -- Llaves
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  codigo                 text NOT NULL UNIQUE, -- número de guía (10 dígitos, el último de verificación): lo arma la base al registrar el pedido
  comercio_id            uuid NOT NULL REFERENCES comercios(id), -- quien lo creó (el comercio es su propia cuenta)
  repartidor_recoge_id   uuid REFERENCES repartidores(usuario_id),   -- lo recoge en el comercio (lo asigna el admin)
  repartidor_entrega_id  uuid REFERENCES repartidores(usuario_id),   -- lo lleva al destinatario (lo asigna el admin; puede ser el mismo)
  localidad_id           text REFERENCES territorios(id),            -- dónde se entrega (despacho de entregas)
  upz_id                 text REFERENCES territorios(id),
  -- Lo que escribe la persona
  destinatario_nombre    text NOT NULL CHECK (char_length(destinatario_nombre) BETWEEN 2 AND 80),
  destinatario_telefono  text NOT NULL CHECK (destinatario_telefono ~ '^3[0-9]{9}$'), -- solo celular (con WhatsApp), no fijos
  direccion              text NOT NULL CHECK (char_length(direccion) BETWEEN 5 AND 120),
  notas                  text CHECK (char_length(notas) <= 300),
  cobro                  numeric(12,2) NOT NULL DEFAULT 0 CHECK (cobro >= 0), -- contraentrega; 0 = ya pagado
  -- Lo que pone el sistema
  tarifa                 numeric(12,2) NOT NULL CHECK (tarifa >= 0), -- envío congelado al crear
  estado                 estado_pedido NOT NULL DEFAULT 'por_recoger', -- solo avanza en orden (lo valida la base); quién y cuándo: auditoria
  creado                 timestamptz NOT NULL DEFAULT now(),     -- se entrega en la jornada siguiente (lo de hoy hasta las 2:00 a. m., mañana)
  fecha_entrega date,                                         -- la elige el comercio; vacía = la jornada siguiente a la creación
  en_camino_en           timestamptz,                            -- cuando salió a reparto desde la bodega (lo pone la base; para el tiempo de entrega)
  recogido_en            timestamptz,                            -- cuando el comercio se lo entregó al repartidor
  en_bodega_en           timestamptz,                            -- la última vez que entró a la bodega
  reintentos             int NOT NULL DEFAULT 0 CHECK (reintentos >= 0), -- intentos de entrega fallidos (misma guía)
  recoge_asignado_en     timestamptz,                            -- cuando el admin le asignó la recogida
  entrega_asignado_en    timestamptz,                            -- cuando el admin le asignó la entrega
  cerrado_en             timestamptz,                            -- cuando llega a entregado/no_entregado/cancelado
  liquidado_comercio     boolean NOT NULL DEFAULT false,         -- ya se le liquidó al comercio (solo lo marca una liquidación)
  liquidado_recoge       boolean NOT NULL DEFAULT false,         -- ya se le pagó la recogida a quien lo recogió
  liquidado_entrega      boolean NOT NULL DEFAULT false,         -- ya se le pagó la entrega a quien lo entregó
  CHECK (estado = 'entregado' OR NOT liquidado_comercio),        -- al comercio solo se le liquidan los entregados
  CHECK (estado IN ('entregado', 'no_entregado') OR NOT (liquidado_recoge OR liquidado_entrega)),  -- al repartidor, también los no entregados
  CHECK (estado IN ('por_recoger', 'cancelado') OR repartidor_recoge_id IS NOT NULL),             -- no sale en camino sin quién lo recoja
  CONSTRAINT pedidos_codigo_check CHECK (codigo ~ '^[0-9]{10}$' AND guia_digito(left(codigo, 9)) = right(codigo, 1)::int),
  CONSTRAINT pedidos_entrega_check CHECK (estado NOT IN ('en_reparto', 'devolucion', 'entregado') OR repartidor_entrega_id IS NOT NULL)   -- no sale a reparto sin quién lo entregue
);
CREATE INDEX pedidos_comercio_idx   ON pedidos (comercio_id, creado DESC);
CREATE INDEX pedidos_comercio_jornada_idx ON pedidos (comercio_id, jornada_de(creado));
CREATE INDEX pedidos_recoge_idx     ON pedidos (repartidor_recoge_id, estado);
CREATE INDEX pedidos_entrega_idx    ON pedidos (repartidor_entrega_id, estado);
CREATE INDEX pedidos_por_liq_com_idx ON pedidos (comercio_id) WHERE NOT liquidado_comercio AND estado = 'entregado';
CREATE INDEX pedidos_jornada_idx     ON pedidos (jornada_de(cerrado_en)) WHERE estado = 'entregado';
CREATE INDEX pedidos_activos_idx    ON pedidos (estado) WHERE estado NOT IN ('entregado', 'no_entregado', 'cancelado');
CREATE INDEX pedidos_upz_idx        ON pedidos (upz_id, creado);
CREATE INDEX pedidos_localidad_idx  ON pedidos (localidad_id, creado);
CREATE INDEX pedidos_jornada_creado_idx ON pedidos (jornada_de(creado));

-- Un pedido solo se borra mientras está por recoger; desde que sale en camino ya no
CREATE FUNCTION pedido_borrar() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.estado <> 'por_recoger' THEN
    RAISE EXCEPTION 'El pedido % ya no se puede borrar (está %)', OLD.codigo, OLD.estado;
  END IF;
  RETURN OLD;
END $$;
CREATE TRIGGER t_pedidos_borrar BEFORE DELETE ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_borrar();

-- Lo que no se toca a mano:
--   · código, comercio y fecha de creación: nunca.
--   · en_camino_en y cerrado_en: solo los pone el cambio de estado.
--   · las marcas liquidado_*: solo las pone una liquidación (que avisa con app.liquidando).
--   · un pedido cerrado (entregado, no entregado o cancelado) ya no se edita.
CREATE FUNCTION pedido_proteger() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE liquidando boolean := coalesce(current_setting('app.liquidando', true), '') = 'si';
BEGIN
  IF NEW.codigo <> OLD.codigo OR NEW.comercio_id <> OLD.comercio_id OR NEW.creado <> OLD.creado THEN
    RAISE EXCEPTION 'El código, el comercio y la fecha de creación de un pedido no se cambian';
  END IF;
  IF NEW.estado = OLD.estado AND (NEW.en_camino_en IS DISTINCT FROM OLD.en_camino_en OR NEW.cerrado_en IS DISTINCT FROM OLD.cerrado_en
       OR NEW.recogido_en IS DISTINCT FROM OLD.recogido_en OR NEW.en_bodega_en IS DISTINCT FROM OLD.en_bodega_en
       OR NEW.reintentos IS DISTINCT FROM OLD.reintentos) THEN
    RAISE EXCEPTION 'Las horas de cada paso y los reintentos los pone la base';
  END IF;
  IF (NEW.recoge_asignado_en IS DISTINCT FROM OLD.recoge_asignado_en AND NEW.repartidor_recoge_id IS NOT DISTINCT FROM OLD.repartidor_recoge_id)
     OR (NEW.entrega_asignado_en IS DISTINCT FROM OLD.entrega_asignado_en AND NEW.repartidor_entrega_id IS NOT DISTINCT FROM OLD.repartidor_entrega_id) THEN
    RAISE EXCEPTION 'La hora de asignación la pone la base';
  END IF;
  IF (NEW.liquidado_comercio, NEW.liquidado_recoge, NEW.liquidado_entrega)
     IS DISTINCT FROM (OLD.liquidado_comercio, OLD.liquidado_recoge, OLD.liquidado_entrega) THEN
    IF NOT liquidando THEN RAISE EXCEPTION 'Un pedido se marca liquidado solo al hacer una liquidación'; END IF;
    IF (OLD.liquidado_comercio AND NOT NEW.liquidado_comercio) OR (OLD.liquidado_recoge AND NOT NEW.liquidado_recoge)
       OR (OLD.liquidado_entrega AND NOT NEW.liquidado_entrega) THEN
      RAISE EXCEPTION 'Una liquidación no se deshace';
    END IF;
  END IF;
  IF OLD.estado IN ('entregado', 'no_entregado', 'cancelado')
     AND (to_jsonb(NEW) - ARRAY['liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega'])
         IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega']) THEN
    RAISE EXCEPTION 'El pedido % está % y ya no se edita', OLD.codigo, OLD.estado;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_pedidos_proteger BEFORE UPDATE ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_proteger();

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
  nota        text CHECK (char_length(nota) <= 300),             -- lo que escribió quien lo reporta
  -- Lo que pone el sistema
  ocurrido    timestamptz NOT NULL DEFAULT now(),                -- cuándo se reportó
  CHECK (motivo <> 'otro' OR coalesce(btrim(nota), '') <> '')   -- si es "otro", hay que explicarlo
);
CREATE INDEX pedido_eventos_idx ON pedido_eventos (pedido_id, ocurrido);

-- Prueba de entrega: tres fotos (lugar, quien recibe, pago) y cómo pagó. Sin ellas no se marca entregado (lo exige la API).
CREATE TYPE metodo_pago AS ENUM ('efectivo', 'virtual', 'ya_pagado');
CREATE TABLE entrega_pruebas (
  pedido_id     uuid PRIMARY KEY REFERENCES pedidos(id) ON DELETE CASCADE,
  repartidor_id uuid NOT NULL REFERENCES usuarios(id),      -- quien tomó las fotos
  foto_lugar    text,                                       -- archivo en /srv/loentrego/fotos (AAAA-MM/…jpg)
  foto_persona  text,
  foto_pago     text,                                       -- vacío si el pedido ya estaba pagado
  metodo_pago   metodo_pago,                                -- se fija al confirmar la entrega
  efectivo_recibido numeric(12, 2) CHECK (efectivo_recibido >= 0),   -- si pagó en efectivo: lo que le dio el cliente (vuelto = esto − cobro)
  actualizado   timestamptz NOT NULL DEFAULT now()
);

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
--  Cada día se deja una liquidación por comercio y otra por repartidor, de la JORNADA actual (de 2:00 a. m.
--  a 2:00 a. m.): así el admin lleva las cuentas. Al repartidor se le paga a diario; al comercio, cada semana
--  (se marcan pagadas varias de un golpe). No son automáticas: las hace un admin que puede liquidar, con el
--  botón "Liquidar", y solo de la jornada de hoy. Los demás admins solo las ven.
--  La base toma los pedidos de la jornada, los marca (liquidado_comercio, liquidado_recoge, liquidado_entrega)
--  y guarda los montos. Un pedido nunca entra dos veces. El detalle de una liquidación son sus pedidos
--  cerrados en esa jornada.
-- =====================================================================

-- Quién liquida: un admin con permiso
CREATE FUNCTION liquidador_validar(quien uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM usuarios WHERE id = quien AND rol = 'admin' AND puede_liquidar AND estado = 'activo') THEN
    RAISE EXCEPTION 'Solo un admin con permiso de liquidar puede hacerlo';
  END IF;
END $$;

-- Lo que le toca a alguien en la jornada y todavía no se cierra: si hay algo, no se liquida.
-- Lo de la jornada = lo que va en camino + lo que se creó en jornadas anteriores y sigue por recoger
-- (lo creado hoy se entrega mañana y no cuenta).
CREATE FUNCTION pendientes_jornada(p_comercio uuid, p_repartidor uuid, p_jornada date) RETURNS int LANGUAGE sql STABLE AS $$
  SELECT count(*)::int FROM pedidos
   WHERE (estado IN ('recogido', 'en_bodega', 'en_reparto', 'devolucion') OR (estado = 'por_recoger' AND jornada_de(creado) < p_jornada))
     AND (comercio_id = p_comercio OR repartidor_entrega_id = p_repartidor OR repartidor_recoge_id = p_repartidor)
$$;

-- Comercio: lo cobrado contraentrega menos las tarifas de sus pedidos ENTREGADOS en la jornada
CREATE TABLE liquidaciones_comercio (
  -- Llaves
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  comercio_id    uuid NOT NULL REFERENCES comercios(id),
  hecha_por      uuid NOT NULL REFERENCES usuarios(id),
  -- Lo que pone el sistema
  jornada        date NOT NULL,                                  -- siempre la de hoy
  pedidos        int NOT NULL DEFAULT 0,                         -- cuántos entregados entraron
  monto          numeric(12,2) NOT NULL DEFAULT 0,               -- cobrado menos envíos; negativo = el comercio debe
  pagada_en      timestamptz,                                    -- vacío = por pagar (se pagan por semana)
  creado         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (comercio_id, jornada)
);

CREATE FUNCTION liquidar_comercio() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  PERFORM liquidador_validar(NEW.hecha_por);
  NEW.jornada := jornada_de(now());
  n := pendientes_jornada(NEW.comercio_id, NULL, NEW.jornada);
  IF n > 0 THEN RAISE EXCEPTION 'El comercio tiene % pedido(s) de la jornada sin cerrar', n; END IF;
  PERFORM set_config('app.liquidando', 'si', true);
  WITH p AS (
    UPDATE pedidos SET liquidado_comercio = true
     WHERE comercio_id = NEW.comercio_id AND estado = 'entregado' AND NOT liquidado_comercio
       AND jornada_de(cerrado_en) = NEW.jornada
    RETURNING cobro, tarifa)
  SELECT count(*), coalesce(sum(cobro - tarifa), 0) INTO NEW.pedidos, NEW.monto FROM p;
  PERFORM set_config('app.liquidando', '', true);
  IF NEW.pedidos = 0 THEN RAISE EXCEPTION 'El comercio no tiene pedidos entregados hoy por liquidar'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_liquidar_comercio BEFORE INSERT ON liquidaciones_comercio FOR EACH ROW EXECUTE FUNCTION liquidar_comercio();

-- Repartidor, con los pedidos de la jornada que ya se cerraron:
--   · entregó:                              $5.000 (pago_entrega) y entrega el efectivo cobrado
--   · le tocaba entregar y no se entregó:   $3.000 (pago_recogida); queda una nota con esos pedidos
--   · lo recogió y lo entregó otro (o no se entregó): $3.000 (pago_recogida)
--   (si él mismo lo recoge y lo entrega, cuenta una sola vez, como entrega o no entrega)
-- Solo se liquida si no le queda nada de la jornada sin entregar: lo entrega o el admin lo libera
-- (lo reasigna, o lo cierra como no entregado o cancelado).
CREATE TABLE liquidaciones_repartidor (
  -- Llaves
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  repartidor_id  uuid NOT NULL REFERENCES repartidores(usuario_id),
  hecha_por      uuid NOT NULL REFERENCES usuarios(id),
  -- Lo que pone el sistema
  jornada        date NOT NULL,                                  -- siempre la de hoy
  entregados     int NOT NULL DEFAULT 0,
  no_entregados  int NOT NULL DEFAULT 0,                         -- se le pagan igual (ver nota)
  recogidos      int NOT NULL DEFAULT 0,                         -- recogidos que llevó otro
  pago_entrega   numeric(12,2) NOT NULL,                         -- de ajustes al liquidar: si cambia, lo pasado no cambia
  pago_recogida  numeric(12,2) NOT NULL,
  cobrado        numeric(12,2) NOT NULL DEFAULT 0,               -- efectivo contraentrega de sus entregas
  pago           numeric(12,2) GENERATED ALWAYS AS (entregados * pago_entrega + (no_entregados + recogidos) * pago_recogida) STORED,
  monto          numeric(12,2) GENERATED ALWAYS AS (cobrado - entregados * pago_entrega - (no_entregados + recogidos) * pago_recogida) STORED, -- lo que debe entregar (negativo = se le paga)
  nota           text,                                           -- la pone la base: qué pedidos no entregados se le están pagando
  creado         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (repartidor_id, jornada)
);

CREATE FUNCTION liquidar_repartidor() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE n int; codigos text;
BEGIN
  PERFORM liquidador_validar(NEW.hecha_por);
  NEW.jornada := jornada_de(now());
  NEW.pago_entrega  := (SELECT (valor #>> '{}')::numeric FROM ajustes WHERE clave = 'pago_entrega');
  NEW.pago_recogida := (SELECT (valor #>> '{}')::numeric FROM ajustes WHERE clave = 'pago_recogida');
  n := pendientes_jornada(NULL, NEW.repartidor_id, NEW.jornada);
  IF n > 0 THEN
    RAISE EXCEPTION 'El repartidor tiene % pedido(s) de la jornada sin entregar: que los entregue o que el admin los libere', n;
  END IF;
  PERFORM set_config('app.liquidando', 'si', true);
  WITH e AS (
    UPDATE pedidos SET liquidado_entrega = true
     WHERE repartidor_entrega_id = NEW.repartidor_id AND estado IN ('entregado', 'no_entregado') AND NOT liquidado_entrega
       AND jornada_de(cerrado_en) = NEW.jornada
    RETURNING estado, cobro, codigo)
  SELECT count(*) FILTER (WHERE estado = 'entregado'), count(*) FILTER (WHERE estado = 'no_entregado'),
         coalesce(sum(cobro) FILTER (WHERE estado = 'entregado'), 0),
         string_agg(codigo, ', ' ORDER BY codigo) FILTER (WHERE estado = 'no_entregado')
    INTO NEW.entregados, NEW.no_entregados, NEW.cobrado, codigos FROM e;
  WITH g AS (
    UPDATE pedidos SET liquidado_recoge = true
     WHERE repartidor_recoge_id = NEW.repartidor_id AND estado IN ('entregado', 'no_entregado') AND NOT liquidado_recoge
       AND jornada_de(cerrado_en) = NEW.jornada
    RETURNING repartidor_entrega_id = NEW.repartidor_id AS el_mismo)
  SELECT count(*) FILTER (WHERE NOT el_mismo), count(*) INTO NEW.recogidos, n FROM g;
  PERFORM set_config('app.liquidando', '', true);
  IF NEW.entregados + NEW.no_entregados = 0 AND n = 0 THEN
    RAISE EXCEPTION 'El repartidor no tiene pedidos cerrados hoy por liquidar';
  END IF;
  IF NEW.no_entregados > 0 THEN
    NEW.nota := format('Se le pagan %s pedido(s) NO entregado(s): %s', NEW.no_entregados, codigos);
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_liquidar_repartidor BEFORE INSERT ON liquidaciones_repartidor FOR EACH ROW EXECUTE FUNCTION liquidar_repartidor();

-- =====================================================================
--  8. CAPTACIÓN (web y enlaces del panel)
-- =====================================================================

-- Formulario "Únete" de la web (comercio, ubicación, celular, pedidos diarios, mensaje)
CREATE TABLE solicitudes_comercio (
  -- Llaves
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Lo que escribe la persona
  comercio         text NOT NULL CHECK (char_length(comercio) BETWEEN 2 AND 80),
  ubicacion        text NOT NULL CHECK (char_length(ubicacion) BETWEEN 2 AND 120),
  celular          text NOT NULL CHECK (celular ~ '^3[0-9]{9}$'),
  pedidos_diarios  int CHECK (pedidos_diarios >= 0),
  mensaje          text CHECK (char_length(mensaje) <= 500),
  -- Lo que pone el sistema
  ip               inet,
  estado           estado_solicitud NOT NULL DEFAULT 'nueva',
  creado           timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX solicitudes_comercio_estado_idx ON solicitudes_comercio (estado, creado DESC);

-- Enlaces de registro de un solo uso que genera el panel (comercio, repartidor; admin solo desde sistema).
-- Se guarda el hash del token, nunca el token (el enlace lo lleva). Al usarse o anularse, el enlace
-- se borra: los que siguen aquí son los pendientes. Los vencidos se borran cada mes (vps/archivar.sh).
CREATE TABLE enlaces_registro (
  -- Llaves
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creado_por   uuid NOT NULL REFERENCES usuarios(id),
  -- Lo que escribe la persona
  rol          rol_usuario NOT NULL CHECK (rol IN ('comercio', 'repartidor', 'admin')), -- qué cuenta crea; admin: solo lo genera la cuenta de sistema
  logistica_id integer REFERENCES logisticas(id),              -- solo en enlaces de admin: de qué logística será
  nota         text CHECK (char_length(nota) <= 120),            -- para quién es (solo la ve quien lo generó)
  -- Lo que pone el sistema
  token_hash   text NOT NULL UNIQUE,                             -- sha256 del token del enlace
  vence        timestamptz NOT NULL DEFAULT now() + interval '24 hours', -- el panel los da por 24 h
  creado       timestamptz NOT NULL DEFAULT now(),
  CHECK ((rol = 'admin') = (logistica_id IS NOT NULL))
);
-- Enlaces de comercio y repartidor: solo los crea un admin (el comercio queda asignado a ese admin apenas
-- envía el formulario). Enlaces de admin: solo la cuenta de sistema.
CREATE FUNCTION enlace_validar() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE quien rol_usuario; tecnico boolean;
BEGIN
  SELECT rol, acceso_sistema INTO quien, tecnico FROM usuarios WHERE id = NEW.creado_por;
  IF NEW.rol = 'admin' AND quien IS DISTINCT FROM 'sistema' AND NOT coalesce(tecnico, false) THEN
    RAISE EXCEPTION 'Los enlaces de admin solo los crea la cuenta de sistema';
  ELSIF NEW.rol <> 'admin' AND quien IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Los enlaces de comercio y repartidor solo los crea un admin';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_enlaces_validar BEFORE INSERT ON enlaces_registro FOR EACH ROW EXECUTE FUNCTION enlace_validar();

-- =====================================================================
--  9. SISTEMA: mantenimientos, ajustes (incluye los canales de la página de mantenimiento) y auditoría
-- =====================================================================

-- Mantenimientos programados desde el panel de sistema
CREATE TABLE mantenimientos (
  -- Llaves
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creado_por  uuid REFERENCES usuarios(id),
  -- Lo que escribe la persona
  sitios      sitio[] NOT NULL CHECK (cardinality(sitios) > 0),
  inicio      timestamptz NOT NULL,
  regreso     timestamptz,                                       -- "Regreso estimado" (data-regreso)
  mensaje     text CHECK (char_length(mensaje) <= 300),
  CHECK (regreso IS NULL OR regreso > inicio)
);

-- Ajustes: una fila por cada cosa que se configura (la clave dice qué es; el valor, en JSON, su contenido).
-- pagos al repartidor, horario, correos, teléfonos, redes y los canales de la página de mantenimiento
-- (canales: [{"canal": "App LoEntrego", "estado": "operativo", "texto": "Activa"}, …] en el orden en que se ven).
CREATE TABLE ajustes (
  -- Llaves
  clave        text PRIMARY KEY,                    -- 'correos', 'telefonos', 'redes', 'pago_entrega'…
  -- Lo que escribe la persona
  valor        jsonb NOT NULL,                      -- lo que se edita en el panel de sistema
  -- Lo que pone el sistema
  descripcion  text                                -- nota fija para quien lee la base; el panel no la toca
);

-- Auditoría: cada cambio (crear, editar, borrar) en logísticas, usuarios, comercios, repartidores, pedidos y áreas.
-- La llenan solos los triggers de la sección 13 (los ingresos van en intentos_ingreso, no aquí).
-- Quién: el backend lo dice en cada transacción con  SET LOCAL app.usuario_id = '<uuid>'  (y app.ip);
-- si no lo dice, queda vacío = lo hizo el sistema. Al editar se guardan solo las columnas que cambiaron.
-- Se descarga en Markdown y se borra cada mes (vps/archivar.sh).

-- Los pagos al repartidor son números; los canales solo aceptan los estados de estado_canal
CREATE FUNCTION ajustes_validar() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.clave IN ('pago_entrega', 'pago_recogida')
     AND (jsonb_typeof(NEW.valor) <> 'number' OR (NEW.valor #>> '{}')::numeric < 0) THEN
    RAISE EXCEPTION '% debe ser un número en pesos, mayor o igual a 0', NEW.clave;
  END IF;
  IF NEW.clave = 'canales' THEN
    IF jsonb_typeof(NEW.valor) <> 'array' THEN RAISE EXCEPTION 'canales debe ser una lista'; END IF;
    PERFORM (c ->> 'estado')::estado_canal FROM jsonb_array_elements(NEW.valor) c;   -- falla si un estado no existe
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(NEW.valor) c WHERE coalesce(c ->> 'canal', '') = '' OR coalesce(c ->> 'texto', '') = '') THEN
      RAISE EXCEPTION 'Cada canal necesita nombre y texto';
    END IF;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_ajustes_validar BEFORE INSERT OR UPDATE ON ajustes FOR EACH ROW EXECUTE FUNCTION ajustes_validar();

CREATE TABLE auditoria (
  -- Llaves
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  usuario_id   uuid REFERENCES usuarios(id),
  tabla        text NOT NULL,
  registro_id  text NOT NULL,
  -- Lo que pone el sistema
  accion       text NOT NULL CHECK (accion IN ('crear', 'editar', 'borrar')),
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

-- Área para un punto: solo se entrega dentro de las áreas activas. Si el punto cae fuera, no devuelve nada y
-- el backend avisa que está fuera de cobertura. Las coordenadas solo se usan aquí, en el momento: no se guardan.
CREATE FUNCTION area_para_punto(lat double precision, lon double precision)
RETURNS TABLE (id integer, nombre text, tarifa numeric) LANGUAGE sql STABLE AS $$
  SELECT a.id, a.nombre, a.tarifa FROM areas a
   WHERE a.activa AND ST_Covers(a.contorno, ST_SetSRID(ST_MakePoint(lon, lat), 4326))
   ORDER BY a.id LIMIT 1
$$;

-- Localidad y UPZ de un punto (en Soacha y Funza, la misma comuna o sector en las dos). Si cae en un borde
-- o fuera del catálogo, el territorio más cercano a menos de 300 m; si no, vacío.
CREATE FUNCTION territorio_para_punto(lat double precision, lon double precision)
RETURNS TABLE (localidad_id text, upz_id text) LANGUAGE sql STABLE AS $$
  WITH p AS (SELECT ST_SetSRID(ST_MakePoint(lon, lat), 4326) AS g)
  SELECT
    (SELECT t.id FROM territorios t, p WHERE 'localidad' = ANY(t.capas) AND ST_DWithin(t.contorno, p.g, 0.003)
      ORDER BY ST_Distance(t.contorno, p.g), t.id LIMIT 1),
    (SELECT t.id FROM territorios t, p WHERE 'upz' = ANY(t.capas) AND ST_DWithin(t.contorno, p.g, 0.003)
      ORDER BY ST_Distance(t.contorno, p.g), t.id LIMIT 1)
$$;

-- Tarifa del envío según el área donde se recoge (la del comercio) y la del destino:
--   · las dos en la misma área: la tarifa de esa área (Bogotá → Bogotá: Bogotá).
--   · en áreas distintas: la más alta de las dos (Funza → Bogotá: Funza; Bogotá → Soacha: Soacha;
--     Soacha ↔ Funza: la más cara). Con Bogotá como la más barata, es cobrar la del municipio.
-- Sin resultado = el destino está fuera de cobertura.
CREATE FUNCTION tarifa_envio(p_comercio uuid, lat double precision, lon double precision) RETURNS numeric LANGUAGE sql STABLE AS $$
  SELECT greatest(ao.tarifa, d.tarifa)
  FROM comercios c JOIN areas ao ON ao.id = c.area_id, area_para_punto(lat, lon) d
  WHERE c.id = p_comercio
$$;

-- Al registrar un pedido: el backend ya trae la tarifa (tarifa_envio). Un comercio pausado o retirado no puede
-- crear pedidos. La base arma el número de guía (guia_nueva: 10 dígitos).
CREATE FUNCTION pedido_al_crear() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE est estado_usuario;
BEGIN
  IF NEW.estado <> 'por_recoger' THEN RAISE EXCEPTION 'Un pedido nuevo empieza en por_recoger'; END IF;
  SELECT estado INTO est FROM usuarios WHERE id = NEW.comercio_id;
  IF est <> 'activo' THEN RAISE EXCEPTION 'El comercio está % y no puede crear pedidos', est; END IF;
  IF NEW.codigo IS NULL THEN NEW.codigo := guia_nueva(); END IF;
  IF NEW.repartidor_recoge_id IS NOT NULL THEN NEW.recoge_asignado_en := now(); END IF;
  IF NEW.repartidor_entrega_id IS NOT NULL THEN NEW.entrega_asignado_en := now(); END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_pedidos_crear BEFORE INSERT ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_al_crear();

-- Al asignar (o quitar) un repartidor: queda la hora
CREATE FUNCTION pedido_asignar() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.repartidor_recoge_id IS DISTINCT FROM OLD.repartidor_recoge_id THEN
    NEW.recoge_asignado_en := CASE WHEN NEW.repartidor_recoge_id IS NULL THEN NULL ELSE now() END;
  END IF;
  IF NEW.repartidor_entrega_id IS DISTINCT FROM OLD.repartidor_entrega_id THEN
    NEW.entrega_asignado_en := CASE WHEN NEW.repartidor_entrega_id IS NULL THEN NULL ELSE now() END;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_pedidos_asignar BEFORE UPDATE OF repartidor_recoge_id, repartidor_entrega_id ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_asignar();

-- El estado solo avanza por la cadena de custodia y los finales no se reabren. Cada paso deja su hora.
-- Una novedad en reparto pasa a devolucion (suma un reintento); al volver a bodega queda sin repartidor de entrega.
CREATE FUNCTION pedido_cambio_estado() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.estado IS NOT DISTINCT FROM OLD.estado THEN RETURN NEW; END IF;
  IF NOT ((OLD.estado = 'por_recoger' AND NEW.estado IN ('recogido', 'cancelado'))
       OR (OLD.estado = 'recogido'    AND NEW.estado IN ('en_bodega', 'cancelado'))
       OR (OLD.estado = 'en_bodega'   AND NEW.estado IN ('en_reparto', 'no_entregado', 'cancelado'))
       OR (OLD.estado = 'en_reparto'  AND NEW.estado IN ('entregado', 'devolucion'))
       OR (OLD.estado = 'devolucion'  AND NEW.estado IN ('entregado', 'en_bodega'))) THEN
    RAISE EXCEPTION 'Paso no válido en %: % → %', OLD.codigo, OLD.estado, NEW.estado;
  END IF;
  IF NEW.estado = 'recogido' THEN NEW.recogido_en := now(); END IF;
  IF NEW.estado = 'en_bodega' THEN
    NEW.en_bodega_en := now();
    IF OLD.estado = 'devolucion' THEN   -- vuelve a la bolsa: el admin lo enruta de nuevo
      NEW.repartidor_entrega_id := NULL; NEW.entrega_asignado_en := NULL;
    END IF;
  END IF;
  IF NEW.estado = 'en_reparto' THEN NEW.en_camino_en := now(); END IF;
  IF NEW.estado = 'devolucion' THEN NEW.reintentos := OLD.reintentos + 1; END IF;
  IF OLD.estado = 'devolucion' AND NEW.estado = 'entregado' THEN NEW.reintentos := greatest(OLD.reintentos - 1, 0); END IF;
  IF NEW.estado IN ('entregado', 'no_entregado', 'cancelado') THEN NEW.cerrado_en := now(); END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER t_pedidos_estado BEFORE UPDATE OF estado ON pedidos FOR EACH ROW EXECUTE FUNCTION pedido_cambio_estado();

-- =====================================================================
--  11. VISTAS PARA EL PANEL (Resumen, Comercios, Repartidores, Mapa)
-- =====================================================================

-- Resumen por día
CREATE VIEW v_resumen_diario AS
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
CREATE VIEW v_repartidores AS
SELECT r.usuario_id AS repartidor_id, u.nombre, u.estado,
       count(p.id) FILTER (WHERE p.estado = 'entregado' AND p.repartidor_entrega_id = r.usuario_id)    AS entregas,
       count(p.id) FILTER (WHERE p.estado = 'no_entregado' AND p.repartidor_entrega_id = r.usuario_id) AS no_entregas,
       count(p.id) FILTER (WHERE p.estado NOT IN ('entregado', 'no_entregado', 'cancelado'))         AS activos
FROM repartidores r
JOIN usuarios u ON u.id = r.usuario_id
LEFT JOIN pedidos p ON r.usuario_id IN (p.repartidor_recoge_id, p.repartidor_entrega_id)
GROUP BY r.usuario_id, u.nombre, u.estado;

-- Por comercio
CREATE VIEW v_comercios AS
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
CREATE VIEW v_carga_repartidores AS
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
CREATE VIEW v_por_liquidar_repartidor AS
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

CREATE VIEW v_por_liquidar_comercio AS
SELECT p.comercio_id, u.nombre, jornada_de(p.cerrado_en) AS jornada, count(*)::int AS pedidos, sum(p.cobro - p.tarifa) AS monto
FROM pedidos p JOIN usuarios u ON u.id = p.comercio_id
WHERE p.estado = 'entregado' AND NOT p.liquidado_comercio
GROUP BY p.comercio_id, u.nombre, jornada_de(p.cerrado_en);

-- =====================================================================
--  12. MÉTRICAS (se calculan en vivo desde los pedidos: no hay tablas de métricas)
--  Los pedidos ya son el historial. Cada periodo es una fecha "desde" en hora de Bogotá.
--  Si algún día hiciera falta más velocidad: una vista materializada por día que arma Postgres.
-- =====================================================================
CREATE VIEW periodos AS
SELECT * FROM (VALUES
  ('dia',       1, jornada_de(now())),                -- la jornada de hoy (2:00 a. m. a 2:00 a. m.)
  ('semana',    2, jornada_de(now()) - 6),            -- las últimas 7 jornadas, contando hoy (igual que la API)
  ('mes',       3, jornada_de(now()) - 29),           -- las últimas 30
  ('6m',        4, jornada_de(now()) - 181),          -- las últimas 182
  ('anio',      5, jornada_de(now()) - 364),          -- las últimas 365
  ('historico', 6, '-infinity'::date)
) AS t (periodo, orden, desde);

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
       round(avg(extract(epoch FROM p.cerrado_en - p.en_camino_en) / 60) FILTER (WHERE p.estado = 'entregado')) AS minutos_promedio
FROM periodos pe
JOIN pedidos p ON jornada_de(p.creado) >= pe.desde
GROUP BY p.comercio_id, pe.periodo, pe.orden;

-- Métricas de cada repartidor por periodo, por ahora solo de entrega (los pedidos que le tocaba entregar)
CREATE VIEW v_metricas_repartidor AS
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

-- =====================================================================
--  13. AUDITORÍA AUTOMÁTICA
--  Un trigger en logísticas, usuarios, comercios, repartidores, pedidos y áreas escribe en auditoria cada
--  INSERT (crear), UPDATE (editar) y DELETE (borrar). Los cambios de un pedido salen de aquí: de estado
--  (quién lo pasó a en camino, entregado…) y de repartidor (quién lo tenía, a quién pasó, quién y cuándo).
-- =====================================================================
CREATE FUNCTION auditar() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  secretos text[] := ARRAY['clave_hash', 'token', 'token_hash'];   -- se anota que cambió, nunca el valor
  ruido    text[] := ARRAY['contador_pedidos', 'liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega'];   -- marcas automáticas: no se anotan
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
    ('logisticas', 'id'), ('usuarios', 'id'), ('comercios', 'id'), ('repartidores', 'usuario_id'),
    ('pedidos', 'id'), ('areas', 'id')) v(tabla, llave)
  LOOP
    EXECUTE format('CREATE TRIGGER t_%s_auditar AFTER INSERT OR UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION auditar(%L)', t.tabla, t.tabla, t.llave);
  END LOOP;
END $$;

-- Asignación semiautomática de recogidas (equipo del día y reglas) — ver migración 9
CREATE TABLE IF NOT EXISTS equipo_dia (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  jornada        date NOT NULL,
  repartidor_id  uuid NOT NULL REFERENCES usuarios(id),
  zonas          text[] NOT NULL DEFAULT '{}' CHECK (cardinality(zonas) <= 40),   -- ids de territorios preferidos; vacío = cualquiera
  max_paquetes   int CHECK (max_paquetes BETWEEN 1 AND 500),                        -- tope propio de paquetes ese día; vacío = sin tope propio
  creado_por     uuid REFERENCES usuarios(id),
  creado         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (jornada, repartidor_id)
);
CREATE INDEX IF NOT EXISTS equipo_dia_jornada_idx ON equipo_dia (jornada);

CREATE TABLE IF NOT EXISTS reglas_asignacion (
  id              smallint PRIMARY KEY DEFAULT 1 CHECK (id = 1),          -- una sola fila
  max_pedidos     int      DEFAULT 40 CHECK (max_pedidos BETWEEN 1 AND 500),     -- tope de pedidos por repartidor (vacío = sin límite)
  max_comercios   int      DEFAULT 12 CHECK (max_comercios BETWEEN 1 AND 100),   -- tope de paradas (comercios) por repartidor (vacío = sin límite)
  solo_su_zona    boolean  NOT NULL DEFAULT false,   -- si un repartidor tiene zonas, no recibe recogidas fuera de ellas
  peso_zona       smallint NOT NULL DEFAULT 4 CHECK (peso_zona BETWEEN 0 AND 5),        -- que caiga en sus zonas
  peso_historial  smallint NOT NULL DEFAULT 3 CHECK (peso_historial BETWEEN 0 AND 5),   -- que ya conozca el comercio o la zona (30 días)
  peso_cercania   smallint NOT NULL DEFAULT 3 CHECK (peso_cercania BETWEEN 0 AND 5),    -- que quede cerca de sus otras paradas
  peso_carga      smallint NOT NULL DEFAULT 3 CHECK (peso_carga BETWEEN 0 AND 5),       -- repartir parejo
  actualizado     timestamptz NOT NULL DEFAULT now()
);
INSERT INTO reglas_asignacion (id) VALUES (1) ON CONFLICT DO NOTHING;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 't_equipo_dia_auditar') THEN
    CREATE TRIGGER t_equipo_dia_auditar AFTER INSERT OR UPDATE OR DELETE ON equipo_dia FOR EACH ROW EXECUTE FUNCTION auditar('id');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 't_reglas_asignacion_auditar') THEN
    CREATE TRIGGER t_reglas_asignacion_auditar AFTER INSERT OR UPDATE OR DELETE ON reglas_asignacion FOR EACH ROW EXECUTE FUNCTION auditar('id');
  END IF;
END $$;


-- Versión del esquema: actualizar.sh aplica las migraciones de db/migraciones/ que falten
-- =====================================================================
--  Solicitudes: los pedidos de un comercio en una jornada, con un código aleatorio corto (ver migración 6)
-- =====================================================================

CREATE TABLE solicitudes (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  codigo       text NOT NULL UNIQUE CHECK (codigo ~ '^[2-9A-HJKMNP-Z]{7}$'),
  comercio_id  uuid NOT NULL REFERENCES comercios(id),
  jornada      date NOT NULL,
  creado       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (comercio_id, jornada),
  UNIQUE (id, comercio_id)              -- para la llave compuesta desde pedidos
);

-- Código aleatorio: 7 caracteres de un alfabeto de 31 (≈ 27 mil millones de combinaciones), sin sesgo
CREATE OR REPLACE FUNCTION solicitud_codigo_nuevo() RETURNS text LANGUAGE plpgsql VOLATILE AS $$
DECLARE a constant text := '23456789ABCDEFGHJKMNPQRSTUVWXYZ'; b bytea; c text; i int; v int;
BEGIN
  LOOP
    c := ''; b := gen_random_bytes(32); i := 0;
    WHILE length(c) < 7 AND i < 32 LOOP
      v := get_byte(b, i); i := i + 1;
      IF v < 248 THEN c := c || substr(a, (v % 31) + 1, 1); END IF;   -- 248 = 8 × 31: se descartan los que sesgarían
    END LOOP;
    EXIT WHEN length(c) = 7 AND NOT EXISTS (SELECT 1 FROM solicitudes WHERE codigo = c);
  END LOOP;
  RETURN c;
END $$;

-- La solicitud del comercio en esa jornada (la crea si aún no existe; segura con pedidos creados a la vez)
CREATE OR REPLACE FUNCTION solicitud_de(p_comercio uuid, p_jornada date) RETURNS uuid LANGUAGE plpgsql VOLATILE AS $$
DECLARE sid uuid;
BEGIN
  SELECT id INTO sid FROM solicitudes WHERE comercio_id = p_comercio AND jornada = p_jornada;
  IF sid IS NULL THEN
    INSERT INTO solicitudes (codigo, comercio_id, jornada) VALUES (solicitud_codigo_nuevo(), p_comercio, p_jornada)
      ON CONFLICT (comercio_id, jornada) DO NOTHING RETURNING id INTO sid;
    IF sid IS NULL THEN SELECT id INTO sid FROM solicitudes WHERE comercio_id = p_comercio AND jornada = p_jornada; END IF;
  END IF;
  RETURN sid;
END $$;

ALTER TABLE pedidos ADD COLUMN solicitud_id uuid;


ALTER TABLE pedidos ALTER COLUMN solicitud_id SET NOT NULL;
ALTER TABLE pedidos DROP CONSTRAINT IF EXISTS pedidos_solicitud_fk;
ALTER TABLE pedidos ADD CONSTRAINT pedidos_solicitud_fk FOREIGN KEY (solicitud_id, comercio_id) REFERENCES solicitudes (id, comercio_id);
CREATE INDEX pedidos_solicitud_idx ON pedidos (solicitud_id);

-- Al crear un pedido, la base le pone su solicitud (lo que mande la API se ignora)
CREATE OR REPLACE FUNCTION pedido_al_crear() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE est estado_usuario;
BEGIN
  IF NEW.estado <> 'por_recoger' THEN RAISE EXCEPTION 'Un pedido nuevo empieza en por_recoger'; END IF;
  SELECT estado INTO est FROM usuarios WHERE id = NEW.comercio_id;
  IF est <> 'activo' THEN RAISE EXCEPTION 'El comercio está % y no puede crear pedidos', est; END IF;
  IF NEW.codigo IS NULL THEN NEW.codigo := guia_nueva(); END IF;
  NEW.solicitud_id := solicitud_de(NEW.comercio_id, jornada_de(coalesce(NEW.creado, now())));
  IF NEW.repartidor_recoge_id IS NOT NULL THEN NEW.recoge_asignado_en := now(); END IF;
  IF NEW.repartidor_entrega_id IS NOT NULL THEN NEW.entrega_asignado_en := now(); END IF;
  RETURN NEW;
END $$;

-- La solicitud de un pedido no se cambia (igual que su código, su comercio y su fecha de creación)
CREATE OR REPLACE FUNCTION pedido_proteger() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE liquidando boolean := coalesce(current_setting('app.liquidando', true), '') = 'si';
BEGIN
  IF NEW.codigo <> OLD.codigo OR NEW.comercio_id <> OLD.comercio_id OR NEW.creado <> OLD.creado
     OR NEW.solicitud_id IS DISTINCT FROM OLD.solicitud_id THEN
    RAISE EXCEPTION 'El código, el comercio, la solicitud y la fecha de creación de un pedido no se cambian';
  END IF;
  IF NEW.estado = OLD.estado AND (NEW.en_camino_en IS DISTINCT FROM OLD.en_camino_en OR NEW.cerrado_en IS DISTINCT FROM OLD.cerrado_en
       OR NEW.recogido_en IS DISTINCT FROM OLD.recogido_en OR NEW.en_bodega_en IS DISTINCT FROM OLD.en_bodega_en
       OR NEW.reintentos IS DISTINCT FROM OLD.reintentos) THEN
    RAISE EXCEPTION 'Las horas de cada paso y los reintentos los pone la base';
  END IF;
  IF (NEW.recoge_asignado_en IS DISTINCT FROM OLD.recoge_asignado_en AND NEW.repartidor_recoge_id IS NOT DISTINCT FROM OLD.repartidor_recoge_id)
     OR (NEW.entrega_asignado_en IS DISTINCT FROM OLD.entrega_asignado_en AND NEW.repartidor_entrega_id IS NOT DISTINCT FROM OLD.repartidor_entrega_id) THEN
    RAISE EXCEPTION 'La hora de asignación la pone la base';
  END IF;
  IF (NEW.liquidado_comercio, NEW.liquidado_recoge, NEW.liquidado_entrega)
     IS DISTINCT FROM (OLD.liquidado_comercio, OLD.liquidado_recoge, OLD.liquidado_entrega) THEN
    IF NOT liquidando THEN RAISE EXCEPTION 'Un pedido se marca liquidado solo al hacer una liquidación'; END IF;
    IF (OLD.liquidado_comercio AND NOT NEW.liquidado_comercio) OR (OLD.liquidado_recoge AND NOT NEW.liquidado_recoge)
       OR (OLD.liquidado_entrega AND NOT NEW.liquidado_entrega) THEN
      RAISE EXCEPTION 'Una liquidación no se deshace';
    END IF;
  END IF;
  IF OLD.estado IN ('entregado', 'no_entregado', 'cancelado')
     AND (to_jsonb(NEW) - ARRAY['liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega'])
         IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['liquidado_comercio', 'liquidado_recoge', 'liquidado_entrega']) THEN
    RAISE EXCEPTION 'El pedido % está % y ya no se edita', OLD.codigo, OLD.estado;
  END IF;
  RETURN NEW;
END $$;

-- Una solicitud no se edita ni se borra (su código es la referencia del día para el comercio y el repartidor)
CREATE OR REPLACE FUNCTION solicitud_proteger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Una solicitud no se edita ni se borra';
END $$;
DROP TRIGGER IF EXISTS t_solicitudes_proteger ON solicitudes;
CREATE TRIGGER t_solicitudes_proteger BEFORE UPDATE OR DELETE ON solicitudes FOR EACH ROW EXECUTE FUNCTION solicitud_proteger();
DROP TRIGGER IF EXISTS t_solicitudes_auditar ON solicitudes;
CREATE TRIGGER t_solicitudes_auditar AFTER INSERT OR UPDATE OR DELETE ON solicitudes FOR EACH ROW EXECUTE FUNCTION auditar('id');


CREATE TABLE esquema_version (version int PRIMARY KEY, aplicada timestamptz NOT NULL DEFAULT now());
INSERT INTO esquema_version (version) VALUES (12);

COMMIT;
