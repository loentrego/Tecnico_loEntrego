#!/usr/bin/env bash
# =====================================================================
#  LoEntrego · Actualizar el VPS con lo último de GitHub (se corre como root: sudo bash actualizar.sh)
#  Trae los frontends, la API y la configuración de Nginx; instala lo de la API, la arranca y comprueba.
#  Es seguro correrlo las veces que quieras. No toca los archivos .on de mantenimiento.
#
#    sudo bash actualizar.sh                 → actualiza todo
#    sudo bash actualizar.sh --base-nueva    → además vuelve a crear la base desde db/esquema.sql, territorios.sql y semilla.sql
#                                              (solo se deja si la base no tiene más usuarios que "tecnico";
#                                               antes guarda una copia en /srv/loentrego/respaldos/)
# =====================================================================
set -euo pipefail
R=/srv/loentrego
GH=https://github.com/loentrego
DB_NAME=loentrego
APP_USER=loentrego
paso() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
aviso() { printf '\033[1;33m%s\033[0m\n' "$*"; }
[ "$(id -u)" = 0 ] || { echo "Córrelo con sudo."; exit 1; }

# git como root sobre carpetas de otros usuarios: se permite solo esa carpeta, en ese comando (nada global)
g() { local dir=$1; shift; git -c safe.directory="$dir" -C "$dir" "$@"; }
# Clona el repo o lo trae al día (solo avanza: si alguien cambió archivos a mano en el servidor, avisa y para)
traer() {
  local repo=$1 dir=$2
  if [ -d "$dir/.git" ]; then
    g "$dir" pull -q --ff-only origin main || { echo "No pude actualizar $dir (¿cambios hechos a mano ahí?). Revísalo con: git -C $dir status"; exit 1; }
  elif [ -d "$dir" ] && [ -n "$(ls -A "$dir" 2>/dev/null)" ]; then
    echo "$dir ya tiene archivos pero no es un repo de git. Muévelo (mv $dir $dir.viejo) y vuelve a correr."; exit 1
  else
    rm -rf "$dir"; git clone -q "$GH/$repo.git" "$dir"
  fi
  echo "  $repo → $dir ($(g "$dir" log -1 --format='%h %cr'))"
}

paso "Código desde GitHub"
# Una versión anterior de este script dejó safe.directory='*' en la configuración de root: se quita
git config --global --unset-all safe.directory '^\*$' 2>/dev/null || true
mkdir -p "$R/www"
traer Frontend_MainWeb      "$R/www/web"
traer Frontend_AppWeb       "$R/www/app"
traer Frontend_Admin        "$R/www/admin"
traer Frontend_maintenance  "$R/www/mantenimiento"
traer Frontend_Links        "$R/www/links"
traer Backend_LoEntrego     "$R/backend"
traer Tecnico_loEntrego     "$R/tecnico"

paso "Formularios de registro en app.loentrego.com/registro/"
mkdir -p "$R/www/registro"
ln -sfn "$R/www/links/form repartidor" "$R/www/registro/repartidor"
ln -sfn "$R/www/links/form admin"      "$R/www/registro/admin"
ln -sfn "$R/www/links/form comercio"   "$R/www/registro/comercio"
ln -sfn "$R/www/links/registro-comun.js" "$R/www/registro/registro-comun.js"
chown -R despliegue:despliegue "$R/www"

paso "API: dependencias y carpeta"
# Las dependencias se instalan como el usuario de la app (sin root): sus scripts no pueden tocar el sistema
chown -R "$APP_USER":"$APP_USER" "$R/backend"
sudo -u "$APP_USER" -H bash -c "cd '$R/backend' && npm ci --omit=dev --no-audit --no-fund --loglevel=error"
if [ -d "$R/api" ] && [ ! -L "$R/api" ]; then
  rmdir "$R/api" 2>/dev/null || { echo "$R/api tiene archivos de antes. Muévelo (mv $R/api $R/api.viejo) y vuelve a correr."; exit 1; }
fi
ln -sfn "$R/backend/api" "$R/api"
# La API prende/apaga el mantenimiento desde el panel de sistema: necesita escribir en esa carpeta
usermod -aG despliegue "$APP_USER"
mkdir -p "$R/respaldos" "$R/logs" "$R/fotos" && chown "$APP_USER":"$APP_USER" "$R/respaldos" "$R/logs" "$R/fotos"
# Fotos de las entregas (lugar, quien recibe, pago): datos personales, solo las lee la API
chmod 700 "$R/fotos"
# Respaldos y archivo tienen datos personales y hashes de claves: solo los lee el usuario de la app (y root)
chmod 700 "$R/respaldos"; find "$R/respaldos" -type f -exec chmod 600 {} +
[ -d "$R/archivo" ] && { chmod 700 "$R/archivo"; find "$R/archivo" -type f -exec chmod 600 {} +; }

paso "Base de datos"
set -a; . "$R/.env"; set +a
psqlp() { sudo -u postgres psql -d "$DB_NAME" -tAc "$1"; }
if [ "${1:-}" = "--base-nueva" ]; then
  otros=$(psqlp "SELECT count(*) FROM usuarios WHERE usuario <> 'tecnico'" 2>/dev/null || echo 0)
  if [ "$otros" != "0" ]; then echo "La base ya tiene $otros usuario(s) además de tecnico: no la borro. Nada cambió en la base."; exit 1; fi
  copia="$R/respaldos/antes-de-base-nueva-$(date +%Y%m%d-%H%M).dump"
  ( umask 077; sudo -u postgres pg_dump -Fc "$DB_NAME" > "$copia" ) 2>/dev/null && echo "  Copia de la base anterior: $copia" || true
  systemctl stop loentrego-api 2>/dev/null || true
  sudo -u postgres dropdb --if-exists "$DB_NAME"
  sudo -u postgres createdb -O "$APP_USER" "$DB_NAME"
  sudo -u postgres psql -q -d "$DB_NAME" -c 'CREATE EXTENSION IF NOT EXISTS postgis; CREATE EXTENSION IF NOT EXISTS citext; CREATE EXTENSION IF NOT EXISTS pgcrypto;'
  psql "$DATABASE_URL" -q -v ON_ERROR_STOP=1 -f "$R/tecnico/db/esquema.sql"
  psql "$DATABASE_URL" -q -v ON_ERROR_STOP=1 -f "$R/tecnico/db/territorios.sql"
  psql "$DATABASE_URL" -q -v ON_ERROR_STOP=1 -f "$R/tecnico/db/semilla.sql"
  echo "  Base creada de nuevo. Usuarios: $(psqlp "SELECT string_agg(usuario, ', ') FROM usuarios")"
fi
# Migraciones: cambios de la base que no la borran (db/migraciones/NNN_nombre.sql). Se aplican en orden las que
# falten según esquema_version; antes de cada una se guarda una copia de la base en /srv/loentrego/respaldos/.
version=$(psqlp "SELECT CASE WHEN to_regclass('public.esquema_version') IS NULL THEN 1 ELSE (SELECT coalesce(max(version), 1) FROM esquema_version) END" 2>/dev/null || echo 1)
for m in "$R"/tecnico/db/migraciones/[0-9][0-9][0-9]_*.sql; do
  [ -e "$m" ] || continue
  n=$((10#$(basename "$m" | cut -c1-3)))
  [ "$n" -gt "$version" ] || continue
  copia="$R/respaldos/antes-de-migracion-$n-$(date +%Y%m%d-%H%M).dump"
  ( umask 077; sudo -u postgres pg_dump -Fc "$DB_NAME" > "$copia" ) && chown "$APP_USER":"$APP_USER" "$copia"
  echo "  Aplicando migración $(basename "$m") (copia previa: $copia)"
  systemctl stop loentrego-api 2>/dev/null || true
  ( cd "$(dirname "$m")" && psql "$DATABASE_URL" -q -v ON_ERROR_STOP=1 -f "$(basename "$m")" ) \
    || { aviso "La migración $(basename "$m") falló: la base quedó como estaba en la parte que no terminó. Copia previa: $copia"; exit 1; }
  version=$n
done

# ¿La base tiene la versión del esquema que usa la API?
falta=""
for obj in v_comercios v_repartidores enlaces_registro liquidaciones_repartidor; do
  [ "$(psqlp "SELECT to_regclass('public.$obj') IS NOT NULL")" = "t" ] || falta="$falta $obj"
done
[ "$(psqlp "SELECT count(*) FROM information_schema.columns WHERE table_name='enlaces_registro' AND column_name='logistica_id'")" = "1" ] || falta="$falta enlaces_registro.logistica_id"
[ "$(psqlp "SELECT count(*) FROM pg_proc WHERE proname='cierre_sesion'")" != "0" ] || falta="$falta cierre_sesion()"
if [ -n "$falta" ]; then
  aviso "La base es de una versión anterior del esquema (falta:$falta)."
  aviso "Como todavía solo está el usuario tecnico, lo fácil es crearla de nuevo:  sudo bash $0 --base-nueva"
  exit 1
fi
echo "  Esquema al día. Usuarios: $(psqlp "SELECT string_agg(usuario || ' (' || rol || ')', ', ') FROM usuarios")"

paso "Respaldo diario y archivo mensual (las versiones del repo)"
install -m 750 -o "$APP_USER" -g "$APP_USER" "$R/tecnico/vps/respaldo.sh" "$R/respaldo.sh"
install -m 750 -o "$APP_USER" -g "$APP_USER" "$R/tecnico/vps/archivar.sh" "$R/archivar.sh"

paso "Nginx"
DIR="$R/tecnico/vps"
install -m 644 "$DIR/nginx-comun.conf" /etc/nginx/snippets/loentrego-comun.conf
install -m 644 "$DIR/nginx-seguridad.conf" /etc/nginx/snippets/loentrego-seguridad.conf
install -m 644 "$DIR/nginx-api.conf" /etc/nginx/snippets/loentrego-api.conf
rm -f /etc/nginx/conf.d/loentrego-sitio.conf
# El archivo de los sitios lo modificó certbot (HTTPS): no se reemplaza, solo se le agrega lo que falte.
SITIO=/etc/nginx/sites-available/loentrego
cp -a "$SITIO" /root/nginx-loentrego.antes
if ! grep -q 'location \^~ /registro/' "$SITIO"; then
  python3 - "$SITIO" "$DIR/nginx-app.conf" <<'PY'
import re, sys
sitio, fuente = sys.argv[1], sys.argv[2]
s, f = open(sitio).read(), open(fuente).read()
bloque = f[f.index('  # Formularios de registro'):f.index('  location / {', f.index('location ^~ /registro/'))]
marca = re.search(r'  location / \{\n\s*set \$cerrado 0;\n\s*if \(-f /srv/loentrego/mantenimiento/app\.on\)', s)
if not marca: sys.exit('No encontré el bloque de app.loentrego.com en ' + sitio)
open(sitio, 'w').write(s[:marca.start()] + bloque + s[marca.start():])
PY
  echo "  Agregado /registro/ a app.loentrego.com"
fi
# La web lee datos públicos en cada visita: el límite de "formularios" (5 por minuto) era muy corto para eso
sed -i 's/limit_req zone=formularios burst=10 nodelay;/limit_req zone=api burst=20 nodelay;/' "$SITIO"
if ! grep -q 'HTML: revalidar siempre' "$SITIO"; then
  sed -i '/^  location \/ {$/a\    expires -1;   # HTML: revalidar siempre' "$SITIO"
  echo "  HTML sin caché vieja en los sitios"
fi
if nginx -t 2>/dev/null; then systemctl reload nginx; echo "  Nginx recargado."
else aviso "Nginx no aceptó el cambio: vuelvo al archivo anterior."; cp -a /root/nginx-loentrego.antes "$SITIO"; nginx -t; fi

paso "Arrancar la API"
systemctl daemon-reload
systemctl restart loentrego-api
for i in 1 2 3 4 5 6 7 8 9 10; do curl -sf http://127.0.0.1:3000/api/salud >/dev/null && break; sleep 1; done
if curl -sf http://127.0.0.1:3000/api/salud >/dev/null; then echo "  API funcionando."; else
  aviso "La API no respondió. Últimas líneas del registro:"; journalctl -u loentrego-api -n 30 --no-pager; exit 1; fi

paso "Comprobación"
for h in loentrego.com app.loentrego.com admin.loentrego.com; do
  printf '  https://%-22s → %s\n' "$h" "$(curl -s -o /dev/null -w '%{http_code}' "https://$h/")"
done
printf '  %-30s → %s\n' "https://app.loentrego.com/api/salud" "$(curl -s -o /dev/null -w '%{http_code}' https://app.loentrego.com/api/salud)"
echo "  (503 = mantenimiento, es lo esperado: sitios y API quedan cerrados salvo para quien entra con el candado)"
echo
echo "Listo. Entra: https://admin.loentrego.com → candado al pie → clave → usuario tecnico."
