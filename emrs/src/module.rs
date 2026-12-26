//! The module side of the protocol between `emrs.el` and a module:
//! initialisation, the `M--emrs-*` functions, and the wake-up pipe.

use crate::convert::de::from_lisp;
use crate::convert::ser::SerError;
use crate::crt;
use crate::error::{Error, ErrorKind, Fail};
use crate::ffi::env::{Env, Exit, Value};
use crate::ffi::sys;
use crate::payload::{Payload, drop_contained};
use crate::runtime::cancel::CancelToken;
use crate::runtime::core::{Core, Delivery, StreamEnd};
use crate::runtime::instance::{Actor, AnyActor, Mode, Service};
use std::os::raw::{c_int, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

/// Version of the interface between `emrs.el` and modules.
pub const PROTOCOL: i64 = 1;

/// A service registered by [`crate::module!`].
pub struct ServiceEntry {
    name: &'static str,
    start: fn(&Arc<Core>, &Env, Value) -> Result<u64, Fail>,
}

/// Registry entry for service `S`.
pub fn entry<S: Service>() -> ServiceEntry {
    ServiceEntry { name: S::NAME, start: start_service::<S> }
}

fn start_service<S: Service>(core: &Arc<Core>, env: &Env, args: Value) -> Result<u64, Fail> {
    let args: S::Args = from_lisp(env, args)?;
    Ok(Actor::<S>::spawn(core, args)?.shared().id)
}

struct Module {
    name: &'static str,
    version: &'static str,
    core: Arc<Core>,
    /// Write end of the wake-up pipe, or -1 while there is none. The lock is
    /// held across every write and across swap-and-close, so a wake-up can
    /// never write to a descriptor number that was closed and reused.
    fd: Arc<Mutex<c_int>>,
    services: Vec<ServiceEntry>,
}

/// Write the wake-up byte if a pipe is attached.
fn wake(fd: &Mutex<c_int>) {
    let fd = fd.lock().unwrap();
    if *fd >= 0 {
        // A failed write means the pipe is gone; emrs.el re-attaches and drains.
        unsafe {
            crt::write(*fd, b"!".as_ptr() as *const c_void, 1);
        }
    }
}

/// Install `new` as the wake-up descriptor and close the previous one.
fn replace_fd(fd: &Mutex<c_int>, new: c_int) {
    let mut fd = fd.lock().unwrap();
    let old = std::mem::replace(&mut *fd, new);
    if old >= 0 {
        unsafe {
            crt::close(old);
        }
    }
}

/// Convert a payload. A panic in a user `Serialize` impl and a Lisp error
/// become an error of this value only, so that they cannot take the rest of a
/// drain with them. `SerError::Exit` means that a quit or a throw is pending.
fn encode(env: &Env, payload: &dyn Payload) -> Result<Value, SerError> {
    let result = catch_unwind(AssertUnwindSafe(|| payload.to_lisp(env)));
    // Look at the environment, not at `result`: a `Serialize` impl can hide
    // the exit it was told about.
    if env.exit_pending() {
        return Err(match env.clear_error() {
            Some(symbol) => SerError::Msg(format!("Lisp error while encoding the value: {symbol}")),
            None => SerError::Exit,
        });
    }
    result.unwrap_or_else(|panic| {
        drop_contained(panic);
        Err(SerError::Msg("panic while encoding the value".to_string()))
    })
}

type Handler = fn(&Env, &Module, &[Value]) -> Result<Value, Fail>;

/// Body shared by all protocol functions: build the safe wrappers, contain
/// panics, and turn failures into Lisp signals.
unsafe fn run(
    env: *mut sys::emacs_env,
    nargs: isize,
    args: *mut sys::emacs_value,
    data: *mut c_void,
    handler: Handler,
) -> sys::emacs_value {
    let env = unsafe { Env::from_raw(env) };
    let module = unsafe { &*(data as *const Module) };
    let args: &[Value] =
        if nargs == 0 { &[] } else { unsafe { std::slice::from_raw_parts(args as *const Value, nargs as usize) } };
    let fail = match catch_unwind(AssertUnwindSafe(|| handler(&env, module, args))) {
        Ok(Ok(value)) => return value.0,
        Ok(Err(fail)) => fail,
        Err(panic) => {
            drop_contained(panic);
            Fail::Error(Error::with_kind(ErrorKind::Protocol, "panic inside an emrs protocol function"))
        }
    };
    if let Fail::Error(error) = fail {
        signal_error(&env, &error);
    }
    std::ptr::null_mut()
}

/// Leave `(signal 'emrs-error (KIND MESSAGE DATA))` pending.
fn signal_error(env: &Env, error: &Error) {
    let build = || -> Result<(Value, Value), Exit> {
        let data = error_data(env, error)?;
        let payload = env.list(&[env.intern(error.kind.as_str())?, env.make_string(&error.message)?, data])?;
        Ok((env.intern("emrs-error")?, payload))
    };
    if let Ok((symbol, payload)) = build() {
        env.signal(symbol, payload);
    }
}

/// The data of `error`, or nil if there is none or it cannot be encoded.
fn error_data(env: &Env, error: &Error) -> Result<Value, Exit> {
    match error.data.as_ref().map(|data| encode(env, data.as_ref())) {
        Some(Ok(value)) => Ok(value),
        Some(Err(SerError::Exit)) => Err(Exit),
        Some(Err(SerError::Msg(_))) | None => env.nil(),
    }
}

fn error_plist(env: &Env, error: &Error) -> Result<Value, Exit> {
    let data = error_data(env, error)?;
    env.list(&[
        env.intern(":kind")?,
        env.intern(error.kind.as_str())?,
        env.intern(":message")?,
        env.make_string(&error.message)?,
        env.intern(":data")?,
        data,
    ])
}

fn optional_error(env: &Env, error: &Option<Error>) -> Result<Value, Exit> {
    match error {
        Some(error) => error_plist(env, error),
        None => env.nil(),
    }
}

fn record(env: &Env, kind: &str, instance: Option<u64>, call: Option<u64>, payload: Value) -> Result<Value, Exit> {
    let id = |n: Option<u64>| match n {
        Some(n) => env.make_big(false, n as u128),
        None => env.nil(),
    };
    env.call("vector", &[env.intern(kind)?, id(instance)?, id(call)?, payload])
}

fn instance_arg(env: &Env, module: &Module, value: Value) -> Result<Arc<dyn AnyActor>, Fail> {
    let id = env.extract_i64(value)?;
    let actor = u64::try_from(id).ok().and_then(|id| module.core.get(id));
    actor.ok_or_else(|| Fail::Error(Error::with_kind(ErrorKind::Stopped, "the instance is not running")))
}

fn call_arg(env: &Env, value: Value) -> Result<u64, Fail> {
    u64::try_from(env.extract_i64(value)?)
        .map_err(|_| Fail::Error(Error::with_kind(ErrorKind::Protocol, "call id must not be negative")))
}

fn info(env: &Env, module: &Module, _: &[Value]) -> Result<Value, Fail> {
    let mut services = Vec::new();
    for service in &module.services {
        services.push(env.make_string(service.name)?);
    }
    Ok(env.list(&[
        env.intern(":protocol")?,
        env.make_i64(PROTOCOL)?,
        env.intern(":emrs")?,
        env.make_string(env!("CARGO_PKG_VERSION"))?,
        env.intern(":module")?,
        env.make_string(module.name)?,
        env.intern(":version")?,
        env.make_string(module.version)?,
        env.intern(":services")?,
        env.list(&services)?,
        env.intern(":target")?,
        env.make_string(env!("EMRS_TARGET"))?,
    ])?)
}

fn attach(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    let fd = env.open_channel(args[0])?;
    unsafe { crt::prepare(fd) };
    replace_fd(&module.fd, fd);
    Ok(env.nil()?)
}

fn start(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    let name: String = from_lisp(env, args[0])?;
    let Some(service) = module.services.iter().find(|s| s.name == name) else {
        let message = format!("module {} has no service named \"{name}\"", module.name);
        return Err(Fail::Error(Error::with_kind(ErrorKind::Protocol, message)));
    };
    let id = (service.start)(&module.core, env, args[1])?;
    Ok(env.make_big(false, id as u128)?)
}

fn send(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    let actor = instance_arg(env, module, args[0])?;
    let (call, mode) = if env.is_not_nil(args[3]) {
        let mode = match env.symbol_name(args[3])?.as_str() {
            "call" => Mode::Call,
            "stream" => Mode::Stream,
            other => {
                let message = format!("unknown request mode `{other}`");
                return Err(Fail::Error(Error::with_kind(ErrorKind::Protocol, message)));
            }
        };
        (Some(call_arg(env, args[2])?), mode)
    } else {
        (None, Mode::Send)
    };
    actor.send_lisp(env, args[1], call, mode)?;
    Ok(env.nil()?)
}

fn cancel(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    let call = call_arg(env, args[1])?;
    if let Ok(actor) = instance_arg(env, module, args[0]) {
        actor.shared().cancel_call(call);
    }
    Ok(env.nil()?)
}

fn stop(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    if let Ok(actor) = instance_arg(env, module, args[0]) {
        actor.request_stop();
    }
    Ok(env.nil()?)
}

/// A stream that must be cancelled because an item could not be encoded.
struct BrokenStream<'d> {
    instance: u64,
    call: u64,
    discard: &'d AtomicBool,
    token: &'d CancelToken,
}

fn drain(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    let max = usize::try_from(env.extract_i64(args[0])?).unwrap_or(1).max(1);
    let deliveries = module.core.fetch(max);
    // Nothing is consumed before the whole list exists. If a quit ends the
    // conversion, Emacs gets none of the records, so all deliveries go back.
    let mut broken = Vec::new();
    match convert(env, &deliveries, &mut broken) {
        Ok(records) => {
            for stream in broken {
                if let Some(actor) = module.core.get(stream.instance) {
                    actor.shared().cancel_call(stream.call);
                }
                stream.discard.store(true, Ordering::SeqCst);
                stream.token.cancel();
            }
            module.core.release(&deliveries);
            module.core.dispose(deliveries);
            Ok(records)
        }
        Err(Exit) => {
            module.core.put_back(deliveries);
            Err(Fail::Exit)
        }
    }
}

/// Build the list of records for `deliveries`. Has no effect outside the Lisp
/// environment; the streams to cancel are added to `broken`.
fn convert<'d>(env: &Env, deliveries: &'d [Delivery], broken: &mut Vec<BrokenStream<'d>>) -> Result<Value, Exit> {
    let mut records = Vec::new();
    let mut rest = deliveries;
    while let Some((delivery, tail)) = rest.split_first() {
        rest = tail;
        match delivery {
            Delivery::Event { instance, payload } => match encode(env, payload.as_ref()) {
                Ok(value) => records.push(record(env, "event", Some(*instance), None, value)?),
                Err(SerError::Exit) => return Err(Exit),
                Err(SerError::Msg(message)) => {
                    let text = format!("instance {instance}: an event could not be encoded: {message}");
                    let payload = env.cons(env.intern("error")?, env.make_string(&text)?)?;
                    records.push(record(env, "log", None, None, payload)?);
                }
            },
            Delivery::Reply { instance, call, payload } => match encode(env, payload.as_ref()) {
                Ok(value) => records.push(record(env, "reply", Some(*instance), Some(*call), value)?),
                Err(SerError::Exit) => return Err(Exit),
                Err(SerError::Msg(message)) => {
                    let error = Error::with_kind(ErrorKind::Encode, message);
                    records.push(record(env, "error", Some(*instance), Some(*call), error_plist(env, &error)?)?);
                }
            },
            Delivery::Error { instance, call, error } => {
                records.push(record(env, "error", Some(*instance), Some(*call), error_plist(env, error)?)?);
            }
            Delivery::Item { instance, call, payload, token, discard, .. } => {
                // Merge the run of items of this stream into one record.
                let mut run = vec![payload];
                while let Some((Delivery::Item { instance: i, call: c, payload, .. }, tail)) = rest.split_first() {
                    if (i, c) != (instance, call) {
                        break;
                    }
                    run.push(payload);
                    rest = tail;
                }
                let is_broken = broken.iter().any(|s| (s.instance, s.call) == (*instance, *call));
                if is_broken || discard.load(Ordering::SeqCst) {
                    continue;
                }
                let mut values = Vec::with_capacity(run.len());
                let mut failure = None;
                for payload in run {
                    match encode(env, payload.as_ref()) {
                        Ok(value) => values.push(value),
                        Err(SerError::Exit) => return Err(Exit),
                        Err(SerError::Msg(message)) => {
                            failure = Some(message);
                            break;
                        }
                    }
                }
                if !values.is_empty() {
                    records.push(record(env, "items", Some(*instance), Some(*call), env.list(&values)?)?);
                }
                if let Some(message) = failure {
                    broken.push(BrokenStream { instance: *instance, call: *call, discard, token });
                    let error = Error::with_kind(ErrorKind::Encode, message);
                    let payload = env.cons(env.intern("failed")?, error_plist(env, &error)?)?;
                    records.push(record(env, "end", Some(*instance), Some(*call), payload)?);
                }
            }
            Delivery::End { instance, call, status, error } => {
                let status = env.intern(if *status == StreamEnd::Done { "done" } else { "failed" })?;
                let payload = env.cons(status, optional_error(env, error)?)?;
                records.push(record(env, "end", Some(*instance), Some(*call), payload)?);
            }
            Delivery::State { instance, state, error } => {
                let payload = env.cons(env.intern(state.as_str())?, optional_error(env, error)?)?;
                records.push(record(env, "state", Some(*instance), None, payload)?);
            }
            Delivery::Log { level, message } => {
                let payload = env.cons(env.intern(level.as_str())?, env.make_string(message)?)?;
                records.push(record(env, "log", None, None, payload)?);
            }
        }
    }
    env.list(&records)
}

fn shutdown(env: &Env, module: &Module, args: &[Value]) -> Result<Value, Fail> {
    let seconds = env.extract_float(env.call("float", &[args[0]])?)?;
    // The wake-up descriptor stays open: if the user cancels the exit, the
    // module must still be able to wake Emacs. The process exit closes it.
    let all_stopped = module.core.shutdown(Duration::from_secs_f64(seconds.clamp(0.0, 3600.0)));
    Ok(if all_stopped { env.t()? } else { env.nil()? })
}

macro_rules! protocol_fn {
    ($name:ident => $handler:path) => {
        unsafe extern "C" fn $name(
            env: *mut sys::emacs_env,
            nargs: isize,
            args: *mut sys::emacs_value,
            data: *mut c_void,
        ) -> sys::emacs_value {
            unsafe { run(env, nargs, args, data, $handler) }
        }
    };
}

protocol_fn!(raw_info => info);
protocol_fn!(raw_attach => attach);
protocol_fn!(raw_start => start);
protocol_fn!(raw_send => send);
protocol_fn!(raw_cancel => cancel);
protocol_fn!(raw_stop => stop);
protocol_fn!(raw_drain => drain);
protocol_fn!(raw_shutdown => shutdown);

fn define(env: &Env, module: &'static Module) -> Result<(), Exit> {
    let functions: [(&str, isize, sys::emacs_function); 8] = [
        ("info", 0, raw_info),
        ("attach", 1, raw_attach),
        ("start", 2, raw_start),
        ("send", 4, raw_send),
        ("cancel", 2, raw_cancel),
        ("stop", 1, raw_stop),
        ("drain", 1, raw_drain),
        ("shutdown", 1, raw_shutdown),
    ];
    let data = module as *const Module as *mut c_void;
    for (op, arity, function) in functions {
        let symbol = env.intern(&format!("{}--emrs-{op}", module.name))?;
        let function = env.make_function(arity, arity, function, data)?;
        env.call("fset", &[symbol, function])?;
    }
    env.call("provide", &[env.intern(&format!("{}-module", module.name))?])?;
    Ok(())
}

/// Entry point called by the code [`crate::module!`] generates.
///
/// # Safety
/// `runtime` must be the pointer Emacs passed to `emacs_module_init`.
pub unsafe fn init(
    runtime: *mut c_void,
    name: &'static str,
    version: &'static str,
    services: Vec<ServiceEntry>,
) -> c_int {
    let runtime = runtime as *mut sys::emacs_runtime;
    if unsafe { (*runtime).size } < std::mem::size_of::<sys::emacs_runtime>() as isize {
        return 1;
    }
    let raw_env = unsafe { ((*runtime).get_environment)(runtime) };
    if unsafe { (*raw_env).size } < std::mem::size_of::<sys::emacs_env>() as isize {
        return 2;
    }
    let mut names: Vec<&str> = services.iter().map(|s| s.name).collect();
    names.sort_unstable();
    if names.windows(2).any(|pair| pair[0] == pair[1]) {
        return 3;
    }
    let fd = Arc::new(Mutex::new(-1));
    let wake_fd = fd.clone();
    let core = Core::new(name, move || wake(&wake_fd));
    let module: &'static Module = Box::leak(Box::new(Module { name, version, core, fd, services }));
    let env = unsafe { Env::from_raw(raw_env) };
    match catch_unwind(AssertUnwindSafe(|| define(&env, module))) {
        Ok(Ok(())) => 0,
        _ => 4,
    }
}

/// Define the entry point of an Emacs module that hosts the given services.
///
/// ```ignore
/// emrs::module!("git-rs", [Git, Blame]);
/// ```
///
/// The module must be built as a `cdylib` with `panic = "unwind"` and
/// installed as `git-rs-module` plus the platform's module suffix;
/// `cargo emacs build` does both.
#[macro_export]
macro_rules! module {
    ($name:literal, [$($service:ty),+ $(,)?]) => {
        #[cfg(panic = "abort")]
        compile_error!("emrs modules must be built with panic = \"unwind\"; a panic would otherwise abort Emacs");

        #[unsafe(no_mangle)]
        #[allow(non_upper_case_globals)]
        pub static plugin_is_GPL_compatible: ::std::os::raw::c_int = 0;

        /// # Safety
        /// Called by Emacs when it loads the module.
        #[unsafe(no_mangle)]
        pub unsafe extern "C" fn emacs_module_init(runtime: *mut ::std::os::raw::c_void) -> ::std::os::raw::c_int {
            unsafe {
                $crate::__private::init(
                    runtime,
                    $name,
                    env!("CARGO_PKG_VERSION"),
                    vec![$($crate::__private::entry::<$service>()),+],
                )
            }
        }
    };
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ffi::fake::Fake;
    use serde::Serialize;
    use std::sync::atomic::AtomicUsize;

    /// A value that panics while it is serialized.
    struct Explosive;

    impl Serialize for Explosive {
        fn serialize<S: serde::Serializer>(&self, _: S) -> Result<S::Ok, S::Error> {
            panic!("serializer exploded")
        }
    }

    /// Serializes as a number and panics when it is dropped.
    struct DropBomb(u32);

    impl Serialize for DropBomb {
        fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
            serializer.serialize_u32(self.0)
        }
    }

    impl Drop for DropBomb {
        fn drop(&mut self) {
            panic!("drop exploded")
        }
    }

    fn module() -> Module {
        let core = Core::new("test", || {});
        Module { name: "test", version: "0", core, fd: Arc::new(Mutex::new(-1)), services: Vec::new() }
    }

    fn reply(call: u64, payload: impl Payload) -> Delivery {
        Delivery::Reply { instance: 1, call, payload: Box::new(payload) }
    }

    fn item(call: u64, payload: impl Payload) -> Delivery {
        Delivery::Item {
            instance: 1,
            call,
            payload: Box::new(payload),
            stream: None,
            discard: Arc::new(AtomicBool::new(false)),
            token: CancelToken::new(),
        }
    }

    fn try_drain(fake: &mut Fake, module: &Module) -> Result<String, Fail> {
        let env = fake.env();
        let max = env.make_i64(512).unwrap();
        let records = drain(&env, module, &[max])?;
        Ok(fake.print(records))
    }

    fn drained(fake: &mut Fake, module: &Module) -> String {
        try_drain(fake, module).unwrap_or_else(|_| panic!("drain failed: {:?}", fake.pending()))
    }

    #[test]
    fn a_module_name_may_be_non_ascii() {
        let mut fake = Fake::new();
        let mut module = module();
        module.name = "größe";
        define(&fake.env(), Box::leak(Box::new(module))).unwrap();
        let info = fake.read("größe--emrs-info");
        assert!(fake.is_defined(info));
    }

    #[test]
    fn a_panicking_error_payload_keeps_the_rest_of_the_drain() {
        let module = module();
        module.core.push(reply(1, 1u32));
        let error = Error::with_data("bad", Explosive);
        module.core.push(Delivery::Error { instance: 1, call: 2, error });
        module.core.push(reply(3, 3u32));
        let mut fake = Fake::new();
        assert_eq!(
            drained(&mut fake, &module),
            "([reply 1 1 1] [error 1 2 (:kind service :message \"bad\" :data nil)] [reply 1 3 3])"
        );
    }

    #[test]
    fn a_payload_that_panics_when_dropped_keeps_the_rest_of_the_drain() {
        let module = module();
        module.core.push(reply(1, DropBomb(1)));
        module.core.push(item(2, DropBomb(2)));
        module.core.push(item(2, DropBomb(3)));
        module.core.push(reply(3, 4u32));
        let mut fake = Fake::new();
        assert_eq!(drained(&mut fake, &module), "([reply 1 1 1] [items 1 2 (2 3)] [reply 1 3 4])");
        assert_eq!(
            drained(&mut fake, &module),
            "([log nil nil (error . \"panic while dropping 3 delivered value(s)\")])"
        );
    }

    #[test]
    fn a_quit_puts_everything_back_in_order_and_propagates() {
        let wakes = Arc::new(AtomicUsize::new(0));
        let counter = wakes.clone();
        let mut module = module();
        module.core = Core::new("test", move || {
            counter.fetch_add(1, Ordering::SeqCst);
        });
        for call in 1..=3 {
            module.core.push(reply(call, call));
        }
        let mut fake = Fake::new();
        for calls in 1..=4 {
            let before = wakes.load(Ordering::SeqCst);
            fake.signal_in(calls, "quit");
            assert!(matches!(try_drain(&mut fake, &module), Err(Fail::Exit)));
            assert_eq!(fake.pending().as_deref(), Some("(quit . nil)"));
            assert_eq!(wakes.load(Ordering::SeqCst), before + 1, "Emacs is told to drain again");
            fake.env().clear_exit();
        }
        module.core.push(reply(4, 4u32));
        assert_eq!(drained(&mut fake, &module), "([reply 1 1 1] [reply 1 2 2] [reply 1 3 3] [reply 1 4 4])");
    }

    #[test]
    fn a_stream_with_a_bad_item_still_ends_after_a_quit() {
        let module = module();
        module.core.push(item(1, 1u32));
        module.core.push(item(1, Explosive));
        module.core.push(reply(2, 2u32));
        let mut fake = Fake::new();
        // The items, the item list, the end and its error take fewer calls
        // than this; the quit arrives in the record of the reply.
        fake.signal_in(6, "quit");
        assert!(matches!(try_drain(&mut fake, &module), Err(Fail::Exit)));
        fake.env().clear_exit();
        assert_eq!(
            drained(&mut fake, &module),
            "([items 1 1 (1)] \
             [end 1 1 (failed :kind encode :message \"panic while encoding the value\" :data nil)] \
             [reply 1 2 2])"
        );
    }

    #[test]
    fn a_lisp_error_during_a_conversion_fails_only_that_value() {
        let module = module();
        module.core.push(reply(1, vec![1u32]));
        module.core.push(reply(2, 2u32));
        let mut fake = Fake::new();
        fake.signal_in(1, "overflow-error");
        assert_eq!(
            drained(&mut fake, &module),
            "([error 1 1 (:kind encode :message \"Lisp error while encoding the value: overflow-error\" :data nil)] \
             [reply 1 2 2])"
        );
    }

    #[test]
    fn a_swallowed_quit_in_a_serialize_impl_still_propagates() {
        /// Replaces every error of the serializer by its own.
        struct Swallows;
        impl Serialize for Swallows {
            fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
                vec![1u32].serialize(serializer).map_err(|_| serde::ser::Error::custom("mine"))
            }
        }
        let module = module();
        module.core.push(reply(1, Swallows));
        let mut fake = Fake::new();
        fake.signal_in(1, "quit");
        assert!(matches!(try_drain(&mut fake, &module), Err(Fail::Exit)));
        fake.env().clear_exit();
        assert_eq!(drained(&mut fake, &module), "([reply 1 1 (1)])");
    }
}

#[cfg(all(test, unix))]
mod wake_tests {
    use super::*;
    use crate::ffi::fake::Fake;
    use std::sync::atomic::AtomicUsize;

    /// The read and the write end of a new pipe.
    fn pipe() -> (c_int, c_int) {
        let mut fds = [0; 2];
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        (fds[0], fds[1])
    }

    /// A module attached to the write end `fd`, as `emrs.el` does it.
    fn attached(fd: c_int) -> Module {
        let module = Module {
            name: "test",
            version: "0",
            core: Core::new("test", || {}),
            fd: Arc::new(Mutex::new(-1)),
            services: Vec::new(),
        };
        let mut fake = Fake::new();
        fake.set_channel(fd);
        let env = fake.env();
        let process = env.nil().unwrap();
        assert!(attach(&env, &module, &[process]).is_ok());
        module
    }

    #[test]
    fn a_wake_up_writes_one_byte() {
        let (read, write) = pipe();
        let module = attached(write);
        wake(&module.fd);
        replace_fd(&module.fd, -1);
        let mut buffer = [0u8; 8];
        let count = unsafe { libc::read(read, buffer.as_mut_ptr() as *mut c_void, buffer.len()) };
        assert_eq!((count, buffer[0]), (1, b'!'), "one byte, then the end of the pipe");
        unsafe { libc::close(read) };
    }

    #[test]
    fn subprocesses_do_not_inherit_the_wake_up_descriptor() {
        let (read, write) = pipe();
        let module = attached(write);
        let flags = unsafe { libc::fcntl(write, libc::F_GETFD) };
        assert_eq!(flags & libc::FD_CLOEXEC, libc::FD_CLOEXEC);
        replace_fd(&module.fd, -1);
        unsafe { libc::close(read) };
    }

    #[test]
    fn a_wake_up_on_a_closed_pipe_raises_no_sigpipe() {
        static SIGNALS: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn count(_: c_int) {
            SIGNALS.fetch_add(1, Ordering::SeqCst);
        }
        fn blocked_or_pending() -> (c_int, c_int) {
            unsafe {
                let mut blocked: libc::sigset_t = std::mem::zeroed();
                let mut pending: libc::sigset_t = std::mem::zeroed();
                libc::pthread_sigmask(libc::SIG_BLOCK, std::ptr::null(), &mut blocked);
                libc::sigpending(&mut pending);
                (libc::sigismember(&blocked, libc::SIGPIPE), libc::sigismember(&pending, libc::SIGPIPE))
            }
        }
        let (read, write) = pipe();
        let module = attached(write);
        unsafe { libc::close(read) };
        let previous = unsafe { libc::signal(libc::SIGPIPE, count as extern "C" fn(c_int) as libc::sighandler_t) };
        wake(&module.fd);
        let after = blocked_or_pending();
        let signals = SIGNALS.load(Ordering::SeqCst);
        // The handler is in place: a plain write does raise the signal.
        let (read, plain) = pipe();
        unsafe {
            libc::close(read);
            libc::write(plain, b"!".as_ptr() as *const c_void, 1);
            libc::close(plain);
            libc::signal(libc::SIGPIPE, previous);
        }
        assert_eq!(SIGNALS.load(Ordering::SeqCst), signals + 1);
        assert_eq!(signals, 0);
        assert_eq!(after, (0, 0), "the signal is neither left blocked nor pending");
        replace_fd(&module.fd, -1);
    }
}
