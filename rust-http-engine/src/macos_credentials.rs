use sha2::{Digest, Sha256};
use std::{ffi::c_void, path::Path, ptr, slice};

const SERVICE: &[u8] = b"com.cleardownload.lightly.cloud";
const ITEM_NOT_FOUND: i32 = -25300;
type Item = *mut c_void;

#[link(name = "Security", kind = "framework")]
extern "C" {
    fn SecKeychainFindGenericPassword(
        keychain: Item,
        service_len: u32,
        service: *const u8,
        account_len: u32,
        account: *const u8,
        size: *mut u32,
        data: *mut Item,
        item: *mut Item,
    ) -> i32;
    fn SecKeychainAddGenericPassword(
        keychain: Item,
        service_len: u32,
        service: *const u8,
        account_len: u32,
        account: *const u8,
        size: u32,
        data: *const u8,
        item: *mut Item,
    ) -> i32;
    fn SecKeychainItemModifyAttributesAndData(
        item: Item,
        attributes: Item,
        size: u32,
        data: *const u8,
    ) -> i32;
    fn SecKeychainItemDelete(item: Item) -> i32;
    fn SecKeychainItemFreeContent(attributes: Item, data: Item) -> i32;
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFRelease(object: Item);
}

fn account(dir: &Path) -> Result<String, String> {
    use std::os::unix::ffi::OsStrExt;
    let path = dir.canonicalize().map_err(|_| "无法定位会话目录")?;
    Ok(format!("{:x}", Sha256::digest(path.as_os_str().as_bytes())))
}

fn check(status: i32) -> Result<(), String> {
    if status == 0 {
        return Ok(());
    }
    Err(format!("无法访问 macOS 钥匙串 ({status})"))
}

pub fn read(dir: &Path) -> Result<Option<Vec<u8>>, String> {
    let account = account(dir)?;
    let mut size = 0;
    let mut data = ptr::null_mut();
    let status = unsafe {
        SecKeychainFindGenericPassword(
            ptr::null_mut(),
            SERVICE.len() as u32,
            SERVICE.as_ptr(),
            account.len() as u32,
            account.as_ptr(),
            &mut size,
            &mut data,
            ptr::null_mut(),
        )
    };
    if status == ITEM_NOT_FOUND {
        return Ok(None);
    }
    check(status)?;
    if data.is_null() {
        return Ok(Some(Vec::new()));
    }
    let value = unsafe { slice::from_raw_parts(data.cast::<u8>(), size as usize).to_vec() };
    unsafe { SecKeychainItemFreeContent(ptr::null_mut(), data) };
    Ok(Some(value))
}

pub fn write(dir: &Path, value: Option<&[u8]>) -> Result<(), String> {
    let account = account(dir)?;
    let mut item = ptr::null_mut();
    let status = unsafe {
        SecKeychainFindGenericPassword(
            ptr::null_mut(),
            SERVICE.len() as u32,
            SERVICE.as_ptr(),
            account.len() as u32,
            account.as_ptr(),
            ptr::null_mut(),
            ptr::null_mut(),
            &mut item,
        )
    };
    if status == ITEM_NOT_FOUND {
        return match value {
            Some(bytes) => check(unsafe {
                SecKeychainAddGenericPassword(
                    ptr::null_mut(),
                    SERVICE.len() as u32,
                    SERVICE.as_ptr(),
                    account.len() as u32,
                    account.as_ptr(),
                    bytes.len() as u32,
                    bytes.as_ptr(),
                    ptr::null_mut(),
                )
            }),
            None => Ok(()),
        };
    }
    check(status)?;
    if item.is_null() {
        return Err("钥匙串未返回会话条目".into());
    }
    let status = unsafe {
        let status = match value {
            Some(bytes) => SecKeychainItemModifyAttributesAndData(
                item,
                ptr::null_mut(),
                bytes.len() as u32,
                bytes.as_ptr(),
            ),
            None => SecKeychainItemDelete(item),
        };
        CFRelease(item);
        status
    };
    check(status)
}
