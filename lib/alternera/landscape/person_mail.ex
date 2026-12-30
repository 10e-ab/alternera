defmodule Alternera.Landscape.PersonMail do
  @moduledoc """
  What a person in People is sent by mail, and when: the one place every
  mail to a person about their work goes through (the guest's screen "What
  I am sent by mail", and the admin's "What Sam sees and is sent").

  Each kind of mail goes at once, in the morning summary, or not by mail,
  as the person chose on `Landscape.Person`:

  | kind             | setting               | what it is                                         |
  |------------------|-----------------------|----------------------------------------------------|
  | `:waiting`       | `mail_waiting`        | a request waits for their yes, or for their answer |
  | `:reminder`      | `mail_reminder`       | what has waited three days, at most every 3 days   |
  | `:conversation`  | `mail_conversation`   | someone wrote in a conversation they are in        |
  | `:alert_decided` | `mail_alert_decided`  | an alert opened on a system they decide about or look after |
  | `:alert_told`    | `mail_alert_told`     | an alert opened on a system they are told about    |
  | `:alert_over`    | `mail_alert_over`     | an alert they were told about is over              |
  | `:request_done`  | `mail_request_done`   | a request about one of their systems is done       |

  The reminder is on or off; when on it goes as `mail_waiting` goes, and
  not at all when that is off. Two mails are always sent at once and are
  not here: the sign-in link (`Accounts.GuestLogins`), and the mail that
  the login was taken away or a part in a system changed (`always/3`).

  A mail at once goes now; one for the summary waits as a
  `Landscape.MailItem` until `Workers.MorningMailWorker` sends the summary
  (`send_summaries/0`) at 07:00 on a working day (Monday to Friday) in the installation's mail time zone
  (`config :alternera, :mail_time_zone`, `ALTERNERA_MAIL_TIME_ZONE`, UTC
  when unset), and only when there is something in it.

  Mail to a person other than the administrator is the licensed feature
  `:people_mail`, and needs the installation's mail on with a sender: when
  either is missing nothing is sent or kept, and `tell/4` says why.
  """

  require Ash.Query
  require Logger

  import Swoosh.Email

  alias Alternera.{Email, EndpointConfig, Licensing, SystemActor, SystemSettings}
  alias Alternera.Landscape.{MailItem, Person, Pictures}
  alias Alternera.TenantFeatures

  @kinds %{
    waiting: :mail_waiting,
    conversation: :mail_conversation,
    alert_decided: :mail_alert_decided,
    alert_told: :mail_alert_told,
    alert_over: :mail_alert_over,
    request_done: :mail_request_done
  }

  @reminder_days 3
  # How many messages one morning summary lists.
  @conversations_listed 50

  @type kind ::
          :waiting
          | :reminder
          | :conversation
          | :alert_decided
          | :alert_told
          | :alert_over
          | :request_done
  @type about :: :system | :request | nil
  @type item :: %{
          required(:subject) => String.t(),
          optional(:text) => String.t() | nil,
          optional(:path) => String.t() | nil,
          optional(:about) => about(),
          optional(:reply_to) => String.t() | nil,
          optional(:from_person_id) => String.t() | nil
        }
  @type result ::
          :sent | :queued | :off | {:not_sent, :not_licensed | :mail_off | :no_address | :failed}

  @doc "How many days a request waits before the person is reminded, and between reminders."
  def reminder_days, do: @reminder_days

  @doc """
  When `kind` of mail goes to `person`: `:at_once`, `:summary` or `:off`,
  which it also is while their tenant does not use the feature the mail is
  about (`Alternera.TenantFeatures`): Alerts for the three alert kinds, and
  Requests for the rest but `:conversation`. A conversation is on a system
  or on a request, which `about` says (`:system`, `:request`); with nil, not
  known, it is off only while both features are.
  """
  @spec timing(Person.t(), kind(), about()) :: :at_once | :summary | :off
  def timing(%Person{} = person, kind, about \\ nil) do
    if Enum.all?(features(kind, about), &TenantFeatures.off?(person.tenant_id, &1)),
      do: :off,
      else: chosen(person, kind)
  end

  defp features(kind, _about) when kind in [:alert_decided, :alert_told, :alert_over],
    do: [:alerts]

  defp features(:conversation, :system), do: [:systems]
  defp features(:conversation, nil), do: [:requests, :systems]
  defp features(_kind, _about), do: [:requests]

  defp chosen(person, :reminder) do
    if person.mail_reminder, do: person.mail_waiting, else: :off
  end

  defp chosen(person, kind), do: Map.fetch!(person, Map.fetch!(@kinds, kind))

  @doc """
  Whether mail can go to people at all: `{:ok, settings}`, or
  `{:error, :not_licensed | :mail_off}`. Read once by a caller that tells
  several people, and passed to `tell/4` as `settings:`.
  """
  @spec gate() :: {:ok, map()} | {:error, :not_licensed | :mail_off}
  def gate do
    if Licensing.feature_enabled?(:people_mail) do
      settings = SystemSettings.email()
      if mail_set_up?(settings), do: {:ok, settings}, else: {:error, :mail_off}
    else
      {:error, :not_licensed}
    end
  end

  defp mail_set_up?(settings) do
    SystemSettings.email_enabled?(settings) and
      match?({_name, address} when is_binary(address) and address != "", Email.sender(settings))
  end

  @doc """
  Tells `person` about `item` as they chose for `kind`: sent now
  (`:sent`), kept for the morning summary (`:queued`), or not at all
  (`:off`, or `{:not_sent, reason}` when it could not go; logged).

  `item`: `subject` (one line), `text` (a few lines), `path` (where to see
  it, a path in Alternera), `about` (for a `:conversation`, whether it is on
  a `:system` or a `:request`), `reply_to` (where an answer goes) and
  `from_person_id` (who said it: their photo goes inline in a mail at
  once, never in the summary). Options:
  `settings:` from `gate/0`; `at_once?: false` keeps what would go at once
  for the summary, for a caller with a limit on it.
  """
  @spec tell(Person.t(), kind(), item(), keyword()) :: result()
  def tell(%Person{} = person, kind, item, opts \\ []) do
    case timing(person, kind, item[:about]) do
      :off ->
        :off

      timing ->
        timing = if opts[:at_once?] == false, do: :summary, else: timing
        tell_when(person, kind, item, timing, opts)
    end
  end

  defp tell_when(person, kind, item, timing, opts) do
    with {:ok, settings} <- opts_gate(opts),
         {:ok, address} <- address(person) do
      case timing do
        :at_once -> send_now(person, kind, item, address, settings)
        :summary -> keep(person, kind, item, nil)
      end
    else
      {:error, reason} ->
        Logger.info("Person mail: #{kind} to #{person.id} not sent: #{reason}")
        {:not_sent, reason}
    end
  end

  defp opts_gate(opts) do
    case Keyword.fetch(opts, :settings) do
      {:ok, settings} when is_map(settings) -> {:ok, settings}
      _ -> gate()
    end
  end

  defp address(%Person{email: email}) when is_binary(email) and email != "", do: {:ok, email}
  defp address(_person), do: {:error, :no_address}

  defp send_now(person, kind, item, address, settings) do
    mail =
      person
      |> mail(address, item.subject, body([item], person), item[:reply_to], settings)
      |> with_photo(item, person)

    case Email.deliver(mail, settings) do
      {:ok, _} ->
        # A reminder is kept as sent, so the next one waits three days.
        if kind == :reminder, do: keep(person, kind, item, DateTime.utc_now())
        :sent

      {:error, error} ->
        Logger.error("Person mail: #{kind} to #{person.id} failed: #{inspect(error)}")
        {:not_sent, :failed}
    end
  end

  @doc """
  Keeps `item` for the person's next morning summary, whatever they chose:
  for a sender that has already asked `timing/2` (a copy of what was
  written in their name). Answers `:queued` or `{:not_sent, :failed}`.
  """
  @spec queue(Person.t(), kind(), item()) :: :queued | {:not_sent, :failed}
  def queue(%Person{} = person, kind, item), do: keep(person, kind, item, nil)

  defp keep(person, kind, item, sent_at) do
    attrs = %{
      person_id: person.id,
      kind: kind,
      subject: String.slice(item.subject, 0, 500),
      text: item[:text] && String.slice(item[:text], 0, 4000),
      link: item[:path] && link(item[:path]),
      sent_at: sent_at
    }

    case Ash.create(MailItem, attrs, actor: SystemActor.new(), tenant: person.tenant_id) do
      {:ok, _} when sent_at != nil ->
        :sent

      {:ok, _} ->
        :queued

      {:error, error} ->
        Logger.error("Person mail: keeping #{kind} for #{person.id} failed: #{inspect(error)}")
        {:not_sent, :failed}
    end
  end

  @doc """
  A mail that is always sent at once, whatever the person chose: that their
  login was taken away, or that their part in a system changed. Sent only
  when mail can go (`gate/0`); answers as `tell/4` does.
  """
  @spec always(Person.t(), item(), keyword()) :: result()
  def always(%Person{} = person, item, opts \\ []) do
    with {:ok, settings} <- opts_gate(opts),
         {:ok, address} <- address(person) do
      send_now(person, :always, item, address, settings)
    else
      {:error, reason} ->
        Logger.info("Person mail: always-sent mail to #{person.id} not sent: #{reason}")
        {:not_sent, reason}
    end
  end

  @doc """
  `always/3` in a task, so the caller never waits on SMTP (`config
  :alternera, Alternera.Landscape.PersonMail, async: false` sends inline,
  for tests). Only for someone with a login: the others have nothing that
  changed for them to see.
  """
  def always_later(%Person{user_id: nil}, _item), do: :ok

  def always_later(%Person{} = person, item) do
    work = fn -> always(person, item) end

    if Application.get_env(:alternera, __MODULE__, [])[:async] == false,
      do: work.(),
      else: Task.start(work)

    :ok
  end

  @doc "The always-sent mail that `person`'s part in `system` is now `part` (nil: none)."
  def part_changed(person, system, part) do
    always_later(person, %{
      subject: "Your part in #{system.name} changed",
      text: part_words(part, system.name) <> " What you see in Alternera changed with it.",
      path: "/guest"
    })
  end

  defp part_words(:decides, name), do: "You now decide about #{name}."
  defp part_words(:looks_after, name), do: "You now look after #{name}."
  defp part_words(:is_told, name), do: "You are now told about #{name}."
  defp part_words(:outside_contact, name), do: "You are now an outside contact for #{name}."
  defp part_words(nil, name), do: "You no longer have a part in #{name}."

  # ── the mail ─────────────────────────────────────────────────────────

  defp mail(person, address, subject, body, reply_to, settings) do
    new()
    |> from(Email.sender(settings))
    |> to({person.name, address})
    |> subject(one_line(subject))
    |> text_body(body)
    |> then(&if(reply_to, do: reply_to(&1, reply_to), else: &1))
  end

  # A subject may hold a name someone typed: one line, whatever is in it.
  defp one_line(text), do: String.replace(text, ~r/[\p{Cc}\s]+/u, " ")

  # A mail at once about what someone said carries their photo inline,
  # beside the same text as HTML; the plain text stays for every reader.
  # The morning summary stays text.
  defp with_photo(mail, %{from_person_id: id} = item, person) when is_binary(id) do
    case Pictures.image(:people, id) do
      {:ok, %{content_type: type, data: data}} when type in ["image/png", "image/jpeg"] ->
        extension = if type == "image/png", do: "png", else: "jpg"

        mail
        |> html_body(html(item, person))
        |> attachment(
          Swoosh.Attachment.new({:data, data},
            filename: "photo.#{extension}",
            content_type: type,
            type: :inline,
            cid: "photo"
          )
        )

      _none ->
        mail
    end
  end

  defp with_photo(mail, _item, _person), do: mail

  defp html(item, person) do
    escape = &(&1 |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string())
    link = see_it(person, item[:path] && link(item[:path]))

    paragraphs =
      [item[:text], link, footer(person)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.map_join(fn text ->
        "<p style=\"margin:0 0 12px\">" <>
          (text |> escape.() |> linked() |> String.replace("\n", "<br>")) <> "</p>"
      end)

    """
    <div style="font-family:sans-serif;font-size:14px;line-height:1.5;color:#111827">
    <table role="presentation" cellpadding="0" cellspacing="0" style="margin:0 0 12px"><tr>
    <td style="padding-right:10px"><img src="cid:photo" width="40" height="40" alt="" style="border-radius:50%;display:block"></td>
    <td><b>#{escape.(item.subject)}</b></td>
    </tr></table>
    #{paragraphs}
    </div>
    """
  end

  # The addresses in escaped text as links, as a mail program does with the
  # text body: the link to the item and the mail settings among them. An
  # escaped `&` stays inside an address (`&amp;` is right in `href`), any
  # other entity (`&quot;`, `&lt;`) ends it.
  @address ~r/https?:\/\/(?:[^\s<&]|&amp;)+/

  defp linked(escaped),
    do: Regex.replace(@address, escaped, &~s(<a href="#{&1}" style="color:#2563eb">#{&1}</a>))

  defp body(items, person) do
    lines =
      Enum.map(items, fn item ->
        [item.subject, item[:text], see_it(person, item[:path] && link(item[:path]))]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("\n")
      end)

    Enum.join(lines ++ [footer(person)], "\n\n")
  end

  # Only someone who can sign in has anywhere to see it.
  defp see_it(%Person{user_id: nil}, _link), do: nil
  defp see_it(_person, nil), do: nil
  defp see_it(_person, link), do: "See it in Alternera: " <> link

  defp footer(%Person{user_id: nil}),
    do: "You get this mail because of your part in it. Ask whoever added you to send you less."

  defp footer(_person),
    do: "Change what you are sent by mail: " <> link("/guest/mail")

  @doc "A full address in Alternera for `path`."
  def link("http" <> _ = url), do: url
  def link(path), do: EndpointConfig.url() <> path

  # ── the morning ──────────────────────────────────────────────────────

  @doc "Whether `now` is in the hour the morning's mail goes, on a working day."
  def morning?(now) do
    case DateTime.shift_zone(now, time_zone()) do
      {:ok, local} ->
        local.hour == 7 and Date.day_of_week(local) in 1..5

      {:error, error} ->
        Logger.error(
          "Person mail: the mail time zone #{time_zone()} is not usable: #{inspect(error)}"
        )

        false
    end
  end

  @doc "The time zone the morning summary keeps (`config :alternera, :mail_time_zone`)."
  def time_zone, do: Application.get_env(:alternera, :mail_time_zone) || "Etc/UTC"

  @doc """
  Sends each person who has something kept for the summary one mail with
  all of it, and marks it sent. What the person has since turned off is
  dropped; a summary that cannot go stays for the next morning. Answers how
  many summaries went.
  """
  def send_summaries do
    with {:ok, items} <- unsent(),
         {:ok, settings} <- summary_gate(items) do
      items
      |> Enum.group_by(&{&1.tenant_id, &1.person_id})
      |> Enum.count(fn {{tenant_id, person_id}, items} ->
        summary(tenant_id, person_id, items, settings) == :sent
      end)
    else
      _ -> 0
    end
  end

  defp summary_gate([]), do: {:error, :nothing}

  defp summary_gate(_items) do
    case gate() do
      {:ok, settings} ->
        {:ok, settings}

      {:error, reason} ->
        Logger.warning("Person mail: no morning summaries sent: #{reason}")
        {:error, reason}
    end
  end

  defp unsent do
    MailItem
    |> Ash.Query.filter(is_nil(sent_at))
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: SystemActor.new())
    |> case do
      {:ok, items} ->
        {:ok, items}

      {:error, error} ->
        Logger.error("Person mail: reading the summary items failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp summary(tenant_id, person_id, items, settings) do
    case Ash.get(Person, person_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, person} ->
        {wanted, dropped} = Enum.split_with(items, &(timing(person, &1.kind, about(&1)) != :off))
        mark_sent(dropped)
        summary_to(person, wanted, settings)

      {:error, error} ->
        Logger.error(
          "Person mail: reading person #{person_id} for a summary failed: #{inspect(error)}"
        )

        :error
    end
  end

  # What a kept conversation is on, by the page its mail names. A copy of
  # what was written in someone's name names none.
  defp about(%{kind: :conversation, link: link}) when is_binary(link),
    do: if(String.contains?(link, "/guest/systems/"), do: :system, else: :request)

  defp about(_item), do: nil

  defp summary_to(_person, [], _settings), do: :none

  defp summary_to(person, items, settings) do
    with {:ok, address} <- address(person),
         mail =
           mail(
             person,
             address,
             summary_subject(items),
             summary_body(items, person),
             nil,
             settings
           ),
         {:ok, _} <- Email.deliver(mail, settings) do
      mark_sent(items)
      :sent
    else
      {:error, :no_address} ->
        Logger.warning("Person mail: #{person.id} has no mail address; their summary is dropped")
        mark_sent(items)
        :none

      {:error, error} ->
        Logger.error("Person mail: the summary to #{person.id} failed: #{inspect(error)}")
        :error
    end
  end

  defp summary_subject([_]), do: "Your morning summary: 1 thing"
  defp summary_subject(items), do: "Your morning summary: #{length(items)} things"

  @groups [
    {"Waiting for you", [:waiting, :reminder]},
    {"Alerts", [:alert_decided, :alert_told, :alert_over]},
    {"Conversations", [:conversation]},
    {"Requests done", [:request_done]}
  ]

  defp summary_body(items, person) do
    groups =
      for {title, kinds} <- @groups,
          in_group = Enum.filter(items, &(&1.kind in kinds)),
          in_group != [] do
        title <> "\n\n" <> group_lines(in_group, person)
      end

    Enum.join(groups ++ [footer(person)], "\n\n")
  end

  # What waits, alerts and requests done are all listed; a conversation can
  # be of any length, so its first ones are, and how many more there are.
  # A copy of what was written in the person's name links nowhere they could
  # read it instead, so it is always listed.
  defp group_lines(items, person) do
    {listed, more} = listed(items)

    lines =
      Enum.map(listed, fn item ->
        [item.subject, item.text, see_it(person, item.link)]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join("\n")
      end)

    more = if more == [], do: [], else: ["And #{length(more)} more."]
    Enum.join(lines ++ more, "\n\n")
  end

  defp listed([%{kind: :conversation} | _] = items) do
    {messages, copies} = Enum.split_with(items, & &1.link)
    {listed, more} = Enum.split(messages, @conversations_listed)
    {copies ++ listed, more}
  end

  defp listed(items), do: {items, []}

  defp mark_sent([]), do: :ok

  defp mark_sent(items) do
    Enum.each(items, fn item ->
      case Ash.update(item, %{}, action: :sent, actor: SystemActor.new()) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error("Person mail: marking #{item.id} sent failed: #{inspect(error)}")
      end
    end)
  end

  # ── reminders ────────────────────────────────────────────────────────

  @doc """
  Reminds `person` of `requests`, which have waited for them since before
  `before` (`Intakes.Mail.send_reminders/1`), unless the reminder is off or
  they were reminded since then. Answers as `tell/4` does.
  """
  def remind(person, requests, before) do
    if timing(person, :reminder) != :off and not reminded_since?(person, before) do
      tell(person, :reminder, reminder_item(requests))
    else
      :off
    end
  end

  defp reminded_since?(person, before) do
    MailItem
    |> Ash.Query.filter(person_id == ^person.id and kind == :reminder and inserted_at > ^before)
    |> Ash.exists?(actor: SystemActor.new(), tenant: person.tenant_id)
  end

  defp reminder_item([request]) do
    %{
      subject: "Still waiting for you: #{request.title}",
      text: "It has waited #{@reminder_days} days or more.",
      path: "/guest/requests/#{request.id}"
    }
  end

  defp reminder_item(requests) do
    %{
      subject: "#{length(requests)} requests still wait for you",
      text: Enum.map_join(requests, "\n", &("- " <> &1.title)),
      path: "/guest"
    }
  end
end
