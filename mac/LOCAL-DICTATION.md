# 本地听写实验版

旁人说话时，可以试试「只听我说（实验）」，它会参考你的声音，尽量压低旁人的声音，仍可能漏词或混入旁人的声音，也会额外消耗算力，不能用于身份认证

## 使用

1、退出其他 CleanMyMic 实例，打开 `mac/build/CleanMyMic Local.app`，按系统提示授予麦克风权限
2、在菜单的「麦克风」中选择实际使用的物理麦克风，留意「待用来源」和「实际来源」，避免误用房间麦克风
3、结束听写和耳机试听，待状态显示待命后，主动点击「只听我说（实验）」下的「录入 3 秒」，保持菜单打开，倒计时结束后在安静处独自朗读提示语
4、录好后自动启用，在听写应用中选择 CleanMyMic，或将它设为 Mac 默认输入并让应用跟随系统默认输入，读完后稍等半秒再松开听写键

录入默认关闭，未经本人授权不要录入他人的声音，资料仅保留在内存中，不上传，退出应用后清空，关闭菜单会取消正在进行的录入

启用期间普通降噪和耳机试听暂停，关闭该模式可恢复原设置，点击「清除」可清除录入资料

## 构建

以下命令均在仓库根目录运行，适用于 Apple Silicon 和 macOS 15 或更新版本，需已安装官方 v0.3.0 build 2 的 `/Applications/CleanMyMic.app` 和驱动

1、按 [INSTALL.md](../INSTALL.md) 准备 v0.3.0 Recovery 到 `models/Recovery`
2、从 [VoxLock 模型发布页](https://github.com/arbazsiddiqui/voxlock/releases/tag/sherpa-onnx-models) 下载 VoxLock 1.1.1，按 `mac/Sherpa/VoxLock-SHA256SUMS.txt` 中的文件名放入 `models/VoxLock`
3、执行构建

```sh
mac/build-local.sh --voxlock "$PWD/models/VoxLock"
```

脚本检查原版签名、版本及模型，并校验 Recovery 和 VoxLock 文件，生成独立的 `mac/build/CleanMyMic Local.app`，不会覆盖原版，不需要重装驱动或重启，构建不会自动启动应用，本地版本未经过 Apple 公证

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
