# LUT Cam

App de cámara para iPhone: aplica tus LUTs en directo y guarda las fotos en la galería.

## Uso
- **Desliza** a izquierda/derecha sobre el visor (o toca las flechas) para cambiar de LUT.
- **Intensidad**: barra amarilla. Empieza al 40 % y cada LUT recuerda la suya. Doble toque en el % → vuelve a 40 %.
- **0.5× / 1× / 3×** o pellizca para hacer zoom. Toca el visor para enfocar.
- **Disparar**: botón blanco o **botones de volumen**.
- La miniatura abre la app Fotos.

## Añadir LUTs
1. Mete el `.cube` en la carpeta `LUTs/` (el nombre del archivo es el nombre que sale en la app).
2. Si el LUT es para **V-Log** (Lumix), conviértelo primero:
   ```
   py -3 tools/vlog_to_rec709_lut.py "entrada.cube" "LUTs/Nombre.cube" 1.0
   ```
3. Haz push: GitHub Actions compila un `LutCam.ipa` nuevo (pestaña Actions → artefacto `LutCam-ipa`).

## Instalación
El `.ipa` sale sin firmar. Se firma e instala con SideStore, Sideloadly o AltStore usando tu Apple ID.
