# SwanStation para OpenEmu

Plugin de OpenEmu (`SwanStation.oecoreplugin`) que ejecuta juegos de PlayStation con
[SwanStation](https://github.com/libretro/swanstation), el emulador de PlayStation
basado en DuckStation que se distribuye como core libretro.

## Cómo funciona

```
OpenEmu 2.4.1
  └─ SwanStation.oecoreplugin
       ├─ SwanStationGameCore   (Source/OpenEmu)  subclase de OEGameCore
       ├─ LibretroCore          (Source/Bridge)   pequeño "frontend" libretro
       └─ swanstation_libretro.dylib              SwanStation sin modificar
```

SwanStation se compila tal cual desde su repositorio (submódulo `External/swanstation`)
y se empaqueta dentro del plugin. El puente traduce las llamadas de OpenEmu
(vídeo, audio, controles, estados guardados, discos, trucos y opciones) a la
API libretro, así que actualizar SwanStation solo requiere mover el submódulo y
recompilar.

## Funciones

| Función | Estado |
| --- | --- |
| Renderizado por software | Sí (predeterminado) |
| Renderizado OpenGL por hardware, con escala de resolución interna | Sí; se elige en el menú de opciones y se aplica al reiniciar el juego |
| Formatos de disco | `.cue/.bin`, `.chd`, `.pbp`, `.m3u`, `.ecm`, `.mds`, `.img` |
| Varios discos (`.m3u`, PBP) | Sí, desde el menú de discos de OpenEmu |
| Tarjetas de memoria | Una por juego en la carpeta de partidas de OpenEmu (`<juego>_1.mcd`) |
| Estados guardados | Sí |
| Trucos (GameShark) | Sí |
| DualShock, GunCon, ratón de PlayStation | Sí (GunCon y ratón se activan solos en los juegos que los usan) |
| Botón Analog | Pulsa L1+R1+L3+R3, la combinación de SwanStation |
| Opciones de SwanStation | Todas las opciones del core, agrupadas por categoría en el menú de pantalla de OpenEmu |
| Rebobinado | No (los estados de SwanStation pesan ~11 MB) |

## Requisitos

* macOS 10.14 o posterior (probado con macOS 13 Ventura en Intel).
* OpenEmu 2.4.1 instalado en `/Applications`.
* Xcode (15.2 es la última versión que funciona en macOS 13).
* BIOS de PlayStation importadas en OpenEmu (las mismas que usan los otros cores de PS1).

## Compilar e instalar

```sh
git clone --recursive https://github.com/Kuda-Izka/swanstation-openemu-core.git
cd swanstation-openemu-core
make install
```

`make install` compila SwanStation, el plugin y lo copia en
`~/Library/Application Support/OpenEmu/Cores/`. Reinicia OpenEmu y en
**Preferencias → Núcleos** aparecerá SwanStation. Para usarlo con un juego,
haz clic derecho en el juego → **Jugar con → SwanStation**, o elígelo como
núcleo predeterminado de PlayStation en las preferencias.

Otros comandos:

* `make` compila sin instalar (`build/SwanStation.oecoreplugin`).
* `make test` arranca SwanStation sin disco a través del puente y comprueba
  vídeo, audio, estados guardados y cambio de opciones (funciona también en Linux).
* `make uninstall` quita el plugin.

## Actualizar SwanStation

```sh
cd External/swanstation && git pull origin main && cd ../..
make distclean install
```

## Licencia

GPL v3, igual que SwanStation. `PlayStationGameHacks.m`, `OEOverrides.ini` y
`OEPSXSystemResponderClient.h` provienen de OpenEmu y del core DuckStation de
OpenEmu (licencia BSD de OpenEmu Team).
