# ExtractVMFileCli 命令行版

无界面命令行工具，复用 ExtractVMFile 的纯 Delphi 解析引擎（raw / img / vhd / vhdx / vmdk / qcow2 / vdi / iso，支持 MBR/GPT、LVM、NTFS / FAT / ext / ISO）。

## 构建

```powershell
& "C:\Program Files (x86)\Embarcadero\Studio\23.0\bin\dcc32.exe" -Q -B -E. ExtractVMFileCli.dpr
```

生成 `ExtractVMFileCli.exe`（Win32，无 VCL 依赖）。

## 用法

```text
ExtractVMFileCli volumes <image>
ExtractVMFileCli stat    <image> <vol> <path>
ExtractVMFileCli ls      <image> <vol> <path>
ExtractVMFileCli cat     <image> <vol> <path> <outfile|->
```

- `volumes`：输出 JSON 数组，每项包含 `index`、`type`、`size`、`fs`、`label`。
- `stat`：输出单个路径的 JSON 对象（字段同 `ls` 的单项；不存在时退出码 2）。
- `ls`：输出目录项的 JSON 数组，每项包含 `name`、`dir`、`size`、`mtime`（Unix 秒）和 `modified`（本地时间 ISO 格式）。
- `cat`：提取文件；`-` 表示直接写到标准输出（UTF-8 控制台无需转码，原始字节）。

退出码：`0` 成功；`1` 参数错误；`2` 镜像 / 卷 / 文件读取失败（错误信息输出到标准输出的 `error: ...`）。

## 示例

```powershell
.\ExtractVMFileCli.exe volumes "D:\OS\Metasploitable2-Linux\Metasploitable.vmdk"
.\ExtractVMFileCli.exe ls "D:\OS\Metasploitable2-Linux\Metasploitable.vmdk" 2 "\etc"
.\ExtractVMFileCli.exe cat "D:\OS\Metasploitable2-Linux\Metasploitable.vmdk" 2 "\etc\hostname" -
.\ExtractVMFileCli.exe cat "D:\OS\Metasploitable2-Linux\Metasploitable.vmdk" 2 "\etc\hostname" host.txt
```

Winc 后端（`crates/winc-backend/src/remote/vm.rs`）内嵌该 exe，并把镜像作为只读远端文件系统接入。

## 约定

- 卷编号 `vol` 来自 `volumes` 的 `index`（从 0 开始）。
- 镜像内路径使用 `\` 或 `/` 均可，自动规范化并补齐根目录。
- 输出总是 UTF-8；控制台代码页被设为 65001。

## 在 Winc 仓库中的位置

- Delphi 源码：`ExtractVMFile/`（本目录）
- Winc 构建时内嵌的程序：`crates/winc-backend/resources/ExtractVMFileCli.exe`
- 修改本目录源码后重新生成内嵌程序：

```powershell
& "C:\Program Files (x86)\Embarcadero\Studio\23.0\bin\dcc32.exe" -Q -B -E. ExtractVMFileCli.dpr
Copy-Item ExtractVMFileCli.exe ..\crates\winc-backend\resources\ExtractVMFileCli.exe -Force
```
