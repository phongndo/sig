# Sig for Linux x64

Extract the archive and keep the folder together. Both programs run in
place without Nix or a system-wide install. Use an x86-64 desktop with
glibc 2.38 or newer. The editor needs a Wayland or X11 session, ALSA,
FreeType and HarfBuzz. Sig includes SDL 3, SDL_ttf, PortMidi and Inter.
Your distribution supplies the display and audio drivers.

On Debian 13, install any missing runtime libraries with
`sudo apt install libasound2t64 libfreetype6 libharfbuzz0b`. A minimal
Debian 13 library set was tested with the extracted programs, a CLI render
and a software-rendered editor snapshot. Other distributions may ship
different versions of the same libraries.

```sh
tar -xzf Sig-0.12.0-linux-x64.tar.gz
cd Sig-0.12.0-linux-x64
./sig --help
./sig-editor
```

For a new example, choose a writable location and run these commands
from the extracted folder.

```sh
./sig studio "$HOME/Afterglow"
./sig-editor "$HOME/Afterglow.sigproj"
```

Keep your projects outside the extracted directory when replacing or
removing Sig. Leave `SIG_FONT` unset to use the supplied Inter collection.

## Building from source

On x86-64 Linux with Nix and flakes, run `nix build .#linux-release`.
The archive appears under `result/`. The build audits the ELF dependencies
and tests a CLI render and a software-rendered editor snapshot using the
extracted files. It does not exercise real audio hardware or display drivers.

The archive contains Sig's `LICENSE`, `THIRD_PARTY.md` and upstream notices
in `licenses/`. Keep those files with the binaries when redistributing.
