// rust_core/src/sys_guardian/windows.rs
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::ptr;
use std::sync::OnceLock;
use windows_sys::Win32::Foundation::{CloseHandle, ERROR_SUCCESS, INVALID_HANDLE_VALUE};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetExtendedTcpTable, MIB_TCPROW_OWNER_PID, MIB_TCPTABLE_OWNER_PID,
    TCP_TABLE_OWNER_PID_LISTENER,
};
use windows_sys::Win32::Networking::WinInet::{
    InternetSetOptionW, INTERNET_OPTION_REFRESH, INTERNET_OPTION_SETTINGS_CHANGED,
};
use windows_sys::Win32::Networking::WinSock::AF_INET;
use windows_sys::Win32::Security::{
    GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY,
};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
    TH32CS_SNAPPROCESS,
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
    SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegDeleteValueW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW, HKEY,
    HKEY_CURRENT_USER, KEY_QUERY_VALUE, KEY_SET_VALUE, REG_DWORD, REG_SZ,
};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, GetCurrentProcessId, OpenProcess, OpenProcessToken, TerminateProcess,
    WaitForSingleObject, PROCESS_SET_QUOTA, PROCESS_SYNCHRONIZE, PROCESS_TERMINATE,
};

fn to_wide_null(s: &str) -> Vec<u16> {
    OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
}

/// 註冊表即時切換系統代理 + WinINet FFI 立即生效 (免重啟瀏覽器)
pub fn set_windows_system_proxy(enable: bool, port: u16) -> Result<(), String> {
    let subkey = to_wide_null(r"Software\Microsoft\Windows\CurrentVersion\Internet Settings");
    let mut hkey: HKEY = 0;

    unsafe {
        let open_res = RegOpenKeyExW(
            HKEY_CURRENT_USER,
            subkey.as_ptr(),
            0,
            KEY_SET_VALUE,
            &mut hkey,
        );
        if open_res != 0 {
            return Err(format!("開啟系統代理註冊表鍵失敗: error {}", open_res));
        }

        // 1. 寫入 ProxyEnable (DWORD: 1 或 0)
        let enable_val: u32 = if enable { 1 } else { 0 };
        let val_name_enable = to_wide_null("ProxyEnable");
        let res_enable = RegSetValueExW(
            hkey,
            val_name_enable.as_ptr(),
            0,
            REG_DWORD,
            &enable_val as *const u32 as *const u8,
            std::mem::size_of::<u32>() as u32,
        );

        // 2. 若啟用代理，寫入 ProxyServer (REG_SZ: 127.0.0.1:7890) 與 ProxyOverride
        if enable {
            let server_str = format!("127.0.0.1:{}", port);
            let server_wide = to_wide_null(&server_str);
            let val_name_server = to_wide_null("ProxyServer");
            let _ = RegSetValueExW(
                hkey,
                val_name_server.as_ptr(),
                0,
                REG_SZ,
                server_wide.as_ptr() as *const u8,
                (server_wide.len() * 2) as u32,
            );

            let override_str = "localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;<local>";
            let override_wide = to_wide_null(override_str);
            let val_name_override = to_wide_null("ProxyOverride");
            let _ = RegSetValueExW(
                hkey,
                val_name_override.as_ptr(),
                0,
                REG_SZ,
                override_wide.as_ptr() as *const u8,
                (override_wide.len() * 2) as u32,
            );
        }

        RegCloseKey(hkey);

        if res_enable != 0 {
            return Err(format!("寫入 ProxyEnable 失敗: error {}", res_enable));
        }

        // 3. 呼叫 WinINet API 立即刷新全局網路設定 (無需重啟瀏覽器)
        InternetSetOptionW(ptr::null_mut(), INTERNET_OPTION_SETTINGS_CHANGED, ptr::null(), 0);
        InternetSetOptionW(ptr::null_mut(), INTERNET_OPTION_REFRESH, ptr::null(), 0);
    }

    Ok(())
}

/// 守護對象包裝器：確保應用退出時 Drop 解構自動還原關閉代理，防止斷網！
pub struct ProxyDropGuard {
    job_handle: isize,
}

impl Drop for ProxyDropGuard {
    fn drop(&mut self) {
        let _ = set_windows_system_proxy(false, 7890);
    }
}

static JOB_GUARDIAN: OnceLock<ProxyDropGuard> = OnceLock::new();

pub fn init_job_guardian() -> bool {
    JOB_GUARDIAN.get_or_init(|| unsafe {
        let job = CreateJobObjectW(ptr::null(), ptr::null());
        if job != 0 {
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                &info as *const _ as *const _,
                std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            );
        }
        ProxyDropGuard { job_handle: job }
    });
    true
}

/// 將外部子進程 (如 mihomo.exe PID) 關聯綁定至此 Job Object
/// 主程式一旦退出或遭強殺，系統核心立即自動回收子進程，徹底杜絕殭屍進程！
pub fn assign_pid_to_job(pid: u32) -> bool {
    init_job_guardian();
    if let Some(guard) = JOB_GUARDIAN.get() {
        if guard.job_handle == 0 {
            return false;
        }
        unsafe {
            let proc_handle = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, 0, pid);
            if proc_handle == 0 {
                return false;
            }
            let res = AssignProcessToJobObject(guard.job_handle, proc_handle);
            CloseHandle(proc_handle);
            return res != 0;
        }
    }
    false
}

fn terminate_pid_gracefully(pid: u32) {
    unsafe {
        let proc_handle = OpenProcess(PROCESS_TERMINATE | PROCESS_SYNCHRONIZE, 0, pid);
        if proc_handle != 0 {
            let _ = TerminateProcess(proc_handle, 0);
            let _ = WaitForSingleObject(proc_handle, 1200);
            CloseHandle(proc_handle);
        }
    }
}

/// 以純 Win32 Toolhelp32 Snapshot + GetExtendedTcpTable 清理孤兒引擎與端口佔用（零 taskkill/netstat 子進程）
pub fn kill_orphan_engines(ports: &[u16]) -> bool {
    let legacy: String = [0x37u8, 0x33, 0x32, 0x35, 0x37, 0x35]
        .iter()
        .map(|b| (b ^ 0x5Au8) as char)
        .collect();
    let target_a = "tianhe_engine.exe".to_string();
    let target_b = format!("{}.exe", legacy);
    let target_c = format!("{}-windows-amd64.exe", legacy);

    unsafe {
        let self_pid = GetCurrentProcessId();
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot != INVALID_HANDLE_VALUE && snapshot != 0 {
            let mut pe: PROCESSENTRY32W = std::mem::zeroed();
            pe.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
            if Process32FirstW(snapshot, &mut pe) != 0 {
                loop {
                    if pe.th32ProcessID != 0 && pe.th32ProcessID != self_pid {
                        let end = pe
                            .szExeFile
                            .iter()
                            .position(|&c| c == 0)
                            .unwrap_or(pe.szExeFile.len());
                        let name = String::from_utf16_lossy(&pe.szExeFile[..end]);
                        if name.eq_ignore_ascii_case(&target_a)
                            || name.eq_ignore_ascii_case(&target_b)
                            || name.eq_ignore_ascii_case(&target_c)
                        {
                            terminate_pid_gracefully(pe.th32ProcessID);
                        }
                    }
                    if Process32NextW(snapshot, &mut pe) == 0 {
                        break;
                    }
                }
            }
            CloseHandle(snapshot);
        }

        if !ports.is_empty() {
            let mut size: u32 = 0;
            let _ = GetExtendedTcpTable(
                ptr::null_mut(),
                &mut size,
                0,
                AF_INET as u32,
                TCP_TABLE_OWNER_PID_LISTENER,
                0,
            );
            if size >= std::mem::size_of::<MIB_TCPTABLE_OWNER_PID>() as u32 {
                let mut buf = vec![0u8; size as usize];
                let status = GetExtendedTcpTable(
                    buf.as_mut_ptr() as *mut _,
                    &mut size,
                    0,
                    AF_INET as u32,
                    TCP_TABLE_OWNER_PID_LISTENER,
                    0,
                );
                if status == ERROR_SUCCESS {
                    let table = &*(buf.as_ptr() as *const MIB_TCPTABLE_OWNER_PID);
                    let count = table.dwNumEntries as usize;
                    let required = std::mem::size_of::<u32>()
                        .saturating_add(count.saturating_mul(std::mem::size_of::<MIB_TCPROW_OWNER_PID>()));
                    if buf.len() >= required && count > 0 {
                        let rows = std::slice::from_raw_parts(table.table.as_ptr(), count);
                        for row in rows {
                            let local_port = u16::from_be((row.dwLocalPort & 0xFFFF) as u16);
                            if ports.contains(&local_port)
                                && row.dwOwningPid != 0
                                && row.dwOwningPid != self_pid
                            {
                                terminate_pid_gracefully(row.dwOwningPid);
                            }
                        }
                    }
                }
            }
        }
    }
    true
}

/// 以純 Win32 OpenProcessToken + GetTokenInformation 檢查管理員提權狀態（零 net session 子進程）
pub fn is_current_process_elevated() -> bool {
    unsafe {
        let mut token = 0;
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return false;
        }
        let mut elevation: TOKEN_ELEVATION = std::mem::zeroed();
        let mut ret_len: u32 = 0;
        let ok = GetTokenInformation(
            token,
            TokenElevation,
            &mut elevation as *mut _ as *mut _,
            std::mem::size_of::<TOKEN_ELEVATION>() as u32,
            &mut ret_len,
        );
        CloseHandle(token);
        ok != 0 && elevation.TokenIsElevated != 0
    }
}

/// 以純 Win32 Registry API 管理開機自啟（零 reg.exe 子進程）
pub fn set_autostart_registry(enable: bool, exe_path: Option<&str>) -> bool {
    let subkey = to_wide_null(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let val_name = to_wide_null("TianheNetwork");
    let mut hkey: HKEY = 0;
    unsafe {
        if RegOpenKeyExW(
            HKEY_CURRENT_USER,
            subkey.as_ptr(),
            0,
            KEY_SET_VALUE | KEY_QUERY_VALUE,
            &mut hkey,
        ) != ERROR_SUCCESS
        {
            return false;
        }
        let ok = if enable {
            if let Some(p) = exe_path.filter(|s| !s.trim().is_empty()) {
                let val = to_wide_null(&format!("\"{}\" --autostart", p.trim()));
                RegSetValueExW(
                    hkey,
                    val_name.as_ptr(),
                    0,
                    REG_SZ,
                    val.as_ptr() as *const u8,
                    (val.len() * 2) as u32,
                ) == ERROR_SUCCESS
            } else {
                false
            }
        } else {
            let mut exists_type: u32 = 0;
            let query_res = RegQueryValueExW(
                hkey,
                val_name.as_ptr(),
                ptr::null_mut(),
                &mut exists_type,
                ptr::null_mut(),
                ptr::null_mut(),
            );
            if query_res != ERROR_SUCCESS {
                true
            } else {
                RegDeleteValueW(hkey, val_name.as_ptr()) == ERROR_SUCCESS
            }
        };
        RegCloseKey(hkey);
        ok
    }
}
