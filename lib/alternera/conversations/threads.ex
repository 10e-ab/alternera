defmodule Alternera.Conversations.Threads do
  @moduledoc """
  The operations on messages and documents that the pages, the MCP tools
  and the import share, run as the acting user under the resources'
  policies.

  A subject is `{:intake, id}`, `{:system, id}` or `{:person, id}`. What a
  subject shows:

    * a request: its own;
    * a system: its own, and those of every request that names it
      (`Intake.system_ids`), each marked with its request;
    * a person: those on them, and the messages they said
      (`author_person_id`).

  Messages are oldest first, as a conversation reads; documents newest
  first.
  """

  require Ash.Query
  require Logger

  alias Alternera.Conversations.Document
  alias Alternera.Conversations.Message
  alias Alternera.Email
  alias Alternera.Intakes.Markdown
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Versions
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Person
  alias Alternera.Landscape.PersonMail
  alias Alternera.Landscape.Systems
  alias Alternera.MailAddresses
  alias Alternera.Repo
  alias Alternera.SystemSettings

  @type subject :: {:intake | :system | :person, String.t()}
  @type not_sent ::
          :no_person
          | :no_address
          | :mail_off
          | :no_member
          | :may_not_copy
          | :member_limit
          | :person_limit
          | :turned_off
          | :failed
  @type copy :: :sent | :queued | :none | {:not_sent, not_sent()}

  @subject_field %{intake: :intake_id, system: :system_id, person: :person_id}
  # How many copies one member may have mailed in an hour: a copy comes
  # from the installation's own sender, so it is not a way to mail anyone
  # anything at will.
  @copies_per_hour 20
  # How many copies one person may be mailed in an hour, from every member
  # together: they never asked for them.
  @copies_per_person_hour 5
  @list_limit 500

  # ---- Reading --------------------------------------------------------------

  @doc """
  The messages a subject shows, oldest first, each with `:on`, the request
  it came from when that is not the subject itself (`%{id, title}` or nil),
  and `task` loaded with its request: the task a comment is on, or nil.
  """
  @spec messages(String.t(), term(), subject()) :: {:ok, [map()]} | {:error, term()}
  def messages(tenant_id, actor, subject) do
    with {:ok, requests} <- requests_of(tenant_id, actor, subject),
         {:ok, messages} <-
           read(
             Message,
             tenant_id,
             actor,
             # The author's person, for their picture (`<.alternera_avatar>`),
             # and the task a comment is on, for its pill.
             subject
             |> then(&filter(Message, &1, Map.keys(requests)))
             |> Ash.Query.load([:author_person, task: :intake])
           ) do
      messages =
        messages
        |> Enum.sort_by(& &1.said_at, DateTime)
        |> Enum.map(&Map.put(&1, :on, on(&1, subject, requests)))

      {:ok, messages}
    end
  end

  @doc """
  A person's messages narrowed: `"said"`, what they said; `"about"`, what
  is written about them. Any other subject or choice keeps them all.
  """
  @spec only([map()], subject(), String.t() | nil) :: [map()]
  def only(messages, {:person, id}, "said"),
    do: Enum.filter(messages, &(&1.author_person_id == id))

  def only(messages, {:person, id}, "about"), do: Enum.filter(messages, &(&1.person_id == id))
  def only(messages, _subject, _which), do: messages

  @doc """
  What a copy of a message on a subject says it is about and where its
  answers go (`record_said/5`'s options): a request's title and address,
  a system's name and address, nothing for a person.
  """
  @spec copy_context(String.t(), term(), subject()) :: keyword()
  def copy_context(tenant_id, actor, {:intake, id}) do
    case Submissions.get(tenant_id, actor, id) do
      {:ok, %{} = intake} ->
        [
          about: "the request #{intake.title}",
          reply_to: MailAddresses.for_request(tenant_id, intake)
        ]

      other ->
        Logger.warning("Conversations: no copy context for request #{id}: #{inspect(other)}")
        []
    end
  end

  def copy_context(tenant_id, actor, {:system, id}) do
    case Systems.get(tenant_id, actor, id) do
      {:ok, %{} = system} ->
        [about: "the #{system.name}", reply_to: MailAddresses.for_system(tenant_id, system)]

      other ->
        Logger.warning("Conversations: no copy context for system #{id}: #{inspect(other)}")
        []
    end
  end

  def copy_context(_tenant_id, _actor, _subject), do: []

  @doc "The documents a subject shows, newest first, each with `:on` as in `messages/3`."
  @spec documents(String.t(), term(), subject()) :: {:ok, [map()]} | {:error, term()}
  def documents(tenant_id, actor, subject) do
    with {:ok, requests} <- requests_of(tenant_id, actor, subject),
         {:ok, documents} <-
           read(Document, tenant_id, actor, filter(Document, subject, Map.keys(requests))) do
      documents =
        documents
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
        |> Enum.map(&Map.put(&1, :on, on(&1, subject, requests)))

      {:ok, documents}
    end
  end

  @doc "How many messages and documents a subject shows: `%{messages: n, documents: n}`."
  @spec counts(String.t(), term(), subject()) :: %{
          messages: non_neg_integer(),
          documents: non_neg_integer()
        }
  def counts(tenant_id, actor, subject) do
    with {:ok, requests} <- requests_of(tenant_id, actor, subject),
         {:ok, messages} <-
           count(Message, tenant_id, actor, filter(Message, subject, Map.keys(requests))),
         {:ok, documents} <-
           count(Document, tenant_id, actor, filter(Document, subject, Map.keys(requests))) do
      %{messages: messages, documents: documents}
    else
      {:error, error} ->
        Logger.error("Conversations: failed to count for #{inspect(subject)}: #{inspect(error)}")
        %{messages: 0, documents: 0}
    end
  end

  @doc "One message, or `{:ok, nil}`."
  def get_message(tenant_id, actor, id) do
    Message
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "One document, without its bytes, or `{:ok, nil}`."
  def get_document(tenant_id, actor, id) do
    Document
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc "One uploaded document with its bytes, or `{:ok, nil}`."
  def get_document_data(tenant_id, actor, id) do
    Document
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:data])
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  @doc """
  A page's or a generated document's Markdown: a page's body, or for a
  generated one what it is drawn from as it is now (a request's brief).
  """
  @spec text(map(), term()) :: {:ok, String.t()} | {:error, term()}
  def text(%{kind: :page, body: body}, _actor), do: {:ok, body || ""}

  def text(
        %{kind: :generated, generated_from: "brief", intake_id: id, tenant_id: tenant_id},
        actor
      )
      when is_binary(id) do
    case Submissions.get(tenant_id, actor, id) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, intake} -> {:ok, Markdown.render(intake, links: Submissions.resolve_links(intake))}
      {:error, error} -> {:error, error}
    end
  end

  def text(_document, _actor), do: {:error, :not_text}

  defp requests_of(tenant_id, actor, {:system, id}) do
    case Submissions.for_system(tenant_id, actor, id) do
      {:ok, intakes} -> {:ok, Map.new(intakes, &{&1.id, %{id: &1.id, title: &1.title}})}
      {:error, error} -> {:error, error}
    end
  end

  defp requests_of(tenant_id, actor, {:person, id}) do
    # Messages a person said on requests are marked with the request.
    query =
      Message
      |> Ash.Query.filter(author_person_id == ^id and not is_nil(intake_id))
      |> Ash.Query.load(:intake)

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, messages} ->
        {:ok,
         messages
         |> Enum.filter(& &1.intake)
         |> Map.new(&{&1.intake.id, %{id: &1.intake.id, title: &1.intake.title}})}

      {:error, error} ->
        {:error, error}
    end
  end

  defp requests_of(_tenant_id, _actor, {:intake, _id}), do: {:ok, %{}}

  defp filter(resource, {:intake, id}, _requests),
    do: Ash.Query.filter(resource, intake_id == ^id)

  defp filter(resource, {:system, id}, requests),
    do: Ash.Query.filter(resource, system_id == ^id or intake_id in ^requests)

  defp filter(Message, {:person, id}, _requests),
    do: Ash.Query.filter(Message, person_id == ^id or author_person_id == ^id)

  defp filter(Document, {:person, id}, _requests),
    do: Ash.Query.filter(Document, person_id == ^id)

  defp read(_resource, tenant_id, actor, query) do
    query
    |> Ash.Query.limit(@list_limit)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp count(_resource, tenant_id, actor, query),
    do: Ash.count(query, actor: actor, tenant: tenant_id)

  defp on(%{intake_id: id}, {:intake, id}, _requests), do: nil
  defp on(%{intake_id: nil}, _subject, _requests), do: nil
  defp on(%{intake_id: id}, _subject, requests), do: Map.get(requests, id)

  # ---- Messages -------------------------------------------------------------

  @doc """
  Adds a message to a subject. `attrs`: `kind` (note, question, mail, chat,
  call, meeting), `body`, and for what someone else said `author_name`,
  `author_person_id`, `said_at`, and for a mail `subject`, `forwarded_by`;
  for a comment on a task `task_id` and `reply_to_id`. `opts[:mail]` adds
  to the mail that tells the conversation's people (`Mail.written/2`).
  """
  @spec add_message(String.t(), term(), subject(), map(), keyword()) ::
          {:ok, Message.t()} | {:error, term()}
  def add_message(tenant_id, actor, {kind, id}, attrs, opts \\ []) do
    attrs = Map.put(attrs, Map.fetch!(@subject_field, kind), id)

    Ash.create(Message, attrs,
      action: :add,
      actor: actor,
      tenant: tenant_id,
      context: %{mail: Keyword.get(opts, :mail, %{})}
    )
  end

  @doc """
  Writes down what someone else said: on a call, in a meeting, in a chat or
  by mail (`attrs.how`). `attrs.name` is who said it: the person in People
  of that name (case aside), else a new person in People when the actor may
  add one (a tenant admin), else the name as typed. The message is said by
  them and recorded by the actor (`Changes.DefaultAuthor`).

  With `attrs.copy` true, the person has a mail address and mail is on, a
  copy goes to them so they can correct what was written in their name:
  `opts[:about]` names what it is about ("the request Stock levels"), and
  `opts[:reply_to]` is the address answers go to (the subject's inbound
  address, which puts an answer in the same conversation), else the
  actor's own. A mail that is never copied (`how: :mail`) is the person's
  own word already.

  The copy follows what the person chose for mail about conversations
  (`Landscape.PersonMail`): at once, kept for their morning summary
  (`:queued`), or not by mail (`{:not_sent, :turned_off}`).

  Answers `{:ok, message, copy}`, `copy` `:sent`, `:queued`,
  `{:not_sent, reason}` (asked for, but it could not go: logged) or
  `:none`. The reason is `:no_person` (the name is not one person in
  People), `:no_address`, `:mail_off`, `:no_member` (no member to count it
  for), `:may_not_copy` (a log viewer), `:turned_off`, `:member_limit`,
  `:person_limit` or `:failed`.
  """
  @spec record_said(String.t(), term(), subject(), map(), keyword()) ::
          {:ok, Message.t(), copy()} | {:error, term()}
  def record_said(tenant_id, actor, subject, attrs, opts \\ []) do
    name = attrs |> Map.get(:name, "") |> to_string() |> String.trim()

    # Refused before anyone is added to People for it.
    if String.trim(to_string(attrs[:body] || "")) == "" do
      {:error, "Write what was said"}
    else
      person = person_named(tenant_id, actor, name)

      # An id names someone in People; one that names nobody is refused
      # rather than kept as the author's name.
      if person == nil and match?({:ok, _}, person_id(name)),
        do: {:error, "No one in People has the id #{name}"},
        else: write_down(tenant_id, actor, subject, attrs, person, opts)
    end
  end

  defp write_down(tenant_id, actor, subject, attrs, person, opts) do
    name = attrs |> Map.get(:name, "") |> to_string() |> String.trim()

    message_attrs =
      %{
        kind: attrs.how,
        body: attrs[:body],
        subject: attrs[:subject],
        said_at: attrs[:said_at],
        author_name: (person && person.name) || blank(name),
        author_person_id: person && person.id
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    with {:ok, message} <- add_message(tenant_id, actor, subject, message_attrs) do
      # A copy goes only to the person the message is theirs: never for an
      # assistant's own word, nor for a name with no one in People.
      # A copy asked for that has no one to go to is not sent, with the
      # reason, so the caller can say why.
      cond do
        attrs[:copy] != true or attrs.how == :mail ->
          {:ok, message, :none}

        person == nil ->
          Logger.warning(
            "Conversations: no copy of message #{message.id}: #{inspect(message.author_name)} is not in People"
          )

          {:ok, message, {:not_sent, :no_person}}

        message.author_person_id == person.id ->
          {copy, message} = send_copy(message, person, actor, opts)
          {:ok, message, copy}

        true ->
          {:ok, message, :none}
      end
    end
  end

  defp blank(""), do: nil
  defp blank(name), do: name

  defp person_named(_tenant_id, _actor, ""), do: nil

  # A person's id or a mail address names someone already in People, and
  # is never added as a name; anything else is matched case aside, and
  # added when the actor may.
  defp person_named(tenant_id, actor, name) do
    case person_id(name) do
      {:ok, id} -> person_by(tenant_id, actor, :id, id)
      :error -> person_named_by_text(tenant_id, actor, name)
    end
  end

  # Only a 36-character text is an id: `Ecto.UUID.cast/1` also takes a
  # 16-character name as a raw id.
  defp person_id(name) when byte_size(name) == 36, do: Ecto.UUID.cast(name)
  defp person_id(_name), do: :error

  defp person_named_by_text(tenant_id, actor, name) do
    # An address, or a name that holds an @ (a team called "ops@home").
    if String.contains?(name, "@") do
      person_by(tenant_id, actor, :email, name) || person_by(tenant_id, actor, :name, name)
    else
      person_by(tenant_id, actor, :name, name) || add_person(tenant_id, actor, name)
    end
    |> case do
      # Two people share the name or the address: the message keeps the
      # name as typed, linked to neither, so no copy goes to the wrong one.
      :ambiguous -> nil
      person -> person
    end
  end

  defp person_by(tenant_id, actor, field, value) do
    wanted = String.downcase(value)

    query =
      case field do
        :id -> Ash.Query.filter(Person, id == ^value)
        :email -> Ash.Query.filter(Person, fragment("lower(?)", email) == ^wanted)
        :name -> Ash.Query.filter(Person, fragment("lower(?)", name) == ^wanted)
      end

    case query |> Ash.Query.limit(2) |> Ash.read(actor: actor, tenant: tenant_id) do
      {:ok, [person]} ->
        person

      {:ok, []} ->
        nil

      {:ok, _two} ->
        Logger.warning(
          "Conversations: more than one person in #{tenant_id} matches #{inspect(value)}; linked to neither"
        )

        :ambiguous

      {:error, error} ->
        Logger.error(
          "Conversations: finding #{inspect(value)} in the people of #{tenant_id} failed: #{inspect(error)}"
        )

        nil
    end
  end

  # Only a tenant admin adds people; for anyone else the name stays as
  # typed, with no person behind it.
  defp add_person(tenant_id, actor, name) do
    if People.can_create?(tenant_id, actor) do
      case People.create(tenant_id, actor, %{name: name}) do
        {:ok, person} ->
          person

        {:error, error} ->
          # An add at the same moment may have made them first (the name is
          # unique in the tenant): take that one.
          Logger.warning(
            "Conversations: adding #{inspect(name)} to People failed: #{inspect(error)}"
          )

          case person_by(tenant_id, actor, :name, name) do
            %{} = person ->
              person

            _none ->
              Logger.error("Conversations: #{inspect(name)} is not in People after a failed add")
              nil
          end
      end
    end
  end

  defp send_copy(message, person, actor, opts) do
    settings = SystemSettings.email()
    address = person && person.email

    cond do
      not (is_binary(address) and address != "") ->
        Logger.warning(
          "Conversations: no copy of message #{message.id}: #{message.author_name} has no mail address"
        )

        {{:not_sent, :no_address}, message}

      not SystemSettings.email_enabled?(settings) ->
        Logger.warning("Conversations: no copy of message #{message.id}: mail is off")
        {{:not_sent, :mail_off}, message}

      is_nil(message.author_user_id) ->
        # The limit is per member: a message nobody can be counted for
        # sends no copy.
        Logger.warning(
          "Conversations: no copy of message #{message.id}: no member to count it for"
        )

        {{:not_sent, :no_member}, message}

      not may_copy?(message.tenant_id, actor) ->
        Logger.warning(
          "Conversations: no copy of message #{message.id}: #{Submissions.user_name(actor)} may not send copies"
        )

        {{:not_sent, :may_not_copy}, message}

      PersonMail.timing(person, :conversation, about(message)) == :off ->
        Logger.info(
          "Conversations: no copy of message #{message.id}: #{person.name} takes no mail about conversations"
        )

        {{:not_sent, :turned_off}, message}

      PersonMail.timing(person, :conversation, about(message)) == :summary ->
        {queue_copy(message, person, opts), message}

      true ->
        claim_and_send(message, person, actor, address, settings, opts)
    end
  end

  defp about(%{system_id: id}) when is_binary(id), do: :system
  defp about(%{intake_id: id}) when is_binary(id), do: :request
  defp about(_message), do: nil

  defp queue_copy(message, person, opts) do
    about = if opts[:about], do: " about #{opts[:about]}", else: ""

    PersonMail.queue(person, :conversation, %{
      subject: "What #{message.recorded_by || "someone"} wrote down in your name#{about}",
      text: message.body,
      path: nil
    })
  end

  # The copy is claimed (`copy_sent_to` set) before the copies are counted,
  # so adds running at once each see the others' claims and together never
  # pass the limit; a claim over the limit, or a mail that does not go, is
  # taken back.
  defp claim_and_send(message, person, actor, address, settings, opts) do
    with {:ok, claimed} <- set_copy(message, address),
         :ok <- within_limit(claimed),
         :ok <- within_recipient_limit(claimed),
         {:ok, _} <-
           Email.deliver(copy_mail(claimed, person, actor, address, settings, opts), settings) do
      {:sent, claimed}
    else
      {:error, :over_limit} ->
        Logger.warning(
          "Conversations: no copy of message #{message.id}: #{Submissions.user_name(actor)} sent #{@copies_per_hour} copies in the last hour"
        )

        {{:not_sent, :member_limit}, unclaim(message)}

      {:error, :recipient_over_limit} ->
        Logger.warning(
          "Conversations: no copy of message #{message.id}: #{address} was sent #{@copies_per_person_hour} copies in the last hour"
        )

        {{:not_sent, :person_limit}, unclaim(message)}

      {:error, error} ->
        Logger.error(
          "Conversations: the copy of message #{message.id} to #{address} failed: #{inspect(error)}"
        )

        {{:not_sent, :failed}, unclaim(message)}
    end
  end

  # `:copy_sent` is forbidden to every actor (a member could otherwise
  # clear their own claims and so the limit); only this module sets it.
  defp set_copy(message, address),
    do:
      Ash.update(
        message,
        %{copy_sent_to: address, copy_sent_at: address && DateTime.utc_now()},
        action: :copy_sent,
        authorize?: false,
        tenant: message.tenant_id
      )

  # A claim that cannot be taken back stays: it counts against the
  # member's and the person's limits until its hour is over, though no
  # mail went. That errs toward fewer copies, never more.
  defp unclaim(message) do
    case set_copy(message, nil) do
      {:ok, message} ->
        message

      {:error, error} ->
        Logger.error(
          "Conversations: taking back the copy claim of message #{message.id} failed: #{inspect(error)}"
        )

        message
    end
  end

  # Within the limit: the recorder's claimed copies in the last hour, this
  # one included, are at most `@copies_per_hour`. A count that fails is
  # over the limit.
  defp within_limit(%{author_user_id: user_id}) do
    since = DateTime.add(DateTime.utc_now(), -3600, :second)

    # Counted across every tenant: the limit guards the installation's one
    # sender, which a member of several tenants shares between them.
    # (Imported here, not for the module: Swoosh.Email's `from/2` is
    # imported in `copy_mail/6`.)
    import Ecto.Query, only: [from: 2]

    query =
      from m in "conversation_messages",
        where:
          m.author_user_id == type(^user_id, :binary_id) and not is_nil(m.copy_sent_to) and
            m.copy_sent_at > ^since,
        select: count()

    case count_copies(query) do
      {:ok, count} when count <= @copies_per_hour ->
        :ok

      {:ok, _count} ->
        {:error, :over_limit}

      {:error, error} ->
        Logger.error("Conversations: counting the copies of #{user_id} failed: #{inspect(error)}")
        {:error, :over_limit}
    end
  end

  # Within the person's limit: the copies to this address in the last hour,
  # from anyone in any tenant and this one included, are at most
  # `@copies_per_person_hour`. A count that fails is over the limit.
  defp within_recipient_limit(%{copy_sent_to: address}) do
    since = DateTime.add(DateTime.utc_now(), -3600, :second)
    import Ecto.Query, only: [from: 2]

    query =
      from m in "conversation_messages",
        where:
          not is_nil(m.copy_sent_to) and
            fragment("lower(?)", m.copy_sent_to) == fragment("lower(?)", ^address) and
            m.copy_sent_at > ^since,
        select: count()

    case count_copies(query) do
      {:ok, count} when count <= @copies_per_person_hour ->
        :ok

      {:ok, _count} ->
        {:error, :recipient_over_limit}

      {:error, error} ->
        Logger.error("Conversations: counting the copies to #{address} failed: #{inspect(error)}")
        {:error, :recipient_over_limit}
    end
  end

  @doc "The hourly copy limits: per member, and per person from everyone."
  @spec copy_limits() :: %{member: pos_integer(), person: pos_integer()}
  def copy_limits, do: %{member: @copies_per_hour, person: @copies_per_person_hour}

  @doc """
  Whether the actor may mail a person a copy in the tenant (`Message`'s
  `:may_copy` policy: a tenant admin or developer, a key held to its role).
  """
  @spec may_copy?(String.t(), term()) :: boolean()
  def may_copy?(tenant_id, actor) do
    Message
    |> Ash.ActionInput.for_action(:may_copy, %{}, actor: actor, tenant: tenant_id)
    |> Ash.can?(actor, maybe_is: false)
  end

  # A count that fails is reported, so the limit fails closed.
  defp count_copies(query) do
    {:ok, Repo.one(query)}
  rescue
    error -> {:error, error}
  end

  @doc false
  def copy_mail(message, person, actor, address, settings, opts) do
    import Swoosh.Email

    {sender_name, sender_address} = Email.sender(settings)
    recorder = message.recorded_by || Submissions.user_name(actor)

    reply_to =
      opts[:reply_to] ||
        (is_map(actor) && actor |> Map.get(:email) |> then(&(&1 && to_string(&1))))

    about = if opts[:about], do: ", about #{opts[:about]}", else: ""
    how = how_words(message.kind)
    said_at = local(message.said_at, actor)
    day = Calendar.strftime(said_at, "%-d %b")
    # With the zone, since the person may read it in another one.
    at = Calendar.strftime(said_at, "%H:%M %Z")

    answer =
      if opts[:reply_to],
        do:
          "If this is not what you meant, answer this mail and say what is right. Your answer goes to the same conversation, in your name.",
        else:
          "If this is not what you meant, answer this mail and say what is right. Your answer goes to #{recorder}."

    intro = "#{recorder} wrote down what you said #{how} on #{day} at #{at}#{about}:"

    fine =
      "You get this mail because #{recorder} chose to send you a copy. Nothing is needed from you if it is right."

    hello = "Hello #{first_name(person.name)},"

    mail =
      new()
      |> from({"#{sender_name}, for #{display_name(recorder)}", sender_address})
      |> to({person.name, address})
      |> subject("What you said #{how} on #{day}")
      |> text_body("""
      #{hello}

      #{intro}

      #{quote_lines(message.body)}

      #{answer}

      #{fine}
      """)
      |> html_body(
        "<p>#{esc(hello)}</p><p>#{esc(intro)}</p>" <>
          "<blockquote style=\"border-left:3px solid #d1d5db;margin:0;padding-left:12px\">#{esc(message.body) |> String.replace(["\r\n", "\n"], "<br>")}</blockquote>" <>
          "<p>#{esc(answer)}</p><p style=\"color:#6b7280;font-size:13px\">#{esc(fine)}</p>"
      )

    if is_binary(reply_to) and reply_to != "", do: reply_to(mail, reply_to), else: mail
  end

  # When it was said, in the recorder's own zone (their user settings).
  defp local(at, %{timezone: zone}) when is_binary(zone) and zone != "" do
    case DateTime.shift_zone(at, zone) do
      {:ok, local} ->
        local

      {:error, error} ->
        Logger.warning("Conversations: time zone #{inspect(zone)} not usable: #{inspect(error)}")
        at
    end
  end

  defp local(at, _actor), do: at

  # A name as it goes into the From header: one line, at most 60
  # characters.
  defp display_name(name) do
    name = name |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(name) > 60, do: String.slice(name, 0, 59) <> "…", else: name
  end

  defp how_words(:call), do: "on a call"
  defp how_words(:meeting), do: "in a meeting"
  defp how_words(:chat), do: "in a chat"
  defp how_words(_kind), do: "to us"

  defp first_name(name), do: name |> String.split() |> List.first() || name

  defp quote_lines(text),
    do: text |> String.split(["\r\n", "\n"]) |> Enum.map_join("\n", &("> " <> &1))

  defp esc(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  @doc """
  Keeps the text a request was started from as its first message (kind
  `:pasted`, said by the requester when it was started). Does nothing for a
  request without one.
  """
  @spec record_source(map(), term()) :: {:ok, Message.t() | nil} | {:error, term()}
  def record_source(%{source_text: text} = intake, actor) when is_binary(text) and text != "" do
    add_message(intake.tenant_id, actor, {:intake, intake.id}, %{
      kind: :pasted,
      body: text,
      said_at: intake.inserted_at
    })
  end

  def record_source(_intake, _actor), do: {:ok, nil}

  @doc "Deletes a message: its author's own, or any for a tenant admin."
  def delete_message(message, actor),
    do: Ash.destroy(message, actor: actor, tenant: message.tenant_id)

  @doc """
  Attaches suggested answers to a message on a request: each
  `%{answer, value, reason}`, `answer` a key of the request's questions.
  An answer key the request does not ask is refused.
  """
  @spec suggest(Message.t(), term(), [map()]) :: {:ok, Message.t()} | {:error, term()}
  def suggest(%Message{intake_id: intake_id} = message, actor, suggestions)
      when is_binary(intake_id) do
    with {:ok, intake} <- request(message, actor),
         :ok <- known_answers(intake, suggestions),
         :ok <- known_days(message, suggestions) do
      # Each keeps the version it was made against, so a later change of
      # its answer marks it out of date (`stale?/4`).
      suggestions =
        Enum.map(suggestions, fn suggestion ->
          suggestion
          |> Map.new(fn {key, value} -> {to_string(key), value} end)
          |> Map.put("version", intake.version)
        end)

      Ash.update(message, %{add: suggestions},
        action: :suggest,
        actor: actor,
        tenant: message.tenant_id
      )
    end
  end

  def suggest(_message, _actor, _suggestions),
    do: {:error, "only a message on a request takes suggestions"}

  @doc """
  Applies one open suggestion and marks it applied. On a draft request the
  answer simply becomes its value; on a submitted one the change is written
  at once and kept in the request's history (a coming change when the
  suggestion names a day ahead), with the message as its source and the
  suggestion's reason as its why. Refused, with nothing changed, when the
  actor may not change the request or the suggestion is not open.
  """
  @spec apply_suggestion(Message.t(), term(), String.t()) ::
          {:ok, Message.t()} | {:error, term()}
  def apply_suggestion(%Message{} = message, actor, suggestion_id) do
    with {:ok, suggestion} <- open_suggestion(message, suggestion_id),
         {:ok, intake} <- request(message, actor),
         {:ok, %{saved: saved}} <- Versions.list(intake, actor),
         :ok <- not_stale(saved, intake, message, suggestion),
         {:ok, _result} <- apply_to(intake, message, actor, suggestion) do
      settle(message, actor, suggestion_id, :applied)
    end
  end

  @doc """
  Whether `suggestion` on `message` is out of date: its answer was changed
  by a version of the request saved after the one it was made against
  (its `"version"`; one from before that was kept counts from the
  version the request was at when the message was written). Applying it
  would undo that change, so `apply_suggestion/3` refuses it. A draft
  request (version 0) has no versions and nothing goes stale.
  """
  @spec stale?([struct()], Alternera.Intakes.Intake.t(), Message.t(), map()) :: boolean()
  def stale?(_saved, %{version: 0}, _message, _suggestion), do: false

  def stale?(saved, intake, message, suggestion) do
    base = suggestion["version"] || version_at(saved, message.inserted_at)
    Map.has_key?(Versions.between(saved, base, intake.version), suggestion["answer"])
  end

  # The request's version when `at` happened: the newest saved before it.
  defp version_at(saved, at) do
    saved
    |> Enum.filter(
      &(&1.number != nil and DateTime.compare(to_utc(&1.inserted_at), to_utc(at)) != :gt)
    )
    |> Enum.map(& &1.number)
    |> Enum.max(fn -> 0 end)
  end

  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp not_stale(saved, intake, message, suggestion) do
    if stale?(saved, intake, message, suggestion),
      do:
        {:error, "the answer was changed after this was suggested: applying it would undo that"},
      else: :ok
  end

  defp apply_to(%{version: 0} = intake, message, actor, suggestion) do
    Submissions.save(intake, actor, %{
      answers: Map.put(intake.answers, suggestion["answer"], suggestion["value"]),
      answer_sources: Map.put(intake.answer_sources || %{}, suggestion["answer"], message.id)
    })
  end

  defp apply_to(intake, message, actor, suggestion) do
    with {:ok, starts_on} <- starts_on(message, suggestion) do
      Versions.write(intake, actor, %{suggestion["answer"] => suggestion["value"]},
        why: suggestion["reason"] || "Said in a message",
        starts_on: starts_on,
        source: %{
          "kind" => "message",
          "message_id" => message.id,
          "label" => message_label(message)
        }
      )
    end
  end

  # The day a suggestion starts on. `suggest/3` refuses one that is not a
  # date, so a stored one always reads; if it does not, the suggestion is
  # refused rather than applied today.
  defp starts_on(_message, %{"starts_on" => nil}), do: {:ok, nil}

  defp starts_on(message, %{"starts_on" => text} = suggestion) when is_binary(text) do
    case Date.from_iso8601(text) do
      {:ok, day} ->
        {:ok, day}

      {:error, error} ->
        Logger.error(
          "Conversations: suggestion #{suggestion["id"]} on message #{message.id} starts on " <>
            "#{inspect(text)}, not a date: #{inspect(error)}"
        )

        {:error, "the day it starts on, #{inspect(text)}, is not a date"}
    end
  end

  defp starts_on(_message, _suggestion), do: {:ok, nil}

  defp message_label(message) do
    who = message.author_name || "a message"
    "#{who}'s #{message.kind || :message}"
  end

  @doc "Dismisses one open suggestion."
  def dismiss_suggestion(%Message{} = message, actor, suggestion_id) do
    with {:ok, _suggestion} <- open_suggestion(message, suggestion_id) do
      settle(message, actor, suggestion_id, :dismissed)
    end
  end

  defp settle(message, actor, id, state) do
    Ash.update(message, %{suggestion_id: id, state: state},
      action: :settle,
      actor: actor,
      tenant: message.tenant_id
    )
  end

  defp open_suggestion(message, id) do
    case Enum.find(message.suggestions, &(&1["id"] == id and &1["state"] == "open")) do
      nil -> {:error, "that suggestion is not open any more"}
      suggestion -> {:ok, suggestion}
    end
  end

  defp request(message, actor) do
    case Submissions.get(message.tenant_id, actor, message.intake_id) do
      {:ok, nil} -> {:error, "the request is not there"}
      other -> other
    end
  end

  defp known_answers(intake, suggestions) do
    {:ok, version} = Submissions.version(intake)
    keys = MapSet.new(version.fields, & &1["key"])

    unknown =
      suggestions
      |> Enum.map(&to_string(&1["answer"] || &1[:answer]))
      |> Enum.reject(&MapSet.member?(keys, &1))

    if unknown == [],
      do: :ok,
      else: {:error, "the request asks no question #{Enum.join(unknown, ", ")}"}
  end

  # A day a suggestion starts on is a date (YYYY-MM-DD) or none: one that
  # does not read is refused, not stored as "now".
  defp known_days(message, suggestions) do
    bad =
      for suggestion <- suggestions,
          day = suggestion["starts_on"] || suggestion[:starts_on],
          is_binary(day) and String.trim(day) != "",
          match?({:error, _}, Date.from_iso8601(String.trim(day))),
          do: day

    if bad == [] do
      :ok
    else
      Logger.warning(
        "Conversations: suggestions on message #{message.id} refused: " <>
          "#{inspect(bad)} not a date"
      )

      {:error, "starts_on must be a date, YYYY-MM-DD: #{Enum.map_join(bad, ", ", &inspect/1)}"}
    end
  end

  # ---- Documents ------------------------------------------------------------

  @doc "Keeps an uploaded file on a subject: `%{name, media_type, data}` (and `message_id`)."
  def upload(tenant_id, actor, {kind, id}, attrs) do
    attrs = Map.put(attrs, Map.fetch!(@subject_field, kind), id)
    Ash.create(Document, attrs, action: :upload, actor: actor, tenant: tenant_id)
  end

  @doc "Writes a page on a subject: `%{name, body}`."
  def write_page(tenant_id, actor, {kind, id}, attrs) do
    attrs = Map.put(attrs, Map.fetch!(@subject_field, kind), id)
    Ash.create(Document, attrs, action: :write, actor: actor, tenant: tenant_id)
  end

  @doc "Changes a page's name or text."
  def edit_page(document, actor, attrs),
    do: Ash.update(document, attrs, action: :edit_page, actor: actor, tenant: document.tenant_id)

  @doc "Adds a request's brief as a document that follows the request."
  def add_brief(tenant_id, actor, intake) do
    Ash.create(
      Document,
      %{intake_id: intake.id, name: "Brief: " <> intake.title, generated_from: "brief"},
      action: :generate,
      actor: actor,
      tenant: tenant_id
    )
  end

  @doc "Deletes a document: its author's own, or any for a tenant admin."
  def delete_document(document, actor),
    do: Ash.destroy(document, actor: actor, tenant: document.tenant_id)

  @doc "Where a document came from, in words."
  @spec origin(map()) :: String.t()
  def origin(%{kind: :file, message_id: id} = doc) when is_binary(id),
    do: "Attached to a message" <> by(doc)

  def origin(%{kind: :file} = doc), do: "Uploaded" <> by(doc)
  def origin(%{kind: :page, drafted: true}), do: "Drafted by the assistant"

  def origin(%{kind: :page, author_name: "Assistant"}),
    do: "Drafted by the assistant, then changed here"

  def origin(%{kind: :page} = doc), do: "Written here" <> by(doc)
  def origin(%{kind: :generated, generated_from: "brief"}), do: "Generated from the request"
  def origin(%{kind: :generated}), do: "Generated"

  defp by(%{author_name: name}) when is_binary(name) and name != "", do: " by " <> name
  defp by(_doc), do: ""
end
