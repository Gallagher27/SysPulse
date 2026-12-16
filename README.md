中文 | [English](README.en.md)

# SysPulse

原生 macOS 桌面系统监控组件。贴在壁纸之上、所有窗口之下，实时显示 CPU、GPU、内存、磁盘、网络、Wi‑Fi 协商速率和电池功率。

Swift + SwiftUI 单文件实现，没有第三方依赖，不需要管理员权限，不联网。

![浅色外观下的六个版式](docs/light.png)

<details>
<summary>深色外观</summary>

![深色外观下的六个版式](docs/dark.png)

</details>

<sub>截图使用示例数据渲染。</sub>

## 下载安装

1. 到 [Releases](../../releases/latest) 下载最新的 `SysPulse-*.dmg`。
2. 打开后把 SysPulse 拖进「应用程序」，再从「应用程序」里启动。
3. 应用没有经过 Apple 公证，第一次打开会被拦住：到「系统设置 → 隐私与安全性」点「仍要打开」。

更多说明见 [安装说明](安装说明.txt)。

系统要求：macOS 13 或更高，Apple 芯片与 Intel 通用。

## 功能

- 小、中、大三种尺寸，每种有简易版和复杂版，右上角按钮切换
- 默认每秒刷新（可选 2 秒、5 秒）
- 跟随系统浅色/深色，也可固定
- 登录时自动启动（可关闭）
- 显示在所有桌面空间，没有 Dock 图标

操作：拖动移动位置，双击换尺寸，右键打开设置；运行中再次打开应用，组件会浮到最前面几秒。

## 读数来源

| 读数 | 接口 |
| --- | --- |
| CPU 总占用、逐核占用 | `host_processor_info` |
| CPU/GPU 实际频率、GPU 功耗 | IOReport（系统私有库） |
| 温度、整机功耗、电池功率 | SMC |
| GPU 占用与显存 | `IOAccelerator` |
| 内存分类、交换、压力 | `host_statistics64`、`sysctl` |
| 磁盘读写 | `IOBlockStorageDriver` |
| 网络速率 | `getifaddrs` |
| Wi‑Fi 代际、信道、协商速率、信号 | CoreWLAN |
| 电量、循环次数、健康度 | IOPS、`AppleSmartBattery`、`system_profiler` |
| 进程占用 | `/bin/ps` |

## 自己编译

需要 Apple 命令行开发工具（`xcode-select --install`）。

```bash
bash build.sh
```

编译并安装到 `~/Applications`。

```bash
bash build.sh dmg
```

编译通用版并打包到 `dist/`。

## 已知限制

- 读不到 CPU 单独的功耗（需要管理员权限），只显示整机功耗。
- 不显示 Wi‑Fi 名称（需要定位权限）。
- Intel 机型只在 Rosetta 下运行过，没有在真机上测试；温度、频率等读数会显示“—”。
- 用到了 IOReport、SMC 等非公开接口，系统大版本升级后可能需要适配，也因此不适合上架 Mac App Store。
