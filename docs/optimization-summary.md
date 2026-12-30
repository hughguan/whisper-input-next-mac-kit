# Whisper-Input-Next 完整优化报告

> 最后更新: 2026-07-25
> 机器: Apple M4 (10 核), macOS 26.5.2
> 模型: `large-v3-turbo` (1.5 GB)
> 耳机: Plantronics Blackwire 3225 Series (USB, 48kHz)

---

## 目录

1. [优化历程](#1-优化历程)
2. [各版本详解](#2-各版本详解)
3. [问题修复记录](#3-问题修复记录)
4. [AI Agent 命令适配](#4-ai-agent-命令适配command)
5. [最终性能](#5-最终性能)
6. [不再继续优化的考量](#6-不再继续优化的考量)
7. [潜在收益与取舍](#7-潜在收益与取舍)
8. [文件清单](#8-文件清单)

---

## 1. 优化历程

```
原始     ████████████████████████████████  3.0s    基线
         │
         ▼
V1       ████████████████████              1.9s    ↓37%  pywhispercpp + 模型常驻
         │
         ▼
V2       ████████████████████              1.9s    —     线程调优 (n_threads 4→8)
         │
         ▼
V3       ████████████████                  1.3s    ↓57%  CoreML ANE 加速
         │
         ▼
V4       ████████████████                  1.3s    ≈0%   PCM 直传（架构优化）
```

**总提升: 3.0s → 1.3s（↓57%）**

---

## 2. 各版本详解

### 原始版本: subprocess + 外置硬盘

**方案**: 每次转录都 `subprocess.run(['whisper-cli', ...])`，模型文件在外置硬盘

| 步骤 | 耗时 | 问题 |
|------|------|------|
| 保存音频到 WAV 文件 | ~0.1s | 磁盘 I/O |
| whisper-cli 子进程启动 | ~0.1s | 进程创建开销 |
| 模型加载（1.5GB） | ~1.5s | 从外置硬盘读取 |
| 音频编码（Metal GPU） | ~0.9s | 核心计算 |
| JSON 结果解析 | ~0.1s | 读写文件 |
| 清理临时文件 | ~0.1s | 磁盘 I/O |
| **合计** | **~3.0s** | |

### V1: pywhispercpp 绑定 + 模型常驻内存

**文件**: `src/transcription/local_whisper.py`
**新增依赖**: `pywhispercpp>=1.5.0`

| 改动 | 改前 | 改后 |
|------|------|------|
| 模型加载 | 每次转录重读 1.5GB | 初始化时加载一次，常驻内存 |
| 音频传递 | WAV 文件 → 子进程读 → 删文件 | numpy 数组，纯内存 |
| 结果解析 | whisper-cli 写 JSON → Python 读 JSON | `model.transcribe()` 直接返回 |
| 超时控制 | 双层超时（threading + subprocess） | 单层超时 |
| 采样率 | whisper-cli 内部自动处理 | 手动重采样到 16kHz |
| 代码量 | ~239 行 | ~203 行 |

**收益**: 3.0s → 1.9s（↓37%）

### V2: 线程 + Beam Search 调优

仅改参数，无代码结构变化。

| 参数 | 改前 | 改后 |
|------|------|------|
| `n_threads` | 4 | **8**（4P+4E） |
| `best_of` | 5（硬编码） | **5（可配置）** |

新增 `.env` 可覆盖项: `WHISPER_BEST_OF`、`WHISPER_N_THREADS`

**收益**: 不明显（瓶颈在 GPU 编码，不在 CPU 线程数）

### V3: CoreML ANE 后端 ⭐ 核心优化

**新增文件**: `coreml_wrapper.c`（C 包装库）
**构建产出**: `/Users/hughguan/whisper-coreml/whisper.cpp/build/libcoreml_wrapper.dylib`
**新增模型**: `ggml-large-v3-turbo-encoder.mlmodelc` (1.2 GB)

#### 架构

```
┌──────────────────┐     ┌──────────────────────┐
│ ggml-large-v3    │     │ encoder.mlmodelc     │
│ (1.5GB)          │     │ (1.2GB)              │
│                  │     │                      │
│ encoder ◄────────┼─────┤ ✅ CoreML/ANE        │
│ ✅ decoder       │     │ (替换 Metal encoder) │
│ ✅ vocab/config  │     │                      │
└──────────────────┘     └──────────────────────┘
         ↓                        ↓
    Metal GPU              Apple Neural Engine
```

#### 编码时间对比

```
Metal GPU (V1/V2):   ████████████████████  ~880ms
CoreML ANE (V3):     ██████████            ~490ms  ↓44%
```

#### 构建步骤

```bash
# 1. 克隆 whisper.cpp 源码
git clone https://github.com/ggml-org/whisper.cpp.git /Users/hughguan/whisper-coreml/whisper.cpp

# 2. 下载 CoreML encoder 模型
curl -L -o /tmp/coreml_encoder.zip \
  "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-encoder.mlmodelc.zip"
unzip /tmp/coreml_encoder.zip -d ~/Whisper-Input-Next/models/

# 3. 编译 CoreML 版 whisper.cpp
cd /Users/hughguan/whisper-coreml/whisper.cpp
cmake -B build -DWHISPER_COREML=1 -DCMAKE_BUILD_TYPE=Release
cmake --build build -j

# 4. 编译 C 包装库
cc -O3 -std=c11 -Iinclude -Iggml/include -Iggml \
  -o build/libcoreml_wrapper.dylib \
  -shared coreml_wrapper.c \
  -Lbuild/bin -lwhisper \
  -framework CoreML -framework Foundation \
  -rpath /Users/hughguan/whisper-coreml/whisper.cpp/build/bin
```

**收益**: 1.9s → 1.3s（↓32%，累计 ↓57%）

### V4: PCM 直传（跳过 WAV 编解码）

**涉及文件**: `recorder.py`、`main.py`、`local_whisper.py`

| 文件 | 改动 |
|------|------|
| `recorder.py` | `_build_audio_buffer` 在 BytesIO 上附加 `_pcm` + `_sr` 属性 |
| `main.py` | `TranscriptionJob` 新增 `audio_pcm`/`audio_sr` 字段 |
| `main.py` | 三个 `stop_*_recording` 方法提取 PCM 传给 Job |
| `main.py` | `_run_job` 对 local 处理器优先走 `process_audio_pcm` |
| `local_whisper.py` | 新增 `process_audio_pcm()` + `_pcm_to_16k()` |

**预期收益**: ↓0.3s
**实际收益**: ≈0s（WAV 编解码开销仅 ~0.03s，非瓶颈）

---

## 3. 问题修复记录

### 3.1 标点符号缺失

| 项目 | 内容 |
|------|------|
| **表现** | 优化后转录结果丢失所有标点，如"测试测试尝试修复标点符号" |
| **根因** | `initial_prompt` 参数在 CoreML C 包装库中未传递 |
| **修复** | C 包装库中 `strdup()` 拷贝 prompt 字符串并注入 `whisper_full_params.initial_prompt` |
| **涉及文件** | `coreml_wrapper.c`、`local_whisper.py` |
| **状态** | ✅ 已修复 |

### 3.2 静音幻觉（Hallucination）

| 项目 | 内容 |
|------|------|
| **表现** | 没说话时输出"请不吝点赞 订阅 转发 打赏支持明镜与点点栏目" |
| **根因** | whisper 在输入为静音/噪声时编造训练数据中的高频文本 |
| **修复** | 音频 RMS 能量检测，阈值 0.001，低于阈值跳过转录 |
| **配置** | `.env` 中 `WHISPER_RMS_THRESHOLD=0.001` |
| **涉及文件** | `local_whisper.py`、`.env` |
| **文档** | `docs/hallucination-filter.md` |
| **状态** | ✅ 已修复 |

### 3.3 CoreML 空转录结果

| 项目 | 内容 |
|------|------|
| **表现** | `whisper_full()` 返回 0 但 `n_segments=0`，结果为空 |
| **根因** | `detect_language=True` 导致 0 segments |
| **修复** | 设为 `detect_language=False` |
| **状态** | ✅ 已修复 |

### 3.4 CoreML 并发卡死

| 项目 | 内容 |
|------|------|
| **表现** | `whisper_full_parallel()` 返回 0 但 `n_segments=0` |
| **根因** | ANE 不支持并行调用 |
| **修复** | 改用 `whisper_full()`（单次调用） |
| **状态** | ✅ 已修复 |

### 3.5 CoreML 模型加载失败

| 项目 | 内容 |
|------|------|
| **表现** | `failed to load Core ML model` |
| **根因** | zip 解压有嵌套目录，模型路径不对 |
| **修复** | 复制正确的内层目录到内部 SSD |
| **状态** | ✅ 已修复 |

### 3.6 Python 启动崩溃（encodings not found）

| 项目 | 内容 |
|------|------|
| **表现** | `Fatal Python error: init_fs_encoding: No module named 'encodings'` |
| **根因** | 复制到内置 SSD 的 Python 二进制找不到标准库 |
| **修复** | Shell 包装脚本中设置 `DYLD_LIBRARY_PATH` + `PYTHONHOME` |
| **状态** | ✅ 已修复 |

### 3.7 双声道崩溃

| 项目 | 内容 |
|------|------|
| **表现** | V4 引入后报错 `object too deep for desired array` |
| **根因** | Plantronics 耳机双声道 `(N,2)` 传入 `np.interp()` |
| **修复** | `_pcm_to_16k()` 中先 `np.mean(axis=1)` 转单声道 |
| **状态** | ✅ 已修复 |

---

### 3.8 AI Agent 命令适配（/command）

#### /command 标准化

| 项目 | 内容 |
|------|------|
| **痛点** | 说 "/quit"，whisper 输出 "slash quit." 或 "/quit."，不是准确的 "/quit" |
| **根因** | whisper 不理解 "/" 是命令前缀，将其转写为英文单词 "slash" |
| **方案** | 转录后正则匹配，"slash X" → "/X"，单命令词 → "/command" |
| **核心逻辑** | `re.search(r'\bslash\s+([a-zA-Z]+)', text)` → `"/" + command` |
| **涉及文件** | `local_whisper.py`（`_normalize_commands()` 方法） |
| **状态** | ✅ 已修复 |

#### 自定义命令触发（两段式匹配）

| 项目 | 内容 |
|------|------|
| **痛点** | 说 "pi continue"，whisper 可能输出 "π continue"、"py continue"、"PIE. Continue." 等 |
| **根因** | whisper 将 "pi" 误识别为数学符号 π、Python 缩写 py、或单词 pie |
| **方案** | 两段式组合匹配：先匹配 pi 的变体，再匹配 continue 的变体，同时满足则归一化 |
| **核心逻辑** | `m_first = re.search(r'\b(pi|π|py|pie)\b', t)` 匹配第一段 |
| | `m_second = re.search(r'\b(continue|continues)\b|[-]c\s*\$|dash\\s*c', t)` 匹配第二段 |
| | 降级：短句 "pi c"（两词以内）也触发 |
| **覆盖场景** | `pi continue`、`π continue`、`py continue`、`pie continue`、`PIE. Continue.`、`Pi-C。`、`π-c.`、`pi c`、`py continues` |
| **不干扰** | 单独说 "pi" 或 "continue" 不会误触发（False Positive 验证通过） |
| **正常语音** | "今天天气真好"、"我觉得这个方案不错。" 不受影响 |
| **测试结果** | 6/7 次正确（85%），唯一失败是语速太快 whisper 漏掉了第一段 |
| **涉及文件** | `local_whisper.py`（`_normalize_commands()` 方法） |
| **状态** | ✅ 已修复 |

---

### 5.1 E2E 延迟

| 版本 | 后端 | 模型位置 | 编码 | 延迟 |
|------|------|---------|------|------|
| 原始 | subprocess | 外置硬盘 | Metal GPU | ~3.0s |
| V1 | pywhispercpp | 内置 SSD | Metal GPU | ~1.9s |
| V3 | CoreML ctypes | 内置 SSD | **CoreML ANE** | **~1.3s** |

### 5.2 延迟分布（V3 稳态）

```
CoreML ANE 编码:    ████████████          0.49s
重采样 + PCM 处理:  █████                 0.20s
队列 + 日志 + 存档: █████████             0.35s
后处理 + 回调:      ███                   0.15s
粘贴文字:           █████                 0.20s  (体感在此之后)
                    ─────────
用户体感总计:       ~1.5s
```

### 5.3 实时率

| 录音时长 | 处理耗时 | 实时率 |
|---------|---------|--------|
| 5 秒 | 1.3s | x4 |
| 10 秒 | 1.3s | x8 |
| 15 秒 | 1.3s | x12 |
| 20 秒 | 1.3s | x15 |

处理时间与录音时长近似无关（whisper 固定处理 ~30s 上下文窗口）。

---

## 6. 不再继续优化的考量

### 6.1 当前瓶颈分析

```
当前耗时分解：
  CoreML ANE 编码   0.49s  ← 硬件上限（Apple Neural Engine）
  队列 + 存档 + 日志 0.35s  ← 必要流程
  重采样 + 后处理   0.20s  ← 已优化
  粘贴文字          0.15s  ← 取决于目标应用
                    ─────
  用户体感          ~1.3s
```

ANE 编码 0.49s 是 **硬件上限**——Apple M4 的 Neural Engine 处理 30s 音频窗口的最快速度。软件优化无法超越硬件。

### 6.2 已确认无收益的方向

| 优化方向 | 原因 |
|---------|------|
| V4 PCM 直传 | WAV 编解码仅 ~0.03s，非瓶颈 |
| 线程调优 | 瓶颈在 GPU/ANE，不在 CPU 线程 |
| 异步存档 | 存档 ~0.05s，收益 ~0.05s，复杂度大增 |
| 预分配缓冲区 | 微优化，收益 <0.01s |

### 6.3 用户体感已达可接受范围

1.3s 的处理时间对于 **15-20 秒的语音听写**，实时率 x12-15，属于"点按后自然等待"的范畴，不会引起烦躁感。对比原始版本的 3.0s（明显卡顿），提升已足够显著。

---

## 7. 潜在收益与取舍

以下优化方向经评估后放弃，记录供参考：

| 优化 | 预期收益 | 代价 | 取舍 |
|------|---------|------|------|
| **换 medium 模型**（770MB） | 编码 0.49s → **~0.25s**，E2E → **~1.0s** | WER 从 ~3.0% 升至 ~3.7% | **精度 vs 速度**，已测试并否决 |
| **流式转录**（边录边转） | 录音结束即出文字 | 重大重构，改变交互模型 | 复杂度 vs 收益 |
| **whisper 内置 VAD** | 减少静音段处理 | 需调参，可能误杀语音 | 与现有 RMS 过滤重叠 |
| **换 small 模型**（466MB） | 编码 0.49s → **~0.15s**，E2E → **~0.8s** | WER 从 ~3.0% 升至 ~5.3% | 精度下降明显，不推荐 |
| **Metal shader 预热** | 减少首次启动 ~1.8s | 无需代码改动 | 仅影响首次启动 |
| **Rust 重写** | ~0% | 重写整个项目 | **90% 时间已在 C++（whisper.cpp）** |

---

## 8. 文件清单

### 项目文件

| 文件 | 说明 |
|------|------|
| `src/transcription/local_whisper.py` | 主转录模块，CoreML + pywhispercpp 双后端 |
| `src/audio/recorder.py` | 录音器，附加 PCM 数据 |
| `main.py` | 主循环，Job 队列支持 PCM 直传 |
| `.env` | 配置项（模型路径、RMS 阈值、线程数等） |

### 外部构建产物

| 文件 | 说明 |
|------|------|
| `/Users/hughguan/whisper-coreml/whisper.cpp/build/libcoreml_wrapper.dylib` | CoreML C 包装库 |
| `/Users/hughguan/whisper-coreml/whisper.cpp/build/bin/libwhisper.dylib` | CoreML 编译版 whisper |
| `/Users/hughguan/whisper-coreml/whisper.cpp/build/bin/libwhisper.coreml.dylib` | CoreML 桥接库 |

### 模型文件

| 文件 | 大小 | 位置 |
|------|------|------|
| `ggml-large-v3-turbo.bin` | 1.5 GB | `~/Whisper-Input-Next/models/` |
| `ggml-large-v3-turbo-encoder.mlmodelc` | 1.2 GB | `~/Whisper-Input-Next/models/` |

### 文档

| 文件 | 说明 |
|------|------|
| `docs/optimization-summary.md` | 本文件 |
| `docs/hallucination-filter.md` | 幻觉过滤实践 |
| `docs/asr-backend-hybrid.md` | **Hybrid 本地 ASR（短句 Qwen3 / 长句 Whisper）** |
| `docs/autostart-setup.md` | 开机自启 + 异常恢复设计 |

---

## 9. 本地 ASR 后端演进（2026-12-30）

延迟优化到位后，瓶颈变成**准确率**（中文同音词、专有名词）。依次试了
SenseVoice-Small、Qwen3-ASR-0.6B、Qwen3-ASR-1.7B(bf16)、int8、int4：

| 方案 | 内存 | 短句 | 中文术语 | 英文术语 | 结论 |
|---|---:|---:|---|---|---|
| Whisper large-v3-turbo (CoreML) | 1.7 GB | 1.5–1.7s | ⭐⭐ | ⭐⭐⭐ | 基线，保留备选 |
| SenseVoice-Small | 0.9 GB | 0.1–0.6s | ⭐⭐⭐ | ⭐ 差 | ❌ 英文术语崩 |
| Qwen3-ASR-0.6B | — | 0.3–1.7s | ⭐⭐⭐ | ⭐⭐ | ❌ 英文退化 |
| Qwen3-1.7B bf16 (MPS) | 6.0 GB | 1.47s | ⭐⭐⭐ | ⭐⭐⭐ | 内存太大 |
| Qwen3-1.7B MLX int8 | 2.55 GB | 1.04s | ⭐⭐⭐ | ⭐⭐⭐ | 折中 |
| **Qwen3-1.7B MLX int4** ← 当前 | **1.9 GB** | **0.4–0.9s** | ⭐⭐⭐ | ⭐⭐⭐ | ✅ 采用 |

最终：`LOCAL_ASR_BACKEND=qwen3`（Qwen3-ASR-1.7B MLX 4bit，内存 1.9GB），
Whisper 模型保留在磁盘可通过 `LOCAL_ASR_BACKEND=whisper` / `hybrid` 切回。

详见 **[docs/asr-backend-hybrid.md](asr-backend-hybrid.md)**。

---

## 10. 其他 2026-12 改动（稳定性 / 体验）

| 类别 | 内容 | 文档 |
|---|---|---|
| 幻觉防护 | RMS 能量门 + **有声帧占比门**（敲击/噪声不再变文本）+ 热词回显检测 + 纯标点结果丢弃 | `hallucination-filter.md` |
| 术语纠正 | `WHISPER_FIXES` 13 条（信仰评估→性能评估、千万三→千问三 等） | `asr-backend-hybrid.md` |
| 热词 | `QWEN3_HOTWORDS`（context bias，Lootus→Bluetooth），仅 ≥3s 录音注入 | 同上 |
| 命令归一化 | `slash quit`→`/quit`、`pi continue`/`pi dash c`→`pi -c`（含 π/py/PIE 变体） | 同上 |
| 快捷键永不失效 | 键盘回调全程 try/except；模型加载可运行时重试；失败给出下一步指引 | `autostart-setup.md` |
| 蓝牙麦克风自愈 | 无输入设备时自动跑 `fix-bt-mic`（断/重连 + 校验）；另有 shell 命令 | `autostart-setup.md` |
| 开机自启（外置卷 HOME） | 登录项 bootstrap + LaunchAgent 持久化构建 + 等卷脚本 | `autostart-setup.md` |
| 声音提示 | 开始 Tink(延 300ms) / 停止静音 / 完成 Hero / 错误 Basso / 警告 Purr；afplay 子进程 + 先杀上一个 | 本文件 §10 |
| 模型量化 | bf16 6.0GB → int4 1.9GB，精度差异仅标点/语气词级（6.9%） | `asr-backend-hybrid.md` §6.5 |
