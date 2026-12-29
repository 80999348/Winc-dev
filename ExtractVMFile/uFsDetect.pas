unit uFsDetect;

{ 文件系统探测：按签名依次尝试 NTFS / FAT / ext2-3-4。 }

interface

uses
  uDiskBase, uFileSystem;

{ 探测分区流所属文件系统并返回实例；无法识别返回 nil。分区流所有权仍归调用方。 }
function OpenFileSystem(Partition: TReadOnlyStream): IFileSystem;

implementation

uses
  uFsNtfs, uFsFat, uFsExt, uFsIso;

function OpenFileSystem(Partition: TReadOnlyStream): IFileSystem;
begin
  Result := nil;
  try
    Result := TryCreateNtfs(Partition);
  except
    Result := nil;
  end;
  if Result <> nil then
    Exit;
  try
    Result := TryCreateFat(Partition);
  except
    Result := nil;
  end;
  if Result <> nil then
    Exit;
  try
    Result := TryCreateExt(Partition);
  except
    Result := nil;
  end;
  if Result <> nil then
    Exit;
  try
    Result := TryCreateIso(Partition);
  except
    Result := nil;
  end;
end;

end.