---
title: Variables and auth profiles
section: Traffic control
order: 13
summary: Named values substituted into tests at run time, and stored credentials attached by host to replayed requests and to pipeline calls and traffic.
verified: "0.9.0"
---

Variables are named values that tests and pipelines read at run time;
auth profiles are stored credentials the proxy turns into a token for a
host. This page covers both: defining them, where they apply, and how
tokens are fetched and recorded.

Both live on the [tenant page](app:/tenants/{tenant}), which opens for
tenant admins and for super admins with the `super_admin_bypass` gate
([the tenant page](tenant-settings.md#the-tenant-page)). The
[**Variables**](app:/tenants/{tenant}?tenants_tab=variables) and
[**Authorization**](app:/tenants/{tenant}?tenants_tab=authorization)
pages are in the tenant page's Testing group.

## Variables

A variable is a named value that tests read at run time, so one mock or
spy can serve several deployments without being edited. Write a
reference as `{{NAME}}`; a name is uppercase letters, digits and
underscores only, such as `{{BASE_URL}}` or `{{API_KEY_V2}}`. Anything
else between double braces is not a reference and is left alone.

### Where a reference is resolved

| Place                                   | Resolved                       |
|-----------------------------------------|--------------------------------|
| Mock and spy match-condition values, patterns and expected values | Yes  |
| Assertion values, patterns, header names and *contains* text (mocks, spies) | Yes |
| An auth profile's token URL, client ID, scope and username | Yes         |
| Mock response status, headers and bodies | No — served as stored          |
| Recorded traffic and replay             | No                             |
| Pipeline steps and conditions           | Yes, in the request's environment; a secret as `{{secret.NAME}}`, see [pipelines](pipelines.md#tenant-variables-and-secrets) |
| A plugin host's own routes              | Yes, the global variables the host's configuration lists, read when each of its processes starts |

Substitution is one pass: a value that itself contains `{{X}}` is
inserted as it is. A reference with no variable behind it is left as
written, except in an auth profile, which then sends no token request
and reports "unresolved variable {{NAME}} in <field>", and in a pipeline
step, which fails instead of sending the text.

Pipelines name a secret by its kind, `{{secret.NAME}}`, and refuse a
plain `{{NAME}}` that names a secret; mocks, spies and auth profiles
resolve a secret through `{{NAME}}`.

A mock, spy or probe that compares with a secret reports the reference
and never the value. A failed assertion says "Assertion failed; the
compared value is a secret variable" and shows what it expected as you
wrote it (`Bearer {{API_KEY}}`), without the value the response held; a
passed one keeps no details. A matched condition is recorded the same
way. This holds for the `alternera-test-failure-reason` header, the
execution, the Tests pages, the API and the log. Plain variables are
shown resolved, as before.

### Saved and Live

Every tenant can send a request to one of two places without setting
anything up. **Live** is where a request that names no environment runs:
the active [release](pipelines.md#releases) while release control is on,
otherwise every pipeline as saved. **Saved** is the tenant's built-in
environment: it runs every pipeline as last saved, released or not, with
the draft of each API definition, so a change can be tried on real
traffic before a release makes it live. Saved is made with the tenant,
comes first in the order of the environments, runs on this installation
and cannot be deleted. A tenant that already had an environment named
Saved when the built-in one arrived has it as **Saved (built-in)**.

A client's **Environment** set to **Saved** sends its requests there
on either door; a reverse site's sends the requests of a client that
names none, and of a client that does not sign in. A
[replay's](replay.md#replaying-from-a-pipeline) **Environment** and the
**Run in** of [Try it out](api-definitions.md#docs) pick it for one
request. Each exchange and pipeline execution records the environment it
ran in, the expanded row names it, and the **Environment** filter in
[**HTTP**](app:/monitor?monitor_tab=http) and in a pipeline's executions
narrows to **Saved**, **None** (Live) or **Any**. Saved keeps store
entries of its own, apart from Live's.

The sidebar's environment picker chooses the environment a browser tab
looks at, beside the tenant switcher: **Saved** (or, with the licence,
any of the tenant's environments), **Live** for the default one, or
**Any environment**. It is the `environment` parameter of the page's
address, so each tab keeps its own and a link carries it, and it is the
[**HTTP**](app:/monitor?monitor_tab=http) tab's **Environment** filter.
The Executions tab's **Environment** filter starts from it, and the
[**Stores**](app:/pipelines?pipelines_tab=stores) tab shows the entries
of the environment it names. With the licence, the Pipelines list also
shades its column, the Releases tab marks it **Picked**, and the
[**Triggers**](app:/pipelines?pipelines_tab=triggers) tab shows each
trigger's runs and counts there. An environment that follows saves,
Saved among them, is marked **saves** in the picker.

Without licensing for environments, Saved is the only environment a
request runs in: a client, reverse site, replay or Try it out offers
it and **None**, and nothing else. It then has no variables or settings
of its own, so its requests read the global variables and the tenant's
settings, and no trigger runs in it. With the licence, Saved is listed
on the Environments page below and takes variables, settings and a
trigger's **Runs in** like any other environment.

Environments are gated by the `environments` feature; variables are
not. Without it:

- The **Environments** page is gone.
- Environment variables are not substituted anywhere (a test that names
  an environment gets the global variables only), and no environment's
  settings apply, Saved's included.
- Requests run only in Saved or in Live: a client's choice of
  another environment counts as none, so its requests run in the site's,
  and a site's in Live.
- No environment is created or changed, none but Saved is set on a
  client or site, and triggers run in Live alone; deleting one, or
  clearing a client's or site's, still works.
- A client's or site's dialog shows a stored choice it no longer
  offers as "Another environment (needs the environments licence)", so a
  save that leaves the field alone keeps it.
- The environments and their variables are kept and come back with the
  licence.

### Environments [pro]

An environment is a named set of variables, such as Development or
Staging, whose values override the global ones, and of settings that
override the tenant's. The
[**Environments**](app:/tenants/{tenant}?tenants_tab=environments) section
lists them in their order, each with its **Color** dot, **Name**,
**Description**, **Runs**, **Settings**, the number of settings it
overrides (**Tenant's** for none), and **Git**, its branch.
**New environment** and **Edit** open
the same dialog: a **Name** (unique per tenant, up to 100 characters),
an optional **Description**, a **Color**, **Runs**, the
[**Git**](#git-repository) fields and the
**Settings**. A new environment goes last; **Move
up** and **Move down** change the order, which every list of
environments follows. **Delete** warns "All variables and stores of
this environment will be deleted." and means it; the triggers that ran
in it stop running there. Only tenant admins
create, edit, reorder and delete environments.

[Saved](#saved-and-live) heads the list with a **built-in** badge. It
has no **Delete**, its move buttons are disabled, and nothing moves
above it: an
order through the API or the CLI keeps it first wherever the order lists
it. Its dialog takes a new **Name**, **Description**,
**Color**, **Git** branch and **Settings**, and shows a note in place of
**Runs** and **Where it runs**: Saved always runs what is saved, on this
installation.

An environment's **Settings** are the fields of a pipeline's
[Configuration step](pipelines.md#proxy-settings): retry policy,
timeout, protocol preference, spool threshold, large bodies, whether the
exchange and its executions are recorded, response decompression,
Server-Timing, pipeline call traceparent, the four redaction lists and
the error answer detail. How they apply:

- They apply to every request that runs in the environment, whether a
  pipeline matches it or not, and to a trigger's run in the environment
  as well; a run in Live uses the tenant's.
- Each field left at **Use Tenant Default**, or empty, keeps the
  tenant's setting (the site's, for Server-Timing).
- A Configuration step that sets the same field wins for the requests
  its pipeline matches; the redaction lists add to the tenant's, to the
  environment's and to each other, so a pipeline can add a redaction but
  not drop one.
- A value that cannot be read is refused on save and named in the
  dialog.
- A change applies at once on the node it was saved on and within five
  minutes on the others.
- Retention is not among them: what is kept, and for how long, is the
  tenant's [**Storage**](app:/tenants/{tenant}?tenants_tab=storage)
  setting for every environment.

A request can run in an environment. A client's **Environment**
applies to every request it signs in for, on either door; a reverse
site's applies to its requests otherwise. When both name one, the
client's wins, so a tester's account reaches QA through any of the
tenant's hostnames. The environment is recorded with each exchange and
its pipeline executions, shown in the exchange's details, and the
**Environment** filter in
[**HTTP**](app:/monitor?monitor_tab=http) and in a pipeline's
executions narrows to it. Deleting an environment takes it off the
clients and sites that named it; exchanges already recorded keep it.

A pipeline reads the tenant's variables in the environment its request
runs in: an environment's value of a key wins over the global one, and a
key the environment does not set falls back to the global value. That
holds for step settings, match conditions, secrets (the value written to
the upstream is the environment's) and the auth-profile token a step
asks for. A Request step's call runs in the environment of the request
that made it, whichever client it is made as. A run from a
[trigger](pipeline-triggers.md#where-a-trigger-runs) runs in the place
it was started for, Live or an environment the trigger lists, whatever
its client's environment; a run in Live, like a request in no
environment, reads the global variables and is recorded with no
environment. An auth
profile's token request runs in the environment whose token it fetches,
and a [replay](replay.md#replaying-from-a-pipeline) through the proxy in
the one its **Environment** picks.

Each environment also has [stores of its own](caching-and-store.md#stores-in-environments):
a request in QA counts, caches and throttles apart from Prod and from
requests in no environment.

**Runs** says which pipelines an environment's requests run:

- **Releases made live in it**, the default: the set of the
  [release](pipelines.md#releases) last made live in the environment.
  Until one is, the environment runs what a request in no environment
  runs.
- **What is saved**: every pipeline as last saved, released or not, with
  the draft of each API definition. Use it for a Dev environment that
  follows each save.

A ready release is made live in an environment with **Make live in…**
on the [**Releases**](app:/pipelines?pipelines_tab=releases) tab, or
through the [API](api.md):
`POST /tenants/:tenant_id/pipeline-releases/:id/activate` with an
`environment_id`. It puts the release's pipelines over what the
environment runs and changes nothing anywhere else: a request in no
environment, other environments, triggers and the release's state on
the Releases tab stay as they were. It needs no release control, any
release can go live in any environment, and the tenant's missing
variables refuse it as they refuse Activate. Such a release cannot be
deleted afterwards. **Roll back in…** on a release, or `POST
…/pipeline-releases/:id/rollback` with an `environment_id`, takes an
environment back to a release that was live in it before, with the
pipelines and API versions it served then. A pipeline's Call steps
find the called pipeline in the same environment's set, and its API
definitions, schemas and examples are those the release pinned. A
trigger's run in the environment calls the pipeline of that set too.

### Git repository [pro]

Git carries releases between installations that share nothing else,
such as a test machine and Prod's own: a release travels as a
[directory](import-export.md#a-release-as-a-directory) on a branch of
the tenant's repository, one branch per environment. The
[**Git repository**](app:/tenants/{tenant}?tenants_tab=git_repository)
section, beside **Environments** in the tenant's **Releases** group, sets the
repository up:

- **Repository**, as `git clone` takes it: `git@host:path`,
  `ssh://…` or `https://…`. A local path or any other protocol is
  refused, and so is a token or password written into the address
  (`https://user:token@…`): give it as the credential below.
- **Authentication**: **SSH key** (an ssh repository) with its
  **Private key**, **Token over https** with a **Username** (`git` when
  empty) and the **Token**, or **None (public)**. The key or token needs
  to read and write the repository. It is stored encrypted and never
  shown again: the field stays empty, an empty one on **Save** keeps the
  stored one, and **Remove stored key** or **Remove stored token** takes
  it away. Picking another kind of authentication drops the stored one,
  and so does pointing a token's repository at another server (host,
  port or protocol): give the token again with that change, since git
  would hand the stored one to whichever server asks for it.
- **Host keys**, the ssh host's keys as in a `known_hosts` file. Left
  empty, the first key the host shows is stored, and every later
  connection checks it; changing the repository without giving keys
  empties them.
- **Poll interval (seconds)**, how often an installation reads the
  branches of the environments it runs: 60 by default, from 15 to 3600.
- **Frozen tests in releases**: a release written to a branch carries
  its pipelines' frozen tests, which hold recorded traffic, **Masked**
  by the tenant's masking rules (the default) or **Left out**.

The repository's host is held to the same rule as a reverse site's
upstream: a loopback or private address is refused unless whoever runs
the installation has [allowed the host](blocked-upstream-addresses.md),
a link-local or cloud metadata address always is, and so is an IPv6
address; git connects only to the address that was checked, and does
not follow a redirect.

**Test connection** lists the repository's branches, or shows git's
error. It tests the saved settings, so it waits for **Save** after a
change. **Remove** deletes the connection and its key or token. Only
tenant admins set the repository up; removing it needs no licence, and
any member who can see it may test it.

Each environment's dialog has three **Git** fields:

- **Git branch**, the branch its releases travel on; empty keeps it off
  git. Two environments cannot share one, and git's rules apply: names
  of letters, digits, `.`, `_` and `-` between single slashes, such as
  `release/prod`.
- **Where it runs**: **On this installation**, or **On another
  installation** for an environment reached only through its branch,
  such as Prod seen from the test machine. Such an environment needs a
  branch and takes releases.
- **Make a release live as soon as it arrives on the branch**, which
  needs a branch.

An environment on another installation runs no requests here: a
client's or reverse site's **Environment**, a trigger's **Runs in**
and a replay's **Environment** do not offer it, and an environment
cannot be moved there while a client, reverse site or trigger still
names it.
Making a release live in it does not check its variables here; its own
installation checks them when it makes the release live.

The list's **Git** column shows the branch, with **remote** and **live
on arrival** where they apply. A [tenant export](import-export.md)
carries an environment's branch, but not where it runs or the arrival
choice, which differ from machine to machine.

#### Writing releases to a branch

When a release is made live in an environment, or rolled back to there,
it is written in the background to the branch of the next environment in
the order that takes releases (one that follows saves is passed over),
when that one has a branch: one commit holding the release as a
[directory](import-export.md#a-release-as-a-directory). Making a release
live in QA writes it to Prod's branch, ready for Prod's installation.
The directory's `source` names this installation, the environment it went
live in and who made it live, by display name: the commit's author is
that name with the address `release@alternera.invalid`, never anyone's
email. Only the release's own files are replaced, so a README or CI file
on the branch stays; a branch that does not exist yet is created, and a
release that changes nothing on it makes no commit. Variables travel by
name only, never their values.

The environment's box on the [**Releases**](app:/pipelines?pipelines_tab=releases)
tab says how its newest release went: **Writing to** the branch,
**Written to** the branch at a commit, or **Not written to** it, with
git's reason on hover. A failed write raises a notice and is tried again
a few times, unless the repository refused it outright (no right to push,
a protected branch), which another try would not change. The notice
clears with the next good write, or when there is no longer a branch to
write to.

#### Reading releases from a branch

An environment that runs on this installation, takes releases and has a
branch has its branch read on the connection's poll interval. A new
release there is [imported](import-export.md#a-release-as-a-directory)
as a ready release: its pipelines are saved as they stand on the
branch, and the release keeps where it came from (the installation, the
environment it went live in and who made it live). Make it live by hand,
or tick **Make a release live as soon as it arrives on the branch** in
the environment's dialog; a release that needs variables this installation
does not have yet still lands, ready, and says what it lacks.

Nothing is imported twice: a commit this installation wrote itself, and
one that changes only files beside the release (a README), are skipped.
An import saves the release's pipelines over this tenant's, so it would
change at once what runs wherever saves run. The release therefore
waits on the branch while release control is off, or while an
environment on this installation other than Saved follows saves, and is
imported on the next read after that no longer holds. Saved does not
hold it: Saved shows what is saved, and an import is a save.

The environment's box on the [**Releases**](app:/pipelines?pipelines_tab=releases)
tab says what was last read: **Imported from** the branch at a commit,
**Up to date with** it, **Held** while a release waits, or **Not
imported**, with the reason on hover. A refused release is not tried
again on its own: fix the reason and press **Read again**. A branch that
cannot be read, a release that is refused and one that waits each raise
a notice, which clears with the next import.

#### Edits and hotfixes on the installation that runs the environment

A pipeline saved on this installation after the environment's branch last
held it shows **edited here** in that environment's column of the
[**Pipelines**](app:/pipelines) list, in place of
**behind**. The next release that arrives on the branch saves over such
an edit: it still lands, ready, and the environment's box and a notice
name the pipelines whose edits it replaced, until the next release
arrives. Each edit stays in its pipeline's history.

A release made live in the environment that did not come from its branch
(a hotfix made here) is written back to that branch, so the installation
before sees what runs here. The box says how it went: **Writing back
to**, **Written back to** at a commit, or **Not written back to** the
branch. A write back never lands over a release on the branch that this
installation has not read yet: it shows **Not written back** with a
notice at once, and is tried again a few times, so it usually goes
through after the next read and the notice clears.

#### An environment on another installation

An environment that runs on another installation and has a branch (Prod,
seen from the test machine) has its branch read too, on the same poll
interval, but nothing on it is imported on its own. Its column shows
what is on the branch, not what runs there: its box on the
[**Releases**](app:/pipelines?pipelines_tab=releases) tab says
**Release … on** the branch, or **Nothing written to** it yet, and its
column in the [**Pipelines**](app:/pipelines) list holds the revisions
the branch last carried.

Promoting a release into it, or **Make live in…** it, writes the release
to its branch for that installation to take in; the box then says
**Writing to**, **Written to** or **Not written to** the branch.

A release on the branch that this installation did not make (a hotfix
made live there and written back) shows as **On release/prod: not made
here** (with its own branch), with a line naming the release and who made it live, and a
notice. **Import** takes it in as a ready release: like a release that
arrives on the branch of an environment that runs here, it saves its
pipelines over the ones here, so an environment that follows saves runs
them at once, and the confirmation names such environments. It is
refused while release control is off, and when the branch has moved
since the page read it (import what the next read shows). Until it is
taken in, no release is written over it, to that branch or as a promotion
into that environment: the write shows **Not written to** with the
reason, and is written once the hotfix is imported.

Without a git connection, **Make live in…** an environment on another
installation writes nothing: it only records the release as sent there,
and the confirmation says so.

### Compiled environments

Where licensing covers compiled pipelines, an environment that takes
releases on this installation can compile them: tick **Compile a release
when it is made live** in its dialog (off by default; the list shows
**compiled** beside **Releases**). Every release then made live in it,
or rolled back to there, is
[compiled](pipelines.md#compiling-a-version) in the background: its
pipelines at the revisions the environment runs, with the API
definitions, schemas and examples the release pinned. Until the compile
is done the environment's requests run interpreted, then they run the
compiled version; nothing else changes, and Live's own compiled version
is not touched. The **Environments** strip on the
[**Releases**](app:/pipelines?pipelines_tab=releases) tab says
**Compiling…**, **Compiled v12**, or **Not compiled: runs interpreted**
with the reason when you point at it; a failed compile also raises a
notice. Environments that run the same pipelines share one version
("Compiled v12, shared with Prod"), so promoting a release from QA to
Prod costs no second compile, and rolling back reuses the version built
the first time. A compile that did not finish, because the proxy
stopped during it or the licence came later, or that failed, is tried
again when the proxy starts and at each storage cleanup; so is one an
upgrade made unusable, which runs interpreted until then. These versions
are not offered as Live's versions, and old ones are cleaned up with the
others, never one an environment still runs; they count apart from
Live's, so promotions do not push Live's own versions out. A trigger's run in an environment runs interpreted, as it does in
Live. An environment that follows saves always runs interpreted, and so
does one without the box ticked. Ticking it compiles the release the
environment runs now; unticking it makes its requests run interpreted at
once. An environment on another installation does not offer it: its
requests run there, and that installation compiles for itself.

### Promoting through the environments [pro]

The order of the environments is the order a release moves through
them, and the default environment, the one a request in no environment
runs in, comes after all of them as **Live**. **Promote to …** on a
release on the [**Releases**](app:/pipelines?pipelines_tab=releases) tab
makes it live in the next environment after the furthest one it is live
in: a ready release goes to the first environment that takes releases,
one live in QA to the environment after QA, and from the last one to
Live, which is the same as **Activate** and needs release control on.
Environments that follow saves are skipped, since no release goes live
in them. The tab's **Environments** strip shows what each one runs now,
in that order, and each release says where it is live.

On the [**Pipelines**](app:/pipelines) list each
environment has a column, Live last, with the revision of the pipeline
it runs: **saved** for one that follows saves, **—** for one that does
not have the pipeline, and **behind** where a newer revision is saved.
The arrow beside a revision promotes that pipeline alone: it makes a
release of the pipeline at that revision, named after the environment it
came from, and makes it live in the next environment, so a fix tried in
Dev reaches QA without releasing the rest. Before Live the question names the
[requests](work.md#confirming-what-was-built) that nobody has confirmed. Through the
[API](api.md#pipelines), `POST …/pipeline-releases/:id/promote`
does the same as the release's button, and `GET
…/pipeline-releases/environments` lists what each environment runs.

### Global and environment variables

[**Variables**](app:/tenants/{tenant}?tenants_tab=variables) is one
table: a row per key, sorted by key, ten keys per page, with a **Global**
column and, where licensing covers environments, one column per
environment in their order. A global variable applies everywhere; an
environment's value of the same key overrides it for requests that run
in that environment. A cell shows its value, a secret as dots; an
environment cell without a value of its own reads **uses Global** when
the global column has the key and **—** (not set) when nothing sets it.
Click a value to edit it, or the trash button beside it to delete it;
click an empty cell to create the key in that column, the global's
**Secret** box already set to match. **New Variable** creates a global
variable; a variable's column is fixed when it is created. The global's
description shows under the key, and each cell's own description on
hover.

A global variable that one of the tenant's plugin hosts reads (its
configuration lists it, as `NAME` or `secret.NAME`) carries a badge
naming the host, such as **Camel host erp**. Saving a new value restarts the
host's processes one at a time with it, and the notice says so (a new
description alone restarts nothing); renaming it, or making it secret or
plain, takes it from the host, which stops as on a delete, and the notice
says that instead; while the host still lacks another variable it lists,
the notice names that one rather than promising a restart; deleting it first asks, naming the host, and stops the host: each
process finishes the calls it has in hand, and none starts again until
the variable is defined once more. A name a host lists that the tenant does not
define is listed above the table, under **Read but not defined**: the
host does not start until it is.

### Adding a variable

The dialog takes the **Key**, the **Value**, a **Description** and the
**Secret (encrypted)** box. A key that breaks the uppercase rule is
refused with "must contain only uppercase letters, numbers, and
underscores". The same key may exist once globally and once in each
environment; a second copy in the same scope is refused with "Global
variable with this key already exists" or "Variable with this key
already exists in this environment". Only tenant admins and developers
may write; a log viewer sees the lists. A variable an auth profile's
**Token URL** names decides where the profile's credentials are sent. A
developer may change it, but a change that can send the token request to
another server (another host, port or protocol; creating the variable in
an environment, or renaming, moving or making it secret, counts as such)
makes the profile forget its client secret, password, refresh token and
static token and switches it off. A tenant admin then enters them again
and switches the profile back on. **Before you enter a profile's secrets,
check the value of each variable its Token URL names**, the global one and
the one in every environment: a developer can change them, and the secrets
are sent to whatever server they name. That goes for a new profile as well.
A change that keeps the server, such as
a new path, and any change by a tenant admin, keep them.

### Choosing the environment a test uses

A test picks its environment in the editor's **Environment** field,
shown when environments are licensed; **(Global variables only)** is the
default. The choice applies when a
mock or spy matches and asserts on proxied traffic, and in the editor's
condition preview.

### Secrets

Tick **Secret (encrypted)** to store the value encrypted with the
installation's `CLOAK_KEY`. The list shows `••••••••`, the edit dialog's
field reads **Value (leave empty to keep current)** and an empty field
keeps the stored value, and the API and MCP tools return a mask, never
the plaintext. The value is decrypted only at the moment of
substitution.

Unticking the box on an existing secret never reveals the stored value,
for any role: the same save has to carry a new value, which replaces the
secret as plain text; without one the save is refused with "enter a new
value to make this variable non-secret; the stored secret is not
revealed". The API and MCP tool follow the same rule. Since the new
value replaces the ciphertext without decrypting it, this works even
after the installation's encryption key changed. A secret that can no
longer be decrypted is left out of substitution entirely, hiding any
global value of the same key, so the reference stays unresolved; the
server log names the affected keys, and the page still shows `••••••••`.

A secret a pipeline step sends is recorded as its reference, never its
value, in the exchange, the pipeline's executions and everything else
that shows them; see
[what a recording shows](pipelines.md#tenant-variables-and-secrets).

This hides a secret from view, not from the people who write pipelines:
anyone who may write a pipeline can have a step send a secret to a server
of their own and read it there. See
[what a Developer does not see](members-and-clients.md#what-a-developer-does-not-see).

Resolved variables are cached in memory per tenant and environment. The
cache is dropped on every instance on any variable create, update or
delete and on any environment delete, so a change applies to the next
request.

The MCP tools are `list_variables`, `get_variable`, `create_variable`,
`update_variable` and `delete_variable`. None creates or changes an
environment: `list_environments` lists them in order with their ids, as
does the JSON:API, whose `POST /tenants/{tenant}/environments/reorder`
takes every environment id in the new order. A field left out of `update_variable` is unchanged;
`create_variable` makes a global variable unless an `environment_id` is
given.

## Auth profiles

An authorization profile binds a host pattern to credentials. When a
[replay](replay.md#what-you-can-edit) with re-authorization on targets a
matching host ([which profile applies](#which-profile-applies)), the
proxy fetches an access token, caches it, and writes it into the
request's `Authorization` header. Existing header casing is kept; a
request that already carried `Authorization` has only its value
replaced, and duplicate copies are dropped. When no token can be
obtained the request is not sent at all (the replay shows the detail),
never sent without the header.

Pipelines use profiles in three places, with the same matching rule and
the same cached tokens:

- A [Request](plugin-request.md#authorizing-the-call-with-an-auth-profile)
  step with **Authorize with the auth profile for this URL** sends its
  call with the token of the profile for the call's URL, and calls once
  more with a new token on a `401`.
- An [Authorize](plugin-authorize.md) step puts the token of the profile
  for the request's host on your clients' own traffic through the proxy,
  and sends the request once more with a new token when the service
  answers `401`
  ([when the service answers 401](plugin-authorize.md#when-the-service-answers-401)).
- An [Anypoint MQ](plugin-anypoint_mq.md#the-broker-and-its-credentials)
  step sends every call to its broker with the token of the profile for
  the broker's host, and calls once more with a new token on a `401`.

Each fails the step with `auth_failed` when no profile applies or no
token can be had. Other proxied traffic is not touched, and neither are
staleness checks, which send nothing.

### The Authorization page

[**Authorization Profiles**](app:/tenants/{tenant}?tenants_tab=authorization)
lists each profile with its **Name**, **Host Pattern**, **Grant Type**,
an **Enabled** or **Disabled** badge and **Token Status**, sorted by
host pattern, ten per page. The status is *no token*, *valid* (a token
with no expiry), *valid until …* in UTC, *expired*, or *last fetch
failed:* with the reason. It is read when the page opens and after one of
the page's own actions, so a token that expires while you look keeps
reading *valid until*.

### Creating, disabling and deleting a profile

**New Profile** opens the form described under
[profile fields](#profile-fields); press **Fetch token now** afterwards
to prove it works ([testing a profile](#testing-a-profile)). The pause,
pencil and trash buttons disable, edit and delete; delete asks for
confirmation and drops the profile's cached tokens.

Creating, editing, enabling and deleting need a `tenant_admin`
membership of this tenant. A super admin who is not a member sees the
list and **Fetch token now** only.

### Profile fields

| Field                         | Notes                                                        |
|-------------------------------|--------------------------------------------------------------|
| **Name**                      | Display name                                                 |
| **Host Pattern**              | An exact hostname or IP address, or a `*.suffix` wildcard (`*.ai` included), stored lowercased; no scheme, port, path, mid-name `*` or regular expression — "must be an exact hostname or a *.suffix wildcard" |
| **Grant Type**                | **OAuth2 Client Credentials** (the default), **OAuth2 Password**, **OAuth2 Refresh Token** or **Static Token** |
| **Token URL**, **Client ID**, **Client Secret**, **Scope** | For the three OAuth2 grants; the first two are required ("is required for this grant type"), scope is optional; URL, client ID and scope may contain `{{VARS}}` |
| **Client Auth Method**        | **Send in request body** (the default) or **Basic auth header** |
| **Username**, **Password**    | OAuth2 Password only; the username may contain `{{VARS}}`    |
| **Refresh Token**             | OAuth2 Refresh Token only                                    |
| **Static Token**, **Expires At** | Static Token only: a token you paste, with an optional expiry entered in your local time and shown in UTC |
| **Port**                      | Optional, 1 to 65535. The profile applies to this port only; empty means the scheme's default, 443, not "any port" |
| **Allow plain http**          | Off by default. Ticked, the token is also sent over plain `http://` (to **Port**, or 80 when it is empty), for a local or test upstream |
| **Authorization Header Prefix** | Written before the token with a space; `Bearer` is filled in for a new profile, and an empty field sends the bare token |
| **Enabled**                   | Disabled profiles are never matched; two disabled profiles may share a pattern, but "An enabled profile with this host pattern already exists" |

The four secrets (client secret, password, refresh token, static token)
are stored encrypted and never shown again; the edit form labels them
**(leave blank to keep current)** and a blank field keeps the stored
one. A secret is required the first time only. Switching a profile's
grant type does not clear the previous grant's fields, so a profile
switched from OAuth2 to Static Token and back reuses its old client
secret without asking. A blank **Expires At** clears the expiry; an
unparseable one keeps the stored value.

### Which profile applies

A profile's token goes to one scheme and one port. A request to
`https://` matches a profile when its port is the profile's **Port**, or
443 when that is empty. A request to `http://` matches only a profile
with **Allow plain http** ticked, and then on **Port**, or 80 when it is
empty. Any other scheme never matches, and a request that matches no
profile goes out without an `Authorization` header from this feature.
So a profile with both fields empty applies only to `https://` on 443:
used against `http://` or another port it sends no token, the replay
goes without `Authorization`, and a pipeline's Request or Authorize step
fails with `auth_failed`.

Among the enabled profiles that pass that test, the exact hostname wins
over a wildcard, and among wildcards the longest suffix wins. A profile
that fails the scheme or port test never hides one that passes.
`*.example.com` matches every host below `example.com` at any depth
(`api.example.com`, `a.b.example.com`) but not `example.com` itself. The
host is compared without regard to case or a trailing dot.

### Testing a profile

**Fetch token now** acquires a token immediately and reports "Token
fetched for <name>" or "Token fetch failed: <detail>". A second press
within five seconds is not a new fetch: it answers with the token or
error already in hand and says so.

A forced fetch spends the profile's credentials at its token endpoint,
so it needs the `tenant_admin` or `developer` role, or a super admin
with the `super_admin_bypass` gate. A user who loses that role while the
page is open keeps the list and its **Token Status**; the fetch is
refused with "You don't have permission to fetch tokens" and the button
goes.

### Tokens

For the OAuth2 grants the token request is a form-encoded `POST` to the
**Token URL**; a static token needs no request and fails with "static
token is not set" or "static token expired" when it cannot serve. The
token request goes through the proxy, but no [mock or spy](mocks.md)
matches it: it carries the profile's secret, which whoever writes tests
must not be able to read back, so it always reaches the real token
endpoint.
Tokens are kept in memory per profile and environment:

- a token counts as valid until 30 seconds before its expiry; a response
  without `expires_in` is kept for 5 minutes, and a static token with no
  expiry never expires;
- concurrent requests for a stale token trigger one fetch;
- a failed fetch is remembered for 30 seconds and shown as the profile's
  status; **Fetch token now** bypasses that, subject to its own
  five-second cooldown;
- a refresh-token grant that returns a new refresh token stores it on
  the profile, and instances take turns at this grant, each reading the
  stored token first, so a refresh token that works only once is never
  sent twice;
- editing, disabling or deleting a profile drops its tokens on every
  instance, and a restart clears them all. An instance that missed the
  change, cut off from the others, catches up within five minutes.

The page's status column and **Fetch token now** have no environment:
`{{VARS}}` in a profile resolve from global variables only, and so they
do for a replay sent direct to the upstream. A pipeline's Request or
Authorize step asks for the token of the environment its request runs
in, and a [replay](replay.md#what-you-can-edit) through the proxy for
that of the environment it runs in, so the profile's `{{VARS}}` take
that environment's values, and each environment keeps a token of its
own.

Failures read "token endpoint returned HTTP <status>" with the server's
`error` and `error_description` when it sent them, "token response
missing access_token", "token endpoint returned a non-JSON response
(HTTP <status>)", "token endpoint unreachable (…)" or, after the
installation's encryption key changed, "stored client secret cannot be
decrypted (encryption key changed?) — re-enter it on the profile"; that
last check runs before any request goes out.

Token requests go out through the proxy, attributed to the tenant, so
they are recorded like any other exchange, with their credentials
replaced by `[REDACTED]` before the row is stored, whatever the tenant's
own redaction settings say: the `Authorization` header, the client
secret, password, refresh token or client assertion in the form body,
and the access, refresh and ID tokens in the response. Every other field
stays, so a failed grant still shows what was asked and the
authorization server's `error`. A body the proxy cannot read in full
(compressed, or larger than the inline limit) is replaced whole. The
proxy verifies the token endpoint's certificate according to the
tenant's [SSL verification](certificates.md#ssl-verification) mode.

The fresh `Authorization` header on a replayed request is recorded as
sent. A pipeline's call or request is not: a Request step's call with
Authorize is recorded with its credentials replaced by `[REDACTED]`, and
an Authorize step adds the header to the exchange's redacted headers. A
new tenant's [masking](recording.md#masking) lists include
`authorization`, `client_secret` and `(?i)client_secret=[^&\s]+`, which
hide such values on screen; keep them on the **Data masking** card of the
[**Privacy**](app:/tenants/{tenant}?tenants_tab=privacy) section if
you record that traffic.

The MCP tools are `list_auth_profiles`, `get_auth_profile` (with the
token status, optionally per environment), `create_auth_profile`,
`update_auth_profile` (both take `port` and `allow_http`),
`delete_auth_profile`, `set_auth_profile_token` (a new static token for
a Static Token profile) and `fetch_auth_profile_token`, which reports
success or the failure detail and never returns the token itself. Like
the button, it forces a fetch with the stored credentials, so it needs a
`tenant_admin` or `developer` key; a `log_viewer` key reads the status
through `get_auth_profile` and is refused the fetch.
