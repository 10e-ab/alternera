//! The guest side of the Alternera WebAssembly module interface, version 0,
//! for modules written in Rust.
//!
//! The interface itself is described in `c_src/alternera_guest.h` of the
//! framework package; this crate is the same contract in Rust. A module is
//! a `cdylib` built for `wasm32-wasip1` that names its functions with
//! [`export!`]:
//!
//! ```ignore
//! use alternera_guest::{Env, Failure, Problem, Reply};
//!
//! fn run(config: &str, env: &Env) -> Result<Reply, Failure> {
//!     let body = env.body().unwrap_or_default();
//!     Ok(Reply::bytes(body).content_type("text/plain"))
//! }
//!
//! fn check(config: &str) -> Vec<Problem> {
//!     if config.trim().is_empty() { vec![Problem::new("say something")] } else { vec![] }
//! }
//!
//! alternera_guest::export!(run, check);
//! ```
//!
//! `run` is called once for each call of the step, with the step's
//! configuration text and the [`Env`] it reads; `check` validates the
//! configuration text when the step is saved. [`export!`]`(run)` alone
//! accepts any configuration.
//!
//! A module that reaches the proxy's stores, pipelines, tenant variables or
//! secrets declares them as named parameters with [`uses!`], which writes
//! the `alternera.uses` custom section and the typed handles the helpers in
//! [`store`], [`pipeline`] and [`tenant`] take. A module without it may make
//! no host call but [`log`].
//!
//! The proxy instantiates the module afresh for every call and discards it
//! after, so nothing kept in a static reaches the next call.

#![warn(missing_docs)]

mod abi;
mod allocator;
mod env;
mod host;
pub mod pipeline;
mod reply;
pub mod store;
pub mod tenant;
pub mod uses;

pub use allocator::{Allocator, allocation_refused};
pub use env::{Env, Mode, Side};
pub use host::{HostError, Named, host_call, log};
pub use reply::{Failure, Problem, Reply, fail};
pub use serde_json;
pub use serde_json::{Value, json};

/// The interface version this crate speaks, what `alternera_abi` answers.
pub const ABI: i32 = 0;

/// The default `check`: any configuration is accepted.
pub fn accept_any(_config: &str) -> Vec<Problem> {
    Vec::new()
}

#[doc(hidden)]
pub mod __private {
    pub use crate::abi::{alloc, check, run};
}

/// Defines the module's exports: `alternera_abi`, `alternera_alloc`,
/// `alternera_run`, `alternera_check` and `alternera_allocation_refused`,
/// and installs [`Allocator`] as the global allocator.
///
/// `export!(run)` takes a `fn(&str, &Env) -> Result<Reply, Failure>` and
/// accepts any configuration on save; `export!(run, check)` also takes a
/// `fn(&str) -> Vec<Problem>`. Use it once, in the crate that builds the
/// module.
#[macro_export]
macro_rules! export {
    ($run:path) => {
        $crate::export!($run, $crate::accept_any);
    };
    ($run:path, $check:path) => {
        #[global_allocator]
        static __ALTERNERA_ALLOCATOR: $crate::Allocator = $crate::Allocator;

        #[doc(hidden)]
        #[unsafe(export_name = "alternera_abi")]
        pub extern "C" fn __alternera_abi() -> i32 {
            $crate::ABI
        }

        #[doc(hidden)]
        #[unsafe(export_name = "alternera_alloc")]
        pub extern "C" fn __alternera_alloc(len: i32) -> i32 {
            $crate::__private::alloc(len)
        }

        #[doc(hidden)]
        #[unsafe(export_name = "alternera_run")]
        pub extern "C" fn __alternera_run(ptr: i32, len: i32) -> i64 {
            $crate::__private::run(ptr, len, $run)
        }

        #[doc(hidden)]
        #[unsafe(export_name = "alternera_check")]
        pub extern "C" fn __alternera_check(ptr: i32, len: i32) -> i64 {
            $crate::__private::check(ptr, len, $check)
        }

        #[doc(hidden)]
        #[unsafe(export_name = "alternera_allocation_refused")]
        pub extern "C" fn __alternera_allocation_refused() -> i32 {
            $crate::allocation_refused() as i32
        }
    };
}

/// Declares the module's named parameters: writes the `alternera.uses`
/// custom section, and a module `params` of typed handles for the
/// helpers.
///
/// ```ignore
/// alternera_guest::uses! {
///     stores: { sessions: [get, put] },
///     pipelines: [enrich],
///     variables: [region],
///     secrets: [api_key],
/// }
///
/// // store::get(params::stores::sessions, "k")
/// // pipeline::call(params::pipelines::enrich, &json!({"x": 1}))
/// // tenant::var(params::variables::region)
/// // tenant::secret(params::secrets::api_key)
/// ```
///
/// Every kind is optional, and the kinds may come in any order; the
/// section's JSON follows the order written, and leaves out a kind with
/// no names. A store's operations are `get`, `put`, `update`, `delete` and
/// `list`, and a helper for an operation a store was not declared with
/// does not compile. A name is 1 to 64 characters of `A-Z a-z 0-9 _`
/// here (a Rust identifier); a name with `.` or `-` needs [`uses_json!`].
///
/// Use it once, at the root of the crate that builds the module; the step
/// binds each name to a store, pipeline, variable or secret of the tenant.
#[macro_export]
macro_rules! uses {
    ($($kind:ident : $body:tt),* $(,)?) => {
        #[doc(hidden)]
        #[allow(clippy::needless_update)]
        const __ALTERNERA_USES: $crate::uses::Uses = $crate::uses::Uses {
            $($kind: $crate::__uses_field!($kind $body),)*
            ..$crate::uses::Uses::NONE
        };

        const _: () = __ALTERNERA_USES.validate();

        #[used]
        #[unsafe(link_section = "alternera.uses")]
        static __ALTERNERA_USES_SECTION: [u8; __ALTERNERA_USES.json_len()] =
            __ALTERNERA_USES.json();

        /// The module's named parameters, as `uses!` declared them.
        #[allow(dead_code, non_camel_case_types)]
        pub mod params {
            $($crate::__uses_params!($kind $body);)*
        }
    };
}

/// Writes the `alternera.uses` custom section from a JSON text as it
/// stands, for names [`uses!`] cannot spell (with `.` or `-`). The host
/// checks it when the module is loaded; reach the parameters with
/// [`Named`].
///
/// ```ignore
/// alternera_guest::uses_json!(r#"{"stores":{"user-sessions":["get"]}}"#);
/// ```
#[macro_export]
macro_rules! uses_json {
    ($json:literal) => {
        #[used]
        #[unsafe(link_section = "alternera.uses")]
        static __ALTERNERA_USES_SECTION: [u8; $json.len()] =
            $crate::uses::bytes::<{ $json.len() }>($json);
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __uses_field {
    (stores { $($name:ident : [$($op:ident),* $(,)?]),* $(,)? }) => {
        &[$((stringify!($name), &[$(stringify!($op)),*])),*]
    };
    (pipelines [$($name:ident),* $(,)?]) => { &[$(stringify!($name)),*] };
    (variables [$($name:ident),* $(,)?]) => { &[$(stringify!($name)),*] };
    (secrets [$($name:ident),* $(,)?]) => { &[$(stringify!($name)),*] };
    ($other:ident $body:tt) => {
        compile_error!(concat!(
            "alternera_guest::uses!: `", stringify!($other), ": ", stringify!($body),
            "` is not a kind of parameter; the kinds are stores: { name: [ops] }, ",
            "pipelines: [names], variables: [names] and secrets: [names]"
        ))
    };
}

#[doc(hidden)]
#[macro_export]
macro_rules! __uses_params {
    (stores { $($name:ident : [$($op:ident),* $(,)?]),* $(,)? }) => {
        /// The stores the module declared.
        pub mod stores {
            $(
                #[allow(non_camel_case_types)]
                #[derive(Clone, Copy, Debug)]
                #[doc = concat!("The store parameter `", stringify!($name), "`.")]
                pub struct $name;

                impl $crate::store::Store for $name {
                    fn name(&self) -> &str {
                        stringify!($name)
                    }
                }

                $($crate::__store_op!($op $name);)*
            )*
        }
    };
    (pipelines [$($name:ident),* $(,)?]) => {
        /// The pipelines the module declared.
        pub mod pipelines {
            $(
                #[allow(non_camel_case_types)]
                #[derive(Clone, Copy, Debug)]
                #[doc = concat!("The pipeline parameter `", stringify!($name), "`.")]
                pub struct $name;

                impl $crate::pipeline::Pipeline for $name {
                    fn name(&self) -> &str {
                        stringify!($name)
                    }
                }
            )*
        }
    };
    (variables [$($name:ident),* $(,)?]) => {
        /// The tenant variables the module declared.
        pub mod variables {
            $(
                #[allow(non_camel_case_types)]
                #[derive(Clone, Copy, Debug)]
                #[doc = concat!("The variable parameter `", stringify!($name), "`.")]
                pub struct $name;

                impl $crate::tenant::Variable for $name {
                    fn name(&self) -> &str {
                        stringify!($name)
                    }
                }
            )*
        }
    };
    (secrets [$($name:ident),* $(,)?]) => {
        /// The secrets the module declared.
        pub mod secrets {
            $(
                #[allow(non_camel_case_types)]
                #[derive(Clone, Copy, Debug)]
                #[doc = concat!("The secret parameter `", stringify!($name), "`.")]
                pub struct $name;

                impl $crate::tenant::Secret for $name {
                    fn name(&self) -> &str {
                        stringify!($name)
                    }
                }
            )*
        }
    };
    ($other:ident $body:tt) => {};
}

#[doc(hidden)]
#[macro_export]
macro_rules! __store_op {
    (get $t:ident) => {
        impl $crate::store::Get for $t {}
    };
    (put $t:ident) => {
        impl $crate::store::Put for $t {}
    };
    (update $t:ident) => {
        impl $crate::store::Update for $t {}
    };
    (delete $t:ident) => {
        impl $crate::store::Delete for $t {}
    };
    (list $t:ident) => {
        impl $crate::store::List for $t {}
    };
    ($other:ident $t:ident) => {
        compile_error!(concat!(
            "alternera_guest::uses!: `",
            stringify!($other),
            "` is not a store operation; ",
            "the operations are get, put, update, delete and list"
        ));
    };
}
