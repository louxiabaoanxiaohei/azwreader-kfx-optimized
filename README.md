# KFXreader

English · [简体中文](README.zh-CN.md)

**Open the books already on your Kindle in KOReader with one tap. No EPUB mirror required.**

In KOReader’s file browser, tap a supported DRM-free KFX book in your Kindle’s `documents` folder. You can start reading the same file you use in the Kindle reader, without importing it into a second library or converting it on a computer.

## Fast reopening without an EPUB copy

On first open, KFXreader parses the KFX file on your Kindle and caches the text as HTML alongside the images. On subsequent opens, it reuses a valid cache to skip that work and get you back to the page faster.

The cache lives in `koreader/cache/azwreader/` and uses local storage. Image-heavy books can take longer to open the first time, especially after you clear the cache.

## Install and open a book

1. Download **KFXreader-v0.16.1.zip** from [Releases](../../releases/latest) and exit KOReader.
2. Extract the ZIP and copy `kfxreader.koplugin` into `koreader/plugins/`.
3. For optional Readest sync, copy `readest-webdav-annotations.koplugin` into the same `plugins` folder.
4. Restart KOReader, browse to `documents`, and tap a book you’ve already downloaded.

**Upgrading from AZWReader:** Move the old `azwreader.koplugin` folder out of the plugins directory before restarting. Install the new Readest companion over the earlier companion if you use it. Existing book metadata, cache, and sync shortcuts continue to use their original identifiers.

KFXreader supports DRM-free reflowable KFX books and compatible AZW and AZW3/KF8 files. For fixed-layout KFX comics with one image and no visible text per section, it centers each image and scales it to fit the page without cropping.

## Pick up where you left off

Open the book once in the stock Kindle reader so it can save your position. Then open the same **`.kfx`** file in KOReader and go to **Tools → Kindle 和 Readest 同步**. This build uses Chinese labels for these commands.

| When you switch readers | Choose |
| --- | --- |
| You finished a chapter on Kindle and want to continue in KOReader | **从 Kindle 导入进度并同步三方笔记** to import the Kindle position |
| You’ve read further in KOReader and want to return to Kindle | **同步 Kindle 和 Readest（当前进度与三方笔记）** to send the KOReader position to Kindle |

Review the proposed change and tap **同步** to confirm. Both actions also merge new highlights and notes in both directions. Conflicting edits are kept, and deletions don’t propagate. Local Kindle sync works offline.

### Optional Readest integration

Save your WebDAV account in KOReader’s cloud storage settings. In **Readest WebDAV annotations**, select that account and the sync folder used by Readest. Either command above then includes Readest highlights and notes in the merge. Reading positions sync between Kindle and KOReader only. The companion also uploads KOReader reading-time statistics to the configured WebDAV account in the background when connected. You can trigger the upload manually through **Upload reading statistics**.

## Compatibility and credits

Native sync has been tested on a Kindle Paperwhite 5 running firmware 5.19.2. It uses the book’s `.yjf` file for reading position and the supported `.yjr` format for annotations. Other firmware versions may store this data differently.

KFXreader builds on [AZWReader](https://github.com/Darthagnon/azwreader-koreader) for [KOReader](https://github.com/koreader/koreader). The KRDS codec comes from [Kindle Virtual Library](https://github.com/kaikozlov/kindle.koplugin). See the [codec notice](kfxreader.koplugin/KINDLE-PROGRESS-NOTICE.txt) and the [plugin documentation](kfxreader.koplugin/README.md).

### Licensing and third-party notices

The original project declares AGPLv3 and the earlier local plugin carries a GPL-3.0-or-later notice. Both [AGPLv3](AGPL-3.0.txt) and [GPLv3](GPL-3.0.txt) texts, the [original README](UPSTREAM-README.md), and the [existing license notice](LICENSE) are included. Third-party notices for the KRDS codec, JPEG XR decoder, musl, and Zig are in the plugin directory. The JPEG XR decoder is built for ARM Linux Kindle devices.

Complex layouts and other devices may require additional testing. The latest release includes the optional Readest companion plugin.
