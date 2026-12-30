# 开机自启配置（外置卷 Home 的特殊处理）

## 问题背景

本机 `$HOME` 指向外置卷：

```
HOME              = /Volumes/Ext.Home/hughguanEX
NFSHomeDirectory  = /Volumes/Ext.Home/hughguanEX
```

macOS 登录时，`launchd` 只扫描 **`$HOME/Library/LaunchAgents/`**（即外置卷）。
但 launchd **拒绝从非启动盘加载 LaunchAgent**：

```
Bootstrap failed: 125: Domain does not support specified action
Bootstrap failed: 5: Input/output error
```

即使放符号链接也不行。所以直接放 plist 到 `$HOME` 或 `/Users/...` 都不会开机自启。

## 解决方案：登录项 → 引导 LaunchAgent

```
登录 (loginwindow)
   └─> WhisperInputBootstrap.app     ← 登录项，只做一件事
         └─> launchctl bootstrap gui/501 <plist>
               └─> launchd 以「受信任身份」拉起 launch_coreml.sh
                     └─> python3.12 main.py
```

**为什么这么绕？**

| 方式 | 能否自启 | TCC 权限 |
|------|---------|---------|
| LaunchAgent 放 $HOME（外置卷） | ❌ launchd 拒绝 | — |
| LaunchAgent 放 /Users/hughguan（启动盘） | ❌ 登录时不扫描该目录 | — |
| 登录项直接跑 python | ✅ | ❌ 责任进程变成 .app，权限丢失 |
| **登录项只做 bootstrap** | ✅ | ✅ 服务由 launchd 拉起，身份为 python |

## 安装步骤

### 1. LaunchAgent plist（启动盘）

```bash
# /Users/hughguan/Library/LaunchAgents/com.whisper-input-next.kit.plist
ProgramArguments: /Users/hughguan/Whisper-Input-Next/bin/launch_coreml.sh
WorkingDirectory: <项目目录>
RunAtLoad / KeepAlive: true
```

### 2. 启动脚本（含等卷逻辑）

`/Users/hughguan/Whisper-Input-Next/bin/launch_coreml.sh`：

- 最多等 120 秒，直到外置卷就绪（`python3.12` + `main.py` 可访问）
- 设置 `PYTHONPATH`，`exec python3.12 main.py`

### 3. 引导 App

`/Users/hughguan/Applications/WhisperInputBootstrap.app`：

- 若服务已加载 → 直接退出
- 否则 `launchctl bootstrap gui/<uid> <plist>`
- 日志：`/tmp/whisper-bootstrap.log`

### 4. 注册为登录项

```bash
osascript -e 'tell application "System Events" to make login item at end \
  with properties {path:"/Users/hughguan/Applications/WhisperInputBootstrap.app", hidden:true}'
```

## 日常操作

```bash
# 启动 / 重启
launchctl kickstart -k gui/$(id -u)/com.whisper-input-next.kit

# 停止
launchctl bootout gui/$(id -u)/com.whisper-input-next.kit

# 查看状态
launchctl print gui/$(id -u)/com.whisper-input-next.kit | head -20

# 查看日志
tail -f <项目>/logs/launchd.err.log
```

## 常见坑

| 现象 | 原因 | 修复 |
|------|------|------|
| `Bootstrap failed: 125` | plist 在外置卷 | 移到 `/Users/hughguan/Library/LaunchAgents/` |
| `Bootstrap failed: 5` | 同上或符号链接 | 同上 |
| 登录后没启动 | plist 在启动盘，登录不扫描 | 加登录项引导 App |
| `not trusted` | 服务被 `.app` 直接拉起 | 改由 launchd 拉起（登录项只 bootstrap） |
| `OSError: [Errno 30] Read-only file system: 'logs'` | LaunchServices 的 CWD 是 `/` | 启动器里 `chdir()` 到项目目录 |
| 开机首次失败 | 外置卷晚于 launchd 挂载 | 启动脚本等卷（最多 120s）+ KeepAlive 重试 |

---

# 异常恢复设计（Ctrl+F 永不作废）

## 问题复盘（2026-12-30）

开机后蓝牙麦克风未激活（无输入设备）→ 按 Ctrl+F：

```
start_local_recording → audio_recorder.start_recording()
  → raise RuntimeError("没有可用的音频输入设备")
  → 异常穿透 pynput 回调 → keyboard-listener 线程直接退出
  → 之后所有快捷键永久失效（直到重启服务）
```

同时还发现：启动时若模型/卷未就绪，`LocalWhisperProcessor()` 直接 raise，导致整个服务退出。

## 四层兜底

| 层 | 位置 | 做法 |
|---|---|---|
| ① 键盘回调永不抛 | `listener.py` `toggle_recording` / `toggle_kimi_recording` / `on_press` / `on_release` | 全部 try/except，异常时 `is_recording=False`、`state=IDLE`，线程存活 |
| ② 设备缺失自动修复 | `recorder.py` `_try_auto_fix_mic()` | 断连重连蓝牙激活 HFP；冷却 30s；三处触发：`start_recording`、流打开失败、30s 重试循环 |
| ③ 模型加载可重试 | `local_whisper.py` `_load_model()` / `ensure_model()` | 构造时失败不抛错，只置 `_model_ready=False`；每次转录前补加载 |
| ④ Ctrl+F 恒定绑定本地 | `main.py` | `transcription_service == "local"` 时**不再以 local_processor 就绪为条件**，未就绪也绑 `start_local_recording`；按一次即重试初始化 |

## Ctrl+F 作为统一重试入口

```
Ctrl+F
 ├─ 模型未就绪  → _retry_init_local_processor() / ensure_model()
 ├─ 无麦克风    → _try_auto_fix_mic() （蓝牙断连重连，等 HFP）
 └─ 都就绪      → 正常录音
```

任何一步失败都只记录日志 + 状态栏提示，不终止进程，随时可再按 Ctrl+F 重试。

## 相关命令

```bash
fix-bt-mic            # 手动修复蓝牙麦克风（任意目录可用）
launchctl kickstart -k gui/$(id -u)/com.whisper-input-next.kit   # 重启服务
tail -f <项目>/logs/launchd.err.log
```

---

# 失败场景与用户指引（按 Ctrl+F 即可重试）

| 场景 | 判定方式 | 自动动作 | 用户看到的指引 |
|---|---|---|---|
| 蓝牙已连接，但 HFP 未激活 | 有 BT 耳机 connected，但 CoreAudio 无输入 | 自动断连重连（`fix-bt-mic --no-restart`） | 「蓝牙耳机「X」已连接，但麦克风未激活（HFP）。→ 系统设置 → 声音 → 输入 选中该耳机；或运行 fix-bt-mic，然后重新按 Ctrl+F 重试」 |
| 蓝牙已配对但未连接 | `blueutil --paired` 有耳机、`--connected` 无 | 自动 `blueutil --connect` | 「蓝牙耳机「X」已配对但未连接。→ 在菜单栏蓝牙菜单连接它（或运行 fix-bt-mic），再按 Ctrl+F 重试」 |
| 完全没有蓝牙耳机 | 既无 connected 也无 paired 耳机 | 跳过自动修复（不空转 45s） | 「未检测到任何麦克风。→ 请接入 USB 麦克风，或在 系统设置 → 蓝牙 连接耳机；→ 就绪后再次按 Ctrl+F 即可重试（无需重启服务）」 |
| 设备存在但流打不开 | `sd.InputStream` 抛异常 | 尝试自动修复后重建流重试一次 | 「⚠️ 音频设备错误 / 录音启动失败（按 Ctrl+F 可重试）」 |
| 本地模型未就绪 | `LocalWhisperProcessor._model_ready == False` | 每次按 Ctrl+F 重新 `_load_model()` | 「本地模型未就绪: <原因> → 模型路径: <path> → 确认外置卷已挂载、模型存在；就绪后再按 Ctrl+F 重试」 |

## 指引的输出通道

1. **日志**（`logs/launchd.err.log`）—— 多行中文指引，含「→」下一步
2. **macOS 通知**（`_send_notification`）—— 标题 + 首行摘要
3. **状态栏**（`status_controller.show_error`）—— 短文本 +「（Ctrl+F 重试）」

## 关键不变量

- 任何失败都**不终止进程**、**不杀死键盘监听线程**
- 失败后键盘状态自动复位为 `IDLE`（不会卡在「录音中」假状态）
- 再次按 Ctrl+F 永远重新走一遍：`模型就绪? → 麦克风? → 自动修复? → 录音`

## 重要修正：launchd 的 PATH 不含 Homebrew（导致自动修复从未触发）

`launchd` 给服务的 PATH 是 `/usr/bin:/bin:/usr/sbin:/sbin`，
而 `blueutil` 在 `/opt/homebrew/bin` → `_bt_headsets()` 返回空
→ `_try_auto_fix_mic()` 误判为「没有任何蓝牙耳机」→ 直接跳过修复。

修复（三处）：

| 位置 | 做法 |
|---|---|
| `recorder._blueutil_path()` | 依次找 `$BLUEUTIL`、`shutil.which("blueutil")`、`/opt/homebrew/bin/blueutil`、`/usr/local/bin/blueutil` |
| `bin/fix-bt-mic.sh` | 开头 `PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; export PATH` |
| `bin/launch_coreml.sh` | `export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH` |

验证：

```
服务进程 PATH = /opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
模拟场景A → ⚙️ 尝试自动修复… → ✅ 自动修复成功，输入设备: WH-CH520 （约 13 秒）
```
