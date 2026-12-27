//! Exact `#[repr(C)]` Rust bindings and lock-free helpers for `onepluspad-2pro-macos`
//! v1.0.0 TurnipMetal ccfdb606 gpu_abi.h. The Cargo feature keeps its original name.
//!
//! Every struct size is proven at compile time against `gpu_abi.h`'s `static_assert`s.

use core::mem::size_of;
use core::sync::atomic::{AtomicU32, AtomicU64, Ordering};

use crate::abi::AbiWirePod;

/// `IOServiceOpen` open type for v0.16.0+ `Sm8750Gpu/core/` (`AGXDeviceUserClient`).
pub const GPU_ABI_VERSION: u32 = 2;
pub const GPU_OPEN_TYPE: u32 = 0x4133_0000 | GPU_ABI_VERSION;
/// Maximum inline `IOConnectCallStructMethod` input payload bytes (`GpuMaxInput`).
pub const GPU_MAX_INPUT: usize = 4096;
/// Read-only shared status page mapped automatically by the kernel at open (`GpuPageBytes`).
pub const GPU_PAGE_BYTES: usize = 16384;
/// Number of 64-bit timeline/fault slots in `GpuPage` (`(16384 - 64) / 8 = 2040`).
pub const GPU_PAGE_SLOTS: usize = (GPU_PAGE_BYTES - 64) / 8;
/// Maximum `(GpuIb + GpuSurfaceUse + GpuPoint)` 16-byte items in one `GpuMethodSubmit` (`255`).
pub const GPU_MAX_SUBMIT_ITEMS: usize = (GPU_MAX_INPUT - size_of::<GpuSubmit>()) / size_of::<GpuIb>();

pub mod method {
    pub const INFO: u32 = 0;
    pub const BO_CREATE: u32 = 1;
    pub const BO_STATE: u32 = 2;
    pub const QUEUE_CREATE: u32 = 3;
    pub const EVENT_CREATE: u32 = 4;
    pub const EVENT_EXPORT: u32 = 5;
    pub const EVENT_SIGNAL: u32 = 6;
    pub const SUBMIT: u32 = 7;
    pub const WAIT: u32 = 8;
    pub const CLOSE: u32 = 9;
    pub const WINDOW: u32 = 10;
    pub const WINDOW_IMAGE: u32 = 11;
    pub const BIND: u32 = 12;
    pub const COUNT: u32 = 13;
}

pub mod info_flags {
    /// `GpuBoCached` is available (always set on A830 with hardware IO-coherency).
    pub const CACHED: u32 = 1;
    pub const RAY_TRACING: u32 = 2;
}

pub mod bo_source {
    pub const NEW: u32 = 0;
    pub const SURFACE: u32 = 1;
    pub const PAGES: u32 = 2;
}

pub mod bo_flags {
    pub const CACHED: u32 = 1;
    pub const NO_CPU: u32 = 2;
    pub const GPU_READ_ONLY: u32 = 4;
    pub const UNBACKED: u32 = 8;
    pub const SPARSE: u32 = 16;
}

pub mod bo_state {
    pub const KEEP: u32 = 0;
    pub const VOLATILE: u32 = 1;
    pub const EMPTY: u32 = 2;
}

pub mod ib_flags {
    /// Marks the beginning of a command buffer (first packet sets CP thread state).
    pub const BEGINS: u32 = 1;
}

pub mod surface_access {
    pub const READ: u32 = 1;
    pub const WRITE: u32 = 2;
}

pub mod wait_flags {
    pub const ANY: u32 = 1;
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuHandle {
    pub handle: u64,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuPort {
    pub name: u32,
    pub zero: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuPoint {
    pub handle: u64,
    pub value: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct GpuPage {
    pub lost: u32,
    pub zero: u32,
    pub clock_zero: u64,
    pub reserved: [u64; 6],
    pub slots: [u64; GPU_PAGE_SLOTS],
}

impl Default for GpuPage {
    fn default() -> Self {
        Self {
            lost: 0,
            zero: 0,
            clock_zero: 0,
            reserved: [0; 6],
            slots: [0; GPU_PAGE_SLOTS],
        }
    }
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuInfo {
    pub chip_id: u32,
    pub flags: u32,
    pub page: u64,
    pub gmem_base: u64,
    pub uche_trap_base: u64,
    pub gmem_bytes: u32,
    pub highest_bank_bit: u32,
    pub ubwc_swizzle: u32,
    pub ubwc_version: u32,
    pub macrotile_mode: u32,
    pub cores: u32,
    pub max_bo_bytes: u64,
    pub budget_bytes: u64,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuBoCreate {
    pub object: u64,
    pub bytes: u64,
    pub source: u32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuBoCreated {
    pub handle: u64,
    pub iova: u64,
    pub cpu: u64,
    pub bytes: u64,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuBoState {
    pub handle: u64,
    pub state: u32,
    pub zero: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuQueueCreated {
    pub handle: u64,
    pub value_slot: u32,
    pub fault_slot: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuEventCreate {
    pub initial: u64,
    pub port: u32,
    pub zero: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuEventCreated {
    pub handle: u64,
    pub value_slot: u32,
    pub zero: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuSubmit {
    pub queue: u64,
    pub ibs: u16,
    pub surfaces: u16,
    pub waits: u16,
    pub signals: u16,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuIb {
    pub iova: u64,
    pub dwords: u32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuSurfaceUse {
    pub bo: u64,
    pub access: u32,
    pub zero: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuSubmitted {
    pub value: u64,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuWait {
    pub deadline: u64,
    pub count: u32,
    pub flags: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuWindow {
    pub id: u32,
    pub mode: u32,
    pub width: u32,
    pub height: u32,
}

#[repr(C)]
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct GpuWindowImage {
    pub id: u32,
    pub index: u32,
    pub width: u32,
    pub height: u32,
    pub surface: u32,
    pub zero: u32,
}

// Compile-time layout proofs matching `TurnipMetal gpu_abi.h`.
const _: () = {
    assert!(size_of::<GpuPage>() == GPU_PAGE_BYTES);
    assert!(size_of::<GpuHandle>() == 8);
    assert!(size_of::<GpuPort>() == 8);
    assert!(size_of::<GpuPoint>() == 16);
    assert!(size_of::<GpuInfo>() == 72);
    assert!(size_of::<GpuBoCreate>() == 24);
    assert!(size_of::<GpuBoCreated>() == 32);
    assert!(size_of::<GpuBoState>() == 16);
    assert!(size_of::<GpuQueueCreated>() == 16);
    assert!(size_of::<GpuEventCreate>() == 16);
    assert!(size_of::<GpuEventCreated>() == 16);
    assert!(size_of::<GpuSubmit>() == 16);
    assert!(size_of::<GpuIb>() == 16);
    assert!(size_of::<GpuSurfaceUse>() == 16);
    assert!(size_of::<GpuSubmitted>() == 8);
    assert!(size_of::<GpuWait>() == 16);
    assert!(size_of::<GpuWindow>() == 16);
    assert!(size_of::<GpuWindowImage>() == 24);
};

unsafe impl AbiWirePod for GpuHandle {}
unsafe impl AbiWirePod for GpuPort {}
unsafe impl AbiWirePod for GpuPoint {}
unsafe impl AbiWirePod for GpuInfo {}
unsafe impl AbiWirePod for GpuBoCreate {}
unsafe impl AbiWirePod for GpuBoCreated {}
unsafe impl AbiWirePod for GpuBoState {}
unsafe impl AbiWirePod for GpuQueueCreated {}
unsafe impl AbiWirePod for GpuEventCreate {}
unsafe impl AbiWirePod for GpuEventCreated {}
unsafe impl AbiWirePod for GpuSubmit {}
unsafe impl AbiWirePod for GpuIb {}
unsafe impl AbiWirePod for GpuSurfaceUse {}
unsafe impl AbiWirePod for GpuSubmitted {}
unsafe impl AbiWirePod for GpuWait {}
unsafe impl AbiWirePod for GpuWindow {}
unsafe impl AbiWirePod for GpuWindowImage {}

/// Per-device runtime state for the v0.16.0+ `gpu_abi.h` (`0x4133`) backend path.
#[derive(Debug, Clone, Copy)]
pub struct GpuV16State {
    pub page_ptr: usize,
    pub queue_handle: u64,
    pub value_slot: u32,
    pub fault_slot: u32,
    pub last_fault_value: u64,
}

/// Lock-free read of `GpuPage::lost`.
#[inline]
pub fn page_is_lost(page_ptr: usize) -> bool {
    if page_ptr == 0 {
        return true;
    }
    // SAFETY: `page_ptr` is the kernel-mapped 16 KiB RO `GpuPage` alive for the connection.
    unsafe {
        let p = page_ptr as *const GpuPage;
        (&*(&(*p).lost as *const u32 as *const AtomicU32)).load(Ordering::Acquire) != 0
    }
}

/// Lock-free read of `GpuPage::clock_zero`.
#[inline]
pub fn page_clock_zero(page_ptr: usize) -> u64 {
    if page_ptr == 0 {
        return 0;
    }
    unsafe {
        let p = page_ptr as *const GpuPage;
        (&*(&(*p).clock_zero as *const u64 as *const AtomicU64)).load(Ordering::Acquire)
    }
}

/// Lock-free read of `GpuPage::slots[slot]`.
#[inline]
pub fn page_slot_load(page_ptr: usize, slot: u32) -> u64 {
    if page_ptr == 0 || (slot as usize) >= GPU_PAGE_SLOTS {
        return 0;
    }
    unsafe {
        let p = page_ptr as *const GpuPage;
        let slot_ptr = (*p).slots.as_ptr().add(slot as usize) as *const AtomicU64;
        (*slot_ptr).load(Ordering::Acquire)
    }
}

/// Returns true iff `word0` is a PM4 Type-7 `CP_THREAD_CONTROL` (opcode 23 = 0x17) header.
#[inline]
pub const fn is_cp_thread_control_hdr(word0: u32) -> bool {
    // Type-7 packet: bits [31:28] == 0x7, opcode in bits [22:16] == 23 (0x17).
    (word0 & 0xF07F_0000) == 0x7017_0000
}

/// Lock-free spin window before entering `GpuMethodWait` (~20 us at 24 MHz = 480 ticks,
/// matching TurnipMetal `queue.cc:79` so sub-20 us jobs avoid kernel interrupt wake-up cost).
pub const WAIT_SPIN_TICKS: u64 = 480;

/// Current `mach_absolute_time()` tick counter (24 MHz on Apple Silicon / erhai).
#[cfg(target_os = "macos")]
#[inline]
pub fn mach_now_ticks() -> u64 {
    unsafe extern "C" {
        fn mach_absolute_time() -> u64;
    }
    unsafe { mach_absolute_time() }
}

#[cfg(not(target_os = "macos"))]
#[inline]
pub fn mach_now_ticks() -> u64 {
    0
}

/// Converts a relative timeout in nanoseconds to an absolute `mach_absolute_time()` deadline.
#[cfg(target_os = "macos")]
pub fn deadline_from_timeout_ns(timeout_ns: u64) -> u64 {
    if timeout_ns == u64::MAX {
        return u64::MAX;
    }
    #[repr(C)]
    #[derive(Default)]
    struct MachTimebaseInfo {
        numer: u32,
        denom: u32,
    }
    unsafe extern "C" {
        fn mach_timebase_info(info: *mut MachTimebaseInfo) -> i32;
    }
    let now = mach_now_ticks();
    if timeout_ns == 0 {
        return now;
    }
    let mut tb = MachTimebaseInfo::default();
    let (numer, denom) = if unsafe { mach_timebase_info(&mut tb) } == 0 && tb.numer != 0 && tb.denom != 0 {
        (u128::from(tb.numer), u128::from(tb.denom))
    } else {
        // Apple Silicon / erhai default: 24 MHz (125 / 3 ns per tick).
        (125u128, 3u128)
    };
    let delta_ticks = (u128::from(timeout_ns).saturating_mul(denom) + numer - 1) / numer;
    let delta_u64 = u64::try_from(delta_ticks).unwrap_or(u64::MAX);
    now.saturating_add(delta_u64)
}

#[cfg(not(target_os = "macos"))]
pub fn deadline_from_timeout_ns(timeout_ns: u64) -> u64 {
    timeout_ns
}

#[test]
fn turnipmetal_v2_open_and_layout() {
    assert_eq!(GPU_OPEN_TYPE, 0x4133_0002);
    assert_eq!(method::WINDOW_IMAGE, 11);
    assert_eq!(method::BIND, 12);
    assert_eq!(method::COUNT, 13);
    assert_eq!(core::mem::offset_of!(GpuInfo, cores), 52);
    assert_eq!(core::mem::offset_of!(GpuInfo, max_bo_bytes), 56);
}
