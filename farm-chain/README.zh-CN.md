# 无人值守串联：定时跑原神 + 绝区零（+ 明日方舟）

[English](README.md) | 简体中文

按顺序无人值守地运行 [genshin-bettergi](../genshin-bettergi/README.zh-CN.md) 和 [zzz-onedragon](../zzz-onedragon/README.zh-CN.md)（例如用 cron 定时），作用类似 Windows 上的 OneDragon-ScriptChainer。在 `config.sh` 里设置 `ARKNIGHTS=1` 后，会接着运行 [arknights-maa](../arknights-maa/README.zh-CN.md)（MAA）。请先把各部分分别配置好并测试通过。

| 文件 | 作用 |
|---|---|
| `config.example.sh` | 复制为 `config.sh`，填两个游戏的 Steam app ID，可选填 Discord webhook 和 `ARKNIGHTS=1`。 |
| `farm-chain.sh` | 运行串联。`./farm-chain.sh` 跑全部步骤；`./farm-chain.sh zzz` 只跑指定的步骤（`genshin`、`zzz`、`arknights`）。 |
| `farm-chain-cron.sh` | 给 cron 用的入口：从桌面会话借用 `DISPLAY`/`XAUTHORITY`/D-Bus，再运行 `farm-chain.sh`。 |
| `kwin-rule.sh` | 仅 KDE：添加一条窗口规则，防止 BetterGI 的遮罩窗口被最大化（见[下文](#bettergi-报-cannot-show-window-when-showactivated-is-false-and-windowstate-is-set-to-maximized)）。 |
| `updates.sh` | 无需任何点击，自动更新启动器、游戏和刷本工具（见[下文](#自动更新)）。 |
| `window_click.py`、`hyp_gamedata.py` | `updates.sh` 的辅助脚本：点击启动器按钮；修正 HoYoPlay 记录的游戏路径。 |

## 每一步做什么

1. 从 Steam 启动游戏（`steam://rungameid/...`），最多尝试 6 次。开机后第一次启动米哈游游戏经常在 30 秒内闪退。（明日方舟跳过这一步，由 MAA 自己启动游戏。）
2. 启动工具：`bettergi.sh startOneDragon`、`zzz-od.sh run -c` 或 `maa.sh run`。
3. 每 10 秒检查一次游戏和工具是否还在运行。游戏窗口失去焦点时把它切回前台：BetterGI 在游戏处于后台时会暂停，而 KDE 会阻止 Wine 自己抢回焦点。
4. 游戏关闭（两个工具都设置成跑完后关闭游戏）、工具退出或者超时（`GI_TIMEOUT` 40 分钟，`ZZZ_TIMEOUT` 20 分钟，`ARK_TIMEOUT` 60 分钟）时结束这一步，然后停掉游戏的整个 wineserver。MAA 跑完任务队列后会自己退出。

以下情况**会把这一步重跑一次**：
- 工具启动后 120 秒内游戏就关闭了（启动后闪退）；
- 工具启动后卡死：5 分钟内没有在自己的日志里写出“已就绪”标志（BetterGI 是 `启用一条龙配置`，一条龙是 `指令[ 进入游戏 ]`，MAA 是 `开始任务`）。两个工具都出现过加载完 OCR 模型后就无声卡住的情况；
- BetterGI 陷入已知的报错循环（见下文）。如果不检测，它们会一直空等到超时。

在 `config.sh` 里设置 `DISCORD_WEBHOOK` 后，每次运行结束都会把汇总（每一步每次尝试的结果）发到 Discord。这样即使工具卡死、没发出自己的通知，也能收到失败消息。

日志在 `~/.cache/farm-chain/chain-<日期>.log`，工具自己的输出在 `~/.cache/farm-chain/<步骤>-tool.log`。

每次游戏启动失败，都会在 `~/.cache/farm-chain/diag/<时间>-<游戏>-<第几次>/` 留下诊断信息（保留最近 20 次）：
- 截图：窗口出现时、游戏加载中、游戏退出后各一张；
- 窗口列表和 Wine 进程列表；
- 这次启动期间游戏和 Wine 写出的文件（游戏日志、`driverError.log`、崩溃转储）；
- Steam 对这个游戏的进程日志。

## 安装

```bash
cd farming-hoyo-games-on-linux/farm-chain
cp config.example.sh config.sh
nano config.sh          # GI_APPID、ZZZ_APPID、DISCORD_WEBHOOK（可选）、ARKNIGHTS=1（可选）
./farm-chain.sh         # 先手动跑一次
./kwin-rule.sh          # 仅 KDE，推荐
crontab -e
```
例如每天 01:00 和 06:00 运行：
```
0 1,6 * * * /path/to/farming-hoyo-games-on-linux/farm-chain/farm-chain-cron.sh
```
运行时必须已经登录桌面（锁屏可以），机器也不能休眠。找不到桌面会话时，`farm-chain-cron.sh` 会把这一情况写进日志然后退出。

## 自动更新

`updates.sh` 自己把所有东西保持在最新，不需要任何设置（在 `config.sh` 里写 `UPDATES=0` 可关闭）。

| 部分 | 如何更新 |
|---|---|
| HoYoPlay、鹰角启动器 | 它们自己更新。脚本让它们一直运行（最小化启动，不经过 Steam），并在每次刷本后重启，这样已下载的启动器更新会被应用。 |
| 原神、绝区零 | 用 HoYoPlay 的版本接口对比已安装的 `game_version`。有新版本时，用 `--game=<id>` 重启 HoYoPlay 并点击“更新游戏”。在这里 HoYoPlay 不会自己开始更新游戏。 |
| 明日方舟 | 鹰角启动器的日志里记录了主按钮的状态。状态为 `update_game` 时，脚本点击“更新游戏”，再在“所需空间”对话框里点“确认”。游戏内的资源更新由游戏和 MAA 自己处理。 |
| BetterGI | 把 GitHub 最新发布的 `.7z` 解压覆盖安装目录。保留 `User/`（设置、脚本），旧版本留在 `BetterGI.prev/`。 |
| OneDragon | `git` 快进到 `origin`。如果 `pyproject.toml`/`uv.lock` 有变化，用 Linux 版 [uv](https://github.com/astral-sh/uv)（`--python-platform x86_64-pc-windows-msvc`）把 Windows 依赖装进新的 `site-packages`。只有 `zzz-od.sh check`（在 Wine 下加载 OneDragon，不需要游戏）通过才保留这次更新。 |
| MAA | 自己更新（已开启自动下载和自动安装）。 |

运行时机：
- **cron，每 10 分钟**（`farm-chain-cron.sh updates ensure`）：启动没在运行的启动器，并开始待更新的游戏。点击会移动真实鼠标，所以只在键盘鼠标 2 分钟无操作后才点。每 6 小时检查一次工具更新。farm-chain 运行期间什么都不做。
- **每一步之前**（`updates.sh prepare <step>`）：先把这一步的游戏更新到最新（最多等 `UPDATE_WAIT`，2 小时），再更新这一步的工具。游戏仍不是最新时跳过这一步。然后在这一步期间停掉启动器：米哈游游戏运行在其他 prefix 里，HoYoPlay 看不到它们在运行，可能在刷本中途开始给文件打补丁。
- **每一步之后**：如果某个工具自上次成功运行后被更新过，而现在启动失败（`tool hung at startup`、`tool closed`），就回滚，并且不再尝试这个版本。

更新、等待和回滚都会出现在 Discord 汇总里。`updates.sh status` 显示已安装和最新的版本。日志：`~/.cache/farm-chain/updates.log`。
```
*/10 * * * * /path/to/farming-hoyo-games-on-linux/farm-chain/farm-chain-cron.sh updates ensure
```

### HoYoPlay 空间明明够却提示“磁盘空间不足”
在 Wine 下，查询驱动器*根目录*（`Z:\` = `/`）的剩余空间时，返回的是 `/dev/shm` 的大小（几 GB）。查询驱动器里面的路径则返回真实值。HoYoPlay 检查的是游戏所在驱动器的根目录，所以游戏在 `Z:` 上时，任何比 `/dev/shm` 大的更新都会被拒绝。`updates.sh` 添加一个根目录就是游戏文件夹的 `G:` 盘，并把 HoYoPlay 里这些游戏的安装路径从 `Z:\home\...\Games\` 改到 `G:\`（`hyp_gamedata.py`，修改 HoYoPlay 的 MMKV 文件 `gamedata.dat`，备份在旁边）。

## 常见问题

### BetterGI 报 `Cannot show Window when ShowActivated is false and WindowState is set to Maximized`
所有任务都会在 `TaskRunner.Init` 立刻失败，BetterGI 为每个任务发一条 `task.error` 通知，日志里这个异常每秒刷约 25 次。原因是在 Wine 下，BetterGI 的遮罩窗口（`MaskWindow`，一个和游戏一样大的无边框窗口）偶尔会被设成最大化状态，之后 WPF 就拒绝再显示它。这种情况很少见（我这里大约 20 次运行出现一次）。

- `farm-chain.sh` 会在 `~/.cache/bettergi-wine.log` 里检测这条消息，一旦出现就停掉这一步并重跑。
- `kwin-rule.sh` 强制这个窗口永不最大化。在 Proton 的 wine 下，它的 WM_CLASS 是 `steam_proton`，标题是 `MaskWindow`，可以用 `xprop` 确认。

## 许可证

GPL-3.0，见 [LICENSE](../LICENSE)。
