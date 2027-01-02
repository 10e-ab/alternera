defmodule Alternera.Proxy.DatabaseHealth.OutageMail do
  @moduledoc """
  Mails to the installation's administrators when the database goes offline or
  cannot save, when a spool is nearly full, and when it is over. An alert
  cannot tell of it: alerts are in the database.

  When a mail is due is `OutageMail.Rules`'s to say. One is sent for the
  installation and not one for each node: of the nodes that run this process
  the first by name looks, every ten seconds, at all of them, and sends. It
  tells the others what it has sent, and each keeps that in a file, so that
  neither another node's turn nor a restart sends it again.

  The mail server's settings and the addresses are those last read from the
  database, and a node that has read none does not send. A mail that cannot be sent is logged and not tried again.
  """

  use GenServer

  require Logger

  import Swoosh.Email

  alias Alternera.DatabaseOfflineMode
  alias Alternera.Email
  alias Alternera.EndpointConfig
  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Nodes
  alias Alternera.Proxy.DatabaseHealth.OutageMail.Rules
  alias Alternera.Proxy.NodeSnapshot.Expiring
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.SystemSettings

  @topic "proxy:outage_mail"
  @scope :alternera_outage_mail
  @group :outage_mail
  @look_ms 10_000
  @settings_ms 60_000
  @what "which mails about the database were sent"

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The process group of the nodes that may send: its own scope of `:pg`."
  @spec group_child() :: Supervisor.child_spec()
  def group_child, do: %{id: __MODULE__.Group, start: {:pg, :start_link, [@scope]}}

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    path = SealedTerm.path(InstanceIdentity.id(), "mails")
    # Made first: it loads the module whose atoms the file has, and reading
    # creates none.
    new = Rules.new(DateTime.utc_now())

    state = %{
      path: path,
      rules: SealedTerm.read(path, @what) || new,
      settings: nil,
      settings_at: nil,
      look_ms: Keyword.get(opts, :look_ms, @look_ms)
    }

    {:ok, again(state)}
  end

  @impl true
  def handle_info(:look, state) do
    state = if DatabaseOfflineMode.enabled?(), do: state |> read_settings() |> look(), else: state
    {:noreply, again(state)}
  end

  def handle_info({:rules, origin, _sealed}, state) when origin == node(), do: {:noreply, state}

  def handle_info({:rules, origin, sealed}, state) do
    case SealedTerm.unseal(sealed) do
      {:ok, rules} ->
        SealedTerm.save(state.path, rules, @what)
        {:noreply, %{state | rules: rules}}

      {:error, reason} ->
        Logger.error("[OutageMail] could not read what #{origin} has sent: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  def handle_info(message, state) do
    Logger.warning("[OutageMail] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  defp again(state) do
    Process.send_after(self(), :look, state.look_ms)
    state
  end

  # Read while the database is there, for when it is not.
  defp read_settings(state) do
    now = System.monotonic_time(:millisecond)
    due? = state.settings_at == nil or now - state.settings_at >= @settings_ms

    if due? and DatabaseHealth.readable?() do
      settings = SystemSettings.email()
      # A read that failed says that mail is off.
      if DatabaseHealth.readable?(), do: may_send(state, settings, now), else: state
    else
      state
    end
  end

  defp may_send(state, settings, now) do
    if state.settings == nil, do: :ok = :pg.join(@scope, @group, self())
    %{state | settings: settings, settings_at: now}
  end

  defp look(state) do
    if sends?() do
      nodes = for %{node: _} = node <- Nodes.all(), do: node
      {rules, mails} = Rules.look(state.rules, worst(nodes), fullest(nodes), DateTime.utc_now())

      if rules != state.rules do
        SealedTerm.save(state.path, rules, @what)
        tell_others(rules)
      end

      Enum.each(mails, &send_mail(&1, rules, nodes, state.settings))
      %{state | rules: rules}
    else
      state
    end
  end

  defp sends? do
    first = @scope |> :pg.get_members(@group) |> Enum.map(&node/1) |> Enum.min(fn -> nil end)
    first == node()
  end

  # A node that alone has lost the database is an outage too.
  defp worst(nodes) do
    states = Enum.map(nodes, & &1.database.state)
    Enum.find([:offline, :cannot_save], :online, &(&1 in states))
  end

  defp fullest(nodes) do
    nodes
    |> Enum.map(fn %{spool: spool} ->
      if spool.max_bytes > 0, do: 100 * spool.bytes / spool.max_bytes, else: 0
    end)
    |> Enum.max(fn -> 0 end)
  end

  defp tell_others(rules) do
    message = {:rules, node(), SealedTerm.seal(rules)}

    with {:error, reason} <- Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, message),
         do: Logger.error("[OutageMail] could not tell the other nodes: #{inspect(reason)}")
  end

  # -- the mail ----------------------------------------------------------------

  defp send_mail(mail, rules, nodes, settings) do
    addresses = SignInCopy.administrators()

    cond do
      not SystemSettings.email_enabled?(settings) ->
        Logger.warning("[OutageMail] #{mail.kind} is not mailed: e-mail is off")

      addresses == [] ->
        Logger.warning("[OutageMail] #{mail.kind} is not mailed: there is no administrator")

      true ->
        ending = if mail.kind in [:offline, :cannot_save], do: Expiring.soon(), else: []
        {subject, text} = written(mail, rules, nodes, ending)
        for address <- addresses, do: deliver(address, subject, text, settings)
    end
  end

  # One each, so that one address that is refused stops no other. In a task: a
  # mail server that does not answer holds up nothing here.
  defp deliver(address, subject, text, settings) do
    email =
      new()
      |> from(Email.sender(settings))
      |> to(address)
      |> subject(subject)
      |> text_body(text)

    # A failure is logged by `Email.deliver/2`.
    case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
           Email.deliver(email, settings)
         end) do
      {:ok, _pid} -> :ok
      other -> Logger.error("[OutageMail] could not send #{inspect(subject)}: #{inspect(other)}")
    end
  end

  @doc "The subject and the text of a mail. `ending` are the certificates it is to name."
  @spec written(Rules.mail(), Rules.t(), [Nodes.state()], [Expiring.certificate()]) ::
          {String.t(), String.t()}
  def written(mail, rules, nodes, ending \\ []) do
    {subject, paragraphs} = said(mail.kind, mail, rules, nodes)

    text =
      (paragraphs ++ [held_back(mail), where(nodes, mail.kind), certificates(ending), link()])
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("\n\n")

    {"Alternera: " <> subject, text <> "\n"}
  end

  defp said(:offline, mail, _rules, nodes) do
    declared = Enum.find_value(nodes, & &1.database.declared)

    first =
      if declared,
        do: "#{declared.by} declared the database offline at #{at(declared.at)}.",
        else: "Alternera has had no answer from the database since #{at(mail.away_since)}."

    {"the database is offline",
     [
       first,
       "Traffic goes on, and clients still sign in. Nothing can be changed until the database is back."
     ]}
  end

  defp said(:cannot_save, mail, _rules, _nodes) do
    {"the database cannot save",
     [
       "The database answers, but has taken no changes since #{at(mail.away_since)}. " <>
         "Its disk may be full, or it may be a standby server.",
       "Traffic goes on. Everything can be looked at, but no changes can be saved."
     ]}
  end

  defp said(:back, mail, rules, _nodes) do
    {"the database is back",
     [
       "The database is back since #{at(rules.since)}. It was away for #{lasted(mail.away_since, rules.since)}.",
       "What was saved to disk meanwhile is now being stored in the database. " <>
         "A notification in Alternera says when that is done, and what could not be recorded."
     ]}
  end

  defp said(:spool, _mail, _rules, _nodes) do
    {"the disk space for recordings is nearly used up",
     [
       "While the database is away, recordings are saved to disk, and over 80 % of the space they may use is taken.",
       "When it is full, each tenant's own choice decides whether its traffic goes on unrecorded or is refused."
     ]}
  end

  defp said(:unstable, _mail, rules, _nodes) do
    {"the database is unstable",
     [
       "The database has gone away or come back #{length(rules.changes)} times within the last hour. " <>
         "Right now it is #{state(rules.seen)}.",
       "There will be one mail an hour about this until it has been the same for an hour."
     ]}
  end

  defp said(:steady, _mail, rules, _nodes) do
    {"the database is steady again",
     ["The database has been #{state(rules.seen)} for an hour, since #{at(rules.since)}."]}
  end

  defp state(:online), do: "online"
  defp state(:offline), do: "offline"
  defp state(:cannot_save), do: "read-only"

  defp held_back(%{held_back: 0}), do: nil
  defp held_back(%{held_back: 1}), do: "This also happened once more within the hour before."

  defp held_back(%{held_back: count}),
    do: "This also happened #{count} more times within the hour before."

  # Which nodes, when it is not all of them.
  defp where(nodes, kind) when kind in [:offline, :cannot_save] do
    away = for node <- nodes, node.database.state != :online, do: node.node

    if length(away) < length(nodes),
      do: "It is so on #{Enum.join(away, ", ")}. The other nodes reach the database."
  end

  defp where(_nodes, _kind), do: nil

  # A mail is read on a phone: the first ten, and how many more.
  defp certificates([]), do: nil

  defp certificates(ending) do
    {named, more} = Enum.split(ending, 10)
    more = if more == [], do: [], else: ["- and #{length(more)} more"]

    lines =
      for %{name: name, tenant: tenant, ends_at: ends_at} <- named,
          do: "- #{name}#{if tenant, do: " (#{tenant})"}: #{at(ends_at)}"

    Enum.join(
      [
        "No certificate can be renewed until the database is back. " <>
          "These end within #{Expiring.days()} days, or ended in the last #{Expiring.ended_days()}:"
        | lines ++ more
      ],
      "\n"
    )
  end

  defp link, do: "See what works now: #{EndpointConfig.url()}/database-outage"

  defp at(time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M UTC")

  defp lasted(from, to) do
    minutes = max(div(DateTime.diff(to, from), 60), 1)

    case {div(minutes, 60), rem(minutes, 60)} do
      {0, 1} -> "1 minute"
      {0, minutes} -> "#{minutes} minutes"
      {hours, minutes} -> "#{hours} h #{minutes} min"
    end
  end
end
