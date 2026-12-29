program ExtractVMFileCli;

{ 无界面命令行版本：供 Winc 等外部程序调用，读取磁盘镜像中的文件。
  用法：
    ExtractVMFileCli volumes <image>                      列出卷（JSON）
    ExtractVMFileCli ls      <image> <vol> <path>          列出目录（JSON）
    ExtractVMFileCli cat     <image> <vol> <path> <out>    提取文件到本地
    ExtractVMFileCli cat     <image> <vol> <path> -        提取文件到标准输出
  退出码：0 成功，1 参数错误，2 镜像/卷/文件读取失败。 }

{$APPTYPE CONSOLE}

uses
  Winapi.Windows, System.SysUtils, System.Classes, uDiskBase, uFileSystem,
  uVmBrowser;

function JsonStr(const S: string): string;
var
  I: Integer;
  C: Char;
begin
  Result := '"';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    case C of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #8: Result := Result + '\b';
      #9: Result := Result + '\t';
      #10: Result := Result + '\n';
      #12: Result := Result + '\f';
      #13: Result := Result + '\r';
    else
      if Ord(C) < 32 then
        Result := Result + '\u' + Format('%.4x', [Ord(C)])
      else
        Result := Result + C;
    end;
  end;
  Result := Result + '"';
end;

procedure WriteUtf8(const S: string);
var
  U: UTF8String;
begin
  U := UTF8String(S);
  if Length(U) > 0 then
    FileWrite(GetStdHandle(STD_OUTPUT_HANDLE), U[1], Length(U));
end;

procedure OutLn(const S: string);
begin
  WriteUtf8(S + #10);
end;

function InstantToIso(D: TDateTime): string;
begin
  Result := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', D);
end;

procedure CmdVolumes(const Image: string);
var
  B: TVmBrowser;
  I: Integer;
  Info: TVmVolumeInfo;
  FsName, LabelStr: string;
  First: Boolean;
  S: string;
begin
  B := TVmBrowser.Create(Image);
  try
    S := '[';
    First := True;
    for I := 0 to B.VolumeCount - 1 do
    begin
      Info := B.VolumeInfo(I);
      FsName := '';
      LabelStr := '';
      try
        if B.OpenVolume(I) then
        begin
          FsName := B.CurrentFsName;
          LabelStr := B.CurrentVolumeLabel;
        end;
      except
        FsName := '';
        LabelStr := '';
      end;
      if not First then S := S + ',';
      First := False;
      S := S + '{"index":' + IntToStr(Info.Index) +
        ',"type":' + JsonStr(Info.TypeStr) +
        ',"size":' + IntToStr(Info.Size) +
        ',"fs":' + JsonStr(FsName) +
        ',"label":' + JsonStr(LabelStr) + '}';
    end;
    OutLn(S + ']');
  finally
    B.Free;
  end;
end;

function EntryJson(const E: TFsEntry): string;
var
  Mtime: Int64;
begin
  Mtime := Trunc((E.Modified - 25569.0) * 86400.0);
  Result := '{"name":' + JsonStr(E.Name) +
    ',"dir":' + LowerCase(BoolToStr(E.IsDir, True)) +
    ',"size":' + IntToStr(E.Size) +
    ',"mtime":' + IntToStr(Mtime) +
    ',"modified":' + JsonStr(InstantToIso(E.Modified)) + '}';
end;

procedure CmdStat(const Image: string; Vol: Integer; const Path: string);
var
  B: TVmBrowser;
  Ents: TFsEntries;
  I: Integer;
  P, Parent, Name: string;
  ParentIdx: Integer;
  E: TFsEntry;
  Found: Boolean;
begin
  B := TVmBrowser.Create(Image);
  try
    if not B.OpenVolume(Vol) then
      raise Exception.CreateFmt('卷 %d 的文件系统不支持或无法打开', [Vol]);
    P := NormalizePath(Path);
    if P = '\' then
    begin
      E.Name := '\';
      E.IsDir := True;
      E.Size := 0;
      E.Modified := 0;
      OutLn(EntryJson(E));
      Exit;
    end;
    ParentIdx := LastDelimiter('\', P);
    Parent := Copy(P, 1, ParentIdx - 1);
    if Parent = '' then Parent := '\';
    Name := Copy(P, ParentIdx + 1, MaxInt);
    Ents := B.ListDir(Parent);
    Found := False;
    for I := 0 to High(Ents) do
      if Ents[I].Name = Name then
      begin
        E := Ents[I];
        Found := True;
        Break;
      end;
    if not Found then
      for I := 0 to High(Ents) do
        if SameText(Ents[I].Name, Name) then
        begin
          E := Ents[I];
          Found := True;
          Break;
        end;
    if not Found then
      raise Exception.Create('路径不存在：' + P);
    OutLn(EntryJson(E));
  finally
    B.Free;
  end;
end;

procedure CmdLs(const Image: string; Vol: Integer; const Path: string);
var
  B: TVmBrowser;
  Ents: TFsEntries;
  I: Integer;
  First: Boolean;
  S: string;
  E: TFsEntry;
begin
  B := TVmBrowser.Create(Image);
  try
    if not B.OpenVolume(Vol) then
      raise Exception.CreateFmt('卷 %d 的文件系统不支持或无法打开', [Vol]);
    Ents := B.ListDir(Path);
    S := '[';
    First := True;
    for I := 0 to High(Ents) do
    begin
      E := Ents[I];
      if not First then S := S + ',';
      First := False;
      S := S + EntryJson(E);
    end;
    OutLn(S + ']');
  finally
    B.Free;
  end;
end;

procedure CmdCat(const Image: string; Vol: Integer; const Path: string; const OutFile: string);
var
  B: TVmBrowser;
  FS: TFileStream;
  Bytes: Int64;
  Mem: TMemoryStream;
  U: UTF8String;
begin
  B := TVmBrowser.Create(Image);
  try
    if not B.OpenVolume(Vol) then
      raise Exception.CreateFmt('卷 %d 的文件系统不支持或无法打开', [Vol]);
    if OutFile = '-' then
    begin
      Mem := TMemoryStream.Create;
      try
        Bytes := B.ReadFile(Path, Mem);
        if Bytes > 0 then
        begin
          SetLength(U, Bytes);
          Move(Mem.Memory^, U[1], Bytes);
          FileWrite(GetStdHandle(STD_OUTPUT_HANDLE), U[1], Length(U));
        end;
      finally
        Mem.Free;
      end;
    end
    else
    begin
      if not B.ExtractToFile(Path, OutFile, Bytes) then
        raise Exception.Create('提取失败');
    end;
  finally
    B.Free;
  end;
end;

function ParseVol(const S: string): Integer;
begin
  if not TryStrToInt(S, Result) then
    raise Exception.Create('卷编号无效：' + S);
end;

var
  Cmd, Image: string;
  Vol: Integer;
begin
  SetConsoleOutputCP(65001);
  try
    if ParamCount < 2 then
    begin
      OutLn('usage: ExtractVMFileCli volumes <image>');
      OutLn('       ExtractVMFileCli stat <image> <vol> <path>');
      OutLn('       ExtractVMFileCli ls <image> <vol> <path>');
      OutLn('       ExtractVMFileCli cat <image> <vol> <path> <out|->');
      ExitCode := 1;
      Exit;
    end;
    Cmd := LowerCase(ParamStr(1));
    Image := ParamStr(2);
    if Cmd = 'volumes' then
      CmdVolumes(Image)
    else if Cmd = 'stat' then
    begin
      if ParamCount < 4 then
      begin
        OutLn('stat 需要 <image> <vol> <path>');
        ExitCode := 1;
        Exit;
      end;
      Vol := ParseVol(ParamStr(3));
      CmdStat(Image, Vol, ParamStr(4));
    end
    else if Cmd = 'ls' then
    begin
      if ParamCount < 4 then
      begin
        OutLn('ls 需要 <image> <vol> <path>');
        ExitCode := 1;
        Exit;
      end;
      Vol := ParseVol(ParamStr(3));
      CmdLs(Image, Vol, ParamStr(4));
    end
    else if Cmd = 'cat' then
    begin
      if ParamCount < 5 then
      begin
        OutLn('cat 需要 <image> <vol> <path> <out>');
        ExitCode := 1;
        Exit;
      end;
      Vol := ParseVol(ParamStr(3));
      CmdCat(Image, Vol, ParamStr(4), ParamStr(5));
    end
    else
    begin
      OutLn('未知命令：' + Cmd);
      ExitCode := 1;
    end;
  except
    on E: Exception do
    begin
      OutLn('error: ' + E.Message);
      ExitCode := 2;
    end;
  end;
end.