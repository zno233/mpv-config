# mpv-config

个人 mpv 播放器配置，主要运行在 Linux(wayland) 平台下。

## 目录结构

```
.
├── mpv.conf                # 主配置文件（视频、音频、字幕、截图等核心设置）
├── profiles.conf           # 条件配置组（平台适配、播放控制、画质优化）
├── input_uosc.conf         # 快捷键绑定（uosc 菜单集成）
├── fonts.conf              # 字体配置
├── fonts/                  # 自定义字体目录
├── scripts/                # Lua 脚本
├── script-opts/            # 脚本配置文件
└── shaders/                # GLSL 着色器

```

## 快捷键

详见 `input_uosc.conf`，主要依赖 uosc 提供的交互。

## WebDAV 浏览器

`scripts/uosc_webdav_loader.lua` 基于 uosc 菜单提供 WebDAV 浏览、递归搜索、
播放与批量加入播放列表。目录按需懒加载，只有手动选择“Scan all files
(recursive)”时才会递归扫描整个目录树。搜索入口保留在原“Search all files…”
按钮的位置，直接输入文件名即可递归搜索当前目录及其子目录，无需点击；打开
搜索时输入框会显示当前路径，搜索过程中匹配结果会逐步出现。目录内文件按名称
自然排序（例如 Episode 2 排在 Episode 10 前面）。播放文件时默认会把当前目录
的媒体文件一起写入 mpv 播放列表，并保持选中文件在列表中的排序位置。依赖
uosc 和 `curl`。

在 `script-opts/uosc_webdav_loader.conf` 中填写 `url`、`user`、`pass`，
然后按 `Ctrl+W`，或从 uosc 主菜单进入“加载 > WebDAV 浏览器”。

该配置文件包含凭据，已被 `.gitignore` 忽略；新环境请自行创建。示例配置如下
（把 URL、用户名和密码替换成自己的，不要把真实凭据提交到 git）：

```ini
# script-opts/uosc_webdav_loader.conf

# Nextcloud 示例：
# url=https://cloud.example.com/remote.php/dav/files/USERNAME/
# 通用 WebDAV 示例：
url=https://example.com/dav/
user=USERNAME
pass=APP-PASSWORD

# 打开/关闭浏览器的快捷键；设为空可改在 input.conf 中绑定
key=ctrl+w

# 手动递归扫描的最大深度和并发请求数
max_depth=6
max_concurrent=4

# 只显示这些扩展名；留空显示全部文件
extensions=mkv,mp4,avi,mov,webm,ts,m2ts,flv,wmv,mp3,flac,aac,ogg,m4a,wav,m3u8

# curl 可执行文件；留空自动检测 curl / curl.exe
curl=

# 网络超时（秒）
connect_timeout=10
max_time=30

# 目录缓存和上次目录记忆
cache_ttl=300
cache_dir=~~/_cache/uosc_webdav_loader
temp_dir=
cache_max_files=1000
remember_last_dir=yes

# 扫描和菜单渲染限制
max_folders=5000
max_items=5000

# 播放行为：play_directory=yes 时把当前目录一起加入播放列表
play_directory=yes
append_mode=append
```

目录列表会缓存到 `cache_dir`（默认 `~~/_cache/uosc_webdav_loader`），并记住
上次停留的目录。菜单中的 Refresh 会绕过并替换当前目录缓存。缓存目录、临时
目录和缓存有效期都可在配置文件中调整。缓存只包含目录结构和文件名，不包含
账号密码。

## 使用

```bash
# 克隆到 ~/.config/mpv
git clone https://github.com/zno233/mpv-config.git ~/.config/mpv
````

## 参考

- [hooke007/mpv_PlayKit (MPV_lazy)](https://github.com/hooke007/mpv_PlayKit) — 主要配置来源
- [dyphire/mpv-config](https://github.com/dyphire/mpv-config) — 社区配置参考
