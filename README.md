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
├── files/                  # 临时文件与收藏（已忽略）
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

## M3U 浏览器

`scripts/uosc_m3u/` 是原 `iptv.lua` 的模块化重写，用 uosc 菜单替代 OSD 列表，
把配置、解析、缓存、收藏、菜单和播放拆成独立模块，行为更接近现代媒体库：

- 源列表（`sources=`，一个或多个，本地/网络同一种写法，用 `|` 分隔，可写
  “名称=源”），在菜单的“Sources”中切换；收藏跨源共用，可直接播放其他源的
  收藏，菜单内可备份收藏。
- 支持远程/本地 M3U/M3U8、直接读取 mpv 当前播放列表；优先使用
  `playlist-path` 指向的 M3U，以保留分组、台标和 HTTP 选项。
- 频道分组浏览、搜索（Unicode 大小写不敏感，支持多关键词；在当前源内按
  名称、分组、tvg-name、tvg-id 搜索）、收藏置顶。
- 解析 `EXTINF` 的 `tvg-id`、`tvg-name`、`group-title`、`logo`，以及
  `EXTGRP`、`EXTVLCOPT`、`KODIPROP`，自动为频道 URL 附加 User-Agent、
  Referer、Origin、Cookie 等请求头。
- 远程列表带磁盘缓存；网络失败时自动回退到旧缓存。重新打开菜单时会检查
  缓存是否过期，本地的 M3U 也会重新读取，不会一直停留在内存里的旧列表。
- 播放当前筛选范围（分组/收藏/搜索结果）并保持列表顺序，选中频道移动到
  当前播放位置。
- 可选打开菜单时降低视频亮度，关闭或开始播放后恢复。

依赖 uosc；读取远程列表需要 `curl`。所有源（包括只有一个源和本地文件）都
在 `script-opts/uosc_m3u.conf` 的 `sources` 中配置，用 `|` 分隔，再按
`Ctrl+T` 或从 uosc 主菜单进入“加载 > M3U 浏览器”。示例：

> 该配置文件可能包含带账号、Token 的私有源地址，请勿把它提交到公开仓库。
> 菜单中的 Sources 只显示主机名，不会展示 URL 里的凭据和查询参数。

```ini
# script-opts/uosc_m3u.conf

# 本地文件和网络 URL 使用同一种写法；可写“名称=源”
sources=国内 IPTV=https://example.com/iptv.m3u|备用=https://example.com/backup.m3u
# sources=本地=/path/to/list.m3u|网络=https://example.com/iptv.m3u

# 启动时自动打开；未配置源时等待外部载入 M3U
autostart=no

# 打开/关闭快捷键；设为空可只在 input.conf 中绑定
key=ctrl+t

# 远程列表请求
user_agent=Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36
connect_timeout=10
max_time=30
max_bytes=16777216

# 列表缓存：cache_ttl=0 禁用
cache=yes
cache_ttl=21600
cache_dir=~~/_cache/uosc_m3u
favorites_file=~~/files/m3u-favorites.json

# auto / all / groups
default_view=auto
groups_threshold=40
max_items=2000
dedupe=yes

# 播放后保持菜单打开；把当前筛选范围一起加入播放列表
keep_open=no
play_view=yes

# 打开菜单时降低亮度
fade=no
fade_brightness=-70
```

也可以先 `mpv playlist.m3u`（或 `.m3u8`），再按 `Ctrl+T`；脚本会直接读取该
列表，而不是使用 mpv 展开后丢失分组信息的频道条目。`autostart=yes` 适合把
mpv 当作直播前端：启动后自动进入频道菜单，或等待命令行载入 M3U 后自动打开。

在 `sources` 中配置多个源时，菜单顶部的“Sources”会列出所有源，选择后加载
对应列表；只有一个源时不显示该入口。刷新只重新拉取当前源。搜索在当前源内
进行：直接输入即可按频道名、分组、`tvg-name`、`tvg-id` 过滤，`Backspace`
删除关键词，`Esc` 清空搜索。播放频道或关闭菜单后，再次打开会回到刚才的源和
浏览页面（分组/收藏/搜索），而不是重置到第一个源。

该脚本用于浏览 M3U 频道列表，不解析 HLS 媒体播放列表（`#EXT-X-*`）；请提供
包含频道条目的 M3U。收藏保存在 `~~/files/m3u-favorites.json`，带有频道名称、
分组和流地址快照，因此切换到其他源后仍能看到并播放；收藏视图菜单里可选择
“Backup favorites”写入 `.bak`，每次保存也会自动保留上一版。远程列表缓存
位于 `~~/_cache/uosc_m3u/playlists/`，均为原子写入，不会留下临时文件。

## 使用

```bash
# 克隆到 ~/.config/mpv
git clone https://github.com/zno233/mpv-config.git ~/.config/mpv
```

## 参考

- [hooke007/mpv_PlayKit (MPV_lazy)](https://github.com/hooke007/mpv_PlayKit) — 主要配置来源
- [dyphire/mpv-config](https://github.com/dyphire/mpv-config) — 社区配置参考
