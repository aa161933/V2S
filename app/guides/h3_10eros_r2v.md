# H3 / 10Eros 多参考提示词规范（只做 R2V）

适用范围：MiniMaxH3ReferenceToVideo（ref2va 链路），参考图 1~9 张。
不覆盖：T2VA 文生视频、I2VA 单图、FL2VA 首尾帧、L2VA 尾帧。

底模都吃同一套提示词——官方 ref2va int8、10Eros beta5/beta6/beta7、HyperFlow Flash 的文本编码器都是 Qwen3-VL 32B，条件层结构没变。换模型不用换提示词写法，只换参数。

## 核心：R2V 只认这一种结构

```
<逐张参考角色声明 + 保留标记>      ← 必填，第一行永远是它
<空行>
integrated_multimodal_description: [Shot 1] ... [Shot 2] At 00:03.500 ...
overall_soundscape: ...
non_diegetic_music: ...
```

四段缺一不可，后两段没内容也必须写 `N/A`。正文全英文，只有台词原文和画面里的屏幕文字保留原语言。

## 首行怎么写（R2V 最容易翻车的一步）

逐张声明「这张图干什么用」，再打保留标记：

| 角色 | 写法 |
|---|---|
| 人物身份 | `is the identity reference for the woman: face, hairstyle and outfit must stay consistent` |
| 画风 | `is the visual style reference only: 2D anime, cel shading, cool palette` |
| 场景 | `is the scene reference, this interior and its lighting` |
| 服装 | `is the outfit reference only, do not copy the face` |
| 动作/运镜（视频参考） | `is the motion and camera reference only, copy movement and camera path` |
| 打斗双人 | 两个人物各一条 identity，都要 `fully_preserved` |

保留标记：`fully_preserved`、`partially_preserved`（配 `for style only` / `for clothing only`）。
音频参考：`fully_copy` / `partially_copy` / `reference` / `weak_reference`。

铁律：参考图不是第一帧，它只是身份/外观参考。要它当开场画面必须明写。

## 转化流程

1. 数参考图，按接线顺序编号：`ref_image_0` = `<Picture 1>`，最多到 `<Picture 9>`
2. 每张指派角色写进首行并标保留范围。用户没说用途时按「第一张身份、第二张画风」默认
3. 拆三段：画面（含运镜与动作）、环境声、配乐
4. 补时间轴：`[Shot 1]` 从 0.00s 起，后续 `At 00:03.500, the camera cuts to...`，单点时间码，落在总时长内
5. 改写英文，动作和运镜写具体（`camera follows at shoulder height, slight handheld drift`），不写抽象词
6. 清洗负面表述：CFG 1.0~1.5 无负面分支，删掉「不要模糊」「别变形」，改成正着说

## 硬规则清单（每次交付前逐条过）

- 首行逐张指派角色，不能只写「参考这张图」
- 编号从 1 起，顺序严格等于接线顺序
- 多分格图单独写 `<Picture N>`，分镜里指向具体分格
- 台词放 `<d>` 标签，说话人写 `(S1)`、`(S2)`；屏幕文字用双引号逐字保留原语言
- 时间码写单点不写区间；景别或角度微调不算新镜头，用运镜表达
- 不写负面词，不写分辨率和时长（那是节点参数）
- `overall_soundscape` 写环境声与音效（1~4 句），`non_diegetic_music` 只写配乐（1~3 句），没有写 `N/A`

## 打斗/特效场面三条铁律

1. 特效必须锚在接触点：`a radial shockwave bursts outward from the contact point`，不写 `energy around his body`
2. 写形态不写禁令：要"薄刃状能量弧"就写 `a thin sharp-edged energy arc`，别写「不要糊光块」
3. 一步一爆发：一次只写 1~2 个动作 + 1 个特效。8 步 turbo 下信息堆多了必糊

## 中英对照速查（英语不好直接照抄）

| 你想说 | 英文照抄 |
|---|---|
| 这张是男主长相 | `is the identity reference for the man: face, hairstyle and outfit must stay consistent` |
| 只借画风 | `is the visual style reference only` |
| 只要这套衣服 | `is the outfit reference only, do not copy the face` |
| 全保留 | `is fully_preserved` |
| 只保画风 | `is partially_preserved for style only` |
| 3 秒切镜 | `At 00:03.000, the camera cuts to` |
| 镜头跟拳 | `the camera tracks the fist at chest height, slight handheld shake` |
| 冲击波从接触点爆开 | `a radial shockwave bursts outward from the contact point` |
| 火花沿刀锋飞散 | `sparks travel along the blade edge and scatter into the air` |
| 能量条带沿腿弧线 | `a ribbon of white energy traces the arc of the leg` |

## 成品示范（长度、句式、颗粒度照这个来）

```
<Picture 1> is the identity reference for the woman: face, hairstyle and outfit must stay consistent, fully_preserved. <Picture 2> is the identity reference for the man: face and outfit must stay consistent, fully_preserved. <Picture 3> is the visual style reference only: 2D anime, cel shading, cool palette, partially_preserved for style only. <Audio 1> is the voice-timbre reference for the woman (S1), reference only, do not copy the signal.

integrated_multimodal_description: [Shot 1] At 00:00.000, a wide shot of a rain-soaked ancient courtyard at night, built on the interior lighting and stone textures of <Picture 3>. The woman (S1), matching <Picture 1>, stands under a wooden corridor in a wet pale-cyan dress, her hair plastered to her cheek, looking up at the man (S2), who matches <Picture 2> and holds a black umbrella. The camera pushes in slowly at chest height with a slight handheld drift. Rain streaks through the frame and splashes on the steps. The woman (S1) says, <d>[Chinese] 你当真要走？</d> using the soft, breathy timbre referenced from <Audio 1>. [Shot 2] At 00:04.500, the camera cuts to a medium shot of the man (S2) from behind, umbrella tilted against the rain. He stays still for two seconds, then extends the umbrella toward her and walks out into the downpour, coat darkening as he goes. No dialogue in this shot. [Shot 3] At 00:09.000, the camera cuts to a close-up of the woman's hand gripping the umbrella handle, knuckles pale, water running down her wrist and dripping off her fingertips. The camera holds with a slow drift to the right. No dialogue in this shot.

overall_soundscape: Dense rain drumming on wood and stone, water dripping steadily from the eaves, one low gust of wind under [Shot 2].

non_diegetic_music: A slow solo erhu line with long rests, entering under [Shot 2] and fading out before the final cut.
```

## 常见错误（别犯）

- 只写「参考图 1 是女主」，没写保留范围和保留标记 → 首行不合格
- 用 `[Shot 1] 00:00-00:04.5` 这种区间时间码 → 必须单点
- 正文里冒出中文形容词、形容词堆砌（`very beautiful cinematic stunning`）→ 只写看得见的东西
- 把台词写成旁白、或几个人共用一个 `(S1)` → 一人一个编号
- 后两段留空不写 `N/A` → 必须写
