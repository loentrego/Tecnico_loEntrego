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
ok=""
for servidor in https://overpass-api.de/api/interpreter https://overpass.kumi.systems/api/interpreter https://overpass.private.coffee/api/interpreter; do
  if curl -sf -m 300 --data-urlencode "data=$CONSULTA" -o "$TMP/osm.json" "$servidor"; then ok=1; break; fi
  echo "  $servidor no respondió, pruebo otro…"
done
[ -n "$ok" ] || { echo "No se pudo bajar de ningún servidor de Overpass. Intenta más tarde."; exit 1; }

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
