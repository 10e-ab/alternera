defmodule Alternera.Alerts.SolvedBefore do
  @moduledoc """
  "Solved before", the knowledge base for alerts (plan 072 phase 7):
  reading, writing, drafting and checking entries (`Alerts.Entry`), the
  entries an alert shows, and what they did for the time until an alert
  was over.

  The assistant drafts: a new entry from an alert that is over
  (`draft/3` with no `entry`), or additions to an entry (`draft/3` with
  one), each addition a section and its text. A person checks: takes or
  leaves each addition (`take_addition/4`, `leave_addition/3`) and
  publishes (`publish/2`), or discards the draft. A draft that is a new
  entry is discarded by deleting it; a published entry keeps its words and
  loses its additions.

  An alert shows the entries on a system it is about whose `shows_on` holds its key
  first, then the entries whose words share the most with it, on any
  system (`for_alert/3`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{About, Alert, Book, Entry, Rules}
  alias Alternera.Repo

  @sections Entry.sections()
  @section_names %{
    "recognise" => "How to recognise it",
    "why" => "Why it happens",
    "todo" => "What to do",
    "not_to_do" => "What not to do",
    "over_when" => "How you know it is over"
  }

  @doc "The five sections as `{field, title}`, in page order."
  def sections, do: Enum.map(@sections, &{&1, @section_names[to_string(&1)]})

  @doc "A section's title."
  def section_name(section), do: Map.get(@section_names, to_string(section), to_string(section))

  @doc "`KB-<n>`."
  def label(%Entry{number: number}), do: "KB-#{number}"

  # --- Reading --------------------------------------------------------

  @doc """
  The tenant's entries, published and drafted, newest change first.
  `query:` keeps those whose words hold every word given; `system_id:`
  those of one system.
  """
  def list(tenant_id, actor, opts \\ []) do
    Entry
    |> Ash.Query.load([:system, :checked_by, :from_alert])
    |> Ash.Query.sort(updated_at: :desc)
    |> then(
      &if(opts[:system_id], do: Ash.Query.filter(&1, system_id == ^opts[:system_id]), else: &1)
    )
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, entries} ->
        {:ok, Enum.filter(entries, &matches?(&1, opts[:query]))}

      {:error, error} ->
        Logger.error(
          "Failed to read the Solved before entries of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc "Whether an entry's words hold every word of the query."
  def matches?(_entry, query) when query in [nil, ""], do: true

  def matches?(%Entry{} = entry, query) do
    text = entry |> words_of() |> String.downcase()

    query
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.all?(&String.contains?(text, &1))
  end

  defp words_of(entry) do
    system = if match?(%{name: _}, entry.system), do: entry.system.name, else: ""

    [entry.title, entry.summary, system | Enum.map(@sections, &Map.get(entry, &1))]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @doc "One entry, by id, `KB-<n>` or number."
  def get(tenant_id, actor, ref) do
    query =
      case number_of(ref) do
        {:ok, number} -> Ash.Query.filter(Entry, number == ^number)
        :error -> Ash.Query.filter(Entry, id == ^ref)
      end

    query
    |> Ash.Query.load([:system, :checked_by, :written_by, :from_alert])
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      {:ok, entry} -> {:ok, entry}
      {:error, %Ash.Error.Invalid{}} -> {:error, :not_found}
      {:error, error} -> log_error("read entry #{inspect(ref)}", error)
    end
  end

  defp number_of(ref) when is_integer(ref), do: {:ok, ref}

  defp number_of(ref) when is_binary(ref) do
    case Integer.parse(String.replace_prefix(String.upcase(ref), "KB-", "")) do
      {number, ""} -> {:ok, number}
      _ -> :error
    end
  end

  # --- Writing --------------------------------------------------------

  @doc """
  Writes an entry. `state: :published` publishes it at once (a person
  wrote it, so it is checked); otherwise it is a draft.
  """
  def write(tenant_id, actor, attrs) do
    attrs =
      attrs
      |> atomize()
      |> Map.put(:history, [history("Written by #{who(actor)}.", "Written by hand")])

    publish? = Map.get(attrs, :state) in [:published, "published"]

    with {:ok, entry} <- create(tenant_id, actor, Map.delete(attrs, :state)) do
      if publish?, do: publish(entry, actor), else: {:ok, entry}
    end
  end

  @doc "Changes an entry's words, system or where it shows."
  def edit(%Entry{} = entry, actor, attrs) do
    attrs = atomize(attrs)

    entry
    |> Ash.Changeset.for_update(
      :edit,
      Map.put(
        attrs,
        :history,
        entry.history ++ [history("#{who(actor)} edited it.", "Edited by hand")]
      ),
      actor: actor,
      tenant: entry.tenant_id
    )
    |> Ash.update()
    |> logged("edit #{label(entry)}")
  end

  @doc """
  The assistant's draft. Without `entry` it writes a new drafted entry
  from `attrs` (`title`, `system_id`, the sections, `shows_on`,
  `from_alert_id`); with one it adds `additions` (`%{"section", "text",
  "source"}`) to it, left for a person to take or leave.
  """
  def draft(tenant_id, actor, %{entry: %Entry{} = entry} = attrs) do
    additions =
      attrs
      |> Map.get(:additions, [])
      |> Enum.map(fn addition ->
        addition = Map.new(addition, fn {key, value} -> {to_string(key), value} end)
        Map.put(addition, "id", Ecto.UUID.generate())
      end)

    entry
    |> Ash.Changeset.for_update(
      :edit,
      %{
        additions: entry.additions ++ additions,
        from_alert_id: attrs[:from_alert_id] || entry.from_alert_id,
        history:
          entry.history ++
            [
              history(
                attrs[:note] || "The assistant proposed #{count(additions, "addition")}.",
                "Drafted"
              )
            ]
      },
      actor: actor,
      tenant: tenant_id
    )
    |> Ash.update()
    |> logged("add a draft to #{label(entry)}")
  end

  def draft(tenant_id, actor, attrs) do
    attrs =
      attrs
      |> atomize()
      |> Map.merge(%{
        drafted: true,
        history: [history(attrs[:note] || "The assistant drafted the entry.", "Drafted")]
      })

    create(tenant_id, actor, attrs)
  end

  defp create(tenant_id, actor, attrs) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["kb:" <> tenant_id])

      %{rows: [[number]]} =
        Repo.query!(
          "SELECT COALESCE(MAX(number), 0) + 1 FROM alert_entries WHERE tenant_id = $1",
          [
            Ecto.UUID.dump!(tenant_id)
          ]
        )

      Entry
      |> Ash.Changeset.for_create(:write, Map.put(attrs, :number, number),
        actor: actor,
        tenant: tenant_id
      )
      |> Ash.create()
      |> case do
        {:ok, entry} -> entry
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> logged("write an entry")
  end

  @doc "A person checked it: publish, with what they took noted."
  def publish(%Entry{} = entry, actor, note \\ nil) do
    text =
      note ||
        if(entry.state == :draft,
          do: "#{who(actor)} checked it and published.",
          else: "#{who(actor)} published it again."
        )

    entry
    |> Ash.Changeset.for_update(
      :publish,
      %{additions: [], history: entry.history ++ [history(text, "Checked")]},
      actor: actor,
      tenant: entry.tenant_id
    )
    |> Ash.update()
    |> logged("publish #{label(entry)}")
  end

  @doc "Takes an addition into its section, as its text or as edited."
  def take_addition(%Entry{} = entry, actor, id, text \\ nil) do
    case Enum.find(entry.additions, &(&1["id"] == id)) do
      nil ->
        {:error, :not_found}

      addition ->
        section = String.to_existing_atom(addition["section"])
        text = text || addition["text"]
        current = Map.get(entry, section)
        joined = if current in [nil, ""], do: text, else: current <> "\n" <> text

        entry
        |> Ash.Changeset.for_update(
          :edit,
          Map.merge(%{section => joined}, without_addition(entry, actor, id)),
          actor: actor,
          tenant: entry.tenant_id
        )
        |> Ash.update()
        |> logged("take an addition into #{label(entry)}")
    end
  end

  @doc "Leaves an addition out."
  def leave_addition(%Entry{} = entry, actor, id) do
    entry
    |> Ash.Changeset.for_update(:edit, without_addition(entry, actor, id),
      actor: actor,
      tenant: entry.tenant_id
    )
    |> Ash.update()
    |> logged("leave an addition out of #{label(entry)}")
  end

  # The last addition of a published entry checked is the entry checked.
  defp without_addition(entry, actor, id) do
    rest = Enum.reject(entry.additions, &(&1["id"] == id))

    if rest == [] and entry.state == :published,
      do: %{
        additions: [],
        history:
          entry.history ++
            [history("#{who(actor)} checked the assistant's additions.", "Drafted, then checked")]
      },
      else: %{additions: rest}
  end

  @doc """
  Discards the draft: a drafted new entry is deleted (as the system,
  since deleting is otherwise a tenant admin's); a published one loses its
  additions.
  """
  def discard(%Entry{state: :draft} = entry, _actor) do
    case Ash.destroy(entry, actor: Alternera.SystemActor.new(), tenant: entry.tenant_id) do
      :ok -> {:ok, :deleted}
      {:error, error} -> log_error("discard #{label(entry)}", error)
    end
  end

  def discard(%Entry{} = entry, actor) do
    entry
    |> Ash.Changeset.for_update(:edit, %{additions: []}, actor: actor, tenant: entry.tenant_id)
    |> Ash.update()
    |> logged("discard the additions of #{label(entry)}")
  end

  # --- On an alert ----------------------------------------------------

  @doc """
  The entries an alert shows: `{linked, close}`. `linked` are the
  published entries on a system the alert is about that show on its key; `close` the
  other published ones sharing at least two of its words, best first, at
  most three.
  """
  def for_alert(%Alert{} = alert, actor, entries \\ nil) do
    entries =
      case entries do
        nil ->
          case list(alert.tenant_id, actor) do
            {:ok, entries} -> entries
            {:error, _error} -> []
          end

        entries ->
          entries
      end

    published = Enum.filter(entries, &(&1.state == :published))
    systems = About.system_ids(alert.about)

    {linked, rest} =
      Enum.split_with(published, &(&1.system_id in systems and alert.key in &1.shows_on))

    alert_words = significant(alert.title <> " " <> (alert.summary || ""))

    close =
      rest
      |> Enum.map(&{&1, MapSet.size(MapSet.intersection(alert_words, significant(words_of(&1))))})
      |> Enum.filter(fn {_entry, shared} -> shared >= 2 end)
      |> Enum.sort_by(fn {entry, shared} -> {-shared, entry.system_id not in systems} end)
      |> Enum.take(3)
      |> Enum.map(&elem(&1, 0))

    {linked, close}
  end

  @small ~w(the a an and or of to on in is are not was were it its for with from by at this that be as has have every all any)
  defp significant(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.reject(&(&1 in @small or String.length(&1) < 3))
    |> MapSet.new()
  end

  @doc """
  Records that an entry was shown on an alert and whether it helped
  (`true`, `false`), replacing what was said before for that alert. An
  entry that helped on an alert about its system starts showing on that
  alert's key.
  """
  def record_use(%Entry{} = entry, actor, %Alert{} = alert, helped) do
    use = %{
      "alert_id" => alert.id,
      "label" => Book.label(alert),
      "title" => alert.title,
      "opened_at" => DateTime.to_iso8601(alert.opened_at),
      "helped" => helped,
      "who" => who(actor)
    }

    uses = Enum.reject(entry.uses, &(&1["alert_id"] == alert.id)) ++ [use]

    shows_on =
      if helped and entry.system_id in About.system_ids(alert.about) and
           alert.key not in entry.shows_on,
         do: entry.shows_on ++ [alert.key],
         else: entry.shows_on

    with {:ok, entry} <-
           entry
           |> Ash.Changeset.for_update(:record_use, %{uses: uses},
             actor: actor,
             tenant: entry.tenant_id
           )
           |> Ash.update()
           |> logged("record a use of #{label(entry)}"),
         {:ok, entry} <- maybe_show_on(entry, actor, shows_on) do
      Book.note(
        alert,
        actor,
        "#{who(actor)} said the entry #{label(entry)} #{if helped, do: "helped", else: "was not this"}."
      )

      {:ok, entry}
    end
  end

  defp maybe_show_on(%Entry{shows_on: same} = entry, _actor, same), do: {:ok, entry}

  defp maybe_show_on(entry, actor, shows_on) do
    entry
    |> Ash.Changeset.for_update(:edit, %{shows_on: shows_on},
      actor: actor,
      tenant: entry.tenant_id
    )
    |> Ash.update()
    |> logged("show #{label(entry)} on a key")
  end

  @doc "The use an entry has for an alert, or nil."
  def use_on(%Entry{uses: uses}, alert_id), do: Enum.find(uses, &(&1["alert_id"] == alert_id))

  @doc "`{used, helped}`."
  def worked(%Entry{uses: uses}), do: {length(uses), Enum.count(uses, &(&1["helped"] == true))}

  @doc "The words for where an entry shows: a watched rule's name, or the key itself."
  def key_words("watch:" <> rule) do
    case Rules.get(rule) do
      %{what: what} -> what
      _ -> rule
    end
  end

  def key_words(key), do: key

  @doc """
  The typical time until an alert was over, in seconds, with an entry
  shown on it and without: `{with, without}` over the alerts that are
  over, nil where there are none.
  """
  def typical_until_over(alerts, entries) do
    shown = for entry <- entries, use <- entry.uses, into: MapSet.new(), do: use["alert_id"]

    {with, without} =
      alerts
      |> Enum.filter(&(&1.state == :over and &1.ended_at))
      |> Enum.split_with(&MapSet.member?(shown, &1.id))

    {median(with), median(without)}
  end

  defp median([]), do: nil

  defp median(alerts) do
    seconds = alerts |> Enum.map(&DateTime.diff(&1.ended_at, &1.opened_at)) |> Enum.sort()
    Enum.at(seconds, div(length(seconds), 2))
  end

  # --- Helpers --------------------------------------------------------

  defp history(text, how),
    do: %{"at" => DateTime.to_iso8601(DateTime.utc_now()), "text" => text, "how" => how}

  defp count(list, noun), do: "#{length(list)} #{noun}#{if length(list) == 1, do: "", else: "s"}"

  @fields ~w(title summary system_id shows_on recognise why todo not_to_do over_when from_alert_id state additions)a
  defp atomize(attrs) do
    Enum.reduce(@fields, %{}, fn field, acc ->
      case Map.fetch(attrs, field) do
        {:ok, value} ->
          Map.put(acc, field, value)

        :error ->
          if Map.has_key?(attrs, to_string(field)),
            do: Map.put(acc, field, attrs[to_string(field)]),
            else: acc
      end
    end)
  end

  defp who(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp who(_actor), do: "Alternera"

  defp logged({:ok, _} = ok, _what), do: ok
  defp logged({:error, error}, what), do: log_error(what, error)

  defp log_error(what, error) do
    Logger.error("Solved before: failed to #{what}: #{inspect(error)}")
    {:error, error}
  end
end
