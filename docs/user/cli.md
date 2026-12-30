---
title: The command-line client
section: Programmatic access
order: 63
summary: Move configuration between installations and script a setup with the alternera command.
verified: "0.9.0"
---

`alternera` is a command-line client for an installation's
[API](api.md). Its main use is moving configuration from one
installation to another, a test setup to production, say; its second is
scripting a setup. It talks only HTTP, so the installation may be on the
same machine or across the network, and it keeps no state but its
contexts.

It lives in a repository of its own,
[alternera-cli](https://github.com/10e-ab/alternera-cli), under the
Apache License 2.0, and has the same version as the installation:
`alternera version` shows both and warns when they differ, since neither
keeps compatibility with another version. Install the release whose
tag is `v` and your installation's version, with Go (here for 0.9.0):

```bash
go install github.com/10e-ab/alternera-cli/cmd/alternera@v0.9.0
```

or take that release's binary for macOS, Linux or Windows from the
repository's [releases](https://github.com/10e-ab/alternera-cli/releases),
where its README also lists a package manager that installs it.

## Contexts and signing in

A **context** is an installation's URL, an API key and a default
tenant, by name:

```bash
alternera context add test --url https://proxy-test.example.com
alternera login --email ops@example.com --for-tenant acme
```

`login` asks for the password without echoing it (or reads
`ALTERNERA_PASSWORD`), trades it for an API key with
[a key from a password](api.md#a-key-from-a-password), and stores the
key and tenant in the context. The contexts live in
`~/.config/alternera/config.yaml` (`$XDG_CONFIG_HOME` and
`$ALTERNERA_CONFIG` move it), readable by you alone.
A key made on [**Your API keys**](app:/settings?settings_tab=api)
works as well: pass it with `alternera context add … --token`.
`alternera context list`, `use`, `show` and `delete` manage them.

| Flag | On | What it sets |
|---|---|---|
| `--default-tenant` | `context add` | The tenant commands act in by default |
| `--for-tenant` | `login`, `api-keys create` | The tenant the key is for, by name, slug or id; without it `--tenant`, else the context's |
| `--expires-in-days` | `login`, `api-keys create` | How long the key lives, 1 to 365 days (default 90) |
| `--name` | `api-keys create` | The key's name; without it *alternera cli* and this machine's host name |

For a CI job, skip the file: `ALTERNERA_URL`, `ALTERNERA_TOKEN` and
`ALTERNERA_TENANT` override the context, and `ALTERNERA_URL` alone is
enough to start. A first installation has no key and no user to sign in
with but its super admin; mint one at the
[server's console](api.md#creating-an-api-key). With that key,
`api-keys create --for-tenant acme` makes a key for a tenant the super
admin is a member of, without a password: it shows the key once
(`-o json` for a script), or stores it in the context with `--use`.
`api-keys list` and `get` show your keys without their secrets.

Every command takes `--context`, `--tenant` (a name, slug or id; a
value shaped like an id is read as one),
`-o table|json|yaml` and `--yes`. A command that changes or deletes
something asks first, and refuses without a terminal unless `--yes` is
given.

## Moving configuration

```bash
alternera --context test export -O acme.zip
alternera --context prod import acme.zip --mode update_existing --secrets prod.secrets
```

`export`, which needs a `developer` or `tenant_admin` key as every export
does, writes the tenant's **Export all** archive: the configuration,
and the requests with their tasks and conversations, specs, systems,
people and alerts ([what the files hold](import-export.md#what-the-files-hold)).
`import` shows the installation's own preview, asks, and applies:

- `--mode` is the [import mode](import-export.md#choosing-an-import-mode):
  `create_only` (the default), `update_existing` or `overwrite_all`;
- `--only` and `--skip` pick groups (`pipelines`, `variables`,
  `reverse_sites` …). The client asks the installation which groups there
  are: `import --groups` lists them, and a name that is none of them is
  refused before anything is sent;
- `--dry-run` stops after the preview.

Secret variables travel without their values. `--secrets` names a file
of `KEY=value` lines, a variable of an environment as
`staging/KEY=value`; on a terminal the client asks for any still
missing. A variable the target has keeps its stored value. Clients
travel without their credentials, so one created in the target gets a
new username and password there.

### Moving chosen records

`pipelines`, `tests`, `recipes`, `schemas`, `apis`, `specs`, `requests`,
`systems` and `people` each have the same four commands:

```bash
alternera pipelines list
alternera pipelines get orders-to-erp
alternera pipelines export orders-to-erp -O orders.yaml
alternera --context prod pipelines import orders.yaml
```

- `list` shows each record's id and name; `-o json` or `-o yaml` shows all
  of it. `get` and `export` take either. A name is the same in every
  installation, an id is not, so a script that works against several uses
  names; a name that several records have is refused with their ids.
- `export` writes one record to a file (`-O -` for standard output): YAML,
  or for a request, system or person a ZIP archive, since their tasks,
  conversation and documents are files beside them. Several names go in
  one archive.
- `export --linked`, on `pipelines` and `requests`, brings along the
  pipelines the record calls or links to. Without it, a call finds the
  target's pipeline of that name.
- `import FILE` (`-` for standard input) previews, asks and applies as
  `alternera import` does, and takes only that kind from the file, with
  what travels with it: a request's type, the requests, tasks and
  conversations the file holds for `requests`, `systems` and `people`, and
  for `requests` the pipelines `export --linked` brought.

Move what a record names before the record: a spec's links to systems,
pipelines and API definitions the target has not got are left out, each
with a warning, and importing the spec again with `--mode update_existing`
once they are there puts them back. A new schema makes the API definition
of its namespace when there is none, so import that definition with
`--mode update_existing` after its schemas.

`export` picks records of several kinds into one archive, as the
[Export page](app:/export) does:

```bash
alternera export --spec "Sales quotations" --pipeline orders-to-erp \
  --group environments -O quotations.zip
```

`--pipeline`, `--test`, `--recipe`, `--schema`, `--api`, `--spec`,
`--request`, `--system` and `--person` name a record and can be repeated.
`--group` adds a whole group of the rest, `--settings` the tenant's
settings and `--settings-section` one section of them. The pipelines the
chosen ones call come along unless `--no-linked` says otherwise, and
`--no-variable-values` leaves out the values of the variables they need.

### Keeping two installations in step

The lists of the kinds that move, and of `tasks`, `sites`, `envs` and
`clients`, take `--updated-since`, a time with its zone or a duration back
from now (`24h`), and show what changed since: the record itself or a part
of it, as [the API](api.md#what-changed-since) counts it. Exporting those
and importing them in the other installation brings it up to date:

```bash
alternera specs list --updated-since 24h -o json \
  | jq -r '.[].name' \
  | while read -r name; do
      alternera specs export "$name" -O - \
        | alternera --context prod specs import - --mode update_existing --yes
    done
```

A deleted record is in neither list: compare the names of two whole
lists to find it.

### Any other route

`call METHOD PATH` sends a request to any
[route of the API](reference-json-api.md) and prints the answer, for what
no other command does. PATH is below the tenant, or with `--outside` below
the API's root. A file (`-f`) holds what goes under `data`: an operation's
arguments, or a record's `type` and `attributes`:

```bash
alternera call GET '/tasks/search?open=true' -o json
```

## Working with one kind of record

| Command | What it works on |
|---|---|
| `tenants` | list, get, create, update (`--name`, `--slug`), disable, enable, delete (a super admin key) |
| `api-keys` | your own keys: list, get, create (a key with no tenant) |
| `users` | accounts: list, get, create, with `--name` for the display name (a super admin key with no tenant) |
| `members` | list, get, add, set-role, remove, by email |
| `sites` | reverse sites: list, get, create, update, save, enable, disable, delete |
| `envs` | environments: list, get, create, update, save, delete, and `reorder NAME...` |
| `vars` | variables: list, get, set, unset (`--env` for an environment's) |
| `clients` | clients; create prints the new password once |
| `apis` | API definitions: list, get, export, import, import-openapi, update, release, releases, activate, delete |
| `pipelines`, `tests` | list, get, export, import, create, update, save, delete |
| `schemas`, `systems`, `people` | list, get, export, import, create, update, save, delete |
| `specs`, `requests` | list, get, export, import, create, update, save, delete |
| `recipes` | list, get, export, import, delete |
| `tasks` | tasks: list, get, create, update, save |
| `usage-plans` | how many requests a client may make: list, get, create, update, save, delete |
| `releases` | pipeline releases: list, get, create, activate, promote, rollback, environments, export, and `control on\|off` |
| `server-certs` | server certificates the reverse door presents |
| `client-certs` | upstream client certificates; activate, deactivate |
| `ca-certs` | upstream CA certificates the proxy trusts |
| `proxy-client-certs` | the certificates clients present to the proxy; activate, deactivate |
| `auth-profiles` | outbound sign-in profiles |
| `issuers` | trusted token issuers |
| `stores` | stores: list, get, create, save, update, and keys (`--limit`, 100 by default), entry, clear |
| `triggers` | pipeline triggers (schedules, continuous runs, queue consumers); run starts one now |
| `settings` | the tenant's settings by group: list, get, set |

Every kind has `list` and `get`. Records are named by their name (a
client by its display name) or id.

- `create -f FILE` and `update NAME -f FILE` take a YAML or JSON file of
  attributes, as the [JSON:API](reference-json-api.md) names them.
- `save -f FILE` creates the record the file names or, when one of that
  name exists, updates it, so a setup script can run it again.
- `--file-value KEY=PATH` (repeatable) reads one attribute from a file,
  a certificate's PEM, say.
- `--env-value KEY=VAR` reads one from an environment variable, which
  keeps a secret out of the file and the command line.

For example:

```bash
alternera ca-certs save -f partner-ca.yaml --file-value cert_pem=partner-ca.crt
```

```bash
alternera auth-profiles save -f carrier.yaml --env-value client_secret=CARRIER_SECRET
```

A file names a record another one points at by its name: a site's
`server_certificate: Shop`, a proxy client certificate's
`client: Partners`, and the client writes the id.

A CA certificate's subject, issuer, dates, serial, fingerprint and key
come from its PEM unless the file states them. A certificate is fixed
once made: `save` on one that exists changes its name and description
and leaves the PEM alone, and warns when the file holds another
certificate. Delete it and save again to replace it.

`vars set KEY VALUE --secret` stores a secret; without a value it asks
for one without echoing it. A variable stored as a secret stays one
when `--secret` is left out; `--secret=false` makes it plain.
`--from-file PATH` reads the value from a file (`-` for standard input)
when the command line gives none, and `--description` says what the
variable is for; left out, the variable keeps the description it has.

`auth-profiles`, `issuers`, `stores`, `triggers`, `settings` and
the `apis` commands that import OpenAPI, update and release use the installation's
[MCP tools](mcp.md), which act in the tenant the API key
belongs to: the client refuses when that is not the `--tenant` one,
so use a key made for the tenant. A trigger file names its pipeline
and client (`pipeline: Nightly`, `client: Pipelines`) and the
client looks up their ids. `settings get GROUP` shows a group as
`settings set GROUP -f FILE` takes it; a setting the file leaves out
keeps its value.

`apis import-openapi NAME -f openapi.yaml --namespace orders --host api.example.com`
stores an OpenAPI file as the definition NAME, or over the one of that
name; a new definition needs `--namespace`, the registry namespace its
schemas go under. `--base-path` is the path it is served under, and
`--site`, a reverse site's id, makes it follow that site instead of
naming hosts. `apis release NAME --version 1.2.0` releases it as
stored (a version released already is refused, exit 1) and
`apis activate NAME 1.2.0` makes a release its Active version.
`stores save -f FILE` sets a store's settings before any step has
written to it.

A release is named by its version, `#` and its number (`#3`), or its id.
A bare `3` that is one release's version and another's number is
refused rather than guessed.

Releases are read and made by a member of the tenant: a super admin's
key works on them only where its user is a member (`members add`).

- `releases create` releases the tenant's pipelines as they are now.
  `--pipeline NAME` (repeatable) releases only those pipelines,
  `--version`, `--name` and `--note` set the release's version, name and
  note, and `--activate` makes the new release the active one.
- Activating one needs release control on (`releases control on`).
- `releases export VERSION` writes the release's YAML, and with
  `--dir DIR` the release as a
  [directory](import-export.md#a-release-as-a-directory), the form to
  keep in git; `import DIR` (or an `import` entry of `apply` naming a
  folder) brings that folder in as a ready release.

With [environments](variables-and-auth-profiles.md#environments):

- `releases activate VERSION --env NAME` makes it live in one
  environment instead;
- `releases promote VERSION` makes it live in the next one after the
  furthest it is live in (skipping environments that follow saves, the
  default one last);
- `releases rollback VERSION --env NAME` goes back to it there; without
  `--env`, `rollback` goes back in the default one;
- `releases environments` shows what each environment runs, in order;
- `envs reorder qa staging` puts those first, in that order, after the
  built-in Saved environment, which always stays first, and keeps the
  rest after them: the order is the one promotion follows.

`tenants delete` deletes a tenant only once it is disabled and empty;
the answer names what is left.

## Scripting a setup with apply

`apply -f FILE` brings tenants to what a file describes:

```yaml
tenants:
  - name: Acme
    members:
      - {email: ops@example.com, role: tenant_admin}
    environments:
      - name: staging
        source: releases
        settings: {error_detail: full, timeout_ms: 60000}
        variables:
          - {key: API_URL, value: https://staging.example.com}
          - {key: TOKEN, secret: true, from_env: STAGING_TOKEN}
    variables:
      - {key: REGION, value: eu}
    reverse_sites:
      - name: api
        hostnames: [api.example.com]
        upstream_scheme: http
        upstream_host: api-internal.example.com
        upstream_port: 8080
    import:
      - {file: pipelines.zip, mode: update_existing}
```

It creates a tenant that is missing, adds members or changes their
role, writes the environments, variables, reverse sites and clients,
and then imports the archives under `import`. It shows the plan first
and asks; `--dry-run` stops there. A secret takes its value from
`from_env`, `from_file` or `value`, and keeps the stored one when it
has none; where the tenant stores none (a new tenant, a new secret) the
plan refuses it. Environments are created in the order they are
listed, after those the tenant has; one it has keeps its place. An
environment's `source` is what it
[runs](variables-and-auth-profiles.md#environments), `releases` or
`saves`, and its `settings` are its
[setting overrides](variables-and-auth-profiles.md#environments), keyed
as on a Configuration step; stated, they replace the environment's
whole set. Sites and clients are written in the fields an export
writes them in.

The example leaves these keys out:

| Key | On | What it sets |
|---|---|---|
| `slug` | a tenant | The slug of a tenant `apply` creates; left out, the installation makes it from the name |
| `description`, `color` | an environment | The environment's description and colour |
| `description` | a variable | What the variable is for |
| `mode` | an `import` entry | The import mode; `update_existing` when left out |
| `secrets` | an `import` entry | A file of `KEY=value` lines for that archive's secret variables, as `import --secrets` takes |

A key the file format does not have is refused, and relative paths
(`from_file`, an `import` entry's `file` and `secrets`) are read from
the apply file's directory.

A record is written in the fields the file states; a field it leaves
out keeps its value, so applying the same file twice changes nothing
the second time (a secret given the value it already has included). A
record it does not name is left alone, and a member is never removed.
A site whose hostname another site holds is refused in the plan, before
anything is written, unless that site is in the same file and gives the
hostname up; two sites swapping hostnames take two runs. A file with no
`tenants` describes the `--tenant` one at its top level.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done |
| 1 | The installation refused: a record failed, the archive is invalid |
| 2 | The command was called wrongly, or a confirmation was refused |
| 3 | No answer from the installation, or the API key was refused (a wrong password at `login` is 1) |
