# audio_core

Vynody 的音频核心模块，负责播放器控制、转码、波形/频谱分析、封面与元数据处理，以及各平台原生音频能力的接入。

## 平台支持

- Android: Rust + FFmpeg + Media3 FFmpeg fallback
- iOS / macOS: AVFoundation 优先，FFmpeg 兜底
- Linux: Rust native plugin，依赖系统 ALSA 和本地 FFmpeg 产物
- Windows: Rust native plugin

## Windows 构建依赖

Windows 上构建 `audio_core` 时，Cargokit 会调用 `rustup`，且 `ffmpeg-sys-next` 会通过 `bindgen` 解析 FFmpeg 头文件，因此需要额外准备以下环境：

1. **Rust 工具链（`rustup`）**：需通过 `rustup` 安装并配置 `stable` 工具链（`rustup` 须在 `PATH` 中）。
2. **Visual Studio**：安装“使用 C++ 的桌面开发”工作负载（提供 MSVC 与 Windows SDK）。
3. **LLVM（`libclang.dll`）**：
   ```powershell
   winget install LLVM.LLVM
   ```
   安装后将环境变量 `LIBCLANG_PATH` 指向 `libclang.dll` 所在目录（默认通常为 `C:\Program Files\LLVM\bin`），并重启终端/IDE：
   ```powershell
   [Environment]::SetEnvironmentVariable("LIBCLANG_PATH", "C:\Program Files\LLVM\bin", "User")
   ```
   如果缺少该依赖，构建日志通常会出现：
   - `Unable to find libclang: "couldn't find any valid shared libraries matching: ['clang.dll', 'libclang.dll']..."`

## Linux 构建依赖

Linux 上构建 `audio_core` 时，需要先安装系统开发包，否则 Rust 侧的 `alsa-sys` 会因为找不到 `alsa.pc` 而失败。

### Ubuntu / Debian

```bash
sudo apt-get update
sudo apt-get install -y build-essential cmake pkg-config libasound2-dev
```

### Fedora / RHEL / CentOS

```bash
sudo dnf install -y gcc gcc-c++ make cmake pkgconf-pkg-config alsa-lib-devel
```

### Arch Linux

```bash
sudo pacman -S --needed base-devel cmake pkgconf alsa-lib
```

### 说明

- `pkg-config` 用来让 Rust crate 找到系统库。
- `libasound2-dev` / `alsa-lib-devel` / `alsa-lib` 提供 ALSA 的头文件和 `alsa.pc`。
- 如果系统里缺少这些包，构建日志通常会出现：
  - `The system library 'alsa' required by crate 'alsa-sys' was not found`
  - `The file 'alsa.pc' needs to be installed`

## Linux 构建流程

1. 安装上面的系统依赖。
2. 准备本地 FFmpeg 产物。
3. 再执行 Flutter/Linux 构建。

### FFmpeg 产物版本与下载地址（统一配置）

各平台预编译 FFmpeg 的**版本和下载地址集中在 `ffmpeg_version.env`**，不要在任何脚本或构建文件里硬编码：

```ini
FFMPEG_VERSION=0.8                     # 预编译产物的 release tag
FFMPEG_BASE_URL=https://github.com/axel10/audio_core/releases/download
FFMPEG_SRC_VERSION=9.1                 # 自己编译时用的 FFmpeg 上游版本

# 可选：按平台整条覆盖下载地址（设置后忽略上面两项）
# FFMPEG_URL_APPLE= / FFMPEG_URL_LINUX= / FFMPEG_URL_WINDOWS= / FFMPEG_URL_ANDROID=
```

读取该文件的入口：

| 平台 | 入口 |
| --- | --- |
| Apple | `download-ffmpeg-apple.sh` / `build-ffmpeg-apple.sh` |
| Linux | `download-ffmpeg-linux.sh` / `build-ffmpeg-linux.sh` |
| Windows | `download-ffmpeg-windows.ps1` |
| Android | `android/build.gradle` 的 `downloadFFmpeg` 任务 / `build-ffmpeg-android.sh` |
| 源码 | `download_sources.sh`（下载 `ffmpeg-${FFMPEG_SRC_VERSION}.tar.xz`） |

升级版本时，除改 `FFMPEG_VERSION` 外，还要手工同步下面这些**离线场景**（它们无法读取 env）：

- `packaging/flatpak/io.github.axel10.vynody.yml`：URL 和 `sha256` 都要改。
- `.github/workflows/build-ffmpeg.yml`：发布用的 release tag 必须与 `FFMPEG_VERSION` 一致。

### FFmpeg 源码版本（与上面不是同一个东西）

`FFMPEG_VERSION` 是**预编译产物**的 release tag；从源码自己编译时用的是**上游版本** `FFMPEG_SRC_VERSION`。
有新上游版本就得先重建、发布新的产物 tag，两者要一起升。

除 env 外，还有两处读不到 env 的地方要手工跟着改：

| 位置 | 内容 |
| --- | --- |
| `ffmpeg-vibeflow-audio/vcpkg.json` | `"version"`（对应 `REF n<ver>`） |
| `ffmpeg-vibeflow-audio/portfile.cmake` | `SHA512`（`ffmpeg/ffmpeg` 的 `n<ver>.tar.gz` 归档）；vcpkg 补丁也要能打到新版本上 |
| `../scripts/fdroid_prebuild.sh` | `FFMPEG_SRC_VERSION` + `FFMPEG_SHA256`（F-Droid 要求固定 pin） |

Apple / Linux 构建脚本优先找 `ffmpeg-${FFMPEG_SRC_VERSION}`，找不到才扫描 `ffmpeg-*`（版本排序取最高）。
升级后仍要把旧的 `ffmpeg-<旧版本>` 清掉，并删除 `build/ffmpeg-*` 旧产物再重建，
否则 `make` 会复用旧版本的目标文件（CI 里的构建都带了 `--clean`，本地手动构建没有）。

### 生成 Linux FFmpeg 产物

仓库提供了 Linux FFmpeg 下载脚本：

```bash
cd audio_core
./download-ffmpeg-linux.sh
```

Linux 侧会读取 `build/ffmpeg-linux/install/lib` 下的本地 FFmpeg `.so` 文件。

### 构建 Flutter Linux 应用

```bash
flutter build linux
```

如果是在项目根目录构建，也可以直接走主工程的 Linux 构建命令。

## Android FFmpeg fallback

`audio_core` 可以在 Android 上使用 Media3 的 FFmpeg extension 作为后备解码器。

构建流程：

1. `audio_core` 使用仓库中 vendored 的 FFmpeg 源码构建 Android FFmpeg shared libraries。
2. 构建产物会被复制到 `android/ffmpeg_lib/<abi>`。
3. Android 插件在构建时读取这些共享库，并启用 vendored 的 Media3 FFmpeg renderer。

实际要求：

- 如果你希望在 `audio_core` 中启用 FFmpeg fallback，请先运行仓库里的 FFmpeg 构建脚本，确保 `android/ffmpeg_lib/<abi>` 已生成。
- 如果 FFmpeg 库缺失，`audio_core` 仍然可以构建和运行，但 FFmpeg 扩展会保持关闭，ExoPlayer 会回退到普通的 MediaCodec 路径。

## Apple FFmpeg fallback

在 iOS 和 macOS 上，`audio_core` 会优先使用 `AVFoundation` 处理 `m4a`、`mp3`、`wav` 等主流格式；对于 AVFoundation 无法打开的冷门格式，则回退到 FFmpeg。

实现说明：

- FFmpeg 资源来自仓库生成的本地 `ios/ffmpeg_lib` 和 `macos/ffmpeg_lib` 目录。
- iOS pod 现在要求 iOS 13.0 或更高版本，因为 FFmpeg 资源包也是这个要求。
- 冷门格式播放会先解码为 PCM，再通过 `AVAudioPlayerNode` 调度播放。

## Native bindings

要使用原生代码，需要 Dart 侧绑定。
这些绑定由 `package:ffigen` 根据头文件生成。

重新生成绑定：

```bash
dart run ffigen --config ffigen.yaml
```

## 调用原生代码

非常短的原生函数可以直接从任意 isolate 调用，例如 `lib/audio_core.dart` 里的 `sum`。

较长时间运行的原生函数建议放到辅助 isolate 中执行，避免 Flutter 掉帧，例如 `lib/audio_core.dart` 里的 `sumAsync`。

## 开源协议

本项目采用 [Apache License 2.0](LICENSE) 许可协议。
