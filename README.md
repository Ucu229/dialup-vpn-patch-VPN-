# Windows 拨号连接（宽带连接）VPN/系统代理失效本地补丁

## 问题原因

在当前系统中，你的 PPPoE 拨号连接名称为中文 `宽带连接`（位于 `%APPDATA%\Microsoft\Network\Connections\Pbk\rasphone.pbk`）。

当你开启 VPN/代理客户端（如 `香蕉VPN` / `libcore`）的系统代理时：
1. 客户端正确写入了局域网默认代理 `DefaultConnectionSettings`（`127.0.0.1:10090`）。
2. 但在同步给拨号连接时，客户端存在 **UTF-8 / GBK 编码错误**，把 `宽带连接` 写成了乱码键名 `瀹藉甫杩炴帴` 和 `锟斤拷锟斤拷锟斤拷锟`。
3. 真正的 `宽带连接` 项在注册表 `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections` 中缺失，导致一拨号上网，Windows 切换到拨号配置后 VPN 代理即失效。

## 补丁使用方法

双击运行 **[运行补丁.bat](./运行补丁.bat)**，按菜单选择：

- **[1] 立即修复并同步一次**：自动备份原注册表，将当前 LAN 代理设置同步到 `宽带连接`，清理乱码残留项，并立即通知 Windows 刷新生效。
- **[2] 安装后台自动同步守护（推荐）**：基于 Windows 原生 `RegNotifyChangeKeyValue` 事件通知机制（0% CPU 占用），开机自启。以后每次开关 VPN 或更换端口时，都会在 1 秒内自动同步到 `宽带连接`。
- **[3] 卸载后台自动同步守护**：停止后台守护并移除开机自启项。
- **[4] 可选治本方案**：自动备份 `rasphone.pbk`，并将中文拨号名 `宽带连接` 重命名为纯英文 `Broadband`，从根源避开代理软件的中文编码 Bug。

## 命令行调用

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\DialupVpnPatch.ps1 -Action Status
powershell -NoProfile -ExecutionPolicy Bypass -File .\DialupVpnPatch.ps1 -Action Sync
powershell -NoProfile -ExecutionPolicy Bypass -File .\DialupVpnPatch.ps1 -Action InstallStartup
powershell -NoProfile -ExecutionPolicy Bypass -File .\DialupVpnPatch.ps1 -Action UninstallStartup
```
