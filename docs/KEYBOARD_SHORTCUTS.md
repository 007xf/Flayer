# Keyboard shortcuts

This file is generated from the app's default key bindings. Do not edit it by hand: run
`Flayer --write-shortcuts-doc docs/KEYBOARD_SHORTCUTS.md` and commit the result. A test fails when the file is out of date.

Commands are named in English with the Chinese title alongside. Only commands that work on macOS are listed.

## Changing the bindings

Open Settings (⌘,) and choose **Keyboard & Mouse** (键盘与鼠标). Click a command's shortcut field and press the new key;
a key that is already in use is taken from the other command. The same pane has three switches: the classic layout
(section 3 below), which is off by default; "Disable Flayer's built-in single-key shortcuts" (section 2); and "Hold → / ← to change speed"
(on by default), which turns the two hold rows of section 2 off so that the arrows only seek.

Priority: menu bar shortcuts › custom shortcuts › classic bindings › Flayer built-in bindings.
⌘1, ⌘2 and ⌘R belong to the drive browser while it is on screen; with the classic layout on, these menu items take precedence over the classic ascending, descending and sharpen bindings.
On the 影视 page (when that section is switched on), ⌘F puts the focus in the page's search field instead of opening Quick Search; Return searches and Esc clears the field.
⌘1 and ⌘2 belong to the 影院 page while it is on screen (shelves and poster wall), as they do for the drive browser.
On the 影院 page the arrow keys move between posters and Esc leaves the detail layer or full-screen browsing; ⌘[ also goes back.
While a skip can be undone, ⌘Z undoes it (Edit › 撤销跳过片头, 撤销跳过片尾 or 撤销跳过片中段).
Menu items that belong to features that are switched off are not in the menus; this table lists them all.

## 1. Menu bar

These key equivalents always work (the system gives them priority) and cannot be changed in Settings.

**Flayer**

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘, | Settings… | 设置… |
| ⌘H | Hide Flayer | 隐藏 Flayer |
| ⌥⌘H | Hide Others | 隐藏其他 |
| ⌘Q | Quit Flayer | 退出 Flayer |

**File** (文件)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘O | Open File… | 打开文件… |
| ⇧⌘O | Open Folder… | 打开文件夹… |
| ⌘U | Open URL… | 打开网址… |
| ⌘L | Open Live Page… | 打开直播网页… |
| ⇧⌘L | Live Browser… | 直播浏览器… |
| ⌘F | Quick Search… | 简索… |
| ⇧⌘N | NAS & Media Library… | NAS 与媒体库… |
| ⇧⌘J | VOD | 影视 |
| ⇧⌘E | Cinema | 影院 |
| ⌥⌘S | Screenshot | 截图 |
| ⌘W | Close | 关闭 |

**Edit** (编辑)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘Z | Undo | 撤销 |
| ⇧⌘Z | Redo | 重做 |
| ⌘X | Cut | 剪切 |
| ⌘C | Copy | 拷贝 |
| ⌘V | Paste | 粘贴 |
| ⌘A | Select All | 全选 |

**Playback** (播放)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌥⌘P | Play/Pause | 播放/暂停 |
| ⌘. | Stop | 停止 |
| ⌥⌘L | Back to Live | 回到直播 |
| ⌘] | Speed Up | 加速 |
| ⌘[ | Slow Down | 减速 |
| ⌥⌘0 | Normal Speed | 正常速度 |
| ⌘B | Add Bookmark | 添加书签 |
| ⌘T | Translate Subtitles… | 翻译字幕… |

**View** (显示)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌃⌘S | Hide Sidebar | 隐藏侧栏 |
| ⌘K | Command Palette… | 命令面板… |
| ⌥⌘I | Inspector | 检查器 |
| ⇧⌘P | Playlist | 播放列表 |
| ⌘I | Media Info | 媒体信息 |
| ⌥⌘D | Subtitle Browser | 字幕浏览器 |
| ⌥⌘M | Mini Player | 迷你模式 |
| ⌘1 | Show as Grid | 以网格显示 |
| ⌘2 | Show as List | 以列表显示 |
| ⇧⌘U | Mark as Watched | 标记为已看 |
| ⌘R | Refresh | 刷新 |
| ⌘= | Larger Interface Text | 放大界面文字 |
| ⌘- | Smaller Interface Text | 缩小界面文字 |
| ⌃⌘F | Full Screen | 全屏 |

**Window** (窗口)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘M | Minimize | 最小化 |

**Help** (帮助)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘K | Command Palette | 命令面板 |

## 2. Player keys

Built-in keys that work in the player window while no dialog, text field or focused control has the keyboard.

| Key | Action | 动作 |
| --- | --- | --- |
| Space | Play/Pause | 播放/暂停 |
| ← / ⇧← | Seek Back (⇧: long step) | 快退（⇧：长步长） |
| → / ⇧→ | Seek Forward (⇧: long step) | 快进（⇧：长步长） |
| ↑ | Volume Up | 音量增大 |
| ↓ | Volume Down | 音量减小 |
| ↩ / F | Full Screen | 全屏 |
| ⎋ | Exit Full Screen or Mini Mode | 退出全屏或迷你模式 |
| M | Mute | 静音 |
| [ | Slow Down | 减速 |
| ] | Speed Up | 加速 |
| 0 | Normal Speed | 正常速度 |
| A | A-B Loop | A-B 循环 |
| B | Add Bookmark | 添加书签 |
| . | Next Frame | 下一帧 |
| , | Previous Frame | 上一帧 |
| I | Inspector | 检查器 |
| P | Playlist | 播放列表 |
| S | Screenshot | 截图 |
| D | Subtitle Browser | 字幕浏览器 |
| Hold → | Hold to fast-forward (2×, ends on release) | 长按快进（2×，松开恢复） |
| Hold ← | Hold to rewind (about 2×, ends on release) | 长按倒放（约 2×，松开恢复） |

### Mouse and trackpad

- Scroll to adjust the volume, double-click the video to toggle full screen, and click to play or pause.
- Swipe left or right on the trackpad to fast forward or rewind, pinch to zoom the video

(鼠标与触控板：滚轮调节音量；双击画面切换全屏；单击暂停或播放。触控板左右轻扫快进快退、捏合缩放画面)

## 3. Classic layout

Off by default. Switch it on in Settings › Keyboard & Mouse (Use classic default key bindings (Ctrl → ⌘, Alt → ⌥)).
Ctrl in the classic notation becomes ⌘ and Alt becomes ⌥. Where the catalog gives one key to several commands, the first
command in the catalog order of its id answers to it and only that one is listed here. These keys can overlap the player keys above.

### Open File(s)... (打开文件...)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| F3 | Open File(s)... | 打开文件... |

### Open (打开)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘O | Open File(s)... | 打开文件... |
| ⌘U | Open URL... | 打开链接... |
| F2 | Open Folder... | 打开文件夹... |
| ⌥F12 | Open FTP/WebDAV/HTTP... | 打开远程连接... |
| F12 | Files... | 简索文件... |
| ⌘F12 | Menus... | 简索菜单... |
| ⌘S | Open Screen Capture | 采集器 |
| ⌘J | Open Webcam/Other Device | 摄像头/其他设备 |
| ⌥D | Device Settings... | 设备设置... |
| ⌥⌘D | Open Blu-ray | 蓝光设备 |
| ⌥⌘Y | Reload Subtitle | 重载字幕 |
| ⌘Y | Reopen Current/Last Item | 重开当前/最后文件 |

### Album/Favorites (收藏)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌥Insert | Add Current Item to Favorites | 添加当前文件 |
| ⌘Insert | Add Current Folder to Favorites | 添加当前文件夹 |

### Close Playback (关闭)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| F4 | Close Playback | 关闭 |

### Playback (播放)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| Space | Play/Pause Playback | 播放\|暂停 |
| ⇞ | Play Previous Item | 上一文件 |
| ⇟ | Play Next Item | 下一文件 |
| H | Chapter/Bookmark | 章节/书签 |
| D | Previous frame | 上一帧 |
| F | Next frame | 下一帧 |
| ⇧⌘← | Previous keyframe | 上一关键帧 |
| ⇧⌘→ | Next keyframe | 下一关键帧 |
| ← | Backward | 步退 |
| → | Forward | 步进 |
| ⌘← | Backward | 步退 |
| ⌘→ | Forward | 步进 |
| ⇧← | Backward | 步退 |
| ⇧→ | Forward | 步进 |
| ⌥⌘← | Backward | 步退 |
| ⌥⌘→ | Forward | 步进 |
| ⌫ | Starting point | 重新开始 |
| ⌘⌫ | Middle point | 中段 |
| ⇧⌫ | 30 Sec. before ending | 结束前30秒 |
| ↖ | Previous subtitle position | 上一对白 |
| ↘ | Next subtitle position | 下一对白 |
| ⌘↖ | Current subtitle position | 当前字幕起点 |
| G | Jump to Specified Time/Frame... | 手动定位... |
| ⇧Z | Browse Scenes by Time Intervals... | 时间场景浏览... |
| ⌥Z | Browse Scenes by Marker Positions... | 章节/书签场景浏览... |
| Z | Default/Last used | 正常/之前的速度 |
| X | Decrease speed | 减速 - |
| C | Increase speed | 加速 + |
| ⇧' | Enable skip feature | 跳略播放 开\|关 |
| ' | Skip Setup... | 跳略播放设置... |
| ⇧⌦ | Delete files | 删除文件 |
| ⇧⌘⌦ | Delete files (e.g. subtitles) | 删除文件(+字幕) |
| [ | Set Starting Point (A) | 设定起点 |
| ⇧[ | Reset Point A | 解除起点 |
| ⌘[ | Move Point A 0.1 Sec. Backward | 将起点步退 0.1 秒 |
| ⌥[ | Move Point A 0.1 Sec. Forward | 将起点步进 0.1 秒 |
| ] | Set Ending Point (B) | 设定止点 |
| ⇧] | Reset Point B | 解除止点 |
| ⌘] | Move Point B 0.1 Sec. Backward | 将止点步退 0.1 秒 |
| ⌥] | Move Point B 0.1 Sec. Forward | 将止点步进 0.1 秒 |
| ⌥⌘[ | Move A-B Points 0.1 Sec. Backward | 将循环区步退 0.1 秒 |
| ⌥⌘] | Move A-B Points 0.1 Sec. Forward | 将循环区步进 0.1 秒 |
| ⌘\ | Repeat current subtitle section | 循环当前字幕 |
| ⌥\ | Repeat current marked section | 当前章节/标记/书签 区段循环 |
| \ | Start/Stop A-B Section Repeat | 区段循环 开\|关 |
| ⇧\ | A-B Repeat List Setup... | 编辑AB区段循环列表... |

### Subtitles (字幕)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌥O | Load Subtitle... | 打开字幕... |
| ⌥L | Cycle Subtitle | 依次选择字幕 |
| ⌥H | Show/Hide Subtitles | 显示字幕 |
| ⌥E | Browse/Edit/Sync Subtitles... | 字幕浏览器... |
| ⌥P | Input Subtitles... | 手动输入字幕... |
| ⌥B | Use Bold Font | 粗体 |
| ⌥⇞ | Increase Font Size | 字体 + |
| ⌥⇟ | Decrease Font Size | 字体 - |
| ⌥F | Font Settings... | 字体设置... |
| ⌥↖ | Default Position | 复位 |
| ⌥↑ | Move Up | 上移 |
| ⌥↓ | Move Down | 下移 |
| ⌥← | Move Left | 左移 |
| ⌥→ | Move Right | 右移 |
| ⌥Keypad6 | Increase Horizontal Spacing | 左右边距 + |
| ⌥Keypad4 | Decrease Horizontal Spacing | 左右边距 - |
| ⌥Keypad8 | Increase Vertical Spacing | 上下边距 + |
| ⌥Keypad2 | Decrease Vertical Spacing | 上下边距 - |
| > | Increase Subtitle Sync by | 超前 |
| < | Decrease Subtitle Sync by | 滞后 |
| / | Default Subtitle Sync | 复位 |
| ⌥S | Apply subtitle sync | 应用字幕同步于文件 |
| ⇧⌘S | Save subtitle as video filename | 按影片名称保存 |
| ⌥⌘S | Save subtitle as... | 另存字幕为... |

### Video (视频)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌥V | Cycle Video Stream | 图像顺序选择 |
| ⇧P | Use Pre-Resize Pixel Shaders | 调整尺寸前的着色切换 |
| ⌥⌘P | Use Post-Resize Pixel Shaders | 调整尺寸后的着色切换 |
| ⌘X | Cycle Built-in Video Transform Filter Usage | 依次切换图像处理滤镜 |
| ⌘I | Cycle Deinterlacing Mode | 切换反交错方式 |
| ⌘Q | Extend/Crop Video... | 图像缩放设置... |
| ⌥⌘B | Cycle Bottom Margin | 按序切换边距 |
| ⌘P | Flip Vertical | 上下翻转 |
| ⌘Z | Flip Horizontal | 左右翻转 |
| ⌘B | Soften | 软模糊 |
| ⌘R | Sharpen | 锐化 |
| ⌘L | Level Control | 电平控制 |
| ⌘H | Deblock | 去块(提高画质) |
| ⌘N | Denoise 3D | 3D 降噪 |
| ⌘M | Temporal Denoise | 时域降噪 |
| ⌥K | Cycle Screen Rotation | 按序选择旋转方式 |
| ⌥N | Create Thumbnail Image... | 创建缩略图... |
| ⌘G | Capture Consecutive Images... | 连续截图... |
| ⌘C | Copy Current Source Frame to Clipboard | 复制当前源画面 |
| ⌘E | Save Current Source Frame | 截存当前源画面 |
| ⌥⌘C | Copy Current Screen Frame to Clipboard | 复制当前实画面 |
| ⌥⌘E | Save Current Screen Frame | 截存当前实画面 |
| ⌘A | Record Stream... | 保存流... |
| ⇧⌘A | Start/Stop Stream Recording | 立即保存流... |
| ⌥C | Record Video... | 录制视频... |
| Q | Disable/Last used Color Controls | 图像属性复位 |
| W | Decrease Brightness by 1% | 亮度 -1% |
| E | Increase Brightness by 1% | 亮度 +1% |
| R | Decrease Contrast by 1% | 对比度 -1% |
| T | Increase Contrast by 1% | 对比度 +1% |
| Y | Decrease Saturation by 1% | 饱和度 -1% |
| U | Increase Saturation by 1% | 饱和度 +1% |
| I | Decrease Hue by 1% | 色彩度 -1% |
| O | Increase Hue by 1% | 色彩度 +1% |

### Audio (声音)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌥A | Cycle Audio Stream | 按序切换声音 |
| ⇧↑ | Increase master volume | 主音量 + |
| ⇧↓ | Decrease master volume | 主音量 - |
| ⌥⇧⌘↑ | Increase Master Volume | 主音量 + |
| ⌥⇧⌘↓ | Decrease Master Volume | 主音量 - |
| ⌥⇧⌘M | Mute (Master) | 静音 |
| ⌥⌘↑ | Increase Wave Volume | 波形音量 + |
| ⌥⌘↓ | Decrease Wave Volume | 波形音量 - |
| ⌥⌘M | Mute (Wave) | 静音 |
| ↑ | Increase Volume | 音量 + |
| ↓ | Decrease Volume | 音量 - |
| M | Mute | 静音 |
| ⇧E | Use Equalizer | 均衡器 |
| ⇧, | Decrease audio sync by | 滞后 |
| ⇧. | Increase audio sync by | 超前 |
| ⇧/ | Default Audio Sync | 复位 |
| ⇧N | Normalizer | 规格化 |
| ⇧C | Crystality | 晶化 |
| ⇧D | Noise Reduction | 降噪 |
| ⇧R | Freeverb | 混响 |
| ⇧V | Voice Removal | 语音消除 |
| ⇧A | Voice Emphasis | 语音增强 |
| ⇧T | Swap Stereo Channels | 左右声道互换 |
| ⇧G | Record Audio... | 声音录制... |
| ⇧X | Use Built-in Audio Transform Filter | 开启声音处理滤镜 |

### Filters (滤镜)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘F | Manage Filters... | 滤镜/解码器管理... |

### Misc (配置/语言/其他)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘T | Cycle Stay on Top | 切换最前端 |
| ⌥⌘A | Cycle Playback Finished Action | 依次切换收尾方式 |
| ⇥ | Display Full Playback/Audio Tag Info on Screen | OSD信息 |
| ⇧⇥ | Show Short Playback Info on Screen | 简要信息 |

### Frame Size (帧位)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| Keypad5 | Actual/Last used size | 帧位 之前/复位 |
| Keypad9 | Zoom In | 全帧 + |
| Keypad1 | Zoom Out | 全帧 - |
| Keypad6 | Stretch Horizontally | 帧宽 + |
| Keypad4 | Compress Horizontally | 帧宽 - |
| Keypad8 | Stretch Vertically | 帧高 + |
| Keypad2 | Compress Vertically | 帧高 - |
| ⌘Keypad6 | Move Right | 偏移 → |
| ⌘Keypad4 | Move Left | 偏移 ← |
| ⌘Keypad8 | Move Up | 偏移 ↑ |
| ⌘Keypad2 | Move Down | 偏移 ↓ |
| ⌘Keypad5 | Actual Position | 帧位居中 |

### Aspect Ratio (比例)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘F6 | Cycle Aspect Ratio | 依次切换比例 |
| ⌘F5 | Keep Aspect Ratio | 保持宽高比 |

### Window Size (屏幕)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ` | Minimum size | 迷你尺寸 |
| 1 | 0.5x video output size | 半倍屏 |
| 2 | 1.0x video output size | 1 倍屏 |
| 3 | 1.5x video output size | 1.5 倍屏 |
| 4 | 2.0x video output size | 2.0 倍屏 |
| 5 | Maximum size | 最大化 |
| 8 | Fit to video aspect ratio | 无边框尺寸 |
| 9 | Custom size | 自定义尺寸 |
| 0 | Set Custom Window Size... | 自定义尺寸设置... |
| 6 | Maximize (to Desktop) / Restore | 最大化\|还原 |
| 7 | Maximize (to Screen) / Restore | 最大化+(过任务栏)\|还原 |
| ⌥↩ | Fullscreen (Keep AR) | 全屏 |
| ⌘↩ | Fullscreen (Stretch) | 全屏+(拉伸) |
| ⌥⌘↩ | Fullscreen (Stretch by Keeping AR) | 全屏+(保持比例) |
| ⇧↩ | Desktop Mode | 桌面播放 |
| ⌥⌘Keypad | Increase Window Size | 窗口 + |
| ⌥⌘Keypad- | Decrease Window Size | 窗口 - |
| ⌥⌘Keypad4 | Move Left | 位移 ← |
| ⌥⌘Keypad6 | Move Right | 位移 → |
| ⌥⌘Keypad8 | Move Up | 位移 ↑ |
| ⌥⌘Keypad2 | Move Down | 位移 ↓ |
| ⌥⌘Keypad5 | Place on Screen Center | 外框居中 |
| ⌥⌘Keypad7 | Place on Top Left Corner | 置于 ↖ |
| ⌥⌘Keypad9 | Place on Top Right Corner | 置于 ↗ |
| ⌥⌘Keypad1 | Place on Bottom Left Corner | 置于 ↙ |
| ⌥⌘Keypad3 | Place on Bottom Right Corner | 置于 ↘ |

### Fullscreen (Keep AR) (全屏)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ↩ | Fullscreen (Keep AR) | 全屏 |

### Preferences... (选项...)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| F5 | Preferences... | 选项... |

### Playlist... (列表...)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| F6 | Playlist... | 列表... |

### Control Panel... (控制...)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| F7 | Control Panel... | 控制... |

### Playback/System Info... (属性...)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌘F1 | Playback/System Info... | 属性... |

### About... (关于...)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| F1 | About... | 关于... |

### Exit (退出)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| ⌥F4 | Exit | 退出 |

### PL (PL)

| Shortcut | Command | 命令 |
| --- | --- | --- |
| P | Play | 播放 |
| ⌘D | Delete album | 删除专辑 |
| ⌘V | Paste | 粘贴 |
| ⌥⌘V | Paste recent items list | 粘贴播放项 |
| ⌦ | Remove selected items | 移除所选名单 |
| ⌘⌦ | Remove unselected items | 移除未选名单 |
| ⌥⌦ | Remove all items | 移除所有名单 |
| ⌘1 | Ascending order (A to Z) | 正序 |
| ⌘2 | Descending order (Z to A) | 反序 |
| ⌘3 | Title | 按标题 |
| ⌘4 | Name | 按文件名 |
| ⌘5 | Extension | 按扩展名 |
| ⌘6 | Size | 按大小 |
| ⌘7 | Duration | 按时长 |
| ⌘8 | Date | 按日期 |
| ⌘9 | Randomly | 乱序 |
| ⌘0 | Sort by folder | 按文件夹 |

