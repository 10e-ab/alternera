//! The WebAssembly host of the framework's port runtime
//! (`PluginWasmFramework.Runtime.Port`): Wasmtime in an OS process of its
//! own, so a fault, a hang or a compiler bug costs this process and never
//! the BEAM.
//!
//! Modes:
//!
//! * `serve [options]`: the port loop. Frames on stdin and stdout, each a
//!   4-byte big-endian length and its bytes (Erlang's `{:packet, 4}`). One
//!   call at a time, strictly alternating: the host speaks only to answer
//!   a frame or, inside a call, to ask for a host call, a piece of a body
//!   or more memory. Calls that arrive while the host waits for a host
//!   call's answer are nested calls, run in a store of their own on this
//!   thread.
//! * `compile IN OUT [options]`: compiles the module at IN, checks its
//!   exports and its interface version in a throwaway instance, and writes
//!   the compiled form to OUT. Answers one line on stdout.
//! * `version`: Wasmtime's version and the protocol's.
//!
//! Standard error carries this program's own diagnostics only. A guest's
//! standard streams go nowhere.
//!
//! The protocol is described in the framework's `docs/internals.adoc`
//! ("The port runtime"); `Runtime.Port` is the other side.

use std::collections::HashMap;
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::Path;
use std::process::exit;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use wasmtime::{
    Caller, Config, Engine, Extern, InstanceAllocationStrategy, InstancePre, Linker, Module,
    OptLevel, PoolingAllocationConfig, ResourceLimiter, Store, Trap, UpdateDeadline, Val,
};
use wasmtime_wasi::p1::WasiP1Ctx;
use wasmtime_wasi::WasiCtxBuilder;

const PROTOCOL: u16 = 1;
const WASMTIME: &str = "47.0.2";
const ABI: i32 = 0;

/// How often the epoch ticks. A guest is interrupted at most this long
/// after its deadline; the ticker is a thread of its own, so a guest on
/// the serving thread cannot starve it.
const TICK_MS: u64 = 2;
/// Growth past a call's free floor is asked for in steps of this size.
const GROW_STEP: u64 = 4 * 1024 * 1024;
/// Table elements a store may hold, as `Runtime.Wasmex`'s store limits.
const MAX_TABLE_ELEMENTS: usize = 1_000_000;
const MAX_TABLES: u32 = 4;
/// Uploaded modules a serving port keeps loaded beside its pinned ones.
const MAX_UNPINNED: usize = 64;

const REQUIRED_EXPORTS: [&str; 5] = [
    "alternera_abi",
    "alternera_alloc",
    "alternera_run",
    "alternera_check",
    "memory",
];

// Outcomes of a call, the first byte of an `r` frame.
const OK: u8 = 0;
const TRAP: u8 = 1;
const TIMEOUT: u8 = 2;
const MEMORY_LIMIT: u8 = 3;
const NOT_LOADED: u8 = 4;

// Flags of a `C` frame.
const TAKES_INPUT: u8 = 1;

/// The engine's settings. Everything that shapes compiled code is the same
/// in `serve` and `compile`, so a compiled file loads in every port.
struct Options {
    max_memory: u64,
    instances: u32,
    keep_resident: usize,
}

impl Options {
    fn parse(args: &[String]) -> Options {
        let mut o = Options {
            max_memory: 128 * 1024 * 1024,
            instances: 9,
            keep_resident: 2 * 1024 * 1024,
        };
        let mut i = 0;
        while i < args.len() {
            let value = args.get(i + 1).and_then(|v| v.parse::<u64>().ok());
            match (args[i].as_str(), value) {
                ("--max-memory", Some(v)) => o.max_memory = v,
                ("--instances", Some(v)) => o.instances = v.max(1) as u32,
                ("--keep-resident", Some(v)) => o.keep_resident = v as usize,
                (other, _) => fail(&format!("unknown or malformed option {other}")),
            }
            i += 2;
        }
        o
    }
}

fn engine(o: &Options) -> wasmtime::Result<Engine> {
    let mut pool = PoolingAllocationConfig::default();
    pool.total_core_instances(o.instances)
        .total_memories(o.instances)
        .total_tables(o.instances * MAX_TABLES)
        .total_gc_heaps(o.instances)
        .max_memories_per_module(1)
        .max_tables_per_module(MAX_TABLES)
        .table_elements(MAX_TABLE_ELEMENTS)
        .max_memory_size(o.max_memory as usize)
        .linear_memory_keep_resident(o.keep_resident)
        .max_unused_warm_slots(o.instances);

    let mut config = Config::new();
    config
        .cranelift_opt_level(OptLevel::Speed)
        .epoch_interruption(true)
        .wasm_exceptions(true)
        .wasm_memory64(false)
        .memory_init_cow(true)
        .allocation_strategy(InstanceAllocationStrategy::Pooling(pool));
    Engine::new(&config)
}

// ── Frames ──────────────────────────────────────────────────────────────

struct Io {
    input: BufReader<io::Stdin>,
    output: BufWriter<io::Stdout>,
}

/// The pipe, in `serve` only. A host import reaches it from inside a
/// guest; the lock is held for one read or one write, never across a
/// nested call.
static IO: Mutex<Option<Io>> = Mutex::new(None);

fn serving() -> bool {
    IO.lock().unwrap().is_some()
}

fn read_frame() -> Vec<u8> {
    let mut guard = IO.lock().unwrap();
    let io = guard.as_mut().expect("the pipe");
    let mut len = [0u8; 4];
    if io.input.read_exact(&mut len).is_err() {
        // The node closed the port, or died: nothing more will come.
        exit(0);
    }
    let len = u32::from_be_bytes(len) as usize;
    let mut frame = vec![0u8; len];
    if io.input.read_exact(&mut frame).is_err() {
        exit(0);
    }
    frame
}

fn write_frame(parts: &[&[u8]]) {
    let mut guard = IO.lock().unwrap();
    let io = guard.as_mut().expect("the pipe");
    let len: usize = parts.iter().map(|p| p.len()).sum();
    let ok = io.output.write_all(&(len as u32).to_be_bytes()).is_ok()
        && parts.iter().all(|p| io.output.write_all(p).is_ok())
        && io.output.flush().is_ok();
    if !ok {
        exit(0);
    }
}

/// A frame that breaks the protocol ends the process: the node replaces
/// it, and nothing half-understood is acted on.
fn violation(what: &str) -> ! {
    eprintln!("alternera_wasm_host: protocol violation: {what}");
    exit(3)
}

fn fail(what: &str) -> ! {
    eprintln!("alternera_wasm_host: {what}");
    exit(2)
}

struct Cursor<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Cursor<'a> {
    fn new(bytes: &'a [u8]) -> Self {
        Cursor { bytes, at: 0 }
    }

    fn take(&mut self, n: usize) -> &'a [u8] {
        if self.at + n > self.bytes.len() {
            violation("a frame shorter than its fields");
        }
        let part = &self.bytes[self.at..self.at + n];
        self.at += n;
        part
    }

    fn u8(&mut self) -> u8 {
        self.take(1)[0]
    }

    fn u16(&mut self) -> u16 {
        u16::from_le_bytes(self.take(2).try_into().unwrap())
    }

    fn u32(&mut self) -> u32 {
        u32::from_le_bytes(self.take(4).try_into().unwrap())
    }

    fn u64(&mut self) -> u64 {
        u64::from_le_bytes(self.take(8).try_into().unwrap())
    }

    fn rest(&mut self) -> &'a [u8] {
        let part = &self.bytes[self.at..];
        self.at = self.bytes.len();
        part
    }
}

// ── The store ───────────────────────────────────────────────────────────

/// What one call's store holds: an empty WASI (no arguments, environment,
/// files or standard streams) and the call's limits.
struct Ctx {
    wasi: WasiP1Ctx,
    limit: u64,
    /// Memory the call may take without asking; past it each step is
    /// asked for with a `g` frame (`u64::MAX`: never ask).
    free: u64,
    granted: u64,
    deadline: Instant,
    cancelled: bool,
    claim_refused: bool,
}

impl ResourceLimiter for Ctx {
    fn memory_growing(
        &mut self,
        _current: usize,
        desired: usize,
        _maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        let desired = desired as u64;
        if desired > self.limit {
            return Ok(false);
        }
        if desired > self.free && desired > self.granted && serving() {
            let want = desired.div_ceil(GROW_STEP).saturating_mul(GROW_STEP).min(self.limit);
            write_frame(&[b"g", &want.to_le_bytes()]);
            match await_frame(b'G', false) {
                Some(frame) if frame.get(1) == Some(&1) => self.granted = want,
                Some(_) => {
                    self.claim_refused = true;
                    return Ok(false);
                }
                None => {
                    self.cancelled = true;
                    return Err(wasmtime::format_err!("the call was cancelled"));
                }
            }
        }
        Ok(true)
    }

    fn table_growing(
        &mut self,
        _current: usize,
        desired: usize,
        _maximum: Option<usize>,
    ) -> wasmtime::Result<bool> {
        Ok(desired <= MAX_TABLE_ELEMENTS)
    }
}

struct Shared {
    engine: Engine,
    linker: Linker<Ctx>,
}

static SHARED: OnceLock<Shared> = OnceLock::new();

fn shared() -> &'static Shared {
    SHARED.get().expect("the engine")
}

fn setup(o: &Options) -> wasmtime::Result<()> {
    let engine = engine(o)?;
    let mut linker: Linker<Ctx> = Linker::new(&engine);
    wasmtime_wasi::p1::add_to_linker_sync(&mut linker, |ctx: &mut Ctx| &mut ctx.wasi)?;
    linker.func_wrap("alternera", "host_call", host_call)?;
    linker.func_wrap("alternera", "body_read", body_read)?;

    let ticker = engine.clone();
    thread::Builder::new()
        .name("epoch".into())
        .spawn(move || loop {
            thread::sleep(Duration::from_millis(TICK_MS));
            ticker.increment_epoch();
        })
        .expect("the epoch thread");

    let _ = SHARED.set(Shared { engine, linker });
    Ok(())
}

fn new_store(limit: u64, free: u64, timeout_ms: u64) -> Store<Ctx> {
    let ctx = Ctx {
        wasi: WasiCtxBuilder::new().build_p1(),
        limit,
        free,
        granted: 0,
        deadline: Instant::now() + Duration::from_millis(timeout_ms),
        cancelled: false,
        claim_refused: false,
    };
    let mut store = Store::new(&shared().engine, ctx);
    store.limiter(|ctx| ctx);
    // Each tick looks at the clock rather than counting ticks: a sleeping
    // ticker wakes late (on macOS a 2 ms sleep took about 3), so a count
    // of ticks ran half as long again as the time it stood for.
    store.set_epoch_deadline(1);
    store.epoch_deadline_callback(|ctx| {
        if Instant::now() >= ctx.data().deadline {
            Err(Trap::Interrupt.into())
        } else {
            Ok(UpdateDeadline::Continue(1))
        }
    });
    store
}

// ── Host imports ────────────────────────────────────────────────────────

fn memory_of(caller: &mut Caller<'_, Ctx>) -> wasmtime::Result<wasmtime::Memory> {
    match caller.get_export("memory") {
        Some(Extern::Memory(memory)) => Ok(memory),
        _ => Err(wasmtime::format_err!("the module exports no memory")),
    }
}

fn read_guest(
    caller: &mut Caller<'_, Ctx>,
    memory: wasmtime::Memory,
    ptr: i32,
    len: i32,
) -> wasmtime::Result<Vec<u8>> {
    let mut bytes = vec![0u8; len.max(0) as usize];
    memory.read(&mut *caller, ptr as u32 as usize, &mut bytes)?;
    Ok(bytes)
}

/// `alternera.host_call`: the operation goes to the node, which serves it
/// in the process that made the call; the answer is written into a buffer
/// from the guest's own `alternera_alloc`. 0 is a refusal.
fn host_call(
    mut caller: Caller<'_, Ctx>,
    op_ptr: i32,
    op_len: i32,
    arg_ptr: i32,
    arg_len: i32,
) -> wasmtime::Result<i64> {
    if !serving() || Instant::now() >= caller.data().deadline {
        return Ok(0);
    }
    let memory = memory_of(&mut caller)?;
    let op = read_guest(&mut caller, memory, op_ptr, op_len)?;
    let arg = read_guest(&mut caller, memory, arg_ptr, arg_len)?;
    write_frame(&[b"c", &(op.len() as u32).to_le_bytes(), &op, &arg]);

    let reply = match await_frame(b'R', true) {
        Some(frame) => frame,
        None => {
            caller.data_mut().cancelled = true;
            return Err(wasmtime::format_err!("the call was cancelled"));
        }
    };
    if reply.get(1) != Some(&1) {
        return Ok(0);
    }
    let answer = &reply[2..];

    let alloc = match caller.get_export("alternera_alloc") {
        Some(Extern::Func(f)) => f.typed::<i32, i32>(&caller)?,
        _ => return Err(wasmtime::format_err!("the module exports no alternera_alloc")),
    };
    let ptr = alloc.call(&mut caller, answer.len() as i32)?;
    if ptr == 0 {
        return Ok(0);
    }
    memory.write(&mut caller, ptr as u32 as usize, answer)?;
    Ok(((ptr as u32 as i64) << 32) | answer.len() as i64)
}

/// `alternera.body_read`: a range of a body the step holds, asked of the
/// node and held to what fits in guest memory from `ptr`.
fn body_read(
    mut caller: Caller<'_, Ctx>,
    which: i32,
    offset: i64,
    ptr: i32,
    len: i32,
) -> wasmtime::Result<i32> {
    if !serving() {
        return Ok(-1);
    }
    let memory = memory_of(&mut caller)?;
    let room = memory.data_size(&caller).saturating_sub(ptr.max(0) as usize);
    let len = (len.max(0) as usize).min(room) as u32;
    let which: u8 = if which == 1 { 1 } else { 0 };
    write_frame(&[b"b", &[which], &(offset.max(0) as u64).to_le_bytes(), &len.to_le_bytes()]);

    let reply = match await_frame(b'B', false) {
        Some(frame) => frame,
        None => {
            caller.data_mut().cancelled = true;
            return Err(wasmtime::format_err!("the call was cancelled"));
        }
    };
    if reply.get(1) != Some(&1) {
        return Ok(-1);
    }
    let bytes = &reply[2..];
    let bytes = &bytes[..bytes.len().min(len as usize)];
    memory.write(&mut caller, ptr.max(0) as usize, bytes)?;
    Ok(bytes.len() as i32)
}

/// Waits for the frame tagged `want`. Meanwhile, while a host call is
/// served (`nested`), the node may load modules and run nested calls on
/// this port. `None` is a cancel.
fn await_frame(want: u8, nested: bool) -> Option<Vec<u8>> {
    loop {
        let frame = read_frame();
        match frame.first().copied() {
            Some(tag) if tag == want => return Some(frame),
            Some(b'X') => return None,
            Some(b'L') if nested => load(&frame),
            Some(b'U') if nested => unload(&frame),
            Some(b'C') if nested => call(&frame),
            Some(b'H') => hello(),
            Some(tag) => violation(&format!("frame {:?} while waiting for {:?}", tag as char, want as char)),
            None => violation("an empty frame"),
        }
    }
}

// ── Modules ─────────────────────────────────────────────────────────────

struct Loaded {
    pre: InstancePre<Ctx>,
    initialize: bool,
    pinned: bool,
    used: u64,
}

static MODULES: Mutex<Option<HashMap<[u8; 32], Loaded>>> = Mutex::new(None);
static USES: AtomicU64 = AtomicU64::new(0);

fn with_modules<R>(f: impl FnOnce(&mut HashMap<[u8; 32], Loaded>) -> R) -> R {
    let mut guard = MODULES.lock().unwrap();
    f(guard.get_or_insert_with(HashMap::new))
}

fn missing_exports(module: &Module) -> Vec<&'static str> {
    REQUIRED_EXPORTS
        .iter()
        .copied()
        .filter(|name| module.get_export(name).is_none())
        .collect()
}

/// `L`: a compiled module from the node's cache directory, which only the
/// node writes (a compiled file is loaded as native code, unchecked).
fn load(frame: &[u8]) {
    let mut c = Cursor::new(frame);
    c.u8();
    let digest: [u8; 32] = c.take(32).try_into().unwrap();
    let pinned = c.u8() == 1;
    let path = String::from_utf8_lossy(c.rest()).into_owned();

    let loaded = unsafe { Module::deserialize_file(&shared().engine, Path::new(&path)) }
        .and_then(|module| {
            let missing = missing_exports(&module);
            if !missing.is_empty() {
                return Err(wasmtime::format_err!("the module does not export {}", missing.join(", ")));
            }
            let initialize = module.get_export("_initialize").is_some();
            let pre = shared().linker.instantiate_pre(&module)?;
            Ok((pre, initialize))
        });

    match loaded {
        Ok((pre, initialize)) => {
            with_modules(|modules| {
                let used = USES.fetch_add(1, Ordering::Relaxed);
                modules.insert(digest, Loaded { pre, initialize, pinned, used });
                evict(modules);
            });
            write_frame(&[b"l", &[0, initialize as u8]]);
        }
        Err(error) => write_frame(&[b"l", &[1], format!("{error:?}").as_bytes()]),
    }
}

fn evict(modules: &mut HashMap<[u8; 32], Loaded>) {
    while modules.values().filter(|m| !m.pinned).count() > MAX_UNPINNED {
        let oldest = modules
            .iter()
            .filter(|(_, m)| !m.pinned)
            .min_by_key(|(_, m)| m.used)
            .map(|(d, _)| *d);
        match oldest {
            Some(digest) => {
                modules.remove(&digest);
            }
            None => break,
        }
    }
}

fn unload(frame: &[u8]) {
    let mut c = Cursor::new(frame);
    c.u8();
    let digest: [u8; 32] = c.take(32).try_into().unwrap();
    with_modules(|modules| modules.remove(&digest));
    write_frame(&[b"u"]);
}

fn hello() {
    let target = format!("{}-{}", std::env::consts::ARCH, std::env::consts::OS);
    write_frame(&[
        b"h",
        &PROTOCOL.to_le_bytes(),
        &[WASMTIME.len() as u8],
        WASMTIME.as_bytes(),
        target.as_bytes(),
    ]);
}

// ── A call ──────────────────────────────────────────────────────────────

struct Outcome {
    kind: u8,
    memory: u64,
    payload: Vec<u8>,
}

/// `C`: one export of a loaded module in a fresh instance from the pool.
/// The result is written before the store is dropped, so Wasmtime resets
/// the instance's slot while the node already has its answer.
fn call(frame: &[u8]) {
    let mut c = Cursor::new(frame);
    c.u8();
    let digest: [u8; 32] = c.take(32).try_into().unwrap();
    let flags = c.u8();
    let timeout_ms = c.u32() as u64;
    let limit = c.u64();
    let free = c.u64();
    let export_len = c.u16() as usize;
    let export = String::from_utf8_lossy(c.take(export_len)).into_owned();
    let input = c.rest();

    let found = with_modules(|modules| {
        modules.get_mut(&digest).map(|m| {
            m.used = USES.fetch_add(1, Ordering::Relaxed);
            (m.pre.clone(), m.initialize)
        })
    });

    let (outcome, store) = match found {
        None => (
            Outcome { kind: NOT_LOADED, memory: 0, payload: Vec::new() },
            None,
        ),
        Some((pre, initialize)) => {
            let mut store = new_store(limit, free, timeout_ms);
            let outcome = run(&mut store, &pre, initialize, &export, flags, input);
            (outcome, Some(store))
        }
    };

    write_frame(&[
        b"r",
        &[outcome.kind],
        &outcome.memory.to_le_bytes(),
        &outcome.payload,
    ]);
    drop(store);
}

fn run(
    store: &mut Store<Ctx>,
    pre: &InstancePre<Ctx>,
    initialize: bool,
    export: &str,
    flags: u8,
    input: &[u8],
) -> Outcome {
    let instance = match pre.instantiate(&mut *store) {
        Ok(instance) => instance,
        Err(error) => {
            let text = format!("{error:?}");
            let kind = if memory_refusal(&text) || store.data().claim_refused {
                MEMORY_LIMIT
            } else {
                TRAP
            };
            return Outcome {
                kind,
                memory: 0,
                payload: format!("the module could not be instantiated: {text}").into_bytes(),
            };
        }
    };
    let memory = instance.get_memory(&mut *store, "memory");
    let size = |store: &Store<Ctx>| memory.map(|m| m.data_size(store) as u64).unwrap_or(0);

    let result: wasmtime::Result<Vec<u8>> = (|| {
        if initialize {
            instance
                .get_typed_func::<(), ()>(&mut *store, "_initialize")?
                .call(&mut *store, ())?;
        }
        if flags & TAKES_INPUT == 0 {
            let func = instance
                .get_func(&mut *store, export)
                .ok_or_else(|| wasmtime::format_err!("the module does not export {export}"))?;
            let mut results = vec![Val::I64(0); func.ty(&*store).results().len()];
            func.call(&mut *store, &[], &mut results)?;
            let value = match results.first() {
                Some(Val::I32(v)) => *v as i64,
                Some(Val::I64(v)) => *v,
                _ => 0,
            };
            return Ok(value.to_le_bytes().to_vec());
        }
        let memory = memory.ok_or_else(|| wasmtime::format_err!("the module exports no memory"))?;
        let alloc = instance.get_typed_func::<i32, i32>(&mut *store, "alternera_alloc")?;
        let ptr = alloc.call(&mut *store, input.len() as i32)?;
        if ptr == 0 {
            return Err(wasmtime::format_err!(AllocationRefused));
        }
        memory.write(&mut *store, ptr as u32 as usize, input)?;
        let func = instance.get_typed_func::<(i32, i32), i64>(&mut *store, export)?;
        let packed = func.call(&mut *store, (ptr, input.len() as i32))? as u64;
        let (ptr, len) = ((packed >> 32) as usize, (packed & 0xffff_ffff) as usize);
        if ptr == 0 {
            return Ok(Vec::new());
        }
        let mut reply = vec![0u8; len];
        memory.read(&*store, ptr, &mut reply)?;
        Ok(reply)
    })();

    match result {
        Ok(reply) => Outcome { kind: OK, memory: size(store), payload: reply },
        Err(error) => {
            let memory_now = size(store);
            let interrupted = matches!(error.downcast_ref::<Trap>(), Some(Trap::Interrupt));
            if store.data().cancelled || interrupted {
                return Outcome { kind: TIMEOUT, memory: memory_now, payload: Vec::new() };
            }
            if error.downcast_ref::<AllocationRefused>().is_some() || store.data().claim_refused {
                return Outcome { kind: MEMORY_LIMIT, memory: memory_now, payload: Vec::new() };
            }
            if refused_after_trap(store, &instance) {
                return Outcome { kind: MEMORY_LIMIT, memory: memory_now, payload: Vec::new() };
            }
            let text = trap_text(&error);
            let kind = if memory_refusal(&text) { MEMORY_LIMIT } else { TRAP };
            Outcome { kind, memory: memory_now, payload: text.into_bytes() }
        }
    }
}

/// A trap's text as wasmex words it on its first line (`wasm trap: …`),
/// which the framework reads, then the whole error with its backtrace.
fn trap_text(error: &wasmtime::Error) -> String {
    match error.downcast_ref::<Trap>() {
        Some(trap) => format!("wasm trap: {trap}\n{error:?}"),
        None => format!("{error}\n{error:?}"),
    }
}

#[derive(Debug)]
struct AllocationRefused;

impl std::fmt::Display for AllocationRefused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the guest's allocator refused the input")
    }
}

impl std::error::Error for AllocationRefused {}

/// A guest whose language aborts on a refused allocation traps; it says so
/// through `alternera_allocation_refused`, asked after the trap within
/// what is left of the call's deadline (at most a second): the node kills
/// the process shortly past the deadline, so the question never outlives
/// it. Past the deadline it is not asked and the trap stands.
fn refused_after_trap(store: &mut Store<Ctx>, instance: &wasmtime::Instance) -> bool {
    let now = Instant::now();
    if now >= store.data().deadline {
        return false;
    }
    match instance.get_typed_func::<(), i32>(&mut *store, "alternera_allocation_refused") {
        Ok(func) => {
            let deadline = store.data().deadline.min(now + Duration::from_millis(1_000));
            store.data_mut().deadline = deadline;
            store.set_epoch_deadline(1);
            matches!(func.call(&mut *store, ()), Ok(1))
        }
        Err(_) => false,
    }
}

fn memory_refusal(text: &str) -> bool {
    text.contains("memory minimum size") || text.contains("exceeds memory limits")
        || text.contains("resource limiter")
}

// ── Modes ───────────────────────────────────────────────────────────────

fn serve(o: Options) {
    if let Err(error) = setup(&o) {
        fail(&format!("the engine could not be made: {error:?}"));
    }
    *IO.lock().unwrap() = Some(Io {
        input: BufReader::with_capacity(1 << 16, io::stdin()),
        output: BufWriter::with_capacity(1 << 16, io::stdout()),
    });
    loop {
        let frame = read_frame();
        match frame.first().copied() {
            Some(b'H') => hello(),
            Some(b'L') => load(&frame),
            Some(b'U') => unload(&frame),
            Some(b'C') => call(&frame),
            // A cancel that crossed its call's result.
            Some(b'X') => {}
            Some(tag) => violation(&format!("frame {:?} outside a call", tag as char)),
            None => violation("an empty frame"),
        }
    }
}

/// One line on stdout: `ok INIT ABI`, `missing NAMES` or `error TEXT`.
fn compile(input: &str, output: &str, o: Options) {
    if let Err(error) = setup(&o) {
        fail(&format!("the engine could not be made: {error:?}"));
    }
    let wasm = std::fs::read(input).unwrap_or_else(|e| fail(&format!("cannot read {input}: {e}")));
    let module = match Module::new(&shared().engine, &wasm) {
        Ok(module) => module,
        Err(error) => return answer(&format!("error compile {}", one_line(&format!("{error:?}")))),
    };
    let missing = missing_exports(&module);
    if !missing.is_empty() {
        return answer(&format!("missing {}", missing.join(",")));
    }
    let pre = match shared().linker.instantiate_pre(&module) {
        Ok(pre) => pre,
        Err(error) => return answer(&format!("error link {}", one_line(&format!("{error:?}")))),
    };
    let initialize = module.get_export("_initialize").is_some();
    let probe_limit = o.max_memory.min(64 * 1024 * 1024);
    let mut store = new_store(probe_limit, u64::MAX, 5_000);
    let outcome = run(&mut store, &pre, initialize, "alternera_abi", 0, &[]);
    drop(store);
    if outcome.kind != OK {
        let text = String::from_utf8_lossy(&outcome.payload).into_owned();
        return answer(&format!("error abi {} {}", outcome.kind, one_line(&text)));
    }
    let abi = i64::from_le_bytes(outcome.payload[..8].try_into().unwrap());

    let bytes = match module.serialize() {
        Ok(bytes) => bytes,
        Err(error) => return answer(&format!("error serialize {}", one_line(&format!("{error:?}")))),
    };
    let partial = format!("{output}.partial");
    if let Err(e) = std::fs::write(&partial, &bytes).and_then(|_| std::fs::rename(&partial, output)) {
        fail(&format!("cannot write {output}: {e}"));
    }
    answer(&format!("ok {} {}", initialize as u8, abi));
}

fn one_line(text: &str) -> String {
    text.replace('\n', " | ")
}

fn answer(line: &str) {
    println!("{line}");
}

/// No core file: this process's memory holds the bodies and the secret
/// values of the call it ran last. On Linux it also dies with its parent.
fn harden() {
    unsafe {
        let none = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        libc::setrlimit(libc::RLIMIT_CORE, &none);
        #[cfg(target_os = "linux")]
        {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
        }
    }
}

fn main() {
    harden();
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("serve") => {
            let o = Options::parse(&args[2..]);
            // Nested calls run on this thread's stack, one level per
            // `pipeline.call`: room for the runner's depth limit.
            let server = thread::Builder::new()
                .name("serve".into())
                .stack_size(64 * 1024 * 1024)
                .spawn(move || serve(o))
                .expect("the serving thread");
            let _ = server.join();
        }
        Some("compile") if args.len() >= 4 => {
            let o = Options::parse(&args[4..]);
            compile(&args[2], &args[3], o);
        }
        Some("version") => println!("alternera_wasm_host protocol {PROTOCOL} wasmtime {WASMTIME} abi {ABI}"),
        _ => fail("usage: alternera_wasm_host serve|compile IN OUT|version [--max-memory BYTES] [--instances N] [--keep-resident BYTES]"),
    }
}
