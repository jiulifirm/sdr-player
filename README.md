# SDR Player

macOS 原生的**软件收音机**，专为 **RTL-SDR Blog V4** 设计，覆盖设备支持的全部频率：**0.5 MHz – 1766 MHz**。

![SDR Player 分屏星图与实时频谱](docs/screenshot.png)

![WorldWind 4K 全屏三维地球仪](docs/worldwind_globe.png)

## 功能

- **全频段**：0.5–28.8 MHz 短波（V4 内置上变频，驱动自动切换）+ 28.8–1766 MHz 甚高频/特高频
- **解调模式**：WFM（立体声，19 kHz 导频锁相）、NFM（可滤除 CTCSS 亚音）、AM、USB、LSB、CW
- **双引擎三维地球工作台（支持「频谱 / 分屏星图 / 全屏地球」一键切换）**：
  - **太空轨道模式（WorldWind 级 3D PBR 地球仪）**：内置 4K NASA Blue Marble 日间卫星底图、4K NASA Black Marble 全球城市夜景灯光、2K 全球地形起伏法线、海洋镜面反光遮罩、动态云层、瑞利散射大气光晕与 4K 银河深空背景；按实时天文太阳赤纬/时角渲染**真实日夜晨昏线与黄昏散射带**，叠加全星座 3D 卫星点选、三维轨道飘带、星下点波束与地面视距覆盖圈，支持 **`-60…+360` 分钟星历时间轴推演**
  - **实景地图模式（Google Earth 式 3D 街道级缩放）**：基于原生 3D 高程卫星混合底图，可从外太空整球视角无级缩放至城市街道、机场跑道与建筑地貌，实时叠加跨日界线地面轨迹与信号覆盖圈
- **频谱 + 瀑布图**：Metal GPU 渲染；点击信号即可调谐；支持滚轮缩放与平移；叠加显示频段规划和书签
- **收音机式频率显示**：鼠标悬停在某一位上滚动滚轮即可调谐，也可以直接输入 `98.2M`、`7074k`、`145.8`
- **智能信噪比静噪 & 温和型 AGC**：按实时底噪自动计算信道 SNR，空载频道默认静音守听；关闭静噪时 AM/SSB/CW 采用带底噪门限的温和 AGC，避免空频道白噪音刺耳
- **一键搜台 & 频段巡航扫描**：利用宽带 FFT 加速跳频，支持 `⏮ / ⏭` 自动搜下一台，以及在航空、火腿、对讲等间歇频段自动巡航、遇信号停靠守听（自动过滤 28.8 MHz 晶振谐波）
- **卫星过境预报 & 自动多普勒跟踪**：内置 SGP4 轨道外推引擎、**头顶天空极坐标过境雷达图**、开普勒六根数面板与自定义 TLE 导入，支持从 CelesTrak 一键更新星历并按 1 Hz 实时修正多普勒频移
- **内置 SSTV 太空传图实时解码器**：自动识别 VIS 同步头，支持国际空间站 ISS（`PD120` / `PD180`）及短波/超短波主流制式（`Martin M1/M2`、`Robot 36`）逐行画出彩色图像并导出 PNG，附带一键太空测试图演示
- **卫星与特殊信号分类提示**：在预设列表中明确区分 `语音`、`SSTV 传图`、`数字云图（QPSK/BPSK）` 与 `数据/信标`，并在非语音信道顶部给出接收与解码指引
- **内置中国频段预设**：广播（中波、短波各米波段、调频）、BPM 授时、航空、航海、业余无线电（160 m – 70 cm）、卫星（Meteor、ISS、Inmarsat、铱星）、公众对讲机、ISM
- **设备控制**：采样率、射频增益/自动增益、PPM 校正、Bias-T（开启前二次确认）
- **S 表、书签、录音**：实时 SNR 指示，音频录为 WAV，原始 IQ 录为 `.cu8`

## 安装与运行

需要 macOS 14+、Apple Silicon 或 Intel Mac。只需 Xcode Command Line Tools，**不需要安装 Xcode**。

```bash
brew install librtlsdr pkgconf
git clone https://github.com/jiulifirm/sdr-player.git
cd sdr-player

./scripts/bundle.sh                 # 生成 build/SDR Player.app
open "build/SDR Player.app"         # 或 cp -R "build/SDR Player.app" /Applications/
```

开发时可以直接运行：`swift run -c release sdr-player`

> 运行前请关闭 Gqrx、rtl_test 等其他占用 RTL-SDR 的程序。

## 快捷键

| 操作 | 快捷键 |
| --- | --- |
| 开始 / 停止 | ⌘R |
| 按步进调谐 | ⌘← / ⌘→（焦点在频谱上时直接按 ← / →） |
| 向前 / 向后自动搜台 | ⌘[ / ⌘] |
| 频段巡航扫描 / 停止 | ⇧⌘S |
| 切换模式 WFM / NFM / AM / USB / LSB / CW | ⌘1 – ⌘6 |
| 放大 / 缩小频谱 | ⌘= / ⌘−，或 ⌘ + 滚轮，或触控板捏合 |
| 收藏当前频率 | ⌘D |
| 录制音频 | ⇧⌘R |
| 静音 | ⌘M |

频谱区鼠标操作：单击或拖动调谐，滚轮按步进调谐，⌘/⌥ + 滚轮缩放，触控板横向滑动平移。

## 架构

```
RTL-SDR (librtlsdr 异步读取)
  └─ u8 IQ ─▶ DSP 线程
       ├─ FFT (vDSP, Blackman-Harris) ──────────────▶ 频谱 / Metal 瀑布图
       └─ NCO 移频 ─ FIR 抽取 ─▶ 240 kHz 中频
            ├─ WFM：鉴频 ─ 导频带通 + PLL ─ L±R ─ FIR↓5 ─ 50 µs 去加重 ─▶ 48 kHz 立体声
            └─ 窄带：FIR↓5 信道滤波 ─▶ 48 kHz ─ NFM / AM(包络+AGC) / SSB·CW(复数带通+AGC)
                                                     └─▶ AVAudioEngine
```

| 目录 | 内容 |
| --- | --- |
| `Sources/CRtlSdr` | librtlsdr C 模块映射（通过 pkg-config 查找） |
| `Sources/SDRCore` | 设备封装、DSP 链、解调器、频段规划，不依赖 UI |
| `Sources/SDRPlayer` | SwiftUI 界面、Metal 瀑布图、音频输出 |
| `Sources/SDRSelfTest` | DSP 自测：用合成信号驱动完整接收链并校验输出 |

## 测试

```bash
swift run -c release sdr-selftest                  # 40 项 DSP / SSTV / SGP4 星历与太阳晨昏线校验
swift run -c release sdr-selftest --device 98.2    # 真机接收一个调频台
swift run -c release sdr-selftest --hardware       # 真机：19 个频点全频段扫描、4 档采样率、IQ/WAV 录制、连续启停

./scripts/bundle.sh
"build/SDR Player.app/Contents/MacOS/sdr-player" --ui-test /tmp/sdr-ui   # 界面自动化测试（51 项，静音运行，输出截图）
```

## 路线图

- [x] 频段扫描器与智能信噪比静噪（自动停在有信号的频点）
- [x] 3D 地球仪星历过境预报、多普勒自动跟踪与 SSTV 太空传图解码
- [ ] Meteor-M LRPT 数字云图直接解包
- [ ] RDS 电台名 / 文字信息
- [ ] ADS-B 航班解码、433 MHz 传感器解码

## 许可证

[MIT](LICENSE)
