# ColorLink

手机截一张图，回到 Mac，按下 `⌘V` 就能贴。要往手机里放文件，拖过去就行。照片、视频和通知也能在电脑上看。

Mac 和 Windows 仅在本机微信未运行时显示手机微信提醒。最小化或驻留托盘仍算运行。

全屏游戏或播放全屏视频时，ColorLink 提醒静默进入通知中心。截图和验证码仍会按原设置复制。

## 第一次配对

让 Mac 和 OPPO 手机连上同一个局域网。手机需要 Android 14 及以上。打开手机端，按设置页提示授权，再在 Mac 上输入手机显示的六位配对码。

## 分别构建两端

```sh
(cd android && ./gradlew assembleDebug)
(cd mac && ./build-app.sh && open build/ColorLink.app)
```

手机端安装上一步生成的调试 APK。文件通过局域网传输，蓝牙用来判断设备是否在附近。

[通信协议](PROTOCOL.md)

[详细说明（原版）](https://github.com/Smartin524/color-link/blob/9f13a7c82082b4bdb68f3b7cec83696393980b7c/README.md)
