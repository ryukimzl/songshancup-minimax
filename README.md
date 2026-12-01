# songshancup-minimax
## 更改内容：
#### 仓库: InfiniCore
 链接: https://github.com/InfiniTensor/InfiniCore                   
 基线分支/提交: minimax-h3 / f32e2fbb2a9b2ca912b5711f4f3836c403196a74
 本队改动: InfiniCore.patch
 改动范围: 算子接口与运行时适配、海光 MHA 注册修复、九齿构建桥接、RoPE 生命周期修复
#### 仓库: InfiniLM
 链接: https://github.com/InfiniTensor/InfiniLM
 基线分支/提交: minimax_h3 / 65deb91f840ebaef752d028fad2f3217ce0950f4
 本队改动: InfiniLM.patch
 改动范围: MiniMax-H3 FL2A 接入、Qwen3-VL 条件编码、H3 Transformer、AdaLN 数值对齐、流/生命周期修复
#### 仓库: 九齿 NineToothed
 链接: https://github.com/InfiniTensor/ninetoothed
 基线分支/提交: master / f64a6de566aa1c7321aed92edb9285690cbf3c66
 本队改动: ninetoothed.patch
 改动范围: CUDA C 源码后端、gfx936 目标、sigmoid、二值 max/min、Triton 可选化
#### 仓库: ntops（九齿算子库
 链接: https://github.com/InfiniTensor/ntops
 基线分支/提交: master / 82cba6cf2200919b5d12c86adbea60cbfb516040
 本队改动: ntops.patch
 改动范围: median 算子的 Triton 可选导入修复
补丁清单位于 初赛/工程源码/附件/patches/，对应关系见 patch-manifest.json。
## 输出位置

| 内容                        | 路径                                                                           |
| ------------------------- | ---------------------------------------------------------------------------- |
| 生成的视频                     | `工程源码/结果/本次运行/result.mp4`                                                    |
| 评测结果                      | `工程源码/结果/本次运行/evaluation.json`、`evaluation.log`                              |
| 规格/配置/日志                  | 同目录 `specifications.json`、`config.json`、`generation.log`                     |
| 原始运行归档                    | `${IFAB_AFS_HOME}/fl2va-r10-submission/songshan/fl2va-output-<14位时间>.tar.gz` |
| `bash run.sh check` 的比较输出 | `工程源码/结果/本次评测/official-comparison.log`                                       |
| check 的调用身份与两视频指纹         | `工程源码/结果/本次评测/comparison-invocation.json`                                    |
## 嵩山杯 MiniMax-H3 FL2VA 决赛

初赛与决赛共用同一套 12 个 r10 离线包。克隆仓库后，从现有 Release 获取同名文件并放入 `决赛/离线依赖/`，或按依赖清单使用平台个人 AFS 中已有的文件。
### 海光八卡复现

1. 将 `决赛/` 放到个人 AFS，并准备离线依赖。
2. 首次按顺序执行以下命令。
```bash
cd "${IFAB_AFS_HOME}/决赛"
bash ./run.sh build-core
bash ./run.sh build-lm
bash ./run.sh native
```

Core 和 LM 在新平台的实测构建时间约为 59 分钟和 9 分钟。

统一首帧为 `sample_first_frame.jpg`，提示词为 `A dog falls asleep`。本次验证使用 seed 42、50 步、768×928、124 帧和 24 fps。模型默认目录为 `/public/home/aclsylqidf/shared/MiniMax-H3`。

本次输出在 `决赛/工程源码/结果/本次运行/`，包含 `result.mp4`、`运行.log`、`generation.log`、`evaluation.json` 和 `evaluation.log`。原始归档在 `${IFAB_AFS_HOME}/fl2va-r10-submission/songshan/`。可用 `bash ./run.sh check` 重评已有视频。
### 已验证结果

模型入口端到端为 **512.848 秒**，其中 H3 为 **410.987 秒**。与同配置自跑 PyTorch 参考比较，平均 SSIM 为 **95.7580%**。

## 嵩山杯 MiniMax-H3 FL2VA 初赛
### 复现指令

统一输入图片：`sample_first_frame.jpg`
统一 FL2VA Prompt："A dog falls asleep"

1、将整个初赛文件夹上传到个人AFS的根目录。例：个人目录/初赛。
（复现完成后个人目录下会输出fl2va-r10-submission文件夹。）
2、下载 Release 上的 12 个离线包，放入 `个人目录/初赛/离线依赖`（资源名与文件名一致，无需改名）。
3、申请独占 8 卡的资源，打开终端执行如下命令。
```bash
# 进入工作目录
cd $IFAB_AFS_HOME/初赛
# 构建 InfiniCore 及配套绑定
bash run.sh build-core
# 构建 InfiniLM 及配套 SDK 绑定
bash run.sh build-lm
# 生成视频并评测
bash run.sh native
# 只比较已有视频
bash run.sh check
```
