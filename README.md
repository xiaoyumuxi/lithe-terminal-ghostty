<p align="center"><img src="assets/ghostty.svg" width="96" alt="Ghostty"></p>

# Ghostty Terminal for Lithe

An unofficial terminal for the Lithe desktop app on macOS, Linux and Windows, built on libghostty-vt, with Kitty graphics and keyboard support.

Lithe 桌面版的第三方终端插件，终端核心是 [libghostty-vt](https://github.com/ghostty-org/ghostty) 1.1.0。
本插件不是 Ghostty 或 Lithe 的官方作品。

| 系统 | 架构 | 安装包 |
| --- | --- | --- |
| macOS 13 及以上 | Apple 芯片和 Intel 通用 | `-darwin.zip` |
| Linux（glibc） | x64 | `-linux-x64.zip` |
| Windows | x64 | `-windows-x64.zip` |

它使用的是 Ghostty 的终端解析核心，不是整个 Ghostty 应用：不读取 `~/.config/ghostty/config`，
画面由 Lithe 绘制，字体、字号、光标等沿用 Lithe 的终端设置。

## 安装和切换

1. 在 Lithe 插件市场搜索 Ghostty 安装；也可以从 [Releases](https://github.com/xiaoyumuxi/lithe-terminal-ghostty/releases) 下载对应系统的 zip，在市场菜单里选“从磁盘安装插件…”。
2. 暂时停用正在使用的终端插件（如 Motty）。Lithe 会优先使用已授权的终端，不停用就不会轮到 Ghostty。
3. 新建终端，在“选择终端提供者”中选 `io.github.xiaoyumuxi.terminal-ghostty`，再选“始终允许”。

之后如果重新启用另一个终端插件，新开终端时 Lithe 会询问用哪一个。

设置在 Lithe 设置窗口的“终端”页：字体、字号、字重、行距、连字、光标、回滚行数、默认 Shell、Shell 集成，macOS 上还有 Option 键。
这些设置由 Lithe 保存，与 Motty 等其他终端共用；启用了多个终端插件时，先在页面顶部选择 Ghostty。
“单击移动光标”和“自动换行”本插件没有实现，因此不显示，也不会改动它们的值。

## 功能

| 功能 | 状态 |
| --- | --- |
| 真彩色、文字样式、中文、组合 emoji、画线字符 | 支持 |
| 输入法、粘贴（含 bracketed paste）、Kitty 键盘协议（含松键和全部按键上报） | 支持 |
| 选择（字、词、行、块）、复制、链接、鼠标上报、滚动条 | 支持 |
| 备用屏幕、同步刷新、焦点上报、恢复历史文字、清屏 | 支持 |
| 终端内查找 | 未声明支持 |
| 关闭自动换行、点击移动光标 | 不支持 |
| Kitty 图片：PNG、RGB、RGBA、压缩数据、动画、裁剪、缩放、层级、Unicode 占位符 | 支持；可直接传数据，也可传本机文件、临时文件或共享内存 |
| 程序读写剪贴板（OSC 52） | 关闭，避免终端里的程序读写剪贴板 |

### 试一张图片

```sh
printf '\e_Ga=T,f=100,t=f;%s\e\\\n' "$(printf %s "$PWD/图片.png" | base64)"
```

- 终端里的程序会把它认作 Ghostty：直接询问名称得到 `ghostty`，环境变量是 `TERM_PROGRAM=ghostty`。omp 等只看环境变量的程序也因此会显示图片。
  环境变量这一项需要 0.8.39 之后的 Lithe。0.8.39 及更早版本固定为 `TERM_PROGRAM=Lithe`，可以在 `~/.zshrc` 里加一行：
  `[[ $TERM_PROGRAM == Lithe ]] && export TERM_PROGRAM=ghostty`（Lithe 里的其他终端插件也会受影响）。
- 和 Ghostty 一样，终端里的程序可以让终端读取本机图片文件来显示。插件只放行普通文件，管道和设备会被拒绝，以免卡住 Lithe。
- 单张图片未压缩超过约 15 MB 时，会先缩小再显示。
- Windows 上能显示图片，是因为 Lithe 自带新版控制台组件（ConPTY）。系统自带的那份会丢掉图片指令；如果 Lithe 因故退回到它，图片就不会出现，其他功能不受影响。

## 和 Motty 对比

Motty 是 Lithe 自带的终端。下面是两个成品库在同一台机器上的实测：Motty 0.1.0 与本插件 0.1.1，Apple M4，Lithe 0.8.39 的加载器，
终端 120×40，回滚 10000 行。数字是 7 轮的中位数，两个插件各开独立进程、交替运行。

| 项目 | Motty 0.1.0 | Ghostty 0.1.1 |
| --- | ---: | ---: |
| 解析 `seq 1 1000000` | 106 MB/s | **155 MB/s** |
| 解析纯文本日志 | 455 MB/s | **1022 MB/s** |
| 解析彩色日志 | 241 MB/s | **352 MB/s** |
| 解析中文 | 262 MB/s | **477 MB/s** |
| 整屏重绘（类似 vim、htop） | 251 MB/s | 248 MB/s |
| 画一帧（中位数，各场景） | 0.03–0.16 ms | 0.04–0.17 ms |
| 回滚写满后增加的内存 | 39 MB | **19 MB** |
| Kitty 图片（1920×1080 PNG，从收到数据到显示） | 不显示 | **122 ms** |
| 单击移动光标、关闭自动换行 | **支持** | 不支持 |

- **日常使用很难感觉到速度差别。** Lithe 每一帧只让插件解析一小段输出，两者处理同样的内容用的帧数相同。明显的区别是图片和内存。
- “画一帧”只算 CPU 准备画面的时间，不含显卡绘制。打开终端的耗时波动太大，没有列出。
- 测试由本插件的维护者编写，可以自己复现：

```sh
LITHE_DIR=/path/to/Lithe-IDEA LITHE_REV=desktop-v0.8.39 tests/bench.sh \
    "Motty=$HOME/Library/Application Support/Lithe Desktop/plugins/dev.lithe.terminal/0.1.0" Ghostty=dist/darwin
```

## 构建和测试

插件实现位于 `src/*.zig`，以 `ReleaseSafe` 编译。`abi/` 中的 C 头文件描述 Lithe 和 Viva 的二进制接口，`tests/probe.c` 是独立的宿主探针，不是插件实现。macOS 通过系统框架解码 PNG，Linux 和 Windows 使用 libghostty-vt 随附的 Wuffs。

只需一台 macOS 机器，安装 Xcode 命令行工具和 [Zig 0.17.1](https://ziglang.org/download/)。`zig build release` 调用 `scripts/build.sh`，下载并校验固定版本的 libghostty-vt，首次构建时从源码编译 Linux 版。输出在 `dist/`，包括 macOS 通用包、Linux x64（glibc 2.28+）和 Windows x64 包。GitHub Actions 使用一个 macOS runner 构建并保存 ZIP，不自动发布。交叉编译不代替目标系统上的运行测试。

```sh
zig build release                                     # 三个平台，包含 macOS 原生探针
zig build test                                        # Zig 单元测试
zig build release -- darwin                           # 只构建一个，也可用 scripts/build.sh darwin
tests/sanitize.sh                                     # LLVM 22：Zig ASan、C 探针 ASan/UBSan 和 Intel 探针（Apple 芯片需 Rosetta）
LITHE_DIR=/path/to/Lithe-IDEA tests/desktop.sh        # 用 Lithe 的加载器和 Viva 绘制，核对图片像素并截图
LITHE_DIR=/path/to/Lithe-IDEA LITHE_REV=desktop-v0.8.39 tests/install.sh   # 真实 Core 安装，跑 zsh 和 vim
```

后两项在本仓库的 `.cache` 里用 Lithe 源码的临时副本运行，不修改 Lithe 检出。`tests/install.sh` 和 `tests/bench.sh` 只能在 macOS 上运行。
如果开发环境重设了 `TMPDIR`，请用 `TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)" LITHE_DIR=/path/to/Lithe-IDEA tests/desktop.sh` 运行 macOS 测试。Kitty 临时图片必须位于系统指定的用户临时目录。

在 Linux 和 Windows 上测试时，把 `dist/` 里的探针和安装包复制过去：

```sh
dist/probe-linux-x64 dist/linux-x64/lib/terminal.so              # Windows 上是 probe-windows-x64.exe 和 terminal.dll
LITHE_DIR=/path/to/Lithe-IDEA COPY=/tmp/check tests/desktop.sh   # 只导出绘制测试的源码
# 在目标机器的 /tmp/check 里运行，需要 Go 和 C 编译器：
GHOSTTY_PACKAGE=…/linux-x64 GHOSTTY_SHOTS=… GHOSTTY_SCREEN=…/tests/screen.txt \
    CGO_ENABLED=1 go test -mod=mod -tags vivahead,dev -v ./internal/nativeplugin
```

## 维护

- `abi/` 里是 Lithe 终端接口和 Viva 的头文件。Lithe 更换 Viva 版本后，要同步头文件和 `scripts/build.sh` 里的校验值并重新发布，否则新版 Lithe 可能拒绝加载。
- 每次重新构建，动态库的哈希都会变，更新后用户需要重新授权。
- 升级 libghostty-vt 时改 `scripts/build.sh` 里的版本和 SHA-256，并更新 `licenses/` 和 `NOTICE`。

许可证：Apache-2.0。第三方组件见 `NOTICE`。
