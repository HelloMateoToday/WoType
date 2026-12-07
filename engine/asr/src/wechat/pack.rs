// 来自 VoiceKey（https://github.com/J3n5en/voicekey，Apache-2.0）crates/wtlocal/src/pack.rs@65bb5cf，WoType 的改动：模块路径；出错时说清是「不是语音包」还是「模型格式不认识」（导入时据此提示）。
//! 官方离线语音包（微信输入法资源 CDN）：外层签名 zip 内嵌 ime_asr_decoder_model.zip
use super::model::Model;
use anyhow::{bail, Context, Result};
use std::fs::{self, File};
use std::io;
use std::path::Path;
use zip::ZipArchive;

#[allow(dead_code)] // 记录用：官方地址、大小、MD5（WoType 里导入时核对的在 OfflineASR.swift）
pub const URL: &str = "https://download.z.weixin.qq.com/publish_words/v1/ime_asr_decoder_model/20260710220526250_ime_asr_decoder_model.apk";
#[allow(dead_code)]
pub const SIZE: u64 = 102_920_639;
#[allow(dead_code)]
pub const MD5: &str = "28386481eb94ff73b28ee3949c0cf690";
const FILES: [&str; 1] = ["dict.decoder.utf8.txt"];

/// 解出模型、词表到 dir：先写同级临时目录并试加载，成功后整体改名
pub fn unpack(pack: &Path, dir: &Path) -> Result<()> {
    let tmp = dir.with_extension("tmp");
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp)?;
    let inner = tmp.join("inner.zip");
    let mut outer = ZipArchive::new(File::open(pack)?).context("不是微信的离线语音包")?;
    let mut entry = outer.by_name("ime_asr_decoder_model.zip").context("不是微信的离线语音包")?;
    io::copy(&mut entry, &mut File::create(&inner)?)?;
    drop(entry);
    let mut z = ZipArchive::new(File::open(&inner)?)?;
    for i in 0..z.len() {
        let mut e = z.by_index(i)?;
        let Some(name) = e.enclosed_name().and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned())) else { continue };
        if e.is_file() && (name.ends_with(".xnet") || FILES.contains(&name.as_str())) {
            io::copy(&mut e, &mut File::create(tmp.join(&name))?)?;
        }
    }
    drop(z);
    fs::remove_file(&inner)?;
    if !FILES.iter().all(|f| tmp.join(f).is_file()) {
        bail!("语音包内容不完整");
    }
    drop(Model::load(&tmp).context("模型格式不认识")?);
    let _ = fs::remove_dir_all(dir);
    fs::rename(&tmp, dir)?;
    Ok(())
}
