---
title: The assistant
section: Installation administration
order: 42
summary: Chat with an AI agent that works through the proxy's tools, from a sidebar on every page; which backends it runs on, and what it may read and change.
verified: "0.9.0"
---

The assistant is a sidebar on every page where you chat with an AI agent.
The agent works through the proxy's tools, the same ones an API key
reaches over MCP, with your role in the tenant: it can list and explain
pipelines, tests and settings, change a pipeline in the open editor or in a request's draft,
and, when the tenant allows it, read the recorded traffic. It asks you
before it changes anything that matters. This page covers the backends
it runs on, who sees it, how a conversation works, what the agent may
read and do, and how it changes pipelines.

## Backends

The agent runs on one of three backends:

| Backend | What runs | Key |
|---|---|---|
| **Coding agent (local CLI)** | the coding agent program installed on the proxy's machine, started for each message; it can also read and change files in a working folder you set | none: it signs in with its own login on the machine |
| **Anthropic API** | the proxy calls Anthropic's model API itself, with a built-in default model unless another is set | an Anthropic API key |
| **OpenAI-compatible API** | the proxy calls a service that speaks OpenAI's chat completions protocol: OpenAI itself, a company gateway, or a model server on the proxy's own machine (`http://127.0.0.1:11434/v1`) | the service's key; a server on the proxy's own machine needs none, nor does one on the host of a proxy in a container (`http://host.docker.internal:11434/v1`) |

A super admin sets up the installation's backends on the Admin page's
[**Assistant**](app:/admin?admin_tab=assistant) page (on an
installation with a single user, that card is on the tenant's
[**Assistant**](app:/tenants/{tenant}?tenants_tab=assistant) section
instead): the model, the default reasoning level (**Effort** for the
Anthropic API, **Reasoning** for the OpenAI-compatible one), the
**Tools** list, the address (OpenAI-compatible), the API key, and the
default backend. **Tools** set to **Compact** offers the model the tools
most tasks need and lets it find the rest on demand, which makes the
prompt about a fifth of the size: worth it for a model on the proxy's
own machine, which reads the whole prompt anew each turn. Left at
**Default**, it is Compact when the address is on the proxy's machine or
a private network and **All tools** otherwise. Compact also adds a few
tools for the page you send from: the traffic tools on the monitor, a
pipeline's tests and releases on the pipelines page, a settings page's own
tools on the tenant page. The Anthropic API backend also offers
**Deferred**: the same tools as Compact up front, and every other tool
sent along unread, which the model finds with the API's own tool search
when it needs one. A key is
stored encrypted and never shown again. To keep keys out of the
database, set them in the proxy's environment instead; a key from the
environment replaces the stored one, and the card says so.
[The Assistant card](admin-users-and-tenants.md#assistant) describes
each field and names the variables.

A super admin may always use the installation's backends. Anyone else
may use one only when the super admin ticks its **Share with every
tenant**: the coding agent then runs on the proxy's machine, signed in
as whoever signed it in there, and an API backend spends the
installation's key. For anyone but a super admin it starts without the
machine account's own coding-agent settings (its user settings file:
hooks, plugins, permission rules, environment values), so sign the coding
agent in with its login, or give it its key in the proxy's environment,
not in that settings file. A tenant can also bring API backends of its own,
with its own keys; see [Tenant settings](#tenant-settings).

Each user picks a backend in their own
[**Settings**](app:/settings?settings_tab=assistant), among those offered to
them in their current tenant; with none picked, the tenant's default is
used, else the installation's. A conversation stays on the backend it
started on, so a change applies to your next new conversation.

When the proxy runs in a container (Docker or Podman), the coding agent
backend would start the program inside the container, not on the
computer that hosts it, so the program, login and files on that computer
are out of its reach. The backend is then off by default, unless the
image ships the coding agent, and the Admin Assistant page says why. Use an API
backend instead, such as a model server on the host at
`http://host.docker.internal:11434/v1`, or install the coding agent in
the image and give it a login through the container's environment.

A model server on your own machine needs a context window large enough
for what the assistant sends with every message: its instructions and the
descriptions of the tools it may use, some 43,000 tokens at the
**Configuration only** data access level and 52,000 at the traffic
levels, or about 7,000 with **Tools** set to **Compact**. The proxy does
not set the window; the model server does, and
some start with a small one and silently drop what does not fit, so the
model never sees most of its tools. Give it at least 65,536 tokens, with
the context length setting its documentation names, and enter the same
number as the backend's **Context window**: the assistant then sizes
what it sends to it, and **Context** shows how full it is. The first message
of a conversation is the slow one: the model reads all of that before it
answers, which can take a minute on a local machine; later messages reuse
what it read.

A long task adds tool results to that with every step. When what the
assistant sends passes about 40,000 tokens, or 60% of the model's
context window when it is known (the **Context window** setting, or a
provider API model's own), the oldest large results are replaced by a
short note naming the tool, and the model calls the tool again if it
still needs the result. One tool result is cut at 100 KB, or at a
sixteenth of the context window (never below 16 KB), with a note asking
the model for less.

A long conversation grows with every message even so. When the model's
context window is known (set as the backend's **Context window**, or
known for the provider API's models) and what the next message would
send passes 70% of it, the agent first writes a short working note of
the conversation (the goal, what it read and changed, what is still
open) and carries on from that note. The messages stay on screen, under
a line saying the agent now works from a summary.

## Who sees it

You see the sidebar in a tenant when all of these hold:

- the assistant is on for the installation (the switch on the
  Admin page's [**Assistant**](app:/admin?admin_tab=assistant) page);
- the tenant offers it, and to you: see
  [Tenant settings](#tenant-settings);
- at least one backend is offered to you there: one of the tenant's own,
  or one of the installation's that it shares with tenants. For a super
  admin, every backend that is switched on and ready counts. For the
  coding agent, ready means the program was found on the machine (on the
  proxy's `PATH`, or at the path set on the Admin Assistant page) and is signed in
  as the operating-system user the proxy runs as; for an API backend,
  its key is set (and, for the OpenAI-compatible one, a model).

The Admin Assistant page says, per backend, whether it is
ready and what it lacks. A newly installed coding agent is found with
**Detect again** there, or at the next start of the proxy.

The switch is on by default and the coding agent backend is on unless
switched off, so an installation whose machine has the coding agent
installed offers the sidebar to its super admins as soon as the proxy
starts, including after an upgrade. Other users get it only once a
backend is shared with them or their tenant adds its own. Turn the
switch off on the Admin Assistant page to keep the assistant away everywhere.

## Tenant settings

A tenant administrator sets up the assistant for the tenant in the
**Assistant** group of the tenant page's sections. Its
[**Settings**](app:/tenants/{tenant}?tenants_tab=assistant) section holds
the assistant's card. It edits in place, like the tenant's other settings:
a changed field is marked, and the bar at the bottom of the window
counts the changes, with **Save** and **Discard**.

- **Offer the assistant in this tenant** turns it on or off for everyone
  in the tenant, super admins included. It is on by default.
- **Suggest in the Text layouts of pipelines and tests** offers members
  [Suggest](#suggest-in-the-text-layouts). It is on by default; a member
  can still turn it off for themselves.
- **Members may let these run without asking** lists the kinds of
  action members may let the agent take
  [without a card](#running-them-without-asking). Every kind is allowed
  in a tenant whose assistant settings have never been saved, and none
  runs without a card until a member picks it for themselves; untick a
  kind to keep its card for everyone. Once the settings are saved, the
  tenant keeps the kinds ticked at that save, so a kind a later version
  adds starts unticked there.
- **Who may use it** (on an installation with more than one user):
  **Every member** (the default), **Tenant admins only**, or **Tenant
  admins and chosen members**, who are ticked in the **Assistant**
  column of the
  [**Members**](app:/tenants/{tenant}?tenants_tab=members) section. A
  super admin may always use it.
- **Backends shared by the installation** lists the installation's
  backends that every member who may use the assistant can run on.
- **This tenant's own API backends**: the **Anthropic API** and the
  **OpenAI-compatible API**, each in a section of its own with its
  **Use this backend** switch, API key, model,
  **Models members may pick**, **Models that read images** and **PDFs**,
  default reasoning level and **Tools** list, as on the Admin Assistant
  page. A tenant's own backend is used instead of the
  installation's of the same kind, and its usage is billed to the
  tenant's key: a new key saved on the Admin Assistant page does not
  reach it. That page names, under each API backend's key, the tenants
  that run it on their own key, with a link to each one's settings. A key is stored encrypted and never shown again;
  **Remove the stored key** removes it. **Fetch models** reads the
  provider's list with the key and address as entered, before **Save**.
- **Default backend** is what a new conversation in this tenant runs on
  for a user who has not picked one.
- **What it may read of recorded traffic**: see
  [What the agent may read](#what-the-agent-may-read).

On an installation with a single user there is one **Assistant** card
on the Assistant group's Settings page: the installation's, with its switch, the
backends, the retention and what the assistant may read. The tenant has
no switch, backends or default of its own there.

A tenant's OpenAI-compatible **Base URL** is an address the proxy
connects to, so it is checked like a reverse site's upstream: a loopback
or private address (a model server on the proxy's own machine or
network) is allowed only once a super admin lists it under **Allowed
upstream addresses** on the Admin
[**Allowed addresses**](app:/admin?admin_tab=allowed_addresses) page, and a link-local or cloud
metadata address never is. A stored key is sent only to the address it
was entered for: moving the base URL to another host asks for the key
again, or for **Remove the stored key**. The proxy reaches the server
over IPv4, so use a name or an IPv4 address; an IPv6 address is
refused. A server at an allowed address may take no key.

## Conventions

A convention is a rule of the tenant's for how its pipelines, tests and
variables are named and described: "pipeline names are the team, a dash
and the service", "every pipeline has an `owner` label", "test names say
what they prove in lower case". Tenant administrators write them on the
Assistant group's [**Conventions**](app:/tenants/{tenant}?tenants_tab=assistant_conventions)
section, where each rule also shows how many bytes the assistant reads
for it when it writes a value the rule is about.

A convention is checked whenever something is saved, whoever saves it:
the pipeline editor, a test or variable form, the API, an import, and
the assistant or another program working over MCP. A rule set to
**Refuse** turns the save down with the rule's message, for example
"Pipeline names are team-service (for example shop-orders)"; a rule set
to **Warn** lets the save through and shows the message as a warning.
Only what a save sets is checked: a pipeline saved before the rule
existed keeps its name and step ids, can still be edited and disabled,
and is checked again only on the value that changes. An import is never
refused by a convention: a pipeline that breaks a refusing rule comes in
switched off, and the import's preview and its results say so (see
[the preview](import-export.md#the-preview)); a test comes in as it is.

Each rule has:

- **Applies to**: a pipeline's name, a step's id, one of a pipeline's
  labels (named in **Label**), a pipeline's description, a test's name (a
  mock's, a spy's or a pipeline test's), a variable's key, or **New
  pipelines need tests**.
- **Rule**: **Matches a pattern** (a regular expression that must match
  the whole value; at most 200 bytes, no backreferences), **Is present**
  (not blank: a description, a label), or **Is one of** a list of
  values.
- **Severity**: **Refuse** or **Warn**.
- **Message** (up to 200 characters) and **Example** (up to 80): what a
  refusal says, followed by "(for example …)". The example must keep the
  rule, so a pattern that does not match its own example is refused.

**Try a value** checks a value against the tenant's saved rules and shows
what a save would answer, before anyone runs into it.

**New pipelines need tests** is on, set to Refuse, for every tenant
until an administrator changes or deletes it. It applies to a new
pipeline the assistant or another program saves over MCP: saved without
the tests that prove it, it is refused (or, set to Warn, saved with a warning) with a message
saying how to pass them. A private pipeline is exempt: it takes no
request of its own, so the tests of the pipelines that call it prove
it. The pipeline editor and the API are not affected: there a pipeline
test is added after the pipeline exists.

The assistant reads the rules that apply to what it is about to write
in the result it writes from: when it opens a pipeline as text it is
told, in one line, the rules for names, ids and labels, and the rule for
test names sits above the test it is given to fill in. Nothing of a
convention is added to what every message of a conversation carries.
The assistant may read the conventions and may not change them.

A tenant has at most 50 rules. Each change is kept with who made it.

## Context and notes

The Assistant group's
[**Context**](app:/tenants/{tenant}?tenants_tab=assistant_context)
section shows what the assistant gives a model to read in this tenant,
part by part, with the size of each and an estimate in tokens. Sizes are
kilobytes of text (1,024 bytes; the exact bytes on hover) and a token is
about four bytes; a part's **Budget** is in the same unit. It is measured
as a model API backend sends it, with the compact tool list, for you and
the tenant's data-access level:

- **Every request** carries the system prompt, the tenant's notes and the
  tool list. A local model reads all of it before your first word, so
  this is the part to keep small.
- **Each page** adds the tools of its area to the list: the traffic tools
  on the monitor, a pipeline's tests on the pipelines page, a tab's own
  tools here on the tenant's page.
- **When read**: the pipeline guide's core, its topics, each recipe,
  each [migration guide](#migration-guides) and the line about the
  tenant's conventions reach the model only when it asks for them.

The totals at the top are what every request carries and what a first
pipeline change usually adds to it (the guide's core and one recipe).
Each part shows its ceiling: the proxy's tests keep its own parts within
these, so a change that makes one larger has to say why. **Show** opens a
part's text as the model reads it. The recipes are one line here, with a
link to the [Recipes](#recipes) page where they are managed.

**Editing a part.** Every text the model reads can be replaced for this
tenant: the system prompt, the pipeline guide's core and each of its
topics, and the description of each tool (**Tools**, under the tool list,
lists them). **Edit** opens the text in a box with its size against the
part's budget; a text over the budget is refused, since an edited part
counts against the same budget as the shipped one. Saving asks first and
the message says the size change. An edited part carries a **Modified**
badge; **Compare** shows the shipped text against yours, line by line, as
the pipeline release comparison does; **Restore** deletes your text and
the shipped one is read again, nothing else changes; **Restore all** at
the top does that for every part. The system prompt is edited as a
template: `{{user_name}}`, `{{data_access}}` and `{{files}}` are filled in
for each conversation with the user's name, the line about the tenant's
data-access level and the line about files and commands.

A tool's description is read by every MCP client in the tenant, not the
sidebar's assistant alone: an external client on
[`/mcp`](mcp.md) and a local model get the same list, and the Tools
table says so. A tenant administrator who edits one is therefore writing
text that every member's client, and every model they use, reads as the
tool's own words; the same trust the tenant's settings already carry. A
super admin's own key is the exception, on an installation with more
than one user: its client reads the shipped descriptions and pipeline
guide in every tenant.
The tool's input schema and what it does stay as shipped.

**Turning a part off.** The rows that can be left out carry a switch in
the **On** column: each tool in the Tools table, each page area under
**Each page adds**, each guide topic and the conventions line under
**When read**, and each recipe on the [Recipes](#recipes) page. A part
turned off carries an **Off** badge and is no longer given to the model:

- a tool leaves the tool list and its calls are refused, for every MCP
  client in the tenant, as an edited description reaches them all (the
  three the assistant asks you and proposes form values and pictures
  with have no switch);
- a page area adds no tools on its pages; they stay a `find_tools` away;
- a guide topic is not served, and leaves the guide core's list of
  topics (unless you edited the core, which is served as you wrote it);
  the core itself is always on, since it is that list;
- the conventions line no longer follows a pipeline's text or its tests;
- a recipe is no longer found, suggested or served, and a recipe of the
  tenant's own that is off no longer replaces the shipped one of the
  same title.

The tool list and the totals at the top count only what is on; a part
that is off still shows its size, so turning it back on shows what it
adds. Only tenant administrators turn parts off and on, and the
assistant may not. Which parts are off travels with the tenant's
settings in an export, and an import makes the file's choice this
tenant's (see [Export and import](import-export.md#importing)).

When a release changes a shipped text you edited, the part says **shipped
text changed** and the tab shows a notice. Your text still stands; open
**Compare** to see the change and choose **Keep my text** or **Restore
the shipped text** and edit it again.

Editing the prompt or a guide changes what the assistant is told, never
what it may do: its tools, your role and the tenant's data-access level
decide that, and a save still waits for the card in the sidebar, whatever
the prompt says. The assistant may read these texts and may not change
them. The texts travel with the tenant's settings in an export (see
[Export and import](import-export.md)).

**Notes on a plugin.** Editing a plugin's topic replaces it; to add to
it instead, use **Notes** on the plugin's row under **When read**. Your
notes are given to the model after the plugin's topic, under "In this
tenant", whether the topic is as shipped or as you edited it, so a
release that changes the shipped text never makes them stale. Write what
your tenant does with the plugin: the header your upstreams need, the
variable that holds a key, which pipeline to copy. The model reads them
only when it opens the plugin's topic, so they add nothing to other
requests; the guide's core marks the plugin "(has notes for this
tenant)" so the model knows to open it. A row with notes carries a **Has
notes** badge, and **Notes** shows their size against the room the
topic leaves: the topic and its notes share one budget, so a longer edit
of the topic leaves less room for notes, and notes over the room are
refused. Saving an empty box, or **Delete notes**, deletes them. A topic
turned off leaves its notes out with it. Notes on a plugin that is not
installed here (from an import, or a plugin since removed) are kept and
listed under the table, where you can read or delete them; they are
given to the model once the plugin is installed. Only tenant
administrators write them, the assistant may not, and they travel with
the tenant's settings in an export (see
[Export and import](import-export.md)).

**Notes** are the tenant administrators' own words to the assistant,
added at the end of its system prompt in every conversation in the
tenant: house advice such as "our upstreams are named after the team",
"answer in British English", or "the staging hosts end in
.staging.example". The model reads them as written, in every member's
conversations, so write only what each of them should be told. They
hold at most 2,048 bytes; the counter under the
box shows how many are used and what that adds to every request. Notes
change what the assistant is told, not what it may do: its tools, your
role and the tenant's data-access level decide that, whatever the notes
say. The assistant may read the notes and may not change them. Each
change is kept with who made it.

## Recipes

A recipe is a whole pipeline with the tests that prove it, written as an
example for the assistant to copy: "how we add the tracing header", "how
our maintenance page answers". The Assistant group's
[**Recipes**](app:/tenants/{tenant}?tenants_tab=assistant_recipes)
section lists every recipe a model finds in this tenant, in one table
with a **Source** column: the recipes the proxy ships with for the common
changes, the ones a pipeline plugin brings with it (**plugin** and the
plugin's id), and this tenant's own (**this tenant**), which come first.
The shipped and plugin recipes are on as they are, checked when the
proxy is built, and cannot be edited; **Edit a copy** opens the editor
filled in from one, to adapt it, and leaves the shipped one as it is.
Each row's switch in the **On** column turns a recipe off for this
tenant, whatever its source: a model no longer finds, is suggested or
reads it (see [Turning a part off](#context-and-notes)). A tenant adds its own with **New recipe**, or
from a pipeline with tests with **Save as recipe** in its row's
**Actions** menu on the [**Pipelines**](app:/pipelines) page, which opens
the editor filled in from it. A tenant recipe saved under a shipped
recipe's title (the same slug) replaces it for this tenant: the shipped
row says **replaced by this tenant's**, and a model that asks for that
recipe, or searches, gets yours.

Each recipe has a title, a one-sentence description, a category
(headers, body, routing, answering, auth, caching, testing or other),
labels to find it by (`name=value` pairs, separated by commas), the
pipeline as text and its tests, in the editors of the pipeline editor's
Text layout. **Check** runs the tests on the pipeline as a save would and
shows the result; a recipe is kept only when every test passes, and never
with a masked value in its tests. The table shows each recipe's status in
words (**passes**, or **stale** with the reason) and the size the
assistant reads when it opens it. A tenant
keeps at most 200; a pipeline's text holds at most 4,096 bytes and its
tests 2,048.

The assistant finds a tenant's recipes as it finds the shipped and
plugin ones: when it asks for the recipes that fit a change, and on your
message when a recipe's title or description fits it. Where a tenant's
recipe and a shipped one fit equally well, the tenant's comes first, so
the assistant does things the house way. **Try a search** shows which
recipes a few words would find.

The proxy runs every recipe's tests again each night. A recipe whose
tests no longer pass, because the plugins or the tenant's settings
changed, is marked **stale** with the reason and leaves the assistant's
index until it passes again; edit it, or delete it.

The assistant may save a recipe when you ask it to, and the sidebar
asks you to confirm first; it does not delete them. Recipes travel with
the tenant's export (see [Export and import](import-export.md)). Each
change is kept with who made it, and **History** shows them; a recipe has
no Restore, since an old text has to pass its tests again: copy it into
the editor and save.

## Migration guides

A migration guide is what the assistant reads when you bring an
integration from another platform (it is not a [migration](migrations.md), which
follows one such integration until it answers here): a gateway's configuration, a
hand-written reverse proxy file, a collection of saved requests. It maps
that platform's pieces onto this proxy's (its routes onto sites and
pipeline conditions, its policies onto steps, its rate limits onto
[usage plans](usage-plans.md), its key authentication onto client
sign-in), names the recipe to copy for each, and lists what has no
equivalent here, so the assistant tells you what it could not carry over
instead of leaving it out.

The **Migration guides** group of the
[**Context**](app:/tenants/{tenant}?tenants_tab=assistant_context) section
lists every guide in the tenant with its **Source**: the ones the proxy
ships with (written for a kind of platform, never a product: "From
another API gateway", "From a hand-written reverse proxy configuration",
"From a request collection"), the ones a pipeline plugin brings with it
(**Plugin** and the plugin's id), and this tenant's own (**This
tenant**). Each row shows the size the assistant reads when it opens the
guide, against the budget of a guide topic.

A guide costs nothing until it is read. The assistant finds one when it
searches the guide for the change with words of the platform (its name,
or its own words for a route or a policy), and reads it whole. When your
message names the platform of one of the tenant's own or a plugin's
guides, the line beside your message tells the assistant that a guide
exists; no other message gets that line.

**New guide** adds the tenant's own: a **Title**, the platform it is a
migration **from**, which may name the product, since the product is
its subject, and the **Guide** itself, at most 10,240 bytes. The
counter under the box shows the size and what it costs when read. A
guide that helps the assistant most has three parts: a table that maps
each of the platform's pieces onto this proxy's, the recipe to copy for
each mapping, and a list of what has no equivalent. A tenant keeps at
most 50. Each of the tenant's guides has **Edit**, **Delete** and a
switch in the **On** column; a guide that is off is not found or read.

The shipped and plugin guides are edited as any other part (see
[Editing a part](#context-and-notes)): **Edit**, **Compare**, **Restore**
and the switch, and **shipped text changed** when a release changes one
you edited. **Edit a copy** opens the new-guide form filled in from one,
under its title: saved so, your copy replaces it in this tenant, the way
a tenant recipe of a shipped recipe's title does; rename it, and both
stand.

Only tenant administrators add, edit and switch guides, and the
assistant may read them and may not change them. The tenant's own
guides, and its edits of the shipped ones, travel with the tenant's
settings in an export (see [Export and import](import-export.md)).

## A conversation

Open the sidebar with the **Assistant** button in the page's bar, or
the one beside the close button of any dialog, such as the pipeline
editor; it stays open across pages until you close it. On a wide screen
an open dialog makes room for the sidebar beside it. Type a message and
press Enter, or **Send**; Shift+Enter starts a new line. What you type
stays in the box while you answer a card or move to another page in the
same browser tab, until it is sent. Up, with the cursor on the box's
first line, brings back the message you sent before, from any of your
conversations; press it again to go further back, and Down to come
forward again, back to what you had typed. A message brought back can be
edited before you send it. The answer streams in, formatted as
it goes; each proxy tool the agent calls appears as a card with the
tool's name, a short summary of its input, and what it returned, or the
error it got. The copy button under an answer copies it as the agent
wrote it, in Markdown; each block of code or text in a box has a copy
button of its own in its corner, which copies only that block.

- One answer at a time: a message you send while the agent is answering
  (the button then reads **Queue**) waits above the message box, and
  starts when the answer ends, with the page you sent it from. Only one
  message waits: what you send after it joins its end, after a blank
  line, and the page you sent the last part from is the one it carries.
  The pencil beside it moves it back into the message box, ahead of
  anything you have typed there, to edit and send again; the **×** takes
  it out.
- **Background agents**: when the assistant hands part of the work to an
  agent that runs in the background, it is listed under *Working…* with
  what it does, and the answer goes on until it ends. Its end is a line in
  the conversation: finished, failed (with the start of what went wrong),
  or stopped. A message you send meanwhile waits in the queue. **Stop**
  ends background agents too, and a line says which ones it stopped.
- **Stop**, beside *Working…* under the answer, ends the current answer.
  The line reads *Stopping…* until the agent has gone, which takes a few
  seconds at most. What the agent produced so far stays in the
  conversation. A stopped or failed answer holds the queued message:
  **Send now** sends it, as does sending another message, which joins
  its end.
  The queue is kept only while the conversation is running, so a held
  queue is lost if the sidebar stays closed for about ten minutes.
- Moving to another page does not interrupt an answer; the sidebar picks
  it up on the new page.
- The agent knows which page you are on, down to the screen's address
  without its filters, and what is selected there (the tenant, the
  pipeline, the test, the exchange, the item open in a test review), by
  id only. With the Workbench open, it also knows which of its tabs is
  in focus and which others are shown in its panes, so "this pipeline"
  means the one you are looking at even when several editors are open.
  It reads the thing itself through a tool, under the rules below.
- The agent also knows where on the page you last were, on every page:
  - the headings, tabs and panels around what you clicked;
  - the label of the field you were in (never what you typed in it);
  - the step, test or exchange shown there;
  - the lines you selected in a script or in a Text layout.

  "This" or "here" in a message means that place. What it reads in a
  view of recorded traffic is left out where the tenant does not let the
  agent read traffic.
- A chip above the message box shows what the agent will be told of
  that place, such as `Email address › New Email Address` or `Script ›
  Source · lines 3–6`, with the whole path in its tooltip:
  - it follows you as you move, and clicking into the message box does
    not change it; on another page it is gone until you come back;
  - while you are in the assistant, or point at the chip, a thin outline
    marks that place on the page;
  - its **×** leaves it out until you go somewhere else;
  - the sent message keeps the chip, so you can see later what each
    question was about.

The conversation's heading names its backend and carries these controls:

- **Context** shows how full the model's memory of the conversation was
  after the last answer: a percentage when the model's limit is known,
  otherwise the number of tokens. A conversation near its limit answers
  worse.
- **Model**, when the installation lists models for the backend, picks
  the one the conversation uses, already before your first message; a
  change applies from your next message, and the agent keeps the
  conversation so far.
- **Reasoning**, on an API backend, picks how much the model thinks
  before it answers in this conversation: **Default** follows the
  backend's own setting, which it names in brackets, **Off** (OpenAI-compatible) makes a thinking model answer at
  once, and higher levels think longer and answer slower. It applies
  from your next message.
- **Permission mode**, on the coding agent; see
  [Files and commands](#files-and-commands).
- **Clear context** makes the agent forget the conversation so far while
  you keep the messages: they stay above a "Context cleared" line, and
  what is below it is all the agent knows. **New conversation** starts a
  new one instead, and it stays new on the pages you go to until you send
  its first message or pick another conversation from the list. Both make the agent leave the pipeline and test
  drafts it had joined, so the next conversation joins afresh rather
  than beside a leftover copy of itself.

Each conversation keeps its history, and the agent continues where it
left off. The list in the sidebar starts a new conversation, switches to
an earlier one, or deletes one; deleting removes its messages.
Conversations unused for 30 days are removed by the hourly cleanup; the
period is set on the Admin [**Assistant**](app:/admin?admin_tab=assistant) page. The
coding agent also keeps its own copy of each conversation on the
machine, which the proxy does not manage.

A conversation works in the tenant that was current when it started.
When you switch tenants, the conversation switches with you between
answers, and says so. The switch clears the agent's context, as **Clear
context** does: the agent starts afresh in the new tenant, so nothing it
read in the old tenant reaches the new tenant's model, recording or
instructions. The transcript above the separator stays for you to read.

## Attachments

A message can carry files: paste a screenshot or a copied file into the
message box, drop files on it, or pick them with the paperclip beside
**Send**. Each shows above the box while it uploads, a picture as a
thumbnail; **×** takes one out. A message may be files alone, with no
text. Up to 10 files go with one message, 20 MB in all:

- **Images** (PNG, JPEG, GIF, WebP), up to 5 MB. A picture larger than
  1568 pixels on its long side is scaled down to that before it uploads:
  the model reads no finer detail, and a smaller picture costs fewer
  tokens.
- **PDFs**, up to 10 MB.
- **Text files** (JSON, YAML, an exported HAR, a log, CSV, code), up to
  256 KB each. They are put into the message as text, after what you
  wrote, so every model reads them.

What a file is comes from its content, not its name: anything else is
refused, with the reason under it, and the message waits until it is
taken out. A paste of text stays text, even when the program you copied
from puts a picture of the selection beside it, as a spreadsheet does.

Images and PDFs go only to a model that reads them, which the backend's
**Models that read images** and **Models that read PDFs** settings say;
a message carrying one to any other model is refused and stays in the
box. The sent message shows its files: a picture opens whole in a new
tab, any other file downloads. They are kept with the conversation, are
open to you alone, and go when it is deleted. On an API backend the
model reads a picture again with every later message of the
conversation, until the history is summarised; a picture counts as about
1,600 tokens, a PDF about 3,000 a page. Files you have attached but not
sent stay behind when you move to another page; a queued message keeps
its files, and the pencil brings them back with its text.

## What the agent may read

The agent acts at your role in the tenant, through a key of its own that
exists only for the conversation and is never listed among your API
keys. What it may read of the tenant's recorded traffic is the tenant's
choice, set by a tenant administrator in **What it may read of recorded
traffic** on the tenant's
[**Assistant**](app:/tenants/{tenant}?tenants_tab=assistant) card (on an
installation with a single user, the one Assistant card there):

| Setting               | What the agent reads                                                      |
|-----------------------|---------------------------------------------------------------------------|
| **Configuration only** | pipelines, tests, settings and variables, and what a pipeline draft's steps do to a recorded exchange without its values; no recorded traffic at all (the default) |
| **Traffic, masked**    | recorded traffic as a member without unmasked access sees it: masked values stay masked |
| **Traffic, unmasked**  | recorded traffic as you may see it                                        |

The agent never sees more than the person asking: at **Traffic,
unmasked** a user who sees masked values in the monitor gets masked
values in the sidebar too. Whatever the setting, the agent is never
offered the tools that return a secret: fetching an auth profile's
token, a client's password, a generated private key, or an export.
At every setting it may read this guide, and it is told to look an
answer up here when you ask how something works.

What the agent reads is sent to the model provider of the conversation's
backend (Anthropic for the coding agent and the Anthropic API, the
service at the configured address for the OpenAI-compatible one) under that provider's terms. That is why a tenant
sends nothing of its traffic until a tenant administrator raises the
setting. The setting applies whichever backend a user picks.

## Recording the assistant's model calls

To see exactly what the assistant sends its model and what comes back, a
super admin can have the proxy record it: tick **Record the assistant's
model calls** on the Admin
[**Assistant**](app:/admin?admin_tab=assistant) page and choose the **Tenant to
record**. From then on each model call of the **Anthropic API** and
the **OpenAI-compatible API**, for a conversation in that tenant, goes
through the proxy and appears in that tenant's
[**HTTP**](app:/monitor?monitor_tab=http) monitor like any other exchange:
the request with the system prompt, the tool definitions and the
conversation so far, and the streamed answer. Conversations in other
tenants still call their model directly, so no tenant's conversations
end up in another tenant's traffic. Nor is anything recorded while the
tenant lets the assistant read unmasked data (**What it may read of
recorded traffic** set to **Traffic, unmasked**): the conversation would then hold values its members
may only see masked, and masking does not reach them inside a recorded
model call. The **Coding agent (local CLI)**
makes its own calls and is not recorded.

- **The keys are always masked.** The `Authorization`, `x-api-key`,
  `api-key` and `Proxy-Authorization` headers of these exchanges are stored masked, whatever the
  tenant's masking and redaction settings say.
- **The assistant does not read them.** Its searches and counts leave
  these exchanges out, it refuses to open one by id and says why, and
  selecting one in the monitor does not point the assistant at it.
  Otherwise each of its reads would be recorded again. You still see them
  in the monitor, and so does every member of the tenant who may read its
  traffic: they hold the whole conversation, so choose a tenant whose
  members may see what is asked of the assistant there.
- **The tenant's pipelines and mocks leave them alone.** These calls are
  recorded, not acted on: no pipeline, mock or read timeout of the tenant
  applies to them, so ticking the box does not change what the assistant
  gets back.
- **The model API's certificate must be checked.** If the tenant skips
  certificate checks for the model API's host (its
  [SSL verification](certificates.md#ssl-verification) settings), those calls are not recorded: they go to the model directly,
  as with the setting off, so the key is never sent to a server the
  proxy has not verified.
- **It adds traffic.** Each call carries 20 to 210 KB of tool
  definitions plus the conversation so far. The tenant's limits on
  recorded body size and its retention apply to these exchanges as to
  any other.
- **A model server on the proxy's own machine** (`http://127.0.0.1:11434/v1`)
  is reached through the proxy, which refuses
  [addresses on its own machine](blocked-upstream-addresses.md) unless
  they are allow-listed. Add the host (`127.0.0.1` or `localhost`, as the
  base URL names it) to the allowlist, or the calls fail while the
  setting is on.

## Files and commands

Only the coding agent has file or command tools; on an API backend the
agent has the proxy's tools alone.

By default the coding agent has no file or command tools either. A
super admin can let it work on a project on the machine with **Works
in** and **Extra folders** under the coding agent on the
Admin [**Assistant**](app:/admin?admin_tab=assistant) page (on
an installation with a single user, the same card on the tenant's
Assistant page). They are the installation's, not a user's, and are
used in super admins' conversations only. The folder must exist and be
readable by the proxy's operating-system user. The folder's own project files, such as
its agent instructions, apply as when you run the agent there yourself.

The MCP servers, plugins and settings that the proxy's operating-system
user has set up for the agent are loaded with a folder only, and in super
admins' conversations only. Without one the agent reads your tenant's own
prompt and notes, and has the proxy's tools alone. If that user's settings
file is where the agent gets its sign-in from, set a folder, or give the
sign-in in the proxy's environment. On an installation with a single user
they are always loaded.

With a folder set, the agent reads inside it without asking, and every
write or command waits for you: a card says what the agent wants to do,
with the tool's name, the file or the command, and, for an edit, the
change. **Allow** lets that one action run. **Allow in this session**
also stops asking for that kind of action: every further use of the
same proxy tool (allowing one pipeline's delete allows the next ones),
or that exact command or file for a command or file tool. A tool that
sends a request from the proxy, or changes trust, access or routing, is
allowed again only for the very same call. What is asked about every time,
such as a migration's switch, has no such button. The card shows every
argument of the call, and the whole input below when a value is too
long for its line; saving a draft shows what the save changes, and
playing a pipeline step shows the step as it is saved, with the address
it calls. It lasts
until the conversation stops running or moves to another tenant, and
the sidebar still lists each action it let through. **Deny** refuses it
and the agent continues without it. A card not answered within ten
minutes is denied, and says so.

When the agent asks you to choose (*The assistant asks you to* … Answer a
question), the card shows each question with its options and what each
one means. Pick one, or several where the options are checkboxes, or
write your own answer in the **Other** box (it is added to any options
you picked), then **Answer**. A question you leave empty goes back
unanswered. **Deny** sends no answer, and the agent goes on without one.
A question the card cannot read says so and offers **Deny** alone.
Such a card always waits for you: neither **Allow in this session** nor
your auto-approval settings answer a question.

A command or file tool you allow runs as the proxy's operating-system
user: it can read what that user can read, its home folder included,
and it sees the machine's proxy settings, including any user name and
password written into a proxy address. Read the card's command before
you allow it.

On the coding agent, the **Permission mode** picker in the
conversation's heading sets how much the agent may do without asking,
from the next turn on:

| Mode             | What the agent does                                                    |
|------------------|------------------------------------------------------------------------|
| **Ask**          | asks before every write and command; the default                       |
| **Accept edits** | edits files in the folders without asking, and asks for the rest       |
| **Plan**         | looks and plans, changes nothing, and shows you the plan on a card; **Allow** lets it carry the plan out. Until then it also asks before the proxy's read tools |
| **Auto**         | decides for itself which file tools and commands are safe, and refuses the ones it finds risky |

These modes are the agent's own, so its documentation has the details.
Without a folder the agent has no file or command tools, and the modes
change little. **Auto** may not be available for every sign-in or
model; the turn then stops with a message and you can pick another mode.
Whatever the mode, the proxy's tools listed below that wait for your
answer still do; **Auto** does not change that. To let some of them run
without a card, see [Running them without asking](#running-them-without-asking).

Most of the proxy's own tools ask nothing first: at your role, the agent
may read anything its level allows, edit a pipeline's shared draft and
suggest verdicts in the [test review](tests.md#reviewing-together). Each
call shows as a card once it has run, with the input the agent sent and
the start of its result, each folded under **Input** and **Result** (JSON
formatted and coloured, as a body in the monitor); untick **Show tool
calls** in the conversation's heading to hide these cards. Your choice
is kept, and cards that ask for your answer always show.

These tools wait for your answer on a card first, like a file write,
because recorded traffic the agent reads is written by others and could
try to talk it into any of them:

- saving a pipeline, or creating or activating one of its releases;
- creating or changing a test (mock or spy), a variable, a resource
  record, a schema, an API definition or example, or a pipeline test and
  its schedules, or carrying out a review verdict on one (each takes
  effect on live traffic at once);
- releasing an API definition, or making one of its versions the Active
  version;
- saving a recipe, which later conversations in the tenant copy;
- running a pipeline step (a real request from the proxy, whose answer
  the agent reads);
- what sends a mail to someone, or decides who gets it: raising or
  changing an alert, writing a message on a system or a request, and
  adding or changing a person or the part they have in a system;
- every delete, clearing a store and deleting one of its entries among
  them;
- every change to the tenant's settings, a store's settings among them;
- these changes to what the tenant trusts or how its traffic is routed:
  - certificates and CAs: adding, uploading, generating, activating,
    deactivating, blocking and unblocking, and registering a client
    certificate that may sign in to the proxy;
  - reverse sites, the active compiled pipelines and the release
    control;
  - auth profiles: creating or changing one, or its token;
  - creating or changing a trusted issuer or a usage plan, changing a
    client's API key, registering a token subject for a client,
    resetting a client's usage, and rotating the client signing key.

### Running them without asking

On your own
[**Settings → Assistant**](app:/settings?settings_tab=assistant) page,
**Run without asking** lets you pick kinds of these actions that the
agent may take without a card, on every backend:

- **Saves that go live**: pipeline saves and releases, tests, variables,
  resource records, schemas, API definitions (their releases and Active
  version too) and examples, review verdicts, pipeline tests and their
  schedules, and recipes;
- **Deletes**, clearing a store among them;
- **Tenant settings**, a store's settings among them;
- **Trust, access and routing**: certificates and CAs, reverse sites,
  the active compiled pipelines and the release control, auth profiles
  and their tokens, clients' API keys and token subjects, trusted
  issuers and usage plans, resetting a client's usage and rotating the
  signing key;
- **Requests and messages sent from the proxy**: running a pipeline
  step, alerts, messages, and changes to the people who are told.

None is picked until you pick it, and only the kinds the current
tenant's administrators allow are offered (see
[Tenant settings](#tenant-settings)). Your picks are one list for every
tenant you work in; a tenant that does not allow a kind still asks for
it. The sidebar still lists each action that ran this way, with the
reason. The agent cannot change these settings itself. Pick only what
you would answer **Allow** to anyway: what the agent reads in recorded
traffic could try to talk it into any of them. This covers the proxy's
own tools; the coding agent's file edits and commands follow its
**Permission mode**.

Some steps ask you each time, whatever you picked here or allowed for the
session. In every conversation: submitting a [request](requests.md), starting
to build one, starting its drafts without a reviewed plan and discarding a
draft. In a conversation that works on a request, also changing the pipeline
itself, making or deleting a pipeline, choosing which compiled pipelines run,
and making, activating or discarding a pipeline release or switching release
control.

Whatever your role, the agent may not change the tenant's masking
settings (the data-access level among them), import settings, change
members, roles, user accounts or tenants, run the installation's own
test suites, or delete recorded data ahead of the retention schedule,
and it is never given the tools listed under
[What the agent may read](#what-the-agent-may-read). It is not given
these either, which stay with people and with
[MCP clients](mcp.md#tools) that use a key of their own:

- [pipeline triggers](pipeline-triggers.md): listing, saving, deleting
  or running one now, and the tenant's caps on trigger and async runs;
- releases per environment: listing the environments, promoting a
  release and rolling one back. It creates and activates releases, and
  switches release control, on a card;
- creating or changing a client, regenerating its credentials and
  creating an API key for it, since each can answer a credential. It
  lists clients and deletes one on a card;
- switching tenants: a conversation's tenant changes only when you
  switch in the application.

A tool added to the proxy later is not given to the assistant until it
has been reviewed for this list.

## Links and prepared settings

When the agent talks about something you can open, such as an exchange,
a pipeline or one of its steps, a test, a migration, a spec, a request or a group of your tenant's
settings, it links to it, and the link opens that screen. It can also
link to a list of exchanges on
[**Search**](app:/search?search_type=http) or the
[**HTTP**](app:/monitor?monitor_tab=http) monitor filtered by URL,
status, method and time range, for example the failed calls to `/orders`
in the last week; other filters you set yourself. A saved search it
creates or reads comes with a link that opens it on **Search**. It
builds such a link from what you ask for, so it offers one even where it
may not read traffic itself: the list opens with your own access. A link
to one exchange needs its id, which the agent only has where it may read
traffic. When you ask how something works, it links the section of this
guide it used. The page never moves by itself: you decide when to follow
a link. Admin, your personal settings, other tenants and other websites
are never linked; they stay plain text. The agent's answers show its
formatting, such as bold text, lists, code and tables; images are shown
as text and never loaded.

The agent can also prepare a change to your tenant's settings on the
settings pages, such as
[**Settings**](app:/tenants/{tenant}?tenants_tab=settings), for
you to check, instead of saving it. The sidebar then shows a card with
each setting it would change, from the current value to the new one,
and **Open the form with these values**. That opens the page that holds
the settings with the values filled in and the changed fields outlined,
and a notice above the settings lists the changes. Nothing is saved
until you press **Save** in the bar at the bottom of the page;
**Discard the assistant's changes** puts back what the form held
before, and the bar's **Discard** drops every unsaved change. Each card opens its form once; after that it shows **Opened in
the form**. The agent cannot prepare the masking or redaction settings,
which include what it may read itself. Because you save the form, the
tenant's settings history shows the change as yours; the card in the
conversation is the record that the agent prepared it.

The agent prepares a system's or a person's picture the same way:
initials, an icon, a colour, or an image you attached to a message in
the conversation, such as a product's logo. Its card has **Open the
picture with these values**, which opens the
[system's](systems.md#its-picture) or the person's page with the
picture dialog filled in. An attached image is cropped to a square by
your browser there, as a file you choose is, so a wide logo loses its
sides; the agent never reads or changes the image itself. Nothing is
saved until you press **Save** in the dialog. Only the assistant in the
sidebar can do this: a client that reaches the proxy's tools from
outside has no dialog to open, and is not offered the tool. The agent
cannot find an image on the internet; attach the file.

## Changing pipelines

The agent creates and changes pipelines through the pipeline tools: it
reads the pipeline as text, changes it, checks and previews it, and
saves it, at your role. The sidebar asks you to allow each save, and the
card shows which pipeline and the lines the save changes: each removed
line in red, each new one in green, with the unchanged line before them.
On a tenant that runs pipelines interpreted, a saved pipeline serves
traffic at once, so the card is where you review the change.

For a common change the agent starts from a recipe: a whole pipeline
with a test that passes, such as removing a response header, sending
requests to another host or sharing steps through a private helper.
Each message you send is matched against the recipes, and the ones that
fit are named to the agent beside it, so asking to "remove the Server
header" points it at that recipe before it writes anything. The same
recipes are open to any [MCP client](mcp.md#building-a-pipeline-from-a-program).

This holds for the pipeline you have open too:

- When the editor you have open on it has no unsaved changes and nobody
  else is in it, the save goes through and the editor moves on to the
  saved pipeline.
- When there are unsaved edits, or other people are in the editor, the
  agent does not save over them: it says who has it open and asks whether
  to join them, keeping those edits, or to save over them.

When you work on a [request](requests.md), its changes go into the request's
own draft of the pipeline instead, and neither the pipeline nor an open
editor changes. See
[Building with the assistant](work.md#building-with-the-assistant).

The agent works in the unsaved edits of an open editor in these cases, unless
the conversation works on a request:

- The pipeline, test or API definition you have in front of you has
  unsaved edits (yours, or someone else's): the agent joins
  them, so it reads what you see and not the saved version.
- You ask for it in a message ("in my editor", "edit it together", "let
  me look before it is saved"), or you agreed to join when it asked.
- A new pipeline you have open in the editor and have not saved yet
  exists only there, so the agent works there.

Otherwise it does not work in an open editor. In one, it joins the way a
second editor does and makes the whole change in one step, from the
pipeline's text.

There, it checks the change with one preview of the edits, and
fixes and previews again only when a step it changed did not apply or
failed. It does not save on its own: when the change works it shows you
the changed step (a script in full), says what the preview showed and
asks whether to save, and saves only once you say so (the sidebar then
asks you to allow the save as well). You can also save the edits
yourself in the editor. When a new pipeline is saved, the
editor moves on to the stored pipeline.

People who have the pipeline open in the editor see its changes arrive,
under the name "Assistant for" followed by yours, in every layout:
Parallel marks the card or field, Horizontal and Vertical the step on
the canvas (open the step for a line diff of what changed and **Seen**), and
Text tints the line with a flag beside it (click a "changed" flag when
you have seen it). Nothing it changes there reaches traffic until
the edits are saved. Before it saves, the agent can run them against
a recorded exchange as the editor's preview does; at **Configuration
only** it sees only whether the pipeline matched and what each step
did, not the exchange's values.

The editor's draft panel is where you review what it did, and the agent
says in the sidebar what it saved. While your sidebar is open, the
editor does not pop up a notification for each change your own
assistant makes, since the sidebar already shows the agent working; the
changed fields still light up and stay marked. Changes by other agents
and by other people's assistants still raise their notification.

## Specs

A [spec](specs.md) says what happens today for one thing that flows
between systems: features, and under each feature scenarios, each a plain
sentence with its Given, When and Then, proven by the pipeline tests
linked to it. The assistant is given the specs of what it works on
without asking for them:

- When it reads a pipeline that serves a spec, the pipeline's text comes
  with the specs it serves: each as short text, with every scenario and
  whether it is proven, failing, not run, untested or has an open
  question. Any [MCP client](mcp.md) gets the same with
  `get_pipeline_text`.
- When you send a message from a pipeline's page, or from a spec's page,
  the first message carries those specs. They are sent once per
  conversation: later messages from the same place name the specs in one
  line, and the full text is sent again when a spec changed, or after
  the conversation's context was cleared or summarised.
- At most 6,000 bytes of specs are handed over this way (about 1,500
  tokens). A spec that does not fit is named, and the agent reads it
  with `get_spec` when it needs it.

The agent treats a spec as what the pipeline must keep doing:

- A change that would break a scenario needs the scenario changed first,
  by a person. The agent says which scenario stands in the way and stops
  there; it does not weaken or delete a scenario, or take a test off
  one, to make a test pass.
- A scenario with an open question is not built until the question is
  answered. Where a scenario has a gap the agent cannot settle, it asks
  by putting a question on the scenario instead of guessing.
- When it changes what a spec says (a whole draft, one scenario,
  removing one, undoing a change from the spec's history, taking a test
  or a pipeline off), the sidebar asks you first. Asking a question,
  linking a test that proves a scenario and linking a system, pipeline
  or API definition run without a card.

The spec's history says who changed what and when, with the wording
before and after; the agent reads it when you ask why something is the
way it is. A spec is the tenant's own text, so in a conversation with
[files and commands](#files-and-commands) the specs are not handed over.

## A suggested reply

When an answer ends, the message box may show, in grey, what you would
likely say next: a yes to a question the assistant asked, the follow-up
it offered. Press Tab in the empty box to put it in, then send it as it
is or edit it first; typing anything else ignores it, and the next
message drops it. The conversation's own backend writes it, with the
conversation's model, in one more request per answer without tools: an
API backend in one call, the coding agent in a short run of its own
(a few seconds, counted in its usage). The request carries the end of
the conversation: what you and the assistant said since the last
**Clear context**, up to 8,000 characters, without the tools' results. Only an answer you are looking
at gets one: with the sidebar closed nothing is asked, nor after an
answer that was stopped or failed. Each backend has its own switch,
**Suggest what to say next**, on by default: the installation's on the
Admin page's [**Assistant**](app:/admin?admin_tab=assistant) page, a
tenant's own API backends on the tenant's Assistant card.

## Suggest in the Text layouts

In the Text layout of a [pipeline](pipelines.md) or a
[test](tests.md#the-text-layout) the assistant also suggests the text at
the cursor (**Suggest**), in one request to your API backend (the one
your conversations run on, else the first offered to you); the coding
agent is not used for it. **Alt**+**\\** asks at once; with the
**Suggest** switch on (this browser remembers it, and it starts off),
each pause in typing at a line's end asks too, so it makes a request
per pause. A comment (`# ...`) just above the cursor is read as what
you want written there. The request carries the text around the
cursor, up to 8,000 characters before it and 3,000 after it, scripts and
any values written in them included, so a secret typed into the
pipeline or test goes to that backend too (a value the tenant masks
reads masked in a test's text, and goes masked). A tenant admin can turn
Suggest off for the whole tenant (**Suggest in the Text layouts of
pipelines and tests** on the tenant's Assistant card), and you can turn
it off for yourself on the Assistant page of your own
[**Settings**](app:/settings?settings_tab=assistant).
