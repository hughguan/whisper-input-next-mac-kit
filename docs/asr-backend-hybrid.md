# 本地 ASR 后端：Qwen3-ASR-1.7B (MLX 4bit)（Hybrid 为备选）

> 最后更新：2026-12-30
> 机器：Apple M4 / 16GB / macOS 26
> 麦克风：WH-CH520（蓝牙 16kHz）

---

## 1. 为什么需要 Hybrid

重测了三套本地 ASR（同一批 30 条真实录音，中文为主 + 英文技术词）：

| 引擎 | 中文同音词 | 英文术语 | 短句延迟 | 长句延迟 |
|---|---|---|---|---|
| Whisper large-v3-turbo + CoreML ANE | ⭐⭐ 错得多 | ⭐⭐⭐ | 1.5–1.7s | **1.8–2.2s** ✅ |
| SenseVoice-Small | ⭐⭐⭐ | ⭐ **差** | **0.1–0.6s** | 0.3–1.0s |
| Qwen3-ASR-0.6B | ⭐⭐⭐ | ⭐⭐ | 0.3–1.7s | — |
| **Qwen3-ASR-1.7B** | ⭐⭐⭐ | ⭐⭐⭐ | **0.36–1.2s** ✅ | 2.9–6.4s ❌ |

**结论：没有单一模型同时赢。**

- **Qwen3-ASR-1.7B** 中文准确率完胜、短句也最快 —— 但它是自回归 LLM，**音频越长越慢**；
- **Whisper large-v3-turbo（CoreML ANE）** 固定 30s 窗口，**长句延迟恒定 ~2s**。

于是做「按时长路由」的 **Hybrid**。

---

## 2. 路由实测依据

下表是 **int4 量化之前**（bf16）的数据 —— 当时交叉点 ≈ 14–20s，所以先做了 Hybrid。
量化后（§6.5）4bit 提速约 2 倍，交叉点推到 **60s**，因此现在默认只用 Qwen3。

| 录音长度 | Qwen3-1.7B (bf16) | Whisper+CoreML | 胜者 |
|---:|---:|---:|---|
| 2.9s | **0.36s** | 1.50s | Qwen3 |
| 6.5s | **0.64s** | 1.50s | Qwen3 |
| 9.1s | **0.55s** | 1.70s | Qwen3 |
| 12.3s | **1.17s** | 1.70s | Qwen3 |
| 18.3s | 2.11s | **1.80s** | Whisper |
| 20.8s | 2.90s | **2.00s** | Whisper |
| 24.0s | 4.23s | **1.90s** | Whisper |
| 29.1s | 3.01s | **1.80s** | Whisper |
| 37.0s | 6.40s | **2.20s** | Whisper |

**4bit 之后的结论（2026-12-30 最终）**

| 时长 | Qwen3-4bit | Whisper | 胜者 |
|---:|---:|---:|---|
| 26.6s | 1.36s | ~1.8s | Qwen3 |
| 29.1s | 1.52s | ~1.8s | Qwen3 |
| 38.8s | 1.97s | ~2.1s | Qwen3 |
| 49.7s | 1.45s | ~2.6s | Qwen3 |
| 60s | 3.19s | 3.43s | 打平 |
| 90s | 6.04s | **3.89s** | Whisper |
| 120s | 7.13s | **4.82s** | Whisper |

→ **当前默认 `LOCAL_ASR_BACKEND=qwen3`**（单模型，内存 1.9GB）。
`hybrid` 仍可选：`HYBRID_LONG_SECONDS=60`，>60s 交回 Whisper。

---

## 3. 准确率实测对比（节选）

| 你说的话 | Whisper | **Qwen3-1.7B** |
|---|---|---|
| 性能评估 | ❌ 信仰评估 / 新年评估 | ✅ 性能评估 |
| 重复测试 | ❌ 创复测试 | ✅ 重复测试 |
| 术语纠正表 | ❌ 数语纠正表 | ✅ 术语纠正表 |
| 语音转录 | ❌ 美云转入 | ✅ 语音转录 |
| 精度问题 | ❌ 进度问题 | ✅ 精度问题 |
| GitHub CLI / fork / remote / push | ✅ | ✅ |
| K1 / K4 / K6 / Right Command | ✅ | ✅ |
| README Markdown file | ❌ ReadMeMarkdown | ✅ |
| by the way | ✅ | ✅ |

Qwen3 的唯一短板是**保留语气词（啊/呃）** → 已在后处理里自动清理。

---

## 4. 预置配置（`.env`）

```ini
# ---------- 后端选择 ----------
LOCAL_ASR_BACKEND=qwen3         # qwen3(当前) | hybrid | whisper
HYBRID_LONG_SECONDS=60          # 仅 hybrid 模式生效：超过 60s 走 Whisper

# ---------- Qwen3-ASR（hybrid / qwen3 用）----------
QWEN3_MODEL_DIR=/Users/hughguan/Whisper-Input-Next/models/qwen3-asr-1.7b-4bit
QWEN3_LANG=Chinese              # Chinese | English | auto | yue | ...
QWEN3_MAX_NEW_TOKENS=512        # 256 只够 ~60s；512 覆盖 ~2min 口述
# 热词（MLX hotwords 偏置，实测把 "Lootus" 纠正成 "Bluetooth"）
QWEN3_HOTWORDS=Qwen3-ASR,千问三,1.7B,Bluetooth,GitHub CLI,fork,remote,push,
CoreML,Agent,Whisper,SenseVoice,ASR,性能评估,重复测试,术语纠正表,Readme,Markdown,Hybrid

# ---------- Whisper（hybrid / whisper 用）----------
WHISPER_MODEL_PATH=/Users/hughguan/Whisper-Input-Next/models/ggml-large-v3-turbo.bin
# CoreML encoder 必须放在同目录（自动查找）：
#   /Users/hughguan/Whisper-Input-Next/models/ggml-large-v3-turbo-encoder.mlmodelc

# ---------- 公共后处理 ----------
WHISPER_RMS_THRESHOLD=0.001     # 静音/幻觉过滤（能量低于此值直接跳过）
WHISPER_PROMPT=以下是一段普通话，请正确断句并加上标点符号。常见词汇：性能评估、性能测试、…
WHISPER_FULLWIDTH_PUNCT=true    # 中文相邻半角标点 → 全角
# 术语纠正表（听写误识别兜底）: 错=对;错2=对2
WHISPER_FIXES=信仰评估=性能评估;创复测试=重复测试;创世测试=重复测试;创福测试=重复测试;
美云转入=语音转入;评字测试=性能测试;千万三=千问三;千万山=千问三;千文三=千问三;
千问山=千问三;一点GB=1.7B;一点七B=1.7B;一点七=1.7
```

### 模型文件（仅保留在用，共 4.2GB）

| 文件 | 大小 | 用途 |
|---|---:|---|
| `models/ggml-large-v3-turbo.bin` | 1.5 GB | Whisper 权重 |
| `models/ggml-large-v3-turbo-encoder.mlmodelc` | 1.2 GB | CoreML ANE encoder |
| `models/qwen3-asr-1.7b-4bit/` | 1.5 GB | Qwen3-ASR-1.7B **MLX int4 量化** |

> 已删除的试验模型：`ggml-medium.bin`、`ggml-small.bin`、`qwen3-asr-0.6b`、`~/.cache/sensevoice`、`qwen3-asr-1.7b`(bf16)、`qwen3-asr-1.7b-8bit`

---

## 5. 处理链路

```
Ctrl+F 录音 → PCM (16k) → [RMS < 0.001 ? 丢弃]
        → Hybrid 路由
            ├─ ≤20s → Qwen3-ASR-1.7B (MPS fp16, context 热词)
            └─ > 20s → Whisper large-v3-turbo (CoreML ANE)
        → 去语气词（啊/呃/嗯）
        → 全角标点归一化
        → 术语纠正表（WHISPER_FIXES）
        → 命令归一化（"slash quit"→"/quit"、"pi continue"/"pi dash c"→"pi -c")
        → 粘贴到光标
```

任一引擎失败会自动回退到另一个（日志：`Hybrid: Qwen3 转录失败，尝试另一个`）。

---

## 6. 运行与切换

```bash
# 查看当前后端
grep LOCAL_ASR_BACKEND .env

# 切换（改完必须重启）
sed -i '' 's/^LOCAL_ASR_BACKEND=.*/LOCAL_ASR_BACKEND=hybrid/' .env
launchctl kickstart -k gui/$(id -u)/com.whisper-input-next.kit

# 日志确认
grep -E "Hybrid 就绪|Hybrid:" logs/launchd.err.log | tail
# → Hybrid 就绪: Qwen3=✅ Whisper=✅ 阈值=20s
# → Hybrid: 4.7s → Qwen3
# → Hybrid: 15.5s → Whisper
```

### 资源占用

| 项 | 数值 |
|---|---|
| 启动加载 | Qwen3(MLX 4bit) 3.0s + Whisper(CoreML) 2.2s（仅启动一次） |
| 常驻内存 | **footprint 3.64 GB**（Qwen3-4bit 1.73 + Whisper 1.67 + python 0.3）|
| 短句（≤20s） | 0.4–1.7s |
| 长句（>20s） | ~2s 恒定 |

---

## 6.5 Qwen3-ASR 量化选型（2026-12-30）

为压低 6GB 的内存占用，试了 MLX int4 / int8 量化（同批 12 条录音）：

| 格式 | 磁盘 | 内存 (footprint) | 加载 | 中位延迟 | 相对 bf16 差异 |
|---|---:|---:|---:|---:|---:|
| bf16 (qwen-asr, MPS) | 4.4 GB | 6.03 GB | 14.1s | 1.47s | — |
| 8bit (MLX) | 2.3 GB | 2.55 GB | 2.3s | 1.04s | 7.2% |
| **4bit (MLX)** ← 采用 | **1.5 GB** | **1.73 GB** | **1.4s** | **0.80s** | **6.9%** |

- 差异几乎全是标点/语气词级别的随机波动，非系统性退化；关键术语
  （性能评估 / 术语纠正表 / GitHub CLI / fork / remote / push / K1 / Right Command）
  在 4bit 下**全部正确**
- 结果：**Hybrid 总内存 7.9 GB → 3.64 GB**，短句延迟 0.9s → 0.8s

## 7. 备选方案与弃用原因

| 方案 | 弃用原因 |
|---|---|
| SenseVoice-Small | 英文术语差（`GitHub CLI`→`giHub CI`、`fork`→`fk`）|
| Qwen3-ASR-0.6B | 英文同样退化（`Bluetooth`→`小兔子`、`by the way`→`白德威`）|
| Whisper large-v3（full）| 解码器 32 层，速度 ~2–3x 慢，收益不及 Qwen3 |
| 云端 Doubao Seed-ASR | 混说最强但按量付费（项目已内置接入，需要 API Key）|
| 只用一个模型 | 短句/长句无法兼得（见 §2 数据）|

---

## 8. 当前状态（2026-12-30 最终）

- **后端**：`LOCAL_ASR_BACKEND=qwen3`（Qwen3-ASR-1.7B MLX 4bit + 热词 + 预热）
- **内存**：footprint **1.9 GB**（Hybrid 时为 3.7 GB）
- **模型**：Qwen3 4bit 1.5GB + Whisper 2.7GB（**保留备切换，当前不加载**）
- 切换回 Hybrid：`LOCAL_ASR_BACKEND=hybrid` → 重启（零其它改动）
