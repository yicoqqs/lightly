use serde::{Deserialize, Serialize};
use std::fs;
use std::io::ErrorKind;
use std::path::Path;
use std::sync::Mutex;

static ACCOUNT_LOCK: Mutex<()> = Mutex::new(());
const ACCOUNT_FILE: &str = "quark-account.dpapi";

#[derive(Deserialize, Serialize)]
pub struct Account {
    pub nickname: String,
    pub cookie: String,
}

pub fn load(dir: &Path) -> Result<Option<Account>, String> {
    let _guard = ACCOUNT_LOCK.lock().map_err(|e| e.to_string())?;
    read_account(dir)
}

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

pub fn store(dir: &Path, account: &Account) -> Result<(), String> {
    let _guard = ACCOUNT_LOCK.lock().map_err(|e| e.to_string())?;
    write_account(dir, account)
}

fn write_account(dir: &Path, account: &Account) -> Result<(), String> {
    let plain = serde_json::to_vec(account).map_err(|_| "无法编码夸克会话")?;
    let encrypted = dpapi(&plain, true)?;
    let temporary = dir.join("quark-account.dpapi.tmp");
    fs::write(&temporary, encrypted).map_err(|_| "无法写入夸克会话")?;
    fs::rename(&temporary, dir.join(ACCOUNT_FILE)).map_err(|_| "无法保存夸克会话".into())
}

pub fn refresh(dir: &Path, previous: &str, cookie: &str) -> Result<(), String> {
    if previous == cookie {
        return Ok(());
    }
    let _guard = ACCOUNT_LOCK.lock().map_err(|e| e.to_string())?;
    if let Some(mut account) = read_account(dir)? {
        if account.cookie == previous {
            account.cookie = cookie.to_owned();
            write_account(dir, &account)?;
        }
    }
    Ok(())
}

pub fn clear(dir: &Path) -> Result<(), String> {
    let _guard = ACCOUNT_LOCK.lock().map_err(|e| e.to_string())?;
    for name in [ACCOUNT_FILE, "quark-account.dpapi.tmp"] {
        match fs::remove_file(dir.join(name)) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(_) => return Err("无法删除本机夸克会话".into()),
        }
    }
    Ok(())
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

#[cfg(not(windows))]
fn dpapi(_: &[u8], _: bool) -> Result<Vec<u8>, String> {
    Err("夸克账号凭证存储需要 Windows".into())
}
