# Strata + Qwen4-35B-A3B 甜品级参数调优记录（32G + RTX 3060 12G）

> 实测机器：i5-13600KF（6P+8E / 20 线程）+ 32 GB DDR + RTX 3060 12 GB + Win11
> 引擎：Strata 0.2.29（build 0.1.77，q4_lite shape）+ `GSQ-RCO-IQ3_XXS`（3.25 BPW，含 21.8 GB n-gram 表）
> 测试日期：2026-12-10

## 1. 怎么测的

每次改动都「停引擎 → 冷启动 → 先热身一次 → 再连测 2~3 次」，用 `/v1/chat/completions` 返回体里的
`timings` 字段读真实数字（`strata` 兼容 llama.cpp 的 timings 格式）：

- **prefill tok/s**：全新（不命中 conversation cache）的长提示，约 9.5K / 12K / 47K tokens；
- **decode tok/s**：`reasoning_effort=high`、生成 350 tokens 的持续输出速度；
- 同时记录 `draft_n_accepted/draft_n`（MTP 草稿接受率）、可用物理内存、显卡剩余显存。

复测脚本：`tools/bench-strata.ps1`（需要模型已在 8080 上服务）。

## 2. 基线（改动前）

| 项目 | 数值 |
| --- | --- |
| 冷 prefill（9.5K~17K 提示） | 1,800~1,860 tok/s |
| decode（10K 上下文） | 105~118 tok/s |
| 长上下文 decode（100K 提示） | 112 tok/s |
| MTP 草稿接受率 | 78~88% |
| 显存专家缓存 | 5,488 槽（6.04 GiB），请求结束后仅剩 ~500 MiB 空闲 |

也就是说：**原参数已经接近这台机器的上限**，能抠出来的是稳定性与「别踩坑」，而不是数量级提升。

## 3. A/B 矩阵（同一台机器，同一套测法）

| 变体 | 关键改动 | prefill | decode | 显存专家槽 | 结论 |
| --- | --- | --- | --- | --- | --- |
| BASE | 256k / `vram_reserve 512` | 1,860 | 117.6 | 5,488 | 快，但只剩 ~500 MiB 显存 |
| A | 128k + `vram_reserve 960` | 1,860 | **88.0** | 5,089 | ❌ 掉 25%：缓存槽变少 → CPU 专家池拥塞 → `pcie_frac` 自适应飙到 0.90 |
| C | 128k + `vram_reserve 512` | 1,808 | 117~123 | 5,326 | ✅ 快，显存余量 ~690 MiB |
| D | 128k + `vram_reserve 768` | 1,740~1,825 | 104~123 | 5,309 | ✅ 快且显存余量 ~950 MiB（**最均衡**） |
| E | D + `STRATA_PREFILL_CPU_SHARE_MAX=8192` | 1,872~1,886 | 116~120 | 5,309 | 仅 +4% prefill，收益不值 |
| F | D + `--pool-cores` 13 线程 | 1,852~1,879 | **75~89** | 5,140 | ❌ 内存带宽争用，比默认 9 线程更慢 |
| G | D + `--draft-tokens 5`（MTP 深度） | 1,798~1,852 | 105 | 5,056 | ❌ 验证缓冲吃显存 → 槽变少，解码反而降 |
| K | 128k + `vram_reserve 768` | 1,792~1,813 | 105~118 | 5,309 | ✅ 最终选型 |
| L | 256k + `vram_reserve 768` | 1,772~1,792 | 109~122 | 5,144 | 与 128k 同速，但多占 0.7 GiB 内存 |
| M | 128k + `vram_reserve 512` | 1,563~1,807 | 110~123 | 5,480 | 长上下文略快，显存余量最紧 |

调试期间的真实引擎日志证据（`strata logs --follow`）：

```
# 配置 A（vram_reserve 960）：CPU 专家池崩掉
strata serve: PCIe share: the CPU pool takes 244 us per missed expert (4.8 GB/s of expert bytes),
              the link 24.1 GB/s -> pcie_frac 0.85 (was 0.80; ...)
# 最终配置：CPU 专家池健康
strata serve: PCIe share: the CPU pool takes 51 us per missed expert (23.4 GB/s of expert bytes),
              the link 24.1 GB/s -> pcie_frac 0.40 (was 0.45; ...)
```

## 4. 结论：甜品级参数

```
--context 128k              # 与 Pi-Agent 的 contextWindow 对齐；128k/256k 实测同速，128k 更省内存、缓存槽更多
--kv q4_0                   # 4bit 弹性 KV
--vision off                # 要用截图就换 --vision cpu（多占约 0.9 GiB 内存）
--parallel 1                # 单人用
--mtp on                    # ★ 必须显式开：引擎对 ≤12G 卡默认 auto=关，关掉 decode 只有 ~75 tok/s
--effort high
--set prefill=auto          # 引擎在 12G 卡上自动选 8192（更大反而挤掉热专家槽）
--set conversation_cache_mib=512
--set conversation_cache_min_free_mib=2560
--set ram_keep_gib=0
--set vram_reserve_mib=768  # ★ 本机最关键的甜点值：512 太紧、960 触发 pcie_frac 崩溃
--set STRATA_RAM_KEEP_GIB=0
--set STRATA_RESIDENT_HEADROOM_GIB=2
```

**不要加**：`--pool-cores`、`--draft-tokens`（两者实测都更慢）。

结果：冷 prefill ≈ **1,850 tok/s**，decode ≈ **105~123 tok/s**，47K 长提示仍 ≈ **105 tok/s**，
显存常驻余量 ≈ **1.0 GiB**（Windows 不会把显存换出）。

## 5. 开机前的一条硬性经验

引擎的 MoE 专家驻留区（expert arena）会吃掉「可用内存 − 保留」的绝大部分：实测可用 23 GB → 装载 11.3 GiB arena；
可用内存掉到 16 GB 以下时会退回「从文件读专家」模式（decode 掉到 30~60 tok/s）。
所以**启动前可用物理内存 ≥ 20 GB** 是这台机器的及格线（`qwen4-Q3.ps1` 已内置门禁提示）。

## 6. Pi-Agent 侧的对齐项

`~/.pi/agent/models.json`（本仓库模板：`plugins/pi/models.json`）：

| 字段 | 值 | 原因 |
| --- | --- | --- |
| `contextWindow` | `131072` | 与引擎 `--context 128k` 对齐，避免提前压缩上下文 |
| `maxTokens` | `32768` | 引擎实际输出上限（思考预算 24576 + 回答） |
| `input` | `["text"]` | 与 `--vision off` 一致；要用图片需同时改 `--vision cpu` |
| `thinkingLevelMap` | `off: off`、`medium: high` | 引擎只认 `off/low/high/xhigh`，没有 `medium` |

想进一步省时间：Pi 里按 `shift+tab` 把 thinking 调到 `low`（`low` 与 `high` 在简单任务上差别很小，
在难题上 `high` 更稳）。实测 `reasoning_effort=off` 时为 0 思考 token、`low/high` 正常思考。
