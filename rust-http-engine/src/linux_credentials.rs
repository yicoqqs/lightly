use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::fs;
use std::io::{ErrorKind, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::ptr::{null, null_mut};

const SYNC_ID: &str = "ffffffffffffffffffffffffffffffff";
const KEYRING_ERROR: &str = "无法访问系统密钥环，请确认密钥环服务已运行并解锁";

// Link the runtime soname shipped on Ubuntu; no libsecret headers are needed.
#[link(name = "libsecret-1.so.0", kind = "dylib", modifiers = "+verbatim")]
extern "C" {
    fn secret_schema_new(name: *const c_char, flags: c_int, ...) -> *mut c_void;
    fn secret_schema_unref(schema: *mut c_void);
    fn secret_password_lookup_sync(
        schema: *const c_void,
        cancellable: *mut c_void,
        error: *mut *mut c_void,
        ...
    ) -> *mut c_char;
    fn secret_password_store_sync(
        schema: *const c_void,
        collection: *const c_char,
        label: *const c_char,
        password: *const c_char,
        cancellable: *mut c_void,
        error: *mut *mut c_void,
        ...
    ) -> c_int;
    fn secret_password_free(password: *mut c_char);
}

#[link(name = "glib-2.0")]
extern "C" {
    fn g_error_free(error: *mut c_void);
}

struct Schema(*mut c_void);

impl Schema {
    fn new() -> Result<Self, String> {
        const STRING_ATTRIBUTE: c_int = 0;
        // Attribute names and values are NUL-terminated for the libsecret ABI.
        let schema = unsafe {
            secret_schema_new(
                c"io.lightlyapp.lightly.Credentials".as_ptr(),
                0,
                c"profile".as_ptr(),
                STRING_ATTRIBUTE,
                c"kind".as_ptr(),
                STRING_ATTRIBUTE,
                null::<c_char>(),
            )
        };
        if schema.is_null() {
            return Err(KEYRING_ERROR.into());
        }
        Ok(Self(schema))
    }
}

impl Drop for Schema {
    fn drop(&mut self) {
        unsafe { secret_schema_unref(self.0) }
    }
}

fn profile_key(dir: &Path) -> Result<CString, String> {
    let path = dir.canonicalize().map_err(|_| "无法确定凭据目录")?;
    CString::new(path.to_str().ok_or("无效的凭据目录")?).map_err(|_| "无效的凭据目录".into())
}

pub fn lookup(dir: &Path, kind: &CStr) -> Result<Option<String>, String> {
    let schema = Schema::new()?;
    let profile = profile_key(dir)?;
    let mut error = null_mut();
    let password = unsafe {
        secret_password_lookup_sync(
            schema.0,
            null_mut(),
            &mut error,
            c"profile".as_ptr(),
            profile.as_ptr(),
            c"kind".as_ptr(),
            kind.as_ptr(),
            null::<c_char>(),
        )
    };
    if !error.is_null() {
        unsafe { g_error_free(error) };
        return Err(KEYRING_ERROR.into());
    }
    if password.is_null() {
        return Ok(None);
    }
    let value = unsafe {
        let value = CStr::from_ptr(password).to_str().map(str::to_owned);
        secret_password_free(password);
        value
    };
    value.map(Some).map_err(|_| "密钥环中的凭据格式无效".into())
}

pub fn store(dir: &Path, kind: &CStr, label: &CStr, value: &str) -> Result<(), String> {
    let schema = Schema::new()?;
    let profile = profile_key(dir)?;
    let value = CString::new(value).map_err(|_| "无效的凭据内容")?;
    let mut error = null_mut();
    let stored = unsafe {
        secret_password_store_sync(
            schema.0,
            null(),
            label.as_ptr(),
            value.as_ptr(),
            null_mut(),
            &mut error,
            c"profile".as_ptr(),
            profile.as_ptr(),
            c"kind".as_ptr(),
            kind.as_ptr(),
            null::<c_char>(),
        )
    };
    if !error.is_null() {
        unsafe { g_error_free(error) };
        return Err(KEYRING_ERROR.into());
    }
    if stored == 0 {
        return Err(KEYRING_ERROR.into());
    }
    Ok(())
}

#[derive(Deserialize, Serialize)]
struct Login {
    id: String,
    site: String,
    username: String,
    password: String,
}

fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

fn notify_passwords(dir: &Path) -> Result<(), String> {
    let modified = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|_| "无法获取系统时间")?;
    fs::write(
        dir.join("passwords-changed"),
        modified.as_nanos().to_string(),
    )
    .map_err(|_| "无法通知凭据变更".into())
}

fn disconnected(dir: &Path) -> Result<bool, String> {
    match fs::read(dir.join("sync-config.json")) {
        Ok(data) => {
            let config: Value = serde_json::from_slice(&data).map_err(|_| "无法读取同步配置")?;
            Ok(config["disconnected"] == true && config["clearUserData"] == true)
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(false),
        Err(_) => Err("无法读取同步配置".into()),
    }
}

pub fn browser_credentials(dir: &Path, action: &str) -> Result<Value, String> {
    fs::create_dir_all(dir).map_err(|_| "无法创建凭据目录")?;
    let guard = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join("credential-vault.lock"))
        .map_err(|_| "无法打开凭据锁")?;
    guard.lock().map_err(|_| "无法锁定凭据")?;

    let kind = c"browser";
    let mut records: Vec<Login> = match lookup(dir, kind)? {
        Some(value) => serde_json::from_str(&value).map_err(|_| "密钥环中的凭据格式无效")?,
        None => Vec::new(),
    };
    if action == "list" {
        return Ok(json!(records
            .iter()
            .filter(|login| login.id != SYNC_ID)
            .map(|login| {
                json!({"id": login.id, "site": login.site, "username": login.username})
            })
            .collect::<Vec<_>>()));
    }
    if action == "clear" {
        if !records.is_empty() {
            store(dir, kind, c"Lightly browser credentials", "[]")?;
            notify_passwords(dir)?;
        }
        return Ok(Value::Null);
    }

    let mut input = Vec::new();
    std::io::stdin()
        .take(65_537)
        .read_to_end(&mut input)
        .map_err(|_| "无法读取凭据参数")?;
    if input.len() > 65_536 {
        return Err("凭据参数过长".into());
    }
    let args: Value = serde_json::from_slice(&input).map_err(|_| "无效的凭据参数")?;
    let id = args["id"]
        .as_str()
        .filter(|id| valid_id(id))
        .ok_or("无效的凭据标识")?;
    let index = records.iter().position(|login| login.id == id);
    let notify = id != SYNC_ID;
    match action {
        "read" => return Ok(json!(index.map(|index| &records[index].password))),
        "save" => {
            if disconnected(dir)? {
                return Err("正在清除本机同步数据".into());
            }
            let login: Login = serde_json::from_value(args).map_err(|_| "无效的凭据")?;
            let url = reqwest::Url::parse(&login.site).map_err(|_| "无效的凭据站点")?;
            if !matches!(url.scheme(), "http" | "https")
                || url.origin().ascii_serialization() != login.site
                || login.site.len() > 256
                || login.username.encode_utf16().count() > 513
                || login.password.is_empty()
                || login.password.len() > 2560
                || login.password.contains('\0')
                || login.username.contains('\0')
            {
                return Err("无效的凭据".into());
            }
            if let Some(index) = index {
                records[index] = login;
            } else {
                records.push(login);
            }
        }
        "delete" => {
            let Some(index) = index else {
                return Ok(Value::Null);
            };
            records.remove(index);
        }
        _ => return Err("无效的凭据操作".into()),
    }
    let value = serde_json::to_string(&records).map_err(|_| "无法编码凭据")?;
    store(dir, kind, c"Lightly browser credentials", &value)?;
    if notify {
        notify_passwords(dir)?;
    }
    Ok(Value::Null)
}
