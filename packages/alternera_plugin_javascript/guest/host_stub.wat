;; Stand-ins for the guest interface's imports while the module is
;; pre-initialised: Wizer must link every import, and the init function
;; calls neither (a call would trap here). The snapshot keeps importing
;; the real ones, which the proxy provides.
(module
  (func (export "host_call") (param i32 i32 i32 i32) (result i64) unreachable)
  (func (export "body_read") (param i32 i64 i32 i32) (result i32) unreachable))
