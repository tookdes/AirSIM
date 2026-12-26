//! 8 kHz mono s16le PulseAudio I/O for AirSIM VoWLAN PCM.
//!
//! Capture is 48 kHz stereo (what Pulse on this image actually opens), mixed
//! to mono and downsampled to 160 samples / 20 ms. Playback upsamples the
//! 8 kHz network frames back to 48 kHz stereo.

#![cfg_attr(not(target_os = "linux"), allow(dead_code, unused_imports))]

#[cfg(target_os = "linux")]
mod pulse_ctl;

use libc::{c_int, c_void};
use std::collections::VecDeque;
use std::ffi::CString;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const PA_STREAM_PLAYBACK: i32 = 1;
const PA_STREAM_RECORD: i32 = 2;
const PA_SAMPLE_S16LE: i32 = 3;
const PA_ATTR_UNSET: u32 = u32::MAX;
const PULSE_RATE: u32 = 48_000;
const PULSE_CHANNELS: u8 = 2;
const PCM_RATE: u32 = 8_000;
const FRAME_MS: u32 = 20;
const PCM_SAMPLES: usize = (PCM_RATE as usize) * (FRAME_MS as usize) / 1000; // 160
const PCM_BYTES: usize = PCM_SAMPLES * 2; // 320
const PULSE_SAMPLES: usize = (PULSE_RATE as usize) * (FRAME_MS as usize) / 1000; // 960
const PLAYBACK_STREAM: &str = "AirSIM voice out";
const CAPTURE_STREAM: &str = "AirSIM voice in";

#[repr(C)]
struct PaSampleSpec {
    format: i32,
    rate: u32,
    channels: u8,
    _pad: [u8; 3],
}

#[repr(C)]
struct PaBufferAttr {
    maxlength: u32,
    tlength: u32,
    prebuf: u32,
    minreq: u32,
    fragsize: u32,
}

extern "C" {
    fn pa_simple_new(
        server: *const libc::c_char,
        name: *const libc::c_char,
        dir: c_int,
        dev: *const libc::c_char,
        stream_name: *const libc::c_char,
        ss: *const PaSampleSpec,
        map: *const c_void,
        attr: *const c_void,
        error: *mut c_int,
    ) -> *mut c_void;
    fn pa_simple_free(s: *mut c_void);
    fn pa_simple_read(s: *mut c_void, data: *mut c_void, bytes: usize, error: *mut c_int) -> c_int;
    fn pa_simple_write(
        s: *mut c_void,
        data: *const c_void,
        bytes: usize,
        error: *mut c_int,
    ) -> c_int;
    fn pa_strerror(error: c_int) -> *const libc::c_char;
}

fn playback_spec() -> PaSampleSpec {
    PaSampleSpec {
        format: PA_SAMPLE_S16LE,
        rate: PULSE_RATE,
        channels: PULSE_CHANNELS,
        _pad: [0; 3],
    }
}

fn playback_attr() -> PaBufferAttr {
    let frame = (PULSE_SAMPLES as u32) * (PULSE_CHANNELS as u32) * 2;
    PaBufferAttr {
        maxlength: PA_ATTR_UNSET,
        tlength: frame * 4,
        prebuf: frame,
        minreq: frame,
        fragsize: PA_ATTR_UNSET,
    }
}

fn capture_attr() -> PaBufferAttr {
    let frame = (PULSE_SAMPLES as u32) * (PULSE_CHANNELS as u32) * 2;
    PaBufferAttr {
        maxlength: PA_ATTR_UNSET,
        tlength: PA_ATTR_UNSET,
        prebuf: PA_ATTR_UNSET,
        minreq: PA_ATTR_UNSET,
        fragsize: frame,
    }
}

fn pa_error(error: c_int) -> String {
    unsafe {
        let ptr = pa_strerror(error);
        if ptr.is_null() {
            format!("pulse error {error}")
        } else {
            std::ffi::CStr::from_ptr(ptr).to_string_lossy().into_owned()
        }
    }
}

/// Average 6 consecutive 48 kHz samples into one 8 kHz sample.
pub fn downsample_48k_stereo_to_8k_mono(stereo: &[i16]) -> [i16; PCM_SAMPLES] {
    let mut out = [0i16; PCM_SAMPLES];
    for (i, sample) in out.iter_mut().enumerate() {
        let mut acc = 0i32;
        for j in 0..6 {
            let idx = (i * 6 + j) * 2;
            let left = i32::from(*stereo.get(idx).unwrap_or(&0));
            let right = i32::from(*stereo.get(idx + 1).unwrap_or(&0));
            acc += (left + right) / 2;
        }
        *sample = (acc / 6) as i16;
    }
    out
}

/// Repeat each 8 kHz sample six times and duplicate to stereo.
pub fn upsample_8k_mono_to_48k_stereo(mono: &[i16]) -> Vec<i16> {
    let mut out = vec![0i16; PULSE_SAMPLES * PULSE_CHANNELS as usize];
    for i in 0..PCM_SAMPLES {
        let sample = *mono.get(i).unwrap_or(&0);
        for j in 0..6 {
            let idx = (i * 6 + j) * 2;
            out[idx] = sample;
            out[idx + 1] = sample;
        }
    }
    out
}

pub fn pcm_peak(frame: &[u8]) -> i32 {
    frame
        .as_chunks::<2>()
        .0
        .iter()
        .map(|&c| i16::from_le_bytes(c).unsigned_abs() as i32)
        .max()
        .unwrap_or(0)
}

pub fn silence_frame() -> [u8; PCM_BYTES] {
    [0u8; PCM_BYTES]
}

struct JitterBuffer {
    frames: VecDeque<[u8; PCM_BYTES]>,
    primed: bool,
    last: [u8; PCM_BYTES],
}

impl JitterBuffer {
    fn new() -> Self {
        Self {
            frames: VecDeque::new(),
            primed: false,
            last: [0u8; PCM_BYTES],
        }
    }

    fn push(&mut self, frame: [u8; PCM_BYTES]) {
        self.frames.push_back(frame);
        while self.frames.len() > 12 {
            self.frames.pop_front();
        }
        if !self.primed && self.frames.len() >= 4 {
            self.primed = true;
        }
    }

    fn pop(&mut self) -> [u8; PCM_BYTES] {
        if !self.primed {
            return [0u8; PCM_BYTES];
        }
        if let Some(frame) = self.frames.pop_front() {
            self.last = frame;
            frame
        } else {
            self.last = fade(&self.last);
            self.last
        }
    }
}

fn fade(frame: &[u8; PCM_BYTES]) -> [u8; PCM_BYTES] {
    let mut out = [0u8; PCM_BYTES];
    for i in 0..PCM_SAMPLES {
        let sample = i16::from_le_bytes([frame[i * 2], frame[i * 2 + 1]]);
        let faded = sample / 2;
        out[i * 2..i * 2 + 2].copy_from_slice(&faded.to_le_bytes());
    }
    out
}

// pa_simple_read/write can block while the device is suspended. Stopping a
// call must not join those workers with the call state lock held. Each run
// owns its socket and flags; a retired capture can never rejoin a new call.
#[derive(Default)]
pub struct CallAudio {
    session: Mutex<AudioSession>,
}

#[derive(Default)]
struct AudioSession {
    socket: Option<TcpStream>,
    running: Arc<AtomicBool>,
    muted: Arc<AtomicBool>,
    capture_ok: Arc<AtomicBool>,
    playback_ok: Arc<AtomicBool>,
    last_error: Arc<Mutex<String>>,
    uplink_bytes: Arc<AtomicU64>,
    downlink_bytes: Arc<AtomicU64>,
}

impl AudioSession {
    fn cancel(&mut self) {
        self.running.store(false, Ordering::SeqCst);
        if let Some(socket) = self.socket.take() {
            let _ = socket.shutdown(std::net::Shutdown::Both);
        }
        self.capture_ok.store(false, Ordering::SeqCst);
        self.playback_ok.store(false, Ordering::SeqCst);
    }
}

impl CallAudio {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn capture_ok(&self) -> bool {
        let run = self.session.lock().unwrap();
        run.running.load(Ordering::SeqCst) && run.capture_ok.load(Ordering::SeqCst)
    }

    pub fn playback_ok(&self) -> bool {
        let run = self.session.lock().unwrap();
        run.running.load(Ordering::SeqCst) && run.playback_ok.load(Ordering::SeqCst)
    }

    pub fn last_error(&self) -> String {
        self.session
            .lock()
            .unwrap()
            .last_error
            .lock()
            .unwrap()
            .clone()
    }

    pub fn stats(&self) -> (u64, u64) {
        let run = self.session.lock().unwrap();
        (
            run.uplink_bytes.load(Ordering::Relaxed),
            run.downlink_bytes.load(Ordering::Relaxed),
        )
    }

    pub fn set_muted(&self, muted: bool) {
        self.session
            .lock()
            .unwrap()
            .muted
            .store(muted, Ordering::SeqCst);
    }

    pub fn running(&self) -> bool {
        self.session.lock().unwrap().running.load(Ordering::SeqCst)
    }

    #[cfg(not(target_os = "linux"))]
    pub fn start(&self, _stream: TcpStream) -> Result<(), String> {
        Err("通话音频需要 Linux PulseAudio".into())
    }

    #[cfg(target_os = "linux")]
    pub fn start(&self, stream: TcpStream) -> Result<(), String> {
        let _ = stream.set_nodelay(true);
        stream
            .set_read_timeout(Some(Duration::from_millis(40)))
            .map_err(|e| e.to_string())?;
        stream
            .set_write_timeout(Some(Duration::from_secs(2)))
            .map_err(|e| e.to_string())?;
        let read_half = stream
            .try_clone()
            .map_err(|e| format!("clone pcm socket: {e}"))?;
        let mut run = self.session.lock().unwrap();
        run.cancel();
        *run = AudioSession {
            socket: Some(stream.try_clone().map_err(|e| e.to_string())?),
            muted: Arc::new(AtomicBool::new(run.muted.load(Ordering::SeqCst))),
            ..Default::default()
        };
        run.running.store(true, Ordering::SeqCst);
        let write_half = stream;

        let jitter = Arc::new(Mutex::new(JitterBuffer::new()));
        let running = Arc::clone(&run.running);
        let last_error = Arc::clone(&run.last_error);
        let downlink_bytes = Arc::clone(&run.downlink_bytes);
        let playback_ok = Arc::clone(&run.playback_ok);
        let jitter_play = Arc::clone(&jitter);
        thread::spawn(move || {
            playback_loop(
                running,
                read_half,
                jitter_play,
                playback_ok,
                downlink_bytes,
                last_error,
            )
        });

        let running = Arc::clone(&run.running);
        let muted = Arc::clone(&run.muted);
        let capture_ok = Arc::clone(&run.capture_ok);
        let last_error = Arc::clone(&run.last_error);
        let uplink_bytes = Arc::clone(&run.uplink_bytes);
        thread::spawn(move || {
            capture_loop(
                running,
                muted,
                write_half,
                capture_ok,
                uplink_bytes,
                last_error,
            )
        });

        Ok(())
    }

    pub fn stop(&self) {
        self.session.lock().unwrap().cancel();
    }
}

impl Drop for CallAudio {
    fn drop(&mut self) {
        self.stop();
    }
}

fn capture_loop(
    running: Arc<AtomicBool>,
    muted: Arc<AtomicBool>,
    mut stream: TcpStream,
    capture_ok: Arc<AtomicBool>,
    uplink_bytes: Arc<AtomicU64>,
    last_error: Arc<Mutex<String>>,
) {
    let spec = playback_spec();
    let attr = capture_attr();
    let name = CString::new("AirSIM").unwrap();
    let stream_name = CString::new(CAPTURE_STREAM).unwrap();
    let mut pa: *mut c_void = std::ptr::null_mut();
    let mut stereo = vec![0i16; PULSE_SAMPLES * PULSE_CHANNELS as usize];

    while running.load(Ordering::SeqCst) {
        if pa.is_null() {
            let mut error = 0;
            pa = unsafe {
                pa_simple_new(
                    std::ptr::null(),
                    name.as_ptr(),
                    PA_STREAM_RECORD,
                    std::ptr::null(),
                    stream_name.as_ptr(),
                    &spec,
                    std::ptr::null(),
                    &attr as *const PaBufferAttr as *const c_void,
                    &mut error,
                )
            };
            if pa.is_null() {
                let msg = format!("capture open failed: {}", pa_error(error));
                eprintln!("[audio] {msg}");
                *last_error.lock().unwrap() = msg;
                capture_ok.store(false, Ordering::SeqCst);
                thread::sleep(Duration::from_millis(300));
                continue;
            }
            if !running.load(Ordering::SeqCst) {
                break;
            }
            eprintln!("[audio] mic open 48000/2 -> 8000/1");
            capture_ok.store(true, Ordering::SeqCst);
        }

        let mut err = 0;
        let rc = unsafe {
            pa_simple_read(
                pa,
                stereo.as_mut_ptr() as *mut c_void,
                stereo.len() * 2,
                &mut err,
            )
        };
        if rc < 0 {
            let msg = format!("capture read failed: {}", pa_error(err));
            eprintln!("[audio] {msg}");
            *last_error.lock().unwrap() = msg;
            unsafe { pa_simple_free(pa) };
            pa = std::ptr::null_mut();
            capture_ok.store(false, Ordering::SeqCst);
            continue;
        }

        if !running.load(Ordering::SeqCst) {
            break;
        }
        let mono = if muted.load(Ordering::SeqCst) {
            [0i16; PCM_SAMPLES]
        } else {
            downsample_48k_stereo_to_8k_mono(&stereo)
        };
        let mut frame = [0u8; PCM_BYTES];
        for (i, sample) in mono.iter().enumerate() {
            frame[i * 2..i * 2 + 2].copy_from_slice(&sample.to_le_bytes());
        }
        if stream.write_all(&frame).is_err() {
            *last_error.lock().unwrap() = "麦克风上行发送失败".into();
            break;
        }
        uplink_bytes.fetch_add(PCM_BYTES as u64, Ordering::Relaxed);
    }
    if !pa.is_null() {
        unsafe { pa_simple_free(pa) };
    }
    running.store(false, Ordering::SeqCst);
    capture_ok.store(false, Ordering::SeqCst);
}

#[cfg(target_os = "linux")]
fn playback_loop(
    running: Arc<AtomicBool>,
    mut socket: TcpStream,
    jitter: Arc<Mutex<JitterBuffer>>,
    playback_ok: Arc<AtomicBool>,
    downlink_bytes: Arc<AtomicU64>,
    last_error: Arc<Mutex<String>>,
) {
    let spec = playback_spec();
    let attr = playback_attr();
    let name = CString::new("AirSIM").unwrap();
    let stream_name = CString::new(PLAYBACK_STREAM).unwrap();
    let mut error = 0;
    let pa = unsafe {
        pa_simple_new(
            std::ptr::null(),
            name.as_ptr(),
            PA_STREAM_PLAYBACK,
            std::ptr::null(),
            stream_name.as_ptr(),
            &spec,
            std::ptr::null(),
            &attr as *const PaBufferAttr as *const c_void,
            &mut error,
        )
    };
    if pa.is_null() {
        let msg = format!("playback open failed: {}", pa_error(error));
        eprintln!("[audio] {msg}");
        *last_error.lock().unwrap() = msg;
        running.store(false, Ordering::SeqCst);
        return;
    }
    if !running.load(Ordering::SeqCst) {
        unsafe { pa_simple_free(pa) };
        return;
    }
    eprintln!("[audio] playback open 8000/1 -> 48000/2");
    playback_ok.store(true, Ordering::SeqCst);
    pulse_ctl::spawn_unmute_watcher(PLAYBACK_STREAM.to_string(), Arc::clone(&running));

    let reader_running = Arc::clone(&running);
    let reader_jitter = Arc::clone(&jitter);
    let reader_bytes = Arc::clone(&downlink_bytes);
    let reader = thread::spawn(move || {
        let mut acc = Vec::new();
        let mut tmp = [0u8; 640];
        let mut last_data = Instant::now();
        while reader_running.load(Ordering::SeqCst) {
            match socket.read(&mut tmp) {
                Ok(0) => break,
                Ok(n) => {
                    last_data = Instant::now();
                    acc.extend_from_slice(&tmp[..n]);
                    while acc.len() >= PCM_BYTES {
                        let mut frame = [0u8; PCM_BYTES];
                        frame.copy_from_slice(&acc[..PCM_BYTES]);
                        acc.drain(..PCM_BYTES);
                        reader_jitter.lock().unwrap().push(frame);
                        reader_bytes.fetch_add(PCM_BYTES as u64, Ordering::Relaxed);
                    }
                    if acc.len() > 8 * PCM_BYTES {
                        acc.drain(..acc.len() - 4 * PCM_BYTES);
                    }
                }
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut =>
                {
                    if last_data.elapsed() >= Duration::from_secs(5) {
                        break;
                    }
                    continue;
                }
                Err(_) => break,
            }
        }
        reader_running.store(false, Ordering::SeqCst);
    });

    while running.load(Ordering::SeqCst) {
        let frame = jitter.lock().unwrap().pop();
        let samples: Vec<i16> = frame
            .as_chunks::<2>()
            .0
            .iter()
            .map(|&c| i16::from_le_bytes(c))
            .collect();
        let stereo = upsample_8k_mono_to_48k_stereo(&samples);
        let mut err = 0;
        let rc = unsafe {
            pa_simple_write(
                pa,
                stereo.as_ptr() as *const c_void,
                stereo.len() * 2,
                &mut err,
            )
        };
        if rc < 0 {
            let msg = format!("playback write failed: {}", pa_error(err));
            eprintln!("[audio] {msg}");
            *last_error.lock().unwrap() = msg;
            break;
        }
        // Hardware clock drives playout; do not add a second software tick.
    }
    running.store(false, Ordering::SeqCst);
    unsafe { pa_simple_free(pa) };
    playback_ok.store(false, Ordering::SeqCst);
    let _ = reader.join();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancel_closes_old_socket_without_reviving_its_workers() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut peer = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
        let audio = CallAudio::new();
        let old = {
            let mut run = audio.session.lock().unwrap();
            run.socket = Some(listener.accept().unwrap().0);
            run.running.store(true, Ordering::SeqCst);
            Arc::clone(&run.running)
        };
        audio.stop();
        assert_eq!(peer.read(&mut [0; 1]).unwrap(), 0);
        *audio.session.lock().unwrap() = AudioSession::default();
        audio
            .session
            .lock()
            .unwrap()
            .running
            .store(true, Ordering::SeqCst);
        assert!(!old.load(Ordering::SeqCst));
        assert!(audio.running());
    }

    #[test]
    fn resample_round_shape() {
        let mut stereo = vec![0i16; PULSE_SAMPLES * 2];
        for i in 0..PULSE_SAMPLES {
            stereo[i * 2] = 1200;
            stereo[i * 2 + 1] = 1200;
        }
        let mono = downsample_48k_stereo_to_8k_mono(&stereo);
        assert_eq!(mono.len(), 160);
        assert!(mono.iter().all(|s| *s > 1000));
        let up = upsample_8k_mono_to_48k_stereo(&mono);
        assert_eq!(up.len(), 1920);
    }

    #[test]
    fn jitter_primes_then_plays() {
        let mut buf = JitterBuffer::new();
        assert_eq!(buf.pop(), [0u8; PCM_BYTES]);
        for _ in 0..4 {
            let mut frame = [0u8; PCM_BYTES];
            frame[0] = 1;
            buf.push(frame);
        }
        let out = buf.pop();
        assert_eq!(out[0], 1);
    }
}
