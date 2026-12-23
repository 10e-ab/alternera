defmodule AlterneraWeb.GuestLive.Scope do
  @moduledoc """
  What a guest may read and do (plan 072 phase 9), worked out from the
  person's parts and nothing else, as `PeopleLive.Show.sees/2` describes it
  to the admin:

    * a system they decide about or look after: its page, its traffic, its
      alerts and their history, the requests that name it and their
      conversation;
    * a system they are told about: its page and its open alerts;
    * the requests they asked for themselves;
    * a client whose keys they handle (`Landscape.ClientPart`): its plan,
      what it has used, the APIs it may call, and its keys. The keys
      themselves are read and changed through `Accounts.ClientKeys` with
      the guest as the actor, so there the Ash policy on
      `Accounts.ClientApiKey` decides, not this module.

  A guest has no membership, so every read here runs as the system actor
  and every result is filtered here. A guest page reads through this module
  only, never straight from a resource: this is the one place that decides
  what a guest sees.
  """

  require Ash.Expr
  require Ash.Query
  require Logger

  alias Alternera.Alerts.{About, Book}
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Form, Intake, Owners, Submissions, Types, Versions}
  alias Alternera.Landscape.{ClientPart, SystemRole}
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.SystemActor

  @order [:decides, :looks_after, :is_told]
  @full [:decides, :looks_after]
  # A request asks for a yes from its first submit on, also after it is
  # built: a later version can change what was decided.
  @waiting_statuses [:submitted, :approved, :in_progress, :built]

  @doc "Every system the person has a part in, `[{system, part}]`, decides first."
  def systems(person) do
    person.roles
    |> Enum.filter(&(&1.part in @order and &1.external_system != nil))
    |> Enum.sort_by(
      &{Enum.find_index(@order, fn part -> part == &1.part end), &1.external_system.name}
    )
    |> Enum.map(&{&1.external_system, &1.part})
  end

  @doc "The ids of the systems the person sees in full (decides about or looks after)."
  def full_ids(person) do
    for {system, part} <- systems(person), part in @full, into: MapSet.new(), do: system.id
  end

  @doc "Whether the person sees all of `system_id`, not only its page and open alerts."
  def full?(person, system_id), do: MapSet.member?(full_ids(person), system_id)

  @doc "One of the person's systems by id or key: `{:ok, system, part}` or `:not_found`."
  def system(person, id_or_key) do
    case Enum.find(systems(person), fn {system, _} -> id_or_key in [system.id, system.key] end) do
      {system, part} -> {:ok, system, part}
      nil -> :not_found
    end
  end

  @doc """
  The requests the guest may read, newest first: those naming a system they
  see in full, and those they asked for. Drafts are left out.
  """
  def requests(tenant_id, person, user_id) do
    ids = person |> full_ids() |> MapSet.to_list()

    named =
      Enum.reduce(ids, Ash.Expr.expr(requester_id == ^user_id), fn id, acc ->
        Ash.Expr.expr(^acc or ^id in system_ids)
      end)

    Intake
    |> Ash.Query.filter(status != :draft)
    |> Ash.Query.filter(^named)
    |> Ash.Query.sort(updated_at: :desc)
    |> Ash.Query.load([:requester, :assignee])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, requests} ->
        requests

      {:error, error} ->
        Logger.error("Guest: reading the requests of #{person.id} failed: #{inspect(error)}")
        []
    end
  end

  @doc "One request the guest may read: `{:ok, request}` or `:not_found`."
  def request(tenant_id, person, user_id, id) do
    case Enum.find(requests(tenant_id, person, user_id), &(&1.id == id)) do
      nil -> :not_found
      request -> {:ok, request}
    end
  end

  @doc """
  What the person is asked to say yes to on `request`: the asks whose
  decider is the person and that have no yes yet.
  """
  def my_asks(request, person) do
    case Owners.asks(request) do
      {:ok, asks} ->
        Enum.filter(asks, &(&1.decider_id == person.id))

      {:error, error} ->
        Logger.error("Guest: reading who is asked on #{request.id} failed: #{inspect(error)}")
        []
    end
  end

  @doc """
  What changed since the person's earlier yes, when a later change asks
  them again: `%{since:, decides: [row], other: [row]}` (`since` when they
  said yes, nil when the yes carries no time), each row
  `%{key, label, from, to, by}` (`decides` the parts the type marks
  "changes the decision", `by` the change that last changed it), or nil
  while their yes stands.
  """
  def since_yes(request, asks) do
    with [_ | _] = earlier <- for(ask <- asks, is_nil(ask.yes) and ask.earlier, do: ask.earlier),
         first = Enum.min_by(earlier, &(Owners.yes_version(&1) || 1)),
         from = Owners.yes_version(first) || 1,
         {:ok, %{saved: saved}} <- Versions.list(request, SystemActor.new()),
         {:ok, version} <- Submissions.version(request) do
      marked = Versions.marked_keys(request)
      authors = Map.new(saved, &{&1.number, &1})

      rows =
        for {key, change} <- Versions.between(saved, from, request.version) do
          last =
            saved
            |> Enum.filter(&((&1.number || 0) > from and Map.has_key?(&1.changes, key)))
            |> Enum.max_by(& &1.number, fn -> nil end)

          %{
            key: key,
            label: Versions.label(key, version.fields),
            from: change["from"],
            to: change["to"],
            by: last && Map.get(authors, last.number)
          }
        end

      {decides, other} = Enum.split_with(rows, &(&1.key in marked))
      %{since: yes_time(first), decides: decides, other: other}
    else
      [] ->
        nil

      {:error, error} ->
        Logger.error("Guest: reading what changed on #{request.id} failed: #{inspect(error)}")
        nil
    end
  end

  @doc "Every ask on `request`, for the People card."
  def asks(request) do
    case Owners.asks(request) do
      {:ok, asks} ->
        asks

      {:error, error} ->
        Logger.error("Guest: reading who is asked on #{request.id} failed: #{inspect(error)}")
        []
    end
  end

  @doc "The requests waiting for the person's yes: `[%{request, systems}]`."
  def waiting(requests, person) do
    for request <- requests,
        request.status in @waiting_statuses,
        open = Enum.filter(my_asks(request, person), &is_nil(&1.yes)),
        open != [],
        do: %{request: request, systems: Enum.map(open, & &1.system)}
  end

  @doc """
  The open alerts on the person's systems, `%{system_id => [alert]}`; with
  `history: system_id`, every alert of that system over 30 days, when the
  person sees it in full.
  """
  def open_alerts(tenant_id, person) do
    ids = MapSet.new(systems(person), fn {system, _} -> system.id end)

    case Book.list(tenant_id, SystemActor.new(), state: :open) do
      {:ok, alerts} ->
        for(
          alert <- alerts,
          id <- About.system_ids(alert.about),
          MapSet.member?(ids, id),
          do: {id, alert}
        )
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      {:error, error} ->
        Logger.error("Guest: reading the open alerts failed: #{inspect(error)}")
        %{}
    end
  end

  @doc "A system's alerts for its page: every one over 30 days in full, else the open ones."
  def system_alerts(tenant_id, person, system_id) do
    opts =
      if full?(person, system_id),
        do: [system_id: system_id, days: 30],
        else: [system_id: system_id, state: :open]

    case Book.list(tenant_id, SystemActor.new(), opts) do
      {:ok, alerts} ->
        Enum.sort_by(alerts, &(&1.state != :open))

      {:error, error} ->
        Logger.error("Guest: reading the alerts of #{system_id} failed: #{inspect(error)}")
        []
    end
  end

  @doc "Who has a part in `system_id`: `[{part, person}]`."
  def people_of(tenant_id, system_id) do
    SystemRole
    |> Ash.Query.filter(external_system_id == ^system_id)
    |> Ash.Query.load(:person)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, roles} ->
        roles
        |> Enum.filter(&(&1.part in @order))
        |> Enum.sort_by(&Enum.find_index(@order, fn part -> part == &1.part end))
        |> Enum.map(&{&1.part, &1.person})

      {:error, error} ->
        Logger.error("Guest: reading the people of #{system_id} failed: #{inspect(error)}")
        []
    end
  end

  @doc """
  What happened lately on the systems the person sees in full and on the
  requests they may read: the newest messages over `days`, `[{label, message}]`.
  """
  def lately(tenant_id, person, requests, days \\ 14, max \\ 8) do
    since = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

    system_messages =
      for {system, part} <- systems(person),
          part in @full,
          message <- messages(tenant_id, {:system, system.id}),
          do: {"On #{system.name}", message}

    request_messages =
      for request <- requests,
          message <- messages(tenant_id, {:intake, request.id}),
          do: {~s(On the request "#{request.title}"), message}

    (system_messages ++ request_messages)
    |> Enum.filter(fn {_, message} -> DateTime.compare(message.said_at, since) == :gt end)
    |> Enum.uniq_by(fn {_, message} -> message.id end)
    |> Enum.sort_by(fn {_, message} -> message.said_at end, {:desc, DateTime})
    |> Enum.take(max)
  end

  @doc "The messages of a request the guest may read, oldest first."
  def messages(tenant_id, subject) do
    case Threads.messages(tenant_id, SystemActor.new(), subject) do
      {:ok, messages} ->
        messages

      {:error, error} ->
        Logger.error(
          "Guest: reading the conversation of #{inspect(subject)} failed: #{inspect(error)}"
        )

        []
    end
  end

  @doc "Adds the person's message to a request they may read."
  def say(tenant_id, person, request, kind, body) do
    Threads.add_message(tenant_id, SystemActor.new(), {:intake, request.id}, %{
      kind: kind,
      body: body,
      author_name: person.name,
      author_person_id: person.id
    })
  end

  @doc """
  The request's answers in words, for "The whole request": `[{label, text}]`
  for each visible field with a plain answer (text, a choice, a date, a
  number). Fields that point at other records are left out.
  """
  def answers(request) do
    case Submissions.version(request) do
      {:ok, version} ->
        for field <- version.fields,
            Form.visible?(field, request.answers || %{}),
            text = answer_text(Map.get(request.answers || %{}, field["key"])),
            text != nil,
            do: {field["label"] || field["key"], text, field["type"] == "long_text"}

      {:error, error} ->
        Logger.error("Guest: reading the form of #{request.id} failed: #{inspect(error)}")
        []
    end
  end

  defp answer_text(value) when is_binary(value), do: blank(value)
  defp answer_text(value) when is_number(value), do: to_string(value)
  defp answer_text(true), do: "Yes"
  defp answer_text(false), do: "No"

  defp answer_text([_ | _] = values) do
    if Enum.all?(values, &is_binary/1), do: Enum.join(values, ", "), else: nil
  end

  defp answer_text(_value), do: nil

  defp yes_time(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> time
      _ -> nil
    end
  end

  defp yes_time(_yes), do: nil

  @doc """
  The person's yes on `request` for `system_id`, which they must decide
  about and which must still wait for it, with an optional note; a message
  on the request says so. The yes is given to the request as it stands
  now (`"at"`, and its newest revision as `"version"`).
  """
  def say_yes(tenant_id, person, request, system_id, note) do
    with %{} <-
           Enum.find(my_asks(request, person), &(&1.system_id == system_id and is_nil(&1.yes))),
         yes = %{
           "by" => person.name,
           "at" => DateTime.to_iso8601(DateTime.utc_now()),
           "note" => blank(note),
           "version" => request.version
         },
         {:ok, request} <-
           Ash.update(request, %{yeses: Map.put(request.yeses || %{}, system_id, yes)},
             action: :plan,
             actor: SystemActor.new(),
             tenant: tenant_id
           ),
         {:ok, _} <- say(tenant_id, person, request, :note, yes_words(request, system_id, note)) do
      {:ok, request}
    else
      nil -> {:error, "This is not waiting for your yes."}
      {:error, error} -> {:error, error}
    end
  end

  defp yes_words(request, system_id, note) do
    name = Enum.find_value(asks(request), "the system", &(&1.system_id == system_id && &1.system))

    case blank(note) do
      nil -> "Yes, go ahead for #{name}."
      note -> "Yes, go ahead for #{name}. #{note}"
    end
  end

  @doc """
  The person's "Not this", as a message on the request with the reason.
  The change stays, and what was built stays as it is.
  """
  def say_no(tenant_id, person, request, reason) do
    if blank(reason) == nil do
      {:error, "Say why, so the team knows what to change."}
    else
      say(
        tenant_id,
        person,
        request,
        :note,
        "Not this: " <> String.trim(reason)
      )
    end
  end

  @doc """
  Starts a request in the guest's own words and sends it to the team: the
  request type they chose, the text kept, the systems the guest picked out
  of their own listed.
  """
  def ask(tenant_id, person, user_id, text, type_id, system_ids) do
    text = String.trim(text || "")
    mine = MapSet.new(systems(person), fn {system, _} -> system.id end)
    picked = Enum.filter(system_ids || [], &MapSet.member?(mine, &1))

    if String.length(text) < 10 do
      {:error, "Write what you need in a sentence or two."}
    else
      with {:ok, type} <- type(tenant_id, type_id),
           {:ok, request} <-
             Ash.create(
               Intake,
               %{
                 title: title_of(text),
                 intake_type_id: type.id,
                 source_text: text,
                 requester_id: user_id,
                 systems: Enum.map(picked, &%{"id" => &1, "role" => "other"})
               },
               action: :ask,
               actor: SystemActor.new(),
               tenant: tenant_id
             ) do
        keep_words(tenant_id, person, request)
        {:ok, request}
      end
    end
  end

  # The guest's words as the request's first message, said by them.
  defp keep_words(tenant_id, person, request) do
    case Threads.add_message(tenant_id, SystemActor.new(), {:intake, request.id}, %{
           kind: :pasted,
           body: request.source_text,
           said_at: request.inserted_at,
           author_name: person.name,
           author_person_id: person.id
         }) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Guest: keeping the words of #{request.id} failed: #{inspect(error)}")
    end
  end

  defp type(tenant_id, type_id) do
    case Enum.find(types(tenant_id), &(&1.id == type_id)) do
      nil -> {:error, "Choose what kind of request it is."}
      type -> {:ok, type}
    end
  end

  @doc "The request types a guest can choose from: the tenant's active ones with a form."
  def types(tenant_id) do
    case Types.list(tenant_id, SystemActor.new()) do
      {:ok, types} ->
        Enum.filter(types, &(&1.current_version > 0))

      {:error, error} ->
        Logger.error("Guest: reading the request types of #{tenant_id} failed: #{inspect(error)}")
        []
    end
  end

  @doc """
  A title from the first sentence of `text`, at most 80 characters, its
  Markdown marks taken off (`AlterneraWeb.Markdown.plain_line/1`).
  """
  def title_of(text) do
    first =
      text
      |> String.split("\n", parts: 2)
      |> hd()
      |> AlterneraWeb.Markdown.plain_line()
      |> String.split(~r/(?<=[.!?])\s/, parts: 2)
      |> hd()

    if String.length(first) > 80, do: String.slice(first, 0, 77) <> "...", else: first
  end

  @doc "The clients whose keys the person handles, by name, each with its plan."
  def clients(tenant_id, person) do
    ClientPart
    |> Ash.Query.filter(person_id == ^person.id and part == :handles_keys)
    |> Ash.Query.load(client: [:usage_plan, :last_used_at])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, parts} ->
        parts
        |> Enum.map(& &1.client)
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&String.downcase(&1.display_name || ""))

      {:error, error} ->
        Logger.error("Guest: reading the clients of #{person.id} failed: #{inspect(error)}")
        []
    end
  end

  @doc "One of the person's clients by id: `{:ok, client}` or `:not_found`."
  def client(tenant_id, person, id) do
    case Enum.find(clients(tenant_id, person), &(&1.id == id)) do
      nil -> :not_found
      client -> {:ok, client}
    end
  end

  @doc "The APIs published at the reverse sites the client signs in at, by name."
  def client_apis(tenant_id, client) do
    query =
      if client.all_reverse_sites,
        do: Ash.Query.filter(ApiDefinition, not is_nil(reverse_site_id)),
        else: Ash.Query.filter(ApiDefinition, reverse_site_id in ^client.reverse_site_ids)

    query
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, apis} ->
        apis

      {:error, error} ->
        Logger.error("Guest: reading the APIs of client #{client.id} failed: #{inspect(error)}")
        []
    end
  end

  defp blank(nil), do: nil
  defp blank(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))
end
