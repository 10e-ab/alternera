---
title: Systems
section: Tenant administration
order: 37
summary: Name the systems your integrations talk to, by their hosts, describe each one, and see its calls, the flows that use it and the configuration that points at it.
verified: "0.9.0"
---

A **system** is something outside the proxy that your integrations call or
are called by: a payment provider, an ERP, a partner's API, a database, an
internal service. You describe each one once, with a name, a key and the
hosts it answers on, and the proxy then shows you, for each system, which of
your configuration points at it and how much traffic went to it.

A system is defined by its **endpoints**, never by a list of objects you
keep up to date by hand. Sites, pipelines, API definitions, auth profiles and
certificates name hosts already; the proxy finds the ones that match a
system's endpoints each time you open the system. Add an endpoint and the
configuration and traffic for that host join the system; remove it and they
leave.

The [**Systems**](app:/systems) page in the sidebar lists them.

## Endpoints

An endpoint is a host in one of two forms, with an optional port:

- an exact host, `api.example.com` or `api.example.com:8443`, which matches
  that host only;
- `*.` and a domain, `*.example.com`, which matches every host under the
  domain (`a.example.com`, `b.a.example.com`) but not `example.com` itself.

Globs elsewhere in the name and regular expressions are refused, and so is
an endpoint that would match every host: a system names its own hosts. An
endpoint without a port matches the host on any port.

An endpoint can be limited to one **environment** (see
[Environments](app:/tenants/{tenant}?tenants_tab=environments)), so that the
test and production instances of a system can have different hosts, or the
same host can belong to a different system in each environment. Without an
environment it holds in every environment.

### Which system a host belongs to

A host belongs to one system. When several endpoints match it, the most
specific one wins:

1. an exact host before a `*.` domain;
2. a longer domain before a shorter one, so `*.eu.example.com` wins over
   `*.example.com`;
3. an endpoint with a port before one without.

This lets one system own `*.example.com` while another owns
`payments.example.com`. Two endpoints that are equally specific and could
match the same host in the same environment would leave the answer to
chance, so saving the second one is refused, naming the system that has the
first. An endpoint for every environment overlaps each environment's
endpoints.

## The Systems page

The page shows the tenant's systems as a **Table**, as **Cards** or as a
**Map**, and under them the hosts the traffic reached that no system has
named yet. The figures cover the last 7 days. The tabs in the sidebar switch
to [**People**](people.md), who has a say about the systems, and to
[**Quantum readiness**](quantum-readiness.md), which of them still agree a
classical key exchange; the **Systems** and **People** tabs say how many
there are. **Export** and **Import** beside the title open the
[export and import](import-export.md) pages for the tenant, where systems
and people travel with the rest; both are offered to a tenant admin or a
developer.

One filter above the views narrows all three:

- **Search**: name, key, description, a host or the owner;
- **Kind** and **Owner** (or **Nobody yet**);
- **State**: **Something to look at** (an open alert about it, or of 20
  or more calls either way, 5 % or more failed), **Working normally**, or
  **No calls in 7 days**;
- **Direction**: **Calls Alternera** (the system has clients or sites,
  see below) or **Is called through Alternera** (it has hosts, or calls
  reached it);
- **Pipeline**: a part of the name of the pipeline the calls went through
  (an app's name, such as `ifs-sapi`, keeps all its routes), **Any
  pipeline** for the calls some pipeline handled, or **No pipeline** for
  those none did. It offers the names as you type.

The sidebar has quick filters for the same list, each with how many
systems it leaves within the other filters: **All systems**, **Something
to look at**, **No calls in 7 days** and **No owner**. They set **State**
and **Owner**; the two states have no number until the traffic is read.

**Clear** empties it and **Refresh** reads the figures again. The line
below it says how many systems are shown of all of them, and holds the
**View** switch. For a tenant admin or a developer, **New system** in the
page's title bar opens the form for a new one: name, key, kind, stage, importance, a description and its endpoints,
one per line. When the name or key you type is one a system already has,
the form says so and offers to add the endpoints to that system instead of
making a second one; the endpoints it already has are left out. Change the
name and key to add a new system after all.

**View** under the filter picks how the systems are shown. The address
keeps the view and the filter, so a link or a reload opens the same list. The line beside it says
how many hosts the traffic reached.

**Table**, the view the page opens in, has a row per system: its picture
and name (a link to its page), its kind, its owner (or **Nobody yet**),
its state, a small chart of its calls per day, its calls in 7 days and how
many hosts it has.

**Cards** shows a card per system, however many there are: its kind and
whether it is critical, its one-line description, a small chart of its
calls per day and how many calls it had. The line at the bottom says how
it is doing:

- **Working normally**: it answered;
- **1 thing to look at** (or **2 things …**): each open alert about the
  system is one, and so is a failure rate of 5 % or more of 20 or more
  calls. A system with an open alert says so even when it had no calls;
- **No calls in 7 days**.

A **call** is a request the proxy recorded on its way to one of the
system's hosts (see [Recording and the monitor](recording.md)); traffic the
tenant does not record is not counted. A call **failed** when it got no
answer or an answer of 500 or more; a 4xx is the system's answer to a bad
request, not a failure of the system.

**Map** draws who calls what: on the left what called Alternera (a system,
through the clients and sites it owns, or else the client or site
itself), on the right the systems called, and between them the pipelines
the calls went through (**No pipeline** for calls no pipeline touched).
Each column is ordered so that as few lines cross as can be: a client is
drawn next to the pipelines it uses, so the busiest box is not always on
top.
A call a pipeline made, such as a Request step calling a system, is drawn
from the request that set it off: from that request's client, through the
pipeline that serves its route (the last one that ran on it), in a teal
line. A box shows the route of a pipeline named `app · route`; hold the
pointer over any box for its whole name, its calls, a system's hosts, and
the pipeline that signed a pipeline's calls. Clicking a system, client or
pipeline selects it rather than leaving the page: its lines and what they
reach stay lit while the rest fades, and a panel beside the map gives its
calls, failures, hosts and owners, with **Open** for its page (a system's,
or a pipeline's flow). Click it again, press Escape or close the panel to
let go. It draws what the filter leaves, every system the filter counts: a system
no call reached stands with no line and **no calls in 7 d** on the side it
would be on with calls, on the right when it is called through Alternera,
on the left when it only calls it (when a pipeline is picked, only the
systems its calls reached). A side with more than 8 systems shows one
box per kind with how many there are and their calls, and more than 8
pipelines fold into one box per app (**ifs-sapi · 7 routes**); clicking a
box opens it, and **Group them again** closes them. If the pipelines still
do not fit, the quietest are named in a last **+N more** box, which opens
like a group. Once a box of pipelines is open, every pipeline is drawn
and the map grows to hold them. A line that runs through Alternera moves
slowly the way the call goes (still for those whose system reduces
motion); a line planned in a request is dashed and still. An orange dot marks a system, or
a box, with something to look at. **Simple** and **Detailed** switch the
labels on the lines; **Detailed** also puts the round pictures of the
people who decide about or look after a system on its box's lower edge,
up to three and then **+N**, each naming the person and their part and
opening their page. **+** and **−** in the drawing's corner, or Ctrl
(Cmd on a Mac) and the wheel, zoom from 20% to 250% of its own size; the
percentage goes back to 100%, **Fit** shows it whole again, a drag moves
a zoomed drawing, and **Fullscreen** shows it alone. The drawing can be saved as SVG or PNG, with the
uploaded pictures in the file, or copied as Mermaid text, which has no
pictures.

**Seen in traffic, not named yet**, a card under the views, lists the
hosts that carried traffic and that no system claims, busiest first, with
what each one looks like. Its header says how many there are and folds the
card away; clicking it again opens it. What a host looks like:

- **Part of** a system: it shares its domain with that system's hosts,
  or its domain carries the system's key or name (`itab-cfg.ifs.cloud`
  for a system called IFS, even one with no endpoints yet); **Add to** it
  makes it one of that system's endpoints;
- **A new system**: pipelines call it; **Name it** opens the new-system
  form with the host as its endpoint;
- **Probably not a business system**: the name looks like telemetry,
  updates or a content network;
- otherwise nothing to go by, and **Name it** as well.

**Ignore** takes a host off the list, for hosts that are not systems of
their own. The link under the list shows the ignored hosts, and **Show it
again** puts one back. The list shows the busiest 8 hosts; the link below
it shows them all.

The traffic is read when the page opens. If it cannot be read, the page
says so and shows no figures rather than zeros.

## A system's page

The name and the line under it are edited in place: click, type, and the
page saves when you leave the field and shows **Saved**. The page's
sections are listed in the sidebar, as on a request's page, in four groups:
**About** (**Overview**, **How it is connected**, **Who to talk to**),
**Use** (**Connections**, **Traffic**), **Work** (**Requests**, **Tasks**,
**Alerts**) and **Context** (**Conversation**, **Documents**), each with
its count where it has one; on a narrow window they are a list to pick from
above the page. An open circle before **Overview** means one of its texts is not
written yet, and before **Who to talk to** that nobody is named. Above the
sections, on every one, a card shows its **Stage**, **Importance**, **Kind** (click it
to change it), **Owner**, **Last call** and **Key exchange**: whether its
hosts agreed a post-quantum key exchange over the last 7 days, and how
many did not ("Classical, 2 hosts not post-quantum, 1 on TLS 1.2"). A host
counts as not post-quantum when either direction, the proxy's call to it
or a client's connection to the proxy for it, agreed a classical one.
Click it to open [**Quantum readiness**](app:/quantum-readiness) found to
the system.

**Overview** holds three short texts, **What it is**, **What we use it
for** and **Good to know**, each written in Markdown and edited in place
(see [Writing in Markdown](requests.md#writing-in-markdown)). **How it is
connected** is a picture of the clients and pipelines that called the
system in the last 7 days; **See everything that touches it** under it
opens **Connections**. **Who to talk to** lists the people with a part in
the system and the tenant admins, and **Add a person** names another:
someone who is in People already, or, for a tenant admin, **A new
person…**.
**Open in assistant** asks the assistant about the
system, for instance to draft these texts. **New request about the …**
opens [a new request](work.md) with the system already named on it.

### Its picture

Every system has a picture, a rounded square that stands for it on the
cards, the map, requests and conversations. Until you choose one it is
the first letters of its name on a colour that follows from the name.
Click the picture beside the name, or **Change the picture** in
**Actions**, to choose:

- **Initials**: up to three letters or digits;
- **Icon**: one of twenty plain icons (a database, a cart, a bank, a
  truck…);
- **Image**: a PNG, JPG or SVG of up to 256 KB, such as the logo of a
  product you run. A PNG or JPG is cropped to a square in your browser
  before it is sent; an SVG is fitted whole into a square, centred, and
  cleaned of scripts, event handlers and links to other files.

Initials and icons sit on one of eight colours, each with a lighter and a
darker shade for the two themes. A colour means nothing: it only tells
systems apart. **Back to initials** returns to the picture a system starts
with. The dialog shows the picture at the sizes it is drawn at, and
**Save** keeps it; **Cancel**, the ×, or Escape leave it as it was.
Pictures stay inside this installation: nothing is looked up elsewhere.

The [assistant](assistant.md#links-and-prepared-settings) can prepare a
picture for you, including from an image you attach to your message,
and you save it in this dialog.

**Connections** lists:

- **Flows that call it**: the pipelines that ran on calls to it in the
  last 7 days, with **What it does** (the pipeline's description), their
  calls and failures, and the pipelines whose host pattern lies entirely
  within its endpoints;
- **How Alternera signs in to it**: the auth profiles, upstream client
  certificates and CA certificates pinned to its hosts, each with its
  **State**: **In use**, **Disabled** or **Inactive** when it is switched
  off, **Expires in** so many days from 90 days before a certificate
  expires, and **Expired**. One that reaches further than this system says
  **Wider than this system** beside its hosts;
- **Other things on its hosts**: sites (by their upstream), API
  definitions, and pipelines that reach further than this system. **Wider**
  names the hosts of an object that overlaps the system but does not lie
  within it, for example a pipeline for `*.example.com` on a system that
  owns only `api.example.com`.

An object that names a host another system owns is listed under that
system, not this one. Each name opens the screen where the object is
edited.

**Traffic** charts the calls for the last **24 hours**, **7 days** or
**30 days**, and lists the system's hosts with their connections, bytes
sent and received and protocols over the last 7 days.

**Requests** lists the requests that name the system: who asked, when,
their state, and **Came of it**, the pipelines and other objects linked to
each request as its result.
**Conversation** and **Documents** hold what was said and handed over about the
system, and what is on those requests; see
[Conversation and documents](conversation.md). **Tasks** lists what someone has
to do about the system: the tasks set on the system itself (**This
system**) and the tasks of the requests that name it, each with the request
it **comes from**, with **Who** has each task and
**Remind**, which leaves a reminder in the conversation of a person a task
is given to; **See all tasks under Specs** opens every task. See
[Building a request and tasks](work.md). **Alerts** lists the system's
alerts of the last 90 days; see [Alerts](alerts.md).

The panel beside the sections shows the last 7 days (calls, the share that
failed, the typical answer time, the number of flows), the hosts the
system is **reached at**, with hosts seen in the traffic on the same
domain, or on a domain that carries its key or name, that you can **Add**, and its details: stage, importance, who runs
it, its key, and who changed it last. On a narrow window, where it would
stand under the section, it shows under **Overview** only.

**Nothing is built without a yes** marks a system whose owner must agree
before anyone builds against it.

**Actions** renames the system, changes its hosts (add one, with an
environment, or remove one), changes its clients and sites, and deletes the
system.

**Rename** changes the name and the key together. The key is the page's
address too, so a new key moves the page to it. Everything that refers to
the system by itself follows a rename; what names it as text does not, and
the dialog lists it before you save: the pipelines whose **Raise an alert**
steps name the old key in **Also about** or **Leave out**, or leave out the
old name, and, for a new key, the links in alert and conversation emails
already sent and exports taken before, which still name the old key.
Change those steps too, or they stop finding the system. Its
**clients and sites** are the [clients](connecting-clients.md) and sites
that are this system calling Alternera: their calls count as its calls on
the map and under **Direction**. One client or site belongs to one system;
picking one another system has says which.

## Who can do what

Every member who can read the tenant's pipelines can read its systems.
Creating, changing and deleting systems and endpoints, and dismissing and
restoring hosts, giving a person a part in a system, and choosing a
system's picture, needs the `developer` or `tenant_admin` role; other
members see the pages without the controls that change them. The same rules hold over
[MCP](mcp.md), whose system tools do what this page does. Systems, their
endpoints, their pictures (an uploaded image inside the file) and the
dismissed hosts are part of a tenant's
[export and import](import-export.md).
