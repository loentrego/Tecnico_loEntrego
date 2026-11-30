#!/usr/bin/env bash
# =====================================================================
#  LoEntrego · Archivo mensual del historial
#  El día 1 de cada mes descarga en Markdown lo del mes (o meses) anterior y lo borra de la base:
#    · auditoria          (cambios en cuentas, pedidos y territorio)
#    · intentos_ingreso   (ingresos y fallos)
#    · sesiones           (las ya cerradas: vencidas a las 2:00 a. m. o cerradas antes)
#    · enlaces_registro   (los que vencieron sin usarse)
#  Los archivos quedan en /srv/loentrego/archivo/AAAA-MM/ y, si hay remoto de rclone "respaldo",
#  también en la nube (respaldo:loentrego-archivo/AAAA-MM/).
#  Primero escribe los archivos; solo si todo salió bien borra lo que descargó.
#  Uso: bash archivar.sh  (lo corre cron el día 1 a las 3:40 a. m.)
# =====================================================================
set -euo pipefail
umask 077   # el historial tiene datos personales: solo lo lee su dueño
source /srv/loentrego/.env
export TZ=America/Bogota

CORTE=$(date +%Y-%m-01)                          # se archiva todo lo anterior a este día
MES=$(date -d "$CORTE -1 day" +%Y-%m)            # nombre de la carpeta: el mes que terminó
DIR=/srv/loentrego/archivo/$MES
mkdir -p "$DIR"
LIMITE="('$CORTE'::timestamp AT TIME ZONE 'America/Bogota')"

psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -At <<SQL
-- Texto seguro para una celda de tabla Markdown
CREATE FUNCTION pg_temp.md(t text) RETURNS text LANGUAGE sql AS \$\$
  SELECT replace(replace(coalesce(t, ''), '|', '\|'), E'\n', ' ')
\$\$;
CREATE FUNCTION pg_temp.hora(t timestamptz) RETURNS text LANGUAGE sql AS \$\$
  SELECT to_char(t AT TIME ZONE 'America/Bogota', 'YYYY-MM-DD HH24:MI:SS')
\$\$;

\o $DIR/auditoria.md
\qecho '# Auditoría · hasta $CORTE (hora de Bogotá)'
\qecho ''
\qecho '| Cuándo | Quién | Tabla | Registro | Acción | Antes | Después |'
\qecho '|---|---|---|---|---|---|---|'
SELECT format('| %s | %s | %s | %s | %s | %s | %s |', pg_temp.hora(a.ocurrido), coalesce(u.usuario::text, 'sistema'),
              a.tabla, a.registro_id, a.accion, pg_temp.md(a.antes::text), pg_temp.md(a.despues::text))
FROM auditoria a LEFT JOIN usuarios u ON u.id = a.usuario_id
WHERE a.ocurrido < $LIMITE ORDER BY a.id;

\o $DIR/intentos_ingreso.md
\qecho '# Intentos de ingreso · hasta $CORTE'
\qecho ''
\qecho '| Cuándo | Usuario | Entró | IP |'
\qecho '|---|---|---|---|'
SELECT format('| %s | %s | %s | %s |', pg_temp.hora(ocurrido), pg_temp.md(usuario::text), CASE WHEN exitoso THEN 'sí' ELSE 'no' END, coalesce(host(ip), ''))
FROM intentos_ingreso WHERE ocurrido < $LIMITE ORDER BY id;

\o $DIR/sesiones.md
\qecho '# Sesiones cerradas · hasta $CORTE'
\qecho ''
\qecho '| Inició | Usuario | Dispositivo | IP | Se cerró |'
\qecho '|---|---|---|---|---|'
SELECT format('| %s | %s | %s | %s | %s |', pg_temp.hora(s.creado), u.usuario, pg_temp.md(s.dispositivo), coalesce(host(s.ip), ''),
              pg_temp.hora(coalesce(s.revocado_en, cierre_sesion(s.creado))))
FROM sesiones s JOIN usuarios u ON u.id = s.usuario_id
WHERE s.creado < $LIMITE AND (s.revocado_en IS NOT NULL OR cierre_sesion(s.creado) <= now()) ORDER BY s.creado;

\o $DIR/enlaces_vencidos.md
\qecho '# Enlaces de registro que vencieron sin usarse · hasta $CORTE'
\qecho ''
\qecho '| Creado | Por | Rol | Nota | Venció |'
\qecho '|---|---|---|---|---|'
SELECT format('| %s | %s | %s | %s | %s |', pg_temp.hora(e.creado), u.usuario, e.rol, pg_temp.md(e.nota), pg_temp.hora(e.vence))
FROM enlaces_registro e JOIN usuarios u ON u.id = e.creado_por
WHERE e.vence < $LIMITE ORDER BY e.creado;
\o

-- Todo quedó escrito: ahora sí se borra (en una sola transacción)
BEGIN;
DELETE FROM auditoria        WHERE ocurrido < $LIMITE;
DELETE FROM intentos_ingreso WHERE ocurrido < $LIMITE;
DELETE FROM sesiones         WHERE creado < $LIMITE AND (revocado_en IS NOT NULL OR cierre_sesion(creado) <= now());
DELETE FROM enlaces_registro WHERE vence < $LIMITE;
COMMIT;
SQL

if command -v rclone >/dev/null && rclone listremotes | grep -q '^respaldo:'; then
  rclone copy "$DIR" "respaldo:loentrego-archivo/$MES" --quiet
fi
echo "$(date -Is) archivo ok: $MES ($(du -sh "$DIR" | cut -f1)) en $DIR"
