//! wotype-asr：WoType 的离线语音识别小程序，放在 App 包的 Contents/MacOS/ 里。
//! 两个引擎：微信离线（src/wechat/）、豆包离线（src/doubao.rs + csrc/），模型都由用户导入，不随 App 带。
//!
//! 和 WoType 之间一行一条 JSON（stdin 进、stdout 出），每条带 id（这次识别的编号），回的也带：
//!   {"op":"begin","id":1,"engine":"wechat","dir":"…"}   → {"type":"ready","id":1} | {"type":"error","id":1,"message":"…"}
//!   {"op":"audio","id":1,"pcm":"<base64，16 kHz 单声道 16 位小端>"}  → 草稿变了时 {"type":"partial","id":1,"text":"…"}
//!   {"op":"end","id":1}                                  → {"type":"final","id":1,"text":"…"}
//!   {"op":"cancel","id":1}
//!   {"op":"load","id":0,"engine":"…","dir":"…"}          → {"type":"loaded","id":0} | error（预热、导入后验证）
//! 一次只有一个识别；闲置 5 分钟、或者 stdin 关了（WoType 退出）就退出，模型占的内存一起还给系统。
//!
//! 命令行（开发和导入用）：
//!   wotype-asr import-wechat <语音包.apk> <模型目录>    解出微信语音包里的模型，试载一次
//!   wotype-asr check <wechat|doubao> <模型目录>         只载入一次，验证文件能用（导入豆包时用）
//!   wotype-asr transcribe <wechat|doubao> <模型目录> <a.wav>  识别一个 16 kHz 单声道 WAV

mod doubao;
mod wechat;

use anyhow::{bail, Context, Result};
use base64::Engine as _;
use serde::Deserialize;
use serde_json::json;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

const IDLE: Duration = Duration::from_secs(300);
/// 微信：草稿最少隔多少特征帧（10 ms 一帧）算一次；另外间隔不少于上次计算耗时的 3 倍，慢机器上自动降频
const PARTIAL_EVERY: usize = 30;

#[derive(Deserialize)]
struct Request {
    op: String,
    #[serde(default)]
    id: u64,
    #[serde(default)]
    engine: String,
    #[serde(default)]
    dir: String,
    #[serde(default)]
    pcm: String,
    /// 二进制音频帧直接解码后的 PCM（跳过 JSON / Base64）
    #[serde(skip)]
    pcm_raw: Option<Vec<i16>>,
}

enum Session {
    WeChat { stream: wechat::Stream, done: Instant, cost: Duration, last: String },
    Doubao { session: doubao::Session, last: String },
}

impl Session {
    fn open(engine: &str, dir: &Path) -> Result<Session> {
        match engine {
            "wechat" => Ok(Session::WeChat {
                stream: wechat::Stream::new(wechat::load(dir)?),
                done: Instant::now(),
                cost: Duration::ZERO,
                last: String::new(),
            }),
            "doubao" => Ok(Session::Doubao { session: doubao::Session::open(dir)?, last: String::new() }),
            _ => bail!("不认识的引擎 {engine}"),
        }
    }

    fn push(&mut self, pcm: &[i16]) {
        match self {
            Session::WeChat { stream, .. } => stream.push(pcm),
            Session::Doubao { session, .. } => session.feed(pcm),
        }
    }

    /// 新的草稿（和上次一样就是 None）。
    fn partial(&mut self) -> Option<String> {
        let (text, last) = match self {
            Session::WeChat { stream, done, cost, last } => {
                if stream.fresh() < PARTIAL_EVERY || done.elapsed() < *cost * 3 {
                    return None;
                }
                let t0 = Instant::now();
                let text = stream.partial();
                (*done, *cost) = (Instant::now(), t0.elapsed());
                (text, last)
            }
            Session::Doubao { session, last } => (session.text(), last),
        };
        if text.is_empty() || text == *last {
            return None;
        }
        *last = text.clone();
        Some(text)
    }

    fn finish(self) -> String {
        match self {
            Session::WeChat { stream, .. } => stream.finish(),
            Session::Doubao { session, .. } => session.finish(),
        }
    }
}

fn send(value: serde_json::Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{value}");
    let _ = out.flush();
}

fn decode_pcm(b64: &str) -> Result<Vec<i16>> {
    let bytes = base64::engine::general_purpose::STANDARD.decode(b64)?;
    Ok(bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect())
}

fn decode_request_pcm(request: &Request) -> Result<Vec<i16>> {
    if let Some(raw) = &request.pcm_raw {
        return Ok(raw.clone());
    }
    decode_pcm(&request.pcm)
}

fn serve() {
    let (tx, rx) = mpsc::channel::<Request>();
    std::thread::spawn(move || {
        let mut reader = BufReader::with_capacity(64 * 1024, std::io::stdin().lock());
        let mut line = String::new();
        loop {
            let first = match reader.fill_buf() {
                Ok([]) => break,
                Ok(buf) => buf[0],
                Err(_) => break,
            };
            if first == 0x01 {
                // 二进制音频帧：[0x01][id: u64 LE][len: u32 LE][raw i16 LE PCM]
                let mut header = [0u8; 13];
                if reader.read_exact(&mut header).is_err() {
                    break;
                }
                let id = u64::from_le_bytes(header[1..9].try_into().unwrap());
                let byte_len = u32::from_le_bytes(header[9..13].try_into().unwrap()) as usize;
                if byte_len % 2 != 0 || byte_len > 3 * 1024 * 1024 {
                    eprintln!("[wotype-asr] 二进制音频长度异常：{byte_len}");
                    break;
                }
                let mut bytes = vec![0u8; byte_len];
                if reader.read_exact(&mut bytes).is_err() {
                    break;
                }
                let samples: Vec<i16> = bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
                let req = Request {
                    op: "audio".into(),
                    id,
                    engine: String::new(),
                    dir: String::new(),
                    pcm: String::new(),
                    pcm_raw: Some(samples),
                };
                if tx.send(req).is_err() {
                    break;
                }
                continue;
            }
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) | Err(_) => break,
                Ok(_) => {}
            }
            match serde_json::from_str::<Request>(&line) {
                Ok(request) => {
                    if tx.send(request).is_err() {
                        break;
                    }
                }
                Err(e) => eprintln!("[wotype-asr] 看不懂的请求：{e}"),
            }
        }
        // stdin 关了：WoType 退出了，rx 那头收到断开就退出
    });

    let mut current: Option<(u64, Session)> = None;
    loop {
        let request = match rx.recv_timeout(IDLE) {
            Ok(r) => r,
            Err(RecvTimeoutError::Timeout) if current.is_none() => {
                eprintln!("[wotype-asr] 闲置 {} 秒，退出", IDLE.as_secs());
                return;
            }
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => return,
        };
        let id = request.id;
        match request.op.as_str() {
            "load" => match load(&request.engine, Path::new(&request.dir)) {
                Ok(()) => send(json!({"type": "loaded", "id": id})),
                Err(e) => send(json!({"type": "error", "id": id, "message": format!("{e:#}")})),
            },
            "begin" => {
                current = None;
                match Session::open(&request.engine, Path::new(&request.dir)) {
                    Ok(s) => {
                        current = Some((id, s));
                        send(json!({"type": "ready", "id": id}));
                    }
                    Err(e) => send(json!({"type": "error", "id": id, "message": format!("{e:#}")})),
                }
            }
            "audio" => {
                let Some((cur, session)) = current.as_mut() else { continue };
                if *cur != id {
                    continue;
                }
                if let Some(raw) = request.pcm_raw {
                    session.push(&raw);
                } else {
                    match decode_pcm(&request.pcm) {
                        Ok(pcm) => session.push(&pcm),
                        Err(e) => eprintln!("[wotype-asr] 声音数据不对：{e}"),
                    }
                }
                // 排着的声音先都喂进去，再算草稿（算得慢的时候不会越积越多）
                let mut pending = Vec::new();
                while let Ok(next) = rx.try_recv() {
                    if next.op == "audio" && next.id == id {
                        if let Some(raw) = next.pcm_raw {
                            session.push(&raw);
                        } else if let Ok(pcm) = decode_request_pcm(&next) {
                            session.push(&pcm);
                        }
                    } else {
                        pending.push(next);
                        break;
                    }
                }
                if pending.is_empty() {
                    if let Some(text) = session.partial() {
                        send(json!({"type": "partial", "id": id, "text": text}));
                    }
                } else {
                    // 后面跟着 end、cancel 这些：不算草稿，放回去按顺序处理
                    handle_after(&mut current, pending);
                }
            }
            "end" => finish(&mut current, id),
            "cancel" => {
                if current.as_ref().is_some_and(|(cur, _)| *cur == id) {
                    current = None;
                }
            }
            other => eprintln!("[wotype-asr] 不认识的请求 {other}"),
        }
    }
}

/// 喂声音时顺手取到的 end / cancel。
fn handle_after(current: &mut Option<(u64, Session)>, pending: Vec<Request>) {
    for request in pending {
        match request.op.as_str() {
            "end" => finish(current, request.id),
            "cancel" if current.as_ref().is_some_and(|(cur, _)| *cur == request.id) => *current = None,
            "begin" => {
                *current = None;
                match Session::open(&request.engine, Path::new(&request.dir)) {
                    Ok(s) => {
                        *current = Some((request.id, s));
                        send(json!({"type": "ready", "id": request.id}));
                    }
                    Err(e) => send(json!({"type": "error", "id": request.id, "message": format!("{e:#}")})),
                }
            }
            "load" => match load(&request.engine, Path::new(&request.dir)) {
                Ok(()) => send(json!({"type": "loaded", "id": request.id})),
                Err(e) => send(json!({"type": "error", "id": request.id, "message": format!("{e:#}")})),
            },
            _ => {}
        }
    }
}

fn finish(current: &mut Option<(u64, Session)>, id: u64) {
    match current.take() {
        Some((cur, session)) if cur == id => {
            let text = session.finish();
            send(json!({"type": "final", "id": id, "text": text}));
        }
        other => {
            *current = other;
            send(json!({"type": "error", "id": id, "message": "没有这次识别"}));
        }
    }
}

/// 只载入、不识别：预热，或者导入后验证文件能用。
fn load(engine: &str, dir: &Path) -> Result<()> {
    match engine {
        "wechat" => wechat::load(dir).map(drop),
        "doubao" => doubao::Session::open(dir).map(drop),
        _ => bail!("不认识的引擎 {engine}"),
    }
}

/// 16 kHz 单声道 16 位 WAV 的样本（只认最普通的 PCM 文件）。
fn read_wav(path: &Path) -> Result<Vec<i16>> {
    let data = std::fs::read(path)?;
    if data.get(..4) != Some(b"RIFF") || data.get(8..12) != Some(b"WAVE") {
        bail!("不是 WAV 文件");
    }
    let mut p = 12;
    while p + 8 <= data.len() {
        let size = u32::from_le_bytes(data[p + 4..p + 8].try_into().unwrap()) as usize;
        if &data[p..p + 4] == b"data" {
            let end = (p + 8 + size).min(data.len());
            return Ok(data[p + 8..end].chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect());
        }
        p += 8 + size + (size & 1);
    }
    bail!("WAV 里没有声音数据")
}

fn main() {
    // 出错只打最外层的说明（一行），WoType 导入时把它显示给用户
    if let Err(e) = run() {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

fn run() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        None => {
            serve();
            Ok(())
        }
        Some("import-wechat") => {
            let (pack, dir) = (args.get(1).context("缺语音包路径")?, args.get(2).context("缺模型目录")?);
            wechat::pack::unpack(Path::new(pack), Path::new(dir))?;
            println!("ok");
            Ok(())
        }
        Some("check") => {
            // 导入后验证：载入一次（豆包会真的开一次识别会话），失败就非零退出，原因写在 stderr
            let engine = args.get(1).context("缺引擎")?;
            load(engine, Path::new(args.get(2).context("缺模型目录")?))?;
            println!("ok");
            Ok(())
        }
        Some("transcribe") => {
            let engine = args.get(1).context("缺引擎")?;
            let dir = PathBuf::from(args.get(2).context("缺模型目录")?);
            let pcm = read_wav(Path::new(args.get(3).context("缺 WAV")?))?;
            let t0 = Instant::now();
            let mut session = Session::open(engine, &dir)?;
            let loaded = t0.elapsed();
            for frame in pcm.chunks(320) {
                session.push(frame);
            }
            let t1 = Instant::now();
            let text = session.finish();
            eprintln!("载入 {:.0} ms，声音 {:.1} 秒，收尾 {:.0} ms，共 {:.0} ms", loaded.as_secs_f64() * 1e3,
                      pcm.len() as f64 / 16_000.0, t1.elapsed().as_secs_f64() * 1e3, t0.elapsed().as_secs_f64() * 1e3);
            println!("{text}");
            Ok(())
        }
        Some(other) => bail!("不认识的命令 {other}"),
    }
}
