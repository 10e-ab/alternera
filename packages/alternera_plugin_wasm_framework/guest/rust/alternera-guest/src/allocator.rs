use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicBool, Ordering};

static REFUSED: AtomicBool = AtomicBool::new(false);

/// The global allocator [`export!`](crate::export!) installs: the system
/// allocator, noting when it refuses an allocation.
///
/// Once any allocation was refused, the reply is "allocation refused"
/// whatever `run` returns, and `alternera_allocation_refused` answers 1, so
/// the step fails with `memory_limit` even when the module carried on or
/// trapped after it (Rust aborts on most refusals; `try_reserve` and the
/// like return an error instead).
pub struct Allocator;

unsafe impl GlobalAlloc for Allocator {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        noted(unsafe { System.alloc(layout) })
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        noted(unsafe { System.alloc_zeroed(layout) })
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        noted(unsafe { System.realloc(ptr, layout, new_size) })
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }
}

fn noted(ptr: *mut u8) -> *mut u8 {
    if ptr.is_null() {
        note_refused();
    }
    ptr
}

/// Whether an allocation was refused during this call.
pub fn allocation_refused() -> bool {
    REFUSED.load(Ordering::Relaxed)
}

pub(crate) fn note_refused() {
    REFUSED.store(true, Ordering::Relaxed);
}
