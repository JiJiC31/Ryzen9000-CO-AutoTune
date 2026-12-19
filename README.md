# Ryzen 9000 CO AutoTune

面向 **AMD Ryzen 9000 系列（Zen 5 / 单 CCD）** 的交互式 Curve Optimizer（分核负压）自动对齐与稳定性测试工具。

> 当前仅在 `Ryzen 7 9700X`（8 核单 CCD）上做过实机验证；双 CCD 型号会被程序主动拒绝。

## 功能概览

- `[1] 一键自动调优`：自动分核电压对齐 -> `BKT`（4 轮/档）逐步下压 -> `AIDA64` 烤机收尾。
- `[2] 分核负压对齐电压`：以最差核心基准 CO 为参照，自动对齐其余核心负载 `VID`（带对齐中途异常回退保护）。
- `[3] 自动稳定性测试`：
  - 仅测试当前参数稳定性（`BKT` 4 轮 + `AIDA64` 烤机，不修改负压）
  - 寻找极限负压稳定性测试（跳过对齐，从当前参数继续往下测）
- `[4] 自定义模式`：自定参数跑自动调优、手动改 `Fmax` 或各核负压、切换已保存方案、单独跑 `AIDA64` 烤机、查看运行与失败记录。
- 内置防冻屏哨兵记录、原子写入的权威日志（`log\events_journal.jsonl`）、`Fmax` 钳制自动回退与本机上下限缓存、全局 `Ctrl+C` 确认返回主菜单。

## 目录结构

```text
Ryzen_CO_AutoTune/
├─ 启动_Ryzen_CO自动调优.bat   # 双击启动入口（自动提权）
├─ bin/
│  ├─ Ryzen_CO_AutoTune.ps1   # 主程序（交互与硬件/压测调度）
│  └─ RyzenCoCore.psm1        # 纯逻辑模块（拓扑、校验、基线与解析）
├─ tools/                     # 需用户自备的外部工具（不随仓库分发）
│  ├─ SMUDebugTool/
│  ├─ y-cruncher/
│  └─ AIDA64/                 # 可选
├─ profile/                   # 运行时自动生成的方案与历史表（已 gitignore）
└─ log/                       # 运行日志、哨兵与失败记录（已 gitignore）
```

## 自备外部工具（BYO）

由于授权与分发限制，本仓库**不包含任何第三方二进制文件或授权密钥**。请自行从官方渠道下载并放入对应子目录：

| 工具 | 是否必需 | 放置路径 | 官方来源与说明 |
| :--- | :--- | :--- | :--- |
| `SMUDebugTool`（需含 `ZenStates-Core.dll`） | 必需 | `tools\SMUDebugTool\` | 由 ZenStates / SMUDebugTool 官方发布页获取（GPL v3）；若系统开启了内存完整性 / HVCI，可能会拦截底层驱动 `InpOutx64` |
| `y-cruncher` | 必需 | `tools\y-cruncher\` | [numberworld.org/y-cruncher](http://www.numberworld.org/y-cruncher/#Download)（已测版本 `0.8.7 Build 9547`；新版命令行参数如发生变化可能需适配） |
| `AIDA64`（**Engineer / Business**） | 可选 | `tools\AIDA64\` | [aida64.com/downloads](https://www.aida64.com/downloads)（**Extreme 版不支持 `/SST` 命令行自动烤机**；官方 30 天试用版可用于调试。未安装时仍可正常使用分核对齐与 `BKT` 测试） |

## 使用方法

1. 将上述工具解压至对应 `tools\` 子目录。
2. 双击 `启动_Ryzen_CO自动调优.bat`（会自动请求管理员权限以读写 SMU）。
3. 按菜单提示操作；在任意子菜单或输入步骤按 `Ctrl+C` 会弹出返回主菜单确认。

## 注意事项与免责声明

- 读写 SMU 寄存器及调整负压存在蓝屏、冻屏、数据丢失风险，请提前保存重要文件。
- 二次分发或 Fork 本仓库时，**切勿**将 `tools\`（尤其是 `AIDA64` 及任何密钥文件）、`log\`、`profile\` 打包上传。
- 如本机启用了 Windows 内核隔离（HVCI）导致 `SMU` 初始化失败，需自行评估是否调整相关系统设置。
