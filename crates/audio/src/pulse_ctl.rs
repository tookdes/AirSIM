//! Unmute our playback stream. Ubuntu Touch stream-restore can hand new
//! sink-inputs a muted state.

use libc::{c_char, c_int, c_void};
use std::ffi::{CStr, CString};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

#[repr(C)]
struct PaMainloop {
    _p: [u8; 0],
}
#[repr(C)]
struct PaMainloopApi {
    _p: [u8; 0],
}
#[repr(C)]
struct PaContext {
    _p: [u8; 0],
}
#[repr(C)]
struct PaOperation {
    _p: [u8; 0],
}
#[repr(C)]
struct PaCVolume {
    channels: u8,
    values: [u32; 32],
}
#[repr(C)]
struct SinkInputInfo {
    index: u32,
    name: *const c_char,
}

type SuccessCb = Option<unsafe extern "C" fn(*mut PaContext, c_int, *mut c_void)>;
type InfoCb = Option<unsafe extern "C" fn(*mut PaContext, *const SinkInputInfo, c_int, *mut c_void)>;

const PA_CONTEXT_READY: c_int = 4;
const PA_OPERATION_RUNNING: c_int = 0;
const PA_VOLUME_NORM: u32 = 0x10000;

extern "C" {
    fn pa_mainloop_new() -> *mut PaMainloop;
    fn pa_mainloop_get_api(m: *mut PaMainloop) -> *mut PaMainloopApi;
    fn pa_mainloop_iterate(m: *mut PaMainloop, block: c_int, retval: *mut c_int) -> c_int;
    fn pa_mainloop_free(m: *mut PaMainloop);
    fn pa_context_new(api: *mut PaMainloopApi, name: *const c_char) -> *mut PaContext;
    fn pa_context_connect(
        c: *mut PaContext,
        server: *const c_char,
        flags: c_int,
        api: *mut c_void,
    ) -> c_int;
    fn pa_context_get_state(c: *mut PaContext) -> c_int;
    fn pa_context_disconnect(c: *mut PaContext);
    fn pa_context_unref(c: *mut PaContext);
    fn pa_context_get_sink_input_info_list(
        c: *mut PaContext,
        cb: InfoCb,
        userdata: *mut c_void,
    ) -> *mut PaOperation;
    fn pa_context_set_sink_input_mute(
        c: *mut PaContext,
        idx: u32,
        mute: c_int,
        cb: SuccessCb,
        userdata: *mut c_void,
    ) -> *mut PaOperation;
    fn pa_context_set_sink_input_volume(
        c: *mut PaContext,
        idx: u32,
        volume: *const PaCVolume,
        cb: SuccessCb,
        userdata: *mut c_void,
    ) -> *mut PaOperation;
    fn pa_operation_get_state(op: *mut PaOperation) -> c_int;
    fn pa_operation_unref(op: *mut PaOperation);
}

unsafe extern "C" fn info_cb(
    c: *mut PaContext,
    i: *const SinkInputInfo,
    eol: c_int,
    userdata: *mut c_void,
) {
    if eol != 0 || i.is_null() || userdata.is_null() {
        return;
    }
    let target = CStr::from_ptr(userdata as *const c_char);
    let info = &*i;
    if info.name.is_null() {
        return;
    }
    let name = CStr::from_ptr(info.name);
    if name == target {
        let idx = info.index;
        let op = pa_context_set_sink_input_mute(c, idx, 0, None, std::ptr::null_mut());
        if !op.is_null() {
            pa_operation_unref(op);
        }
        let vol = PaCVolume {
            channels: 1,
            values: [PA_VOLUME_NORM; 32],
        };
        let op2 = pa_context_set_sink_input_volume(c, idx, &vol, None, std::ptr::null_mut());
        if !op2.is_null() {
            pa_operation_unref(op2);
        }
        eprintln!(
            "[audio] unmuted sink-input #{idx} ({})",
            name.to_string_lossy()
        );
    }
}

pub fn unmute_once(stream_name: &str) {
    unsafe {
        let ml = pa_mainloop_new();
        if ml.is_null() {
            return;
        }
        let api = pa_mainloop_get_api(ml);
        let cname = match CString::new("AirSIM-ctl") {
            Ok(v) => v,
            Err(_) => {
                pa_mainloop_free(ml);
                return;
            }
        };
        let ctx = pa_context_new(api, cname.as_ptr());
        if ctx.is_null() {
            pa_mainloop_free(ml);
            return;
        }
        pa_context_connect(ctx, std::ptr::null(), 0, std::ptr::null_mut());
        let mut rv = 0;
        let start = Instant::now();
        while pa_context_get_state(ctx) != PA_CONTEXT_READY
            && start.elapsed() < Duration::from_millis(1200)
        {
            pa_mainloop_iterate(ml, 0, &mut rv);
            thread::sleep(Duration::from_millis(10));
        }
        if pa_context_get_state(ctx) == PA_CONTEXT_READY {
            if let Ok(target) = CString::new(stream_name) {
                let op = pa_context_get_sink_input_info_list(
                    ctx,
                    Some(info_cb),
                    target.as_ptr() as *mut c_void,
                );
                if !op.is_null() {
                    let s2 = Instant::now();
                    while pa_operation_get_state(op) == PA_OPERATION_RUNNING
                        && s2.elapsed() < Duration::from_millis(800)
                    {
                        pa_mainloop_iterate(ml, 0, &mut rv);
                        thread::sleep(Duration::from_millis(5));
                    }
                    pa_operation_unref(op);
                }
                let _ = &target;
            }
        }
        pa_context_disconnect(ctx);
        pa_context_unref(ctx);
        pa_mainloop_free(ml);
    }
}

pub fn spawn_unmute_watcher(stream_name: String, running: Arc<AtomicBool>) {
    thread::spawn(move || {
        for delay in [150u64, 300, 600, 1000, 1500, 2500, 4000, 7000] {
            if !running.load(Ordering::SeqCst) {
                break;
            }
            thread::sleep(Duration::from_millis(delay));
            if !running.load(Ordering::SeqCst) {
                break;
            }
            unmute_once(&stream_name);
        }
    });
}
