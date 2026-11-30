#!/usr/bin/env bash
# =====================================================================
#  LoEntrego · Calles con más detalle para el mapa del panel admin (solo admin)
#  Baja de OpenStreetMap (Overpass) las vías de Bogotá, Soacha y Funza —avenidas, calles y también las
#  residenciales— y las guarda en /srv/loentrego/www/admin/Scripts/bogota-calles-detalle.txt.
#  El mapa del admin usa ese archivo si existe (si no, sigue con el liviano de siempre).
#  El archivo no está en el repo (es un dato bajado, © colaboradores de OpenStreetMap, ODbL).
#
#    sudo bash calles-detalle.sh          → lo baja o lo vuelve a bajar (tarda 1 a 3 minutos)
# =====================================================================
set -euo pipefail
DESTINO=/srv/loentrego/www/admin/Scripts/bogota-calles-detalle.txt
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[ "$(id -u)" = 0 ] || { echo "Córrelo con sudo."; exit 1; }

echo "Bajando las calles de OpenStreetMap (puede tardar)…"
# Mismo recuadro que el mapa (LAT 4.465–4.808, LON -74.288 – -74.016)
CONSULTA='[out:json][timeout:240];
way["highway"~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|motorway_link|trunk_link|primary_link|secondary_link)$"](4.465,-74.288,4.808,-74.016);
out geom;'
# Overpass rechaza (406) los pedidos que llegan con la identificación genérica de curl: se manda una propia.
# Los servidores públicos a veces están saturados (502/504) o no contestan: se prueban varios y se reintenta
# hasta 4 rondas, esperando 2 minutos entre una y otra. Se muestra el motivo de cada fallo.
AGENTE="LoEntrego-mapa/1.0 (descarga ocasional de calles para un mapa interno)"
SERVIDORES="https://overpass-api.de/api/interpreter https://maps.mail.ru/osm/tools/overpass/api/interpreter https://overpass.kumi.systems/api/interpreter https://overpass.private.coffee/api/interpreter"
ok=""
for ronda in 1 2 3 4; do
  for servidor in $SERVIDORES; do
    codigo=$(curl -s -m 300 -A "$AGENTE" -H "Accept: application/json" --data-urlencode "data=$CONSULTA" \
             -o "$TMP/osm.json" -w '%{http_code}' "$servidor" || echo "sin respuesta")
    if [ "$codigo" = "200" ] && python3 -c "import json,sys; json.load(open(sys.argv[1]))['elements']" "$TMP/osm.json" 2>/dev/null; then ok=1; break 2; fi
    case "$codigo" in
      429|502|503|504) motivo="saturado ($codigo)";;
      000|"sin respuesta") motivo="no contestó";;
      200) motivo="respuesta incompleta";;
      *) motivo="error $codigo";;
    esac
    echo "  Ronda $ronda · $servidor: $motivo"
  done
  [ "$ronda" -lt 4 ] && { echo "  Espero 2 minutos y vuelvo a intentar…"; sleep 120; }
done
[ -n "$ok" ] || { echo "No se pudo bajar de ningún servidor de Overpass después de 4 intentos. Prueba más tarde (de noche suelen estar más libres)."; exit 1; }

python3 - "$TMP/osm.json" "$TMP/calles.txt" <<'PY'
import json, sys
ESCALA = 20000        # 1/20000 de grado ≈ 5 m (el archivo liviano usa 1/5000 ≈ 22 m)
TOL = 0.00003         # simplificación ≈ 3 m: misma forma, menos puntos
TIPO = {'motorway': 'A', 'trunk': 'A', 'primary': 'A', 'motorway_link': 'A', 'trunk_link': 'A', 'primary_link': 'A',
        'secondary': 'C', 'secondary_link': 'C', 'tertiary': 'C', 'unclassified': 'C',
        'residential': 'R', 'living_street': 'R'}

def simplificar(p, tol):
    if len(p) < 3: return p
    a, b = p[0], p[-1]; dx, dy = b[0] - a[0], b[1] - a[1]; L = (dx * dx + dy * dy) ** 0.5 or 1e-12
    dmax, idx = 0, 0
    for i in range(1, len(p) - 1):
        d = abs(dy * (p[i][0] - a[0]) - dx * (p[i][1] - a[1])) / L
        if d > dmax: dmax, idx = d, i
    if dmax <= tol: return [a, b]
    return simplificar(p[:idx + 1], tol)[:-1] + simplificar(p[idx:], tol)

def codificar(pts):
    out, pla, plo = [], 0, 0
    for la, lo in pts:
        ila, ilo = round(la * ESCALA), round(lo * ESCALA)
        for v in (ila - pla, ilo - plo):
            v = ~(v << 1) if v < 0 else v << 1
            while v >= 0x20:
                out.append(chr((0x20 | (v & 0x1f)) + 63)); v >>= 5
            out.append(chr(v + 63))
        pla, plo = ila, ilo
    return ''.join(out)

d = json.load(open(sys.argv[1]))
lineas, n = [], {'A': 0, 'C': 0, 'R': 0}
for w in d.get('elements', []):
    t = TIPO.get(w.get('tags', {}).get('highway'))
    g = w.get('geometry')
    if not t or not g or len(g) < 2: continue
    pts = simplificar([(q['lat'], q['lon']) for q in g], TOL)
    lineas.append(t + codificar(pts)); n[t] += 1
cab = f'# © colaboradores de OpenStreetMap (ODbL). Formato: A=avenida, C=calle, R=residencial; "polyline" (grados/{ESCALA}).\n#escala {ESCALA}\n'
open(sys.argv[2], 'w').write(cab + '\n'.join(lineas) + '\n')
print(f"  {n['A']} avenidas, {n['C']} calles y {n['R']} residenciales")
PY

install -m 644 -o despliegue -g despliegue "$TMP/calles.txt" "$DESTINO"
echo "Listo: $DESTINO ($(du -h "$DESTINO" | cut -f1)). Recarga el mapa del admin con Ctrl + Shift + R."
