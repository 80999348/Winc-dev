//! 虚拟机磁盘镜像：把本机的镜像文件（VMDK / VHD / VHDX / QCOW2 / VDI / raw / ISO）当作一台
//! 只读的远端主机，经内嵌的 `ExtractVMFileCli.exe`（Delphi 解析引擎）读取卷内文件。
//!
//! 连接目标写成 `vm=<卷号>:<base64url(镜像路径)>`。连接在进程内建立：一对管道连接
//! [`Connection::over`] 和本模块的协议服务线程，因此文件系统层无需区分它与 SSH / WSL 连接。

use std::collections::HashMap;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;

use super::Connection;
use super::wire::{self, Frame, Reader, Writer, kind};
use crate::Target;
use crate::fs::{Kind, Metadata, Stamp};

/// 内嵌的命令行解析器（Win32 PE），首次使用时释放到临时目录。
const CLI_BYTES: &[u8] = include_bytes!("../../resources/ExtractVMFileCli.exe");

/// 镜像与卷。
#[derive(Debug, Clone)]
pub(crate) struct VmSpec {
    pub image: PathBuf,
    pub volume: u32,
}

/// 解析 `vm=` 连接目标。
pub(crate) fn parse_target(target: &Target) -> Option<VmSpec> {
    let rest = target.as_str().strip_prefix("vm=")?;
    let (vol, encoded) = rest.split_once(':')?;
    let volume: u32 = vol.parse().ok()?;
    let bytes = decode_base64url(encoded)?;
    let image = String::from_utf8(bytes).ok()?;
    if image.is_empty() {
        return None;
    }
    Some(VmSpec {
        image: PathBuf::from(image),
        volume,
    })
}

impl Target {
    /// 创建指向镜像 `image` 第 `volume` 个卷的连接目标。
    pub fn vm(image: &Path, volume: u32) -> Option<Self> {
        let encoded = encode_base64url(image.to_string_lossy().as_bytes());
        Self::new(&format!("vm={volume}:{encoded}"))
    }

    /// 是否为虚拟机镜像目标。
    pub fn is_vm(&self) -> bool {
        self.as_str().starts_with("vm=")
    }
}

/// 建立一个虚拟机镜像连接并登记。
pub(crate) fn connect(target: Target, spec: VmSpec) -> io::Result<std::sync::Arc<Connection>> {
    let (requests, client_write) = io::pipe()?;
    let (client_read, responses) = io::pipe()?;
    std::thread::Builder::new()
        .name("winc-vm-server".into())
        .spawn(move || {
            let _ = serve(spec, requests, responses);
        })?;
    let connection = Connection::over(ReadHalf(client_read), WriteHalf(client_write))?;
    let weak = super::register(target, connection);
    weak.upgrade()
        .ok_or_else(|| io::Error::other("vm connection dropped"))
}

#[derive(Debug)]
struct ReadHalf(io::PipeReader);
impl Read for ReadHalf {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf)
    }
}
#[derive(Debug)]
struct WriteHalf(io::PipeWriter);
impl Write for WriteHalf {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.write(buf)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

/// 镜像中的一个卷。
#[derive(Debug, Clone)]
pub struct VmVolume {
    /// 卷编号。
    pub index: u32,
    /// 分区类型描述。
    pub type_str: String,
    /// 卷大小（字节）。
    pub size: u64,
    /// 文件系统名；无法打开时为 `None`。
    pub fs: Option<String>,
    /// 卷标。
    pub label: String,
}

/// 列出镜像中的全部卷。
pub fn volumes(image: &Path) -> io::Result<Vec<VmVolume>> {
    let out = run_cli(&["volumes", &image.to_string_lossy()])?;
    let text = String::from_utf8_lossy(&out);
    let mut vols = Vec::new();
    for item in objects(&text) {
        let Some(index) = int_field(item, "index") else {
            continue;
        };
        let fs = str_field(item, "fs").filter(|s| !s.is_empty());
        vols.push(VmVolume {
            index: index.max(0) as u32,
            type_str: str_field(item, "type").unwrap_or_default(),
            size: int_field(item, "size").unwrap_or(0).max(0) as u64,
            fs,
            label: str_field(item, "label").unwrap_or_default(),
        });
    }
    Ok(vols)
}

// ---------------- 协议服务线程 ----------------

thread_local! {
    static SPEC: std::cell::RefCell<Option<VmSpec>> = const { std::cell::RefCell::new(None) };
}

fn serve(spec: VmSpec, input: impl Read, output: impl Write) -> io::Result<()> {
    SPEC.with(|slot| *slot.borrow_mut() = Some(spec));
    let mut input = std::io::BufReader::new(input);
    let mut output = std::io::BufWriter::new(output);
    let mut state = VmState::default();
    while let Some(frame) = wire::read_frame(&mut input)? {
        let id = frame.id;
        let answer = handle(&mut state, &frame);
        match answer {
            Ok(Answer::Data(data)) => write_reply(&mut output, id, Ok(data))?,
            Ok(Answer::Chunks(chunks, tail)) => {
                for part in chunks {
                    wire::write_frame(&mut output, kind::CHUNK, id, &part)?;
                }
                write_reply(&mut output, id, Ok(tail))?;
            }
            Err(error) => write_reply(&mut output, id, Err(error))?,
        }
        output.flush()?;
    }
    Ok(())
}

fn write_reply(
    output: &mut impl Write,
    id: u32,
    result: io::Result<Vec<u8>>,
) -> io::Result<()> {
    let (kind, payload) = match result {
        Ok(payload) if wire::fits_frame(&payload) => (kind::OK, payload),
        Ok(_) => (
            kind::ERROR,
            wire::encode_error(&io::Error::new(
                io::ErrorKind::InvalidInput,
                "reply too large",
            )),
        ),
        Err(error) => (kind::ERROR, wire::encode_error(&error)),
    };
    wire::write_frame(output, kind, id, &payload)
}

enum Answer {
    Data(Vec<u8>),
    Chunks(Vec<Vec<u8>>, Vec<u8>),
}

#[derive(Default)]
struct VmState {
    /// 已提取到本机临时文件的镜像内路径 -> 本地文件。
    cache: HashMap<String, PathBuf>,
    temps: Vec<PathBuf>,
    seed: u64,
}

impl Drop for VmState {
    fn drop(&mut self) {
        for path in self.temps.drain(..) {
            let _ = std::fs::remove_file(path);
        }
    }
}

impl VmState {
    fn extract(&mut self, key: &str) -> io::Result<PathBuf> {
        if let Some(local) = self.cache.get(key) {
            return Ok(local.clone());
        }
        let spec = current_spec();
        self.seed += 1;
        let temp = std::env::temp_dir().join(format!(
            "winc-vm-{}-{}.bin",
            std::process::id(),
            self.seed
        ));
        let image = spec.image.to_string_lossy().into_owned();
        let vol = spec.volume.to_string();
        run_cli(&["cat", &image, &vol, key, &temp.to_string_lossy()])?;
        self.temps.push(temp.clone());
        self.cache.insert(key.to_owned(), temp.clone());
        Ok(temp)
    }

    fn read_range(&mut self, path: &[u8], offset: u64, len: u32) -> io::Result<(Vec<u8>, bool)> {
        let len = len.min(wire::MAX_READ) as usize;
        let key = vm_path(path);
        let local = self.extract(&key)?;
        let mut file = std::fs::File::open(local)?;
        file.seek(SeekFrom::Start(offset))?;
        let mut buf = vec![0u8; len + 1];
        let mut got = 0;
        while got < buf.len() {
            let n = file.read(&mut buf[got..])?;
            if n == 0 {
                break;
            }
            got += n;
        }
        let end = got <= len;
        buf.truncate(got.min(len));
        Ok((buf, end))
    }
}

fn handle(state: &mut VmState, frame: &Frame) -> io::Result<Answer> {
    let mut input = Reader::new(&frame.payload);
    match frame.kind {
        kind::HELLO => {
            let version = input.u32()?;
            input.finish()?;
            if version != wire::VERSION {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    "protocol version mismatch",
                ));
            }
            Ok(Answer::Data(Writer::default().u32(wire::VERSION).finish()))
        }
        kind::PING => {
            input.finish()?;
            Ok(Answer::Data(Vec::new()))
        }
        kind::METADATA | kind::SYMLINK_METADATA => {
            let path = input.bytes()?.to_vec();
            input.finish()?;
            let meta = stat(&path)?;
            Ok(Answer::Data(
                wire::write_metadata(Writer::default(), &meta).finish(),
            ))
        }
        kind::OPEN => {
            let path = input.bytes()?.to_vec();
            let len = input.u32()?.min(wire::MAX_READ) as usize;
            input.finish()?;
            let meta = stat(&path)?;
            let mut data = Vec::new();
            if meta.is_file() {
                let (head, _) = state.read_range(&path, 0, len as u32)?;
                data = head;
            }
            Ok(Answer::Data(
                wire::write_metadata(Writer::default(), &meta)
                    .bytes(&path)
                    .bytes(&data)
                    .finish(),
            ))
        }
        kind::READ => {
            let path = input.bytes()?.to_vec();
            let offset = input.u64()?;
            let len = input.u32()?;
            input.finish()?;
            let (data, end) = state.read_range(&path, offset, len)?;
            Ok(Answer::Data(
                Writer::default()
                    .bytes(&data)
                    .u8(u8::from(end))
                    .finish(),
            ))
        }
        kind::READ_DIR => {
            let path = input.bytes()?.to_vec();
            input.finish()?;
            let entries = list(&path)?;
            let mut chunks = Vec::new();
            let mut items = Writer::default();
            let mut count = 0u32;
            let mut size = 0usize;
            for (name, entry_kind) in entries {
                let name = name.as_bytes();
                items = items.u8(wire::kind_byte(entry_kind)).bytes(name);
                count += 1;
                size += name.len() + 5;
                if size >= 64 << 10 {
                    let mut payload = Writer::default().u32(count).finish();
                    payload.extend_from_slice(&items.finish());
                    chunks.push(payload);
                    items = Writer::default();
                    count = 0;
                    size = 0;
                }
            }
            if count > 0 {
                let mut payload = Writer::default().u32(count).finish();
                payload.extend_from_slice(&items.finish());
                chunks.push(payload);
            }
            Ok(Answer::Chunks(chunks, Vec::new()))
        }
        kind::BATCH => {
            let mut out = Writer::default();
            let mut size = 0usize;
            for _ in 0..input.u32()? {
                let entry_kind = input.u8()?;
                let payload = input.bytes()?.to_vec();
                let result = match entry_kind {
                    kind::METADATA | kind::SYMLINK_METADATA => {
                        let mut sub = Reader::new(&payload);
                        let path = sub.bytes()?.to_vec();
                        sub.finish()?;
                        stat(&path).and_then(|meta| {
                            Ok(wire::write_metadata(Writer::default(), &meta).finish())
                        })
                    }
                    kind::READ => {
                        let mut sub = Reader::new(&payload);
                        let path = sub.bytes()?.to_vec();
                        let offset = sub.u64()?;
                        let len = sub.u32()?;
                        sub.finish()?;
                        state.read_range(&path, offset, len).and_then(|(data, end)| {
                            Ok(Writer::default()
                                .bytes(&data)
                                .u8(u8::from(end))
                                .finish())
                        })
                    }
                    _ => Err(io::Error::new(
                        io::ErrorKind::Unsupported,
                        "request cannot be batched on a vm image",
                    )),
                };
                let (ok, body) = match result {
                    Ok(body) => (true, body),
                    Err(error) => (false, wire::encode_error(&error)),
                };
                size += 1 + 4 + body.len();
                if size > wire::MAX_READ as usize {
                    return Err(io::Error::other("batch too large"));
                }
                out = out.u8(u8::from(ok)).bytes(&body);
            }
            input.finish()?;
            Ok(Answer::Data(out.finish()))
        }
        _ => Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "虚拟机磁盘镜像是只读的",
        )),
    }
}

fn current_spec() -> VmSpec {
    SPEC.with(|spec| spec.borrow().clone().expect("vm spec"))
}

fn stat(path: &[u8]) -> io::Result<Metadata> {
    let spec = current_spec();
    let key = vm_path(path);
    let image = spec.image.to_string_lossy().into_owned();
    let vol = spec.volume.to_string();
    let out = run_cli(&["stat", &image, &vol, &key])?;
    let text = String::from_utf8_lossy(&out);
    entry_metadata(&text)
}

fn list(path: &[u8]) -> io::Result<Vec<(String, Kind)>> {
    let spec = current_spec();
    let key = vm_path(path);
    let image = spec.image.to_string_lossy().into_owned();
    let vol = spec.volume.to_string();
    let out = run_cli(&["ls", &image, &vol, &key])?;
    let text = String::from_utf8_lossy(&out);
    let mut entries = Vec::new();
    for item in objects(&text) {
        let Some(name) = str_field(item, "name") else {
            continue;
        };
        if name.is_empty() || name.contains('/') || name == "." || name == ".." {
            continue;
        }
        let entry_kind = if bool_field(item, "dir") {
            Kind::Dir
        } else {
            Kind::File
        };
        entries.push((name, entry_kind));
    }
    Ok(entries)
}

fn entry_metadata(obj: &str) -> io::Result<Metadata> {
    let is_dir = bool_field(obj, "dir");
    let size = int_field(obj, "size").unwrap_or(0).max(0) as u64;
    let mtime = int_field(obj, "mtime").unwrap_or(0);
    Ok(Metadata {
        kind: if is_dir { Kind::Dir } else { Kind::File },
        len: if is_dir { 0 } else { size },
        modified: (mtime > 0).then_some(Stamp {
            secs: mtime,
            nanos: 0,
        }),
        readonly: true,
        unix: None,
    })
}

/// 把协议中的路径（以 `/` 分隔）改成 CLI 使用的路径形式（反斜杠，根为 `\`）。
fn vm_path(path: &[u8]) -> String {
    let text = String::from_utf8_lossy(path);
    let trimmed = text.trim_matches('/');
    if trimmed.is_empty() {
        "\\".to_owned()
    } else {
        format!("\\{}", trimmed.replace('/', "\\"))
    }
}

// ---------------- CLI 调用 ----------------

fn run_cli(args: &[&str]) -> io::Result<Vec<u8>> {
    let cli = cli_path()?;
    let mut command = Command::new(&cli);
    command.args(args).stdin(std::process::Stdio::null());
    // 界面进程没有自己的控制台：不给子进程隐藏创建标志时，每调用一次 CLI 都会闪出一个命令行窗口。
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    let output = command.output()?;
    if output.status.success() {
        return Ok(output.stdout);
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let message = text
        .split('\n')
        .find_map(|line| line.strip_prefix("error: "))
        .unwrap_or("无法读取虚拟机磁盘镜像")
        .trim()
        .to_owned();
    let kind = if message.contains("不存在") {
        io::ErrorKind::NotFound
    } else {
        io::ErrorKind::InvalidData
    };
    Err(io::Error::new(kind, message))
}

fn cli_path() -> io::Result<PathBuf> {
    if let Some(path) = std::env::var_os("WINC_VM_CLI") {
        return Ok(PathBuf::from(path));
    }
    static PATH: OnceLock<io::Result<PathBuf>> = OnceLock::new();
    let result = PATH.get_or_init(|| {
        let dir = std::env::temp_dir().join("winc-vm-cli");
        std::fs::create_dir_all(&dir)?;
        let path = dir.join(format!("ExtractVMFileCli-{}.exe", CLI_BYTES.len()));
        let needs_write = match std::fs::metadata(&path) {
            Ok(meta) => meta.len() != CLI_BYTES.len() as u64,
            Err(_) => true,
        };
        if needs_write {
            let tmp = dir.join(format!(
                "ExtractVMFileCli-{}-{}.tmp",
                std::process::id(),
                CLI_BYTES.len()
            ));
            std::fs::write(&tmp, CLI_BYTES)?;
            if std::fs::rename(&tmp, &path).is_err() && std::fs::metadata(&path).is_err() {
                let _ = std::fs::remove_file(&tmp);
                return Err(io::Error::other("cannot unpack vm cli"));
            }
        }
        Ok(path)
    });
    match result {
        Ok(path) => Ok(path.clone()),
        Err(error) => Err(io::Error::new(error.kind(), error.to_string())),
    }
}

// ---------------- 简单 JSON 解析（仅用于本 CLI 的固定输出） ----------------

fn objects(text: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'{' {
            let start = i;
            let mut depth = 0i32;
            let mut in_str = false;
            let mut escape = false;
            while i < bytes.len() {
                let b = bytes[i];
                if in_str {
                    if escape {
                        escape = false;
                    } else if b == b'\\' {
                        escape = true;
                    } else if b == b'"' {
                        in_str = false;
                    }
                } else {
                    match b {
                        b'"' => in_str = true,
                        b'{' => depth += 1,
                        b'}' => {
                            depth -= 1;
                            if depth == 0 {
                                out.push(&text[start..=i]);
                                break;
                            }
                        }
                        _ => {}
                    }
                }
                i += 1;
            }
        }
        i += 1;
    }
    out
}

fn field_raw<'a>(obj: &'a str, key: &str) -> Option<&'a str> {
    let pattern = format!("\"{key}\":");
    let start = obj.find(&pattern)? + pattern.len();
    Some(obj[start..].trim_start())
}

fn str_field(obj: &str, key: &str) -> Option<String> {
    let raw = field_raw(obj, key)?;
    let mut chars = raw.strip_prefix('"')?.chars();
    let mut out = String::new();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                '/' => out.push('/'),
                'b' => out.push('\u{8}'),
                'f' => out.push('\u{c}'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                'u' => {
                    let mut hex = String::new();
                    for _ in 0..4 {
                        hex.push(chars.next()?);
                    }
                    let code = u32::from_str_radix(&hex, 16).ok()?;
                    out.push(char::from_u32(code)?);
                }
                other => out.push(other),
            },
            c => out.push(c),
        }
    }
    None
}

fn int_field(obj: &str, key: &str) -> Option<i64> {
    let raw = field_raw(obj, key)?;
    let end = raw
        .find(|c: char| !matches!(c, '-' | '0'..='9'))
        .unwrap_or(raw.len());
    raw[..end].parse().ok()
}

fn bool_field(obj: &str, key: &str) -> bool {
    field_raw(obj, key).is_some_and(|raw| {
        raw.get(..4)
            .is_some_and(|head| head.eq_ignore_ascii_case("true"))
    })
}

// ---------------- base64url ----------------

const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

fn encode_base64url(bytes: &[u8]) -> String {
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        out.push(B64[((n >> 18) & 63) as usize] as char);
        out.push(B64[((n >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(B64[((n >> 6) & 63) as usize] as char);
        }
        if chunk.len() > 2 {
            out.push(B64[(n & 63) as usize] as char);
        }
    }
    out
}

fn decode_base64url(text: &str) -> Option<Vec<u8>> {
    let value = |c: u8| -> Option<u32> {
        match c {
            b'A'..=b'Z' => Some(u32::from(c - b'A')),
            b'a'..=b'z' => Some(u32::from(c - b'a') + 26),
            b'0'..=b'9' => Some(u32::from(c - b'0') + 52),
            b'-' => Some(62),
            b'_' => Some(63),
            _ => None,
        }
    };
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        let a = value(bytes[i])?;
        let Some(&second) = bytes.get(i + 1) else {
            return None;
        };
        let b = value(second)?;
        let c = match bytes.get(i + 2) {
            Some(&byte) => Some(value(byte)?),
            None => None,
        };
        let d = match bytes.get(i + 3) {
            Some(&byte) => Some(value(byte)?),
            None => None,
        };
        let n = (a << 18) | (b << 12) | (c.unwrap_or(0) << 6) | d.unwrap_or(0);
        out.push(((n >> 16) & 0xff) as u8);
        if c.is_some() {
            out.push(((n >> 8) & 0xff) as u8);
        }
        if d.is_some() {
            out.push((n & 0xff) as u8);
        }
        if c.is_none() || d.is_none() {
            break;
        }
        i += 4;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_roundtrip() {
        for text in ["", "a", "ab", "abc", "D:\\OS\\x.vmdk", "镜像.vmdk"] {
            let encoded = encode_base64url(text.as_bytes());
            assert_eq!(decode_base64url(&encoded).unwrap(), text.as_bytes());
        }
    }

    #[test]
    fn vm_target_roundtrip() {
        let target = Target::vm(Path::new(r"D:\OS\Metasploitable.vmdk"), 2).unwrap();
        assert!(target.is_vm());
        assert!(!target.is_ssh());
        let spec = parse_target(&target).unwrap();
        assert_eq!(spec.volume, 2);
        assert_eq!(spec.image, PathBuf::from(r"D:\OS\Metasploitable.vmdk"));
    }

    #[test]
    fn reads_metasploitable_if_present() {
        let image = Path::new(r"D:\OS\Metasploitable2-Linux\Metasploitable.vmdk");
        if !image.exists() {
            return;
        }
        let target = crate::remote::connect_vm(image, 2).unwrap();
        let root = crate::virtual_path(&target, b"/");
        let entries: Vec<(String, Kind)> = crate::fs::read_dir(&root)
            .unwrap()
            .flatten()
            .map(|e| (e.name.to_string_lossy().into_owned(), e.kind))
            .collect();
        let etc_kind = entries
            .iter()
            .find(|(name, _)| name == "etc")
            .map(|(_, kind)| *kind);
        assert_eq!(etc_kind, Some(Kind::Dir), "{entries:?}");
        let etc = crate::path::join(&root, "etc");
        assert!(crate::fs::metadata(&etc).unwrap().is_dir());
        let hostname = crate::path::join(&etc, "hostname");
        let meta = crate::fs::metadata(&hostname).unwrap();
        assert!(meta.is_file());
        assert_eq!(meta.len, 15);
        let text = crate::fs::read_to_string(&hostname).unwrap();
        assert_eq!(text.trim(), "metasploitable");
        let (head, end) = crate::fs::read_range(&hostname, 0, 5).unwrap();
        assert_eq!(&head, b"metas");
        assert!(!end);
        let write = crate::fs::write(&hostname, b"x");
        assert_eq!(write.unwrap_err().kind(), io::ErrorKind::PermissionDenied);
    }

    #[test]
    fn parses_cli_json() {
        let text = concat!(
            r#"[{"name":"a\"b","dir":false,"size":15,"mtime":1272510369},"#,
            r#"{"name":"etc","dir":true,"size":0,"mtime":1797936910}]"#
        );
        let items = objects(text);
        assert_eq!(items.len(), 2);
        assert_eq!(str_field(items[0], "name").unwrap(), "a\"b");
        assert!(!bool_field(items[0], "dir"));
        assert_eq!(int_field(items[0], "size"), Some(15));
        assert!(bool_field(items[1], "dir"));
    }
}
