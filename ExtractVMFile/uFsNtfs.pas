unit uFsNtfs;

{ NTFS 文件系统只读解析：引导扇区、MFT、属性、数据运行(runlist)、
  目录索引($INDEX_ROOT/$INDEX_ALLOCATION)、update sequence fixup、文件读取。 }

interface

uses
  System.SysUtils, System.Classes, System.DateUtils, uDiskBase, uFileSystem;

type
  TDataRun = record
    VcnStart: Int64;     // 起始虚拟簇
    ClusterCount: Int64; // 簇数量
    Lcn: Int64;          // 起始逻辑簇（稀疏时无意义）
    Sparse: Boolean;
  end;

  TAttrInfo = record
    AttrType: Cardinal;
    NonResident: Boolean;
    Name: string;
    ValueOff: Integer;   // 常驻：值在记录缓冲中的偏移
    ValueLen: Integer;   // 常驻：值长度
    RunsOff: Integer;    // 非常驻：runlist 在记录缓冲中的偏移
    RealSize: Int64;     // 数据实际大小
    Runs: TArray<TDataRun>;
    Found: Boolean;
  end;

  TIndexEntry = record
    ChildRecord: Int64;
    Name: string;
    Namespace: Byte;
    IsDir: Boolean;
    Size: Int64;
    Modified: TDateTime;
  end;

  TNtfsFileSystem = class(TInterfacedObject, IFileSystem)
  private
    FBase: TReadOnlyStream;
    FBytesPerSector: Integer;
    FSectorsPerCluster: Integer;
    FBytesPerCluster: Int64;
    FMftStartCluster: Int64;
    FMftRecordSize: Integer;
    FIndexBufferSize: Integer;
    FMftRuns: TArray<TDataRun>;
    FRootRecord: Int64;
    procedure LoadBoot;
    procedure LoadMftRuns;
    function ReadMftRawByCluster(N: Int64): TBytes;
    function ReadMftRecord(N: Int64): TBytes;
    function CollectAttrs(const Buf: TBytes): TArray<TAttrInfo>;
    function FindAttr(const Buf: TBytes; AType: Cardinal; const AName: string): TAttrInfo;
    function ReadRunsToStream(const Runs: TArray<TDataRun>; Size: Int64; Stream: TStream): Int64;
    function ReadRunsToBytes(const Runs: TArray<TDataRun>; Size: Int64): TBytes;
    function GetIndexEntries(const DirBuf: TBytes): TArray<TIndexEntry>;
    function FindInDir(DirRecord: Int64; const AName: string): Int64;
    function ResolveRecord(const Path: string): Int64;
  public
    constructor Create(Partition: TReadOnlyStream);
    function FsName: string;
    function VolumeSize: Int64;
    function VolumeLabel: string;
    function ListDir(const Path: string): TFsEntries;
    function ReadFile(const Path: string; OutStream: TStream): Int64;
    function ReadHead(const Path: string; MaxBytes: Integer): TBytes;
  end;

function TryCreateNtfs(Partition: TReadOnlyStream): IFileSystem;

implementation

const
  SIG_NTFS: array[0..7] of AnsiChar = 'NTFS    ';
  SIG_FILE: array[0..3] of AnsiChar = 'FILE';
  SIG_INDX: array[0..3] of AnsiChar = 'INDX';

function ReadUnsignedLE(P: PByte; N: Integer): UInt64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to N - 1 do
    Result := Result or (UInt64(P[I]) shl (8 * I));
end;

function ReadSignedLE(P: PByte; N: Integer): Int64;
var
  V: UInt64;
begin
  if N = 0 then
    Exit(0);
  V := ReadUnsignedLE(P, N);
  if (N < 8) and ((P[N - 1] and $80) <> 0) then
    V := V or (UInt64($FFFFFFFFFFFFFFFF) shl (8 * N));
  Result := Int64(V);
end;

function WideCharsToStr(P: PByte; CharCount: Integer): string;
var
  W: TBytes;
begin
  Result := '';
  if CharCount <= 0 then
    Exit;
  SetLength(W, CharCount * 2);
  Move(P^, W[0], CharCount * 2);
  Result := TEncoding.Unicode.GetString(W);
end;

function NtfsTimeToDateTime(FT: UInt64): TDateTime;
var
  Secs: Int64;
begin
  if FT = 0 then
    Exit(0);
  Secs := Int64(FT div 10000000) - 11644473600;
  Result := EncodeDate(1970, 1, 1) + (Secs / 86400.0);
  try
    Result := TTimeZone.Local.ToLocalTime(Result);
  except
    ;
  end;
end;

procedure ApplyFixup(Buf: PByte; Len, FixupOff, FixupCnt, SectorSize: Integer);
var
  Usn: Word;
  I: Integer;
  P: PByte;
begin
  if (FixupCnt < 2) or (FixupOff <= 0) or (FixupOff + FixupCnt * 2 > Len) then
    Exit;
  Usn := RdU16(Buf + FixupOff);
  for I := 0 to FixupCnt - 2 do
  begin
    P := Buf + (I + 1) * SectorSize - 2;
    if Integer(P - Buf) + 2 > Len then
      Break;
    if RdU16(P) = Usn then
      PWord(P)^ := RdU16(Buf + FixupOff + 2 + I * 2);
  end;
end;

procedure ParseRunList(const Buf: TBytes; RunsOff: Integer; var Runs: TArray<TDataRun>);
var
  P, LenSize, OffSize: Integer;
  Header: Byte;
  RunLen: Int64;
  RunOff: Int64;
  Lcn, Vcn: Int64;
  R: TDataRun;
begin
  SetLength(Runs, 0);
  Lcn := 0;
  Vcn := 0;
  P := RunsOff;
  while (P >= 0) and (P < Length(Buf)) and (Buf[P] <> 0) do
  begin
    Header := Buf[P];
    Inc(P);
    LenSize := Header and $0F;
    OffSize := Header shr 4;
    if (LenSize = 0) or (P + LenSize + OffSize > Length(Buf)) then
      Break;
    RunLen := Int64(ReadUnsignedLE(@Buf[P], LenSize));
    Inc(P, LenSize);
    R.Sparse := OffSize = 0;
    if OffSize > 0 then
    begin
      RunOff := ReadSignedLE(@Buf[P], OffSize);
      Inc(P, OffSize);
      Inc(Lcn, RunOff);
      R.Lcn := Lcn;
    end
    else
      R.Lcn := 0;
    R.VcnStart := Vcn;
    R.ClusterCount := RunLen;
    Inc(Vcn, RunLen);
    SetLength(Runs, Length(Runs) + 1);
    Runs[High(Runs)] := R;
  end;
end;

constructor TNtfsFileSystem.Create(Partition: TReadOnlyStream);
begin
  inherited Create;
  FBase := Partition;
  FRootRecord := 5;
  LoadBoot;
  LoadMftRuns;
end;

procedure TNtfsFileSystem.LoadBoot;
var
  B: TBytes;
  SectorsPerCluster: Byte;
  ClustersPerMft: ShortInt;
  ClustersPerIndex: ShortInt;
begin
  B := FBase.ReadBytes(0, 512);
  if Length(B) < 512 then
    raise EVDiskError.Create('NTFS 引导扇区读取失败');
  FBytesPerSector := RdU16(@B[11]);
  SectorsPerCluster := B[13];
  if (FBytesPerSector < 256) or (SectorsPerCluster = 0) then
    raise EVDiskError.Create('NTFS 引导扇区参数无效');
  FBytesPerCluster := Int64(FBytesPerSector) * SectorsPerCluster;
  FMftStartCluster := Int64(RdU64(@B[48]));
  ClustersPerMft := ShortInt(B[64]);
  if ClustersPerMft > 0 then
    FMftRecordSize := ClustersPerMft * Integer(FBytesPerCluster)
  else
    FMftRecordSize := 1 shl (-ClustersPerMft);
  ClustersPerIndex := ShortInt(B[68]);
  if ClustersPerIndex > 0 then
    FIndexBufferSize := ClustersPerIndex * Integer(FBytesPerCluster)
  else
    FIndexBufferSize := 1 shl (-ClustersPerIndex);
  if (FMftRecordSize <= 0) or (FMftRecordSize > 65536) then
    FMftRecordSize := 1024;
  if (FIndexBufferSize <= 0) or (FIndexBufferSize > 1048576) then
    FIndexBufferSize := Integer(FBytesPerCluster);
end;

function TNtfsFileSystem.ReadMftRawByCluster(N: Int64): TBytes;
var
  Off: Int64;
begin
  Off := FMftStartCluster * FBytesPerCluster + N * FMftRecordSize;
  Result := FBase.ReadBytes(Off, FMftRecordSize);
end;

procedure TNtfsFileSystem.LoadMftRuns;
var
  Rec: TBytes;
  Off: Integer;
  AttrType, AttrLen: Cardinal;
  RunsOff: Integer;
  Found: Boolean;
begin
  Rec := ReadMftRawByCluster(0);
  if (Length(Rec) < 48) or (CompareMem(@Rec[0], @SIG_FILE, 4) = False) then
    raise EVDiskError.Create('NTFS 无法读取 MFT 起始记录');
  ApplyFixup(@Rec[0], Length(Rec), RdU16(@Rec[4]), RdU16(@Rec[6]), FBytesPerSector);
  Found := False;
  RunsOff := -1;
  Off := RdU16(@Rec[20]);
  while Off + 8 <= Length(Rec) do
  begin
    AttrType := RdU32(@Rec[Off]);
    if AttrType = $FFFFFFFF then
      Break;
    AttrLen := RdU32(@Rec[Off + 4]);
    if (AttrLen < 16) or (Off + Integer(AttrLen) > Length(Rec)) then
      Break;
    if (AttrType = $80) and (Rec[Off + 9] = 0) and (Rec[Off + 8] <> 0) then
    begin
      RunsOff := Off + RdU16(@Rec[Off + 32]);
      Found := True;
      Break;
    end;
    Inc(Off, AttrLen);
  end;
  if Found and (RunsOff > 0) then
    ParseRunList(Rec, RunsOff, FMftRuns);
end;

function TNtfsFileSystem.ReadMftRecord(N: Int64): TBytes;
var
  L, DiskOff, ClusterIndex, OffInCluster: Int64;
  Done, Chunk: Integer;
  Run: TDataRun;
  Found: Boolean;
  I: Integer;
begin
  SetLength(Result, FMftRecordSize);
  L := N * FMftRecordSize;
  if Length(FMftRuns) = 0 then
  begin
    Result := ReadMftRawByCluster(N);
    Exit;
  end;
  Done := 0;
  while Done < FMftRecordSize do
  begin
    ClusterIndex := (L + Done) div FBytesPerCluster;
    OffInCluster := (L + Done) mod FBytesPerCluster;
    Chunk := Integer(FBytesPerCluster - OffInCluster);
    if Chunk > FMftRecordSize - Done then
      Chunk := FMftRecordSize - Done;
    Found := False;
    DiskOff := -1;
    for I := 0 to High(FMftRuns) do
    begin
      Run := FMftRuns[I];
      if (ClusterIndex >= Run.VcnStart) and (ClusterIndex < Run.VcnStart + Run.ClusterCount) then
      begin
        if not Run.Sparse then
          DiskOff := (Run.Lcn + (ClusterIndex - Run.VcnStart)) * FBytesPerCluster + OffInCluster;
        Found := True;
        Break;
      end;
    end;
    if Found and (DiskOff >= 0) then
    begin
      if FBase.ReadAt(DiskOff, Result[Done], Chunk) < Chunk then
        FillChar(Result[Done], Chunk, 0);
    end
    else
      FillChar(Result[Done], Chunk, 0);
    Inc(Done, Chunk);
  end;
  if (Length(Result) >= 48) and CompareMem(@Result[0], @SIG_FILE, 4) then
    ApplyFixup(@Result[0], Length(Result), RdU16(@Result[4]), RdU16(@Result[6]), FBytesPerSector);
end;

function TNtfsFileSystem.CollectAttrs(const Buf: TBytes): TArray<TAttrInfo>;
var
  Off, AttrLen, NameOff, NameLen: Integer;
  AttrType: Cardinal;
  A: TAttrInfo;
begin
  SetLength(Result, 0);
  if Length(Buf) < 24 then
    Exit;
  Off := RdU16(@Buf[20]);
  while Off + 8 <= Length(Buf) do
  begin
    AttrType := RdU32(@Buf[Off]);
    if AttrType = $FFFFFFFF then
      Break;
    AttrLen := RdU32(@Buf[Off + 4]);
    if (AttrLen < 16) or (Off + Integer(AttrLen) > Length(Buf)) then
      Break;
    FillChar(A, SizeOf(A), 0);
    A.AttrType := AttrType;
    A.NonResident := Buf[Off + 8] <> 0;
    NameLen := Buf[Off + 9];
    NameOff := Off + RdU16(@Buf[Off + 10]);
    if (NameLen > 0) and (NameOff + NameLen * 2 <= Length(Buf)) then
      A.Name := WideCharsToStr(@Buf[NameOff], NameLen)
    else
      A.Name := '';
    if A.NonResident then
    begin
      A.ValueOff := -1;
      A.ValueLen := 0;
      A.RunsOff := Off + RdU16(@Buf[Off + 32]);
      A.RealSize := Int64(RdU64(@Buf[Off + 48]));
      ParseRunList(Buf, A.RunsOff, A.Runs);
    end
    else
    begin
      A.ValueLen := Integer(RdU32(@Buf[Off + 16]));
      A.ValueOff := Off + RdU16(@Buf[Off + 20]);
      A.RunsOff := -1;
      A.RealSize := A.ValueLen;
    end;
    A.Found := True;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := A;
    Inc(Off, AttrLen);
  end;
end;

function TNtfsFileSystem.FindAttr(const Buf: TBytes; AType: Cardinal; const AName: string): TAttrInfo;
var
  Attrs: TArray<TAttrInfo>;
  I: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Found := False;
  Attrs := CollectAttrs(Buf);
  for I := 0 to High(Attrs) do
    if (Attrs[I].AttrType = AType) and SameText(Attrs[I].Name, AName) then
    begin
      Result := Attrs[I];
      Exit;
    end;
end;

function TNtfsFileSystem.ReadRunsToStream(const Runs: TArray<TDataRun>; Size: Int64;
  Stream: TStream): Int64;
var
  I, ToDo, Got: Integer;
  Remain, RunBytes, Left, Doff: Int64;
  Buf: TBytes;
begin
  Result := 0;
  Remain := Size;
  SetLength(Buf, 65536);
  for I := 0 to High(Runs) do
  begin
    if Remain <= 0 then
      Break;
    RunBytes := Runs[I].ClusterCount * FBytesPerCluster;
    if RunBytes > Remain then
      RunBytes := Remain;
    if RunBytes <= 0 then
      Continue;
    if Runs[I].Sparse then
    begin
      FillChar(Buf[0], Length(Buf), 0);
      Left := RunBytes;
      while Left > 0 do
      begin
        ToDo := Length(Buf);
        if ToDo > Left then
          ToDo := Integer(Left);
        Stream.WriteBuffer(Buf[0], ToDo);
        Dec(Left, ToDo);
      end;
    end
    else
    begin
      Doff := Runs[I].Lcn * FBytesPerCluster;
      Left := RunBytes;
      while Left > 0 do
      begin
        ToDo := Length(Buf);
        if ToDo > Left then
          ToDo := Integer(Left);
        Got := FBase.ReadAt(Doff, Buf[0], ToDo);
        if Got < ToDo then
          FillChar(Buf[Got], ToDo - Got, 0);
        Stream.WriteBuffer(Buf[0], ToDo);
        Inc(Doff, ToDo);
        Dec(Left, ToDo);
      end;
    end;
    Dec(Remain, RunBytes);
    Inc(Result, RunBytes);
  end;
end;

function TNtfsFileSystem.ReadRunsToBytes(const Runs: TArray<TDataRun>; Size: Int64): TBytes;
var
  MS: TMemoryStream;
begin
  Result := nil;
  if Size <= 0 then
    Exit;
  MS := TMemoryStream.Create;
  try
    ReadRunsToStream(Runs, Size, MS);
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

procedure ParseIndexEntries(const Buf: TBytes; Start, Limit: Integer; var Entries: TArray<TIndexEntry>);
var
  P, LenOfEntry, Flags, KeyOff: Integer;
  E: TIndexEntry;
  NameLen, Ns: Byte;
  Child: UInt64;
  DirFlag: Cardinal;
  KeyEnd: Integer;
begin
  P := Start;
  while (P + 16 <= Limit) and (P + 16 <= Length(Buf)) do
  begin
    Flags := RdU16(@Buf[P + 12]);
    if (Flags and $02) <> 0 then
      Break; // 终止项
    LenOfEntry := RdU16(@Buf[P + 8]);
    if LenOfEntry < 16 then
      Break;
    Child := RdU64(@Buf[P]) and $0000FFFFFFFFFFFF;
    KeyOff := P + 16;
    KeyEnd := KeyOff + 66;
    if KeyEnd <= Length(Buf) then
    begin
      NameLen := Buf[KeyOff + 64];
      Ns := Buf[KeyOff + 65];
      if KeyEnd + NameLen * 2 <= Length(Buf) then
      begin
        FillChar(E, SizeOf(E), 0);
        E.ChildRecord := Int64(Child);
        E.Size := Int64(RdU64(@Buf[KeyOff + 48]));
        E.Modified := NtfsTimeToDateTime(RdU64(@Buf[KeyOff + 16]));
        DirFlag := RdU32(@Buf[KeyOff + 56]);
        E.IsDir := ((DirFlag and $10) <> 0) or ((DirFlag and $10000000) <> 0);
        E.Namespace := Ns;
        if NameLen > 0 then
          E.Name := WideCharsToStr(@Buf[KeyOff + 66], NameLen)
        else
          E.Name := '';
        SetLength(Entries, Length(Entries) + 1);
        Entries[High(Entries)] := E;
      end;
    end;
    Inc(P, LenOfEntry);
  end;
end;

function TNtfsFileSystem.GetIndexEntries(const DirBuf: TBytes): TArray<TIndexEntry>;
var
  Attrs: TArray<TAttrInfo>;
  I: Integer;
  Val, Alloc: TBytes;
  Ih, EntriesOff, TotSize, Start, Limit: Integer;
  Off, RecSize: Integer;
  Rec: TBytes;
begin
  SetLength(Result, 0);
  Attrs := CollectAttrs(DirBuf);
  for I := 0 to High(Attrs) do
  begin
    if (Attrs[I].AttrType = $90) and (not Attrs[I].NonResident) then
    begin
      Val := Copy(DirBuf, Attrs[I].ValueOff, Attrs[I].ValueLen);
      if Length(Val) >= 32 then
      begin
        Ih := 16;
        EntriesOff := Integer(RdU32(@Val[Ih]));
        TotSize := Integer(RdU32(@Val[Ih + 4]));
        Start := Ih + EntriesOff;
        Limit := Start + TotSize;
        if Limit > Length(Val) then
          Limit := Length(Val);
        ParseIndexEntries(Val, Start, Limit, Result);
      end;
    end
    else if (Attrs[I].AttrType = $A0) and (Attrs[I].NonResident) then
    begin
      Alloc := ReadRunsToBytes(Attrs[I].Runs, Attrs[I].RealSize);
      RecSize := FIndexBufferSize;
      Off := 0;
      while (Off + 24 <= Length(Alloc)) and (RecSize > 0) do
      begin
        if CompareMem(@Alloc[Off], @SIG_INDX, 4) then
        begin
          if Off + RecSize > Length(Alloc) then
            Rec := Copy(Alloc, Off, Length(Alloc) - Off)
          else
            Rec := Copy(Alloc, Off, RecSize);
          ApplyFixup(@Rec[0], Length(Rec), RdU16(@Rec[4]), RdU16(@Rec[6]), FBytesPerSector);
          Ih := 24;
          if Length(Rec) >= 40 then
          begin
            EntriesOff := Integer(RdU32(@Rec[Ih]));
            TotSize := Integer(RdU32(@Rec[Ih + 4]));
            Start := Ih + EntriesOff;
            Limit := Start + TotSize;
            if Limit > Length(Rec) then
              Limit := Length(Rec);
            ParseIndexEntries(Rec, Start, Limit, Result);
          end;
        end;
        Inc(Off, RecSize);
      end;
    end;
  end;
end;

function TNtfsFileSystem.FindInDir(DirRecord: Int64; const AName: string): Int64;
var
  Rec: TBytes;
  Entries: TArray<TIndexEntry>;
  I: Integer;
begin
  Result := -1;
  Rec := ReadMftRecord(DirRecord);
  Entries := GetIndexEntries(Rec);
  for I := 0 to High(Entries) do
    if (Entries[I].Namespace <> 2) and SameText(Entries[I].Name, AName) then
      Exit(Entries[I].ChildRecord);
end;

function TNtfsFileSystem.ResolveRecord(const Path: string): Int64;
var
  Comps: TArray<string>;
  I: Integer;
  Rec: Int64;
begin
  Comps := SplitPath(Path);
  Rec := FRootRecord;
  for I := 0 to High(Comps) do
  begin
    Rec := FindInDir(Rec, Comps[I]);
    if Rec < 0 then
      raise EVDiskError.CreateFmt('NTFS 路径不存在：%s', [Path]);
  end;
  Result := Rec;
end;

function TNtfsFileSystem.ReadHead(const Path: string; MaxBytes: Integer): TBytes;
var
  Rec: TBytes;
  A: TAttrInfo;
  Sz: Int64;
begin
  Result := nil;
  Rec := ReadMftRecord(ResolveRecord(Path));
  A := FindAttr(Rec, $80, '');
  if not A.Found then
    Exit;
  if not A.NonResident then
  begin
    Sz := A.ValueLen;
    if Sz > MaxBytes then
      Sz := MaxBytes;
    SetLength(Result, Sz);
    if Sz > 0 then
      Move(Rec[A.ValueOff], Result[0], Sz);
  end
  else
  begin
    Sz := A.RealSize;
    if Sz > MaxBytes then
      Sz := MaxBytes;
    Result := ReadRunsToBytes(A.Runs, Sz);
  end;
end;

function TNtfsFileSystem.FsName: string;
begin
  Result := 'NTFS';
end;

function TNtfsFileSystem.VolumeSize: Int64;
begin
  Result := FBase.GetSize;
end;

function TNtfsFileSystem.VolumeLabel: string;
var
  Rec: TBytes;
  A: TAttrInfo;
begin
  Result := '';
  try
    Rec := ReadMftRecord(3);
    if (Length(Rec) >= 48) and CompareMem(@Rec[0], @SIG_FILE, 4) then
    begin
      A := FindAttr(Rec, $60, '');
      if A.Found and (not A.NonResident) and (A.ValueLen > 1) then
        Result := WideCharsToStr(@Rec[A.ValueOff], A.ValueLen div 2);
    end;
  except
    Result := '';
  end;
end;

function TNtfsFileSystem.ListDir(const Path: string): TFsEntries;
var
  Rec: TBytes;
  Entries: TArray<TIndexEntry>;
  I, N: Integer;
begin
  Rec := ReadMftRecord(ResolveRecord(Path));
  Entries := GetIndexEntries(Rec);
  SetLength(Result, Length(Entries));
  N := 0;
  for I := 0 to High(Entries) do
  begin
    if (Entries[I].Name = '.') or (Entries[I].Name = '..') then
      Continue;
    if Entries[I].Namespace = 2 then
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

function TNtfsFileSystem.ReadFile(const Path: string; OutStream: TStream): Int64;
var
  Rec: TBytes;
  A: TAttrInfo;
begin
  Rec := ReadMftRecord(ResolveRecord(Path));
  A := FindAttr(Rec, $80, '');
  if not A.Found then
    raise EVDiskError.CreateFmt('NTFS 未找到数据属性：%s', [Path]);
  if not A.NonResident then
  begin
    if A.ValueLen > 0 then
      OutStream.WriteBuffer(Rec[A.ValueOff], A.ValueLen);
    Result := A.ValueLen;
  end
  else
    Result := ReadRunsToStream(A.Runs, A.RealSize, OutStream);
end;

function TryCreateNtfs(Partition: TReadOnlyStream): IFileSystem;
var
  B: TBytes;
begin
  Result := nil;
  B := Partition.ReadBytes(0, 512);
  if Length(B) < 512 then
    Exit;
  if CompareMem(@B[3], @SIG_NTFS, 8) = False then
    Exit;
  Result := TNtfsFileSystem.Create(Partition);
end;

end.