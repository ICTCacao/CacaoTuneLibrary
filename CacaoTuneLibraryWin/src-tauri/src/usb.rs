// USB メモリへのコピーと掃除、曲のタグの書き換え（Mac 版 UsbModel.swift / TagModel.swift と同じ考え方）。
// 名前とタグの文字を直すのは src/cartext.ts と src/tags.ts。ここはファイルの読み書きだけを受け持つ。
use serde::Serialize;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::UNIX_EPOCH;

const PART_PREFIX: &str = ".cacaousb-";

/// 重ならない一時ファイルの名前
fn unique() -> String {
    static N: AtomicU64 = AtomicU64::new(0);
    let t = std::time::SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    format!("{}-{:x}-{}", std::process::id(), t, N.fetch_add(1, Ordering::Relaxed))
}

fn is_audio(p: &Path) -> bool {
    matches!(p.extension().and_then(|e| e.to_str()).map(|e| e.to_lowercase()).as_deref(), Some("m4a") | Some("mp3"))
}

fn mtime(m: &fs::Metadata) -> f64 {
    m.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

// ---------------------------------------------------------------- USB を探す

#[derive(Serialize)]
pub struct Volume { root: String, name: String, format: String, free: u64 }

/// 取り外せるディスク（USB メモリ・SD カード）だけ。外付けの HDD / SSD は出さない（間違って消さないため）
#[cfg(target_os = "windows")]
fn volumes() -> Vec<Volume> {
    use windows_sys::Win32::Storage::FileSystem::{GetDiskFreeSpaceExW, GetDriveTypeW, GetLogicalDrives, GetVolumeInformationW};
    use windows_sys::Win32::System::Diagnostics::Debug::{SetErrorMode, SEM_FAILCRITICALERRORS};
    const DRIVE_REMOVABLE: u32 = 2;
    fn text(b: &[u16]) -> String { String::from_utf16_lossy(&b[..b.iter().position(|&c| c == 0).unwrap_or(b.len())]) }
    let mut out = Vec::new();
    unsafe {
        SetErrorMode(SEM_FAILCRITICALERRORS);   // 空のカードリーダーで「ディスクを入れてください」を出さない
        let mask = GetLogicalDrives();
        for i in 0..26u32 {
            if mask & (1 << i) == 0 { continue; }
            let root = format!("{}:\\", (b'A' + i as u8) as char);
            let w: Vec<u16> = root.encode_utf16().chain(std::iter::once(0)).collect();
            if GetDriveTypeW(w.as_ptr()) != DRIVE_REMOVABLE { continue; }
            let (mut name, mut fsn) = ([0u16; 261], [0u16; 261]);
            if GetVolumeInformationW(w.as_ptr(), name.as_mut_ptr(), 261, std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut(), fsn.as_mut_ptr(), 261) == 0 { continue; }
            let mut free = 0u64;
            if GetDiskFreeSpaceExW(w.as_ptr(), &mut free, std::ptr::null_mut(), std::ptr::null_mut()) == 0 { continue; }
            let label = text(&name);
            out.push(Volume { name: format!("{}（{}:）", if label.is_empty() { "USB ドライブ" } else { &label }, &root[..1]), root, format: text(&fsn), free });
        }
    }
    out
}
#[cfg(not(target_os = "windows"))]
fn volumes() -> Vec<Volume> { Vec::new() }

/// 動作確認用: 環境変数 CACAOTUNELIBRARY_USB_VOLUME があれば、そのフォルダを USB とみなす
fn find_volumes() -> Vec<Volume> {
    match std::env::var("CACAOTUNELIBRARY_USB_VOLUME") {
        Ok(p) if !p.is_empty() => if Path::new(&p).is_dir() { vec![Volume { name: "TEST".into(), root: p, format: "test".into(), free: 1 << 40 }] } else { vec![] },
        _ => volumes(),
    }
}

#[tauri::command(async)]
pub fn usb_volumes() -> Vec<Volume> { find_volumes() }

/// いまも取り外せるディスクとして見えているか。書く・消す前に毎回確かめる
fn check_root(root: &str) -> Result<PathBuf, String> {
    if find_volumes().iter().any(|v| v.root == root) { Ok(PathBuf::from(root)) } else { Err("USB メモリが見つかりません".into()) }
}

// ---------------------------------------------------------------- 調べる

#[derive(Serialize)]
pub struct SongFile { path: String, channel: String, name: String, ext: String, size: u64, mtime: f64 }

/// 保存先の曲（大きさと更新日時つき）
#[tauri::command(async)]
pub fn usb_songs(folder: String) -> Result<Vec<SongFile>, String> {
    if !Path::new(&folder).is_dir() { return Err("保存先が見つかりません（ディスクはつながっていますか）".into()); }
    Ok(crate::library_files(folder).into_iter().filter_map(|f| {
        let m = fs::metadata(&f.path).ok()?;
        Some(SongFile { size: m.len(), mtime: mtime(&m), path: f.path, channel: f.channel, name: f.name, ext: f.ext })
    }).collect())
}

#[derive(Serialize, Default)]
pub struct UsbList { files: Vec<UsbFile>, others: u32 }
#[derive(Serialize)]
pub struct UsbFile { rel: String, size: u64, mtime: f64 }

/// USB の中の曲。rel は「フォルダ/ファイル名」（区切りは /）
#[tauri::command(async)]
pub fn usb_list(root: String) -> Result<UsbList, String> {
    fn walk(dir: &Path, rel: &str, out: &mut UsbList) {
        let Ok(rd) = fs::read_dir(dir) else { return };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            if name.starts_with('.') || name.starts_with('$') || name == "System Volume Information" { continue; }
            let Ok(t) = e.file_type() else { continue };   // リンクはたどらない
            let r = if rel.is_empty() { name } else { format!("{rel}/{name}") };
            if t.is_dir() { walk(&e.path(), &r, out); continue; }
            if !t.is_file() { continue; }
            if !is_audio(&e.path()) { out.others += 1; continue; }
            if let Ok(m) = e.metadata() { out.files.push(UsbFile { rel: r, size: m.len(), mtime: mtime(&m) }); }
        }
    }
    let p = check_root(&root)?;
    let mut out = UsbList::default();
    walk(&p, "", &mut out);
    Ok(out)
}

// ---------------------------------------------------------------- タグ

/// ffmpeg を動かして標準出力を返す（失敗したら標準エラーを理由にする）
fn ffmpeg(exe: &str, args: &[&std::ffi::OsStr]) -> Result<Vec<u8>, String> {
    let mut c = Command::new(exe);
    c.args(args).stdin(Stdio::null());
    #[cfg(target_os = "windows")]
    { use std::os::windows::process::CommandExt; c.creation_flags(0x0800_0000); }   // 黒い窓を出さない
    let o = c.output().map_err(|e| format!("ffmpeg を起動できません: {e}"))?;
    if o.status.success() { return Ok(o.stdout); }
    let e = String::from_utf8_lossy(&o.stderr).trim().to_string();
    Err(if e.is_empty() { "ffmpeg が失敗しました".into() } else { e })
}

/// 曲のタグを ffmetadata の形で読む
#[tauri::command(async)]
pub fn song_meta(ffmpeg_path: String, path: String) -> Result<String, String> {
    let a = ["-v", "error", "-nostdin", "-i", &path, "-f", "ffmetadata", "-"].map(std::ffi::OsStr::new);
    ffmpeg(&ffmpeg_path, &a).map(|b| String::from_utf8_lossy(&b).to_string())
}

/// 音声とカバー画像はそのままで、タグだけ meta（ffmetadata）に替えた曲を out に作る
fn remux(exe: &str, src: &Path, meta: &str, out: &Path) -> Result<(), String> {
    let mf = std::env::temp_dir().join(format!("cacaotag-{}.txt", unique()));
    fs::write(&mf, meta).map_err(|e| format!("一時ファイルを作れません: {e}"))?;
    let mp3 = src.extension().map(|e| e.eq_ignore_ascii_case("mp3")).unwrap_or(false);
    let mut a: Vec<&std::ffi::OsStr> = ["-v", "error", "-nostdin", "-y", "-i"].iter().map(std::ffi::OsStr::new).collect();
    a.push(src.as_os_str());
    a.extend(["-f", "ffmetadata", "-i"].iter().map(std::ffi::OsStr::new));
    a.push(mf.as_os_str());
    // -dn: チャプター用の文字トラックは m4a に書けないので写さない（チャプターは -map_chapters で写る）
    a.extend(["-map", "0", "-dn", "-map_metadata", "1", "-map_chapters", "0", "-c", "copy"].iter().map(std::ffi::OsStr::new));
    a.extend(if mp3 { ["-id3v2_version", "3", "-f", "mp3"].iter() } else { ["-f", "ipod"].iter() }.map(std::ffi::OsStr::new));
    a.push(out.as_os_str());
    let r = ffmpeg(exe, &a).map(|_| ());
    let _ = fs::remove_file(&mf);
    if r.is_err() { let _ = fs::remove_file(out); }
    r
}

/// 保存先の曲のタグを書き換える。隣に作ってから入れ替える
#[tauri::command(async)]
pub fn write_song_meta(ffmpeg_path: String, path: String, meta: String) -> Result<(), String> {
    let p = Path::new(&path);
    let dir = p.parent().ok_or("場所がわかりません")?;
    let ext = p.extension().and_then(|e| e.to_str()).unwrap_or("m4a");
    let tmp = dir.join(format!(".cacaotag-{}.{ext}", unique()));
    remux(&ffmpeg_path, p, &meta, &tmp)?;
    fs::rename(&tmp, p).map_err(|e| { let _ = fs::remove_file(&tmp); e.to_string() })
}

// ---------------------------------------------------------------- コピー

/// フォルダ名・ファイル名として安全か（USB の外に出る名前を受け付けない）
fn plain_name(s: &str) -> bool {
    let mut c = Path::new(s).components();
    matches!((c.next(), c.next()), (Some(Component::Normal(_)), None)) && !s.contains(['/', '\\', ':'])
}

/// 1 曲を USB に書く。meta があれば、タグを替えたものを PC の中で作ってから書く
#[tauri::command(async)]
pub fn usb_copy(ffmpeg_path: String, src: String, root: String, dir: String, name: String, meta: Option<String>) -> Result<(), String> {
    let root = check_root(&root)?;
    if !(dir.is_empty() || plain_name(&dir)) || !plain_name(&name) { return Err("使えない名前です".into()); }
    let src = PathBuf::from(src);
    let mut from = src.clone();
    let mut tmp = None;
    if let Some(m) = meta {
        let ext = src.extension().and_then(|e| e.to_str()).unwrap_or("m4a");
        let t = std::env::temp_dir().join(format!("cacaousb-{}.{ext}", unique()));
        remux(&ffmpeg_path, &src, &m, &t)?;
        from = t.clone();
        tmp = Some(t);
    }
    let folder = if dir.is_empty() { root } else { root.join(&dir) };
    let part = folder.join(format!("{PART_PREFIX}{}.part", unique()));
    let r = (|| {
        if !folder.is_dir() { fs::create_dir_all(&folder).map_err(|e| format!("フォルダを作れません: {e}"))?; }
        write_checked(&from, &part)?;
        fs::rename(&part, folder.join(&name)).map_err(|e| format!("名前を付けられません: {e}"))
    })();
    if r.is_err() { let _ = fs::remove_file(&part); }
    if let Some(t) = tmp { let _ = fs::remove_file(t); }
    r
}

/// 書いてから読み直して、同じ中身か確かめる
fn write_checked(src: &Path, dst: &Path) -> Result<(), String> {
    fn fill(f: &mut File, b: &mut [u8]) -> std::io::Result<usize> {
        let mut n = 0;
        while n < b.len() { match f.read(&mut b[n..])? { 0 => break, k => n += k } }
        Ok(n)
    }
    let mut buf = vec![0u8; 1 << 20];
    {
        let mut a = File::open(src).map_err(|e| format!("元の曲を読めません: {e}"))?;
        let mut b = OpenOptions::new().write(true).create_new(true).open(dst).map_err(|e| format!("USB にファイルを作れません: {e}"))?;
        loop {
            let n = fill(&mut a, &mut buf).map_err(|e| format!("元の曲を読めません: {e}"))?;
            if n == 0 { break; }
            b.write_all(&buf[..n]).map_err(|e| format!("書き込みに失敗: {e}"))?;
        }
        b.sync_all().map_err(|e| format!("書き込みに失敗: {e}"))?;
    }
    let mut back = vec![0u8; 1 << 20];
    let mut a = File::open(src).map_err(|e| e.to_string())?;
    let mut b = File::open(dst).map_err(|e| e.to_string())?;
    loop {
        let x = fill(&mut a, &mut buf).map_err(|e| e.to_string())?;
        let y = fill(&mut b, &mut back).map_err(|e| e.to_string())?;
        if x != y || buf[..x] != back[..y] { return Err("書き込んだ中身が元と違います".into()); }
        if x == 0 { return Ok(()); }
    }
}

/// 前に途中で終わったときの書きかけを消す
#[tauri::command(async)]
pub fn usb_clean_parts(root: String, dirs: Vec<String>) -> Result<(), String> {
    let root = check_root(&root)?;
    for d in dirs {
        if !(d.is_empty() || plain_name(&d)) { continue; }
        let Ok(rd) = fs::read_dir(if d.is_empty() { root.clone() } else { root.join(&d) }) else { continue };
        for e in rd.flatten() {
            let n = e.file_name().to_string_lossy().to_string();
            if n.starts_with(PART_PREFIX) && n.ends_with(".part") { let _ = fs::remove_file(e.path()); }
        }
    }
    Ok(())
}

// ---------------------------------------------------------------- 掃除

#[derive(Serialize)]
pub struct DeleteResult { rel: String, error: Option<String> }

/// USB の曲（m4a / mp3）を消し、空になったフォルダも消す。library は保存先で、USB の中にあれば何も消さない
#[tauri::command(async)]
pub fn usb_delete(root: String, rels: Vec<String>, library: String) -> Result<Vec<DeleteResult>, String> {
    let root = check_root(&root)?;
    if let (Ok(l), Ok(r)) = (fs::canonicalize(&library), fs::canonicalize(&root)) {
        if l.starts_with(&r) { return Err("保存先が USB の中にあるため、消しませんでした".into()); }
    }
    let mut out = Vec::new();
    for rel in rels {
        let parts: Vec<&str> = rel.split('/').collect();
        if !parts.iter().all(|p| plain_name(p)) || !is_audio(Path::new(&rel)) {
            out.push(DeleteResult { rel, error: Some("曲ではないので消しませんでした".into()) });
            continue;
        }
        let p = parts.iter().fold(root.clone(), |a, b| a.join(b));
        let error = match fs::remove_file(&p) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Some(e.to_string()),
            _ => None,
        };
        if error.is_none() {
            // remove_dir は中身があれば失敗するので、空のフォルダだけが消える
            let mut d = p.parent();
            while let Some(x) = d { if x == root || !x.starts_with(&root) || fs::remove_dir(x).is_err() { break; } d = x.parent(); }
        }
        out.push(DeleteResult { rel, error });
    }
    Ok(out)
}

/// 動作確認用: 環境変数 CACAOTUNELIBRARY_USB があれば、起動と同時に「USB にコピー」を開く（clean なら掃除、tags なら「タグを整える」）
#[tauri::command]
pub fn usb_override() -> Option<String> { std::env::var("CACAOTUNELIBRARY_USB").ok().filter(|s| !s.is_empty()) }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn copy_and_delete() {
        let base = std::env::temp_dir().join(format!("cacaousbtest-{}", unique()));
        let (usb, lib) = (base.join("usb"), base.join("lib"));
        fs::create_dir_all(&usb).unwrap();
        fs::create_dir_all(&lib).unwrap();
        std::env::set_var("CACAOTUNELIBRARY_USB_VOLUME", &usb);
        let root = usb.to_string_lossy().to_string();
        let src = lib.join("a.m4a");
        fs::write(&src, vec![7u8; 3_000_001]).unwrap();
        let s = src.to_string_lossy().to_string();
        let copy = |d: &str, n: &str| usb_copy("x".into(), s.clone(), root.clone(), d.into(), n.into(), None);
        copy("ガギ", "ブ.m4a").unwrap();
        copy("ガギ", "ブ.m4a").unwrap();                                     // 上書き
        copy("ガギ", "別.m4a").unwrap();
        fs::write(usb.join("memo.txt"), "x").unwrap();
        assert!(copy("..", "b.m4a").is_err() && copy("", "../b.m4a").is_err() && copy("a/b", "c.m4a").is_err());
        assert!(usb_copy("x".into(), s.clone(), "/".into(), "".into(), "b.m4a".into(), None).is_err());   // USB ではない
        let l = usb_list(root.clone()).unwrap();
        assert_eq!((l.files.len(), l.others, l.files[0].size), (2, 1, 3_000_001));
        let del = |r: Vec<&str>, lib: &Path| usb_delete(root.clone(), r.into_iter().map(String::from).collect(), lib.to_string_lossy().to_string());
        assert!(del(vec!["ガギ/ブ.m4a"], &usb.join("ガギ")).is_err());        // 保存先が USB の中
        assert!(del(vec!["../lib/a.m4a", "memo.txt"], &lib).unwrap().iter().all(|r| r.error.is_some()));
        assert!(src.exists() && usb.join("memo.txt").exists());
        del(vec!["ガギ/ブ.m4a"], &lib).unwrap();
        assert!(usb.join("ガギ").exists());
        del(vec!["ガギ/別.m4a"], &lib).unwrap();
        assert!(!usb.join("ガギ").exists() && usb.join("memo.txt").exists());
        fs::remove_dir_all(&base).unwrap();
    }

    /// 実際の曲で確かめる: CACAO_TEST_JOBS に [{src,dir,name,meta}] の JSON、CACAOTUNELIBRARY_USB_VOLUME に置き先（無ければ何もしない）
    #[test]
    fn real_songs() {
        let (Ok(jobs), Ok(root), Ok(ff)) = (std::env::var("CACAO_TEST_JOBS"), std::env::var("CACAO_TEST_ROOT"), std::env::var("CACAO_TEST_FFMPEG")) else { return };
        std::env::set_var("CACAOTUNELIBRARY_USB_VOLUME", &root);
        let v: Vec<std::collections::HashMap<String, String>> = serde_json::from_slice(&fs::read(jobs).unwrap()).unwrap();
        for j in &v {
            // 1 度目は USB へ、2 度目は「タグを整える」と同じ書き換え（同じタグなので中身は変わらない）
            usb_copy(ff.clone(), j["src"].clone(), root.clone(), j["dir"].clone(), j["name"].clone(), Some(j["meta"].clone())).unwrap();
            let p = Path::new(&root).join(&j["dir"]).join(&j["name"]).to_string_lossy().to_string();
            write_song_meta(ff.clone(), p, j["meta"].clone()).unwrap();
        }
        assert_eq!(usb_list(root).unwrap().files.len(), v.len());
    }
}
