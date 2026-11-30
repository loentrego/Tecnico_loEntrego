# LoEntrego · Instalar el VPS (guía para quien lo haga, persona o Claude)

Todo el código ya está en GitHub (repos públicos de `loentrego`). Esta guía instala el servidor **real**,
sin datos de ejemplo, con los 3 sitios detrás de la página de mantenimiento hasta que el equipo los abra.

## Qué queda al terminar
- Ubuntu 22.04/24.04 con firewall (solo SSH, HTTP y HTTPS), fail2ban y actualizaciones de seguridad automáticas.
- PostgreSQL 16 + PostGIS con la base `loentrego` (esquema + semilla: catálogos y **un solo usuario, `tecnico`**).
- Nginx con HTTPS (Let's Encrypt) para `loentrego.com`, `www`, `app` y `admin`. Todo HTTP redirige a HTTPS.
- Los 3 sitios en **mantenimiento**: el equipo entra con el candado del pie de página + la clave técnica.
- Respaldo diario de la base (3:15 a. m.) y archivo mensual del historial en Markdown (día 1, 3:40 a. m.).
- **Falta la API** (Node.js): hasta que esté, las pantallas no guardan en la base. No abrir al público antes.

## Antes de empezar (lo hace el dueño)
1. En Namecheap → Advanced DNS: 4 registros **A** a la IP del VPS: `@`, `www`, `app`, `admin`.
2. Entrar al VPS por SSH con llave (no con contraseña):
   ```bash
   ssh-keygen -t ed25519 -C loentrego
   type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh root@IP "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
   ssh root@IP "cat /etc/os-release | head -2"     # debe decir Ubuntu 22.04 o 24.04
   ```
3. Tener a mano la **clave técnica** (la misma del usuario `tecnico` y del candado). Nunca se escribe en el repo.

## Instalación (en el VPS, como root)
```bash
apt-get update && apt-get install -y git
git clone https://github.com/loentrego/Tecnico_loEntrego.git /root/tecnico
cd /root/tecnico/vps
DOMINIO=loentrego.com CORREO=contacto@loentrego.com PASO_TECNICO='LA_CLAVE_TECNICA' bash instalar.sh
```
`instalar.sh` es idempotente (se puede correr otra vez). Si Certbot falla, revisar el DNS y volver a correrlo.

## Base de datos
```bash
source /srv/loentrego/.env
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f /srv/loentrego/tecnico/db/esquema.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f /srv/loentrego/tecnico/db/territorios.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f /srv/loentrego/tecnico/db/semilla.sql
psql "$DATABASE_URL" -c "SELECT usuario, rol FROM usuarios"     # solo: tecnico | admin
```

## Pantallas (cada repo a su carpeta)
```bash
cd /srv/loentrego/www
git clone https://github.com/loentrego/Frontend_MainWeb.git web
git clone https://github.com/loentrego/Frontend_AppWeb.git app
git clone https://github.com/loentrego/Frontend_Admin.git admin
git clone https://github.com/loentrego/Frontend_maintenance.git mantenimiento
chown -R despliegue:despliegue /srv/loentrego/www
nginx -t && systemctl reload nginx
```
Para actualizar después: `cd /srv/loentrego/www/<sitio> && git pull`.

## Actualizar (cada vez que haya cambios en GitHub)
También aplica solas las migraciones de la base que falten (`db/migraciones/`), con una copia previa en `/srv/loentrego/respaldos/`.
Un solo comando trae todos los repos, instala la API, agrega `/registro/` a Nginx y arranca todo:
```bash
sudo bash /srv/loentrego/tecnico/vps/actualizar.sh
```
La primera vez, si `/srv/loentrego/tecnico` no existe:
```bash
sudo git clone https://github.com/loentrego/Tecnico_loEntrego.git /srv/loentrego/tecnico
sudo bash /srv/loentrego/tecnico/vps/actualizar.sh
```
Si avisa que la base es de una versión anterior y solo existe el usuario `tecnico`: `sudo bash /srv/loentrego/tecnico/vps/actualizar.sh --base-nueva`
(guarda antes una copia en `/srv/loentrego/respaldos/`).

## Comprobar
```bash
ls /srv/loentrego/mantenimiento/                  # web.on app.on admin.on
curl -sI https://admin.loentrego.com | head -1     # 503 (mantenimiento) sin el pase
curl -sI http://loentrego.com | head -3            # 301 → https
```
En el navegador: `https://admin.loentrego.com` → candado al pie → clave → login → `tecnico` + clave.

## Seguridad que falta después de instalar (no la hace instalar.sh todavía)
- Dejar SSH solo con llave: en `/etc/ssh/sshd_config` → `PasswordAuthentication no` y `PermitRootLogin prohibit-password`,
  luego `systemctl restart ssh` (probar en otra terminal antes de cerrar la actual).
- Usuario de base solo para la API (sin poder borrar `auditoria` ni cambiar la estructura).
- `chmod 700 /srv/loentrego/archivo` (el historial mensual tiene datos personales).
- rclone con capa cifrada para respaldos y archivo (`rclone config` → remoto `respaldo`).

## Abrir al público (solo cuando la API esté lista y probada)
```bash
rm /srv/loentrego/mantenimiento/*.on
```
