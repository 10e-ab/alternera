# Contributing to AlterneraProxy

Thanks for looking at this. Bug reports, fixes and documentation corrections
are welcome. Larger changes are welcome too, but open an issue first so the
design is agreed before the work is done.

## Licensing of contributions

AlterneraProxy is source-available under the [Elastic License 2.0](LICENSE),
and 10:e AB also offers it under commercial licenses. To keep that possible,
every contribution is accepted on these terms:

- You license your contribution under the Elastic License 2.0, and you grant
  10:e AB a perpetual, worldwide, irrevocable, royalty-free right to use,
  modify, sublicense and distribute it under any license, including commercial
  ones.
- You certify the [Developer Certificate of Origin](https://developercertificate.org/):
  the work is yours, or you have the right to submit it under these terms.
- You keep your copyright. This is a license, not an assignment.

Sign off every commit to record your agreement:

```bash
git commit -s
```

That appends `Signed-off-by: Your Name <you@example.com>`. Pull requests with
unsigned commits are not merged. Contributions that would alter, remove or
bypass the license key functionality are not accepted, since the license
forbids that for users and the project cannot ship what it prohibits.

## Getting set up

Follow the Quick start in the [README](README.md): a Postgres, `mix setup`,
`mix phx.server`. Nothing else is needed for a working checkout.

## Before you open a pull request

```bash
mix precommit
```

That compiles with warnings as errors, formats, runs Credo in strict mode and
runs the test suite. CI runs the same, plus the tests under
`--warnings-as-errors`, so a green local run predicts a green CI run. It takes
several minutes; run it once at the end rather than after every edit.

CI does not start on its own for pull requests from forks, because it runs on
the project's own hardware. A maintainer runs it by adding the `run-ci` label
after reading the change, so a green local `mix precommit` is what gets a
pull request looked at.

Two rules that are easy to miss:

- **Every error is logged.** No `{:error, _} ->` branch swallows its reason.
  See [docs/ELIXIR_CODING_GUIDELINES.md](docs/ELIXIR_CODING_GUIDELINES.md)
  for this and the other idioms the code follows.
- **The internals guide stays true.** [docs/internals/](docs/internals/)
  describes what the code does. If your change alters a default, a limit, a
  timeout, a status code, a supervisor child or a module's role that a
  chapter mentions, update the chapter in the same pull request.

If a change touches the HTTP/1.1 request grammar or the HTTP/2 codec, read
[docs/CONFORMANCE_FINDINGS.md](docs/CONFORMANCE_FINDINGS.md) first and run
the matching conformance suite; several decisions there were reached the hard
way. Migrations for Ash resources are generated with `mix ash.codegen`, never
written by hand.

## Commits and pull requests

- Short, imperative subject lines. Put the reasoning in the body when the
  change fixes a bug or reverses an earlier decision.
- One concern per pull request. Formatting drift from `mix format` goes in the
  same commit as the change that caused it.
- Describe how you verified the change. For proxy behaviour that means which
  system test or conformance suite you ran, not only `mix test`. A system
  test that touches more than one protocol follows
  [docs/PROTOCOL_TESTING_GUIDE.md](docs/PROTOCOL_TESTING_GUIDE.md).

## Reporting bugs and security issues

Bugs go in the issue tracker with the steps to reproduce, the protocol involved
and the relevant lines from `logs/error.log`. Security issues do not go in the
tracker; see [SECURITY.md](SECURITY.md).
