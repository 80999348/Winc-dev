unit uLvm;

{ 简易 LVM2 物理卷(PV)解析：仅支持单物理卷下的线性(striped×1)逻辑卷，
  输出各逻辑卷在 PV 内的字节偏移与长度，供上层以连续子流方式访问。 }

interface

uses
  System.SysUtils, System.Classes, uDiskBase;

type
  TLvmVol = record
    Name: string;
    RelOffset: Int64;   // 相对 PV 分区起始的字节偏移
    Size: Int64;
    MultiExtent: Boolean;
  end;

{ 判断该流是否为 LVM2 物理卷（LABELONE + 'LVM2 001'） }
function IsLvmPv(PV: TReadOnlyStream): Boolean;
{ 解析 PV 元数据，返回线性逻辑卷列表；失败返回空数组 }
function ParseLvm(PV: TReadOnlyStream): TArray<TLvmVol>;

implementation

uses
  System.StrUtils;

const
  SIG_LABELONE: array[0..7] of AnsiChar = 'LABELONE';
  SIG_LVM2: array[0..7] of AnsiChar = 'LVM2 001';
  MAX_META_READ = 16 * 1024 * 1024;

function ReadIntKey(const Win, Key: string): Int64;
var
  P, N: Integer;
  Neg: Boolean;
  V: Int64;
begin
  Result := 0;
  P := Pos(Key, Win);
  if P = 0 then
    Exit;
  P := PosEx('=', Win, P + Length(Key));
  if P = 0 then
    Exit;
  Inc(P);
  while (P <= Length(Win)) and ((Win[P] = ' ') or (Win[P] = #9)) do
    Inc(P);
  Neg := False;
  if (P <= Length(Win)) and (Win[P] = '-') then
  begin
    Neg := True;
    Inc(P);
  end;
  V := 0;
  N := 0;
  while (P <= Length(Win)) and (Win[P] >= '0') and (Win[P] <= '9') do
  begin
    V := V * 10 + (Ord(Win[P]) - Ord('0'));
    Inc(P);
    Inc(N);
  end;
  if Neg then
    V := -V;
  if N > 0 then
    Result := V;
end;

function FindMatchingBrace(const S: string; OpenPos: Integer): Integer;
var
  I, Depth: Integer;
begin
  Result := 0;
  Depth := 0;
  for I := OpenPos to Length(S) do
  begin
    if S[I] = '{' then
      Inc(Depth)
    else if S[I] = '}' then
    begin
      Dec(Depth);
      if Depth = 0 then
        Exit(I);
    end;
  end;
end;

function ReadStartPe(const C: string): Int64;
var
  P, Q, R: Integer;
begin
  Result := 0;
  P := Pos('stripes', C);
  if P = 0 then
    Exit;
  P := PosEx('[', C, P);
  if P = 0 then
    Exit;
  Q := PosEx('"', C, P);
  if Q = 0 then
    Exit;
  Q := PosEx('"', C, Q + 1);
  if Q = 0 then
    Exit;
  R := Q + 1;
  while (R <= Length(C)) and ((C[R] < '0') or (C[R] > '9')) do
    Inc(R);
  if R > Length(C) then
    Exit;
  Result := 0;
  while (R <= Length(C)) and (C[R] >= '0') and (C[R] <= '9') do
  begin
    Result := Result * 10 + (Ord(C[R]) - Ord('0'));
    Inc(R);
  end;
end;

function IsLvmPv(PV: TReadOnlyStream): Boolean;
var
  B: TBytes;
begin
  Result := False;
  B := PV.ReadBytes(512, 512);
  if Length(B) < 512 then
    Exit;
  if CompareMem(@B[0], @SIG_LABELONE, 8) and CompareMem(@B[24], @SIG_LVM2, 8) then
    Result := True;
end;

function ParseLvm(PV: TReadOnlyStream): TArray<TLvmVol>;
var
  Buf: TBytes;
  Txt, Win, Best, LvSection, Content, Name: string;
  P, Np, Seq, BestSeq, LvOpen, LvClose, I, J, NameEnd, ClosePos: Integer;
  ExtentSize, PeStart, SegCount, StartExtent, ExtentCount, StripeCount, StartPE: Int64;
  V: TLvmVol;
  ReadLen: Int64;
begin
  SetLength(Result, 0);
  ReadLen := PV.GetSize;
  if ReadLen > MAX_META_READ then
    ReadLen := MAX_META_READ;
  if ReadLen < 1024 then
    Exit;
  Buf := PV.ReadBytes(0, Integer(ReadLen));
  Txt := TEncoding.ASCII.GetString(Buf);

  BestSeq := -1;
  Best := '';
  P := PosEx('Text Format Volume Group', Txt, 1);
  while P > 0 do
  begin
    Np := PosEx('Text Format Volume Group', Txt, P + 1);
    if Np = 0 then
      Win := Copy(Txt, P, 40000)
    else
      Win := Copy(Txt, P, Np - P);
    Seq := Integer(ReadIntKey(Win, 'seqno'));
    if Seq > BestSeq then
    begin
      BestSeq := Seq;
      Best := Win;
    end;
    P := Np;
  end;
  if Best = '' then
    Exit;

  ExtentSize := ReadIntKey(Best, 'extent_size');
  PeStart := ReadIntKey(Best, 'pe_start');
  if (ExtentSize <= 0) or (PeStart <= 0) then
    Exit;

  P := Pos('logical_volumes', Best);
  if P = 0 then
    Exit;
  P := PosEx('{', Best, P);
  if P = 0 then
    Exit;
  ClosePos := FindMatchingBrace(Best, P);
  if ClosePos = 0 then
    Exit;
  LvSection := Copy(Best, P + 1, ClosePos - P - 1);

  I := 1;
  while I <= Length(LvSection) do
  begin
    if LvSection[I] = '{' then
    begin
      J := I - 1;
      while (J >= 1) and ((LvSection[J] = ' ') or (LvSection[J] = #9) or
        (LvSection[J] = #13) or (LvSection[J] = #10)) do
        Dec(J);
      NameEnd := J;
      while (J >= 1) and (LvSection[J] <> ' ') and (LvSection[J] <> #9) and
        (LvSection[J] <> #13) and (LvSection[J] <> #10) and (LvSection[J] <> '{') do
        Dec(J);
      Name := Copy(LvSection, J + 1, NameEnd - J);
      LvOpen := FindMatchingBrace(LvSection, I);
      if LvOpen = 0 then
        Break;
      Content := Copy(LvSection, I + 1, LvOpen - I - 1);
      SegCount := ReadIntKey(Content, 'segment_count');
      StartExtent := ReadIntKey(Content, 'start_extent');
      ExtentCount := ReadIntKey(Content, 'extent_count');
      StripeCount := ReadIntKey(Content, 'stripe_count');
      StartPE := ReadStartPe(Content);
      V.Name := Name;
      V.MultiExtent := (SegCount > 1) or (StripeCount <> 1);
      V.RelOffset := Int64(PeStart) * 512 + StartPE * ExtentSize * 512;
      V.Size := ExtentCount * ExtentSize * 512;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := V;
      I := LvOpen + 1;
    end
    else
      Inc(I);
  end;
end;

end.