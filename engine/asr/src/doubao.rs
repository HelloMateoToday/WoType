//! 豆包离线：在本进程里载入豆包输入法安卓版的识别库（libaudioeffect.so）和模型（model.flute），见 csrc/。
//! 只有 macOS arm64 能用；hardened runtime 下要 com.apple.security.cs.allow-unsigned-executable-memory（wotype-asr.entitlements）。

use anyhow::{bail, Result};
use std::path::Path;

#[cfg(doubao)]
mod ffi {
    use std::ffi::{c_char, c_int, c_uchar, c_void};
    extern "C" {
        pub fn wotype_doubao_init(libdir: *const c_char) -> c_int;
        pub fn wotype_doubao_open(model: *const c_char) -> *mut c_void;
        pub fn wotype_doubao_feed(s: *mut c_void, pcm: *const c_uchar, n: usize);
        pub fn wotype_doubao_finish(s: *mut c_void);
        pub fn wotype_doubao_text(s: *mut c_void) -> *mut c_char;
        pub fn wotype_doubao_close(s: *mut c_void);
    }
    extern "C" {
        pub fn free(p: *mut c_void);
    }
}

/// 一次识别。
pub struct Session {
    #[cfg(doubao)]
    raw: *mut std::ffi::c_void,
}

impl Session {
    /// 载入 dir 下的三个 .so（进程里只载一次）和 model.flute，开一次识别。
    #[cfg(doubao)]
    pub fn open(dir: &Path) -> Result<Session> {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let libdir = CString::new(dir.as_os_str().as_bytes())?;
        if unsafe { ffi::wotype_doubao_init(libdir.as_ptr()) } != 0 {
            bail!("豆包离线的识别库载入失败");
        }
        let model = CString::new(dir.join("model.flute").as_os_str().as_bytes())?;
        let raw = unsafe { ffi::wotype_doubao_open(model.as_ptr()) };
        if raw.is_null() {
            bail!("豆包离线的模型载入失败");
        }
        Ok(Session { raw })
    }

    #[cfg(not(doubao))]
    pub fn open(_dir: &Path) -> Result<Session> {
        bail!("豆包离线只支持 Apple 芯片的 Mac")
    }

    /// 喂 16 kHz 单声道 16 位小端 PCM。
    pub fn feed(&mut self, pcm: &[i16]) {
        #[cfg(doubao)]
        unsafe {
            ffi::wotype_doubao_feed(self.raw, pcm.as_ptr() as *const u8, pcm.len() * 2)
        }
        #[cfg(not(doubao))]
        let _ = pcm;
    }

    /// 现在的文字。
    pub fn text(&self) -> String {
        #[cfg(doubao)]
        unsafe {
            let p = ffi::wotype_doubao_text(self.raw);
            if p.is_null() {
                return String::new();
            }
            let s = std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned();
            ffi::free(p as *mut _);
            s
        }
        #[cfg(not(doubao))]
        String::new()
    }

    /// 收尾，返回最终文字。
    pub fn finish(self) -> String {
        #[cfg(doubao)]
        unsafe {
            ffi::wotype_doubao_finish(self.raw)
        }
        self.text()
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        #[cfg(doubao)]
        unsafe {
            ffi::wotype_doubao_close(self.raw)
        }
    }
}
