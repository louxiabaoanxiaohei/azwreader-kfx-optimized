# KFXreader

[English](README.md) · 简体中文

**在 KOReader 中一键阅读 Kindle 原系统里的电子书，无需建立 EPUB 镜像。**

打开 KOReader 文件浏览器，在 Kindle 的 `documents` 目录里点一下已下载、受支持的无 DRM KFX 书籍，就能直接阅读。两个阅读器共用同一份书籍文件，无需在电脑上转格式，也无需重新导入书库。

## 无需 EPUB 镜像，再次打开更快

首次打开时，KFXreader 在 Kindle 上直接解析 KFX 文件，将正文缓存为 HTML，并在本地保存图片。再次打开时，插件会复用有效缓存，跳过重复解析，更快回到阅读页面。

缓存保存在 `koreader/cache/azwreader/`，会占用设备空间。漫画等图片较多的书籍首次加载可能稍慢，清理缓存后需要重新解析。

## 安装与阅读

1. 进入 [Releases](../../releases/latest) 下载 **KFXreader-v0.16.1.zip**，并退出 KOReader。
2. 解压安装包，将 `kfxreader.koplugin` 复制到 `koreader/plugins/`。
3. 如需联动 Readest，将 `readest-webdav-annotations.koplugin` 也复制到同一个 `plugins` 目录。
4. 重启 KOReader，进入 `documents` 目录，点选已下载的书籍即可阅读。

**从 AZWReader 升级**时，请先将旧版 `azwreader.koplugin` 文件夹移出插件目录，再安装新版。若已使用 Readest 联动，请覆盖更新配套插件。原有书籍元数据、缓存及同步快捷键继续沿用之前的标识。

KFXreader 支持无 DRM 的可重排 KFX 电子书，以及兼容的无 DRM AZW 和 AZW3/KF8 文件。对于每节只有一张图片且无可见文字的固定版式 KFX 漫画，插件会将每张图片单独居中显示，按可用页面大小等比例缩放，保留完整画面。

## 在 Kindle 和 KOReader 之间接着读

先在 Kindle 原系统中打开一次书籍，让系统保存阅读位置。然后在 KOReader 中打开同一个 **`.kfx`** 文件，进入 **工具 → Kindle 和 Readest 同步**。

| 阅读场景 | 选择的操作 |
| --- | --- |
| 在 Kindle 原系统读完一章，想切到 KOReader 接着读 | **从 Kindle 导入进度并同步三方笔记** |
| 在 KOReader 又读了几页，想切回 Kindle 原系统 | **同步 Kindle 和 Readest（当前进度与三方笔记）** |

核对弹窗中的阅读位置，点击 **同步** 确认。两种操作都会双向合并新增的笔记和划线。遇到编辑冲突时会保留双方内容，删除操作暂不同步。Kindle 与 KOReader 之间的本地同步可离线完成。

### 可选的 Readest 联动

先在 KOReader 云存储设置中保存 WebDAV 账号，再进入 **Readest WebDAV annotations**，选择该账号和 Readest 使用的同步目录。配置完成后，以上两种操作都会一并合并 Readest 的笔记和划线。阅读进度仅在 Kindle 原系统与 KOReader 之间同步。 配套插件还会在联网后向已配置的 WebDAV 账号后台上传 KOReader 阅读时长统计，也可通过 **上传阅读时长** 菜单手动上传。

## 兼容性与致谢

原生同步已在固件版本为 5.19.2 的 Kindle Paperwhite 5 上测试。插件通过书籍对应的 `.yjf` 文件同步进度，通过已适配的 `.yjr` 格式同步批注。其他固件的数据存储方式可能有所不同。

KFXreader 基于 [KOReader](https://github.com/koreader/koreader) 的 [AZWReader 插件](https://github.com/Darthagnon/azwreader-koreader) 开发。KRDS 编解码模块来自 [Kindle Virtual Library](https://github.com/kaikozlov/kindle.koplugin)。详见[模块授权说明](kfxreader.koplugin/KINDLE-PROGRESS-NOTICE.txt)和[插件技术文档](kfxreader.koplugin/README.md)。

### 开源许可证与第三方声明

原始项目声明采用 AGPLv3，之前的本地插件含 GPL-3.0-or-later 授权声明。仓库附有 [AGPLv3](AGPL-3.0.txt)、[GPLv3](GPL-3.0.txt)、[原始 README](UPSTREAM-README.md)及[原有授权声明](LICENSE)。KRDS 模块、JPEG XR 解码器、musl 和 Zig 的第三方声明位于插件目录。JPEG XR 解码器面向 ARM Linux Kindle 设备构建。

其他设备及复杂版式书籍仍需进一步测试。最新版安装包包含可选的 Readest 配套插件。
