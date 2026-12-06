//! Load management: run heavy jobs at background CPU and disk priority so the app (and the rest of
//! the Mac) stays responsive. Child processes (git) inherit both settings.

pub fn lower() {
    // SAFETY: plain syscalls on our own process; failures are harmless (we just keep normal priority).
    unsafe {
        libc::setpriority(libc::PRIO_PROCESS, 0, 10);
    }
    #[cfg(target_os = "macos")]
    macos_io_utility();
}

#[cfg(target_os = "macos")]
fn macos_io_utility() {
    extern "C" {
        fn setiopolicy_np(
            iotype: libc::c_int,
            scope: libc::c_int,
            policy: libc::c_int,
        ) -> libc::c_int;
    }
    const IOPOL_TYPE_DISK: libc::c_int = 0;
    const IOPOL_SCOPE_PROCESS: libc::c_int = 0;
    const IOPOL_UTILITY: libc::c_int = 4;
    // SAFETY: documented libc call with constant arguments.
    unsafe {
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_UTILITY);
    }
}

/// Worker threads for parallel jobs: half the cores, at least one, so a scan never takes the whole machine.
pub fn default_threads() -> usize {
    std::thread::available_parallelism()
        .map(|n| (n.get() / 2).max(1))
        .unwrap_or(2)
}
