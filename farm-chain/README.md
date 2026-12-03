# Unattended chain: Genshin + ZZZ (+ Arknights) on a schedule

English | [简体中文](README.zh-CN.md)

Runs [genshin-bettergi](../genshin-bettergi/README.md) and [zzz-onedragon](../zzz-onedragon/README.md) one after the other, unattended (for example from cron), like OneDragon-ScriptChainer does on Windows. With `ARKNIGHTS=1` in `config.sh`, [arknights-maa](../arknights-maa/README.md) (MAA) runs after them. Set up and test each of those first.

| File | What it does |
|---|---|
| `config.example.sh` | Copy to `config.sh` and set both games' Steam app IDs, and optionally a Discord webhook and `ARKNIGHTS=1`. |
| `farm-chain.sh` | Runs the chain. `./farm-chain.sh` runs all steps; `./farm-chain.sh zzz` runs only the named ones (`genshin`, `zzz`, `arknights`). |
| `farm-chain-cron.sh` | Entry point for cron: borrows `DISPLAY`/`XAUTHORITY`/D-Bus from your desktop session, then runs `farm-chain.sh`. |
| `kwin-rule.sh` | KDE only: adds a window rule that keeps BetterGI's overlay from being maximized (see [below](#bettergi-cannot-show-window-when-showactivated-is-false-and-windowstate-is-set-to-maximized)). |
| `updates.sh` | Keeps the launchers, the games and the farming tools up to date without any clicks (see [below](#updates)). |
| `window_click.py`, `hyp_gamedata.py` | Helpers for `updates.sh`: click a launcher button; fix HoYoPlay's game paths. |

## What each step does

1. Starts the game from Steam (`steam://rungameid/...`), retrying up to 6 times. Right after boot, the first launch of a HoYo game often dies within ~30 s. (Arknights: skipped, MAA starts the game itself.)
2. Starts the tool: `bettergi.sh startOneDragon`, `zzz-od.sh run -c` or `maa.sh run`.
3. Every 10 s: checks that the game and the tool are still running, and raises the game window if it lost focus (BetterGI pauses when the game is in the background, and KDE stops Wine from taking focus back).
4. Ends when the game closes (both tools are set to close it when done), the tool exits, or the timeout is reached (`GI_TIMEOUT` 40 min, `ZZZ_TIMEOUT` 20 min, `ARK_TIMEOUT` 60 min). Then it stops the game's whole wineserver. MAA exits by itself when its task queue is done.

A step is **run again once** when:
- the game closes within 120 s of the tool starting (a launch crash);
- the tool hangs at startup: it hasn't written its "ready" line to its own log within 5 min (BetterGI: `启用一条龙配置`, OneDragon: `指令[ 进入游戏 ]`, MAA: `开始任务`). Both tools have been seen freezing silently right after loading their OCR models; or
- BetterGI hits a known error loop (see below). Without these checks it would idle until the timeout.

With `DISCORD_WEBHOOK` set in `config.sh`, a summary of each run (every attempt of every step and how it ended) is posted to Discord. This means a run where a tool hung and never sent its own notification still gets reported.

Log: `~/.cache/farm-chain/chain-<date>.log`. The tools' own output goes to `~/.cache/farm-chain/<step>-tool.log`.

Each failed game launch leaves diagnostics in `~/.cache/farm-chain/diag/<time>-<game>-<attempt>/` (the last 20 are kept):
- screenshots taken when the window appeared, while the game was loading, and right after it exited;
- the window and Wine process lists;
- files the game and Wine wrote during that launch (game logs, `driverError.log`, crash dumps);
- Steam's process log for the game.

## Setup

```bash
cd farming-hoyo-games-on-linux/farm-chain
cp config.example.sh config.sh
nano config.sh          # GI_APPID, ZZZ_APPID, DISCORD_WEBHOOK (optional), ARKNIGHTS=1 (optional)
./farm-chain.sh         # try it once by hand
./kwin-rule.sh          # KDE only, recommended
crontab -e
```
For example, to run at 01:00 and 06:00:
```
0 1,6 * * * /path/to/farming-hoyo-games-on-linux/farm-chain/farm-chain-cron.sh
```
You must be logged in to the desktop (a locked screen is fine), and the machine must not suspend. If no desktop session is found, `farm-chain-cron.sh` writes that to the log and exits.

## Updates

`updates.sh` keeps everything up to date by itself. It needs no settings (`UPDATES=0` in `config.sh` turns it off).

| Part | How it is updated |
|---|---|
| HoYoPlay, Hypergryph launcher | They update themselves. They are kept running (started minimized, outside Steam), and restarted after each farm run, which applies a downloaded launcher update. |
| Genshin, ZZZ | The installed `game_version` is compared with HoYoPlay's version API. When a new version is out, HoYoPlay is restarted on that game (`--game=<id>`) and its 更新游戏 button is clicked. HoYoPlay doesn't start game updates by itself here. |
| Arknights | The Hypergryph launcher logs the state of its main button. On `update_game`, the script clicks 更新游戏, then 确认 in the "space needed" dialog. In-game resource updates are handled by the game and MAA. |
| BetterGI | The latest GitHub release (`.7z`) is unpacked over the install. `User/` (settings, scripts) is kept, and the old version is kept in `BetterGI.prev/`. |
| OneDragon | `git` fast-forward to `origin`. If `pyproject.toml`/`uv.lock` changed, its Windows packages are installed with a Linux [uv](https://github.com/astral-sh/uv) (`--python-platform x86_64-pc-windows-msvc`) into a new `site-packages`. The update is kept only if `zzz-od.sh check` (loads OneDragon under Wine, no game needed) passes. |
| MAA | Updates itself (its auto download + install settings are on). |

When it runs:
- **cron, every 10 minutes** (`farm-chain-cron.sh updates ensure`): starts launchers that aren't running, and starts pending game updates. Clicking moves the real mouse, so this only happens after 2 minutes without keyboard or mouse input. It looks for tool updates every 6 hours. It does nothing while farm-chain runs.
- **before each step** (`updates.sh prepare <step>`): brings that step's game up to date, waiting up to `UPDATE_WAIT` (2 h), then that step's tool. If the game is still not up to date, the step is skipped. The launcher is then stopped for the step: the HoYo games run in other prefixes, where HoYoPlay can't see them running and could start patching their files mid-run.
- **after each step**: a tool that was updated since its last good run, and now fails to start (`tool hung at startup`, `tool closed`), is rolled back. That version is not tried again.

Updates, waits and rollbacks appear in the Discord summary. `updates.sh status` shows installed and latest versions. Log: `~/.cache/farm-chain/updates.log`.
```
*/10 * * * * /path/to/farming-hoyo-games-on-linux/farm-chain/farm-chain-cron.sh updates ensure
```

### HoYoPlay: "磁盘空间不足" (not enough disk space) with plenty of space
Under Wine, the free space of a drive *root* (`Z:\` = `/`) comes back as the size of `/dev/shm` (a few GB). A path inside the drive gets the real value. HoYoPlay checks the root of the game's drive, so with the games on `Z:` it refuses any update bigger than `/dev/shm`. `updates.sh` adds a drive `G:` whose root is the games' folder, and moves HoYoPlay's install paths for them from `Z:\home\...\Games\` to `G:\` (`hyp_gamedata.py`, which edits HoYoPlay's MMKV `gamedata.dat`; backups next to it).

## Troubleshooting

### BetterGI: `Cannot show Window when ShowActivated is false and WindowState is set to Maximized`
Every task fails immediately at `TaskRunner.Init`, BetterGI sends a `task.error` notification for each one, and its log fills with this exception (about 25 a second). Under Wine, BetterGI's overlay window (`MaskWindow`, a borderless window the size of the game) occasionally ends up in the maximized state, and WPF then refuses to show it again. It is rare (once in about 20 runs here).

- `farm-chain.sh` watches `~/.cache/bettergi-wine.log` for this message, and when it appears stops the step and runs it again.
- `kwin-rule.sh` forces that window to never be maximized. Under Proton's wine its WM_CLASS is `steam_proton` and its title is `MaskWindow`, which you can check with `xprop`.

## License

GPL-3.0, see [LICENSE](../LICENSE).
