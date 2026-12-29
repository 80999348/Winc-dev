unit uFileSystem;

{ 文件系统通用接口与公共类型。各具体文件系统（NTFS/FAT/ext）实现 IFileSystem。 }

interface

uses
  System.SysUtils, System.Classes, uDiskBase;

type
  TFsEntry = record
    Name: string;
    IsDir: Boolean;
    Size: Int64;
    Modified: TDateTime;
  end;

  TFsEntries = TArray<TFsEntry>;

  IFileSystem = interface
    ['{7C3E2A10-1111-4A2B-9C3D-000000000001}']
    function FsName: string;
    function VolumeSize: Int64;
    function VolumeLabel: string;
    function ListDir(const Path: string): TFsEntries;
    { 读取文件内容写入 OutStream，返回写入字节数。文件不存在或失败抛异常。 }
    function ReadFile(const Path: string; OutStream: TStream): Int64;
    { 读取文件前 MaxBytes 字节（用于类型识别），失败返回空数组。 }
    function ReadHead(const Path: string; MaxBytes: Integer): TBytes;
  end;

{ 规范化路径：统一使用反斜杠，保证以 '\' 开头，去掉末尾多余 '\'（根除外） }
function NormalizePath(const Path: string): string;
{ 拆分路径为组件（不含空串） }
function SplitPath(const Path: string): TArray<string>;

implementation

function NormalizePath(const Path: string): string;
var
  S: string;
begin
  S := StringReplace(Path, '/', '\', [rfReplaceAll]);
  S := Trim(S);
  if (S = '') or (S[1] <> '\') then
    S := '\' + S;
  while (Length(S) > 1) and (S[Length(S)] = '\') do
    Delete(S, Length(S), 1);
  Result := S;
end;

function SplitPath(const Path: string): TArray<string>;
var
  S: string;
  Parts: TArray<string>;
  I, N: Integer;
begin
  S := NormalizePath(Path);
  Parts := S.Split(['\'], TStringSplitOptions.ExcludeEmpty);
  N := Length(Parts);
  SetLength(Result, N);
  for I := 0 to N - 1 do
    Result[I] := Parts[I];
end;

end.