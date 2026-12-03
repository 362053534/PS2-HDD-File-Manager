> 本目录仅为 Windows 客户端。macOS 已改为独立 Swift 实现，见 [macOS 文档](../macOS/README.md)。Windows 构建入口为本目录的 `build-release.cmd`，Actions 为 `.github/workflows/build.yml` 中的 `pc-release` job。

# PS2-HDD-File-Manager

PS2 PFS 图形文件管理器（窗口标题：`PS2 HDD File Manager v1.1 — 峰哥原创，免费发布`）。不把 PFS 分区挂载成 Windows 盘符（不使用 Dokan / `pfsfuse`），所有浏览与读写都在窗口内完成。

## 两种来源，同一套界面

| 来源 | 后端 | 关键行为 |
|------|------|----------|
| 本地 PS2 硬盘（`\\.\PhysicalDriveN`）或硬盘镜像文件 | `tools\pfsshell.exe` 子进程 | 每次操作开一个短生命周期会话：`device` → `mount` → `cd…` → 命令 → `umount` → `exit`。分区命令（`mkpart` / `rmpart` / `rename`）不挂载分区，因此不发 `umount`。批量导入会尽量把多个文件塞进**同一个会话**（`PfsShellClient.ImportBatchAsync`），共享会话失败时自动回退为逐文件导入。 |
| PS2 主机上的 `ApaNetServer.ELF`（PFS 网络） | 自研 PfsNet 协议，见 [`PS2 协议`](../ps2-server/PROTOCOL.md) | 控制口 TCP **45061**；Put/Get 载荷由 PS2 **回连** PC 监听的 **45062**。PC 防火墙需放行入站 45062。与 HDLGameInstaller 同端口，**不要同时运行**。 |

物理盘列表由 `tools\hdl_dump.exe query` 识别：只保留输出中含 `Playstation 2 HDD` 的行，并把 `hddN:` 映射为 `\\.\PhysicalDriveN`。也可用「加载硬盘镜像」直接打开镜像文件。

> **NBD 现状**：`wnbd-client.exe` 映射 `hdd0` 的代码（`Services/NbdClient.cs`、连接/断开逻辑）仍然保留，但**界面已隐藏**（`MainForm.cs` 中 `nbdBar` 的 `Visible = false`，注释为「NBD UI 暂时隐藏，代码保留待后续开发」）。PfsNet 与 NBD 互斥：NBD 映射进程在运行时连接 PFS 网络会被拒绝。

## 当前功能

### 分区列表

- 本地：`pfsshell ls` 解析分区名后，逐个探测挂载以过滤出**可浏览的 PFS 分区**。
- 网络：`LIST_PARTITIONS` 取回后按 `is_pfs` 过滤，并显示每个分区的容量。
- 「显示系统分区」开关（默认关闭，勾选需确认）：`__mbr`、`__net`、`__system`、`__sysconf`、`__common`、`__boot` 为受保护名 —— 开启后**可以读写分区内的文件**，但始终禁止删除/重命名这些分区本身。

### 文件与目录

- 双击进入目录/分区、「上级目录」返回、`F2` 或菜单重命名、`Delete` 删除（在分区列表上按 `Delete` 等于删除分区）、`Ctrl+A` 全选。
- 快捷键：`Backspace` 上级目录（焦点不在输入框时，窗体级处理）、`Escape` 取消正在进行的传输。
- 删除目录会**递归**展开子项后逐个删除，最后 `rmdir`（`MainForm.DeleteRemoteDirectoryAsync`）。
- 新建目录、导入前冲突检测（递归比对同名项），冲突时弹「全部覆盖」确认：同名文件替换，同名目录合并。
- 导入前做**空间预检**：按 PFS zone 大小估算净占用（覆盖时把将被替换项释放的空间计入额度），不足则不启动写入。

### 与 Windows 交换

- `Ctrl+C` / 右键「复制」：把选中的文件或目录注册成 Windows **虚拟文件剪贴板**，点复制时不读盘，粘贴目标取数据时才传输，支持目录树。实现的格式：`FileGroupDescriptorW` / `FileGroupDescriptor`（`FD_UNICODE`）+ `FileContents`（`TYMED_ISTREAM` 按需生成）+ `Preferred DropEffect`（`Services/VirtualFileClipboard.cs`）。
- `Ctrl+V` / 右键「粘贴」：从资源管理器剪贴板导入（不走 `GetFileDropList`，避免只粘贴到第一个文件）。
- 从资源管理器**拖入**窗口即导入（走 `WM_DROPFILES`，并放宽消息过滤以接受非提权进程拖放）。
- **拖出**到资源管理器：本地 pfsshell 与 PFS 网络来源共用虚拟文件直通流；文件内容不经过应用缓存。

### 分区管理（APA）

- 新建 PFS 分区：名称须匹配 `^[+A-Za-z0-9_.-]{1,32}$`；容量写整数加 `M`/`G`，必须是 **128 MiB 的整数倍**，单个逻辑卷上限 2 TiB。两步对话框，第二步需勾选「已备份重要数据」才允许写入。
- 重命名分区、删除分区（受保护名不可操作）。
- 写前与写后都会重新解析 APA 分区表复核：本地直接读盘（`ApaPartitionTableReader`），网络通过 `READ_SECTORS` 拉扇区（`PfsNetApaSectorSource`，单次 ≤256 扇区）喂给同一套解析逻辑。变更前会先 `UMOUNT`。

### 容量显示

状态栏上方一行四项：硬盘总计、未分配、当前分区、当前分区剩余。

- 本地：`ApaSpaceReader` 读 APA 头链算总量/未分配，`PfsSpaceReader` 扫 PFS 位图算分区剩余。
- 网络：`GET_APA_FREE` / `GET_PFS_FREE`；旧 ELF 的 `GET_PFS_FREE` 返回总容量 0 时回退用 `LIST_PARTITIONS` 的容量。

### 其它

- 传输反馈：进度条、实时速度（`ToolStripSpeedLabel`）、「取消传输」按钮；导入按总字节推进，碎文件不刷屏。
- 安全弹出：`CM_Request_Device_Eject`，按 VetoType 区分「文件被占用」「不支持弹出」等文案；非热插拔盘只提示已可安全移除；镜像文件改为「仅从列表移除」；PFS 网络来源转为「断开 PfsNet」。
- 「诊断输出」标签页保留 pfsshell 会话原文与全部操作日志。
- 文件名编码：PFS 目录项存 UTF-8 原始字节；pfsshell 侧按 Latin-1 保真传输 UTF-8 字节，显示时再解码（`PfsNameEncoding`）。**不要**用 `StringSplitOptions.TrimEntries` 切路径 —— UTF-8 续字节 `0xA0`（如「传」）会被当 NBSP 剥掉，导致 `cd` 找不到目录。
- 上次连接的 PFS 网络 IP 记在 `%LocalAppData%\PS2-HDD-File-Manager\last-pfsnet-ip.txt`。

## 尚未实现

| 项目 | 现状 |
|------|------|
| 「一键下载ART2图集」按钮 | 占位。点击只提示「该功能尚未实现」，预留给「按游戏 ID 下载到当前分区 ART2/」(`MainForm.DownloadArt2Async`) |
| 拖出 / 剪贴板目标兼容性 | 目标必须支持顺序读取 IStream；随机 Seek、Clone 或并行交错读不回退到磁盘缓存。不回退到整文件缓存 |
| `CMD_STAT` / `CMD_GET_SESSION` / `CMD_SHUTDOWN` | 协议常量已定义，PS2 端未实现（返回 `ERR_UNSUPPORTED`），PC 端也不调用 |
| 心跳与空闲断连清理（协议 P4） | `PfsNetClient.PingAsync` 目前无调用点，没有 10 s 心跳；PS2 端也没有 30 s 无帧判死。目前只有控制连接断开时强制 `umount` |
| WNBD 驱动安装 | 未内置，界面也已隐藏 |

## 构建和运行

### 前置依赖（不在本仓库内）

`PS2-HDD-File-Manager.csproj` 用 `None Include` 把外部工具复制进输出的 `tools\`，这些路径**都在仓库之外**，必须先在 Windows 上就位：

| 复制到 | 引用路径（相对本仓库） |
|--------|------------------------|
| `tools\hdl_dump.exe` | `..\..\PFS-BatchKit-Manager\BAT\hdl_dump.exe` |
| `tools\wnbd-client.exe` | `..\..\PFS-BatchKit-Manager\BAT\wnbd-client.exe` |
| `tools\libwnbd.dll` | `..\..\PFS-BatchKit-Manager\BAT\libwnbd.dll` |
| `tools\pfsshell.exe` | `..\..\..\pfsshell\build-local-win32\pfsshell.exe` |

`pfsshell.exe` 使用源码编译产物，不从 `BAT` 目录拷贝：`build-release.ps1` 会调用 `C:\GitHub\BuildTools\scripts\build-pfsshell-win32.ps1` 从源码构建（用 `-SkipPfsshell` 跳过）。因此**单独 clone 本仓库无法直接编译**。

### 构建

```powershell
.\build-release.cmd                  # 编译 pfsshell → 编译 Release → 打 zip
.\build-release.ps1 -SkipPfsshell    # 跳过 pfsshell 编译
dotnet build .\PS2-HDD-File-Manager.csproj -c Release   # 仅编译
```

`Release` 构建结束后，csproj 里的 `ZipReleaseOutput` 目标会在 `bin\Release\` 生成 `PS2-HDD-File-Manager.zip`（剔除 `*.pdb`）。这一步用的是 PowerShell 的 `Compress-Archive`（即 `System.IO.Compression`），**不依赖 7-Zip**。

### 运行

运行 `bin\Release\net8.0-windows\PS2-HDD-File-Manager.exe`。`app.manifest` 声明 `requireAdministrator`，程序会请求管理员权限 —— 读物理盘与所有写操作都需要。

写入 PFS 与改动 APA 分区表都有风险，操作前请先备份硬盘或镜像。

## 测试

`Tests/` 是一个控制台程序（**21 条断言**，进程退出码 = 失败数），只覆盖不依赖硬件的纯逻辑：

- `PfsNameEncoding` 与 `PfsShellClient.ParseDirectoryEntries`：UTF-8 ↔ Latin-1 保真、`ls -l` 解析、路径切分（含 `0xA0` 续字节回归）。
- `DiskSafeEject`：VetoType 5 / 8 的失败文案，以及非热插拔盘的安全移除提示。
- `PfsNetProtocol.FormatCommandError`：`__` 前缀分区删除失败的专用提示。

主项目 `Program.cs` 通过 `[assembly: InternalsVisibleTo("PS2-HDD-File-Manager.Tests")]` 暴露 internal 类型给测试。

在 Windows 上运行（测试工程为 `net8.0-windows` + WinForms，Linux/macOS 上无法构建）：

```powershell
dotnet run --project Tests\PS2-HDD-File-Manager.Tests.csproj
```

## 持续集成（GitHub Actions）

统一工作流 `../.github/workflows/build.yml` 中的 `pc-release` job 在 push / pull_request 时运行，也可手动触发。使用 `windows-latest`、.NET 8 和 362053534/pfsshell 的 Windows 原生编译产物，执行 `Tests` 后发布 `PS2-HDD-File-Manager-Release-windows.zip`。macOS 和 PS2 使用同一工作流中的独立 job，不参与 Windows 编译。

原有工具依赖布局保持不变；因为 C# 项目移入 `Windows/`，csproj 的相对路径相应增加一级。独立测试通过同目录内的 ProjectReference 引用 Windows 主项目，不引用 macOS。旧 Actions 通过根目录 Tests 中的薄项目转接这些测试，并将产物输出到旧工作流要求的根目录 bin/Release。

## 开发测试数据

- `TestData/*.img` 被 Git 忽略（`TestData/.gitignore`），也不会随发行包复制。开发目录可自备一个 `test-ps2-hdd.img`（**该镜像不在仓库内**）：1 GiB 的独立 APA/PFS 测试盘，含 `__test` PFS 分区与 `TEST` 目录，用「加载硬盘镜像」打开即可验证导入、导出、重命名、删除和目录操作，不影响真实 PS2 HDD 或 U 盘。
- 仓库内附带 `TestData/中文测试/`（`测试A.pdb`、`测试文件.txt`），作为中文文件名的导入 / 剪贴板手工测试样本，没有代码引用。

## 目录结构

```
MainForm.cs                  Windows 单窗口 UI + 全部交互流程（WinForms）
../macOS/                    独立 Swift 客户端，不引用本工程
Models/                      PfsEntry
Services/                    pfsshell 会话、进程执行、盘符发现、安全弹出、
                             APA/PFS 空间与分区表解析、剪贴板与虚拟文件
Services/PfsNet/             PfsNet 协议常量、编解码、客户端、APA 扇区源
Tests/                       断言式回归测试（见上）
../ps2-server/               独立 PS2 服务端与线上协议
build-release.ps1/.cmd       Windows 发布脚本
build-release-mac.sh         macOS 发布脚本（生成 .app 与 zip）
```

PS2 端的实现状态、协议细节与编译方式见 [`ps2-server/README.md`](ps2-server/README.md) 与 [`PS2 协议`](../ps2-server/PROTOCOL.md)。

## 分区创建容量检查

创建表单默认填入当前布局可以完整分配的容量，分别计算实际磁盘的单段上限、空闲块与对齐和最多 64 个子分区。确认前与写入前都会检查；本地 pfsshell 服务入口还会重新读取布局预检。以 1TB 日志的布局为例，953728M 会在写入前被拒绝，建议 953344M（931G），避免“创建、格式化后再发现容量不符”。2TB 的单段上限按 SDK 规则计算为 32GiB，不存在固定 900 多 GiB 的整盘限制。

`Tests/AllocationChecks.cs` 覆盖原始日志、推荐容量可重放、2TB、碎片占满段数、无写入规划和非法范围；会随原有 Windows 回归入口执行。发行工具由统一工作流直接编译 `362053534/pfsshell` 源码，分配不满不格式化、不返回成功。

## HDL 游戏较多时的连接优化

初次本地连接由 ApaPartitionTableReader 一次读取 APA 元数据，按主分区类型
0x0100 筛选 PFS；不再逐个启动 pfsshell 尝试挂载 HDL、MBR 和子分区。容量显示
复用同次读取的布局，包含主/子分区的大小。名称按 pfsshell 的 Latin-1 保真字节
方式传递，显示时还原 UTF-8，避免丢失中文名称或结尾的0xA0字节。

概览仅用于显示。返回分区列表、切换系统分区显示及显示容量时复用快照；手动刷新、
连接/切换来源、分区变更后的列表加载会失效并重新读取。所有分区写入前的布局读取
和写后复核仍走原有的新鲜读取路径。PFS 文件系统是否可浏览在打开分区时检查。

网络模式复用现有 LIST_PARTITIONS/GET_APA_FREE 协议，先填充分区列表再读取容量；
旧 ELF 只返回主分区长度的列表字段不作为精确总容量显示。ELF、SDK、工作流不改动。

Tests/ConnectionChecks.cs 覆盖500个HDL分区、PFS主/子分区筛选、主/子分区容量、
中文名称保真和概览后重新校验损坏头。Mac上的.NET检查和Windows交叉编译不替代
Windows界面运行与真实HDL硬盘的前后耗时验证。


### 文件直写与旧缓存

本地和网络的复制、拖出使用同一组虚拟文件描述符与按需读取流，长度查询不启动源读取。有界队列最多保留 4 个 512 KiB 数据块，另加当前读写块；不会在 `%LOCALAPPDATA%/PS2-HDD-File-Manager/Clipboard` 生成整文件缓存。不支持流的目标会明确失败，不再回退到整文件落盘。网络来源一次只允许一个实际内容读取，避免并行交错消费阻塞共享控制连接。

文件交换只通过复制、粘贴和拖拽。独立的导入/导出文件选择框、事件处理及专用落盘封装已经删除。复制到资源管理器时，由资源管理器管理它自己的目标文件提交与取消行为。虚拟文件流仍共用同一套递归、进度、冲突确认、空间检查与取消逻辑。

必须随客户端重新构建 pfsshell，二进制导出、分区分配保护和显式会话接口已纳入 `362053534/pfsshell` 源码，构建不再应用源码补丁；两端 Actions 工具缓存已更新。新客户端配旧工具会明确报错，不回退到缓存。PS2 ELF 与传输协议不变。旧版本遗留的 Clipboard 目录不会自动清理；关闭旧版客户端、完成旧剪贴板操作后可自行检查并删除其内容。设置与连接信息仍可保存在应用数据目录。

Windows 应用源码已在 Mac 交叉编译；核心流、真实 pfsshell 镜像读回及有界缓冲/取消测试在 Mac.NET 上执行。Windows Explorer/OLE 的复制、拖出与取消仍需要在实际 Windows 机器验收。


### 统一文件操作入口

保留右键复制/粘贴、Ctrl+C/Ctrl+V、拖入和拖出。删除独立导入/导出入口以及只由它们调用的文件保存包装层。文件传输方向的底层 put/get、二进制读取、上传保护、冲突检测、空间检查、进度和取消仍保留；它们是复制粘贴及拖拽所需的共享能力。
