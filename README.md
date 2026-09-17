# Antigravity 免 TUN 代理工具集

让 **Antigravity 免开 TUN**即可通过本地代理软件正常联网：通过 DLL 劫持实现进程级透明代理，双击一次即可完成「自愈 + 校准 + 启动」。如果用户已经开启 TUN，启动器会自动隔离 DLL 劫持并让 TUN 单独接管，避免对话出现 `Failed to fetch`。

## 背景

本机 Antigravity 使用 **DLL 劫持** 实现免 TUN 进程级代理：在安装目录放入 `version.dll`、`dbghelp.dll`、`config.json` 三个文件，通过劫持系统 DLL 把 Antigravity 及子进程的流量透明转发到本地代理软件（Clash / v2rayN / Mesl 等）。

**已知行为**：Antigravity 每次自动更新都会清空这 3 个文件，代理随之失效。TUN 和 DLL 劫持也不能同时作用于 Antigravity，否则会形成重复透明代理链。

## 原理

本工具集围绕一个自愈脚本 `Sync-AntigravityProxy.ps1`（v3.7）运转，启动前先判断代理模式：

0. **TUN 兼容处理**：读取 Clash Verge/Mihomo 的 TUN 配置，并检查活动的 Wintun/常见 TUN 适配器。检测到 TUN 时，临时把安装目录中的 `version.dll`、`dbghelp.dll`、`config.json` 改名为 `.tun-disabled`，跳过 DLL 校准，让 TUN 直接代理 Antigravity；关闭 TUN 后再次运行启动器会自动恢复。

1. **SELF-HEAL（自愈）**：检测安装目录 3 个劫持文件是否缺失，缺失则从本地备份 `antigravity-proxy-setup/extracted/` 自动恢复。
2. **CALIBRATE（校准）**：依次探测 9 个常见 Windows 代理软件的默认端口——先看端口是否在监听，再实测能否连通 Google（`gstatic.com/generate_204` 返回 204），把 `config.json` 自动指向第一个可用的代理。**若 9 个默认端口全部失败，自动进入动态扫描兜底**：枚举本机所有监听端口，逐个用 http/socks5 实测，覆盖「用户改了自定义端口」的场景。

   > Google 连通性校验优先用 `curl.exe`（`socks5h` 远端 DNS，避免国内 DNS 污染误判）；若 curl 在当前环境不可用（某些受限/托管 shell 下 curl 会静默无输出），自动改用**纯 .NET 探测**（HTTP 走 HttpWebRequest，SOCKS5 走手动握手），保证任何环境下检测都可靠。

   内置候选清单（按优先级）：

   | 代理软件 | 端口 | 协议 |
   |---|---|---|
   | Clash Verge / Rev | 7897 | socks5 |
   | Clash / Clash for Windows / Mihomo / FlClash | 7890 | http |
   | v2rayN | 10808 | socks5 |
   | v2rayN | 10809 | http |
   | Shadowsocks | 1080 | socks5 |
   | NekoBox / NekoRay | 2080 | socks5 |
   | Hiddify-Next | 12334 | socks5 |
   | Qv2ray | 1089 | socks5 |
   | Mesl Lite | 7688 | http |

> 校验使用 `socks5h` 而非 `socks5`（远端 DNS 解析），避免国内 DNS 污染造成误判。

## 快速开始

### 日常使用 / Antigravity 更新后

1. 打开任意代理软件（Clash / v2rayN / Shadowsocks / NekoBox / Hiddify 等）。免 TUN 时保持 TUN 关闭；如果 TUN 已经开启，启动器会自动切换到干净启动。
2. **双击 `Antigravity（自动代理）.cmd`**
3. 免 TUN 时自动完成「恢复劫持文件 → 校准端口 → 启动 Antigravity」；TUN 模式时自动完成「隔离劫持文件 → 跳过校准 → 启动 Antigravity」

### 换了代理软件后

1. 打开新代理软件
2. **双击 `切换代理后点我（校准Antigravity）.cmd`**（只校准不启动，显示详细日志；检测到 TUN 时会显示 `TUN-MODE`）
3. 手动重启 Antigravity

### 手动验证

```bash
# 查看劫持文件是否齐全
ls "%LOCALAPPDATA%\Programs\antigravity\" | grep -E "version|dbghelp|config"
# 查看历次校准日志
Get-Content sync.log -Tail 5
```

运行 TUN 回归检查（只使用临时目录，不启动 Antigravity）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\tunnel-mode-regression.ps1
```

## 目录结构

```
├── Sync-AntigravityProxy.ps1           # 自愈/校准主脚本 v3.7
├── AntigravityProxy.Tunnel.ps1         # TUN 检测与可逆隔离逻辑
├── Antigravity（自动代理）.cmd          # 日常入口：自愈 + 校准 + 启动
├── 切换代理后点我（校准Antigravity）.cmd # 手动入口：自愈 + 校准（不启动）
├── antigravity-proxy-setup/
│   ├── antigravity-proxy-v2.2-win-x64.zip   # 上游发布包原样备份
│   └── extracted/                           # 解压后的劫持文件备份（重部署来源）
│       ├── version.dll      # 核心劫持 DLL
│       ├── dbghelp.dll      # agy.exe CLI 需要的 shim
│       ├── config.json      # 代理配置模板
│       ├── config-web.html  # 可视化配置页
│       └── 使用说明.md      # 上游使用说明（原文）
├── Antigravity免TUN代理-日常验证与更新维护手册.md  # 完整运维手册（含排障速查）
├── tests/tunnel-mode-regression.ps1    # TUN 场景回归测试
└── README.md
```

## 适配说明

- 安装目录**自动探测**：默认 `%LOCALAPPDATA%\Programs\antigravity`，不存在时自动扫描 `%LOCALAPPDATA%\Programs` 下最新的 `antigravity*` 目录，无需改代码。
- 代理端口**候选清单可扩展 + 动态兜底**：默认清单测完若全失败，自动扫描本机所有监听端口实测 http/socks5，**自定义端口也能自动识别**；用清单外软件也无需手动改脚本。
- 备份目录与日志目录基于脚本自身位置（`$PSScriptRoot`）派生，整个文件夹拷贝到任意位置均可运行。
- `.cmd` 文件保持纯 ASCII + CRLF（cmd.exe 对 LF 换行解析会出错）；`.ps1` 保持 UTF-8 带 BOM。
- 写回 `config.json` 时**保持上游原格式**：不加 BOM、不动其余字节；旧版本写入的 BOM 会在下次运行时自动清除。
- 改动 `config.json` 时**只改 `proxy` 对象内的 `port`/`type`**（按括号深度定位，不受文件里其他同名键影响），改完**重新解析校验**，改不动就报错并还原原文件，不会出现「提示成功但其实没改对」。
- TUN 模式下不执行端口校准，而是隔离 DLL 劫持文件；关闭 TUN 后由同一启动器恢复。

## 更新记录

| 版本 | 日期 | 说明 |
|---|---|---|
| v3.7 | 2026-09-17 | TUN 兼容：检测 TUN 配置/适配器，隔离 DLL 劫持、跳过校准并支持关闭 TUN 后自动恢复，修复 `Failed to fetch` 场景 |
| v3.6 | 2026-09-15 | 健壮性修复：① 修正「多个 `port`/`type` 键时改错位置」导致报成功但端口没修好的问题；② 配置损坏（非法 JSON / 被截断）不再误判为正常，改为自动从备份恢复；③ 写入改为原子操作（临时文件 + 替换）；④ 新增写入后校验，校验不过则还原原文件并非零退出；⑤ 不再给 `config.json` 注入 BOM，并会清理旧版遗留的 BOM |
| v3.5 | 2026-09-07 | 重部署后校验文件确实落地；字段级改写限次；日志不可写时告警；互斥锁显式释放 |
| v3.4 | 2026-09-06 | Google 探测不再依赖 curl，受限环境下自动改用纯 .NET 探测 |
| v3.3 | 2026-08-30 | 字段级改写配置、异步端口探测、配置读写错误处理、单实例互斥、动态扫描跳过系统端口 |
| v3.2 | 2026-08-27 | 新增动态端口扫描兜底，自定义端口也能识别 |
| v3.1 | 2026-08-27 | 候选清单从 3 个扩展到 9 个常见 Windows 代理软件 |
| v3.0 | 2026-08-26 | 新增 SELF-HEAL 阶段，更新后一键恢复劫持文件 |

## 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 双击 .cmd 后代理仍不通 | 劫持文件缺失但脚本未提权写入失败 | 以管理员运行 .cmd；或用 PowerShell 提权执行 `Sync-AntigravityProxy.ps1` |
| 已开启 TUN，Antigravity 对话提示 `Failed to start conversation` / `Failed to fetch` | TUN 与 DLL 劫持同时接管了 Antigravity，形成重复透明代理 | 使用 `Antigravity（自动代理）.cmd` 启动；日志出现 `TUN-MODE` 即表示已隔离劫持文件。关闭 TUN 后再运行一次可恢复免 TUN 模式 |
| DLL 正常但对话报网络错误 | 节点出口 IP 被 Google 判定不可用 | 在代理软件里换「非机房/住宅」节点，与本地配置无关 |
| 输出 `NO-PROXY` | 所有候选端口都连不通 Google | 检查代理软件是否启动、节点是否存活 |

## 上游项目与版权

- 劫持方案及 DLL 来自开源项目 **[yuaotian/antigravity-proxy](https://github.com/yuaotian/antigravity-proxy)**（v2.2，win-x64），`extracted/` 下的 `version.dll`、`dbghelp.dll`、`config.json`、`config-web.html`、`使用说明.md` 均属该项目产物，版权归原作者。
- 本仓库自研部分（`Sync-AntigravityProxy.ps1`、两个 `.cmd`、手册、`README.md`）供个人学习与运维使用，可自由复制修改。

> 免责声明：DLL 劫持属于系统级注入技术，仅建议用于自己机器上的官方应用流量代理；请遵守当地法律与目标软件服务条款。
