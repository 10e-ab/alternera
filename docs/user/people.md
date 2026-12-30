---
title: People
section: Tenant administration
order: 38
summary: Keep a record of who asks for integrations, who decides about and looks after each system, and who has to be told.
verified: "0.9.0"
---

**People** keeps the people and teams your integrations concern: who asks
for them, who decides about each system, who looks after one, who has to be
told, and the contacts at your suppliers. Most of them never log in to
Alternera. It is the second tab under [**Systems**](app:/systems): the
**Systems**, **People** and **Quantum readiness** tabs in the
sidebar move between the three pages, each with its count beside the
name, or open [**People**](app:/people) directly.

## The four parts

What a person is to a system is one of four parts:

- **Decides**: says yes or no to changes that touch the system, and gets
  its alerts. One person decides about each system.
- **Looks after it**: does the daily work in the system, and gets its
  alerts and tasks.
- **Is told**: kept informed, never asked, never given tasks.
- **Outside contact**: someone at a supplier or a partner, reached by mail
  only.

A person has at most one part in a system. The part decides who is asked
for a yes, who is told, and what the person would see with a login; there is
no separate permission screen.

## The list

The list shows each person or team with what they do (or, for a team or an
outside contact, what kind of contact they are), what they have a say about
(their parts, or **Builds for every system** for a tenant admin), what is
waiting on them, when they were last heard from, and their access.

**Waiting on them** counts the tasks given to them, or to their login, that
are not done, the requests that wait for their yes (a yes no longer
counts once [a later change](requests.md#when-a-request-changes) touches
what they decide about), and the requests they asked for that wait for
their answer: "1 task, 1 yes", "2 tasks, late" (a task's due day has
passed), or **Nothing**. **Last heard from** is the
newest message they said, anywhere, and how: "Today, in Alternera", "10
Dec, by mail", "on a call", "in a meeting", "in a chat"; **-** when they
have said nothing yet. The assistant's own messages do not count.

The access is one of:

- **No login**: they hear from Alternera by mail only;
- **Invited**: sent an invitation they have not opened yet;
- **Logs in · sees N systems**: a member of the tenant, or a guest, who
  sees the systems they have a part in;
- **Admin**: a tenant admin.

The filter above the list narrows it: **Search** finds a name, what they
do, where they work or a mail address, and **Who** keeps **Everyone**,
those **In the company**, those **Outside** it, or those who **Can log
in** (with how many there are). **Clear** puts both back. The filter
is in the page's address, so a link opens the same list, with the panel
folded if it was.

**New person**, in the page's title bar, asks for the name, whether it is a person or a team, what
they do, where they work, a mail address and whether they are outside the
company, and opens the new page. Names are unique in the tenant.

## A person's page

The name and the line under it are edited in place: click, type, and the
page saves when you leave the field and shows **Saved**. Under them, the
access, where they work, the systems they decide about, when they were last
heard from, and an absence that is under way or ahead. **Write to …** opens
the **Conversation** tab, where a message to them is written.

**About** holds three short texts written in place, in Markdown (see
[Writing in Markdown](requests.md#writing-in-markdown)): what the person
decides, how to work with them, and anything good to know.

A person's picture is round: their initials on a colour that follows from
their name, until someone chooses otherwise. Click it beside the name, or
**Change the picture** in **Actions**, to choose another colour for the
initials or a **Photo**: a PNG or JPG of up to 1 MB, cropped to a circle in
the browser and stored small (256 px). A colour means nothing. **Back to
initials** removes the photo; deleting the person deletes it too. An
admin sets anyone's picture, a person with a login their own, and a guest
theirs under **My picture** in their menu. No picture is looked up
elsewhere by the address. The
[assistant](assistant.md#links-and-prepared-settings) can prepare a
person's picture, from a photo you attach, for you to save in the same
dialog.

**Systems and roles** lists the person's part in each system with what it
means and since when. Click the part to change it, or **No part** to take
the person off the system. Choosing **Decides** for a system someone else
decides about is refused, naming that rule. The form under the table adds a
system.

**Requests** lists the requests the person asked for or is building, and
those on a system they have a part in. **Conversation** shows the messages
on their page and what they said elsewhere, and **Documents** their files
and pages; see [Conversation and documents](conversation.md). **Tasks**
lists what is given to them, wherever it comes from; see
[Building a request and tasks](work.md).

**What … sees and is sent** shows what a login would show the person,
worked out from their parts: deciding about or looking after a system shows
its page, traffic, alerts and history, the requests that name it and the
tasks about it; being told shows its page and its open alerts. It never
shows other systems, pipelines, recorded traffic, secrets or other people's
requests. A person who already logs in to the tenant can be linked to that
login here; anyone else is invited as a guest (see
[Guests](#guests)). Under it, the same three cards a guest sees under
**What I am sent by mail** say what the person is sent by mail and when
(see [What people are sent by mail](#what-people-are-sent-by-mail)); you
set them to begin with, and a guest changes them afterwards. Sending mail
to anyone but you is part of licensing as well.

The panel on the right shows how to reach the person (mail, phone and
when), edited in place; **Waiting on …**, when something is: each task (it
opens the **Tasks** tab), each yes a request waits for, each answer a
request needs, which open the request; and the details: where they work, what they do, who
stands in while they are away, the absence itself, when they were added and
who changed the record last.

A system's page shows its people under **Who to talk to**, and the person
who decides about it as its **Owner**.

## Home

**Home** (`/home`) is the page a person starts from. It is built from the
person in People whose login you are, and their part in each system:

- **Waiting for you**: each request in review that names a system you
  decide about and has no yes from you yet, with **Read and answer**, which
  opens the request.
- **Your systems**: each system you have a part in, with your part, its
  calls, failed share and typical answer over the last seven days, and its
  open alerts.
- **Lately on your systems**: the newest things said about them, and on the
  requests that name them, in the last two weeks.

If your login is not a person in People yet, Home says so; pick your login
on your entry's **What they see and are sent** tab. A tenant admin sees any
person's Home from that same tab with **See their Home**, to check what a
login would show them.

## Guests

A guest is a person you invite to log in with the role Guest instead of
a member's role. What a guest sees always follows from their parts, as
the **What … sees and is sent** tab shows: there is nothing to tick, and
the role is given only by the invitation, never by hand, so guests are
not listed on the Users tab. A login for someone other than the admin is
part of licensing.

**Invite …** on that tab opens the invitation: the address it goes to,
what the person will and will not see, how they sign in, and the text of
the invitation, drafted from their parts, which you can change. They sign
in with:

- **A link by mail each time**: nothing to remember; each link works once
  and for 15 minutes;
- **A password they choose**: set the first time; you never see it.

**Send the invitation** mails it. When the installation sends no mail, the
form offers the password alone (a link by mail could never arrive), its
button says **Make the invitation**, and the invitation's address is shown
once, to pass on yourself; **Send again** becomes **Make a new invitation**,
which offers the password even if the invitation was first sent with a
link. Until it is opened the tab shows
**Invited**, with **See the mail**, **Send again** (with a new link) and
**Withdraw**. The link in the invitation works for seven days and only
once; sending it again or withdrawing it ends the link sent before.
Opening the link uses nothing up, so a mail program that checks links
first does not spend it: the person's own click on **Go to my view** does.

Someone who already has a login here (a member of another tenant) is not
asked to choose anything: opening the invitation, they sign in as they
always do and come in, and their own login stays as it is.

Opening it, the person checks the name others see, how they sign in from
now on and what they are told by mail (alerts on their systems, requests
that need their yes, and a morning summary on working days; unticking one
turns that mail off), and comes in to their own Home. A
guest who opens a member page is sent there; a guest has no API, MCP or
assistant either. Someone invited as a guest into two tenants switches
between them in the menu under their name. A guest's pages copy the
member ones, cut to what their parts allow, and follow them: a part you
give, change or take away shows on the guest's open pages at once.

- **Home**: a "This is your view" card until they close it, the requests
  waiting for their yes, their systems with the last seven days and open
  alerts, and what was said lately on what they see.
- **A system**: what it is, its alerts and who has a part in it; for a
  system they decide about or look after, also the requests that name it
  and its last seven days. A system they are only told about says so.
- **Requests**: those that name a system they decide about or look after,
  and those they asked for. A request shows what it means for their
  systems, the whole request and its conversation, where they can write.
  While it waits for their yes, **Your answer** offers **Yes, go ahead**
  (the yes goes on the request with their note, as when the builder
  records one), **Ask a question first** and **No**, which needs a reason;
  both go into the conversation.
- **Ask for something**: the need in their own words, the kind of
  request and which of their systems it is about. It reaches the team as
  a submitted request, with their words as its first message.
- **A client** whose keys they handle (see below): its plan, what it has
  used and had refused, the APIs it may call, its keys and what happened
  with them.

Later they sign in on the sign-in page: it asks for the mail address first
and offers **Send me a link** and **Use a password**, which shows the
password field under the address (where the installation sends no mail, the
password field is there at once). The page says the same whether or not the
address has a login, and never tells who signs in with a password, and a link that has run out has a page of its own that offers
a new one. How many links may be asked for is limited, so nobody can fill
a guest's mailbox, but asking from where the guest signed in before is
never held back by what others asked: nobody can lock a guest out.
An invitation works once: opened, it does not open again.

**How I sign in**, in the menu under their name, shows the address they
sign in with (yours to change, not theirs) and when they last signed in.
There they switch between a link by mail and a password, or change
their password, which asks for the current one. Every switch signs them
out everywhere, mails them what changed (so a password set by someone
at a computer left open does not go unnoticed) and records itself in
what they have done here, so the tab shows the new way. A link is offered only when the installation sends mail. Someone
who already had a login here before the invitation keeps it, and the
page says so. **Sign out everywhere** ends every session of theirs,
the one they are in too.

**My picture**, in the same menu, opens the dialog described in
[A person's page](#a-persons-page): a colour for their initials or a photo.

**What I am sent by mail**, in the same menu, shows the address mail
goes to and the cards described in
[What people are sent by mail](#what-people-are-sent-by-mail). Each change
is saved at once, and you see it on their **What … sees and is sent**
tab.

Afterwards the tab shows when they were last here, how they sign in and on
how many devices, with **Sign … out everywhere**, which ends every
session, and **Take the login away**: they are signed out at once, keep
their parts and what they wrote, and hear by mail as before. For someone
who also logs in elsewhere (a member of another tenant, or a guest there
too), only this tenant is yours: **Sign … out everywhere** is not offered,
and taking the login away closes their pages here and leaves the rest of
their login alone.

A guest who becomes a member of a tenant, or a super admin, loses the
password they chose as a guest and is signed out: they set a new one with
**Forgot your password?**, or a super admin sets it for them.

When the installation sends no mail, a guest who signs in with a link
cannot get one: **Make a sign-in link** (offered only then) shows a link that signs them in
once, within 15 minutes, for you to pass on, and the list below records
who made it. It is offered only for someone whose only login is this one. Under it,
**What … has done here** lists the invitation, its opening, their
sign-ins and who signed them out. Under Admin, Users a guest has the
badge **Guest**.

### Handling a client's keys

On the **Systems and roles** tab, under **Clients**, you can give a
person the part **Handles its keys** in one of the tenant's clients
([**Clients**](app:/tenants/{tenant}?tenants_tab=clients)). It is the only part given there alone: it is
about a secret, so no part in a system brings it along. With a login,
the person then finds the client on their Home and under **Clients** in
the header, and on its page:

- **Make a key**, named for where it is used. The key is shown once,
  with a copy button; only a hash of it is stored, so nobody can look it
  up later, an admin included.
- **Replace** makes a new key of the same name and keeps the old one
  working for seven more days, so the caller can move over without a
  stop; the old one then offers **End it now**.
- **End it now** and **Remove** stop a key at once, after a second click
  to be sure.
- **Last used** on each key is the minute it last signed a call in.
- **What it has used** shows its plan's calls today against the limit,
  the busiest minute today (against the calls a minute the plan allows)
  and its calls a day over 30 days. **What it may call** adds each API's
  calls in 7 days, when no other API of the client shares its site.
- **Refused in 7 days** counts its refused calls by reason, each with
  the last one's time and address: more calls in a minute or a day than
  its plan allows (with **Ask for a higher limit**), a key that was
  turned off or had ended, a site it may not call, and one of its
  removed keys, so something still sends a key that was taken away. A
  tenant keeps at most 1,000 unknown keys and addresses a day, so on a
  day flooded with made-up keys a removed one may not show.
- Every client is counted, on a plan or not. The counts are kept once a
  minute, so the page is up to two minutes behind; calls a minute are
  kept 31 days, refusals 90.
- **What happened with the keys** lists who made, replaced, ended and
  removed which key, and when, to the minute; a person is named by their
  name, or else by their address. You see the same list in the client's API keys
  window.

They cannot change which APIs the client may call or its plan; **Ask
for more** opens a request to the team. Someone invited with only this
part sees the client and nothing else.

## Seen in mail

Under the list, **Seen in mail, not added yet** lists the addresses that
wrote or were copied on [mail forwarded to Alternera](conversation.md#mail-forwarded-to-alternera)
and that nobody here has: the address, how many mails and the subject of
the last one, and what it looks like (the name the mail gave, or an
automatic sender such as a no-reply address). **Add** makes a person with
that name and address and opens their page; **Ignore** says the address
does not matter, and it is not listed again. A tenant admin adds and
ignores.

## Who can do what

Every member who can read the tenant's systems can read its people.
Adding, changing and deleting people needs the `tenant_admin` role; a
person's part in a system also takes the `developer` role, on the
[system's page](systems.md) and over MCP; a person with a login, a guest
too, also sets their own picture. The same rules hold over [MCP](mcp.md). People, their parts
and their pictures (a photo inside the file) are part of a tenant's
[export and import](import-export.md).

## What people are sent by mail

Each person in People chooses, for each kind of mail, whether it comes
**At once**, **In the morning summary** or **Not by mail**:

- **Something waits for your yes or your answer**: a request names a
  system they decide about and needs their yes, or a request they asked
  for needs more information from them. Whoever asked for a request is
  not asked to say yes to it.
- **A reminder when it has waited three days**: a switch. When it is on,
  what has waited three days or more is mailed once more, as the row above
  goes, and again at most every three days.
- **Someone writes in a conversation you are in**: the conversation of a
  system they decide about or look after, of a request that names one or
  that they asked for, or one they wrote in before while they are a member
  or have a part in the system, an outside contact included. Take their
  part away and they hear no more of it. The copy of what was written down
  in their name follows this row too. When a member wrote down what
  someone else said, the mail names the member first. At most 20 of these
  an hour go at once to one person; the rest wait for the morning summary.
- **An alert opens on a system you decide about** (or look after), and
  **on a system you are told about**.
- **An alert is over**.
- **A request about one of your systems is done**, and one they asked
  for.

Two mails always go at once and cannot be turned off: the sign-in link
they ask for, and the mail that their login was taken away or their part
in a system changed.

A mail sent at once about something a person wrote shows the writer's
photo beside the text, inside the mail itself, when they have one. The
morning summary is text only.

The morning summary is one mail with everything kept for it, grouped as
waiting, alerts, conversations (the first 50 messages) and requests done. It goes at 07:00 on
working days (Monday to Friday), and only when there is something in it.
The installation's operator sets the time zone that 07:00 is in with
`ALTERNERA_MAIL_TIME_ZONE` (UTC when unset).

A person without a login hears about an alert only by mail: with the
alert's mail turned off they are not listed as told. Mail to anyone but
you needs licensing and the installation's mail switched on; without
them nothing is sent or kept for the summary, and an alert's timeline
says so.
