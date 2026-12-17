# 本地听写实验版

旁人说话时，可以试试「只听我说（实验）」，它会参考你的声音，尽量压低旁人的声音，仍可能漏词或混入旁人的声音，也会额外消耗算力，不能用于身份认证

## 使用

1) 退出其他 CleanMyMic 实例，打开 `mac/build/CleanMyMic Local.app`，按系统提示授予麦克风权限
2) 在菜单的「麦克风」中选择实际使用的物理麦克风，留意「待用来源」和「实际来源」，固定选择耳机时，耳机断开会停用输入，自动选择模式可能改用其他麦克风
3) 结束听写和耳机试听，待状态显示待命后，自己在菜单顶部或「设置 → 降噪」第一项点击「录入 3 秒」，保持启动录入的页面打开，2 秒倒计时结束后在安静处独自朗读提示语
4) 录好后自动启用，在听写应用中选择 CleanMyMic，或将它设为 Mac 默认输入并让应用跟随系统默认输入，按下听写键后等约 1 秒或等状态显示「传输中」再开口，读完后稍等半秒再松开听写键

录入默认关闭，未经本人授权不要录入他人的声音，资料仅保留在内存中，不上传，退出应用后清空，离开启动录入的页面会取消正在进行的录入

启用期间普通降噪和耳机试听暂停，关闭该模式可恢复原设置，点击「清除」可清除录入资料，算力压力过高时可能出现丢帧提示

固定选择蓝牙耳机后，可在设置中勾选「耳机重连时恢复 CleanMyMic」，仅当断开前 Mac 默认输入是 CleanMyMic，且系统报告同一副耳机回来后 0.75 秒内默认输入切回该耳机，才纠正一次，重连瞬间手动选回同一副耳机无法区分，其他输入和之后的手动切换会保留

## 构建

以下命令均在仓库根目录运行，适用于 Apple Silicon 和 macOS 15 或更新版本，需已安装官方 v0.3.0 build 2 的 `/Applications/CleanMyMic.app` 和驱动

1) 按 [INSTALL.md](../INSTALL.md) 准备 v0.3.0 Recovery 到 `models/Recovery`
2) 从 [VoxLock 模型发布页](https://github.com/arbazsiddiqui/voxlock/releases/tag/sherpa-onnx-models) 下载 VoxLock 1.1.1，按 `mac/Sherpa/VoxLock-SHA256SUMS.txt` 中的文件名放入 `models/VoxLock`
3) 执行构建

```sh
mac/build-local.sh --voxlock "$PWD/models/VoxLock"
```

脚本检查原版签名、版本及模型，并校验 Recovery 和 VoxLock 文件，生成独立的 `mac/build/CleanMyMic Local.app`，不会覆盖原版，不需要重装驱动或重启，构建不会自动启动应用，本地版本未经过 Apple 公证，更新 ad hoc 构建后可能需要重新授予权限，默认不会注册开机启动

## 测试与回退

```sh
mac/test-local.sh
```

这会运行使用真实模型的自动测试，不启动应用、不访问硬件

需要检查虚拟麦克风接收端时，先在 Mac 输入中选择 CleanMyMic，确保运行命令的宿主已有麦克风权限，再运行以下命令，它会读取音频并报告接收情况，不能单独证明识别准确率

```sh
swift mac/diagnostics/reader.swift 10.5
```

macOS 26 或更新版本且已有中文语音识别资源时，可运行合成语音诊断，不访问麦克风

```sh
VOXLOCK="$PWD/models/VoxLock" mac/diagnostics/mandarin.sh
```

停止使用时先在菜单选择「还原输入」，退出 Local 后打开原版应用，检查系统和听写应用的输入选择，必要时在系统设置中选择原来的麦克风

## 实测与局限

用苹果本地中文转写对比三种输入，表中数值是错字、漏字和多字的合计，越低越好，只有旁人说话时只计算多出的字

| 场景 | 次数 | 目标字数 | 原声 | 普通降噪 | 只听我说 |
| --- | ---: | ---: | ---: | ---: | ---: |
| AISHELL-3 两人同时说 | 16 | 420 | 389 | 393 | 291 |
| AISHELL-3 只有旁人说 | 4 | 0 | 91 | 91 | 14 |
| AISHELL-3 只有自己说 | 4 | 105 | 50 | 51 | 57 |
| 两个合成男声混音 | 12 | 252 | 221 | 194 | 231 |

AISHELL-3 验证组共 4 人，每人用不同的句子做录入和听写，混音时旁人与目标人声等响或高 6 dB，数字格式差异也会计入编辑，以上结果不能代表微信或实地听写准确率

旁人干扰明显时可以试用「只听我说」，独自说话、声音相近或经常丢字时，建议关掉该模式，用同一句话对比普通降噪

普通降噪仍按 20 毫秒准备启动，常规短包的输出队列上限从 65 毫秒调到 110 毫秒，短暂停顿后能多保留一段声音，代价是可能暂时增加几十毫秒延迟，持续过载时两种模式仍可能丢字，看到丢失提示请核对听写内容

## 开发者复测

以下命令在仓库根目录运行，需要 macOS 26 或更新版本、已安装的 zh_CN 离线语音识别资源以及上述模型和 Recovery

```sh
CORPUS="default extra male" VOXLOCK="$PWD/models/VoxLock" mac/diagnostics/mandarin.sh
mac/diagnostics/simulate.sh
```

第一项使用合成语音，第二项模拟切换及 0、100、250、500 毫秒的尾部截断，均不访问真实音频硬件

以下两项分别下载 [公开 AISHELL-3 语料](https://www.openslr.org/93/)中开发组 8 人和独立验证组 4 人的样本，临时校验、使用和清理，不持久化下载的样本

```sh
mac/diagnostics/aishell.sh
AISHELL_SPLIT=validation mac/diagnostics/aishell.sh
```

使用本地中文语音识别，错漏和多字总数除以目标字数计算错误率，只有旁人声音的场景没有目标字数，以插入字数计，设备采集以及微信或其他听写引擎中的真实体验需要另测

```sh
PROFILE=all FRAMES=2000 ROUNDS=3 bash mac/bench-dsp/run.sh
python3 -B mac/bench-routing/run.py
```
