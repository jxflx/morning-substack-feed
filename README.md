# Morning Substack Feed

Feed diario curado para leer en **Kindle con KOReader** en lugar de abrir Instagram en la mañana.

- **Balance 50/50:** IA / Tech / Diseño de interfaces (UI) + Proceso creativo / Arquitectura / Diseño (estilo Ter) + Marketing / Contenido / Ventas.
- **Idiomas:** Inglés y español (`EN` + `ES`).
- **Descubrimiento abierto:** Además de la lista curada (`substacks` + `rss_feeds`), consulta `substack.com/api/v1/post/search` (por popularidad real en EN y ES, marcados con `✦`) y Hacker News para descubrir creadores nuevos automáticamente.
- **Curado inteligente:** Likes/reacciones/restacks reales de Substack, puntos de Hacker News, filtro anti-paywall, mínimo de palabras para evitar posts tipo tweet y mezcla de artículos del día + joyitas recientes/evergreen.
- **Cero servidores:** Una GitHub Action actualiza `docs/feed.json` y `docs/index.html` automáticamente 2 veces al día (`05:00` y `17:00` hora CDMX).

## Subirlo a GitHub (una sola vez)

1. Crea un repo **público** nuevo en GitHub llamado `morning-substack-feed`.
2. Desde esta carpeta:
   ```bash
   git init -b main
   git add .
   git commit -m "feat: initial morning substack feed"
   git remote add origin https://github.com/TU_USUARIO/morning-substack-feed.git
   git push -u origin main
   ```
3. (Opcional) En **Settings → Pages**, selecciona `Deploy from a branch` → `main` / `/docs` para ver también el preview web.
4. En tu Kindle abre **KOReader → Herramientas → Morning Substack Feed → Ajustes** y pega tu URL:
   `https://raw.githubusercontent.com/TU_USUARIO/morning-substack-feed/main/docs/feed.json`

## Cómo agregar o quitar fuentes

Edita `sources.json` (incluso desde la app de GitHub en tu cel) y en la siguiente corrida automática de la Action ya aparecerá en tu Kindle.
