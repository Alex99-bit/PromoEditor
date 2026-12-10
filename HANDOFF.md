# Handoff — Promo Editor

## Resumen

App nativa para macOS que organiza clips, permite recortarlos y ordenarlos,
añade música opcional y exporta promocionales verticales. El proyecto también
incluye un ejecutable de línea de comandos que usa el mismo motor de exportación;
es la vía más fiable para que un asistente prepare y renderice un plan JSON.

- **Repositorio:** `/Users/alexc/Documents/GitHub/PromoEditor`
- **App compilada:** `dist/Promo Editor.app`
- **CLI compilado:** `dist/PromoEditorCLI`
- **Plataforma:** macOS 14 o posterior; Swift 6 / Swift Package Manager.
- **Salida actual:** MP4 1080 × 1920, 9:16, 30 fps.

## Estructura

| Ruta | Responsabilidad |
| --- | --- |
| `Sources/PromoEditor/PromoEditorApp.swift` | Inicio de SwiftUI; permite abrir un proyecto con `--project`. |
| `Sources/PromoEditor/ContentView.swift` | Biblioteca, vista previa, secuencia, música y panel VFX. |
| `Sources/PromoEditor/EditorModel.swift` | Estado, importación de carpetas, proyectos y exportación desde la app. |
| `Sources/PromoEditorCore/Models.swift` | Modelos compartidos y Codable del proyecto. |
| `Sources/PromoEditorCore/VideoExporter.swift` | Composición/exportación AVFoundation, música y gráficos VFX. |
| `Sources/PromoEditorCLI/main.swift` | Renderizado de proyectos JSON desde Terminal. |
| `tools/generate_background_music.py` | Generador de la pista instrumental original. |
| `tools/stabilize_clip.sh` | Estabiliza un clip con ffmpeg-full/vidstab conservando su orientación. |
| `assets/original-upbeat.wav` | Pista original incluida para pruebas/promocionales. |
| `assets/brand/vesta-care-logo-light.png` | Logo claro de Vesta Care para el cierre de marca. |
| `build-app.sh` | Compila y empaqueta la app y el CLI en `dist/`. |
| `Info.plist` | Metadatos del bundle macOS. |

`.build/`, `.swiftpm/` y `dist/` están ignorados por Git. Los proyectos de edición
guardan rutas absolutas a clips, música y logo; mover esos archivos puede dejar
referencias rotas.

## Cómo funciona

1. **Biblioteca:** abre una carpeta; se leen videos `.mp4`, `.mov` y `.m4v` del
   primer nivel (no busca recursivamente). Genera miniaturas y metadatos en segundo
   plano. En este Mac intenta abrir por defecto
   `/Volumes/AlexCoSSD/Videos/Limpieza/Seleccionados`.
2. **Secuencia:** añadir un clip crea una entrada con `trimStart = 0` y
   `trimEnd = duración`. Se puede recortar, reordenar con flechas o quitar.
3. **Proyecto:** guardar/abrir serializa un `PromoProject` como JSON.
4. **Exportación:** cada rango se inserta secuencialmente en una composición
   `AVMutableComposition`. El transform preferido del video se conserva y se
   escala/recorta al centro para llenar 1080 × 1920.
5. **Transiciones:** varias transiciones configurables (0–1 s) usan dos pistas
   alternas y solapan clips consecutivos. Estilos disponibles: `crossfade`
   (fundido), `slideleft`, `slideright`, `zoom`, `whip` (barrido rápido) y
   `none`; `auto` alterna varios. En el JSON, `transitionStyle` acepta un estilo
   o una lista separada por comas para elegir el efecto de cada corte; las
   transiciones de deslizamiento y barrido animan la transformación, mientras
   que el fundido y el zoom animan la opacidad de la toma entrante. `0` conserva
   el corte directo. La duración se limita automáticamente a la mitad del clip
   seleccionado más corto para evitar solapamientos triples.
6. **Audio:** el audio de cámara **siempre se omite**. Si el proyecto tiene
   `musicPath`, se añade esa pista, se ajusta con `musicVolume` y se le aplican
   fundidos de entrada/salida. Sin `musicPath`, el MP4 queda sin pista de audio.
   El short actual usa `dist/VestaCare-electro-funk-normalized.wav`, normalizado
   a −15 LUFS y con `musicVolume: 1.0`.
7. **VFX disponibles:** tarjeta animada para el título de apertura, logo fijo en
   la esquina superior izquierda o **cierre de marca** con `logoAtEnd`. El cierre
   crea un panel salvia con el logo, la tagline (`closingText`) y el descriptor
   de servicio; aparece durante `logoEndDuration` segundos al final y se anima
   con opacidad y desplazamiento vertical. Los títulos y el cierre se componen
   con `AVVideoCompositionCoreAnimationTool`.

## Formato de proyecto

Ejemplo abreviado:

```json
{
  "version": 1,
  "sourceFolderPath": "/ruta/a/Seleccionados",
  "clips": [
    {
      "id": "UUID",
      "sourcePath": "/ruta/al/clip.mp4",
      "duration": 12.4,
      "trimStart": 1.0,
      "trimEnd": 4.5
    }
  ],
  "musicPath": null,
  "musicVolume": 0.35,
  "transitionDuration": 0.35,
  "transitionStyle": "auto",
  "vfx": {
    "openingText": "",
    "closingText": "Cuidado en cada hilo.",
    "logoPath": "/ruta/al/logo-light.png",
    "logoAtEnd": true,
    "logoEndDuration": 2.2
  }
}
```

Los campos VFX, música y transición son compatibles con proyectos anteriores:
si falta `transitionDuration`, se usa `0` para conservar los cortes directos, si
falta `transitionStyle`, se usa `crossfade`, y si faltan `logoAtEnd` /
`logoEndDuration`, el logo se mantiene fijo y el cierre dura 2.8 s.
Mantener esa compatibilidad al ampliar el esquema añadiendo campos opcionales y
usando `decodeIfPresent`.

## Compilar, abrir y exportar

Xcode completo debe estar instalado y su licencia aceptada. Desde Terminal:

```sh
cd /Users/alexc/Documents/GitHub/PromoEditor
./build-app.sh
open "dist/Promo Editor.app"
```

Abrir la app con un proyecto ya preparado:

```sh
open -a "$PWD/dist/Promo Editor.app" --args --project "$PWD/dist/mi-proyecto.promo.json"
```

Exportar por CLI (no reemplaza el destino salvo que se indique expresamente):

```sh
dist/PromoEditorCLI --project dist/mi-proyecto.promo.json --output dist/mi-video.mp4
dist/PromoEditorCLI --project dist/mi-proyecto.promo.json --output dist/mi-video.mp4 --overwrite
```

Comprobación rápida de compilación:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release
```

## Estabilización de tomas

El short `dist/limpieza-sofa-gris-short.mp4` usa tomas estabilizadas en todo el
montaje: antes, proceso y resultado. Se generaron con `ffmpeg-full` y el filtro
`vidstab` (`vidstabdetect` + `vidstabtransform`, `zoom=3`, `optzoom=0`,
`smoothing=30`). Los archivos viven en `dist/estabilizados/`, a 1920 × 1080
landscape con rotación −90°, y el proyecto `dist/limpieza-sofa-gris.promo.json`
los referencia; los originales no se modificaron. Para regenerarlos:

```sh
tools/stabilize_clip.sh original.mp4 dist/estabilizados/clip-estabilizado.mp4
```

Importante: los videos del teléfono son landscape (1920 × 1080 o 3840 × 2160)
con rotación −90°. Si se estabilizan y se guardan ya verticales (1080 × 1920,
transformación identidad), AVFoundation produce fotogramas vacíos al
combinarlos con transiciones en dos pistas. La solución fue conservar el formato landscape y
volver a escribir la rotación con `-metadata:s:v:0 rotate=-90`. Mantener esa
estructura si se regeneran estos archivos.

## Próximas mejoras recomendadas

Priorizar en este orden:

1. **Transiciones entre clips — ampliado y probado.** Además del fundido
   cruzado se añadieron deslizamientos laterales, zoom y barrido rápido, con
   modo `auto` y listas por corte. Se exportaron pruebas de todos los estilos a
   1080 × 1920 sin pantalla negra y un short real de 25 s (11 tomas, 10
   transiciones) a partir de la limpieza del sofá gris. Falta hacer pruebas
   adicionales con orientaciones y duraciones de clip variadas.
2. **Corrección de color.** Añadir presets sencillos (natural, cálido, contraste)
   mediante un compositor Core Image que respete las transformaciones y el
   encuadre ya aplicados. Probar orientación y color en todos los clips.
3. **VFX configurables.** Permitir ubicación/tamaño/estilo de título, logo,
   duración y zona segura; agregar previsualización antes de exportar.
4. **Organización del material.** Búsqueda recursiva opcional, filtro por nombre,
   y referencias relativas o gestión de medios para mover proyectos entre discos.
5. **Pruebas automatizadas.** Añadir proyectos de fixture para: proyecto viejo,
   sin audio, música, título/logo, salida 9:16 y protección contra sobrescribir
   originales.

### Guía para implementar una función

- Actualizar el modelo compartido en `PromoEditorCore/Models.swift`, manteniendo
  decodificación de proyectos previos.
- Añadir controles y estado en `EditorModel.swift`/`ContentView.swift`.
- Aplicar el efecto en `VideoExporter.swift`; no modificar los archivos fuente.
- Pasar la misma configuración desde `EditorModel.exportPromo()` y el CLI.
- Probar al menos un clip corto, varios clips, audio silenciado/con música y
  dimensiones/orientación del MP4 resultante.
- Actualizar este documento y `README.md`.

## Estado Git y cuidado

El branch actual es `main`. Al preparar este handoff había un cambio local en
`.DS_Store`; parece ser trabajo del usuario: **no descartarlo, restaurarlo ni
incluirlo en un commit** sin autorización. Los artefactos de prueba bajo `dist/`
están ignorados.
