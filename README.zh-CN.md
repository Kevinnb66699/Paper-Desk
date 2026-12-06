# Paper Desk

[English](README.md)

Paper Desk 是用于管理 Sony DPT-RP1 / DPT-CP1 上 PDF 和笔记的 macOS App。项目也提供命令行导出脚本，默认导出设备标记为笔记的原始 PDF，并保留目录结构。

## 安装

从 GitHub Releases 下载磁盘映像（`.dmg`），打开后将 `Paper Desk.app` 拖入「应用程序」。当前预编译版适用搭载 Apple 芯片、运行 macOS 14 或更新版本的 Mac。应用内置 Python 运行时。此版本采用 ad hoc 签名，尚未经 Apple 公证。 [GitHub Releases](https://github.com/Kevinnb66699/Paper-Desk/releases/latest)

如需为 Paper Desk 单独选择语言，打开「系统设置 → 通用 → 语言与地区 → 应用程序」，添加 Paper Desk 并选择简体中文或 English。退出并重新打开 App 后生效。 [Apple 的应用语言设置说明](https://support.apple.com/zh-cn/guide/mac-help/mh26684/mac)

从 1.4 起，GitHub 提供的安装版会在后台检查新版本。也可以在菜单栏点「Paper Desk → 检查更新…」。验证更新签名后，App 会询问是否安装并重新启动。 [签名更新源](https://deskmotion.jiling.chat/paper-desk/appcast.xml)

## Paper Desk 桌面 App

打开 `Paper Desk.app`。将 Mac 和电子纸连到同一个可互访的局域网，点「连接电子纸」自动发现，或输入电子纸当前的 IP。已有的 `dptrp1` 或索尼官方 App 配对可直接使用。首次使用时可填 IP 后点「首次配对」，在 App 里输入电子纸显示的 PIN。

「笔记」显示设备 `Document/Note` 及其子目录中的 PDF。「全部 PDF」适合跨目录查找。也可以从左侧目录树打开文件夹，顶部会显示当前位置。搜索框按文件名和设备路径筛选当前范围。选中一项或多项后导出这些文件，未选择时导出当前列表。安装版默认导出到 `~/Documents/Paper Desk`，也可指定保存位置。导出时会跳过同名文件。

连接后，点文件列表上方的「上传 PDF…」，可按住 ⌘ 选择 Mac 上的多份 PDF。App 默认选中正在浏览的设备文件夹，也可改选其他目录。如 App 提示验证设备，输入电子纸屏幕显示的 PIN 后继续上传。目标已有同名项目时，App 会跳过该文件并继续上传其余文件。完成后可查看每份 PDF 的上传结果和已核对的设备路径。

连接后，点「设备文件」下方的「新建文件夹…」，选择上级目录并输入名称。创建完成后，App 会显示从电子纸读回的文件夹路径。

要删除设备上的文件夹，点「删除文件夹…」，选择目录后核对完整路径，再点「永久删除」。目录中的笔记、PDF 和子文件夹也会被删除，操作无法撤销。

选中一份或多份 PDF，点「移到文件夹…」并选择目标目录。已有 `Document/Archive` 时，点「归档…」可直接预选该目录。核对文件清单和目标路径后确认移动。App 会跳过同名文件，并逐份显示移动结果。

App 自带运行时，可在可互访的局域网内离线使用。重新构建时，在装有 `uv` 和 Xcode Command Line Tools 的 Mac 上运行 `bash mac_app/build.sh`。

在侧栏点「系统时间…」可读取电子纸当前时间，再点「同步 Mac 时间」或选择日期和时间后点「应用」。手动设置使用电子纸时区，读取不到时区时，界面会显示所用的 Mac 时区。

在「网络设置」中可发现局域网里的电子纸，测试端口、HTTPS 和配对，或查看设备当前网络与附近 Wi‑Fi。找到地址后，可从同一个窗口点「连接并读取 PDF」。

在「电子纸 Wi‑Fi」中可以给设备添加开放网络、WPA2 个人级、802.1X PEAP/MSCHAPv2 或 EAP‑TLS 配置。首次写入前，用屏幕 PIN 验证设备。若电子纸只显示「EAP (AES)」，请向管理员确认 EAP 类型并索取 CA 证书。PEAP/MSCHAPv2 使用账号和密码，EAP‑TLS 使用 PKCS#12 客户端证书。保存后设备可能立即换网，随后可发现设备或输入新的 IP。企业网络配置写入已用模拟设备测试，实际入网取决于所用固件和网络认证设置。 [设备网络接口](https://github.com/DPT-RP1/DigitalPaperApp/blob/master/doc/endpoints.json#L3137-L3181) · [索尼网络配置说明](https://helpguide.sony.net/dpt/rp1/v1/zh-cn/contents/TP0001686827.html)

## 连接设备

在装有 `uv` 的 Mac 上进入项目目录，并将 Mac 和电子纸连接到同一个 Wi-Fi。已有 Sony Digital Paper App 配对的电脑可直接尝试列出笔记。首次配对时，运行下面的命令，并在终端输入电子纸屏幕上的 PIN。

```sh
uvx --from 'dpt-rp1-py==0.1.20' dptrp1 register
```

自动发现失败时，可在电子纸的 Wi-Fi 设置里查看 IP，再给 `dptrp1` 和导出脚本传入 `--addr`。下面的 IP 是示例。

```sh
uvx --from 'dpt-rp1-py==0.1.20' dptrp1 --addr 192.0.2.23 register
uv run export_notes.py --addr 192.0.2.23 --list
```

## 导出

```sh
# 预览将导出的笔记
uv run export_notes.py --list

# 批量导出到 ./exports，例如 Document/Note/手写.pdf → exports/Note/手写.pdf
uv run export_notes.py

# 指定设备上的文件夹及本地导出目录
uv run export_notes.py --source 'Document/Note' ./我的笔记

# 下载某份有手写批注的普通 PDF
uv run export_notes.py --source 'Document/课程/讲义.pdf'
```

重复导出时默认保留本地已有的 PDF。需要用设备上的版本更新本地文件时，运行 `uv run export_notes.py --overwrite`。

## 鸣谢

- Paper Desk 使用社区维护的 Python 客户端与电子纸通信。 [janten/dpt-rp1-py](https://github.com/janten/dpt-rp1-py)
- 设备接口的字段及用法参考了社区整理的接口文档。 [DPT-RP1/DigitalPaperApp](https://github.com/DPT-RP1/DigitalPaperApp) · [接口文档](https://github.com/DPT-RP1/DigitalPaperApp/blob/master/doc/endpoints.json)
- App 内更新由 Sparkle 提供。 [Sparkle](https://sparkle-project.org/)
