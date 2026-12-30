defmodule Alternera.Conversations.Inbound do
  @moduledoc """
  Mail forwarded to Alternera (plan 072 phase 8). `receive_mail/2` takes a
  raw message (RFC 5322, as a mail server hands it on) and the addresses
  the mail server took it for, finds the systems and requests those name
  (`Alternera.MailAddresses`), and for
  each one adds the mail to that subject's conversation as a message of
  kind `:mail` and its attachments to its documents, tied to the message.

  The author is the sender. When the sender is a member of the tenant and
  the text holds a forwarded mail (a `From:` line after a "Forwarded" or
  "Original Message" marker), the author is that mail's sender and the
  member is `forwarded_by`. The author is matched to a person in People by
  address. The name on a mail is its sender's to choose, so a person and a
  member are shown under the name they have here, and anyone else with their
  address after the name. Every address on the mail that nobody in People has, and that
  is not a member's or Alternera's own, is counted as seen
  (`SeenAddress`), unless it was ignored.

  Anyone can write anything in a message, its To and From included. So the
  recipients are the envelope's, which only the mail server knows, and no
  header of the message adds one; and the sender counts because the caller
  has checked that the mail server found the `From:` domain authentic
  (`MailInboundController`). A mail that does not name exactly one sender
  is refused with `{:error, :no_sender}`, since what was checked could be
  another than the one shown (the address is read before encoded words are
  decoded, as the mail server reads it), and an automatic reply (RFC 3834) with
  `{:error, :automatic_reply}`: it answers a mail Alternera sent, and
  would be answered by another. Any other mail no person wrote (a notice, a
  bulk mail, one from an address like `noreply@`) is added and told to
  nobody by mail, for the same reason.

  One address may send so many mails an hour to a tenant, and one
  conversation take so many from addresses that are neither a member's nor
  in People (`MailLimits`); past either the whole mail is refused with
  `{:error, :too_many}`, to be handed on again later.

  A mail whose recipients name nothing here is refused with
  `{:error, :no_recipient}`; one that cannot be read with
  `{:error, :unreadable}`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Conversations.{MailLimits, SeenAddress, Threads}
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.MailAddresses
  alias Alternera.SystemActor

  @max_subjects 5
  # Looks automatic on the People page; `@no_person` is what is sure to be.
  @no_person ~r/^(no-?reply|do-?not-?reply|mailer-daemon|postmaster|bounces?)[@+._-]/i
  @automatic ~r/^(no-?reply|do-?not-?reply|notifications?|mailer-daemon|postmaster|bounces?|alerts?|system)[@+._-]/i

  @doc """
  Receives one mail for `recipients`, the addresses of its envelope.
  Answers `{:ok, [%{tenant_id, subject, message}]}`, one for each system or
  request it was added to. A refusal is logged with its reason.
  """
  @spec receive_mail(binary(), [String.t()]) ::
          {:ok, [map()]}
          | {:error, :no_recipient | :no_sender | :automatic_reply | :too_many | :unreadable}
  def receive_mail(raw, recipients) when is_binary(raw) and is_list(recipients) do
    with {:ok, mail} <- read(raw),
         :ok <- one_sender(mail),
         :ok <- no_reply(mail),
         [_ | _] = targets <- targets(recipients),
         :ok <- within_limits(targets, mail.from.address) do
      {:ok, Enum.flat_map(targets, &deliver(&1, mail))}
    else
      [] ->
        refuse(:no_recipient, "no recipient names a system or request here", recipients)

      {:error, :no_sender} ->
        refuse(:no_sender, "it does not name one sender", recipients)

      {:error, :automatic_reply} ->
        refuse(:automatic_reply, "it is an automatic reply", recipients)

      {:error, :too_many} ->
        refuse(:too_many, "an hourly limit is reached", recipients)

      # Logged by `read/1`.
      {:error, :unreadable} ->
        {:error, :unreadable}
    end
  end

  defp refuse(reason, words, recipients) do
    Logger.warning("Inbound mail refused: #{words} (for #{inspect(recipients)})")
    {:error, reason}
  end

  # One address and nothing that another reader could take for it: DMARC was
  # checked on the one the mail server read.
  defp one_sender(%{senders: [%{address: address} = one]}) do
    if Regex.match?(~r/^[^\s<>()\[\]\\,;:"@]+@[^\s<>()\[\]\\,;:"@?=]+$/, address) and
         not other_address?(one),
       do: :ok,
       else: {:error, :no_sender}
  end

  defp one_sender(_mail), do: {:error, :no_sender}

  # `a@one.example <b@two.example>`: an address where the name goes, out of
  # quotes, is one to some readers.
  defp other_address?(%{bare: bare, address: address}),
    do: String.contains?(bare, "@") and String.downcase(bare) != address

  defp no_reply(%{automatic: :reply}), do: {:error, :automatic_reply}
  defp no_reply(_mail), do: :ok

  # Counted for the sender once in each tenant and for each conversation, all
  # or none: a mail one conversation cannot take now is handed on again
  # later for all of them, so it is neither lost there nor added twice
  # elsewhere. A conversation's own limit is for senders nobody here knows,
  # who could otherwise fill it and keep everyone else out.
  defp within_limits(targets, from) do
    tenants = targets |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    strange = Enum.reject(tenants, &known?(&1, from))

    limits =
      for(tenant_id <- tenants, do: {:received_from, "#{tenant_id} #{from}"}) ++
        for {tenant_id, {_kind, id}} <- targets, tenant_id in strange, do: {:received_on, id}

    case MailLimits.take(limits) do
      {:ok, _taken} ->
        :ok

      {:error, limit} ->
        Logger.warning("Inbound mail: #{limit} reached for #{inspect(targets)}")
        {:error, :too_many}
    end
  end

  defp known?(tenant_id, address) do
    Map.has_key?(members_by_address(tenant_id), address) or
      Map.has_key?(people_by_address(tenant_id), address)
  end

  # --- Reading the mail ---------------------------------------------

  @doc false
  def read(raw) do
    # No charset conversion (it needs iconv); text that is not UTF-8 is
    # read as Latin-1 instead (`utf8/1`).
    {type, subtype, headers, params, body} = :mimemail.decode(raw, encoding: :none)

    # Addresses are read from the headers as they came: an encoded word is
    # text, and what it holds is never an address (RFC 2047, section 5).
    raw = Enum.map(headers, fn {name, value} -> {String.downcase(name), raw_text(value)} end)
    headers = Enum.map(raw, fn {name, value} -> {name, decode_words(value)} end)

    {text, html, attachments} = parts({type, subtype, headers, params, body})

    senders = raw |> all_headers("from") |> Enum.flat_map(&addresses/1)

    {:ok,
     %{
       from: List.first(senders),
       senders: senders,
       automatic: automatic(headers, List.first(senders)),
       to: addresses(header(raw, "to")),
       cc: addresses(header(raw, "cc")),
       subject: header(headers, "subject"),
       date: parse_date(header(headers, "date")),
       text: text || html_to_text(html) || "",
       attachments: attachments
     }}
  rescue
    error ->
      Logger.error("Inbound mail could not be read: #{Exception.message(error)}")
      {:error, :unreadable}
  catch
    kind, reason ->
      Logger.error("Inbound mail could not be read: #{inspect({kind, reason})}")
      {:error, :unreadable}
  end

  # `:reply` for a mail a mailbox answered by itself, `:notice` for any other
  # no person wrote, nil for a person's. Not every responder says it is one,
  # which is what the hourly limits are for.
  defp automatic(headers, from) do
    cond do
      reply?(headers) -> :reply
      notice?(headers) or (from != nil and Regex.match?(@no_person, from.address)) -> :notice
      true -> nil
    end
  end

  defp reply?(headers) do
    said(headers, "auto-submitted") == "auto-replied" or
      said(headers, "precedence") == "auto_reply" or
      said(headers, "x-autoreply") not in ["", "no"] or
      said(headers, "x-autorespond") not in ["", "no"]
  end

  defp notice?(headers) do
    said(headers, "auto-submitted") not in ["", "no"] or
      said(headers, "precedence") in ["bulk", "junk"] or
      said(headers, "return-path") == "<>"
  end

  # A header's word, without its parameters or a comment.
  defp said(headers, name) do
    headers
    |> header(name)
    |> to_string()
    |> String.split([";", "("], parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  defp header(headers, name) do
    case List.keyfind(headers, name, 0) do
      {_, value} -> value
      nil -> nil
    end
  end

  defp raw_text(value) when is_binary(value), do: utf8(value)
  defp raw_text(value), do: value

  defp all_headers(headers, name), do: for({^name, value} <- headers, do: value)

  # {text, html, attachments} of a part and the parts in it.
  defp parts({"multipart", _sub, _headers, _params, children}) when is_list(children) do
    Enum.reduce(children, {nil, nil, []}, fn child, {text, html, files} ->
      {t, h, f} = parts(normalise(child))
      {text || t, html || h, files ++ f}
    end)
  end

  defp parts({"message", "rfc822", _headers, _params, inner}) when is_tuple(inner),
    do: parts(normalise(inner))

  defp parts({type, subtype, headers, params, body}) when is_binary(body) do
    disposition =
      header(Enum.map(headers, fn {n, v} -> {String.downcase(n), v} end), "content-disposition") ||
        ""

    name = filename(params) || disposition_filename(disposition)

    if attachment?(name, disposition) do
      {nil, nil, [%{name: name || "attachment", media_type: "#{type}/#{subtype}", data: body}]}
    else
      text_part(type, subtype, body)
    end
  end

  defp parts(_other), do: {nil, nil, []}

  defp attachment?(name, disposition),
    do: name != nil or String.starts_with?(String.downcase(disposition), "attachment")

  defp text_part("text", "plain", body), do: {utf8(body), nil, []}
  defp text_part("text", "html", body), do: {nil, utf8(body), []}
  defp text_part(_type, _subtype, _body), do: {nil, nil, []}

  # RFC 2047 encoded words (=?charset?B|Q?text?=) in a header.
  @doc false
  def decode_words(value) when is_binary(value) do
    value
    |> String.replace(~r/\?=\s+=\?/, "?==?")
    |> then(fn joined ->
      Regex.replace(~r/=\?([^?]+)\?([BbQq])\?([^?]*)\?=/, joined, fn _all,
                                                                     charset,
                                                                     encoding,
                                                                     text ->
        bytes =
          case String.upcase(encoding) do
            "B" -> Base.decode64(text, padding: false) |> elem_or(text)
            "Q" -> text |> String.replace("_", " ") |> q_decode()
          end

        if String.downcase(charset) in ["utf-8", "utf8", "us-ascii"],
          do: utf8(bytes),
          else: :unicode.characters_to_binary(bytes, :latin1)
      end)
    end)
  end

  def decode_words(value), do: value

  defp elem_or({:ok, bytes}, _text), do: bytes
  defp elem_or(:error, text), do: text

  defp q_decode(text),
    do:
      Regex.replace(~r/=([0-9A-Fa-f]{2})/, text, fn _all, hex ->
        <<String.to_integer(hex, 16)>>
      end)

  defp utf8(text) do
    if String.valid?(text), do: text, else: :unicode.characters_to_binary(text, :latin1)
  end

  defp normalise({type, subtype, headers, params, body}),
    do: {type, subtype, headers, params, body}

  defp filename(params) when is_map(params) do
    disposition_params = Map.get(params, :disposition_params, [])
    content_params = Map.get(params, :content_type_params, [])

    Enum.find_value(disposition_params ++ content_params, fn
      {key, value} when key in ["filename", "name"] -> value
      _ -> nil
    end)
  end

  defp filename(_params), do: nil

  defp disposition_filename(disposition) do
    case Regex.run(~r/filename="?([^";]+)"?/i, disposition) do
      [_, name] -> name
      _ -> nil
    end
  end

  @doc false
  def addresses(nil), do: []

  def addresses(value) when is_binary(value) do
    value
    |> split_list()
    |> Enum.flat_map(fn part ->
      case Regex.run(~r/^\s*("?)([^"<]*?)"?\s*<([^>]+)>\s*$/, part) do
        [_, quote, name, address] ->
          name = String.trim(name)

          [
            %{
              name: display_name(name),
              bare: if(quote == "", do: name, else: ""),
              address: String.downcase(String.trim(address))
            }
          ]

        _ ->
          trimmed = String.trim(part)

          if String.contains?(trimmed, "@"),
            do: [%{name: nil, bare: "", address: String.downcase(trimmed)}],
            else: []
      end
    end)
  end

  # A name as it reads: its encoded words decoded, without what would make
  # it look like an address of its own.
  defp display_name(name) do
    name
    |> decode_words()
    |> String.replace(~r/[<>\p{Cc}]/u, "")
    |> String.trim()
    |> blank_to_nil()
  end

  # A comma inside quotes is part of a name.
  defp split_list(value) do
    {parts, current, _quoted} =
      value
      |> String.graphemes()
      |> Enum.reduce({[], "", false}, fn
        "\"", {parts, current, quoted} -> {parts, current <> "\"", not quoted}
        ",", {parts, current, false} -> {[current | parts], "", false}
        char, {parts, current, quoted} -> {parts, current <> char, quoted}
      end)

    Enum.reverse([current | parts])
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  @months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  @doc false
  def parse_date(nil), do: nil

  def parse_date(value) do
    with [_, day, month, year, hour, minute, second, zone] <-
           Regex.run(
             ~r/(\d{1,2})\s+(\w{3})\s+(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([+-]\d{4}|UT|GMT|Z)?/i,
             value
           ),
         index when is_integer(index) <- Enum.find_index(@months, &(&1 == String.downcase(month))),
         {:ok, naive} <-
           NaiveDateTime.new(
             String.to_integer(year),
             index + 1,
             String.to_integer(day),
             String.to_integer(hour),
             String.to_integer(minute),
             if(second == "", do: 0, else: String.to_integer(second))
           ) do
      naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.add(-offset_seconds(zone), :second)
    else
      _ -> nil
    end
  end

  defp offset_seconds(<<sign, hours::binary-size(2), minutes::binary-size(2)>>)
       when sign in [?+, ?-] do
    seconds = String.to_integer(hours) * 3600 + String.to_integer(minutes) * 60
    if sign == ?-, do: -seconds, else: seconds
  end

  defp offset_seconds(_zone), do: 0

  defp html_to_text(nil), do: nil

  defp html_to_text(html) do
    html
    |> String.replace(~r/<(br|\/p|\/div|\/li)[^>]*>/i, "\n")
    |> String.replace(~r/<style.*?<\/style>/is, "")
    |> String.replace(~r/<[^>]+>/, "")
    |> String.replace("&nbsp;", " ")
    |> String.replace("&amp;", "&")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
  end

  # --- Where it goes -------------------------------------------------

  defp targets(recipients) do
    recipients
    |> Enum.map(&MailAddresses.parse/1)
    |> Enum.flat_map(fn
      {:ok, slug, subject} -> resolve(slug, subject)
      :error -> []
    end)
    |> Enum.uniq()
  end

  defp resolve(slug, subject) do
    case Ash.read_one(Ash.Query.filter(Alternera.Accounts.Tenant, slug == ^slug),
           authorize?: false
         ) do
      {:ok, %{id: tenant_id}} ->
        case !turned_off?(tenant_id, subject) && find(tenant_id, subject) do
          {:ok, found} -> [{tenant_id, found}]
          _none -> []
        end

      {:ok, nil} ->
        []

      {:error, error} ->
        Logger.error("Inbound mail: reading the tenant #{slug} failed: #{inspect(error)}")
        []
    end
  end

  # A tenant that does not use the feature takes no mail for it
  # (`Alternera.TenantFeatures`).
  defp turned_off?(tenant_id, {kind, _name}) do
    feature = if kind == :system, do: :systems, else: :requests
    off? = Alternera.TenantFeatures.off?(tenant_id, feature)
    if off?, do: Logger.info("Inbound mail: not taken, #{tenant_id} turned #{feature} off")
    off?
  end

  defp find(tenant_id, {:system, key}) do
    case Systems.get(tenant_id, SystemActor.new(), key) do
      {:ok, %{id: id}} -> {:ok, {:system, id}}
      _ -> :none
    end
  end

  defp find(tenant_id, {:request, suffix}) do
    %{rows: rows} =
      Alternera.Repo.query!(
        "SELECT id FROM intakes WHERE tenant_id = $1 AND right(replace(id::text, '-', ''), 8) = $2",
        [Ecto.UUID.dump!(tenant_id), suffix]
      )

    case rows do
      [[id]] -> {:ok, {:intake, Ecto.UUID.load!(id)}}
      _ -> :none
    end
  end

  # --- Adding it -----------------------------------------------------

  defp deliver({tenant_id, subject}, mail) do
    actor = SystemActor.new()
    members = members_by_address(tenant_id)
    people = people_by_address(tenant_id)
    {author, forwarded_by} = author(mail, members)
    person = Map.get(people, author.address)
    known = person || Map.get(members, author.address)

    attrs = %{
      kind: :mail,
      subject: mail.subject && String.slice(mail.subject, 0, 300),
      body: String.slice(mail.text, 0, 100_000),
      author_name: author_name(author, known),
      author_person_id: person && person.id,
      said_at: mail.date || DateTime.utc_now(),
      forwarded_by: forwarded_by
    }

    # Whoever sent it, which DMARC vouched for: the author may be one the
    # forwarded text names.
    told = %{
      nobody: mail.automatic != nil,
      from: mail.from.address,
      from_user_id: get_in(members, [mail.from.address, :id])
    }

    case Threads.add_message(tenant_id, actor, subject, attrs, mail: told) do
      {:ok, message} ->
        Enum.each(mail.attachments, &attach(tenant_id, actor, subject, message, &1))
        see(tenant_id, mail, members, people, author)
        [%{tenant_id: tenant_id, subject: subject, message: message}]

      {:error, error} ->
        Logger.error(
          "Inbound mail: adding it to #{inspect(subject)} in #{tenant_id} failed: #{inspect(error)}"
        )

        []
    end
  end

  defp attach(tenant_id, actor, subject, message, file) do
    attrs = %{
      name: String.slice(file.name, 0, 255),
      media_type: file.media_type,
      data: file.data,
      message_id: message.id
    }

    case Threads.upload(tenant_id, actor, subject, attrs) do
      {:ok, _document} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Inbound mail: keeping the attachment #{file.name} failed: #{inspect(error)}"
        )

        :error
    end
  end

  defp author(%{from: from} = mail, members) do
    case {Map.get(members, from.address), forwarded_from(mail.text)} do
      {%{} = member, %{} = original} -> {original, String.slice(member.name, 0, 200)}
      _ -> {from, nil}
    end
  end

  @doc false
  def forwarded_from(text) do
    with [_, after_marker] <-
           Regex.split(
             ~r/(-{2,}\s*Forwarded message\s*-{2,}|-{2,}\s*Original Message\s*-{2,}|Begin forwarded message:)/i,
             text,
             parts: 2
           ),
         [_, value] <- Regex.run(~r/^\s*From:\s*(.+)$/mi, after_marker),
         [address | _] <- addresses(value) do
      address
    else
      _ -> nil
    end
  end

  # Whom the address is known to be, by the name they have here.
  defp author_name(_author, %{name: name}), do: String.slice(name, 0, 200)

  defp author_name(%{name: name, address: address}, nil) when is_binary(name),
    do: "#{String.slice(name, 0, 80)} <#{String.slice(address, 0, 110)}>"

  defp author_name(%{address: address}, nil), do: String.slice(address, 0, 200)

  # The tenant's members as `%{name}` by lower-cased address.
  defp members_by_address(tenant_id) do
    %{rows: rows} =
      Alternera.Repo.query!(
        "SELECT lower(u.email::text), u.id, u.name FROM users u JOIN user_tenant_memberships m ON m.user_id = u.id WHERE m.tenant_id = $1 AND m.role <> 'guest'",
        [Ecto.UUID.dump!(tenant_id)]
      )

    Map.new(rows, fn [email, id, name] ->
      id = Ecto.UUID.load!(id)
      {email, %{id: id, name: MemberName.shown(%{id: id, name: name})}}
    end)
  rescue
    error ->
      Logger.error(
        "Inbound mail: reading the members of #{tenant_id} failed: #{Exception.message(error)}"
      )

      %{}
  end

  defp people_by_address(tenant_id) do
    case People.list(tenant_id, SystemActor.new()) do
      {:ok, people} ->
        for person <- people,
            is_binary(person.email),
            into: %{},
            do: {String.downcase(person.email), person}

      {:error, error} ->
        Logger.error("Inbound mail: reading the people of #{tenant_id} failed: #{inspect(error)}")
        %{}
    end
  end

  # Every address on the mail nobody here has, except Alternera's own.
  defp see(tenant_id, mail, members, people, author) do
    domain = MailAddresses.domain()

    [author, mail.from | mail.to ++ mail.cc]
    |> Enum.uniq_by(& &1.address)
    |> Enum.reject(fn %{address: address} ->
      Map.has_key?(members, address) or Map.has_key?(people, address) or
        (domain && String.ends_with?(address, "@" <> domain))
    end)
    |> Enum.each(&count_seen(tenant_id, &1, mail))
  end

  defp count_seen(tenant_id, %{address: address, name: name}, mail) do
    actor = SystemActor.new()

    existing =
      SeenAddress
      |> Ash.Query.filter(address == ^address)
      |> Ash.read_one(actor: actor, tenant: tenant_id)

    case existing do
      {:ok, %{ignored: true}} ->
        :ok

      {:ok, seen} ->
        record_seen(tenant_id, actor, seen, %{address: address, name: name}, mail)

      {:error, error} ->
        Logger.error(
          "Inbound mail: reading the seen address #{address} failed: #{inspect(error)}"
        )
    end
  end

  defp record_seen(tenant_id, actor, seen, %{address: address, name: name}, mail) do
    SeenAddress
    |> Ash.Changeset.for_create(
      :see,
      %{
        address: address,
        name: name || (seen && seen.name),
        count: ((seen && seen.count) || 0) + 1,
        subjects: seen_subjects(seen, mail.subject),
        last_seen_at: DateTime.utc_now(),
        automatic: Regex.match?(@automatic, address)
      },
      actor: actor,
      tenant: tenant_id
    )
    |> Ash.create()
    |> case do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Inbound mail: counting #{address} as seen failed: #{inspect(error)}")
    end
  end

  defp seen_subjects(seen, subject) do
    ((seen && seen.subjects) || [])
    |> then(
      &if(subject in [nil, ""] or subject in &1,
        do: &1,
        else: [subject | &1]
      )
    )
    |> Enum.take(@max_subjects)
  end

  # --- Seen in mail, for the People page ------------------------------

  @doc "The addresses seen in mail and not ignored, most mails first."
  def seen(tenant_id, actor) do
    SeenAddress
    |> Ash.Query.filter(ignored == false)
    |> Ash.Query.sort(count: :desc, last_seen_at: :desc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, list} ->
        {:ok, list}

      {:error, error} ->
        Logger.error(
          "Seen in mail: reading the addresses of #{tenant_id} failed: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc "Says an address does not matter."
  def ignore(%SeenAddress{} = seen, actor) do
    seen
    |> Ash.Changeset.for_update(:ignore, %{}, actor: actor, tenant: seen.tenant_id)
    |> Ash.update()
    |> case do
      {:ok, seen} ->
        {:ok, seen}

      {:error, error} ->
        Logger.error("Seen in mail: ignoring #{seen.address} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Adds the address as a person and forgets it as seen."
  def add_person(%SeenAddress{} = seen, actor) do
    name = seen.name || seen.address |> to_string() |> String.split("@") |> hd()

    with {:ok, person} <-
           People.create(seen.tenant_id, actor, %{
             name: name,
             email: to_string(seen.address)
           }),
         :ok <- Ash.destroy(seen, actor: actor, tenant: seen.tenant_id) do
      {:ok, person}
    else
      {:error, error} ->
        Logger.error("Seen in mail: adding #{seen.address} as a person failed: #{inspect(error)}")
        {:error, error}
    end
  end
end
