# Pedidos de prueba

- `precargar-pedidos.sql`: crea pedidos "por recoger" del comercio de prueba (por defecto `comercioprueba`, 100 pedidos; se cambia con `-v cantidad=N`), con datos ficticios (nombres inventados, celulares 300 000 0NNN, cobros y notas de ejemplo) y destino en 14 localidades, para ver el calor del mapa y recorrer el flujo. No llama a Google ni guarda coordenadas. Todos llevan la nota "PEDIDO DE PRUEBA (precargado)" y la dirección empieza por "PRUEBA ·".
- `borrar-pedidos-prueba.sql`: borra solo esos pedidos, estén en el estado que estén. Lo demás no se toca.

Uso en el servidor:

    sudo -u postgres psql -d loentrego -v comercio=comercioprueba -v cantidad=100 -f /srv/loentrego/tecnico/db/pruebas/precargar-pedidos.sql
    sudo -u postgres psql -d loentrego -f /srv/loentrego/tecnico/db/pruebas/borrar-pedidos-prueba.sql
