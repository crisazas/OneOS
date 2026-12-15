// SPDX-License-Identifier: Apache-2.0
//! Direct Qualcomm SSC / SEE sensor hub forwarder over Linux `AF_QIPCRTR` (QRTR service 400,
//! zero Android sensors HAL) feeding `crosvm --input custom[path=motion.sock,config-path=motion-input.json]`
//! and the front Ambient Light Sensor into `onebridges::brightness::Bright::als_feed`.

use std::fs;
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use onebridges::sensors::{self, Hub, Kind, LightFn, Listeners, Motion, MotionFn};

const EV_SYN: u16 = 0;
const EV_ABS: u16 = 3;
const SYN_REPORT: u16 = 0;

/// ABS_X, ABS_Y, ABS_Z, ABS_RX, ABS_RY, ABS_RZ, ABS_HAT0X, ABS_HAT0Y, ABS_HAT1X
const AXIS_CODES: [u16; 9] = [0, 1, 2, 3, 4, 5, 0x10, 0x11, 0x12];

fn encode_virtio_ev(type_: u16, code: u16, value: i32) -> [u8; 8] {
    let mut b = [0u8; 8];
    b[0..2].copy_from_slice(&type_.to_le_bytes());
    b[2..4].copy_from_slice(&code.to_le_bytes());
    b[4..8].copy_from_slice(&value.to_le_bytes());
    b
}

pub struct MotionBridge {
    hub: Arc<Hub>,
    stop: Arc<AtomicBool>,
    accept_thread: Option<JoinHandle<()>>,
    socket_path: PathBuf,
}

impl MotionBridge {
    pub fn open_hub() -> Option<Arc<Hub>> {
        let opts = sensors::Options {
            hz: 20,
            motion: true,
            coalesce_motion: true,
            light: true,
            pressure: false,
            proximity: false,
            ..sensors::Options::default()
        };
        match Hub::open(&opts) {
            Ok(hub) => {
                eprintln!(
                    "[hw-motion] Qualcomm SSC QRTR hub open: accel={} gyro={} mag={} front_light={} hz={}",
                    hub.has(Kind::Accel),
                    hub.has(Kind::Gyro),
                    hub.has(Kind::Mag),
                    hub.has(Kind::Light),
                    hub.hz(),
                );
                Some(Arc::new(hub))
            }
            Err(e) => {
                eprintln!("[hw-motion] Qualcomm SSC QRTR hub unavailable: {e}");
                None
            }
        }
    }

    pub fn start(
        hub: Arc<Hub>,
        socket_path: PathBuf,
        light_cb: Option<LightFn>,
    ) -> io::Result<Self> {
        let _ = fs::remove_file(&socket_path);
        let listener = UnixListener::bind(&socket_path)?;
        listener.set_nonblocking(true)?;
        eprintln!("[hw-motion] listening on {}", socket_path.display());

        let stop = Arc::new(AtomicBool::new(false));
        let client: Arc<Mutex<Option<UnixStream>>> = Arc::new(Mutex::new(None));

        let accept_stop = Arc::clone(&stop);
        let accept_client = Arc::clone(&client);
        let accept_thread = thread::Builder::new()
            .name("hw-motion-acc".to_string())
            .spawn(move || {
                while !accept_stop.load(Ordering::Relaxed) {
                    let mut pfd = libc::pollfd {
                        fd: listener.as_raw_fd(),
                        events: libc::POLLIN,
                        revents: 0,
                    };
                    let ret = unsafe { libc::poll(&mut pfd, 1, 250) };
                    if ret <= 0 {
                        continue;
                    }
                    if (pfd.revents & libc::POLLIN) != 0 {
                        match listener.accept() {
                            Ok((stream, _)) => {
                                let _ = stream.set_nonblocking(true);
                                eprintln!("[hw-motion] crosvm virtio-input motion connected");
                                if let Ok(mut g) = accept_client.lock() {
                                    *g = Some(stream);
                                }
                            }
                            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {}
                            Err(e) => eprintln!("[hw-motion] accept error: {e}"),
                        }
                    }
                }
            })?;

        let motion_cb: Option<MotionFn> = if hub.has(Kind::Accel) {
            let tx_client = Arc::clone(&client);
            let last_orient = Arc::new(std::sync::atomic::AtomicI32::new(0));
            let last_sent: Arc<Mutex<Option<([i32; 9], Instant)>>> = Arc::new(Mutex::new(None));
            Some(Arc::new(move |m: &Motion| -> bool {
                let Ok(mut guard) = tx_client.lock() else {
                    return false;
                };
                let Some(stream) = guard.as_mut() else {
                    return false;
                };
                let values = sensors::axes(m);
                let n_axes = if m.have_mag { 9 } else { 6 };
                // Deadband + 2 Hz idle heartbeat: when the phone is resting or held steady, skip
                // redundant virtio-input IRQs so policy0 & backboardd/locationd can sleep cleanly.
                // Any real movement/rotation bypasses the deadband immediately at full hub Hz (20 Hz).
                let now = Instant::now();
                if let Ok(mut prev) = last_sent.lock() {
                    if let Some((ref prev_vals, prev_at)) = *prev {
                        let accel_changed = (0..3).any(|i| values[i].abs_diff(prev_vals[i]) >= 4);
                        let gyro_changed = (3..6).any(|i| values[i].abs_diff(prev_vals[i]) >= 6);
                        let mag_changed = m.have_mag
                            && (6..9).any(|i| values[i].abs_diff(prev_vals[i]) >= 48);
                        if !accel_changed
                            && !gyro_changed
                            && !mag_changed
                            && now.duration_since(prev_at) < Duration::from_millis(500)
                        {
                            return true;
                        }
                    }
                    *prev = Some((values, now));
                }
                // Log orientation transitions (mirrors DroidVMVirtioInput.c motion_orientation)
                let (x, y, z) = (i64::from(values[0]), i64::from(values[1]), i64::from(values[2]));
                let along_x = 100 * x * x > 49 * (y * y + z * z);
                let along_y = 100 * y * y > 49 * (x * x + z * z);
                if along_x != along_y {
                    let orient = if along_x {
                        if x > 0 { 4 } else { 3 }
                    } else if y > 0 {
                        2
                    } else {
                        1
                    };
                    let prev = last_orient.swap(orient, Ordering::Relaxed);
                    if prev != orient {
                        let name = match orient {
                            1 => "portrait",
                            2 => "upside-down",
                            3 => "landscape-left",
                            4 => "landscape-right",
                            _ => "unknown",
                        };
                        eprintln!(
                            "[hw-motion] orientation -> {name} ({orient}) accel=({:.2},{:.2},{:.2}) axes=({},{},{})",
                            m.accel[0], m.accel[1], m.accel[2], values[0], values[1], values[2]
                        );
                    }
                }
                let mut pkt = [0u8; 80]; // up to 9 axes + SYN_REPORT = 10 * 8 bytes
                for i in 0..n_axes {
                    pkt[i * 8..(i + 1) * 8]
                        .copy_from_slice(&encode_virtio_ev(EV_ABS, AXIS_CODES[i], values[i]));
                }
                pkt[n_axes * 8..(n_axes + 1) * 8]
                    .copy_from_slice(&encode_virtio_ev(EV_SYN, SYN_REPORT, 0));
                let len = (n_axes + 1) * 8;
                match stream.write_all(&pkt[..len]) {
                    Ok(()) => true,
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => false,
                    Err(e) => {
                        eprintln!("[hw-motion] crosvm motion client disconnected: {e}");
                        *guard = None;
                        false
                    }
                }
            }))
        } else {
            None
        };

        let ok = hub.start_with(Listeners {
            motion: motion_cb,
            light: light_cb,
            pressure: None,
            proximity: None,
        });
        if !ok {
            eprintln!("[hw-motion] warning: hub.start_with returned false");
        }

        Ok(Self {
            hub,
            stop,
            accept_thread: Some(accept_thread),
            socket_path,
        })
    }

    pub fn shutdown(mut self) {
        self.stop.store(true, Ordering::SeqCst);
        self.hub.close();
        if let Some(h) = self.accept_thread.take() {
            let _ = h.join();
        }
        let _ = fs::remove_file(&self.socket_path);
        eprintln!("[hw-motion] stopped cleanly");
    }
}
