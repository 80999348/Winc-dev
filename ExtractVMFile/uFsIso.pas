unit uFsIso;

{ ISO9660 光盘镜像只读解析（支持 Joliet 长文件名）。 }

interface

uses
  System.SysUtils, System.Classes, uDiskBase, uFileSystem;

type
  TIsoEntry = record
    Name: string;
    Extent: Integer;      // 起始逻辑扇区(LBA，2048 字节)
    Length: Int64;
    IsDir: Boolean;
    Modified: TDateTime;
    Found: Boolean;
  end;

  TIsoFileSystem = class(TInterfacedObject, IFileSystem)
  private
    FBase: TReadOnlyStream;
    FSectorSize: Integer;
    FRootExtent: Integer;
    FRootLength: Int64;
    FJoliet: Boolean;
    FVolumeName: string;
    FVolumeSize: Int64;
    procedure LoadDescriptors;
    function ReadSectors(Lba: Integer; Count: Int64): TBytes;
    function DecodeName(P: PByte; ByteLen: Integer): string;
    function ParseDir(const Data: TBytes): TArray<TIsoEntry>;
    function ResolveExtent(const Path: string; out Len: Int64; out IsDir: Boolean): Integer;
  public
    constructor Create(Partition: TReadOnlyStream);
    function FsName: string;
    function VolumeSize: Int64;
    function VolumeLabel: string;
    function ListDir(const Path: string): TFsEntries;
    function ReadFile(const Path: string; OutStream: TStream): Int64;
    function ReadHead(const Path: string; MaxBytes: Integer): TBytes;
  end;

function TryCreateIso(Partition: TReadOnlyStream): IFileSystem;

implementation

const
  SIG_CD001: array[0..4] of AnsiChar = 'CD001';

function DecodeAsciiStr(P: PByte; Len: Integer): string;
var
  S: AnsiString;
  I: Integer;
begin
  SetLength(S, Len);
  for I := 1 to Len do
    S[I] := AnsiChar(P[I - 1]);
  Result := string(S);
end;

function DecodeUtf16BEStr(P: PByte; ByteLen: Integer): string;
var
  W: TBytes;
  I, N: Integer;
begin
  N := ByteLen div 2;
  if N <= 0 then
    Exit('');
  SetLength(W, N * 2);
  for I := 0 to N - 1 do
  begin
    W[I * 2] := P[I * 2 + 1];
    W[I * 2 + 1] := P[I * 2];
  end;
  Result := TEncoding.Unicode.GetString(W);
end;

function IsoDate(P: PByte): TDateTime;
var
  Y, M, D, H, Mi, S: Integer;
begin
  Y := 1900 + P[0];
  M := P[1];
  D := P[2];
  H := P[3];
  Mi := P[4];
  S := P[5];
  if (M < 1) or (M > 12) or (D < 1) or (D > 31) then
    Exit(0);
  try
    Result := EncodeDate(Y, M, D) + EncodeTime(H, Mi, S, 0);
  except
    Result := 0;
  end;
end;

constructor TIsoFileSystem.Create(Partition: TReadOnlyStream);
begin
  inherited Create;
  FBase := Partition;
  FSectorSize := 2048;
  LoadDescriptors;
end;

procedure TIsoFileSystem.LoadDescriptors;
var
  Lba: Integer;
  B: TBytes;
begin
  FJoliet := False;
  FRootExtent := 0;
  FRootLength := 0;
  FVolumeName := '';
  FVolumeSize := 0;
  Lba := 16;
  while Lba < 16 + 64 do
  begin
    B := ReadSectors(Lba, 1);
    if Length(B) < FSectorSize then
      Break;
    if not ((B[0] = 1) or (B[0] = 2) or (B[0] = 255)) then
      Break;
    if CompareMem(@B[1], @SIG_CD001, 5) = False then
      Break;
    if B[0] = 255 then
      Break;
    if B[0] = 1 then
    begin
      if FRootExtent = 0 then
      begin
        FRootExtent := Integer(RdU32(@B[156 + 2]));
        FRootLength := Int64(RdU32(@B[156 + 10]));
        FVolumeName := Trim(DecodeAsciiStr(@B[40], 32));
        FVolumeSize := Int64(RdU32(@B[80])) * FSectorSize;
      end;
    end
    else if B[0] = 2 then
    begin
      if (B[88] = $25) and (B[89] = $2F) then  // Joliet 转义序列 '%/'
      begin
        FJoliet := True;
        FRootExtent := Integer(RdU32(@B[156 + 2]));
        FRootLength := Int64(RdU32(@B[156 + 10]));
        FVolumeName := Trim(DecodeUtf16BEStr(@B[40], 32));
        FVolumeSize := Int64(RdU32(@B[80])) * FSectorSize;
      end;
    end;
    Inc(Lba);
  end;
  if FRootExtent = 0 then
    raise EVDiskError.Create('不是有效的 ISO9660 镜像');
end;

function TIsoFileSystem.ReadSectors(Lba: Integer; Count: Int64): TBytes;
begin
  Result := FBase.ReadBytes(Int64(Lba) * FSectorSize, Integer(Count) * FSectorSize);
end;

function TIsoFileSystem.DecodeName(P: PByte; ByteLen: Integer): string;
var
  S: string;
  Pp: Integer;
begin
  if FJoliet then
    S := DecodeUtf16BEStr(P, ByteLen)
  else
    S := DecodeAsciiStr(P, ByteLen);
  if not FJoliet then
  begin
    Pp := Pos(';', S);
    if Pp > 0 then
      S := Copy(S, 1, Pp - 1);
    if (Length(S) > 0) and (S[Length(S)] = '.') then
      S := Copy(S, 1, Length(S) - 1);
  end;
  Result := Trim(S);
end;

function TIsoFileSystem.ParseDir(const Data: TBytes): TArray<TIsoEntry>;
var
  P, RecLen, NameLen: Integer;
  Flags: Byte;
  Extent, DataLen: Cardinal;
  E: TIsoEntry;
  IsDot: Boolean;
begin
  SetLength(Result, 0);
  P := 0;
  while P + 33 <= Length(Data) do
  begin
    RecLen := Data[P];
    if RecLen = 0 then
    begin
      P := ((P div FSectorSize) + 1) * FSectorSize;
      Continue;
    end;
    if P + RecLen > Length(Data) then
      Break;
    NameLen := Data[P + 32];
    Extent := RdU32(@Data[P + 2]);
    DataLen := RdU32(@Data[P + 10]);
    Flags := Data[P + 25];
    IsDot := (NameLen = 1) and ((Data[P + 33] = 0) or (Data[P + 33] = 1));
    if not IsDot then
    begin
      FillChar(E, SizeOf(E), 0);
      E.Name := DecodeName(@Data[P + 33], NameLen);
      E.Extent := Integer(Extent);
      E.Length := Int64(DataLen);
      E.IsDir := (Flags and $02) <> 0;
      E.Modified := IsoDate(@Data[P + 18]);
      E.Found := True;
      if E.Name <> '' then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := E;
      end;
    end;
    P := P + RecLen;
  end;
end;

function TIsoFileSystem.ResolveExtent(const Path: string; out Len: Int64;
  out IsDir: Boolean): Integer;
var
  Comps: TArray<string>;
  I, J: Integer;
  Data: TBytes;
  Entries: TArray<TIsoEntry>;
  CurExt: Integer;
  CurLen: Int64;
  Found: Boolean;
begin
  Comps := SplitPath(Path);
  CurExt := FRootExtent;
  CurLen := FRootLength;
  IsDir := True;
  for I := 0 to High(Comps) do
  begin
    Data := ReadSectors(CurExt, (CurLen + FSectorSize - 1) div FSectorSize);
    Entries := ParseDir(Data);
    Found := False;
    for J := 0 to High(Entries) do
      if SameText(Entries[J].Name, Comps[I]) then
      begin
        CurExt := Entries[J].Extent;
        CurLen := Entries[J].Length;
        IsDir := Entries[J].IsDir;
        Found := True;
        Break;
      end;
    if not Found then
      raise EVDiskError.CreateFmt('ISO 路径不存在：%s', [Path]);
    if (I < High(Comps)) and (not IsDir) then
      raise EVDiskError.CreateFmt('ISO 路径不是目录：%s', [Comps[I]]);
  end;
  Len := CurLen;
  Result := CurExt;
end;

function TIsoFileSystem.ReadHead(const Path: string; MaxBytes: Integer): TBytes;
var
  Extent: Integer;
  Len: Int64;
  IsDir: Boolean;
  N, Sec: Integer;
begin
  Result := nil;
  Extent := ResolveExtent(Path, Len, IsDir);
  if IsDir then
    Exit;
  N := MaxBytes;
  if Len < N then
    N := Integer(Len);
  if N <= 0 then
    Exit;
  Sec := (N + FSectorSize - 1) div FSectorSize;
  Result := ReadSectors(Extent, Sec);
  if Length(Result) > N then
    SetLength(Result, N);
end;

function TIsoFileSystem.FsName: string;
begin
  Result := 'ISO9660';
end;

function TIsoFileSystem.VolumeSize: Int64;
begin
  if FVolumeSize > 0 then
    Result := FVolumeSize
  else
    Result := FBase.GetSize;
end;

function TIsoFileSystem.VolumeLabel: string;
begin
  Result := FVolumeName;
end;

function TIsoFileSystem.ListDir(const Path: string): TFsEntries;
var
  Extent: Integer;
  Len: Int64;
  IsDir: Boolean;
  Data: TBytes;
  Entries: TArray<TIsoEntry>;
  I, N: Integer;
begin
  Extent := ResolveExtent(Path, Len, IsDir);
  if not IsDir then
    raise EVDiskError.CreateFmt('ISO 不是目录：%s', [Path]);
  Data := ReadSectors(Extent, (Len + FSectorSize - 1) div FSectorSize);
  Entries := ParseDir(Data);
  SetLength(Result, Length(Entries));
  N := 0;
  for I := 0 to High(Entries) do
  begin
    Result[N].Name := Entries[I].Name;
    Result[N].IsDir := Entries[I].IsDir;
    if Entries[I].IsDir then
      Result[N].Size := 0
    else
      Result[N].Size := Entries[I].Length;
    Result[N].Modified := Entries[I].Modified;
    Inc(N);
  end;
  SetLength(Result, N);
end;

function TIsoFileSystem.ReadFile(const Path: string; OutStream: TStream): Int64;
var
  Extent: Integer;
  Len: Int64;
  IsDir: Boolean;
  Data: TBytes;
  N: Integer;
begin
  Extent := ResolveExtent(Path, Len, IsDir);
  if IsDir then
    raise EVDiskError.CreateFmt('ISO 目标是目录：%s', [Path]);
  Result := 0;
  if Len <= 0 then
    Exit;
  Data := ReadSectors(Extent, (Len + FSectorSize - 1) div FSectorSize);
  N := Length(Data);
  if Int64(N) > Len then
    N := Integer(Len);
  if N > 0 then
  begin
    OutStream.WriteBuffer(Data[0], N);
    Result := N;
  end;
end;

function TryCreateIso(Partition: TReadOnlyStream): IFileSystem;
var
  B: TBytes;
begin
  Result := nil;
  B := Partition.ReadBytes(16 * 2048 + 1, 5);
  if (Length(B) >= 5) and CompareMem(@B[0], @SIG_CD001, 5) then
    Result := TIsoFileSystem.Create(Partition);
end;

end.