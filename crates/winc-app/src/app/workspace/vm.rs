//! 虚拟机磁盘镜像：选择镜像、选择卷，再以只读远端目录的方式打开浏览。

use super::*;
use crate::app::workspace::picker::PickerMode;
use winc_i18n::t;
use winc_backend::remote::VmVolume;

/// 卷选择面板的内容。
pub(crate) struct VmVolumes {
    pub image: PathBuf,
    pub volumes: Vec<VmVolume>,
    /// 各行显示的文本，与 `volumes` 一一对应。
    pub labels: Vec<String>,
}

fn size_text(bytes: u64) -> String {
    let n = bytes as f64;
    if bytes < 1024 {
        format!("{bytes}B")
    } else if bytes < 1024 * 1024 {
        format!("{:.2}KB", n / 1024.0)
    } else if bytes < 1024 * 1024 * 1024 {
        format!("{:.2}MB", n / 1024.0 / 1024.0)
    } else {
        format!("{:.2}GB", n / 1024.0 / 1024.0 / 1024.0)
    }
}

fn volume_label(v: &VmVolume) -> String {
    let fs = v.fs.as_deref().unwrap_or("");
    let head = if fs.is_empty() {
        format!("卷 {}", v.index)
    } else {
        format!("卷 {}  {}", v.index, fs)
    };
    let kind = if v.type_str.is_empty() {
        String::new()
    } else {
        format!("  [{}]", v.type_str)
    };
    format!("{head}{kind}  {}", size_text(v.size))
}

impl App {
    /// 命令「打开虚拟机磁盘镜像」：先选择镜像文件。
    pub(in crate::app) fn open_vm_image(&mut self) {
        self.pick(crate::app::Pick::VmImage);
    }

    /// 选好了镜像文件：列出卷；只有一个可读卷时直接打开，否则在面板中列出供选择。
    pub(in crate::app) fn vm_image_picked(&mut self, image: PathBuf) {
        match winc_backend::remote::vm_volumes(&image) {
            Ok(vols) => {
                if !self.present_vm_volumes(image, vols, false) {
                    self.notify(
                        crate::app::NoticeKind::Warning,
                        t!("workspace-vm-no-volume"),
                    );
                }
            }
            Err(error) => {
                self.notify(
                    crate::app::NoticeKind::Error,
                    t!("workspace-vm-open-failed", error = error.to_string()),
                );
            }
        }
    }

    /// 普通「打开文件」时自动识别虚拟机磁盘镜像：扩展名符合且能解析出可用卷时，按镜像
    /// 打开卷面板或直接进入卷，返回真；其他文件返回假，由调用方按普通文件打开。
    pub(in crate::app) fn try_open_vm_image(&mut self, path: &Path) -> bool {
        if winc_backend::is_remote(path) {
            return false;
        }
        let Some(ext) = path
            .extension()
            .and_then(|ext| ext.to_str())
            .map(str::to_ascii_lowercase)
        else {
            return false;
        };
        if !matches!(
            ext.as_str(),
            "vmdk" | "vhd" | "vhdx" | "qcow2" | "vdi" | "iso" | "img" | "raw"
        ) {
            return false;
        }
        if !path.is_file() {
            return false;
        }
        let Ok(vols) = winc_backend::remote::vm_volumes(path) else {
            return false;
        };
        if !vols.iter().any(|v| v.fs.is_some()) {
            return false;
        }
        self.present_vm_volumes(path.to_path_buf(), vols, true)
    }

    /// 显示卷：只有一个可读卷时直接打开，多个时打开卷选择面板；`quiet` 为真时没有可用卷
    /// 不提示（自动识别失败后仍按普通文件打开）。返回是否打开了卷或面板。
    fn present_vm_volumes(
        &mut self,
        image: PathBuf,
        vols: Vec<VmVolume>,
        quiet: bool,
    ) -> bool {
        let usable: Vec<VmVolume> = vols.into_iter().filter(|v| v.fs.is_some()).collect();
        match usable.as_slice() {
            [] => {
                if !quiet {
                    self.notify(
                        crate::app::NoticeKind::Warning,
                        t!("workspace-vm-no-volume"),
                    );
                }
                false
            }
            [only] => {
                let volume = only.index;
                self.open_vm_volume(&image, volume);
                true
            }
            _ => {
                let labels = usable.iter().map(volume_label).collect();
                self.open_name_list(|picker| {
                    picker.mode = PickerMode::VmVolumes(VmVolumes {
                        image,
                        volumes: usable,
                        labels,
                    });
                });
                true
            }
        }
    }

    /// 打开镜像 `image` 的第 `volume` 个卷：建立只读连接后按虚拟目录打开。
    pub(in crate::app) fn open_vm_volumes_accept(&mut self, image: PathBuf, volume: u32) {
        self.close_picker();
        self.open_vm_volume(&image, volume);
    }

    fn open_vm_volume(&mut self, image: &Path, volume: u32) {
        match winc_backend::remote::connect_vm(image, volume) {
            Ok(target) => {
                let root = winc_backend::virtual_path(&target, b"/");
                self.open_folder(&root);
            }
            Err(error) => {
                self.notify(
                    crate::app::NoticeKind::Error,
                    t!("workspace-vm-open-failed", error = error.to_string()),
                );
            }
        }
    }

    /// 卷面板第 `row` 行命中查询的下标。
    pub(crate) fn vm_matched(&self, row: usize) -> Vec<usize> {
        use crate::app::input::palette::{matched, needle};
        let needle = needle(self.overlays.picker.input.text());
        let PickerMode::VmVolumes(list) = &self.overlays.picker.mode else {
            return Vec::new();
        };
        (self.overlays.picker.hits.get(row))
            .and_then(|&i| list.labels.get(i))
            .map_or_else(Vec::new, |label| matched(&needle, label))
    }

    /// 确认卷面板中的选中项。
    pub(crate) fn vm_picker_accept(&mut self) {
        let hit = self.overlays.picker.hits.get(self.overlays.picker.selected);
        let PickerMode::VmVolumes(list) = &self.overlays.picker.mode else {
            return;
        };
        let Some(volume) = hit.and_then(|&i| list.volumes.get(i)).map(|v| v.index) else {
            return;
        };
        let image = list.image.clone();
        self.open_vm_volumes_accept(image, volume);
    }
}
