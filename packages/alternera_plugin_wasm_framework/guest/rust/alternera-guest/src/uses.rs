//! The `alternera.uses` custom section, built at compile time.
//!
//! [`uses!`](crate::uses!) fills a [`Uses`] and writes its JSON into the
//! section; nothing here runs in the module.

/// The named parameters a module declares.
#[derive(Clone, Copy, Debug)]
pub struct Uses {
    /// Each store parameter with the operations it is used for.
    pub stores: &'static [(&'static str, &'static [&'static str])],
    /// The pipeline parameters.
    pub pipelines: &'static [&'static str],
    /// The tenant variable parameters.
    pub variables: &'static [&'static str],
    /// The secret parameters.
    pub secrets: &'static [&'static str],
}

/// The store operations a parameter may name.
pub const STORE_OPERATIONS: [&str; 5] = ["get", "put", "update", "delete", "list"];

impl Uses {
    /// No parameters.
    pub const NONE: Uses = Uses {
        stores: &[],
        pipelines: &[],
        variables: &[],
        secrets: &[],
    };

    /// Panics, which fails the build, when a name or an operation breaks
    /// the section's rules.
    pub const fn validate(&self) {
        let mut i = 0;
        while i < self.stores.len() {
            let (name, ops) = self.stores[i];
            check_name(name);
            let mut j = 0;
            while j < i {
                if eq(self.stores[j].0, name) {
                    panic!("alternera_guest::uses!: a store parameter is declared twice");
                }
                j += 1;
            }
            if ops.is_empty() {
                panic!("alternera_guest::uses!: a store parameter names no operation");
            }
            let mut k = 0;
            while k < ops.len() {
                if !store_operation(ops[k]) {
                    panic!(
                        "alternera_guest::uses!: the store operations are get, put, update, delete and list"
                    );
                }
                let mut l = 0;
                while l < k {
                    if eq(ops[l], ops[k]) {
                        panic!("alternera_guest::uses!: a store operation is named twice");
                    }
                    l += 1;
                }
                k += 1;
            }
            i += 1;
        }
        check_names(self.pipelines);
        check_names(self.variables);
        check_names(self.secrets);
    }

    /// The length of the section's JSON.
    pub const fn json_len(&self) -> usize {
        self.write(&mut [])
    }

    /// The section's JSON, `N` bytes long ([`Uses::json_len`]).
    pub const fn json<const N: usize>(&self) -> [u8; N] {
        let mut out = [0u8; N];
        let len = self.write(&mut out);
        assert!(
            len == N,
            "alternera_guest::uses!: the section's length is wrong"
        );
        out
    }

    /// Writes the JSON into `out` as far as it reaches, and answers its
    /// whole length. Names are checked to need no escaping.
    const fn write(&self, out: &mut [u8]) -> usize {
        let mut at = put(out, 0, b"{");
        let mut first = true;
        if !self.stores.is_empty() {
            at = put(out, at, b"\"stores\":{");
            let mut i = 0;
            while i < self.stores.len() {
                if i > 0 {
                    at = put(out, at, b",");
                }
                let (name, ops) = self.stores[i];
                at = string(out, at, name);
                at = put(out, at, b":");
                at = list(out, at, ops);
                i += 1;
            }
            at = put(out, at, b"}");
            first = false;
        }
        at = kind(out, at, &mut first, b"pipelines", self.pipelines);
        at = kind(out, at, &mut first, b"variables", self.variables);
        at = kind(out, at, &mut first, b"secrets", self.secrets);
        put(out, at, b"}")
    }
}

/// A text as a byte array of its length, for [`uses_json!`](crate::uses_json!).
pub const fn bytes<const N: usize>(text: &str) -> [u8; N] {
    let mut out = [0u8; N];
    put(&mut out, 0, text.as_bytes());
    out
}

const fn kind(out: &mut [u8], at: usize, first: &mut bool, key: &[u8], names: &[&str]) -> usize {
    if names.is_empty() {
        return at;
    }
    let mut at = at;
    if !*first {
        at = put(out, at, b",");
    }
    *first = false;
    at = put(out, at, b"\"");
    at = put(out, at, key);
    at = put(out, at, b"\":");
    list(out, at, names)
}

const fn list(out: &mut [u8], at: usize, names: &[&str]) -> usize {
    let mut at = put(out, at, b"[");
    let mut i = 0;
    while i < names.len() {
        if i > 0 {
            at = put(out, at, b",");
        }
        at = string(out, at, names[i]);
        i += 1;
    }
    put(out, at, b"]")
}

const fn string(out: &mut [u8], at: usize, text: &str) -> usize {
    let at = put(out, at, b"\"");
    let at = put(out, at, text.as_bytes());
    put(out, at, b"\"")
}

const fn put(out: &mut [u8], at: usize, bytes: &[u8]) -> usize {
    let mut i = 0;
    while i < bytes.len() {
        if at + i < out.len() {
            out[at + i] = bytes[i];
        }
        i += 1;
    }
    at + bytes.len()
}

const fn check_names(names: &[&str]) {
    let mut i = 0;
    while i < names.len() {
        check_name(names[i]);
        let mut j = 0;
        while j < i {
            if eq(names[j], names[i]) {
                panic!("alternera_guest::uses!: a parameter is declared twice");
            }
            j += 1;
        }
        i += 1;
    }
}

/// Whether `name` is a parameter name: 1 to 64 characters of
/// `A-Z a-z 0-9 _ . -`.
pub const fn valid_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    if bytes.is_empty() || bytes.len() > 64 {
        return false;
    }
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if !(b.is_ascii_alphanumeric() || b == b'_' || b == b'.' || b == b'-') {
            return false;
        }
        i += 1;
    }
    true
}

const fn check_name(name: &str) {
    if !valid_name(name) {
        panic!(
            "alternera_guest::uses!: a parameter name is 1 to 64 characters of A-Z a-z 0-9 _ . -"
        );
    }
}

const fn store_operation(op: &str) -> bool {
    let mut i = 0;
    while i < STORE_OPERATIONS.len() {
        if eq(STORE_OPERATIONS[i], op) {
            return true;
        }
        i += 1;
    }
    false
}

const fn eq(a: &str, b: &str) -> bool {
    let (a, b) = (a.as_bytes(), b.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    let mut i = 0;
    while i < a.len() {
        if a[i] != b[i] {
            return false;
        }
        i += 1;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL: Uses = Uses {
        stores: &[("sessions", &["get", "put"])],
        pipelines: &["enrich"],
        variables: &["region"],
        secrets: &["api_key"],
    };

    #[test]
    fn writes_every_kind() {
        let json: [u8; ALL.json_len()] = ALL.json();
        assert_eq!(
            std::str::from_utf8(&json).unwrap(),
            r#"{"stores":{"sessions":["get","put"]},"pipelines":["enrich"],"variables":["region"],"secrets":["api_key"]}"#
        );
    }

    #[test]
    fn leaves_out_empty_kinds() {
        const SOME: Uses = Uses {
            variables: &["a", "b"],
            ..Uses::NONE
        };
        let json: [u8; SOME.json_len()] = SOME.json();
        assert_eq!(
            std::str::from_utf8(&json).unwrap(),
            r#"{"variables":["a","b"]}"#
        );
        let none: [u8; Uses::NONE.json_len()] = Uses::NONE.json();
        assert_eq!(&none, b"{}");
    }

    #[test]
    fn checks_names() {
        assert!(valid_name("a.b-c_9"));
        assert!(!valid_name(""));
        assert!(!valid_name("a b"));
        assert!(!valid_name(&"x".repeat(65)));
        assert!(valid_name(&"x".repeat(64)));
    }
}
