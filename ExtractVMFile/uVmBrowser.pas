unit uVmBrowser;

{ 高层封装：打开磁盘镜像 -> 枚举卷 -> 浏览目录 / 提取文件。
  完全由纯 Delphi 原生实现，无需外部程序或托管运行时。 }

interface

uses
  System.SysUtils, System.Classes, uDiskBase, uFileSystem, uPartition;

type
  TVmVolumeInfo = record
    Index: Integer;
    Identity: string;
    TypeStr: string;
    Size: Int64;
  end;

  TVmBrowser = class
  private
    FFileName: string;
    FDisk: TReadOnlyStream;
    FPartitions: TPartitionEntries;
    FVolStreams: array of TReadOnlyStream;
    FCurrentFs: IFileSystem;
    FCurrentIndex: Integer;
  public
    constructor Create(const FileName: string);
    destructor Destroy; override;
    function VolumeCount: Integer;
    function VolumeInfo(Index: Integer): TVmVolumeInfo;
    { 打开指定卷的文件系统；成功返回 True。成功时会保持该卷为当前卷。 }
    function OpenVolume(Index: Integer): Boolean;
    function CurrentFsName: string;
    function CurrentVolumeLabel: string;
    function CurrentVolumeSize: Int64;
    function ListDir(const Path: string): TFsEntries;
    function ReadFile(const Path: string; OutStream: TStream): Int64;
    function ReadHead(const VmPath: string; MaxBytes: Integer): TBytes;
    { 将镜像内文件提取到本地文件，返回是否成功。 }
    function ExtractToFile(const VmPath, LocalFile: string; out Bytes: Int64): Boolean;
    property FileName: string read FFileName;
  end;

implementation

uses
  uVirtualDisk, uFsDetect;

constructor TVmBrowser.Create(const FileName: string);
begin
  inherited Create;
  FFileName := FileName;
  FCurrentIndex := -1;
  FDisk := OpenDiskImage(FileName);
  try
    FPartitions := ParsePartitions(FDisk);
  except
    on E: Exception do
    begin
      FDisk.Free;
      FDisk := nil;
      raise;
    end;
  end;
  SetLength(FVolStreams, Length(FPartitions));
end;

destructor TVmBrowser.Destroy;
var
  I: Integer;
begin
  FCurrentFs := nil;
  for I := 0 to High(FVolStreams) do
    FVolStreams[I].Free;
  FDisk.Free;
  inherited;
end;

function TVmBrowser.VolumeCount: Integer;
begin
  Result := Length(FPartitions);
end;

function TVmBrowser.VolumeInfo(Index: Integer): TVmVolumeInfo;
begin
  Result.Index := Index;
  Result.Identity := FPartitions[Index].Identity;
  Result.TypeStr := FPartitions[Index].TypeStr;
  Result.Size := FPartitions[Index].Length;
end;

function TVmBrowser.OpenVolume(Index: Integer): Boolean;
begin
  Result := False;
  if (Index < 0) or (Index >= Length(FPartitions)) then
    Exit;
  FCurrentFs := nil;
  if FVolStreams[Index] = nil then
    FVolStreams[Index] := OpenPartition(FDisk, FPartitions[Index]);
  FCurrentFs := OpenFileSystem(FVolStreams[Index]);
  if FCurrentFs <> nil then
    FCurrentIndex := Index
  else
    FCurrentIndex := -1;
  Result := FCurrentFs <> nil;
end;

function TVmBrowser.CurrentFsName: string;
begin
  if FCurrentFs <> nil then
    Result := FCurrentFs.FsName
  else
    Result := '';
end;

function TVmBrowser.CurrentVolumeLabel: string;
begin
  if FCurrentFs <> nil then
    Result := FCurrentFs.VolumeLabel
  else
    Result := '';
end;

function TVmBrowser.CurrentVolumeSize: Int64;
begin
  if FCurrentFs <> nil then
    Result := FCurrentFs.VolumeSize
  else
    Result := 0;
end;

function TVmBrowser.ListDir(const Path: string): TFsEntries;
begin
  if FCurrentFs = nil then
    raise EVDiskError.Create('尚未打开任何卷');
  Result := FCurrentFs.ListDir(Path);
end;

function TVmBrowser.ReadFile(const Path: string; OutStream: TStream): Int64;
begin
  if FCurrentFs = nil then
    raise EVDiskError.Create('尚未打开任何卷');
  Result := FCurrentFs.ReadFile(Path, OutStream);
end;

function TVmBrowser.ReadHead(const VmPath: string; MaxBytes: Integer): TBytes;
begin
  if FCurrentFs = nil then
    raise EVDiskError.Create('尚未打开任何卷');
  Result := FCurrentFs.ReadHead(VmPath, MaxBytes);
end;

function TVmBrowser.ExtractToFile(const VmPath, LocalFile: string; out Bytes: Int64): Boolean;
var
  FS: TFileStream;
begin
  Result := False;
  Bytes := 0;
  FS := TFileStream.Create(LocalFile, fmCreate);
  try
    Bytes := ReadFile(VmPath, FS);
    Result := True;
  finally
    FS.Free;
  end;
end;

end.