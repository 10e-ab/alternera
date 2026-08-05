# Free Mode

"Free mode" is any installation without a PRO license (`config :reactive_proxy,
:pro` is `false`, i.e. `ReactiveProxy.Licensing.pro?()` returns `false`).

## Single user, username `admin`

Free mode is a single-user installation:

- The seeds create exactly one user (a super admin). Creating additional users
  is blocked by the `multi_user` license gate on the User resource.
- The web login is the literal username **`admin`** — not an email address.
  Under the hood the account still stores an email (`admin@example.com` from
  the seeds), but the sign-in page presents a plain Username field and the
  server only accepts `admin` (case-insensitive, surrounding whitespace
  ignored).
- Entering the underlying email is deliberately **not** accepted in Free mode;
  `admin` is the only login. The attempt fails with the same generic
  authentication error as a wrong password
  (`ReactiveProxy.Accounts.Preparations.FreeModeAdminSignIn`).
- `admin` resolves to the super-admin user by role, not by a hard-coded email:
  the oldest **enabled** super admin (`ReactiveProxy.Admin.super_admin/0` never
  returns a disabled account). It keeps working even if the stored email was
  changed at some point (e.g. an installation downgraded from PRO). Other users
  that may exist on a downgraded installation cannot sign in while in Free
  mode.
- The email-based reset flow is gated server-side in Free mode, not just
  hidden: `request_password_reset_token` silently ignores requests (no token,
  no email — indistinguishable from an unknown address) and
  `reset_password_with_token` refuses even a valid token, so a token minted
  before a PRO downgrade cannot be used to sign in by email.

PRO installations are unaffected: the sign-in page renders the stock
email + password form and `admin` is not a valid login there.

The page itself is `ReactiveProxyWeb.SignInLive`, wired via
`sign_in_route live_view: ...` in the router. It renders the stock
AshAuthentication component for PRO and the username form for Free mode.

## Password recovery (no email required)

Free mode has no email-based password reset — the reset actions themselves are
gated (see above), not merely unlinked. Instead, reset the password from the
server console —
the standard bootstrap-admin recovery model (anyone with shell access already
owns the installation):

```bash
# Dev / source checkout (safe to run while the server is running —
# it starts only the repo, not the full application):
mix reactive_proxy.reset_admin_password

# Compiled release, server running:
bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"

# Compiled release, server stopped:
bin/reactive_proxy eval "ReactiveProxy.Release.reset_admin_password()"

# Docker:
docker exec <container> bin/reactive_proxy rpc "ReactiveProxy.Admin.reset_admin_password()"
```

The command generates a fresh random password, prints it once to stdout, and
revokes **all** of the user's existing sessions and tokens (the
`log_out_everywhere` add-on applies on every password change). Change the
printed password after signing in via the in-app password change (profile →
security), which requires the current password but no email.

Note that stdout may be captured by log shipping (`docker logs`, journald,
etc.), so the printed password can persist in log storage and be visible to
anyone with log access. Treat it as a temporary credential: sign in and
change it immediately (which revokes it), or simply run the command again —
each run invalidates the previous password.

The command also works on PRO installations — it resets the primary (oldest
enabled) super admin and prints their email as the login. It never targets a
disabled account; if no enabled super admin exists it fails with an error.

The Free-mode sign-in page shows a short hint pointing at
`mix reactive_proxy.reset_admin_password` in place of the "Forgot your
password?" link.
