//! 加密与凭据存储
//! - cc-bar 自己保存的账号凭据用 DPAPI（CryptProtectData，绑定当前 Windows 用户）加密后写文件
//! - 读写 Windows 凭据管理器（agy 在 Windows 上用 go-keyring 存登录信息）

use std::ffi::c_void;

use windows::core::{PCWSTR, PWSTR};
use windows::Win32::Foundation::{HLOCAL, LocalFree, FILETIME};
use windows::Win32::Security::Credentials::*;
use windows::Win32::Security::Cryptography::*;

use crate::util::wide;

const ENTROPY: &[u8] = b"cc-bar.secret.v1";

fn blob(data: &[u8]) -> CRYPT_INTEGER_BLOB {
    CRYPT_INTEGER_BLOB { cbData: data.len() as u32, pbData: data.as_ptr() as *mut u8 }
}

unsafe fn take(out: CRYPT_INTEGER_BLOB) -> Vec<u8> {
    let v = std::slice::from_raw_parts(out.pbData, out.cbData as usize).to_vec();
    let _ = LocalFree(Some(HLOCAL(out.pbData as *mut c_void)));
    v
}

pub fn protect(data: &[u8]) -> Option<Vec<u8>> {
    unsafe {
        let input = blob(data);
        let entropy = blob(ENTROPY);
        let mut out = CRYPT_INTEGER_BLOB::default();
        CryptProtectData(&input, PCWSTR::null(), Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out).ok()?;
        Some(take(out))
    }
}

pub fn unprotect(data: &[u8]) -> Option<Vec<u8>> {
    unsafe {
        let input = blob(data);
        let entropy = blob(ENTROPY);
        let mut out = CRYPT_INTEGER_BLOB::default();
        CryptUnprotectData(&input, None, Some(&entropy), None, None, CRYPTPROTECT_UI_FORBIDDEN, &mut out).ok()?;
        Some(take(out))
    }
}

pub fn random_bytes(buf: &mut [u8]) {
    unsafe {
        let _ = BCryptGenRandom(None, buf, BCRYPT_USE_SYSTEM_PREFERRED_RNG);
    }
}

/// 读取凭据管理器中的普通凭据（返回原始字节）
pub fn cred_read(target: &str) -> Option<Vec<u8>> {
    unsafe {
        let t = wide(target);
        let mut p: *mut CREDENTIALW = std::ptr::null_mut();
        CredReadW(PCWSTR(t.as_ptr()), CRED_TYPE_GENERIC, None, &mut p).ok()?;
        let c = &*p;
        let v = std::slice::from_raw_parts(c.CredentialBlob, c.CredentialBlobSize as usize).to_vec();
        CredFree(p as *const c_void);
        Some(v)
    }
}

/// 读取凭据的用户名
pub fn cred_user(target: &str) -> Option<String> {
    unsafe {
        let t = wide(target);
        let mut p: *mut CREDENTIALW = std::ptr::null_mut();
        CredReadW(PCWSTR(t.as_ptr()), CRED_TYPE_GENERIC, None, &mut p).ok()?;
        let user = (*p).UserName.to_string().ok();
        CredFree(p as *const c_void);
        user
    }
}

pub fn cred_write(target: &str, user: &str, data: &[u8]) -> bool {
    unsafe {
        let mut t = wide(target);
        let mut u = wide(user);
        let cred = CREDENTIALW {
            Flags: CRED_FLAGS(0),
            Type: CRED_TYPE_GENERIC,
            TargetName: PWSTR(t.as_mut_ptr()),
            Comment: PWSTR::null(),
            LastWritten: FILETIME::default(),
            CredentialBlobSize: data.len() as u32,
            CredentialBlob: data.as_ptr() as *mut u8,
            Persist: CRED_PERSIST_LOCAL_MACHINE,
            AttributeCount: 0,
            Attributes: std::ptr::null_mut(),
            TargetAlias: PWSTR::null(),
            UserName: PWSTR(u.as_mut_ptr()),
        };
        CredWriteW(&cred, 0).is_ok()
    }
}
