defmodule Alternera.Alerts.Book do
  @moduledoc """
  The operations on alerts that the pages, the MCP tools, the step "Raise
  an alert" and the watcher share (plan 072 phase 6).

  Raising is idempotent per `key` and what the alert is about
  (`Alerts.About`): while an alert with the key is open about the same
  things, raising it again adds an `:again` event and updates its
  summary. A new alert gets the tenant's next `number` (shown
  `ALR-<n>`) under a transaction-scoped advisory lock, and the people told
  (`told_for/3`) are recorded on it with a `:told` event. Sending them mail
  is plan 072 phase 8; until then "told" means listed on the alert and
  shown in their page's alerts.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Alert, AlertEvent, Mail, Rules}
  alias Alternera.Landscape.{ExternalSystem, People, PersonMail}
  alias Alternera.Repo
  alias Alternera.SystemActor

  @why %{
    decides: "Decides about the system",
    looks_after: "Looks after the system",
    is_told: "Is told about the system"
  }

  # ── reading ─────────────────────────────────────────────────────────

  @doc """
  The tenant's alerts, newest first, with their holder. Options: `state`
  (`:open`/`:over`), `about` (a thing's ref, `kind:ref`: the alerts about
  it among other things), `system_id` (as `about: "system:<id>"`), `days`
  (opened in the last n days), `from` and `to` (`DateTime`s: opened in
  that window, either end left open when nil), `key`.
  """
  def list(tenant_id, actor, opts \\ []) do
    about = opts[:about] || (opts[:system_id] && "system:" <> opts[:system_id])

    Alert
    |> filter_state(opts[:state])
    |> filter_about(about)
    |> filter_by(:key, opts[:key])
    |> filter_days(opts[:days])
    |> filter_from(opts[:from])
    |> filter_to(opts[:to])
    |> Ash.Query.sort(opened_at: :desc)
    |> Ash.Query.load([:holder])
    |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp filter_state(query, nil), do: query
  defp filter_state(query, state), do: Ash.Query.filter(query, state == ^state)

  defp filter_about(query, nil), do: query
  defp filter_about(query, ref), do: Ash.Query.filter(query, ^ref in about_refs)

  defp filter_by(query, _field, nil), do: query
  defp filter_by(query, field, value), do: Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^value)

  defp filter_days(query, nil), do: query

  defp filter_days(query, days) do
    since = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    Ash.Query.filter(query, opened_at >= ^since)
  end

  defp filter_from(query, nil), do: query
  defp filter_from(query, %DateTime{} = from), do: Ash.Query.filter(query, opened_at >= ^from)

  defp filter_to(query, nil), do: query
  defp filter_to(query, %DateTime{} = to), do: Ash.Query.filter(query, opened_at <= ^to)

  @doc "One alert by id or by `ALR-<n>`/number, with its holder and events."
  def get(tenant_id, actor, ref) do
    query =
      case number_of(ref) do
        {:ok, number} -> Ash.Query.filter(Alert, number == ^number)
        :error -> Ash.Query.filter(Alert, id == ^ref)
      end

    query
    |> Ash.Query.load([:holder, :events])
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  rescue
    error in [Ash.Error.Invalid, Ecto.Query.CastError] ->
      Logger.warning("Alert #{inspect(ref)} could not be read: #{Exception.message(error)}")
      {:error, :not_found}
  end

  defp number_of(ref) when is_integer(ref), do: {:ok, ref}

  defp number_of(ref) when is_binary(ref) do
    case Regex.run(~r/^(?:ALR-)?(\d{1,9})$/i, String.trim(ref)) do
      [_, digits] -> {:ok, String.to_integer(digits)}
      _ -> :error
    end
  end

  @doc "The alert's label, `ALR-<n>`."
  def label(%Alert{number: number}), do: "ALR-#{number}"

  @doc "The same alert about the same things, earlier: closed alerts with its key, newest first."
  def before(%Alert{} = alert, actor) do
    refs = alert.about_refs

    Alert
    |> Ash.Query.filter(
      about_refs == ^refs and key == ^alert.key and state == :over and id != ^alert.id
    )
    |> Ash.Query.sort(opened_at: :desc)
    |> Ash.Query.limit(10)
    |> Ash.Query.load(:holder)
    |> Ash.read(actor: actor, tenant: alert.tenant_id)
  end

  @doc """
  How many open alerts are about each system, `%{system_id => count}`:
  only the alerts' `about_refs` are read.
  """
  @spec open_by_system(String.t(), term()) ::
          {:ok, %{String.t() => pos_integer()}} | {:error, term()}
  def open_by_system(tenant_id, actor) do
    Alert
    |> Ash.Query.filter(state == :open)
    |> Ash.Query.select([:id, :about_refs])
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, alerts} ->
        {:ok,
         alerts
         |> Enum.flat_map(fn alert ->
           for "system:" <> id <- alert.about_refs || [], uniq: true, do: id
         end)
         |> Enum.frequencies()}

      {:error, _} = error ->
        error
    end
  end

  @doc "How many alerts are open, as `actor` may read them: the Alerts tab's count."
  def open_count(tenant_id, actor) do
    Alert
    |> Ash.Query.filter(state == :open)
    |> Ash.count(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, count} ->
        {:ok, count}

      {:error, error} ->
        Logger.error("Counting the open alerts of #{tenant_id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "How many alerts are open and nobody has, for the header."
  def unattended_count(tenant_id) do
    Alert
    |> Ash.Query.filter(state == :open and is_nil(holder_id))
    |> Ash.count(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error("Counting open alerts failed: #{inspect(error)}")
        0
    end
  end

  @doc "How long an alert lasted, or has lasted so far, in seconds."
  def lasted(%Alert{opened_at: opened, ended_at: ended}) do
    DateTime.diff(ended || DateTime.utc_now(), opened || DateTime.utc_now())
  end

  @doc "Seconds in words: `14 min`, `2 h 5 min`, `3 days`."
  def say_duration(seconds) when seconds < 60, do: "under a minute"
  def say_duration(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min"

  def say_duration(seconds) when seconds < 86_400 do
    case rem(div(seconds, 60), 60) do
      0 -> "#{div(seconds, 3600)} h"
      minutes -> "#{div(seconds, 3600)} h #{minutes} min"
    end
  end

  def say_duration(seconds) do
    case div(seconds, 86_400) do
      1 -> "1 day"
      days -> "#{days} days"
    end
  end

  # ── who is told ─────────────────────────────────────────────────────

  @doc """
  Who hears about an alert about `about` (`Alerts.About` things), as far
  as `tell` (a rule's, `Rules.default_tell/0` keys) takes each part:

    * for each system, the people who decide about it, look after it, or
      are told about it: all who have a login, and those without one when
      they take that alert by mail (`Landscape.PersonMail`) and `tell`
      mails;
    * for a pipeline or an API, the users who have changed it (its
      versions), as looking after it;
    * for a host nobody has named, and when nothing else names anyone, the
      tenant's admins;
    * the people `tell` names in `also`.

  An outside contact of a system is listed with `how` `Not told`: they
  hear only when someone writes to them. Each is `%{"name", "why", "how",
  "person_id", "user_id"}`, with `"part"` for a system's people; `how` is
  `In Alternera` for someone with a login, `Mail` for a person without
  one. `Alerts.Mail` mails each person with a `person_id`, login or not,
  as they chose, when mail to people is licensed.
  """
  def told_for(tenant_id, about, tell \\ %{}) do
    tell = Map.merge(Rules.default_tell(), tell || %{})
    parts = for {part, _} <- @why, tell[to_string(part)] != false, do: part

    {told, outside} =
      Enum.reduce(about, {[], []}, fn thing, {told, outside} ->
        {more, more_outside} = told_by(tenant_id, thing, parts, tell)
        {told ++ more, outside ++ more_outside}
      end)

    told = told ++ also(tenant_id, tell["also"])

    told =
      if About.unnamed_host?(about),
        do: told ++ admins(tenant_id),
        else: told

    told =
      told
      |> Enum.uniq_by(&(&1["person_id"] || &1["user_id"]))
      |> Enum.reject(&(&1["how"] == "Mail" and tell["mail"] == false))

    ids = MapSet.new(told, &(&1["person_id"] || &1["user_id"]))

    told ++
      Enum.reject(Enum.uniq_by(outside, & &1["person_id"]), &MapSet.member?(ids, &1["person_id"]))
  end

  defp told_by(tenant_id, %{"kind" => "system", "ref" => id, "name" => name}, parts, _tell) do
    case People.roles_of(%ExternalSystem{id: id, tenant_id: tenant_id}, SystemActor.new()) do
      {:ok, roles} ->
        told =
          for role <- roles,
              role.part in parts,
              heard?(role.person, role.part),
              do:
                Map.put(
                  person_told(role.person, why(role.part, name)),
                  "part",
                  to_string(role.part)
                )

        outside =
          for %{part: :outside_contact} = role <- roles,
              do:
                Map.merge(person_told(role.person, "Outside contact for #{name}"), %{
                  "how" => "Not told"
                })

        {told, outside}

      {:error, error} ->
        Logger.error("Reading who is told about system #{id} failed: #{inspect(error)}")
        {[], []}
    end
  end

  defp told_by(tenant_id, %{"kind" => kind, "ref" => id, "name" => name}, parts, _tell)
       when kind in ["pipeline", "api"] do
    if :looks_after in parts,
      do:
        {changed_by(tenant_id, kind, id, "Looks after the #{About.kind_word(kind)} #{name}"), []},
      else: {[], []}
  end

  defp told_by(_tenant_id, _thing, _parts, _tell), do: {[], []}

  # Someone with a login sees the alert when they sign in, whatever they
  # are sent by mail; someone without one hears of it only by mail.
  defp heard?(%{user_id: user_id}, _part) when not is_nil(user_id), do: true

  defp heard?(person, part) do
    kind = if part == :is_told, do: :alert_told, else: :alert_decided
    PersonMail.timing(person, kind) != :off
  end

  defp why(:decides, name), do: "Decides about #{name}"
  defp why(:looks_after, name), do: "Looks after #{name}"
  defp why(:is_told, name), do: "Is told about #{name}"

  defp person_told(person, why) do
    %{
      "name" => person.name,
      "why" => why,
      "how" => if(person.user_id, do: "In Alternera", else: "Mail"),
      "person_id" => person.id,
      "user_id" => person.user_id
    }
  end

  # The users who have saved a version of the pipeline or API.
  defp changed_by(tenant_id, kind, id, why) do
    table = if kind == "pipeline", do: "pipelines_versions", else: "api_definitions_versions"

    sql = """
    SELECT DISTINCT u.id, u.name
    FROM #{table} v JOIN users u ON u.id = v.user_id
    WHERE v.version_source_id = $1
    """

    with {:ok, uuid} <- Ecto.UUID.dump(id),
         {:ok, %{rows: rows}} <- Repo.query(sql, [uuid]) do
      Enum.map(rows, fn [user_id, name] -> user_told(user_id, name, why) end)
    else
      :error ->
        []

      {:error, error} ->
        Logger.error(
          "Reading who looks after #{kind} #{id} in #{tenant_id} failed: #{inspect(error)}"
        )

        []
    end
  end

  # The tenant's admins: told about a host nobody has named, and when
  # nobody else is.
  defp admins(tenant_id) do
    sql = """
    SELECT u.id, u.name
    FROM user_tenant_memberships m JOIN users u ON u.id = m.user_id
    WHERE m.tenant_id = $1 AND m.role = 'tenant_admin' AND m.disabled = false
    """

    case Repo.query(sql, [Ecto.UUID.dump!(tenant_id)]) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [user_id, name] ->
          user_told(user_id, name, "Admin of Alternera")
        end)

      {:error, error} ->
        Logger.error("Reading the admins of #{tenant_id} to tell failed: #{inspect(error)}")
        []
    end
  end

  # A user's row (a raw id and a name) as one who is told.
  defp user_told(raw_id, name, why) do
    id = Ecto.UUID.load!(raw_id)

    %{
      "name" => MemberName.shown(%{id: id, name: name}),
      "why" => why,
      "how" => "In Alternera",
      "person_id" => nil,
      "user_id" => id
    }
  end

  defp also(_tenant_id, ids) when ids in [nil, []], do: []

  defp also(tenant_id, ids) do
    Enum.flat_map(ids, fn id ->
      case People.get(tenant_id, SystemActor.new(), id) do
        {:ok, %{} = person} ->
          [person_told(person, "Named in the rule")]

        {:ok, nil} ->
          []

        {:error, error} ->
          Logger.error("Reading person #{id} to tell failed: #{inspect(error)}")
          []
      end
    end)
  end

  # ── raising and ending ──────────────────────────────────────────────

  @doc """
  Raises an alert about `about` (a list of `Alerts.About` things, at least
  one; the first is what the alert is mainly about), or raises again the
  open one with the same key that is about that first thing, adding the
  things it was not yet about. `attrs`: `title`, `summary`, `key` (defaults to the title),
  `raised_by_kind`, `raised_by`, `rule`, `closes_when`, `data`, `detail`
  (the event's detail line). Returns `{:ok, alert, :new | :again}`.
  """
  def raise_alert(tenant_id, [_ | _] = about, actor, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    key = present(attrs["key"]) || attrs["title"]
    about = About.distinct(about)

    case open_with_key(tenant_id, About.ref(hd(about)), key) do
      {:ok, %Alert{} = alert} -> again(alert, actor, attrs, about)
      {:ok, nil} -> create(tenant_id, about, actor, Map.put(attrs, "key", key))
      {:error, error} -> {:error, error}
    end
  end

  # The open alert with `key` whose first thing is `first` (a ref).
  defp open_with_key(tenant_id, first, key) do
    Alert
    |> Ash.Query.filter(^first in about_refs and key == ^key and state == :open)
    |> Ash.Query.sort(opened_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
  end

  defp again(alert, actor, attrs, about) do
    merged = About.distinct(alert.about ++ about)

    changes =
      %{}
      |> put_present(:summary, attrs["summary"])
      |> put_present(:data, attrs["data"])
      |> then(
        &if(length(merged) > length(alert.about),
          do: Map.merge(&1, %{about: merged, about_refs: About.refs(merged)}),
          else: &1
        )
      )

    with {:ok, alert} <-
           Ash.update(alert, changes, action: :seen_again, actor: actor, tenant: alert.tenant_id),
         {:ok, _} <-
           event(alert, actor, :again, attrs["again_text"] || "Raised again.", attrs["detail"]) do
      {:ok, alert, :again}
    end
  end

  defp create(tenant_id, about, actor, attrs) do
    told = told_for(tenant_id, about, attrs["tell"])

    fields =
      attrs
      |> Map.take(~w(title summary key raised_by_kind raised_by rule closes_when data urgency))
      |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
      |> Map.merge(%{about: about, about_refs: About.refs(about)})
      |> Map.put(
        :told,
        Enum.map(told, &Map.put(&1, "at", DateTime.to_iso8601(DateTime.utc_now())))
      )

    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["alerts:" <> tenant_id])
      number = next_number(tenant_id)

      with {:ok, alert} <-
             Ash.create(Alert, Map.put(fields, :number, number),
               action: :raise,
               actor: actor,
               tenant: tenant_id
             ),
           {:ok, _} <- event(alert, actor, :raised, raised_text(alert), attrs["detail"]),
           {:ok, _} <- told_event(alert, actor, told) do
        alert
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, alert} ->
        Phoenix.PubSub.broadcast(Alternera.PubSub, topic(alert.tenant_id), {:alert, alert.id})
        mail(alert, told, attrs)
        {:ok, alert, :new}

      {:error, error} ->
        Logger.error(
          "Raising an alert about #{About.words(about)} in #{tenant_id} failed: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp mail(%Alert{urgency: :low} = alert, told, _attrs) do
    if Enum.any?(told, &(&1["how"] == "Mail")),
      do: event(alert, SystemActor.new(), :note, "Not mailed: the alert is of low urgency.", nil)

    :ok
  end

  defp mail(alert, told, %{"quiet" => true}) do
    if Enum.any?(told, &(&1["how"] == "Mail")),
      do:
        event(
          alert,
          SystemActor.new(),
          :note,
          "Not mailed: raised in the rule's quiet hours.",
          nil
        )

    :ok
  end

  defp mail(alert, told, _attrs), do: Mail.tell(alert, told)

  defp next_number(tenant_id) do
    %{rows: [[n]]} =
      Repo.query!(
        "SELECT COALESCE(MAX(number), 0) + 1 FROM alerts WHERE tenant_id = $1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    n
  end

  defp raised_text(%Alert{raised_by_kind: :watch}), do: "Alternera's watching raised this alert."

  defp raised_text(%Alert{raised_by_kind: :pipeline, raised_by: name}),
    do: "#{name} raised this alert with its step \"Raise an alert\"."

  defp raised_text(%Alert{raised_by_kind: :assistant}), do: "The assistant raised this alert."
  defp raised_text(%Alert{raised_by: by}) when is_binary(by), do: "#{by} raised this alert."
  defp raised_text(_alert), do: "Raised by hand."

  defp told_event(_alert, _actor, []), do: {:ok, nil}

  defp told_event(alert, actor, told) do
    case Enum.reject(told, &(&1["how"] == "Not told")) do
      [] ->
        {:ok, nil}

      told ->
        names = told |> Enum.map(& &1["name"]) |> join_names()

        event(
          alert,
          actor,
          :told,
          "#{names} #{if length(told) == 1, do: "was", else: "were"} told.",
          told
          |> Enum.map(& &1["why"])
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.join("; ")
        )
    end
  end

  @doc "Joins names as `A, B and C`."
  def join_names([one]), do: one
  def join_names(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  @doc """
  Ends the open alert with `key` about `about`, if there is one: how a
  watched alert and a pipeline's close by themselves.
  """
  def end_by_key(tenant_id, [first | _], key, how) do
    case open_with_key(tenant_id, About.ref(first), key) do
      {:ok, %Alert{} = alert} -> end_alert(alert, SystemActor.new(), how)
      {:ok, nil} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Keeps a raised alert's figures current while its condition lasts,
  without an event: `summary` and `data`, and `last_seen_at` now.
  """
  def seen(%Alert{} = alert, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    changes = %{} |> put_present(:summary, attrs["summary"]) |> put_present(:data, attrs["data"])

    case Ash.update(alert, changes,
           action: :seen_again,
           actor: SystemActor.new(),
           tenant: alert.tenant_id
         ) do
      {:ok, alert} ->
        {:ok, alert}

      {:error, error} ->
        Logger.error("Updating alert #{alert.id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "The tenant's open alerts raised by watching (its rules and own rules)."
  def open_watched(tenant_id) do
    Alert
    |> Ash.Query.filter(state == :open and raised_by_kind == :watch)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, alerts} ->
        {:ok, alerts}

      {:error, error} ->
        Logger.error("Reading the open watched alerts of #{tenant_id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Ends an alert, saying how."
  def end_alert(%Alert{} = alert, actor, how) do
    with {:ok, alert} <-
           Ash.update(alert, %{ended_how: how},
             action: :end,
             actor: actor,
             tenant: alert.tenant_id
           ),
         {:ok, _} <- event(alert, actor, :over, how, nil) do
      broadcast(alert)
      Mail.over(alert)
      {:ok, alert}
    else
      {:error, error} ->
        Logger.error("Ending alert #{alert.id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc "Opens an alert that is over again."
  def reopen(%Alert{} = alert, actor) do
    with {:ok, alert} <-
           Ash.update(alert, %{}, action: :reopen, actor: actor, tenant: alert.tenant_id),
         {:ok, _} <- event(alert, actor, :reopened, "Opened again by #{who(actor)}.", nil) do
      broadcast(alert)
      {:ok, alert}
    end
  end

  @doc "Takes the alert for `user` (nil gives it back: nobody has it)."
  def take(%Alert{} = alert, actor, user) do
    text =
      if user, do: "#{who(user)} has it.", else: "#{who(actor)} gave it back: nobody has it now."

    with {:ok, alert} <-
           Ash.update(alert, %{holder_id: user && user.id},
             action: :take,
             actor: actor,
             tenant: alert.tenant_id
           ),
         {:ok, _} <- event(alert, actor, :taken, text, nil) do
      broadcast(alert)
      {:ok, alert}
    end
  end

  @doc "Keeps the alert quiet for `minutes`: no reminders until then."
  def quiet(%Alert{} = alert, actor, minutes) when is_integer(minutes) and minutes > 0 do
    until = DateTime.add(DateTime.utc_now(), minutes * 60, :second)

    with {:ok, alert} <-
           Ash.update(alert, %{quiet_until: until},
             action: :quiet,
             actor: actor,
             tenant: alert.tenant_id
           ),
         {:ok, _} <-
           event(
             alert,
             actor,
             :quiet,
             "Quiet for #{say_duration(minutes * 60)}, set by #{who(actor)}.",
             nil
           ) do
      broadcast(alert)
      {:ok, alert}
    end
  end

  @doc "Adds a line to the alert's timeline."
  def note(%Alert{} = alert, actor, text, detail \\ nil),
    do: event(alert, actor, :note, text, detail)

  @doc "Records on the alert that a task was made from it."
  def tasked(%Alert{} = alert, actor, title),
    do: event(alert, actor, :task, "Made a task: #{title}.", nil)

  defp event(alert, actor, kind, text, detail) do
    Ash.create(
      AlertEvent,
      %{alert_id: alert.id, kind: kind, text: String.slice(text, 0, 2000), detail: detail},
      actor: actor,
      tenant: alert.tenant_id
    )
    |> case do
      {:ok, event} ->
        {:ok, event}

      {:error, error} ->
        Logger.error("Adding an event to alert #{alert.id} failed: #{inspect(error)}")
        {:error, error}
    end
  end

  defp who(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp who(_actor), do: "Alternera"

  # ── pubsub ──────────────────────────────────────────────────────────

  @doc "The topic a tenant's alert changes are broadcast on."
  def topic(tenant_id), do: "alerts:" <> tenant_id

  defp broadcast(alert),
    do: Phoenix.PubSub.broadcast(Alternera.PubSub, topic(alert.tenant_id), {:alert, alert.id})

  defp present(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp present(_value), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
