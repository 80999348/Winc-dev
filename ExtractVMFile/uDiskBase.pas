unit uDiskBase;

{ 基础层：只读随机访问流抽象、文件/物理磁盘流、字节序读取、通用工具。 }

interface

uses
  System.SysUtils, System.Classes, Winapi.Windows;

type
  EVDiskError = class(Exception);

  { 只读随机访问流。所有虚拟磁盘容器与文件系统都以此为基础。 }
  TReadOnlyStream = class
  public
    function GetSize: Int64; virtual; abstract;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; virtual; abstract;
    { 读取 Count 字节到新数组（返回实际读取长度可能小于 Count） }
    function ReadBytes(Offset: Int64; Count: Integer): TBytes;
    { 精确读取 Count 字节，不足则返回 False }
    function ReadAtExact(Offset: Int64; var Buffer; Count: Integer): Boolean;
  end;

  { 基于文件句柄的流。同时支持普通磁盘镜像文件与物理磁盘（\\.\PhysicalDriveN）。 }
  TFileDiskStream = class(TReadOnlyStream)
  private
    FHandle: THandle;
    FSize: Int64;
    FAlign: Integer;       // 物理磁盘按扇区对齐读取
    FIsDevice: Boolean;
  public
    constructor Create(const FileName: string);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
    property IsDevice: Boolean read FIsDevice;
  end;

  { 内存缓冲上的只读流（用于子范围视图，例如单个分区）。 }
  TSubStream = class(TReadOnlyStream)
  private
    FBase: TReadOnlyStream;
    FBaseOffset: Int64;
    FLength: Int64;
    FOwnsBase: Boolean;
  public
    constructor Create(Base: TReadOnlyStream; BaseOffset, Length: Int64; OwnsBase: Boolean = False);
    destructor Destroy; override;
    function GetSize: Int64; override;
    function ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer; override;
  end;

// 小端读取
function RdU8(P: PByte): Byte; inline;
function RdU16(P: PByte): Word; inline;
function RdU32(P: PByte): Cardinal; inline;
function RdU64(P: PByte): UInt64; inline;
// 大端读取
function RdU16BE(P: PByte): Word; inline;
function RdU32BE(P: PByte): Cardinal; inline;
function RdU64BE(P: PByte): UInt64; inline;

function CeilDiv(A, B: Int64): Int64; inline;

function GetHumanSize(Size: Int64): string;
function GuidToStr(const G: TGUID): string;
{ 从字节缓冲区（16 字节，VHDX/GPT 的小端混合布局）构造 GUID 并格式化 }
function GuidFromMixed(P: PByte): TGUID;
function GuidFromLE(P: PByte): TGUID;

implementation

function CeilDiv(A, B: Int64): Int64;
begin
  if B = 0 then
    Exit(0);
  Result := (A + B - 1) div B;
end;

function RdU8(P: PByte): Byte;
begin
  Result := P[0];
end;

function RdU16(P: PByte): Word;
begin
  Result := Word(P[0]) or (Word(P[1]) shl 8);
end;

function RdU32(P: PByte): Cardinal;
begin
  Result := Cardinal(P[0]) or (Cardinal(P[1]) shl 8) or
            (Cardinal(P[2]) shl 16) or (Cardinal(P[3]) shl 24);
end;

function RdU64(P: PByte): UInt64;
begin
  Result := UInt64(RdU32(P)) or (UInt64(RdU32(P + 4)) shl 32);
end;

function RdU16BE(P: PByte): Word;
begin
  Result := (Word(P[0]) shl 8) or Word(P[1]);
end;

function RdU32BE(P: PByte): Cardinal;
begin
  Result := (Cardinal(P[0]) shl 24) or (Cardinal(P[1]) shl 16) or
            (Cardinal(P[2]) shl 8) or Cardinal(P[3]);
end;

function RdU64BE(P: PByte): UInt64;
begin
  Result := (UInt64(RdU32BE(P)) shl 32) or UInt64(RdU32BE(P + 4));
end;

function TReadOnlyStream.ReadBytes(Offset: Int64; Count: Integer): TBytes;
var
  Got: Integer;
begin
  SetLength(Result, Count);
  if Count <= 0 then
    Exit;
  Got := ReadAt(Offset, Result[0], Count);
  if Got < Count then
    SetLength(Result, Got);
end;

function TReadOnlyStream.ReadAtExact(Offset: Int64; var Buffer; Count: Integer): Boolean;
begin
  Result := (Count = 0) or (ReadAt(Offset, Buffer, Count) = Count);
end;

{ ---------------- TFileDiskStream ---------------- }

function GetDeviceLength(h: THandle): Int64;
const
  IOCTL_DISK_GET_LENGTH_INFO = $0007405C;
type
  TGetLengthInformation = packed record
    Length: Int64;
  end;
var
  Info: TGetLengthInformation;
  Ret: DWORD;
begin
  Result := 0;
  if DeviceIoControl(h, IOCTL_DISK_GET_LENGTH_INFO, nil, 0, @Info, SizeOf(Info), Ret, nil) then
    Result := Info.Length;
end;

constructor TFileDiskStream.Create(const FileName: string);
var
  IsDev: Boolean;
  Len: TLargeInteger;
begin
  inherited Create;
  IsDev := (Length(FileName) > 4) and (Copy(FileName, 1, 4) = '\\.\');
  FIsDevice := IsDev;
  FHandle := CreateFile(PChar(FileName), GENERIC_READ,
    FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING,
    FILE_ATTRIBUTE_NORMAL, 0);
  if FHandle = INVALID_HANDLE_VALUE then
    raise EVDiskError.CreateFmt('无法打开镜像：%s（错误码 %u）', [FileName, Cardinal(GetLastError)]);
  if IsDev then
  begin
    FAlign := 512;
    FSize := GetDeviceLength(FHandle);
  end
  else
  begin
    FAlign := 1;
    if GetFileSizeEx(FHandle, Len) then
      FSize := Len
    else
      FSize := 0;
  end;
end;

destructor TFileDiskStream.Destroy;
begin
  if (FHandle <> 0) and (FHandle <> INVALID_HANDLE_VALUE) then
    CloseHandle(FHandle);
  inherited;
end;

function TFileDiskStream.GetSize: Int64;
begin
  Result := FSize;
end;

function TFileDiskStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
var
  BytesRead: DWORD;
  StartOff, EndOff, RawLen: Int64;
  Raw: TBytes;
  Avail: Integer;
begin
  Result := 0;
  if Count <= 0 then
    Exit;
  if Offset < 0 then
    Exit;
  if FAlign <= 1 then
  begin
    if not SetFilePointerEx(FHandle, Offset, nil, FILE_BEGIN) then
      Exit(0);
    if not ReadFile(FHandle, Buffer, DWORD(Count), BytesRead, nil) then
      Exit(0);
    Result := Integer(BytesRead);
  end
  else
  begin
    StartOff := (Offset div FAlign) * FAlign;
    EndOff := CeilDiv(Offset + Count, FAlign) * FAlign;
    RawLen := EndOff - StartOff;
    SetLength(Raw, RawLen);
    if not SetFilePointerEx(FHandle, StartOff, nil, FILE_BEGIN) then
      Exit(0);
    if not ReadFile(FHandle, Raw[0], DWORD(RawLen), BytesRead, nil) then
      Exit(0);
    Avail := Integer(BytesRead) - Integer(Offset - StartOff);
    if Avail <= 0 then
      Exit(0);
    if Avail > Count then
      Avail := Count;
    Move(Raw[Integer(Offset - StartOff)], Buffer, Avail);
    Result := Avail;
  end;
end;

{ ---------------- TSubStream ---------------- }

constructor TSubStream.Create(Base: TReadOnlyStream; BaseOffset, Length: Int64; OwnsBase: Boolean);
begin
  inherited Create;
  FBase := Base;
  FBaseOffset := BaseOffset;
  FLength := Length;
  FOwnsBase := OwnsBase;
  if (FBase <> nil) and (Length > FBase.GetSize - BaseOffset) then
    FLength := FBase.GetSize - BaseOffset;
end;

destructor TSubStream.Destroy;
begin
  if FOwnsBase then
    FBase.Free;
  inherited;
end;

function TSubStream.GetSize: Int64;
begin
  Result := FLength;
end;

function TSubStream.ReadAt(Offset: Int64; var Buffer; Count: Integer): Integer;
begin
  if Offset < 0 then
    Exit(0);
  if Offset >= FLength then
    Exit(0);
  if Offset + Count > FLength then
    Count := Integer(FLength - Offset);
  if Count <= 0 then
    Exit(0);
  Result := FBase.ReadAt(FBaseOffset + Offset, Buffer, Count);
end;

{ ---------------- 工具函数 ---------------- }

function GetHumanSize(Size: Int64): string;
begin
  if Size < 1024 then
    Result := IntToStr(Size) + 'B'
  else if Size < 1024 * 1024 then
    Result := FormatFloat('0.00', Size / 1024.0) + 'KB'
  else if Size < Int64(1024) * 1024 * 1024 then
    Result := FormatFloat('0.00', Size / 1024.0 / 1024.0) + 'MB'
  else if Size < Int64(1024) * 1024 * 1024 * 1024 then
    Result := FormatFloat('0.00', Size / 1024.0 / 1024.0 / 1024.0) + 'GB'
  else
    Result := FormatFloat('0.00', Size / 1024.0 / 1024.0 / 1024.0 / 1024.0) + 'TB';
end;

function GuidToStr(const G: TGUID): string;
begin
  Result := Format('{%.8X-%.4X-%.4X-%.2X%.2X-%.2X%.2X%.2X%.2X%.2X%.2X}',
    [G.D1, G.D2, G.D3, G.D4[0], G.D4[1], G.D4[2], G.D4[3], G.D4[4], G.D4[5], G.D4[6], G.D4[7]]);
end;

function GuidFromLE(P: PByte): TGUID;
begin
  // 前三个字段按小端存储，后 8 字节为原始字节
  Result.D1 := RdU32(P);
  Result.D2 := RdU16(P + 4);
  Result.D3 := RdU16(P + 6);
  Move(P[8], Result.D4[0], 8);
end;

function GuidFromMixed(P: PByte): TGUID;
begin
  Result := GuidFromLE(P);
end;

end.