# Ryzen 9000 CO AutoTune

一个给 **AMD Ryzen 9000（Zen 5）单 CCD** 处理器用的 Curve Optimizer（分核负压）与稳定性测试的自动化工具，用 PowerShell 编写。支持按负载 `VID` 自动对齐各核负压、跑 `y-cruncher BKT` 筛查，以及调用 `AIDA64` 做收尾烤机。

目前在 **Ryzen 7 9700X（8 核单 CCD）** 上实测，可以完成全自动分核负压、稳定性验证以及自动下探负压寻优，持久化须自行进入BIOS的Curve Optimizer中选择Per Core填入对应数值。

## 已知不足
1. 双 CCD 型号（9900X / 9950X 等）启动时会被直接拒绝
2. 5000 / 7000 系暂未适配，不建议直接拿来跑

---

## 开始前需要准备什么

### 系统前提
- Windows 10 / 11（自带 PowerShell 5.1 即可，不需要额外装运行库）
- 管理员权限（启动脚本会自动弹窗提权，用来读写 SMU 寄存器）
- 如果系统开了“内存完整性 / 内核隔离（HVCI）”，Windows 可能会拦住 `InpOutx64` 驱动导致无法读写 SMU，需要自己决定是否关闭
- 调负压和改 `Fmax` 有冻屏、蓝屏、掉数据的风险，开跑前先关掉没保存的东西

### 需要自备的外部工具

仓库里不存放任何第三方二进制文件和授权密钥。使用前请自己去官网下载，解压到 `tools\` 下的对应目录：

| 工具 | 是否必需 | 下载地址 | 必须出现的文件路径 |
| :--- | :--- | :--- | :--- |
| **SMUDebugTool** | 必需 | [GitHub Releases](https://github.com/irusanov/SMUDebugTool/releases) | `tools\SMUDebugTool\ZenStates-Core.dll` |
| **y-cruncher** | 必需 | [numberworld.org](http://www.numberworld.org/y-cruncher/#Download) | `tools\y-cruncher\y-cruncher.exe` |
| **AIDA64 Business/Engineer** | 可选 | [aida64.com/downloads](https://www.aida64.com/downloads) | `tools\AIDA64\aida64.exe` |

放文件时注意两点：
- **不要多套一层压缩包目录**。比如解压完应该直接看到 `tools\y-cruncher\y-cruncher.exe`，而不是 `tools\y-cruncher\y-cruncher v0.8.7\y-cruncher.exe`。
- `AIDA64` 必须用 **Engineer 或 Business 版**（官网 30 天试用版也能用）；**Extreme 版不支持 `/SST` 命令行自动烤机**。没装 `AIDA64` 不影响打开程序，分核对齐和 `BKT` 都能照常跑，只是到 AIDA64 烤机那一步会自动跳过。
- `y-cruncher` 已测版本是 `0.8.7 Build 9547`。新版如果改了命令行参数，可能会启动失败。

目录结构：

```text
Ryzen_CO_AutoTune/
├─ 启动_Ryzen_CO自动调优.bat
├─ bin/
│  ├─ Ryzen_CO_AutoTune.ps1
│  └─ RyzenCoCore.psm1
├─ tools/
│  ├─ README.txt
│  ├─ SMUDebugTool/          <- 把 SMUDebugTool 压缩包内容放这里
│  │  ├─ ZenStates-Core.dll
│  │  └─ ...
│  ├─ y-cruncher/            <- 把 y-cruncher 压缩包内容放这里
│  │  ├─ y-cruncher.exe
│  │  └─ ...
│  └─ AIDA64/                <- 可选，把 AIDA64 Engineer/Business 放这里
│     ├─ aida64.exe
│     └─ ...
├─ profile/                  <- 首次运行自动生成，存方案和历史表
└─ log/                      <- 首次运行自动生成，存运行日志和失败记录
```

`tools\SMUDebugTool\` 里其余配套 `.dll`（比如 `Newtonsoft.Json.dll` 等）保持原样一起放进去，别只单独拷一个 `ZenStates-Core.dll`。

---

## 怎么运行

双击根目录下的 **`启动_Ryzen_CO自动调优.bat`**，点同意管理员提权就行。

主菜单有 4 项：
- **`[1] 一键自动调优`**：没有同频基线就先做分核电压对齐，然后跑 `BKT`（每档 4 轮），通过就继续往深压 `-2`，报错就回调 `+2` 进 `AIDA64` 30 分钟烤机。
- **`[2] 分核负压对齐电压`**：以最差核心的基准 CO 为参照，把其余核心负载下的 `VID` 对齐到同一水平。中途按 `Ctrl+C` 或出错会自动还原对齐前的 CO。
- **`[3] 自动稳定性测试`**：
  - 仅测试当前参数稳定性：`BKT` 4 轮 + `AIDA64` 30 分钟，不改你的负压。
  - 寻找极限负压稳定性测试：跳过对齐，直接从当前频率和负压开始往下压。
- **`[4] 自定义模式`**：自定参数跑自动调优（可选 `BKT` / `VT3` / `BBP` / `N63` / `SFTv4`、轮数、时长、调整幅度）、手动改频率或各核负压、切换以前保存的方案、单独跑 `AIDA64` 烤机、查看运行和失败记录。

任何子界面或输入步骤按 `Ctrl+C` 都会先弹确认，选 `Y` 返回主菜单，选 `N` 继续；在主菜单按 `Ctrl+C` 才会确认退出。

---

## 命令行参数（可选）

如果习惯直接用命令行跑，常用参数如下：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bin\Ryzen_CO_AutoTune.ps1 `
  -NonInteractive `
  -StartCO "-18,-12,-18,-12,-19,-17,-22,-23" `
  -TargetFreqMHz 5500 `
  -ScreenTest BKT `
  -ScreenIters 4 `
  -FinalMinutes 30 `
  -Step 2
```

- `-StartCO`：支持写 `C0..C7` 逗号列表，也支持 `-2` / `+2` 相对当前值偏移。
- `-MinCO`（默认 `-50`）、`-MaxCO`（默认 `0`）、`-HeartbeatSec`（默认 `240`）、`-BaseWorstCO`（默认 `-20`）、`-ParkCO`（默认 `-35`）。

---

## 常见问题

**1. 提示 `SMU 驱动初始化失败`**
大概率是没给管理员权限，或者 Windows 开启了内存完整性 / 内核隔离（HVCI）拦截了 `InpOutx64` 驱动。确认右键管理员运行，检查 `tools\SMUDebugTool\` 文件是否完整解压。

**2. 提示 AIDA64 可能不支持 `/SST` 自动烤机**
说明 `tools\AIDA64\` 里放的是 Extreme 版而不是 Engineer / Business 版。程序不会因此崩掉，但 AIDA64 可能只是打开主界面而不真的开始烤机。建议换成官网 Engineer / Business 版。

**3. 输入 `Fmax` 提示超出上限 / 刚改过 BIOS PBO 上限**
`ZenStates-Core.dll` 没法只读获取 BIOS 允许的最大 `Fmax`，所以程序会在第一次写入被 SMU 钳制时自动回退到原频率，并记住实测上限。如果之后没刷 BIOS 只改了 PBO Boost Override，输一个被挡掉的值后按提示输 `R` 就能重置检测。

**4. 冻屏重启后再打开，还有记录吗？**
有。开测前程序会写一个哨兵文件到 `log\active_run.json`，重启后再打开会结合系统事件（如果 EventLog 服务开着）把上次冻屏补记进 `log\crash_history.log` 和权威账本 `log\events_journal.jsonl`。`profile\history_profiles.csv` 只是给 Excel 看的输出文件，手动改它没有用，下次会被程序直接覆盖。

---

## 分发说明

- 如果你要 Fork 或二次打包发布，**请勿将 `tools\`、`log\`、`profile\` 一起打进压缩包**（尤其是 `AIDA64` 和任何授权文件、`y-cruncher` 个人输出或 `.dmp` 转储）。
- 从 Git 仓库生成干净发布包可以直接用：`git archive --format=zip HEAD -o Ryzen_CO_AutoTune.zip`。
- `SMUDebugTool` / `ZenStates-Core.dll` 采用 GPL-3.0 协议；`y-cruncher` 和 `AIDA64` 为各自作者/厂商的闭源软件，本仓库均不包含其本体。
- 本脚本写出的 CO 参数只存在 SMU 里，**重启会恢复 BIOS 设置**，测稳后记得自己抄进 BIOS。
