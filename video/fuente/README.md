# Fuente del video tutorial para clientes
- `voz.mp3`: narración (ElevenLabs, modelo eleven_v4, voz "Diana", acento mexicano).
- `common.js`: tiempos, subtítulos y pasos. `stage.html`: escena y toques sobre la app real en modo demo.
- `render.js`: saca los cuadros. Requiere Playwright y `python3 -m http.server 8765` en la raíz del repositorio.

Desde esta carpeta (la salida `fr/` y `voz.wav` no se guardan):
```
mkdir fr; for i in 0 1 2 3; do node render.js full $i 4 & done; wait
ffmpeg -i voz.mp3 -filter_complex_script af.txt -map "[o]" voz.wav
ffmpeg -framerate 30 -i fr/%05d.jpg -i voz.wav -c:v libx264 -crf 20 -pix_fmt yuv420p -c:a aac -b:a 160k -ac 2 -shortest -movflags +faststart ../tutorial-clientes.mp4
```
