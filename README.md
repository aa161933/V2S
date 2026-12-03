# V2S · 本地视频拆剧本工作台

把一段视频（或一段剧本）拆成分镜脚本，再往 H3 / Seedance / 即梦这些视频模型要的东西上靠。全程本地跑，不联网、不要账号、不花钱。

界面是一个本地网页，后端是 PowerShell + Python，模型用 llama.cpp 起的 gguf。双击 `启动.bat` 就在浏览器打开。

---

## 它能干什么

| 入口 | 干什么 |
|---|---|
| 拆视频 | 拖进视频，切镜头、抽关键帧、识别画面、转写台词，按人分开谁在说话，输出分镜表 |
| 配音台 | 一段段配音、拼成整条、导出 wav，可以挂声音参考做音色 |
| H3 提示词工坊 | 剧本 + 资产图 + 声音参考 → H3 官方六段式 / R2V 四段式 / 接龙骨 / 即梦 Seedance，四套规范随时切 |
| 打斗升级 | 一段潦草的打斗描述 → 三个方向的 15 秒时间码稿 + 一套底模/LoRA/采样器/步数 |
| 资产图反推 | 一张剧照 → 十一维拆解 + 可直接用的生图提示词 |
| 潦草变专业 | 一句话 → 能拍的分镜句 |

几个不那么明显但很关键的点：

- **时间码由程序给**。语言模型自己排 15 秒会写到 5 秒就收尾，所以拍表先切好，模型只往每行里填景别、运镜、动作、反馈，写漏的行程序补回去。
- **打斗稿有硬规则**。每拍必须写全「景别（起点→落点）+ 运镜 + 动作 + 反馈」，力度靠三笔账（位移 / 环境 / 代价），慢镜头、定帧、血腥、自造盔甲这些一律清掉。
- **双武器会被锁住**。原稿写「男主用剑，反派用铁棍」时，程序认下谁拿什么写进提示，出来后再按词距纠正"男主挥棍"这类错配。
- **H3 镜头覆盖会核一遍**。末镜没有结束时间、只排到一半、或者切成一秒一镜，都判不合格自动重写。
- **写手模型可切**。4B 快（十来秒），9B 准（慢一倍），带视觉模块的还能直接看图。

---

## 目录

```
V2S/
  启动.bat            双击入口（自己算路径，放哪都行）
  app/
    server.ps1        后端全部逻辑（HttpListener，UTF-8 BOM）
    index.html        前端单页（无框架、无外链）
    guides/           四套写作规范原文
      h3_ref.md       H3 官方六段式
      h3_10eros_r2v.md  R2V 四段式
      h3_chain.md     接龙长镜
      jm_seedance.md  即梦 Seedance 三段式
    *.py              转写 / 分人 / 配音 / 人声分离
  runtime/            ffmpeg、llama.cpp、python（自己放，不入库）
  models/             gguf 模型（自己放，不入库）
  work/ temp/ output/ 运行时产物（不入库）
```

## 跑起来要准备的

**模型和运行时都不进库**（`.gitignore` 已经挡掉了），仓库里只有代码和规范原文，十几兆。这些东西自己下，放到对应文件夹就行。

### 1. 运行时

| 东西 | 放哪 | 从哪下 |
|---|---|---|
| ffmpeg | `runtime\ffmpeg\ffmpeg.exe` | github.com/BtbN/FFmpeg-Builds/releases（下 `ffmpeg-master-latest-win64-gpl.zip`，里面 bin 里的 exe） |
| llama.cpp | `runtime\llama\llama-server.exe` | github.com/ggml-org/llama.cpp/releases（下 `llama-bXXXX-bin-win-cuda-x64.zip`，把整个目录里的 dll 一起放） |
| Python 3.12 | `runtime\python\python.exe` | python.org/downloads/windows（装的时候勾 Add to PATH，装完把整个目录拷过来） |

Python 这边要装几个包（转写、分人、配音用）：

```
pip install faster-whisper pyannote.audio soundfile numpy
```

### 2. 写手模型（放 `models\LLM\`）

一个 `.gguf` 加一个 `mmproj`（要识图就必须有 mmproj）。8G 显存能跑这些：

| 模型 | 文件大概多大 | 什么情况下用它 |
|---|---|---|
| **Qwen3.5-4B（Q4_K_M）** | 2.5G | 默认首选，代码里默认就找 `Qwen3.5-4B-Q4_K_M.gguf`。十几秒出一份六段式，结构完整 |
| Qwen3-4B-Thinking | 2.5G | 想让它多琢磨一会儿，慢一倍，逻辑题式的内容更稳 |
| Gemma-3-4B-it | 2.7G | 文风偏文艺，写氛围、写情绪比 Qwen 顺 |
| Qwen2.5-7B-Instruct（Q4_K_M） | 4.7G | 更听话、更少自己加戏，但上下文只能开 4096-8192，长稿容易断 |
| Qwen2.5-VL-3B / 7B（带 mmproj） | 2G / 4.7G | 专门用来看图、反推提示词。7B 在 8G 卡上要和写手模型二选一 |
| Ref2VA-9B（Q6_K + mmproj） | 7.2G + 0.6G | 出稿质量最高，慢一倍多，显存贴满。偶尔做高质量时切过去 |

下载入口（模型文件本身不走这个仓库，下面这些是公共镜像）：

- HuggingFace 搜索：`huggingface.co/models?search=Qwen3-4B-GGUF`
- 国内镜像（快得多）：`hf-mirror.com/models?search=Qwen3-4B-GGUF`
- 挑文件的时候认准两样：一个 `Q4_K_M.gguf`（或用着顺手的量化），一个 `mmproj-*.gguf`（视觉得用）

放好之后改 `server.ps1` 顶上的路径常量，或者直接在界面 H3 弹窗的模型下拉里切——下拉里没列出来的，照 `$script:H3Catalog` 里现有条目抄一条，改 `model` / `mmproj` 两个字段就行。

### 3. 语音

转写用 faster-whisper，模型第一次跑会自动下（`small` / `medium` 自己选，8G 卡 `medium` 够用）。

---

## 关于模型文件

GitHub 单文件限 100MB，仓库限 1GB 上下，这些 gguf 从 2G 到 20G，压根不适合放仓库里。所以本仓库只放代码，模型在你本机放，用上面那几个入口自己下。


## 已知的脾气

- **只能用 localhost 打开**。用 127.0.0.1 访问会 400，这是 HttpListener 的绑定问题，不是 bug。
- **8G 卡一次只能开一个模型**。写作模型和画面识别模型抢显存，切之前会互相让；点「♻ 释放显存」才彻底腾出来，跑 ComfyUI 之前记得点。
- **语言模型会自己加戏**。空镜里塞人影、编道具、写画幅比例、把百分数写成"六十 percent"——这些都靠程序后处理洗，纯提示词压不住。
- **打斗稿的语义质量看模型**。4B 在双武器 + 十几拍的稿子上仍会掉两三点（少一拍景别、把"格挡"写成"刺"），三版里挑最顺的改两句通常够用；要一次到位就切 9B。

## 说明

私人自用工具，写的时候只考虑一台 8G 显存的机器和一个人的工作流。没有配置界面，没有多用户，参数全在 `server.ps1` 里。看着改就行。
