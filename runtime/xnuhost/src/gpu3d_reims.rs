// SPDX-License-Identifier: MIT
//! Host relay to iDroid's `gpu-host` (`reims-vgpu` over Android native Vulkan).

use std::collections::HashMap;
use std::ffi::CString;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use xh_core::bytes::le;
use xh_core::thread::lock;

use crate::gpu3d::{self, Entry, Errno, Gpu3d, LogFn, Pool, Retire, POOL_GUARD};

pub const REGION_PA_BASE: u64 = 0x10_0000_0000;
pub const SURFACE_PA_BASE: u64 = 0x10_4000_0000;

const MAGIC: u32 = 0x4b4c4749; // "IGLK"
const OP_HELLO: u32 = 1;
const OP_OPEN: u32 = 2;
const OP_METHOD: u32 = 4;
const OP_EVENT_EXPORT: u32 = 6;
const OP_EVENT_IMPORT: u32 = 7;
const OP_SURFACE_RAM: u32 = 12;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct LinkReq {
    magic: u32,
    op: u32,
    client: u64,
    key: u64,
    selector: u32,
    scalars_in: u32,
    scalars_out: u32,
    struct_in_size: u32,
    struct_out_max: u64,
    input: [u64; 16],
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct LinkRep {
    result: i32,
    scalars_out: u32,
    struct_out_size: u32,
    reserved: u32,
    client: u64,
    key: u64,
    map_offset: u64,
    map_size: u64,
    output: [u64; 16],
}

struct ReimsGlobal {
    region_fd: OwnedFd,
    region_size: u64,
    surface_fd: Option<OwnedFd>,
    surface_size: u64,
    socket: PathBuf,
    _child: Mutex<Option<Child>>,
}

static GLOBAL: OnceLock<ReimsGlobal> = OnceLock::new();

pub fn fds() -> (i32, i32) {
    match GLOBAL.get() {
        Some(g) => (
            g.region_fd.as_raw_fd(),
            g.surface_fd.as_ref().map_or(-1, AsRawFd::as_raw_fd),
        ),
        None => (-1, -1),
    }
}

pub fn region_offset(phys: u64, size: u64) -> Option<u64> {
    let g = GLOBAL.get()?;
    (phys >= REGION_PA_BASE
        && phys - REGION_PA_BASE <= g.region_size
        && size <= g.region_size - (phys - REGION_PA_BASE))
        .then(|| phys - REGION_PA_BASE)
}

pub fn surface_offset(phys: u64, size: u64) -> Option<u64> {
    let g = GLOBAL.get()?;
    if g.surface_fd.is_none() || g.surface_size == 0 {
        return None;
    }
    (phys >= SURFACE_PA_BASE
        && phys - SURFACE_PA_BASE <= g.surface_size
        && size <= g.surface_size - (phys - SURFACE_PA_BASE))
        .then(|| phys - SURFACE_PA_BASE)
}

fn dial_seqpacket(path: &Path) -> Result<OwnedFd, String> {
    let fd = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC, 0) };
    if fd < 0 {
        return Err(format!("socket: {}", std::io::Error::last_os_error()));
    }
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    let bytes = path.as_os_str().as_bytes();
    if bytes.len() >= addr.sun_path.len() {
        return Err("reims socket path too long".into());
    }
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), addr.sun_path.as_mut_ptr().cast(), bytes.len());
    }
    let len = std::mem::offset_of!(libc::sockaddr_un, sun_path) + bytes.len() + 1;
    let rc = unsafe { libc::connect(fd.as_raw_fd(), (&raw const addr).cast(), len as libc::socklen_t) };
    if rc != 0 {
        return Err(format!("connect {}: {}", path.display(), std::io::Error::last_os_error()));
    }
    Ok(fd)
}

fn exchange(
    fd: RawFd,
    req: &LinkReq,
    struct_in: &[u8],
) -> Result<(LinkRep, Vec<u8>, Option<OwnedFd>), Errno> {
    let iov_out = [
        libc::iovec {
            iov_base: (req as *const LinkReq).cast_mut().cast(),
            iov_len: std::mem::size_of::<LinkReq>(),
        },
        libc::iovec {
            iov_base: struct_in.as_ptr().cast_mut().cast(),
            iov_len: struct_in.len(),
        },
    ];
    let mut msg: libc::msghdr = unsafe { std::mem::zeroed() };
    msg.msg_iov = iov_out.as_ptr().cast_mut();
    msg.msg_iovlen = if struct_in.is_empty() { 1 } else { 2 };
    let sent = unsafe { libc::sendmsg(fd, &msg, libc::MSG_NOSIGNAL) };
    if sent < 0 {
        return Err(Errno(libc::EIO));
    }

    let rep_sz = std::mem::size_of::<LinkRep>();
    let mut buf = vec![0u8; rep_sz + 65536];
    let mut iov_in = libc::iovec { iov_base: buf.as_mut_ptr().cast(), iov_len: buf.len() };
    let mut cbuf = [0u8; 64];
    let mut rmsg: libc::msghdr = unsafe { std::mem::zeroed() };
    rmsg.msg_iov = &mut iov_in;
    rmsg.msg_iovlen = 1;
    rmsg.msg_control = cbuf.as_mut_ptr().cast();
    rmsg.msg_controllen = cbuf.len() as _;
    let got = unsafe { libc::recvmsg(fd, &mut rmsg, libc::MSG_CMSG_CLOEXEC) };
    if got < rep_sz as isize {
        return Err(Errno(libc::EIO));
    }

    let mut passed: Option<OwnedFd> = None;
    unsafe {
        let mut cm = libc::CMSG_FIRSTHDR(&rmsg);
        while !cm.is_null() {
            if (*cm).cmsg_level == libc::SOL_SOCKET && (*cm).cmsg_type == libc::SCM_RIGHTS {
                let mut raw = -1i32;
                std::ptr::copy_nonoverlapping(libc::CMSG_DATA(cm), (&raw mut raw).cast(), 4);
                if raw >= 0 {
                    passed = Some(OwnedFd::from_raw_fd(raw));
                }
            }
            cm = libc::CMSG_NXTHDR(&rmsg, cm);
        }
    }

    let mut rep = LinkRep::default();
    unsafe {
        std::ptr::copy_nonoverlapping(buf.as_ptr(), (&raw mut rep).cast(), rep_sz);
    }
    let total = got as usize;
    let payload = if total > rep_sz { buf[rep_sz..total].to_vec() } else { Vec::new() };
    Ok((rep, payload, passed))
}

pub fn init(gpu_host_bin: &Path, socket_path: &Path, log: LogFn) -> Result<(i32, i32), String> {
    let _ = std::fs::remove_file(socket_path);
    let lib_dir = gpu_host_bin.parent().unwrap_or_else(|| Path::new("."));
    let mut ld = CString::new(lib_dir.as_os_str().as_bytes()).map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    if let Ok(prev) = std::env::var("LD_LIBRARY_PATH") {
        if !prev.is_empty() {
            ld = format!("{ld}:{prev}");
        }
    }
    let child = Command::new(gpu_host_bin)
        .arg(socket_path)
        .env("LD_LIBRARY_PATH", ld)
        .spawn()
        .map_err(|e| format!("spawn {}: {e}", gpu_host_bin.display()))?;

    let deadline = Instant::now() + Duration::from_secs(5);
    let fd = loop {
        match dial_seqpacket(socket_path) {
            Ok(fd) => break fd,
            Err(e) => {
                if Instant::now() >= deadline {
                    return Err(format!("gpu-host did not listen on {}: {e}", socket_path.display()));
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
    };

    let hello = LinkReq { magic: MAGIC, op: OP_HELLO, struct_out_max: 65536, ..Default::default() };
    let (hrep, hbytes, _) = exchange(fd.as_raw_fd(), &hello, &[]).map_err(|e| format!("kHello: {e}"))?;
    if hrep.result != 0 || hbytes.len() < 16 {
        return Err(format!("kHello failed: {}", hrep.result));
    }
    let region_size = u64::from_le_bytes(hbytes[8..16].try_into().unwrap());

    let sram = LinkReq { magic: MAGIC, op: OP_SURFACE_RAM, scalars_out: 1, ..Default::default() };
    let (srep, _, sfd) = exchange(fd.as_raw_fd(), &sram, &[]).map_err(|e| format!("kSurfaceRam: {e}"))?;
    let (surface_fd, surface_size) = if srep.result == 0 && sfd.is_some() {
        (sfd, srep.output[0])
    } else {
        (None, 0)
    };

    let open = LinkReq { magic: MAGIC, op: OP_OPEN, ..Default::default() };
    let (orep, _, rfd) = exchange(fd.as_raw_fd(), &open, &[]).map_err(|e| format!("kOpen probe: {e}"))?;
    let region_fd = rfd.ok_or_else(|| format!("kOpen returned no region fd (res={})", orep.result))?;
    drop(fd);

    log(
        1,
        &format!(
            "gpu: reims-vgpu ready (region {} MiB, surface RAM {} MiB)",
            region_size >> 20,
            surface_size >> 20
        ),
    );
    let _ = GLOBAL.set(ReimsGlobal {
        region_fd,
        region_size,
        surface_fd,
        surface_size,
        socket: socket_path.to_path_buf(),
        _child: Mutex::new(Some(child)),
    });
    Ok(fds())
}

struct CtxState {
    fd: OwnedFd,
    client: u64,
    key: u64,
    shmem: Option<(u32, u64, u64)>,
}

struct State {
    pool: Pool,
    ctx: HashMap<u32, CtxState>,
    blobs: HashMap<u32, (u64, u64)>,
    retire: Option<Retire>,
}

pub struct ReimsGpu {
    pool_host: *mut u8,
    pool_size: u64,
    st: Mutex<State>,
    plain: Mutex<Option<OwnedFd>>,
}

unsafe impl Send for ReimsGpu {}
unsafe impl Sync for ReimsGpu {}

pub fn open(pool_host: *mut u8, pool_size: u64) -> Result<Box<dyn Gpu3d>, String> {
    if GLOBAL.get().is_none() {
        return Err("reims not initialized".into());
    }
    Ok(Box::new(ReimsGpu {
        pool_host,
        pool_size,
        st: Mutex::new(State {
            pool: Pool::new(POOL_GUARD, pool_size),
            ctx: HashMap::new(),
            blobs: HashMap::new(),
            retire: None,
        }),
        plain: Mutex::new(None),
    }))
}

impl ReimsGpu {
    fn plain_fd(&self) -> Result<RawFd, Errno> {
        let mut g = lock(&self.plain);
        if g.is_none() {
            let sock = &GLOBAL.get().ok_or(Errno(libc::ENODEV))?.socket;
            let fd = dial_seqpacket(sock).map_err(|_| Errno(libc::EIO))?;
            *g = Some(fd);
        }
        Ok(g.as_ref().unwrap().as_raw_fd())
    }
}

impl Gpu3d for ReimsGpu {
    fn capset_count(&self) -> u32 { 1 }

    fn capset_info(&self, index: u32) -> Option<(u32, u32, u32)> {
        (index == 0).then_some((6, 0, 64))
    }

    fn capset(&self, id: u32, _version: u32, out: &mut [u8]) -> usize {
        if id != 6 || out.len() < 20 {
            return 0;
        }
        out[..20].fill(0);
        le::put_u32(out, 4, 1);  // version_major = 1
        le::put_u32(out, 16, 3); // context_type = 3 (REIMS)
        20
    }

    fn ctx_create(&self, ctx: u32, _capset: u32, _name: &[u8]) -> Result<(), Errno> {
        let sock = &GLOBAL.get().ok_or(Errno(libc::ENODEV))?.socket;
        let fd = dial_seqpacket(sock).map_err(|_| Errno(libc::EIO))?;
        let req = LinkReq { magic: MAGIC, op: OP_OPEN, ..Default::default() };
        let (rep, _, _) = exchange(fd.as_raw_fd(), &req, &[])?;
        if rep.result != 0 {
            return Err(Errno(libc::EIO));
        }
        lock(&self.st).ctx.insert(ctx, CtxState { fd, client: rep.client, key: rep.key, shmem: None });
        Ok(())
    }

    fn ctx_destroy(&self, ctx: u32) {
        lock(&self.st).ctx.remove(&ctx);
    }

    fn submit(&self, ctx: u32, commands: &[u8]) -> Result<(), Errno> {
        let req_sz = std::mem::size_of::<LinkReq>();
        if commands.len() < 8 + req_sz {
            return Err(Errno(libc::EINVAL));
        }
        let rsp_off = le::u32(commands, 0) as u64;
        let _rsp_max = le::u32(commands, 4) as usize;
        let mut rq = LinkReq::default();
        unsafe {
            std::ptr::copy_nonoverlapping(commands[8..].as_ptr(), (&raw mut rq).cast(), req_sz);
        }
        let struct_in = &commands[8 + req_sz..];
        if struct_in.len() < rq.struct_in_size as usize {
            return Err(Errno(libc::EINVAL));
        }
        let struct_in = &struct_in[..rq.struct_in_size as usize];

        let is_client_op = matches!(rq.op, OP_METHOD | OP_EVENT_EXPORT | OP_EVENT_IMPORT);
        let (fd, shmem_off, shmem_len) = {
            let st = lock(&self.st);
            let c = st.ctx.get(&ctx).ok_or(Errno(libc::EINVAL))?;
            let (_, off, len) = c.shmem.ok_or(Errno(libc::EINVAL))?;
            if is_client_op {
                rq.client = c.client;
                rq.key = c.key;
                (c.fd.as_raw_fd(), off, len)
            } else {
                (self.plain_fd()?, off, len)
            }
        };

        let (rep, out_bytes, _) = exchange(fd, &rq, struct_in)?;
        let rep_sz = std::mem::size_of::<LinkRep>();
        let total = rep_sz + out_bytes.len();
        if rsp_off + (total as u64) > shmem_len || shmem_off + rsp_off + (total as u64) > self.pool_size {
            return Err(Errno(libc::ENOSPC));
        }
        unsafe {
            let dst = self.pool_host.add((shmem_off + rsp_off) as usize);
            std::ptr::copy_nonoverlapping((&raw const rep).cast::<u8>(), dst, rep_sz);
            if !out_bytes.is_empty() {
                std::ptr::copy_nonoverlapping(out_bytes.as_ptr(), dst.add(rep_sz), out_bytes.len());
            }
        }
        Ok(())
    }

    fn submit_fence(&self, ctx: u32, ring: u32, fence: u64) -> Result<(), Errno> {
        let cb = lock(&self.st).retire.clone();
        if let Some(cb) = cb {
            cb(ctx, ring, fence);
        }
        Ok(())
    }

    fn create_blob(
        &self,
        ctx: u32,
        res: u32,
        blob_mem: u32,
        _flags: u32,
        _blob_id: u64,
        size: u64,
        _entries: &[Entry],
    ) -> Result<(), Errno> {
        if blob_mem != gpu3d::BLOB_HOST3D || size == 0 {
            return Err(Errno(libc::EINVAL));
        }
        let aligned = (size + 4095) & !4095;
        let mut st = lock(&self.st);
        let off = st.pool.alloc(aligned).ok_or(Errno(libc::ENOMEM))?;
        st.blobs.insert(res, (off, aligned));
        if let Some(c) = st.ctx.get_mut(&ctx) {
            if c.shmem.is_none() {
                c.shmem = Some((res, off, aligned));
            }
        }
        Ok(())
    }

    fn map_blob(&self, res: u32) -> Result<(u64, u32), Errno> {
        let st = lock(&self.st);
        let (off, _) = *st.blobs.get(&res).ok_or(Errno(libc::ENOENT))?;
        Ok((off, 0))
    }

    fn attach(&self, _ctx: u32, _res: u32, _attach: bool) -> Result<(), Errno> { Ok(()) }

    fn unref(&self, res: u32) {
        let mut st = lock(&self.st);
        if let Some((off, len)) = st.blobs.remove(&res) {
            st.pool.free(off, len);
        }
    }

    fn set_retire(&self, retire: Retire) {
        lock(&self.st).retire = Some(retire);
    }
}
