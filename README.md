# SwanStation for OpenEmu

An [OpenEmu](https://openemu.org) core plug-in that plays PlayStation games with
[SwanStation](https://github.com/libretro/swanstation), the DuckStation-based
PlayStation emulator distributed as a libretro core.

*Versión en español más abajo.*

This is an unofficial, community plug-in. It is not made or supported by the
OpenEmu team or by the SwanStation/libretro developers.

## Install

1. Download `SwanStation-x.y.z.zip` from the [Releases](../../releases) page and unzip it.
2. The plug-in is not notarized by Apple, so macOS quarantines it after download.
   Open **Terminal** and run (adjust the path if you unzipped it elsewhere):

   ```sh
   xattr -dr com.apple.quarantine ~/Downloads/SwanStation.oecoreplugin
   ```

3. Quit OpenEmu, then double-click `SwanStation.oecoreplugin`. OpenEmu installs it.
   You can also copy it by hand to `~/Library/Application Support/OpenEmu/Cores/`.
4. Open OpenEmu. Right-click a PlayStation game → **Play With** → **SwanStation**,
   or make it the default PlayStation core in **Preferences → Cores**.

**BIOS:** not included. SwanStation needs the same PlayStation BIOS files as
OpenEmu's other PlayStation cores (for example `scph5501.bin`); add them in
**Preferences → System Files**. Without a BIOS it falls back to the open-source
OpenBIOS, which runs fewer games.

**Requirements:** OpenEmu 2.4.1 or newer, macOS 10.14 or newer on Intel,
macOS 11 or newer on Apple Silicon. Tested on macOS 13 Ventura (Intel).

## Features

| Feature | Status |
| --- | --- |
| Software renderer | Yes (default) |
| OpenGL renderer with internal resolution scaling, PGXP | Yes; pick **GPU Renderer → Hardware (OpenGL)** in the display menu and restart the game |
| Disc formats | `.cue/.bin`, `.chd`, `.pbp`, `.m3u`, `.ecm`, `.mds`, `.img` |
| Multi-disc games (`.m3u`, PBP) | Yes, from OpenEmu's disc menu |
| Memory cards | One per game, in OpenEmu's save folder |
| Save states | Yes |
| Cheats (GameShark) | Yes |
| DualShock, GunCon, PlayStation Mouse | Yes (GunCon and mouse are picked automatically for games that use them) |
| Analog button | Presses L1+R1+L3+R3, SwanStation's analog-mode combo |
| SwanStation options | All of them, grouped by category in OpenEmu's display menu |
| Rewind | No |

## How it works

```
OpenEmu
  └─ SwanStation.oecoreplugin
       ├─ SwanStationGameCore   (Source/OpenEmu)  OEGameCore subclass
       ├─ LibretroCore          (Source/Bridge)   small libretro frontend
       └─ swanstation_libretro.dylib              unmodified SwanStation
```

SwanStation is built unchanged from its repository (submodule
`External/swanstation`) and bundled inside the plug-in. The bridge translates
OpenEmu's video, audio, input, save state, disc, cheat and option calls to the
libretro API, so updating SwanStation only means moving the submodule and
rebuilding.

## Build from source

Requires Xcode (15.2 is the last version for macOS 13) and OpenEmu in `/Applications`.

```sh
git clone --recursive https://github.com/Kuda-Izka/swanstation-openemu-core.git
cd swanstation-openemu-core
make install            # universal build, installs into OpenEmu
```

* `make ARCHS=x86_64 install` builds only for your Mac's architecture (faster).
* `make dist` makes `build/SwanStation-<version>.zip` for a release.
* `make test` boots SwanStation headlessly through the bridge (also works on Linux).
* `make uninstall` removes the plug-in.

To update SwanStation:

```sh
git -C External/swanstation pull origin main
make distclean install
```

## License

GPL v3, like SwanStation; see `LICENSE`. `PlayStationGameHacks.m`,
`OEOverrides.ini` and `OEPSXSystemResponderClient.h` come from OpenEmu and its
DuckStation core (BSD license, OpenEmu Team). PlayStation is a trademark of
Sony Interactive Entertainment; this project is not affiliated with Sony.

---

# SwanStation para OpenEmu (español)

Plugin no oficial de OpenEmu que ejecuta juegos de PlayStation con SwanStation.
No lo hacen ni lo mantienen el equipo de OpenEmu ni los desarrolladores de SwanStation.

## Instalación

1. Descarga `SwanStation-x.y.z.zip` desde [Releases](../../releases) y descomprímelo.
2. El plugin no está notarizado por Apple, así que macOS lo pone en cuarentena.
   Abre **Terminal** y ejecuta (cambia la ruta si lo descomprimiste en otro lugar):

   ```sh
   xattr -dr com.apple.quarantine ~/Downloads/SwanStation.oecoreplugin
   ```

3. Cierra OpenEmu y haz doble clic en `SwanStation.oecoreplugin`; OpenEmu lo instala.
   También puedes copiarlo a mano en `~/Library/Application Support/OpenEmu/Cores/`.
4. Abre OpenEmu. Clic derecho en un juego de PlayStation → **Jugar con** → **SwanStation**,
   o elígelo como núcleo predeterminado en **Preferencias → Núcleos**.

**BIOS:** no viene incluida. Usa las mismas BIOS que los otros núcleos de
PlayStation de OpenEmu (por ejemplo `scph5501.bin`); añádelas en
**Preferencias → Archivos del sistema**.

**Requisitos:** OpenEmu 2.4.1 o posterior; macOS 10.14 o posterior en Intel,
macOS 11 o posterior en Apple Silicon.

Para compilar desde el código, consulta la sección *Build from source* de arriba.
