# Pedidos de prueba

- `precargar-pedidos.sql`: crea ~40 pedidos "por recoger" del comercio de prueba (por defecto `comercioprueba`), con destino en varias localidades, para ver el calor del mapa y recorrer el flujo. No llama a Google ni guarda coordenadas. Todos llevan la nota "PEDIDO DE PRUEBA (precargado)".
- `borrar-pedidos-prueba.sql`: borra solo esos pedidos, estén en el estado que estén. Lo demás no se toca.

Uso en el servidor:

    sudo -u postgres psql -d loentrego -v comercio=comercioprueba -f /srv/loentrego/tecnico/db/pruebas/precargar-pedidos.sql
    sudo -u postgres psql -d loentrego -f /srv/loentrego/tecnico/db/pruebas/borrar-pedidos-prueba.sql
