[中文](README.md) | English

# SysPulse

A native macOS system monitor widget that lives on your desktop, above the wallpaper and below every window. It shows CPU, GPU, memory, disk, network, Wi‑Fi link rate and battery power in real time.

A single Swift + SwiftUI source file. No third-party dependencies, no admin rights, no network connections.

> The on-screen interface is currently in Chinese. See [On-screen labels](#on-screen-labels).

![The six layouts in light appearance](docs/light.png)

<details>
<summary>Dark appearance</summary>

![The six layouts in dark appearance](docs/dark.png)

</details>

<sub>Screenshots are rendered with sample data.</sub>

## Download and install

1. Get the latest `SysPulse-*.dmg` from [Releases](../../releases/latest).
2. Open it, drag SysPulse into Applications, then launch it from Applications.
3. The app is not notarized by Apple, so macOS blocks the first launch: go to **System Settings → Privacy & Security** and click **Open Anyway**.

Full instructions: [Install-Guide.txt](Install-Guide.txt).

Requires macOS 13 or later. Universal binary (Apple silicon and Intel).

## Features

- Three sizes (small, medium, large), each with a simple and a detailed layout; switch with the button in the top-right corner
- Refreshes every second (2 s and 5 s are also available)
- Follows the system light or dark appearance, or can be fixed to one
- Launches at login (can be turned off)
- Visible on all Spaces, no Dock icon

Controls: drag to move, double-click to change size, right-click for settings. Opening the app again while it is running brings the widget to the front for a few seconds.

## Where the readings come from

| Reading | Interface |
| --- | --- |
| Total and per-core CPU usage | `host_processor_info` |
| Actual CPU/GPU clocks, GPU power | IOReport (private system library) |
| Temperatures, system power, battery power | SMC |
| GPU usage and memory | `IOAccelerator` |
| Memory breakdown, swap, pressure | `host_statistics64`, `sysctl` |
| Disk throughput | `IOBlockStorageDriver` |
| Network throughput | `getifaddrs` |
| Wi‑Fi generation, channel, link rate, signal | CoreWLAN |
| Charge, cycle count, battery health | IOPS, `AppleSmartBattery`, `system_profiler` |
| Per-process usage | `/bin/ps` |

## On-screen labels

| On screen | Meaning |
| --- | --- |
| 详 / 简 | Button: show the detailed / simple layout |
| 内存 · 联动 · 压缩 · 缓存 | Memory · wired · compressed · cached |
| 交换 · 压力 | Swap · memory pressure |
| 磁盘 · 可用 / 余 · 读 / 写 | Disk · free space · read / write |
| 网络 · 下行 / 上行 | Network · download / upload |
| 协商速率 | Negotiated link rate |
| 信号 · 噪声 · 信噪比 · 信道 | Signal · noise · SNR · channel |
| 电源 · 电池功率 | Power · battery power (negative means discharging) |
| 整机功耗 / 整机 | Whole-system power draw |
| 适配器输入 | Power adapter input |
| 健康 · 循环 | Battery health · cycle count |
| 频率 | CPU clock (E = efficiency cores, P = performance cores) |
| 负载 · 开机 · 进程 | Load average · uptime · processes |
| 散热正常 | Thermal state is normal |

Right-click menu: 尺寸 size (小 small, 中 medium, 大 large), 版本 layout (简易版 simple, 复杂版 detailed), 外观 appearance (跟随系统 system, 浅色 light, 深色 dark), 刷新间隔 refresh interval, 登录时自动启动 launch at login, 退出 quit.

## Build from source

You need the Apple Command Line Tools (`xcode-select --install`).

```bash
bash build.sh
```

Builds and installs to `~/Applications`.

```bash
bash build.sh dmg
```

Builds a universal binary and packages it into `dist/`.

## Known limitations

- CPU package power cannot be read without admin rights; only whole-system power is shown.
- The Wi‑Fi network name is not shown (it would require location access).
- Intel Macs: the Intel build has only been run under Rosetta, not on real Intel hardware. Readings such as temperature and clock speed show “—”.
- It uses non-public interfaces (IOReport, SMC), so a major macOS update may require changes, and it is not suitable for the Mac App Store.
- The interface is Chinese only.
