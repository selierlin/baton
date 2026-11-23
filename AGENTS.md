# Baton 项目行为约定

## 交付流程（每次改完必走）

1. `swift test` 全绿（当前 535 个）
2. 需要界面回归时跑内置自检（见下）
3. 打包安装：`BATON_BUILD=<上一个+1> ./Scripts/make-app.sh release --install`
   - 版本号取最近 git tag，build 号手工自增；脚本会先退出运行中的副本
4. 回验：`defaults read /Applications/Baton.app/Contents/Info.plist CFBundleVersion`、
   `codesign --verify --deep --strict /Applications/Baton.app`
5. 启动：`open /Applications/Baton.app`
6. **询问用户**是否用 ssh 同步到 mini 的下载目录——不要默认同步，这是外发操作

## 同步到 mini

`mini` 已在 `~/.ssh/config` 中配置（Selier-Mac-mini.local，用户 selier）。

```bash
rsync -a --delete dist/Baton.app/ mini:~/Downloads/Baton.app/
```

只同步 app 包内部，不要对整个 `~/Downloads` 用 `--delete`。

## 内置回归自检

不是独立脚本，是 App 自己的命令行模式（场景写死在代码里）：

```bash
dist/Baton.app/Contents/MacOS/Baton --capture-suite   # 截图态，输出 /tmp/baton-capture-suite.log
dist/Baton.app/Contents/MacOS/Baton --pin-suite       # 贴图态，输出 /tmp/baton-pin-suite.log
```

退出码非 0 = 有回归。输出被 `freopen` 到日志文件，终端里看不到是正常的。

**跑之前先确认屏幕没锁**：锁屏时 `loginwindow` 会盖住整屏，CGEvent 鼠标事件全被它吃掉，
`--pin-suite` 从第一条拖拽用例开始整片失败，`--capture-suite` 直接卡在框选不返回。
先查 `CGSessionCopyCurrentDictionary` 的 `CGSSessionScreenIsLocked`，是 1 就先解锁再跑。
