unit uFsFat;

{ FAT12/16/32 只读解析：引导扇区、FAT 表、目录项(含长文件名)、簇链读取。 }

interface

uses
  System.SysUtils, System.Classes, uDiskBase, uFileSystem;

type
  TFatDirEntry = record
    Name: string;
    Attr: Byte;
    FirstCluster: Int64;
    Size: Int64;
    Modified: TDateTime;
    IsDir: Boolean;
  end;

  TFatFileSystem = class(TInterfacedObject, IFileSystem)
  private
    FBase: TReadOnlyStream;
    FBytesPerSector: Integer;
    FSectorsPerCluster: Integer;
    FReservedSectors: Integer;
    FNumFats: Integer;
    FRootEntryCount: Integer;
    FFatSize: Int64;          // 每 FAT 占扇区数
    FTotalSectors: Int64;
    FFirstDataSector: Int64;
    FFirstRootSector: Int64;
    FRootDirSectors: Int64;
    FCountClusters: Int64;
    FFatType: Integer;        // 12 / 16 / 32
    FRootCluster: Int64;
    FFat: TBytes;
    procedure LoadBoot;
    function FatNext(Cluster: Int64): Int64;
    function ReadClusterChain(StartCluster, MaxBytes: Int64): TBytes;
    function ReadRootDir: TBytes;
    function ParseDir(const Data: TBytes): TArray<TFatDirEntry>;
    function FindInData(const Data: TBytes; const AName: string): TFatDirEntry;
    function Locate(const Path: string): TFatDirEntry;
  public
    constructor Create(Partition: TReadOnlyStream);
    function FsName: string;
    function VolumeSize: Int64;
    function VolumeLabel: string;
    function ListDir(const Path: string): TFsEntries;
    function ReadFile(const Path: string; OutStream: TStream): Int64;
    function ReadHead(const Path: string; MaxBytes: Integer): TBytes;
  end;

function TryCreateFat(Partition: TReadOnlyStream): IFileSystem;

implementation


const
  SIG_FAT12: array[0..4] of AnsiChar = 'FAT12';
  SIG_FAT16: array[0..4] of AnsiChar = 'FAT16';
  SIG_FAT32: array[0..4] of AnsiChar = 'FAT32';

function FatDateTime(Date, Time: Word): TDateTime;
var
  Y, M, D, H, Mi, S: Word;
begin
  if Date = 0 then
    Exit(0);
  Y := 1980 + ((Date shr 9) and $7F);
  M := (Date shr 5) and $0F;
  D := Date and $1F;
  H := (Time shr 11) and $1F;
  Mi := (Time shr 5) and $3F;
  S := (Time and $1F) * 2;
  if (M < 1) or (M > 12) or (D < 1) or (D > 31) then
    Exit(0);
  try
    Result := EncodeDate(Y, M, D) + EncodeTime(H, Mi, S, 0);
  except
    Result := 0;
  end;
end;

function FatShortName(P: PByte): string;
var
  Base, Ext: string;
  I: Integer;
begin
  Base := '';
  for I := 0 to 7 do
    if P[I] <> $20 then
      Base := Base + Char(P[I]);
  Ext := '';
  for I := 8 to 10 do
    if P[I] <> $20 then
      Ext := Ext + Char(P[I]);
  Result := Base;
  if Ext <> '' then
    Result := Result + '.' + Ext;
end;

function DecodeLfn(const Data: TBytes; P: Integer): string;
var
  Codes: array[0..12] of Word;
  K, I: Integer;
  W: Word;
begin
  K := 0;
  for I := 0 to 4 do
  begin
    Codes[K] := RdU16(@Data[P + 1 + I * 2]);
    Inc(K);
  end;
  for I := 0 to 5 do
  begin
    Codes[K] := RdU16(@Data[P + 14 + I * 2]);
    Inc(K);
  end;
  for I := 0 to 1 do
  begin
    Codes[K] := RdU16(@Data[P + 28 + I * 2]);
    Inc(K);
  end;
  Result := '';
  for I := 0 to 12 do
  begin
    W := Codes[I];
    if (W = 0) or (W = $FFFF) then
      Break;
    Result := Result + Char(W);
  end;
end;

constructor TFatFileSystem.Create(Partition: TReadOnlyStream);
begin
  inherited Create;
  FBase := Partition;
  LoadBoot;
end;

procedure TFatFileSystem.LoadBoot;
var
  B: TBytes;
  TotalSectors16: Word;
  TotalSectors32: Cardinal;
  FatSize16: Word;
  FatSize32: Cardinal;
  DataSectors: Int64;
begin
  B := FBase.ReadBytes(0, 512);
  if Length(B) < 512 then
    raise EVDiskError.Create('FAT 引导扇区读取失败');
  FBytesPerSector := RdU16(@B[11]);
  FSectorsPerCluster := B[13];
  FReservedSectors := RdU16(@B[14]);
  FNumFats := B[16];
  FRootEntryCount := RdU16(@B[17]);
  TotalSectors16 := RdU16(@B[19]);
  FatSize16 := RdU16(@B[22]);
  TotalSectors32 := RdU32(@B[32]);
  FatSize32 := RdU32(@B[36]);
  if FBytesPerSector < 256 then
    raise EVDiskError.Create('FAT 扇区大小无效');
  if FSectorsPerCluster = 0 then
    raise EVDiskError.Create('FAT 簇大小无效');
  if TotalSectors16 <> 0 then
    FTotalSectors := TotalSectors16
  else
    FTotalSectors := TotalSectors32;
  if FatSize16 <> 0 then
    FFatSize := FatSize16
  else
    FFatSize := FatSize32;
  FRootDirSectors := (Int64(FRootEntryCount) * 32 + FBytesPerSector - 1) div FBytesPerSector;
  DataSectors := FTotalSectors - (FReservedSectors + Int64(FNumFats) * FFatSize + FRootDirSectors);
  FCountClusters := DataSectors div FSectorsPerCluster;
  FFirstDataSector := FReservedSectors + Int64(FNumFats) * FFatSize + FRootDirSectors;
  FFirstRootSector := FReservedSectors + Int64(FNumFats) * FFatSize;
  if FCountClusters < 4085 then
    FFatType := 12
  else if FCountClusters < 65525 then
    FFatType := 16
  else
    FFatType := 32;
  if FFatType = 32 then
    FRootCluster := RdU32(@B[44]);
  FFat := FBase.ReadBytes(Int64(FReservedSectors) * FBytesPerSector, Int64(FFatSize) * FBytesPerSector);
end;

function TFatFileSystem.FatNext(Cluster: Int64): Int64;
var
  Off: Int64;
  V: Cardinal;
begin
  Result := $0FFFFFFF;
  case FFatType of
    12:
      begin
        Off := Cluster + (Cluster div 2);
        if Off + 1 >= Length(FFat) then
          Exit;
        V := RdU16(@FFat[Off]);
        if (Cluster and 1) = 1 then
          Result := V shr 4
        else
          Result := V and $0FFF;
      end;
    16:
      begin
        Off := Cluster * 2;
        if Off + 1 >= Length(FFat) then
          Exit;
        Result := RdU16(@FFat[Off]);
      end;
  else
    begin
      Off := Cluster * 4;
      if Off + 3 >= Length(FFat) then
        Exit;
      Result := RdU32(@FFat[Off]) and $0FFFFFFF;
    end;
  end;
end;

function TFatFileSystem.ReadClusterChain(StartCluster, MaxBytes: Int64): TBytes;
var
  MS: TMemoryStream;
  Cluster: Int64;
  ClusterBytes: Int64;
  Off: Int64;
  Buf: TBytes;
  Guard, MaxGuard: Int64;
  Take: Integer;
begin
  MS := TMemoryStream.Create;
  try
    if StartCluster >= 2 then
    begin
      ClusterBytes := Int64(FSectorsPerCluster) * FBytesPerSector;
      SetLength(Buf, ClusterBytes);
      Cluster := StartCluster;
      MaxGuard := FCountClusters + 2;
      Guard := 0;
      while (Cluster >= 2) and (Guard <= MaxGuard) do
      begin
        Off := (FFirstDataSector + (Cluster - 2) * FSectorsPerCluster) * FBytesPerSector;
        if FBase.ReadAt(Off, Buf[0], Integer(ClusterBytes)) < ClusterBytes then
          FillChar(Buf[0], ClusterBytes, 0);
        Take := Integer(ClusterBytes);
        if (MaxBytes > 0) and (MS.Size + Take > MaxBytes) then
          Take := Integer(MaxBytes - MS.Size);
        if Take > 0 then
          MS.WriteBuffer(Buf[0], Take);
        if (MaxBytes > 0) and (MS.Size >= MaxBytes) then
          Break;
        Cluster := FatNext(Cluster);
        Inc(Guard);
      end;
    end;
    SetLength(Result, MS.Size);
    if MS.Size > 0 then
    begin
      MS.Position := 0;
      MS.ReadBuffer(Result[0], MS.Size);
    end;
  finally
    MS.Free;
  end;
end;

function TFatFileSystem.ReadRootDir: TBytes;
begin
  if FFatType = 32 then
    Result := ReadClusterChain(FRootCluster, 0)
  else
    Result := FBase.ReadBytes(FFirstRootSector * FBytesPerSector, FRootDirSectors * FBytesPerSector);
end;

function TFatFileSystem.ParseDir(const Data: TBytes): TArray<TFatDirEntry>;
var
  P: Integer;
  B0, Attr: Byte;
  Lfn: TArray<string>;
  E: TFatDirEntry;
  I: Integer;
  Name: string;
begin
  SetLength(Result, 0);
  SetLength(Lfn, 0);
  P := 0;
  while P + 32 <= Length(Data) do
  begin
    B0 := Data[P];
    if B0 = 0 then
      Break;
    if B0 = $E5 then
    begin
      SetLength(Lfn, 0);
      Inc(P, 32);
      Continue;
    end;
    Attr := Data[P + 11];
    if (Attr and $3F) = $0F then
    begin
      SetLength(Lfn, Length(Lfn) + 1);
      Lfn[High(Lfn)] := DecodeLfn(Data, P);
      Inc(P, 32);
      Continue;
    end;
    if (Attr and $08) <> 0 then
    begin
      SetLength(Lfn, 0);
      Inc(P, 32);
      Continue;
    end;
    FillChar(E, SizeOf(E), 0);
    E.Attr := Attr;
    E.IsDir := (Attr and $10) <> 0;
    E.FirstCluster := Int64(RdU16(@Data[P + 26])) or (Int64(RdU16(@Data[P + 20])) shl 16);
    E.Size := RdU32(@Data[P + 28]);
    E.Modified := FatDateTime(RdU16(@Data[P + 24]), RdU16(@Data[P + 22]));
    if Length(Lfn) > 0 then
    begin
      Name := '';
      for I := High(Lfn) downto 0 do
        Name := Name + Lfn[I];
      E.Name := Name;
    end
    else
      E.Name := FatShortName(@Data[P]);
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := E;
    SetLength(Lfn, 0);
    Inc(P, 32);
  end;
end;

function TFatFileSystem.FindInData(const Data: TBytes; const AName: string): TFatDirEntry;
var
  Entries: TArray<TFatDirEntry>;
  I: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Name := '';
  Entries := ParseDir(Data);
  for I := 0 to High(Entries) do
    if SameText(Entries[I].Name, AName) then
      Exit(Entries[I]);
end;

function TFatFileSystem.Locate(const Path: string): TFatDirEntry;
var
  Comps: TArray<string>;
  Data: TBytes;
  I: Integer;
  E: TFatDirEntry;
  Found: Boolean;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Name := '';
  Comps := SplitPath(Path);
  Data := ReadRootDir;
  for I := 0 to High(Comps) do
  begin
    E := FindInData(Data, Comps[I]);
    Found := E.Name <> '';
    if not Found then
      raise EVDiskError.CreateFmt('FAT 路径不存在：%s', [Path]);
    if I < High(Comps) then
    begin
      if not E.IsDir then
        raise EVDiskError.CreateFmt('FAT 路径不是目录：%s', [Comps[I]]);
      Data := ReadClusterChain(E.FirstCluster, 0);
    end
    else
      Result := E;
  end;
end;

function TFatFileSystem.ReadHead(const Path: string; MaxBytes: Integer): TBytes;
var
  E: TFatDirEntry;
  Sz: Int64;
begin
  Result := nil;
  E := Locate(Path);
  if E.IsDir then
    Exit;
  Sz := E.Size;
  if Sz > MaxBytes then
    Sz := MaxBytes;
  Result := ReadClusterChain(E.FirstCluster, Sz);
end;

function TFatFileSystem.FsName: string;
begin
  case FFatType of
    12: Result := 'FAT12';
    16: Result := 'FAT16';
  else
    Result := 'FAT32';
  end;
end;

function TFatFileSystem.VolumeSize: Int64;
begin
  Result := FBase.GetSize;
end;

function TFatFileSystem.VolumeLabel: string;
var
  Data: TBytes;
  I: Integer;
begin
  Result := '';
  // 卷标位于根目录的一个属性为 0x08 的目录项
  Data := ReadRootDir;
  if Length(Data) >= 32 then
    for I := 0 to (Length(Data) div 32) - 1 do
      if Data[I * 32 + 11] = $08 then
      begin
        Result := Trim(FatShortName(@Data[I * 32]));
        Break;
      end;
end;

function TFatFileSystem.ListDir(const Path: string): TFsEntries;
var
  Data: TBytes;
  Entries: TArray<TFatDirEntry>;
  I, N: Integer;
  E: TFatDirEntry;
begin
  if NormalizePath(Path) = '\' then
    Data := ReadRootDir
  else
  begin
    E := Locate(Path);
    if not E.IsDir then
      raise EVDiskError.CreateFmt('FAT 不是目录：%s', [Path]);
    Data := ReadClusterChain(E.FirstCluster, 0);
  end;
  Entries := ParseDir(Data);
  SetLength(Result, Length(Entries));
  N := 0;
  for I := 0 to High(Entries) do
  begin
    if (Entries[I].Name = '.') or (Entries[I].Name = '..') then
      Continue;
    Result[N].Name := Entries[I].Name;
    Result[N].IsDir := Entries[I].IsDir;
    if Entries[I].IsDir then
      Result[N].Size := 0
    else
      Result[N].Size := Entries[I].Size;
    Result[N].Modified := Entries[I].Modified;
    Inc(N);
  end;
  SetLength(Result, N);
end;

function TFatFileSystem.ReadFile(const Path: string; OutStream: TStream): Int64;
var
  E: TFatDirEntry;
  Data: TBytes;
begin
  E := Locate(Path);
  if E.IsDir then
    raise EVDiskError.CreateFmt('FAT 目标是目录，无法读取：%s', [Path]);
  Data := ReadClusterChain(E.FirstCluster, E.Size);
  if Length(Data) > 0 then
    OutStream.WriteBuffer(Data[0], Length(Data));
  Result := Length(Data);
end;

function TryCreateFat(Partition: TReadOnlyStream): IFileSystem;
var
  B: TBytes;
begin
  Result := nil;
  B := Partition.ReadBytes(0, 512);
  if Length(B) < 512 then
    Exit;
  if CompareMem(@B[54], @SIG_FAT12, 5) or CompareMem(@B[54], @SIG_FAT16, 5) or
     CompareMem(@B[82], @SIG_FAT32, 5) then
    Result := TFatFileSystem.Create(Partition);
end;

end.