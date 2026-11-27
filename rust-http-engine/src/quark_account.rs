use serde::{Deserialize, Serialize};
use std::path::Path;
#[cfg(target_os = "android")]
use std::{collections::HashMap, path::PathBuf, sync::{LazyLock, Mutex}};
#[cfg(not(target_os = "android"))]
use std::fs;
#[cfg(not(any(target_os = "android", target_os = "linux", target_os = "macos")))]
use std::io::ErrorKind;

#[cfg(target_os = "android")]
static ACCOUNT_LOCK: Mutex<()> = Mutex::new(());
#[cfg(not(any(target_os = "android", target_os = "linux", target_os = "macos")))]
const ACCOUNT_FILE: &str = "quark-account.dpapi";
#[cfg(target_os = "android")]
static ANDROID_ACCOUNTS: LazyLock<Mutex<HashMap<PathBuf, Account>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(Clone, Deserialize, PartialEq, Serialize)]
pub struct Account {
    pub nickname: String,
    pub cookie: String,
}

pub fn load(dir: &Path) -> Result<Option<Account>, String> {
    let _guard = lock_account(dir)?;
    read_account(dir)
}

#[cfg(not(any(target_os = "android", target_os = "linux", target_os = "macos")))]
fn read_account(dir: &Path) -> Result<Option<Account>, String> {
    let bytes = match fs::read(dir.join(ACCOUNT_FILE)) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == ErrorKind::NotFound => return Ok(None),
        Err(_) => return Err("无法读取夸克会话".into()),
    };
    let plain = dpapi(&bytes, false)?;
    serde_json::from_slice(&plain)
        .map(Some)
        .map_err(|_| "夸克会话格式无效，请重新连接账号".into())
}

#[cfg(target_os = "linux")]
fn read_account(dir: &Path) -> Result<Option<Account>, String> {
    match crate::linux_credentials::lookup(dir, c"quark") {
        Ok(Some(value)) => serde_json::from_str(&value)
            .map_err(|_| "夸克会话格式无效，请重新连接账号".into()),
        Ok(None) => Ok(None),
        // Guest downloads still work in sessions that have no keyring service.
        Err(_) if !dir.join("quark-session-changed").exists() => Ok(None),
        Err(error) => Err(error),
    }
}

#[cfg(target_os = "macos")]
fn read_account(dir: &Path) -> Result<Option<Account>, String> {
    crate::macos_credentials::read(dir)?
        .map(|bytes| serde_json::from_slice(&bytes).map_err(|_| "无效的网盘会话".into()))
        .transpose()
}

#[cfg(target_os = "android")]
fn read_account(dir: &Path) -> Result<Option<Account>, String> {
    Ok(ANDROID_ACCOUNTS
        .lock()
        .map_err(|e| e.to_string())?
        .get(dir)
        .cloned())
}

pub fn store(dir: &Path, account: &Account) -> Result<(), String> {
    let _guard = lock_account(dir)?;
    write_account(dir, account)
}

#[cfg(not(target_os = "android"))]
fn lock_account(dir: &Path) -> Result<fs::File, String> {
    let lock = || -> std::io::Result<fs::File> {
        fs::create_dir_all(dir)?;
        let file = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(dir.join("quark-account.lock"))?;
        file.lock()?;
        Ok(file)
    };
    lock().map_err(|_| "无法锁定本机夸克会话".into())
}

#[cfg(target_os = "android")]
fn lock_account(_: &Path) -> Result<std::sync::MutexGuard<'static, ()>, String> {
    ACCOUNT_LOCK.lock().map_err(|e| e.to_string())
}

#[cfg(not(any(target_os = "android", target_os = "linux", target_os = "macos")))]
fn write_account(dir: &Path, account: &Account) -> Result<(), String> {
    let plain = serde_json::to_vec(account).map_err(|_| "无法编码夸克会话")?;
    let encrypted = dpapi(&plain, true)?;
    let temporary = dir.join("quark-account.dpapi.tmp");
    fs::write(&temporary, encrypted).map_err(|_| "无法写入夸克会话")?;
    fs::rename(&temporary, dir.join(ACCOUNT_FILE)).map_err(|_| "无法保存夸克会话".into())
}

#[cfg(target_os = "linux")]
fn write_linux_account(dir: &Path, account: Option<&Account>) -> Result<(), String> {
    let value = serde_json::to_string(&account).map_err(|_| "无法编码夸克会话")?;
    crate::linux_credentials::store(dir, c"quark", c"Lightly Quark session", &value)?;
    let modified = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "无法获取系统时间")?;
    fs::write(dir.join("quark-session-changed"), modified.as_nanos().to_string())
        .map_err(|_| "无法通知夸克会话变更".into())
}

#[cfg(target_os = "linux")]
fn write_account(dir: &Path, account: &Account) -> Result<(), String> {
    write_linux_account(dir, Some(account))
}

#[cfg(target_os = "macos")]
fn write_macos_account(dir: &Path, value: Option<&[u8]>) -> Result<(), String> {
    crate::macos_credentials::write(dir, value)?;
    let modified = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "无法获取系统时间")?;
    fs::write(dir.join("quark-session-changed"), modified.as_nanos().to_string())
        .map_err(|_| "无法通知会话变更".into())
}

#[cfg(target_os = "macos")]
fn write_account(dir: &Path, account: &Account) -> Result<(), String> {
    let value = serde_json::to_vec(account).map_err(|_| "无法编码网盘会话")?;
    write_macos_account(dir, Some(&value))
}

#[cfg(target_os = "android")]
fn write_account(dir: &Path, account: &Account) -> Result<(), String> {
    ANDROID_ACCOUNTS
        .lock()
        .map_err(|e| e.to_string())?
        .insert(dir.to_owned(), account.clone());
    Ok(())
}

pub fn refresh(dir: &Path, previous: &str, cookie: &str) -> Result<(), String> {
    if previous == cookie {
        return Ok(());
    }
    let _guard = lock_account(dir)?;
    if let Some(mut account) = read_account(dir)? {
        if account.cookie == previous {
            account.cookie = cookie.to_owned();
            write_account(dir, &account)?;
        }
    }
    Ok(())
}

pub fn clear(dir: &Path) -> Result<(), String> {
    let _guard = lock_account(dir)?;
    delete_account(dir)
}

#[cfg(not(any(target_os = "android", target_os = "linux", target_os = "macos")))]
fn delete_account(dir: &Path) -> Result<(), String> {
    for name in [ACCOUNT_FILE, "quark-account.dpapi.tmp"] {
        match fs::remove_file(dir.join(name)) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(_) => return Err("无法删除本机夸克会话".into()),
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn delete_account(dir: &Path) -> Result<(), String> {
    if read_account(dir)?.is_some() {
        write_linux_account(dir, None)?;
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn delete_account(dir: &Path) -> Result<(), String> {
    write_macos_account(dir, None)
}

#[cfg(target_os = "android")]
fn delete_account(dir: &Path) -> Result<(), String> {
    ANDROID_ACCOUNTS
        .lock()
        .map_err(|e| e.to_string())?
        .remove(dir);
    Ok(())
}

#[cfg(any(windows, target_os = "linux", target_os = "macos"))]
pub fn sync_account(dir: &Path, action: &str) -> Result<serde_json::Value, String> {
    use std::io::Read;

    #[derive(Deserialize)]
    struct Replacement {
        expected: Option<Account>,
        next: Option<Account>,
    }

    match action {
        "read" => Ok(serde_json::json!(load(dir)?)),
        "clear" => {
            clear(dir)?;
            Ok(serde_json::Value::Null)
        }
        "replace" => {
            let mut input = Vec::new();
            std::io::stdin()
                .take(80 * 1024 + 1)
                .read_to_end(&mut input)
                .map_err(|_| "无法读取会话变更")?;
            if input.len() > 80 * 1024 {
                return Err("会话变更过长".into());
            }
            let replacement: Replacement =
                serde_json::from_slice(&input).map_err(|_| "无效的会话变更")?;
            if let Some(account) = &replacement.next {
                if account.nickname.trim().is_empty()
                    || account.nickname.encode_utf16().count() > 512
                    || account.cookie.is_empty()
                    || account.cookie.len() > 16_384
                    || reqwest::header::HeaderValue::from_str(&account.cookie).is_err()
                {
                    return Err("无效的夸克会话".into());
                }
            }
            let _guard = lock_account(dir)?;
            if read_account(dir)? != replacement.expected {
                return Ok(serde_json::Value::Bool(false));
            }
            match &replacement.next {
                Some(account) => write_account(dir, account)?,
                None => delete_account(dir)?,
            }
            Ok(serde_json::Value::Bool(true))
        }
        _ => Err("无效的会话操作".into()),
    }
}

#[cfg(windows)]
fn dpapi(bytes: &[u8], protect: bool) -> Result<Vec<u8>, String> {
    use std::ffi::c_void;
    use std::ptr::{null, null_mut};

    #[repr(C)]
    struct Blob {
        len: u32,
        data: *mut u8,
    }

    #[link(name = "crypt32")]
    extern "system" {
        fn CryptProtectData(
            input: *const Blob,
            description: *const u16,
            entropy: *const Blob,
            reserved: *mut c_void,
            prompt: *mut c_void,
            flags: u32,
            output: *mut Blob,
        ) -> i32;
        fn CryptUnprotectData(
            input: *const Blob,
            description: *mut *mut u16,
            entropy: *const Blob,
            reserved: *mut c_void,
            prompt: *mut c_void,
            flags: u32,
            output: *mut Blob,
        ) -> i32;
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn LocalFree(memory: *mut c_void) -> *mut c_void;
    }
    const UI_FORBIDDEN: u32 = 0x1;
    let input = Blob {
        len: u32::try_from(bytes.len()).map_err(|_| "夸克会话过长")?,
        data: bytes.as_ptr().cast_mut(),
    };
    let mut output = Blob {
        len: 0,
        data: null_mut(),
    };
    // DPAPI allocates the output with LocalAlloc. Copy it before freeing it.
    unsafe {
        let ok = if protect {
            CryptProtectData(
                &input,
                null(),
                null(),
                null_mut(),
                null_mut(),
                UI_FORBIDDEN,
                &mut output,
            )
        } else {
            CryptUnprotectData(
                &input,
                null_mut(),
                null(),
                null_mut(),
                null_mut(),
                UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 || output.data.is_null() {
            return Err("Windows 无法解锁或保存夸克会话，请重新连接账号".into());
        }
        let result = std::slice::from_raw_parts(output.data, output.len as usize).to_vec();
        LocalFree(output.data.cast());
        Ok(result)
    }
}

#[cfg(not(any(windows, target_os = "android", target_os = "linux", target_os = "macos")))]
fn dpapi(_: &[u8], _: bool) -> Result<Vec<u8>, String> {
    Err("夸克账号凭证存储需要 Windows".into())
}
