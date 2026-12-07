//! 微信离线：直接读微信输入法官方离线语音包里的模型（.xnet），纯 Rust int8 推理。
//! 推理代码来自 VoiceKey 的 crates/wtlocal（Apache-2.0），这里只加了给 wotype-asr 用的一层。

mod fbank;
mod kernels;
mod model;
pub mod pack;
mod stream;
mod xnet;

pub use model::Model;
pub use stream::Stream;

use anyhow::Result;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

static CACHE: Mutex<Option<(PathBuf, Arc<Model>)>> = Mutex::new(None);

/// 载入模型目录（xnet 是内存映射的，载过一次就留着，同一目录不重载）。
pub fn load(dir: &Path) -> Result<Arc<Model>> {
    let mut cache = CACHE.lock().unwrap();
    if let Some((d, m)) = cache.as_ref() {
        if d == dir {
            return Ok(m.clone());
        }
    }
    let m = Arc::new(Model::load(dir)?);
    *cache = Some((dir.to_path_buf(), m.clone()));
    Ok(m)
}
