//! 目录对比的核心：遍历两个目录，按相对路径分类文件，给出每个文件的对比状态。
//!
//! 只做分类和（可选的）逐文件差异，不做界面；界面层据此列出目录差异并打开某个文件的并排对比。
//!
//! 分类规则：只出现在左目录的为 [`FileStatus::LeftOnly`]，只出现在右目录的为
//! [`FileStatus::RightOnly`]，两侧都有的比较内容（大小不同或字节不同）为 [`FileStatus::Different`]，
//! 否则为 [`FileStatus::Same`]。子目录本身不列出，只列文件（按相对路径）。

use std::io;
use std::path::{Path, PathBuf};

/// 一个文件的对比状态。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileStatus {
    /// 两侧相同。
    Same,
    /// 只在左侧目录。
    LeftOnly,
    /// 只在右侧目录。
    RightOnly,
    /// 两侧都有但内容不同。
    Different,
}

/// 目录对比中的一个文件。
#[derive(Debug, Clone)]
pub struct DirEntry {
    /// 相对路径（相对于任一目录的根）。
    pub rel: PathBuf,
    /// 对比状态。
    pub status: FileStatus,
}

/// 遍历 `left` 和 `right` 两个目录，返回按相对路径排序的 [`DirEntry`] 列表（不含两侧都相同的
/// 目录条目——它们由调用方按需跳过；此处仍返回 [`FileStatus::Same`]，便于界面显示）。
///
/// 跳过隐藏文件（以 `.` 开头）、`node_modules`、`target`、`.git` 目录，避免噪音；忽略规则
/// （`.gitignore` 等）的完整支持留作后续。
///
/// # Errors
///
/// 无法读取 `left` 或 `right`（不存在、没有权限）时返回 `std::io::Error`。
pub fn compare_directories(left: &Path, right: &Path) -> io::Result<Vec<DirEntry>> {
    let left = list(left)?;
    let right = list(right)?;
    let mut rels: Vec<PathBuf> = left.keys().chain(right.keys()).cloned().collect();
    rels.sort();
    rels.dedup();

    let mut out = Vec::with_capacity(rels.len());
    for rel in rels {
        let status = match (left.get(&rel), right.get(&rel)) {
            (None, None) => continue,
            (Some(_), None) => FileStatus::LeftOnly,
            (None, Some(_)) => FileStatus::RightOnly,
            (Some(l), Some(r)) => {
                if files_differ(l, r)? {
                    FileStatus::Different
                } else {
                    FileStatus::Same
                }
            }
        };
        out.push(DirEntry { rel, status });
    }
    Ok(out)
}

/// 列出一个目录下的所有文件（相对路径 → 绝对路径），递归；跳过隐藏项和常见的构建目录。
fn list(root: &Path) -> io::Result<std::collections::BTreeMap<PathBuf, PathBuf>> {
    let mut out = std::collections::BTreeMap::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let mut entries = std::fs::read_dir(&dir)?;
        while let Some(entry) = entries.next() {
            let entry = entry?;
            let path = entry.path();
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if name.starts_with('.') || matches!(name.as_ref(), "node_modules" | "target") {
                continue;
            }
            let file_type = entry.file_type()?;
            if file_type.is_dir() {
                stack.push(path);
            } else if file_type.is_file() {
                if let Ok(rel) = path.strip_prefix(root) {
                    out.insert(rel.to_path_buf(), path);
                }
            }
        }
    }
    Ok(out)
}

/// 两侧的文件是否不同：大小不同时直接判断，否则比较内容。
fn files_differ(left: &Path, right: &Path) -> io::Result<bool> {
    let (lm, rm) = (std::fs::metadata(left)?, std::fs::metadata(right)?);
    if lm.len() != rm.len() {
        return Ok(true);
    }
    let lb = std::fs::read(left)?;
    let rb = std::fs::read(right)?;
    Ok(lb != rb)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("winc-dircmp-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn classifies_files() {
        let (left, right) = (dir("l"), dir("r"));
        fs::write(left.join("same.txt"), "hello").unwrap();
        fs::write(right.join("same.txt"), "hello").unwrap();
        fs::write(left.join("only-left.txt"), "L").unwrap();
        fs::write(right.join("only-right.txt"), "R").unwrap();
        fs::write(left.join("diff.txt"), "a").unwrap();
        fs::write(right.join("diff.txt"), "b").unwrap();
        fs::create_dir_all(left.join("sub")).unwrap();
        fs::write(left.join("sub/deep.txt"), "x").unwrap();
        fs::create_dir_all(right.join("sub")).unwrap();
        fs::write(right.join("sub/deep.txt"), "x").unwrap();
        // 隐藏文件被跳过。
        fs::write(left.join(".hidden"), "h").unwrap();

        let entries = compare_directories(&left, &right).unwrap();
        let get = |rel: &str| {
            entries
                .iter()
                .find(|e| e.rel.to_string_lossy().replace('\\', "/") == rel)
                .map(|e| e.status)
                .unwrap()
        };
        assert_eq!(get("same.txt"), FileStatus::Same);
        assert_eq!(get("only-left.txt"), FileStatus::LeftOnly);
        assert_eq!(get("only-right.txt"), FileStatus::RightOnly);
        assert_eq!(get("diff.txt"), FileStatus::Different);
        assert_eq!(get("sub/deep.txt"), FileStatus::Same);
        assert!(!entries.iter().any(|e| e.rel.to_string_lossy() == ".hidden"));

        let _ = fs::remove_dir_all(&left);
        let _ = fs::remove_dir_all(&right);
    }

    #[test]
    fn skips_build_dirs() {
        let (left, right) = (dir("bl"), dir("br"));
        fs::create_dir_all(left.join("target")).unwrap();
        fs::write(left.join("target/out.txt"), "x").unwrap();
        fs::write(right.join("real.txt"), "x").unwrap();
        let entries = compare_directories(&left, &right).unwrap();
        assert!(entries.iter().all(|e| e.rel.to_string_lossy() != "target/out.txt"));
        let _ = fs::remove_dir_all(&left);
        let _ = fs::remove_dir_all(&right);
    }
}
