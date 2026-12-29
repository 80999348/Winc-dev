unit uPartition;

{ 分区层：解析 MBR / GPT 分区表；若整盘即为一个文件系统，则视为单一卷。 }

interface

uses
  System.SysUtils, System.Classes, uDiskBase, uLvm;

type
  TPartitionEntry = record
    Index: Integer;
    StartOffset: Int64;   // 卷起始字节
    Length: Int64;        // 卷长度字节
    Scheme: string;       // MBR / GPT / RAW
    TypeStr: string;      // 文件系统/分区类型描述
    Identity: string;     // 卷标识（供界面显示与路径前缀）
    Guid: TGUID;
    HasGuid: Boolean;
  end;

  TPartitionEntries = TArray<TPartitionEntry>;

{ 解析磁盘分区（自动识别 MBR/GPT；无分区表但含文件系统时整盘为单卷） }
function ParsePartitions(Disk: TReadOnlyStream): TPartitionEntries;
{ 返回某分区的只读子流（调用方负责释放） }
function OpenPartition(Disk: TReadOnlyStream; const Part: TPartitionEntry): TReadOnlyStream;
{ 探测偏移处文件系统类型，无法识别返回空串 }
function ProbeFsType(S: TReadOnlyStream; Off: Int64): string;

implementation

const
  SIG_MBR: array[0..1] of AnsiChar = #$55#$AA;
  SIG_GPT: array[0..7] of AnsiChar = 'EFI PART';
  SIG_NTFS: array[0..7] of AnsiChar = 'NTFS    ';
  SIG_FAT12: array[0..4] of AnsiChar = 'FAT12';
  SIG_FAT16: array[0..4] of AnsiChar = 'FAT16';
  SIG_FAT32: array[0..4] of AnsiChar = 'FAT32';

function ProbeFsType(S: TReadOnlyStream; Off: Int64): string;
var
  B: TBytes;
begin
  Result := '';
  B := S.ReadBytes(Off, 512);
  if Length(B) >= 512 then
  begin
    if CompareMem(@B[3], @SIG_NTFS, 8) then
      Exit('Microsoft NTFS');
    if CompareMem(@B[54], @SIG_FAT12, 5) or CompareMem(@B[54], @SIG_FAT16, 5) then
      Exit('Microsoft FAT');
    if CompareMem(@B[82], @SIG_FAT32, 5) then
      Exit('Microsoft FAT32');
  end;
  // ext2/3/4 魔数 0xEF53，位于超级块偏移 +56（超级块位于卷内偏移 1024）
  B := S.ReadBytes(Off + 1024 + 56, 2);
  if (Length(B) >= 2) and (B[0] = $53) and (B[1] = $EF) then
    Exit('Linux ext2/3/4');
  // ISO9660：卷描述符起始于扇区 16（2048 字节/扇区），标识 'CD001'
  B := S.ReadBytes(Off + 16 * 2048 + 1, 5);
  if (Length(B) >= 5) and (B[0] = Ord('C')) and (B[1] = Ord('D')) and
     (B[2] = Ord('0')) and (B[3] = Ord('0')) and (B[4] = Ord('1')) then
    Exit('ISO9660');
end;

procedure AddEntry(var Arr: TPartitionEntries; const E: TPartitionEntry);
begin
  SetLength(Arr, Length(Arr) + 1);
  Arr[High(Arr)] := E;
end;

procedure ParseExtended(Disk: TReadOnlyStream; ExtBaseLba: Int64; var Arr: TPartitionEntries);
var
  EbrLba, NextEbr: Int64;
  Sec: TBytes;
  P: PByte;
  PartType: Byte;
  RelStart, Sectors: Cardinal;
  E: TPartitionEntry;
  Fs: string;
  Guard: Integer;
begin
  EbrLba := ExtBaseLba;
  Guard := 0;
  while (EbrLba > 0) and (Guard < 128) do
  begin
    Sec := Disk.ReadBytes(EbrLba * 512, 512);
    if (Length(Sec) < 512) or (Sec[510] <> $55) or (Sec[511] <> $AA) then
      Break;
    // EBR 第一个分区项：逻辑分区（起始相对 EBR 自身）
    P := @Sec[$1BE];
    PartType := P[4];
    RelStart := RdU32(P + 8);
    Sectors := RdU32(P + 12);
    if (PartType <> 0) and (Sectors > 0) then
    begin
      E.Index := Length(Arr);
      E.StartOffset := (EbrLba + Int64(RelStart)) * 512;
      E.Length := Int64(Sectors) * 512;
      E.Scheme := 'MBR(逻辑)';
      E.HasGuid := False;
      FillChar(E.Guid, SizeOf(E.Guid), 0);
      Fs := ProbeFsType(Disk, E.StartOffset);
      if Fs <> '' then
        E.TypeStr := Fs
      else
        E.TypeStr := Format('逻辑分区 0x%.2X', [PartType]);
      E.Identity := Format('Volume%d', [E.Index + 1]);
      AddEntry(Arr, E);
    end;
    // EBR 第二个分区项：指向下一个 EBR（相对扩展分区起始）
    P := @Sec[$1BE + 16];
    PartType := P[4];
    RelStart := RdU32(P + 8);
    Sectors := RdU32(P + 12);
    if ((PartType = $05) or (PartType = $0F)) and (Sectors > 0) then
      NextEbr := ExtBaseLba + Int64(RelStart)
    else
      NextEbr := 0;
    EbrLba := NextEbr;
    Inc(Guard);
  end;
end;

procedure ParseMbr(Disk: TReadOnlyStream; const Sec: TBytes; var Arr: TPartitionEntries);
var
  I: Integer;
  P: PByte;
  PartType: Byte;
  Lba: Cardinal;
  Sectors: Cardinal;
  E: TPartitionEntry;
  Fs: string;
begin
  P := @Sec[$1BE];
  for I := 0 to 3 do
  begin
    PartType := P[4];
    Lba := RdU32(P + 8);
    Sectors := RdU32(P + 12);
    if (PartType <> 0) and (Sectors > 0) and (PartType <> $EE) then
    begin
      if (PartType = $05) or (PartType = $0F) then
        ParseExtended(Disk, Int64(Lba), Arr)
      else
      begin
        E.Index := Length(Arr);
        E.StartOffset := Int64(Lba) * 512;
        E.Length := Int64(Sectors) * 512;
        E.Scheme := 'MBR';
        E.HasGuid := False;
        FillChar(E.Guid, SizeOf(E.Guid), 0);
        Fs := ProbeFsType(Disk, E.StartOffset);
        if Fs <> '' then
          E.TypeStr := Fs
        else
          E.TypeStr := Format('分区类型 0x%.2X', [PartType]);
        E.Identity := Format('Volume%d', [E.Index + 1]);
        AddEntry(Arr, E);
      end;
    end;
    Inc(P, 16);
  end;
end;

procedure ParseGpt(Disk: TReadOnlyStream; var Arr: TPartitionEntries);
var
  Hdr, Table: TBytes;
  EntryLba: Int64;
  Count, EntrySize, I, K: Cardinal;
  P: PByte;
  ZeroGuid: Boolean;
  FirstLba, LastLba: UInt64;
  E: TPartitionEntry;
  Fs: string;
begin
  Hdr := Disk.ReadBytes(512, 512);
  if (Length(Hdr) < 92) or (CompareMem(@Hdr[0], @SIG_GPT, 8) = False) then
    Exit;
  EntryLba := Int64(RdU64(@Hdr[72]));
  Count := RdU32(@Hdr[80]);
  EntrySize := RdU32(@Hdr[84]);
  if EntrySize < 128 then
    EntrySize := 128;
  if (Count = 0) or (Count > 4096) then
    Exit;
  Table := Disk.ReadBytes(EntryLba * 512, Integer(Count * EntrySize));
  if Length(Table) < Integer(Count * EntrySize) then
    Exit;
  P := @Table[0];
  for I := 0 to Count - 1 do
  begin
    ZeroGuid := True;
    for K := 0 to 15 do
      if P[K] <> 0 then
      begin
        ZeroGuid := False;
        Break;
      end;
    FirstLba := RdU64(P + 32);
    LastLba := RdU64(P + 40);
    if (not ZeroGuid) and (LastLba >= FirstLba) then
    begin
      E.Index := Length(Arr);
      E.StartOffset := Int64(FirstLba) * 512;
      E.Length := Int64(LastLba - FirstLba + 1) * 512;
      E.Scheme := 'GPT';
      E.Guid := GuidFromLE(P);
      E.HasGuid := True;
      Fs := ProbeFsType(Disk, E.StartOffset);
      if Fs <> '' then
        E.TypeStr := Fs
      else
        E.TypeStr := '未知';
      E.Identity := 'VLG' + GuidToStr(E.Guid);
      AddEntry(Arr, E);
    end;
    Inc(P, EntrySize);
  end;
end;

procedure ExpandLvm(Disk: TReadOnlyStream; var Arr: TPartitionEntries);
var
  I, OrigCount, K: Integer;
  Part: TPartitionEntry;
  PS: TReadOnlyStream;
  Vols: TArray<TLvmVol>;
  E: TPartitionEntry;
  Fs: string;
begin
  OrigCount := Length(Arr);
  for I := 0 to OrigCount - 1 do
  begin
    Part := Arr[I];
    if Part.Length < 1024 then
      Continue;
    PS := TSubStream.Create(Disk, Part.StartOffset, Part.Length, False);
    try
      if IsLvmPv(PS) then
      begin
        Vols := ParseLvm(PS);
        if Length(Vols) > 0 then
          Arr[I].TypeStr := 'LVM 物理卷（已展开）';
        for K := 0 to High(Vols) do
        begin
          if Vols[K].MultiExtent or (Vols[K].Size <= 0) then
            Continue;
          E.Index := Length(Arr);
          E.StartOffset := Part.StartOffset + Vols[K].RelOffset;
          E.Length := Vols[K].Size;
          E.Scheme := 'LVM';
          E.HasGuid := False;
          FillChar(E.Guid, SizeOf(E.Guid), 0);
          Fs := ProbeFsType(Disk, E.StartOffset);
          if Fs <> '' then
            E.TypeStr := Fs
          else
            E.TypeStr := 'LVM 逻辑卷 ' + Vols[K].Name;
          E.Identity := Format('Volume%d', [E.Index + 1]);
          AddEntry(Arr, E);
        end;
      end;
    finally
      PS.Free;
    end;
  end;
end;

function ParsePartitions(Disk: TReadOnlyStream): TPartitionEntries;
var
  Sec: TBytes;
  Fs: string;
  E: TPartitionEntry;
begin
  Result := nil;
  Sec := Disk.ReadBytes(0, 512);
  if (Length(Sec) >= 512) and (Sec[510] = $55) and (Sec[511] = $AA) then
  begin
    if Sec[$1BE + 4] = $EE then
      ParseGpt(Disk, Result)
    else
      ParseMbr(Disk, Sec, Result);
    if Length(Result) > 0 then
    begin
      ExpandLvm(Disk, Result);
      Exit;
    end;
  end;
  // 无分区表：若整盘含文件系统，则整盘作为单卷
  Fs := ProbeFsType(Disk, 0);
  E.Index := 0;
  E.StartOffset := 0;
  E.Length := Disk.GetSize;
  E.Scheme := 'RAW';
  E.HasGuid := False;
  FillChar(E.Guid, SizeOf(E.Guid), 0);
  if Fs <> '' then
    E.TypeStr := Fs
  else
    E.TypeStr := '未知';
  E.Identity := 'Volume1';
  AddEntry(Result, E);
  ExpandLvm(Disk, Result);
end;

function OpenPartition(Disk: TReadOnlyStream; const Part: TPartitionEntry): TReadOnlyStream;
begin
  Result := TSubStream.Create(Disk, Part.StartOffset, Part.Length, False);
end;

end.