// rust_core/src/sys_guardian/mod.rs
#[cfg(target_os = "windows")]
pub mod windows;

pub struct SysGuardian;

impl SysGuardian {
    /// 設定作業系統全域代理 (Windows 耗時 < 1ms)
    pub fn set_system_proxy(enable: bool, port: u16) -> Result<(), String> {
        #[cfg(target_os = "windows")]
        {
            windows::set_windows_system_proxy(enable, port)
        }
        #[cfg(not(target_os = "windows"))]
        {
            let _ = (enable, port);
            Ok(())
        }
    }

    /// 綁定系統級進程防殭屍守護 (Windows Job Object)
    pub fn ensure_process_guardian() -> bool {
        #[cfg(target_os = "windows")]
        {
            windows::init_job_guardian()
        }
        #[cfg(not(target_os = "windows"))]
        {
            true
        }
    }

    /// 綁定特定子進程 PID 至 Job Object
    pub fn assign_process_to_job(pid: u32) -> bool {
        #[cfg(target_os = "windows")]
        {
            windows::assign_pid_to_job(pid)
        }
        #[cfg(not(target_os = "windows"))]
        {
            let _ = pid;
            true
        }
    }

    /// 清理孤兒核心進程與被佔用的本地控制/代理端口 (Win32 Toolhelp32 + IP Helper)
    pub fn kill_orphan_engines(ports: &[u16]) -> bool {
        #[cfg(target_os = "windows")]
        {
            windows::kill_orphan_engines(ports)
        }
        #[cfg(not(target_os = "windows"))]
        {
            let _ = ports;
            true
        }
    }

    /// 檢查當前進程是否擁有管理員權限 (Win32 TokenElevation)
    pub fn is_elevated() -> bool {
        #[cfg(target_os = "windows")]
        {
            windows::is_current_process_elevated()
        }
        #[cfg(not(target_os = "windows"))]
        {
            false
        }
    }

    /// 設定開機自啟註冊表項 (Win32 RegSetValueExW / RegDeleteValueW)
    pub fn set_autostart(enable: bool, exe_path: Option<&str>) -> bool {
        #[cfg(target_os = "windows")]
        {
            windows::set_autostart_registry(enable, exe_path)
        }
        #[cfg(not(target_os = "windows"))]
        {
            let _ = (enable, exe_path);
            false
        }
    }
}
