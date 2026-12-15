// SPDX-License-Identifier: Apache-2.0
//! HAL-free host Wi-Fi TAP bridge for OneOS iOS on Qualcomm Gunyah (crosvm --virtio-mmio-net).
//!
//! Connects a Linux persistent TAP netdev (`oneos0`, attached by `crosvm --net tap-name=oneos0,mac=...`)
//! to `onebridges::wifi::wlan` (`AF_PACKET` + `nl80211` + `wpa_supplicant` station control on `wlan0`),
//! delivering both normal Ethernet frames (IPv4/IPv6/ARP/DHCP) and OneiOS `0x88b5` Wi-Fi control
//! frames directly between iOS `en0` (`OneiOSWifi.cpp`) and the S25 Wi-Fi 7 radio.

use std::ffi::CString;
use std::fs;
use std::io;
use std::mem;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

use onebridges::net::{NetConfig, RxFn};
use onebridges::wifi::wlan;

const ETH_P_ALL: u16 = 0x0003;
const PACKET_IGNORE_OUTGOING: libc::c_int = 23;
const PACKET_OUTGOING: u8 = 4;

const IFF_TAP: libc::c_short = 0x0002;
const IFF_NO_PI: libc::c_short = 0x1000;
const IFF_VNET_HDR: libc::c_short = 0x4000;

// Linux ioctl numbers for /dev/net/tun (identical on aarch64 and x86_64)
const TUNSETIFF: libc::c_ulong = 0x4004_54ca;
const TUNSETPERSIST: libc::c_ulong = 0x4004_54cb;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_sig: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

#[repr(C)]
struct IfreqFlags {
    ifr_name: [libc::c_char; libc::IFNAMSIZ],
    ifr_flags: libc::c_short,
    _pad: [u8; 22],
}

#[repr(C)]
struct IfreqMtu {
    ifr_name: [libc::c_char; libc::IFNAMSIZ],
    ifr_mtu: libc::c_int,
    _pad: [u8; 20],
}

#[repr(C)]
struct IfreqQlen {
    ifr_name: [libc::c_char; libc::IFNAMSIZ],
    ifr_qlen: libc::c_int,
    _pad: [u8; 20],
}

fn fill_ifname(dst: &mut [libc::c_char; libc::IFNAMSIZ], name: &str) -> io::Result<()> {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() >= libc::IFNAMSIZ {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid interface name"));
    }
    for (i, &b) in bytes.iter().enumerate() {
        dst[i] = b as libc::c_char;
    }
    Ok(())
}

fn tap_set_persist(name: &str, persist: bool) -> io::Result<()> {
    let tun_path = CString::new("/dev/net/tun").unwrap();
    let fd = unsafe { libc::open(tun_path.as_ptr(), libc::O_RDWR | libc::O_CLOEXEC) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let _guard = unsafe { OwnedFd::from_raw_fd(fd) };

    let mut ifr: IfreqFlags = unsafe { mem::zeroed() };
    fill_ifname(&mut ifr.ifr_name, name)?;
    ifr.ifr_flags = IFF_TAP | IFF_NO_PI | IFF_VNET_HDR;

    if unsafe { libc::ioctl(fd, TUNSETIFF as _, &mut ifr) } < 0 {
        return Err(io::Error::last_os_error());
    }
    let val: libc::c_int = if persist { 1 } else { 0 };
    if unsafe { libc::ioctl(fd, TUNSETPERSIST as _, val) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn configure_tap_netdev(name: &str) -> io::Result<i32> {
    let sock = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
    if sock < 0 {
        return Err(io::Error::last_os_error());
    }
    let _guard = unsafe { OwnedFd::from_raw_fd(sock) };

    // Disable IPv6 autoconfig and rp_filter on the host side of the TAP so Linux never
    // injects host Neighbor Discovery / Router Solicitation packets into iOS en0.
    let _ = fs::write(format!("/proc/sys/net/ipv6/conf/{name}/disable_ipv6"), b"1\n");
    let _ = fs::write(format!("/proc/sys/net/ipv4/conf/{name}/rp_filter"), b"0\n");

    // Set MTU 1650 so regular 1514 B Ethernet frames AND 1600 B AWDL 0x88b5 control frames fit.
    let mut mtu_ifr: IfreqMtu = unsafe { mem::zeroed() };
    fill_ifname(&mut mtu_ifr.ifr_name, name)?;
    mtu_ifr.ifr_mtu = 1650;
    let _ = unsafe { libc::ioctl(sock, libc::SIOCSIFMTU as _, &mut mtu_ifr) };

    let mut qlen_ifr: IfreqQlen = unsafe { mem::zeroed() };
    fill_ifname(&mut qlen_ifr.ifr_name, name)?;
    qlen_ifr.ifr_qlen = 1000;
    let _ = unsafe { libc::ioctl(sock, libc::SIOCSIFTXQLEN as _, &mut qlen_ifr) };

    // Bring interface UP + PROMISC (so AF_PACKET delivers frames addressed to wlan0 MAC or ow_address).
    let mut flags_ifr: IfreqFlags = unsafe { mem::zeroed() };
    fill_ifname(&mut flags_ifr.ifr_name, name)?;
    if unsafe { libc::ioctl(sock, libc::SIOCGIFFLAGS as _, &mut flags_ifr) } < 0 {
        return Err(io::Error::last_os_error());
    }
    flags_ifr.ifr_flags |= (libc::IFF_UP | libc::IFF_RUNNING | libc::IFF_PROMISC) as libc::c_short;
    if unsafe { libc::ioctl(sock, libc::SIOCSIFFLAGS as _, &mut flags_ifr) } < 0 {
        return Err(io::Error::last_os_error());
    }

    let c_name = CString::new(name).unwrap();
    let ifindex = unsafe { libc::if_nametoindex(c_name.as_ptr()) };
    if ifindex == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(ifindex as i32)
}

fn open_tap_packet_socket(ifindex: i32) -> io::Result<OwnedFd> {
    let proto = ETH_P_ALL.to_be() as libc::c_int;
    let fd = unsafe {
        libc::socket(
            libc::AF_PACKET,
            libc::SOCK_RAW | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK,
            proto,
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let sock = unsafe { OwnedFd::from_raw_fd(fd) };

    let one: libc::c_int = 1;
    let _ = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_PACKET,
            PACKET_IGNORE_OUTGOING,
            &one as *const _ as *const libc::c_void,
            mem::size_of::<libc::c_int>() as libc::socklen_t,
        )
    };

    // Generous socket buffers to handle Wi-Fi 7 bursts without drops.
    let buf_sz: libc::c_int = 2 * 1024 * 1024;
    let _ = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVBUF,
            &buf_sz as *const _ as *const libc::c_void,
            mem::size_of::<libc::c_int>() as libc::socklen_t,
        )
    };
    let _ = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_SNDBUF,
            &buf_sz as *const _ as *const libc::c_void,
            mem::size_of::<libc::c_int>() as libc::socklen_t,
        )
    };

    let mut sll: libc::sockaddr_ll = unsafe { mem::zeroed() };
    sll.sll_family = libc::AF_PACKET as u16;
    sll.sll_protocol = ETH_P_ALL.to_be();
    sll.sll_ifindex = ifindex;

    if unsafe {
        libc::bind(
            fd,
            &sll as *const _ as *const libc::sockaddr,
            mem::size_of::<libc::sockaddr_ll>() as libc::socklen_t,
        )
    } < 0
    {
        return Err(io::Error::last_os_error());
    }

    Ok(sock)
}

fn send_frame_to_tap(fd: RawFd, ifindex: i32, frame: &[u8]) -> bool {
    if frame.len() < 14 {
        return false;
    }
    let mut sll: libc::sockaddr_ll = unsafe { mem::zeroed() };
    sll.sll_family = libc::AF_PACKET as u16;
    sll.sll_ifindex = ifindex;
    sll.sll_halen = 6;
    sll.sll_addr[..6].copy_from_slice(&frame[..6]);

    let n = unsafe {
        libc::sendto(
            fd,
            frame.as_ptr() as *const libc::c_void,
            frame.len(),
            libc::MSG_DONTWAIT,
            &sll as *const _ as *const libc::sockaddr,
            mem::size_of::<libc::sockaddr_ll>() as libc::socklen_t,
        )
    };
    n == frame.len() as isize
}

fn usage() {
    eprintln!(
        "Usage: oneos-wifi-bridge [--tap oneos0] [--wlan wlan0] [--state-dir DIR] [--mac-file PATH] [--ready-file PATH]"
    );
}

fn main() {
    let mut tap_name = String::from("oneos0");
    let mut wlan_name = String::from("wlan0");
    let mut state_dir = String::from("/data/local/tmp/oneos-ios");
    let mut mac_file = String::new();
    let mut ready_file = String::new();

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--tap" => tap_name = args.next().unwrap_or_default(),
            "--wlan" => wlan_name = args.next().unwrap_or_default(),
            "--state-dir" => state_dir = args.next().unwrap_or_default(),
            "--mac-file" => mac_file = args.next().unwrap_or_default(),
            "--ready-file" => ready_file = args.next().unwrap_or_default(),
            "-h" | "--help" => {
                usage();
                std::process::exit(0);
            }
            other => {
                eprintln!("[oneos-wifi-bridge] unknown arg: {other}");
                usage();
                std::process::exit(2);
            }
        }
    }

    unsafe {
        libc::signal(libc::SIGTERM, on_signal as *const () as usize);
        libc::signal(libc::SIGINT, on_signal as *const () as usize);
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }

    if !ready_file.is_empty() {
        let _ = fs::remove_file(&ready_file);
    }

    // 1. Create persistent TAP netdev (crosvm attaches with --virtio-mmio-net --net tap-name=oneos0,mac=...)
    if let Err(e) = tap_set_persist(&tap_name, true) {
        eprintln!("[oneos-wifi-bridge] ERROR: failed to create TAP {tap_name}: {e}");
        std::process::exit(1);
    }
    let tap_ifindex = match configure_tap_netdev(&tap_name) {
        Ok(idx) => idx,
        Err(e) => {
            eprintln!("[oneos-wifi-bridge] ERROR: failed to configure TAP {tap_name}: {e}");
            let _ = tap_set_persist(&tap_name, false);
            std::process::exit(1);
        }
    };
    let tap_sock = match open_tap_packet_socket(tap_ifindex) {
        Ok(s) => Arc::new(s),
        Err(e) => {
            eprintln!("[oneos-wifi-bridge] ERROR: failed to open AF_PACKET on {tap_name}: {e}");
            let _ = tap_set_persist(&tap_name, false);
            std::process::exit(1);
        }
    };

    // 2. Prepare OneiOS direct wlan0 bridge (AF_PACKET + nl80211 + wpa_supplicant station)
    let _ = fs::create_dir_all(&state_dir);
    let (net_open, mac) = match wlan::prepare(&wlan_name, Some(&state_dir)) {
        Some(pair) => pair,
        None => {
            eprintln!("[oneos-wifi-bridge] ERROR: wlan::prepare({wlan_name}) failed");
            let _ = tap_set_persist(&tap_name, false);
            std::process::exit(1);
        }
    };

    let mac_str = format!(
        "{:02x}:{:02x}:{:02x}:{:02x}:{:02x}:{:02x}",
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]
    );
    eprintln!(
        "[oneos-wifi-bridge] ready: tap={tap_name}(ifindex={tap_ifindex}) <-> wlan={wlan_name} mac={mac_str}"
    );
    if !mac_file.is_empty() {
        if let Err(e) = fs::write(&mac_file, format!("{mac_str}\n")) {
            eprintln!("[oneos-wifi-bridge] WARN: failed writing {mac_file}: {e}");
        }
    }

    let rx_ok = Arc::new(AtomicU64::new(0));
    let rx_drop = Arc::new(AtomicU64::new(0));
    let rx_sock = Arc::clone(&tap_sock);
    let rx_ok_c = Arc::clone(&rx_ok);
    let rx_drop_c = Arc::clone(&rx_drop);

    let rx_cb: RxFn = Arc::new(move |frame: &[u8]| {
        let ok = send_frame_to_tap(rx_sock.as_raw_fd(), tap_ifindex, frame);
        if ok {
            rx_ok_c.fetch_add(1, Ordering::Relaxed);
        } else {
            rx_drop_c.fetch_add(1, Ordering::Relaxed);
        }
        ok
    });

    let net_cfg = NetConfig::default();
    let backend = match net_open(&net_cfg, rx_cb) {
        Some(b) => b,
        None => {
            eprintln!("[oneos-wifi-bridge] ERROR: wlan backend open failed");
            wlan::close();
            let _ = tap_set_persist(&tap_name, false);
            std::process::exit(1);
        }
    };

    if !ready_file.is_empty() {
        let _ = fs::write(&ready_file, format!("{mac_str}\n"));
    }

    // 3. Pump guest TX frames (crosvm -> oneos0 -> AF_PACKET) into wlan backend
    let mut buf = [0u8; 2048];
    let mut tx_ok: u64 = 0;
    let mut tx_err: u64 = 0;
    let fd = tap_sock.as_raw_fd();

    while !STOP.load(Ordering::Relaxed) {
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let pr = unsafe { libc::poll(&mut pfd, 1, 250) };
        if pr <= 0 {
            continue;
        }
        if (pfd.revents & libc::POLLIN) == 0 {
            continue;
        }
        loop {
            let mut sll: libc::sockaddr_ll = unsafe { mem::zeroed() };
            let mut slen = mem::size_of::<libc::sockaddr_ll>() as libc::socklen_t;
            let n = unsafe {
                libc::recvfrom(
                    fd,
                    buf.as_mut_ptr() as *mut libc::c_void,
                    buf.len(),
                    libc::MSG_DONTWAIT,
                    &mut sll as *mut _ as *mut libc::sockaddr,
                    &mut slen,
                )
            };
            if n < 0 {
                let err = io::Error::last_os_error().raw_os_error().unwrap_or(0);
                if err == libc::EAGAIN || err == libc::EWOULDBLOCK || err == libc::EINTR {
                    break;
                }
                break;
            }
            if n < 14 || sll.sll_pkttype == PACKET_OUTGOING {
                continue;
            }
            match backend.send(&buf[..n as usize]) {
                Ok(()) => tx_ok += 1,
                Err(_) => tx_err += 1,
            }
        }
    }

    eprintln!(
        "[oneos-wifi-bridge] stopping (tx_ok={tx_ok} tx_err={tx_err} rx_ok={} rx_drop={})...",
        rx_ok.load(Ordering::Relaxed),
        rx_drop.load(Ordering::Relaxed)
    );
    drop(backend);
    wlan::close();
    drop(tap_sock);
    if Path::new(&ready_file).exists() {
        let _ = fs::remove_file(&ready_file);
    }
    let _ = tap_set_persist(&tap_name, false);
    eprintln!("[oneos-wifi-bridge] exited cleanly; wlan0 restored.");
}
