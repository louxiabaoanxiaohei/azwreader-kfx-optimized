# AZW/KF8/KFX Reader for KOReader (Optimized)

A maintained local modification of [Darthagnon/azwreader-koreader](https://github.com/Darthagnon/azwreader-koreader), with additional KFX rendering improvements for Kindle e-ink devices.

## Installation

1. Download `azwreader-v0.14.0-local.1.zip` from [Releases](../../releases).
2. Unzip it and copy the `azwreader.koplugin` folder into `koreader/plugins/` on the Kindle.
3. Replace the previous version of the plugin if installed, then restart KOReader.

## Version 0.14.0-local.1

- Improved JPEG XR image conversion, including grayscale input and fallback pixel format selection.
- Validate converted PNG output before using it.
- Use distinct KFX extraction cache identities and full data directory paths to prevent image path collisions.
- Retains the ARM helper and earlier KFX extraction improvements.

The plugin reads DRM-free AZW/AZW3/KFX files. The bundled image decoder is built for ARM Linux Kindle devices. KFX rendering is experimental and complex books may still differ from the native Kindle reader.

## Credits and licensing

Original project: [Darthagnon/azwreader-koreader](https://github.com/Darthagnon/azwreader-koreader). The upstream project credits Calibre and jhowell’s KFX Input plugin for its format implementations. Upstream declares AGPLv3; this local package contains a GPL-3.0-or-later notice, preserved in `LICENSE`. See the original project and the [AGPLv3](https://www.gnu.org/licenses/agpl-3.0.html) and [GPLv3](https://www.gnu.org/licenses/gpl-3.0.html) terms. The bundled JPEG XR helper uses [jxrlib](https://github.com/4creators/jxrlib); its Microsoft, musl and Zig notices are included alongside the source files. The ZIP is the tested local installation package and contains the original plugin documentation and license notices.

## SHA-256

`6d991e9a4c83c124349962b7d2212cba8884a2148c381dfd7b3d14c5109c4c5a`
