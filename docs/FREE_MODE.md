# Free Mode

"Free mode" is any installation where `AlterneraProxy.Licensing.pro?()` returns
`false`: no verified, unexpired licence key stored in the database (entered on
the first-run setup page or the tenant page's Configuration tab), and the
compile-time `config :alternera_proxy, :pro` flag at its release default of
`false`. The flag is `true` only in the dev and test configs.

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
  (`AlterneraProxy.Accounts.Preparations.FreeModeAdminSignIn`).
- `admin` resolves to the super-admin user by role, not by a hard-coded email:
  the oldest **enabled** super admin (`AlterneraProxy.Admin.super_admin/0` never
  returns a disabled account). It keeps working even if the stored email was
  changed at some point (e.g. an installation downgraded from PRO). Other users
  that may exist on a downgraded installation cannot sign in while in Free
  mode.
- The email-based reset flow is gated server-side in Free mode, not just
  hidden: `request_password_reset_token` silently ignores requests (no token,
  no email — indistinguishable from an unknown address) and
  `reset_password_with_token` refuses even a valid token, so a token minted
  before a PRO downgrade cannot be used to sign in by email.

PRO installations render the stock email + password form. `admin` stays
accepted there while the super admin is still on the address
`priv/repo/seeds.exs` seeds (`AlterneraProxy.Admin.seeded_email/0`): an
installation set up without a key was never asked for an address, so
licensing it would otherwise move the login to one nobody had been told.
Every other identity goes to the normal email lookup, untouched. Once
the address is changed, `admin` stops being accepted. Two routes change
it: Settings → Security, confirmed from a link sent to the new address
(`:change_email`), and — on a licensed installation only, since the page
is gated on `super_admin_bypass` — **Edit** under **User Details** on
the admin user page, which writes it straight away with nothing to
confirm (the primary `:update` action). The second exists because the
first cannot complete where no mail server is configured, which is the
common case on an installation that has never been asked for one.

The page itself is `AlterneraProxyWeb.SignInLive`, wired via
`sign_in_route live_view: ...` in the router. It renders the stock
AshAuthentication component for PRO and the username form for Free mode.

## First-run setup (no seeded password)

The seeds create the bootstrap admin with an **unusable random password**
(never printed anywhere) and `setup_pending: true`. While that flag is set,
the sign-in page redirects to `/setup`, where the first visitor claims the
installation by setting the administrator password (the one-shot
`claim_initial_setup` action — a second claim is impossible, and a console
password reset also closes the window). Afterwards sign in as `admin`
(Free mode) or the admin email (PRO).

**Complete setup before exposing the instance to a network**: until the
install is claimed, the first visitor to the web UI owns it. The claim is
logged with the client IP.

## Password recovery (no email required)

Free mode has no email-based password reset — the reset actions themselves are
gated (see above), not merely unlinked. Instead, reset the password from the
server console —
the standard bootstrap-admin recovery model (anyone with shell access already
owns the installation):

```bash
# Dev / source checkout (safe to run while the server is running —
# it starts only the repo, not the full application):
mix alternera_proxy.reset_admin_password

# Compiled release, server running:
bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password()"

# Compiled release, server stopped:
bin/alternera_proxy eval "AlterneraProxy.Release.reset_admin_password()"

# Docker:
docker exec <container> bin/alternera_proxy rpc "AlterneraProxy.Admin.reset_admin_password()"
```

The command generates a fresh random password, prints it once to stdout, and
revokes **all** of the user's existing sessions and tokens —
`AlterneraProxy.Accounts.Changes.RevokeTokensOnPasswordChange`, a
resource-level change on `User` that calls the `log_out_everywhere`
strategy directly whenever a password-changing action stages a new
password hash (it does not rely on the `log_out_everywhere` add-on's own
`apply_on_password_change?` option, which cannot see that change in time
on this resource — see `docs/internals/chapters/tenancy-and-auth.adoc`).
Uniquely for this console-reset action, a revocation failure does not block
the reset itself (logged loudly instead): it is the last-resort recovery
path, and a narrow fault in the revocation subsystem must not be able to
brick it.

The printed password is explicitly temporary: the reset sets
`must_change_password`, so the next web sign-in is forced through
`/change-password` before anything else is reachable. That also defuses the
stdout caveat — the output may be captured by log shipping (`docker logs`,
journald), but a captured password stops working the moment the user
completes the forced change (and each new reset invalidates the previous
print).

The command also works on PRO installations — it resets the primary (oldest
enabled) super admin and prints their email as the login. If **no enabled**
super admin exists (e.g. the sole admin's account was disabled through an
API integration), the command re-enables the oldest disabled super admin as
a documented escape hatch before resetting — shell access already owns the
installation, and a disabled sole admin must never be a permanent lockout.

The Free-mode sign-in page shows a short hint pointing at
`mix alternera_proxy.reset_admin_password` in place of the "Forgot your
password?" link.
