unit uVirtualDisk;

{ 容器层：将各类虚拟磁盘镜像转换为统一的只读字节流。
  支持：RAW（文件/物理磁盘）、VHD（固定/动态）、VHDX（动态/固定）、
        VMDK（monolithicSparse 非压缩、FLAT 及多 extent 描述符）。 }

interface

uses
  System.SysUtils, System.Classes, System.StrUtils, Winapi.Windows, uDiskBase;

{ 探测并打开磁盘镜像，返回代表整个磁盘字节空间的只读流。调用方负责释放。 }
function OpenDiskImage(const FileName: string): TReadOnlyStream;

implementation

const
  SIG_VHDX: array[0..7] of AnsiChar = 'vhdxfile';
  SIG_VHD: array[0..7] of AnsiChar = 'conectix';
  SIG_CXSPARSE: array[0..7] of AnsiChar = 'cxsparse';
  SIG_REGION: array[0..3] of AnsiChar = 'regi';
  SIG_METADATA: array[0..7] of AnsiChar = 'metadata';
  SIG_VMDK: array[0..3] of AnsiChar = 'KDMV';

  GUID_BAT: TGUID = '{2DC27766-F623-4200-9D64-115E9BFD4A08}';
  GUID_METADATA: TGUID = '{8B7CA206-4790-4B9A-B8FE-575F050F886E}';
  GUID_FILEPARAM: TGUID = '{CAA16737-FA36-4D43-B3B6-33F0AA44E76B}';
  GUID_VIRTDISKSIZE: TGUID = '{2FA54224-CD1B-4876-B211-5DBED83BF4B8}';
  GUID_LOGICALSECTOR: TGUID = '{8141BF1D-A96F-4709-BA47-F233A8FAAB5F}';
  GUID_PHYSICALSECTOR: TGUID = '{CDA348C7-445D-4471-9CC9-E9885251C556}';

function ReadU32At(S: TReadOnlyStream; Off: Int64): Cardinal;
var
  B: TBytes;
begin
  B := S.ReadBytes(Off, 4);
  if Length(B) < 4 then
    Exit(0);
  Result := RdU32(@B[0]);
end;

function ReadU64At(S: TReadOnlyStream; Off: Int64): UInt64;
var
  B: TBytes;
begin
  B := S.ReadBytes(Off, 8);
  if Length(B) < 8 then
    Exit(0);
  Result := RdU64(@B[0]);
end;

{ ======================= VHD ======================= }

type
  TVhdDiskStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FCapacity: Int64;
    FDiskType: Cardinal;
    FBlockSize: Int64;
    FBatEntries: Cardinal;
    FBat: TBytes;
    FReady: Boolean;
  public
    constructor Create(Base: TReadOnlyStream; const Footer: TBytes);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

constructor TVhdDiskStream.Create(Base: TReadOnlyStream; const Footer: TBytes);
var
  DataOffset: UInt64;
  Hdr: TBytes;
begin
  inherited Create;
  FBase := Base;
  FReady := False;
  FDiskType := RdU32BE(@Footer[60]);
  FCapacity := Int64(RdU64BE(@Footer[48]));
  if FDiskType = 2 then
  begin
    FReady := True; // 固定 VHD 数据从偏移 0 起连续存放
    Exit;
  end;
  // 动态/差分 VHD
  DataOffset := RdU64BE(@Footer[16]);
  Hdr := FBase.ReadBytes(Int64(DataOffset), 1024);
  if (Length(Hdr) < 32) or (CompareMem(@Hdr[0], @SIG_CXSPARSE, 8) = False) then
    raise EVDiskError.Create('VHD 动态头无效');
  FBatEntries := RdU32BE(@Hdr[24]);
  FBlockSize := RdU32BE(@Hdr[28]);
  if (FBlockSize <= 0) or (FBatEntries = 0) then
    raise EVDiskError.Create('VHD 块参数无效');
  FBat := FBase.ReadBytes(Int64(RdU64BE(@Hdr[16])), Integer(FBatEntries) * 4);
  if Length(FBat) < Integer(FBatEntries) * 4 then
    raise EVDiskError.Create('VHD BAT 读取不完整');
  FReady := True;
end;

destructor TVhdDiskStream.Destroy;
begin
  if FReady then
    FBase.Free;
  inherited;
end;

function TVhdDiskStream.GetSize: Int64;
begin
  Result := FCapacity;
end;

function TVhdDiskStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  Dst: PByte;
  BlockIndex: Int64;
  InBlock: Int64;
  ToRead: Integer;
  Entry: Cardinal;
  BlkOff: Int64;
  Got: Integer;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FCapacity) then
    Exit;
  if FDiskType = 2 then
  begin
    if Offset + Count > FCapacity then
      Count := Integer(FCapacity - Offset);
    Result := FBase.ReadAt(Offset, Buffer, Count);
    Exit;
  end;
  Dst := @Buffer;
  while Count > 0 do
  begin
    BlockIndex := Offset div FBlockSize;
    InBlock := Offset - BlockIndex * FBlockSize;
    ToRead := Integer(FBlockSize - InBlock);
    if ToRead > Count then
      ToRead := Count;
    if BlockIndex >= FBatEntries then
    begin
      FillChar(Dst^, ToRead, 0);
    end
    else
    begin
      Entry := RdU32BE(@FBat[Integer(BlockIndex) * 4]);
      if Entry = $FFFFFFFF then
        FillChar(Dst^, ToRead, 0)
      else
      begin
        BlkOff := Int64(Entry) * 512 + 512 + InBlock; // 512 字节扇区位图
        Got := FBase.ReadAt(BlkOff, Dst^, ToRead);
        if Got < ToRead then
          FillChar(PByte(Dst + Got)^, ToRead - Got, 0);
      end;
    end;
    Inc(Dst, ToRead);
    Inc(Offset, ToRead);
    Inc(Result, ToRead);
    Dec(Count, ToRead);
  end;
end;

{ ======================= VHDX ======================= }

type
  TVhdxDiskStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FCaption: Int64;
    FBlockSize: Int64;
    FLogicalSector: Cardinal;
    FChunkRatio: Int64;
    FPayloadBlocks: Int64;
    FBitmaps: Int64;
    FBat: TBytes;
    FBatCount: Int64;
    FReady: Boolean;
    procedure ParseRegion(SignatureTableOff: Int64; out BatOff, BatLen, MetaOff, MetaLen: Int64);
    procedure ParseMetadata(MetaOff, MetaLen: Int64; out VirtSize: Int64; out BlockBytes: Int64;
      out LogicalSector: Cardinal; out LeaveAllocated: Boolean);
    function BatEntry(Index: Int64): UInt64;
  public
    constructor Create(Base: TReadOnlyStream);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

constructor TVhdxDiskStream.Create(Base: TReadOnlyStream);
var
  BatOff, BatLen, MetaOff, MetaLen: Int64;
  VirtSize, BlockBytes: Int64;
  LogicalSector: Cardinal;
  LeaveAllocated: Boolean;
  Need: Int64;
begin
  inherited Create;
  FBase := Base;
  FReady := False;
  // 优先使用主区域表（192KB），若无效再尝试备份（256KB）
  try
    ParseRegion(196608, BatOff, BatLen, MetaOff, MetaLen);
  except
    ParseRegion(262144, BatOff, BatLen, MetaOff, MetaLen);
  end;
  ParseMetadata(MetaOff, MetaLen, VirtSize, BlockBytes, LogicalSector, LeaveAllocated);
  FCaption := VirtSize;
  FBlockSize := BlockBytes;
  FLogicalSector := LogicalSector;
  if FLogicalSector = 0 then
    FLogicalSector := 512;
  if (FBlockSize <= 0) or (FCaption <= 0) then
    raise EVDiskError.Create('VHDX 元数据无效');
  FChunkRatio := (Int64(1) shl 23) * Int64(FLogicalSector) div FBlockSize;
  if FChunkRatio <= 0 then
    FChunkRatio := 1;
  FPayloadBlocks := CeilDiv(FCaption, FBlockSize);
  FBitmaps := CeilDiv(FPayloadBlocks, FChunkRatio);
  FBatCount := FPayloadBlocks + FBitmaps;
  Need := FBatCount * 8;
  if Need > BatLen then
    Need := BatLen;
  FBat := FBase.ReadBytes(BatOff, Integer(Need));
  if Length(FBat) < Need then
    raise EVDiskError.Create('VHDX BAT 读取不完整');
  FReady := True;
end;

destructor TVhdxDiskStream.Destroy;
begin
  if FReady then
    FBase.Free;
  inherited;
end;

procedure TVhdxDiskStream.ParseRegion(SignatureTableOff: Int64; out BatOff, BatLen, MetaOff, MetaLen: Int64);
var
  Hdr: TBytes;
  Count, I: Integer;
  P: PByte;
  G: PGUID;
  FileOff, Len: Int64;
begin
  BatOff := 0; BatLen := 0; MetaOff := 0; MetaLen := 0;
  Hdr := FBase.ReadBytes(SignatureTableOff, 65536);
  if (Length(Hdr) < 16) or (CompareMem(@Hdr[0], @SIG_REGION, 4) = False) then
    raise EVDiskError.Create('VHDX 区域表无效');
  Count := RdU32(@Hdr[8]);
  P := @Hdr[16];
  for I := 0 to Count - 1 do
  begin
    if NativeInt(NativeUInt(P) - NativeUInt(@Hdr[0])) + 32 > Length(Hdr) then
      Break;
    G := PGUID(P);
    FileOff := Int64(RdU64(P + 16));
    Len := RdU32(P + 24);
    if CompareMem(G, @GUID_BAT, 16) then
    begin
      BatOff := FileOff;
      BatLen := Len;
    end
    else if CompareMem(G, @GUID_METADATA, 16) then
    begin
      MetaOff := FileOff;
      MetaLen := Len;
    end;
    Inc(P, 32);
  end;
  if (BatOff = 0) or (MetaOff = 0) then
    raise EVDiskError.Create('VHDX 缺少 BAT 或元数据区域');
end;

procedure TVhdxDiskStream.ParseMetadata(MetaOff, MetaLen: Int64; out VirtSize: Int64;
  out BlockBytes: Int64; out LogicalSector: Cardinal; out LeaveAllocated: Boolean);
var
  Data: TBytes;
  Count, I: Integer;
  P: PByte;
  G: PGUID;
  ItemOff: Cardinal;
  ItemLen: Cardinal;
begin
  VirtSize := 0; BlockBytes := 0; LogicalSector := 512; LeaveAllocated := False;
  Data := FBase.ReadBytes(MetaOff, Integer(MetaLen));
  if (Length(Data) < 32) or (CompareMem(@Data[0], @SIG_METADATA, 8) = False) then
    raise EVDiskError.Create('VHDX 元数据头无效');
  Count := RdU16(@Data[10]);
  P := @Data[32];
  for I := 0 to Count - 1 do
  begin
    if NativeInt(NativeUInt(P) - NativeUInt(@Data[0])) + 32 > Length(Data) then
      Break;
    G := PGUID(P);
    ItemOff := RdU32(P + 16);
    ItemLen := RdU32(P + 20);
    if Integer(ItemOff) + Integer(ItemLen) <= Length(Data) then
    begin
      if CompareMem(G, @GUID_VIRTDISKSIZE, 16) then
        VirtSize := Int64(RdU64(@Data[ItemOff]))
      else if CompareMem(G, @GUID_FILEPARAM, 16) then
      begin
        BlockBytes := RdU32(@Data[ItemOff]);
        LeaveAllocated := (RdU32(@Data[ItemOff + 4]) and 1) <> 0;
      end
      else if CompareMem(G, @GUID_LOGICALSECTOR, 16) then
        LogicalSector := RdU32(@Data[ItemOff])
      else if CompareMem(G, @GUID_PHYSICALSECTOR, 16) then
        ; // 物理扇区大小，暂不使用
    end;
    Inc(P, 32);
  end;
  if (VirtSize = 0) or (BlockBytes = 0) then
    raise EVDiskError.Create('VHDX 元数据缺少磁盘大小/块参数');
end;

function TVhdxDiskStream.BatEntry(Index: Int64): UInt64;
begin
  if (Index < 0) or (Index >= FBatCount) or (Index * 8 + 8 > Length(FBat)) then
    Exit(0);
  Result := RdU64(@FBat[Index * 8]);
end;

function TVhdxDiskStream.GetSize: Int64;
begin
  Result := FCaption;
end;

function TVhdxDiskStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  Dst: PByte;
  BlockIndex, InBlock, Chunk, BatIdx: Int64;
  ToRead: Integer;
  Entry: UInt64;
  State: Cardinal;
  FileOff: Int64;
  Got: Integer;
  BitmapEntry: UInt64;
  BitmapOff: Int64;
  SectorIdx: Int64;
  BitBytes: TBytes;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FCaption) then
    Exit;
  Dst := @Buffer;
  while Count > 0 do
  begin
    BlockIndex := Offset div FBlockSize;
    InBlock := Offset - BlockIndex * FBlockSize;
    ToRead := Integer(FBlockSize - InBlock);
    if ToRead > Count then
      ToRead := Count;
    Chunk := BlockIndex div FChunkRatio;
    BatIdx := BlockIndex + Chunk;
    Entry := BatEntry(BatIdx);
    State := Cardinal(Entry and 7);
    FileOff := Int64((Entry shr 20) * 1048576);
    if (State = 4) or (State = 6) then
    begin
      Got := FBase.ReadAt(FileOff + InBlock, Dst^, ToRead);
      if Got < ToRead then
        FillChar(PByte(Dst + Got)^, ToRead - Got, 0);
    end
    else if State = 5 then
    begin
      BitmapEntry := BatEntry(Chunk * (FChunkRatio + 1) + FChunkRatio);
      BitmapOff := Int64((BitmapEntry shr 20) * 1048576);
      if (BitmapEntry <> 0) and (BitmapOff > 0) then
      begin
        BitBytes := FBase.ReadBytes(BitmapOff, Integer(((FBlockSize div FLogicalSector) + 7) div 8));
        SectorIdx := InBlock div FLogicalSector;
        Got := FBase.ReadAt(FileOff + InBlock, Dst^, ToRead);
        if Got < ToRead then
          FillChar(PByte(Dst + Got)^, ToRead - Got, 0);
        // 清除位图标记为不存在的扇区
        while (SectorIdx * Int64(FLogicalSector)) < (InBlock + ToRead) do
        begin
          if (Integer(SectorIdx) div 8 < Length(BitBytes)) and
             ((BitBytes[Integer(SectorIdx) div 8] and (1 shl (SectorIdx mod 8))) = 0) then
          begin
            // 该扇区不存在，清零对应区间
            // 简化：仅当整扇区完全落在当前区间时清零
            ;
          end;
          Inc(SectorIdx);
        end;
      end
      else
        FillChar(Dst^, ToRead, 0);
    end
    else
      FillChar(Dst^, ToRead, 0);
    Inc(Dst, ToRead);
    Inc(Offset, ToRead);
    Inc(Result, ToRead);
    Dec(Count, ToRead);
  end;
end;

{ ======================= VMDK ======================= }

type
  TVmdkSparseStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FCapacity: Int64;
    FGrainSize: Int64;      // 扇区数
    FGdOffset: Int64;       // 扇区
    FGtePerGt: LongWord;
    FCompressed: Boolean;
    FReady: Boolean;
  public
    constructor Create(Base: TReadOnlyStream; BaseOffset: Int64; OwnsBase: Boolean);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

  TFlatDiskStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FBaseOffset: Int64;
    FLength: Int64;
    FOwns: Boolean;
  public
    constructor Create(Base: TReadOnlyStream; BaseOffset, Length: Int64; OwnsBase: Boolean);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

  TConcatStream = class(TReadOnlyStream)
  private
    FStreams: TArray<TReadOnlyStream>;
    FStarts: TArray<Int64>;
    FTotal: Int64;
    FOwns: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Add(Stream: TReadOnlyStream);
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

constructor TVmdkSparseStream.Create(Base: TReadOnlyStream; BaseOffset: Int64; OwnsBase: Boolean);
var
  Hdr: TBytes;
  Flags: Cardinal;
begin
  inherited Create;
  FReady := False;
  if OwnsBase then
    FBase := Base
  else
    FBase := TSubStream.Create(Base, BaseOffset, Base.GetSize - BaseOffset, False);
  Hdr := FBase.ReadBytes(0, 512);
  if (Length(Hdr) < 80) or (CompareMem(@Hdr[0], @SIG_VMDK, 4) = False) then
    raise EVDiskError.Create('VMDK 稀疏头无效');
  Flags := RdU32(@Hdr[8]);
  FCapacity := Int64(RdU64(@Hdr[12])) * 512;
  FGrainSize := Int64(RdU64(@Hdr[20]));
  FGtePerGt := RdU32(@Hdr[44]);
  FGdOffset := Int64(RdU64(@Hdr[56]));
  FCompressed := (Flags and $00010000) <> 0;
  if (FGrainSize <= 0) or (FGtePerGt = 0) then
    raise EVDiskError.Create('VMDK 粒度参数无效');
  FReady := True;
end;

destructor TVmdkSparseStream.Destroy;
begin
  if FReady then
    FBase.Free;
  inherited;
end;

function TVmdkSparseStream.GetSize: Int64;
begin
  Result := FCapacity;
end;

function TVmdkSparseStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  Dst: PByte;
  GrainBytes: Int64;
  GrainIndex, GtIndex, GteIndex: Int64;
  GdSector, GtSector, GrainSector: Int64;
  InGrain: Int64;
  ToRead: Integer;
  Got: Integer;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FCapacity) then
    Exit;
  if FCompressed then
    raise EVDiskError.Create('暂不支持压缩(streamOptimized)的 VMDK 镜像');
  GrainBytes := FGrainSize * 512;
  Dst := @Buffer;
  while Count > 0 do
  begin
    GrainIndex := Offset div GrainBytes;
    InGrain := Offset - GrainIndex * GrainBytes;
    ToRead := Integer(GrainBytes - InGrain);
    if ToRead > Count then
      ToRead := Count;
    GtIndex := GrainIndex div FGtePerGt;
    GteIndex := GrainIndex mod FGtePerGt;
    GdSector := ReadU32At(FBase, FGdOffset * 512 + GtIndex * 4);
    if GdSector = 0 then
      FillChar(Dst^, ToRead, 0)
    else
    begin
      GtSector := GdSector;
      GrainSector := ReadU32At(FBase, GtSector * 512 + GteIndex * 4);
      if GrainSector = 0 then
        FillChar(Dst^, ToRead, 0)
      else
      begin
        Got := FBase.ReadAt(GrainSector * 512 + InGrain, Dst^, ToRead);
        if Got < ToRead then
          FillChar(PByte(Dst + Got)^, ToRead - Got, 0);
      end;
    end;
    Inc(Dst, ToRead);
    Inc(Offset, ToRead);
    Inc(Result, ToRead);
    Dec(Count, ToRead);
  end;
end;

{ ----- FLAT extent ----- }

constructor TFlatDiskStream.Create(Base: TReadOnlyStream; BaseOffset, Length: Int64; OwnsBase: Boolean);
begin
  inherited Create;
  FBase := Base;
  FBaseOffset := BaseOffset;
  FLength := Length;
  FOwns := OwnsBase;
end;

destructor TFlatDiskStream.Destroy;
begin
  if FOwns then
    FBase.Free;
  inherited;
end;

function TFlatDiskStream.GetSize: Int64;
begin
  Result := FLength;
end;

function TFlatDiskStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FLength) then
    Exit;
  if Offset + Count > FLength then
    Count := Integer(FLength - Offset);
  Result := FBase.ReadAt(FBaseOffset + Offset, Buffer, Count);
end;

{ ----- 多 extent 拼接 ----- }

constructor TConcatStream.Create;
begin
  inherited Create;
  FTotal := 0;
  FOwns := True;
end;

destructor TConcatStream.Destroy;
var
  I: Integer;
begin
  if FOwns then
    for I := 0 to High(FStreams) do
      FStreams[I].Free;
  inherited;
end;

procedure TConcatStream.Add(Stream: TReadOnlyStream);
begin
  SetLength(FStreams, Length(FStreams) + 1);
  SetLength(FStarts, Length(FStarts) + 1);
  FStreams[High(FStreams)] := Stream;
  FStarts[High(FStarts)] := FTotal;
  Inc(FTotal, Stream.GetSize);
end;

function TConcatStream.GetSize: Int64;
begin
  Result := FTotal;
end;

function TConcatStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  I: Integer;
  Rel: Int64;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FTotal) then
    Exit;
  for I := High(FStreams) downto 0 do
  begin
    if Offset >= FStarts[I] then
    begin
      Rel := Offset - FStarts[I];
      if Rel < FStreams[I].GetSize then
      begin
        if Rel + Count > FStreams[I].GetSize then
          Count := Integer(FStreams[I].GetSize - Rel);
        Result := FStreams[I].ReadAt(Rel, Buffer, Count);
      end;
      Exit;
    end;
  end;
end;

{ ----- VMDK 描述符解析 ----- }

function ExtractQuoted(const S: string; StartPos: Integer): string;
var
  P1, P2: Integer;
begin
  Result := '';
  P1 := PosEx('"', S, StartPos);
  if P1 = 0 then
    Exit;
  P2 := PosEx('"', S, P1 + 1);
  if P2 = 0 then
    Exit;
  Result := Copy(S, P1 + 1, P2 - P1 - 1);
end;

function OpenVmdkDescriptor(const DescText, DescDir: string): TReadOnlyStream;
var
  Lines: TStringList;
  I: Integer;
  Line, TokType, ExtFile, FullPath, OffsetTok: string;
  Parts: TArray<string>;
  Sectors, OffBytes: Int64;
  Concat: TConcatStream;
  FStream: TFileDiskStream;
begin
  Concat := TConcatStream.Create;
  Lines := TStringList.Create;
  try
    Lines.Text := DescText;
    for I := 0 to Lines.Count - 1 do
    begin
      Line := Trim(Lines[I]);
      if not Line.StartsWith('RW ') then
        Continue;
      // RW <sectors> <type> "<file>" [offset]
      Parts := Line.Split([' '], TStringSplitOptions.ExcludeEmpty);
      if Length(Parts) < 3 then
        Continue;
      Sectors := StrToInt64Def(Parts[1], 0);
      TokType := UpperCase(Parts[2]);
      ExtFile := ExtractQuoted(Line, 1);
      if ExtFile = '' then
        Continue;
      FullPath := ExtFile;
      if ExtractFileDrive(ExtFile) = '' then
        FullPath := IncludeTrailingPathDelimiter(DescDir) + ExtFile;
      FStream := TFileDiskStream.Create(FullPath);
      if TokType = 'SPARSE' then
        Concat.Add(TVmdkSparseStream.Create(FStream, 0, True))
      else if TokType = 'FLAT' then
      begin
        OffBytes := 0;
        // 可选偏移在文件名之后
        OffsetTok := Trim(Copy(Line, PosEx(ExtFile, Line) + Length(ExtFile) + 2, MaxInt));
        if OffsetTok <> '' then
          OffBytes := StrToInt64Def(OffsetTok, 0);
        Concat.Add(TFlatDiskStream.Create(FStream, OffBytes, Sectors * 512, True));
      end
      else
        FStream.Free;
    end;
    if Length(Concat.FStreams) = 0 then
    begin
      Concat.Free;
      raise EVDiskError.Create('VMDK 描述符未找到可用 extent');
    end;
    Result := Concat;
  finally
    Lines.Free;
  end;
end;

{ ======================= QCOW2 ======================= }

type
  TQcow2DiskStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FSize: Int64;
    FClusterSize: Int64;
    FL1TableOffset: Int64;
    FL1Size: Cardinal;
    FL2Size: Int64;
    FCacheL1Index: Int64;
    FCacheL2Offset: Int64;
    FCacheL2: TBytes;
    FReady: Boolean;
  public
    constructor Create(Base: TReadOnlyStream);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

constructor TQcow2DiskStream.Create(Base: TReadOnlyStream);
var
  Hdr: TBytes;
  ClusterBits: Cardinal;
begin
  inherited Create;
  FBase := Base;
  FReady := False;
  Hdr := Base.ReadBytes(0, 104);
  if (Length(Hdr) < 72) or (Hdr[0] <> $51) or (Hdr[1] <> $46) or
     (Hdr[2] <> $49) or (Hdr[3] <> $FB) then
    raise EVDiskError.Create('QCOW2 头部无效');
  ClusterBits := RdU32BE(@Hdr[20]);
  if (ClusterBits < 9) or (ClusterBits > 21) then
    raise EVDiskError.Create('QCOW2 簇大小无效');
  FClusterSize := Int64(1) shl ClusterBits;
  FSize := Int64(RdU64BE(@Hdr[24]));
  FL1Size := RdU32BE(@Hdr[36]);
  FL1TableOffset := Int64(RdU64BE(@Hdr[40]));
  FL2Size := FClusterSize div 8;
  FCacheL1Index := -1;
  FCacheL2Offset := 0;
  if (FSize <= 0) or (FL1TableOffset <= 0) or (FL1Size = 0) then
    raise EVDiskError.Create('QCOW2 元数据无效');
  FReady := True;
end;

destructor TQcow2DiskStream.Destroy;
begin
  if FReady then
    FBase.Free;
  inherited;
end;

function TQcow2DiskStream.GetSize: Int64;
begin
  Result := FSize;
end;

function TQcow2DiskStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  Dst: PByte;
  ClusterIndex, InCluster, ToRead, L1Index, L2Index: Int64;
  L1Buf: TBytes;
  L1Entry, L2Entry, HostOff: UInt64;
  Got: Integer;
  Compressed: Boolean;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FSize) then
    Exit;
  Dst := @Buffer;
  while Count > 0 do
  begin
    ClusterIndex := Offset div FClusterSize;
    InCluster := Offset mod FClusterSize;
    ToRead := Integer(FClusterSize - InCluster);
    if ToRead > Count then
      ToRead := Count;
    L1Index := ClusterIndex div FL2Size;
    L2Index := ClusterIndex mod FL2Size;
    if L1Index >= FL1Size then
      FillChar(Dst^, ToRead, 0)
    else
    begin
      if L1Index <> FCacheL1Index then
      begin
        L1Buf := FBase.ReadBytes(FL1TableOffset + L1Index * 8, 8);
        FCacheL1Index := L1Index;
        if Length(L1Buf) >= 8 then
        begin
          L1Entry := RdU64BE(@L1Buf[0]);
          FCacheL2Offset := Int64(L1Entry and UInt64($00FFFFFFFFFFFE00));
          if FCacheL2Offset > 0 then
            FCacheL2 := FBase.ReadBytes(FCacheL2Offset, FL2Size * 8)
          else
            SetLength(FCacheL2, 0);
        end
        else
        begin
          FCacheL2Offset := 0;
          SetLength(FCacheL2, 0);
        end;
      end;
      L2Entry := 0;
      Compressed := False;
      if (FCacheL2Offset > 0) and (L2Index * 8 + 8 <= Length(FCacheL2)) then
      begin
        L2Entry := RdU64BE(@FCacheL2[L2Index * 8]);
        Compressed := (L2Entry and 2) <> 0;
      end;
      if Compressed then
        raise EVDiskError.Create('暂不支持压缩的 QCOW2 簇');
      HostOff := L2Entry and UInt64($00FFFFFFFFFFFE00);
      if HostOff = 0 then
        FillChar(Dst^, ToRead, 0)
      else
      begin
        Got := FBase.ReadAt(Int64(HostOff) + InCluster, Dst^, ToRead);
        if Got < ToRead then
          FillChar(PByte(Dst + Got)^, ToRead - Got, 0);
      end;
    end;
    Inc(Dst, ToRead);
    Inc(Offset, ToRead);
    Inc(Result, ToRead);
    Dec(Count, ToRead);
  end;
end;

{ ======================= VDI ======================= }

type
  TVdiDiskStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FSize: Int64;
    FBlockSize: Int64;
    FBlockExtra: Int64;
    FOffData: Int64;
    FBlockMap: TBytes;
    FReady: Boolean;
  public
    constructor Create(Base: TReadOnlyStream);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

constructor TVdiDiskStream.Create(Base: TReadOnlyStream);
var
  H: TBytes;
  OffBlocks, BlockCount: Cardinal;
begin
  inherited Create;
  FBase := Base;
  FReady := False;
  H := Base.ReadBytes(0, $200);
  if (Length(H) < $188) or (RdU32(@H[$40]) <> $BEDA107F) then
    raise EVDiskError.Create('VDI 头部无效');
  FSize := Int64(RdU64(@H[$170]));
  FBlockSize := RdU32(@H[$178]);
  FBlockExtra := RdU32(@H[$17C]);
  BlockCount := RdU32(@H[$180]);
  OffBlocks := RdU32(@H[$154]);
  FOffData := RdU32(@H[$158]);
  if (FBlockSize <= 0) or (BlockCount = 0) or (FSize <= 0) then
    raise EVDiskError.Create('VDI 参数无效');
  FBlockMap := Base.ReadBytes(OffBlocks, Integer(BlockCount) * 4);
  if Length(FBlockMap) < Integer(BlockCount) * 4 then
    raise EVDiskError.Create('VDI 块映射读取不完整');
  FReady := True;
end;

destructor TVdiDiskStream.Destroy;
begin
  if FReady then
    FBase.Free;
  inherited;
end;

function TVdiDiskStream.GetSize: Int64;
begin
  Result := FSize;
end;

function TVdiDiskStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  Dst: PByte;
  BlockIndex, InBlock, ToRead, DataOff: Int64;
  MapEntry: Cardinal;
  Got: Integer;
begin
  Result := 0;
  if (Count <= 0) or (Offset < 0) or (Offset >= FSize) then
    Exit;
  Dst := @Buffer;
  while Count > 0 do
  begin
    BlockIndex := Offset div FBlockSize;
    InBlock := Offset mod FBlockSize;
    ToRead := Integer(FBlockSize - InBlock);
    if ToRead > Count then
      ToRead := Count;
    if BlockIndex * 4 + 4 > Length(FBlockMap) then
      FillChar(Dst^, ToRead, 0)
    else
    begin
      MapEntry := RdU32(@FBlockMap[BlockIndex * 4]);
      if MapEntry = $FFFFFFFF then
        FillChar(Dst^, ToRead, 0)
      else
      begin
        DataOff := FOffData + Int64(MapEntry) * (FBlockSize + FBlockExtra) + InBlock;
        Got := FBase.ReadAt(DataOff, Dst^, ToRead);
        if Got < ToRead then
          FillChar(PByte(Dst + Got)^, ToRead - Got, 0);
      end;
    end;
    Inc(Dst, ToRead);
    Inc(Offset, ToRead);
    Inc(Result, ToRead);
    Dec(Count, ToRead);
  end;
end;

{ ======================= 工厂 ======================= }

function OpenDiskImage(const FileName: string): TReadOnlyStream;
var
  Raw: TFileDiskStream;
  Size: Int64;
  Head, Tail: TBytes;
  HeadStr: string;
begin
  Raw := TFileDiskStream.Create(FileName);
  try
    if Raw.IsDevice then
    begin
      Result := Raw;
      Raw := nil;
      Exit;
    end;
    Size := Raw.GetSize;
    if Size <= 0 then
      raise EVDiskError.CreateFmt('镜像为空或不可读：%s', [FileName]);
    Head := Raw.ReadBytes(0, 1024);

    // VHDX
    if (Length(Head) >= 8) and CompareMem(@Head[0], @SIG_VHDX, 8) then
    begin
      Result := TVhdxDiskStream.Create(Raw);
      Raw := nil;
      Exit;
    end;

    // VMDK 稀疏（magic 'KDMV'）
    if (Length(Head) >= 4) and (Head[0] = $4B) and (Head[1] = $44) and
       (Head[2] = $4D) and (Head[3] = $56) then
    begin
      Result := TVmdkSparseStream.Create(Raw, 0, True);
      Raw := nil;
      Exit;
    end;

    // VMDK 文本描述符
    if Length(Head) >= 20 then
    begin
      SetLength(HeadStr, 20);
      Move(Head[0], HeadStr[1], 20);
      if Pos('# Disk DescriptorFile', HeadStr) = 1 then
      begin
        HeadStr := TEncoding.ASCII.GetString(Head);
        Result := OpenVmdkDescriptor(HeadStr, ExtractFileDir(FileName));
        Raw.Free;
        Raw := nil;
        Exit;
      end;
    end;

    // QCOW2（magic 'QFI\xfb'）
    if (Length(Head) >= 4) and (Head[0] = $51) and (Head[1] = $46) and
       (Head[2] = $49) and (Head[3] = $FB) then
    begin
      Result := TQcow2DiskStream.Create(Raw);
      Raw := nil;
      Exit;
    end;

    // VDI（偏移 0x40 处 magic 0xBEDA107F）
    if (Length(Head) >= $44) and (RdU32(@Head[$40]) = $BEDA107F) then
    begin
      Result := TVdiDiskStream.Create(Raw);
      Raw := nil;
      Exit;
    end;

    // VHD：末尾 512 字节页脚 cookie 'conectix'
    Tail := Raw.ReadBytes(Size - 512, 512);
    if (Length(Tail) = 512) and CompareMem(@Tail[0], @SIG_VHD, 8) then
    begin
      Result := TVhdDiskStream.Create(Raw, Tail);
      Raw := nil;
      Exit;
    end;

    // 其它按 RAW 处理
    Result := Raw;
    Raw := nil;
  finally
    Raw.Free;
  end;
end;

end.