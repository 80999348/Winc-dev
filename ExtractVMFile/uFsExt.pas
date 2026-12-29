unit uFsExt;

{ ext2/3/4 只读解析：超级块、块组描述符、inode、extent 树与经典间接块寻址、目录项。 }

interface

uses
  System.SysUtils, System.Classes, System.DateUtils, uDiskBase, uFileSystem;

type
  TExtInode = record
    Mode: Word;
    Size: Int64;
    MTime: UInt32;
    Flags: Cardinal;
    IBlock: TBytes;   // 60 字节
    IsDir: Boolean;
  end;

  TExtDirEntry = record
    Ino: Cardinal;
    Name: string;
    FileType: Byte;
    Found: Boolean;
  end;

  TExtFileSystem = class(TInterfacedObject, IFileSystem)
  private
    FBase: TReadOnlyStream;
    FBlockSize: Int64;
    FInodeSize: Integer;
    FInodesPerGroup: Int64;
    FFirstDataBlock: Int64;
    FGdtOffset: Int64;
    FDescSize: Integer;
    FVolumeName: string;
    FTotalBlocks: Int64;
    procedure LoadSuper;
    function ReadBlock(BlockNum: Int64): TBytes;
    function ReadInode(Ino: Int64): TBytes;
    function ParseInode(const Buf: TBytes): TExtInode;
    function ExtentLookup(const Node: TBytes; Lb: Int64): Int64;
    function ReadPtrBlock(BlockNum: Int64; Index: Int64): Int64;
    function ClassicLookup(const IBlock: TBytes; Lb: Int64): Int64;
    function GetPhysicalBlock(const Inode: TExtInode; Lb: Int64): Int64;
    function ReadInodeData(const Inode: TExtInode; Size: Int64): TBytes;
    function ParseDir(const Data: TBytes): TArray<TExtDirEntry>;
    function ResolveInode(const Path: string): Int64;
  public
    constructor Create(Partition: TReadOnlyStream);
    function FsName: string;
    function VolumeSize: Int64;
    function VolumeLabel: string;
    function ListDir(const Path: string): TFsEntries;
    function ReadFile(const Path: string; OutStream: TStream): Int64;
    function ReadHead(const Path: string; MaxBytes: Integer): TBytes;
  end;

function TryCreateExt(Partition: TReadOnlyStream): IFileSystem;

implementation

const
  EXT_MAGIC = $EF53;
  EXTENTS_FL = $80000;
  EXTENT_MAGIC = $F30A;

function UnixToDateTime(Secs: UInt32): TDateTime;
begin
  if Secs = 0 then
    Exit(0);
  Result := EncodeDate(1970, 1, 1) + (Secs / 86400.0);
  try
    Result := TTimeZone.Local.ToLocalTime(Result);
  except
    ;
  end;
end;

constructor TExtFileSystem.Create(Partition: TReadOnlyStream);
begin
  inherited Create;
  FBase := Partition;
  LoadSuper;
end;

procedure TExtFileSystem.LoadSuper;
var
  SB: TBytes;
  LogBlockSize: Cardinal;
  RevLevel: Cardinal;
  Incompat: Cardinal;
  DescSize: Word;
  I2: Integer;
begin
  SB := FBase.ReadBytes(1024, 1024);
  if (Length(SB) < 256) or (RdU16(@SB[56]) <> EXT_MAGIC) then
    raise EVDiskError.Create('ext 超级块魔数无效');
  FInodesPerGroup := RdU32(@SB[40]);
  FFirstDataBlock := RdU32(@SB[20]);
  LogBlockSize := RdU32(@SB[24]);
  FBlockSize := Int64(1024) shl LogBlockSize;
  FTotalBlocks := RdU32(@SB[4]);
  RevLevel := RdU32(@SB[76]);
  FInodeSize := RdU16(@SB[88]);
  if (RevLevel = 0) or (FInodeSize < 128) then
    FInodeSize := 128;
  Incompat := RdU32(@SB[96]);
  DescSize := RdU32(@SB[254]);
  FDescSize := 32;
  if ((Incompat and $80) <> 0) and (DescSize > 32) then
    FDescSize := DescSize;
  FVolumeName := '';
  for I2 := 0 to 15 do
    if SB[120 + I2] <> 0 then
      FVolumeName := FVolumeName + Char(SB[120 + I2]);
  FVolumeName := Trim(FVolumeName);
  FGdtOffset := (FFirstDataBlock + 1) * FBlockSize;
  if FInodesPerGroup = 0 then
    raise EVDiskError.Create('ext inode 每组合数无效');
end;

function TExtFileSystem.ReadBlock(BlockNum: Int64): TBytes;
begin
  if BlockNum <= 0 then
  begin
    SetLength(Result, FBlockSize);
    FillChar(Result[0], FBlockSize, 0);
    Exit;
  end;
  Result := FBase.ReadBytes(BlockNum * FBlockSize, FBlockSize);
  if Length(Result) < FBlockSize then
  begin
    SetLength(Result, FBlockSize);
    // 读取不足则补零
  end;
end;

function TExtFileSystem.ReadInode(Ino: Int64): TBytes;
var
  Group, Index: Int64;
  Gd: TBytes;
  InodeTable: Int64;
  Off: Int64;
begin
  if Ino < 1 then
    raise EVDiskError.Create('ext inode 编号无效');
  Group := (Ino - 1) div FInodesPerGroup;
  Index := (Ino - 1) mod FInodesPerGroup;
  Gd := FBase.ReadBytes(FGdtOffset + Group * FDescSize, FDescSize);
  if Length(Gd) < 12 then
    raise EVDiskError.Create('ext 块组描述符读取失败');
  InodeTable := Int64(RdU32(@Gd[8]));
  Off := InodeTable * FBlockSize + Index * FInodeSize;
  Result := FBase.ReadBytes(Off, FInodeSize);
  if Length(Result) < FInodeSize then
    raise EVDiskError.Create('ext inode 读取失败');
end;

function TExtFileSystem.ParseInode(const Buf: TBytes): TExtInode;
var
  SizeLo, SizeHi: UInt32;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Mode := RdU16(@Buf[0]);
  SizeLo := RdU32(@Buf[4]);
  Result.MTime := RdU32(@Buf[16]);
  Result.Flags := RdU32(@Buf[32]);
  Result.IsDir := (Result.Mode and $F000) = $4000;
  SizeHi := RdU32(@Buf[108]);
  Result.Size := SizeLo;
  if (Result.Mode and $F000) = $8000 then
    Result.Size := Int64(SizeLo) or (Int64(SizeHi) shl 32);
  SetLength(Result.IBlock, 60);
  Move(Buf[40], Result.IBlock[0], 60);
end;

function TExtFileSystem.ExtentLookup(const Node: TBytes; Lb: Int64): Int64;
var
  Magic, Depth, Entries: Word;
  I, Base, Best: Integer;
  EeBlock: Cardinal;
  EeLen: Word;
  ActualLen: Int64;
  EeStart: UInt64;
  Child: Int64;
  EiBlock: Cardinal;
  ChildData: TBytes;
begin
  Result := -1;
  if Length(Node) < 12 then
    Exit;
  Magic := RdU16(@Node[0]);
  if Magic <> EXTENT_MAGIC then
    Exit;
  Entries := RdU16(@Node[2]);
  Depth := RdU16(@Node[6]);
  if Depth = 0 then
  begin
    for I := 0 to Entries - 1 do
    begin
      Base := 12 + I * 12;
      if Base + 12 > Length(Node) then
        Break;
      EeBlock := RdU32(@Node[Base]);
      EeLen := RdU16(@Node[Base + 4]);
      EeStart := (UInt64(RdU16(@Node[Base + 6])) shl 32) or RdU32(@Node[Base + 8]);
      if EeLen > 32768 then
        ActualLen := EeLen - 32768
      else
        ActualLen := EeLen;
      if (Lb >= Int64(EeBlock)) and (Lb < Int64(EeBlock) + ActualLen) then
        Exit(Int64(EeStart) + (Lb - Int64(EeBlock)));
    end;
  end
  else
  begin
    Best := -1;
    Child := 0;
    for I := 0 to Entries - 1 do
    begin
      Base := 12 + I * 12;
      if Base + 12 > Length(Node) then
        Break;
      EiBlock := RdU32(@Node[Base]);
      if Lb >= Int64(EiBlock) then
      begin
        Best := Integer(EiBlock);
        Child := Int64((UInt64(RdU16(@Node[Base + 8])) shl 32) or RdU32(@Node[Base + 4]));
      end;
    end;
    if (Best < 0) or (Child = 0) then
      Exit(-1);
    ChildData := ReadBlock(Child);
    Result := ExtentLookup(ChildData, Lb);
  end;
end;

function TExtFileSystem.ReadPtrBlock(BlockNum: Int64; Index: Int64): Int64;
var
  Blk: TBytes;
  Off: Int64;
begin
  Result := 0;
  if BlockNum <= 0 then
    Exit;
  Blk := ReadBlock(BlockNum);
  Off := Index * 4;
  if Off + 4 > Length(Blk) then
    Exit;
  Result := Int64(RdU32(@Blk[Off]));
end;

function TExtFileSystem.ClassicLookup(const IBlock: TBytes; Lb: Int64): Int64;
var
  Ptrs: array[0..14] of Int64;
  I: Integer;
  AddrPerBlock: Int64;
  L: Int64;
  B1, B2: Int64;
begin
  Result := 0;
  for I := 0 to 14 do
    Ptrs[I] := Int64(RdU32(@IBlock[I * 4]));
  AddrPerBlock := FBlockSize div 4;
  L := Lb;
  if L < 12 then
    Exit(Ptrs[L]);
  Dec(L, 12);
  if L < AddrPerBlock then
    Exit(ReadPtrBlock(Ptrs[12], L));
  Dec(L, AddrPerBlock);
  if L < AddrPerBlock * AddrPerBlock then
  begin
    B1 := ReadPtrBlock(Ptrs[13], L div AddrPerBlock);
    Exit(ReadPtrBlock(B1, L mod AddrPerBlock));
  end;
  Dec(L, AddrPerBlock * AddrPerBlock);
  if L < AddrPerBlock * AddrPerBlock * AddrPerBlock then
  begin
    B2 := ReadPtrBlock(Ptrs[14], L div (AddrPerBlock * AddrPerBlock));
    B1 := ReadPtrBlock(B2, (L div AddrPerBlock) mod AddrPerBlock);
    Exit(ReadPtrBlock(B1, L mod AddrPerBlock));
  end;
end;

function TExtFileSystem.GetPhysicalBlock(const Inode: TExtInode; Lb: Int64): Int64;
begin
  if (Inode.Flags and EXTENTS_FL) <> 0 then
    Result := ExtentLookup(Inode.IBlock, Lb)
  else
    Result := ClassicLookup(Inode.IBlock, Lb);
end;

function TExtFileSystem.ReadInodeData(const Inode: TExtInode; Size: Int64): TBytes;
var
  MS: TMemoryStream;
  NumBlocks, Lb: Int64;
  Phys: Int64;
  Blk: TBytes;
  Take: Integer;
begin
  MS := TMemoryStream.Create;
  try
    NumBlocks := CeilDiv(Size, FBlockSize);
    for Lb := 0 to NumBlocks - 1 do
    begin
      Phys := GetPhysicalBlock(Inode, Lb);
      if Phys <= 0 then
      begin
        SetLength(Blk, FBlockSize);
        FillChar(Blk[0], FBlockSize, 0);
      end
      else
        Blk := ReadBlock(Phys);
      Take := Integer(FBlockSize);
      if MS.Size + Take > Size then
        Take := Integer(Size - MS.Size);
      if Take > 0 then
        MS.WriteBuffer(Blk[0], Take);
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

function TExtFileSystem.ParseDir(const Data: TBytes): TArray<TExtDirEntry>;
var
  P: Integer;
  Ino: Cardinal;
  RecLen: Word;
  NameLen: Byte;
  E: TExtDirEntry;
  K: Integer;
begin
  SetLength(Result, 0);
  P := 0;
  while P + 8 <= Length(Data) do
  begin
    Ino := RdU32(@Data[P]);
    RecLen := RdU16(@Data[P + 4]);
    NameLen := Data[P + 6];
    if (RecLen < 8) or (P + RecLen > Length(Data)) then
      Break;
    if (Ino <> 0) and (NameLen > 0) and (P + 8 + NameLen <= Length(Data)) then
    begin
      FillChar(E, SizeOf(E), 0);
      E.Ino := Ino;
      E.FileType := Data[P + 7];
      E.Name := '';
      for K := 0 to NameLen - 1 do
        E.Name := E.Name + Char(Data[P + 8 + K]);
      E.Found := True;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := E;
    end;
    Inc(P, RecLen);
  end;
end;

function TExtFileSystem.ResolveInode(const Path: string): Int64;
var
  Comps: TArray<string>;
  I: Integer;
  Cur: Int64;
  Inode: TExtInode;
  DirData: TBytes;
  Entries: TArray<TExtDirEntry>;
  J: Integer;
  Found: Boolean;
begin
  Comps := SplitPath(Path);
  Cur := 2; // 根目录固定 inode 2
  for I := 0 to High(Comps) do
  begin
    Inode := ParseInode(ReadInode(Cur));
    DirData := ReadInodeData(Inode, Inode.Size);
    Entries := ParseDir(DirData);
    Found := False;
    for J := 0 to High(Entries) do
      if SameText(Entries[J].Name, Comps[I]) then
      begin
        Cur := Entries[J].Ino;
        Found := True;
        Break;
      end;
    if not Found then
      raise EVDiskError.CreateFmt('ext 路径不存在：%s', [Path]);
  end;
  Result := Cur;
end;

function TExtFileSystem.ReadHead(const Path: string; MaxBytes: Integer): TBytes;
var
  Inode: TExtInode;
  Sz: Int64;
begin
  Result := nil;
  Inode := ParseInode(ReadInode(ResolveInode(Path)));
  if Inode.IsDir then
    Exit;
  Sz := Inode.Size;
  if Sz > MaxBytes then
    Sz := MaxBytes;
  if Sz <= 0 then
    Exit;
  Result := ReadInodeData(Inode, Sz);
end;

function TExtFileSystem.FsName: string;
begin
  Result := 'ext2/3/4';
end;

function TExtFileSystem.VolumeSize: Int64;
begin
  if FTotalBlocks > 0 then
    Result := FTotalBlocks * FBlockSize
  else
    Result := FBase.GetSize;
end;

function TExtFileSystem.VolumeLabel: string;
begin
  Result := FVolumeName;
end;

function TExtFileSystem.ListDir(const Path: string): TFsEntries;
var
  Ino: Int64;
  Inode, ChildInode: TExtInode;
  DirData: TBytes;
  Entries: TArray<TExtDirEntry>;
  I, N: Integer;
begin
  Ino := ResolveInode(Path);
  Inode := ParseInode(ReadInode(Ino));
  if not Inode.IsDir then
    raise EVDiskError.CreateFmt('ext 不是目录：%s', [Path]);
  DirData := ReadInodeData(Inode, Inode.Size);
  Entries := ParseDir(DirData);
  SetLength(Result, Length(Entries));
  N := 0;
  for I := 0 to High(Entries) do
  begin
    if (Entries[I].Name = '.') or (Entries[I].Name = '..') then
      Continue;
    ChildInode := ParseInode(ReadInode(Entries[I].Ino));
    Result[N].Name := Entries[I].Name;
    Result[N].IsDir := ChildInode.IsDir;
    if ChildInode.IsDir then
      Result[N].Size := 0
    else
      Result[N].Size := ChildInode.Size;
    Result[N].Modified := UnixToDateTime(ChildInode.MTime);
    Inc(N);
  end;
  SetLength(Result, N);
end;

function TExtFileSystem.ReadFile(const Path: string; OutStream: TStream): Int64;
var
  Inode: TExtInode;
  Data: TBytes;
begin
  Inode := ParseInode(ReadInode(ResolveInode(Path)));
  if Inode.IsDir then
    raise EVDiskError.CreateFmt('ext 目标是目录：%s', [Path]);
  Data := ReadInodeData(Inode, Inode.Size);
  if Length(Data) > 0 then
    OutStream.WriteBuffer(Data[0], Length(Data));
  Result := Length(Data);
end;

function TryCreateExt(Partition: TReadOnlyStream): IFileSystem;
var
  B: TBytes;
begin
  Result := nil;
  B := Partition.ReadBytes(1024 + 56, 2);
  if (Length(B) >= 2) and (B[0] = $53) and (B[1] = $EF) then
    Result := TExtFileSystem.Create(Partition);
end;

end.