# CarPlayLyrics

CarPlay 歌词插件。在 CarPlay 首页显示两行歌词，在全屏播放页显示三行歌词（当前句放大高亮、前后句弱化显示），并自动适配深色模式。

**必定与 [NeteaseLyricsSource](https://github.com/LukChard16/NeteaseLyricsSource) 歌词源插件配套使用，两者缺一不可**：本插件是显示端，负责把系统播放信息里的歌词渲染到 CarPlay；`NeteaseLyricsSource` 是数据源端，负责从网易云音乐采集当前句与下一句并写进系统 `nowPlayingInfo` 的 `title`。单独安装任意一个都无法显示 CarPlay 歌词，必须两个同时安装、版本配套（本版对应 NeteaseLyricsSource 1.0）。

## 当前版本：3.2.1

正式版。修复 CarPlay 全屏三行页切歌时歌词被遮字 / 拦腰斩断的问题，同时保留正常切歌后「先显示新歌歌名，再到歌词」的原有表现。

主要改动：

- `NPDyeDraw` 增加缓存源一致性门控：仅当系统 `attributedText.string` 与缓存同源时才使用缓存，否则作废旧缓存并交还系统绘制；深色模式同拍保字号逻辑保留。
- `NPCutStaleClear` 在收到与旧缓存不一致的单行歌名 / 元信息时清除上一首歌的全屏缓存并执行 `CPCleanupGhosts`，继续放行系统歌名。
- 物理删除全部探针与日志代码（`NPLog` / `NSLog` / 诊断限流 / 日志文件相关逻辑），零日志零 IO、零编译警告。

## 环境与依赖

- iOS 15.0 及以上
- Theos（roothide 方案）
- `mobilesubstrate`
- 歌词源插件 `NeteaseLyricsSource` 1.0（必需，缺一不可）

## 源码结构

| 文件 | 说明 |
|---|---|
| `Tweak.xm` | 插件主体实现 |
| `Makefile` | Theos 构建配置（roothide、arm64 + arm64e 双架构、正式版开启 `-DNP_RELEASE`） |
| `control` | Debian 包元信息 |

## 构建

在配置好 Theos 与 roothide 工具链的环境下执行：

```bash
make FINALPACKAGE=1
```
