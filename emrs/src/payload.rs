//! Type-erased values waiting to be converted to Lisp on the Emacs thread.

use crate::convert::ser::{SerError, to_lisp};
use crate::ffi::env::{Env, Value};
use serde::Serialize;
use std::any::Any;
use std::panic::{AssertUnwindSafe, catch_unwind};

pub(crate) trait Payload: Send + 'static {
    fn to_lisp(&self, env: &Env) -> Result<Value, SerError>;
    /// Recover the concrete value; used by the testing host.
    fn into_any(self: Box<Self>) -> Box<dyn Any + Send>;
}

impl<T: Serialize + Send + 'static> Payload for T {
    fn to_lisp(&self, env: &Env) -> Result<Value, SerError> {
        to_lisp(env, self)
    }

    fn into_any(self: Box<Self>) -> Box<dyn Any + Send> {
        self
    }
}

/// Drop `value`, which may hold values of the module author, and contain a
/// panic in their `Drop`. Returns false if there was one.
pub(crate) fn drop_contained<T>(value: T) -> bool {
    match catch_unwind(AssertUnwindSafe(move || drop(value))) {
        Ok(()) => true,
        Err(panic) => {
            // Dropping the panic's own payload could panic again.
            std::mem::forget(panic);
            false
        }
    }
}
