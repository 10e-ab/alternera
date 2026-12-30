defmodule Alternera.ExportImport.ImportedBy do
  @moduledoc """
  Who runs an import, and what that lets it write of the records people
  make together: requests, messages, files, tasks, alerts and Solved
  before entries.

  Those are written past their resources' policies, since only the
  `:import` actions can recreate a record as it was. So what the policies
  ask of a person is asked here, and the rule is that an import may do what
  its importer may do by hand:

    * a **tenant admin** restores: a new record comes in as the file has it,
      its state and history included, and one the tenant has is brought up
      to the file;
    * **anyone else** adds: a new record comes in as their own (their
      request, a draft or just submitted; their task; their alert), without
      the states, words and history other people gave it. One the tenant has
      gets what the importer may change on it by hand, through the action
      they would do it with (`may?/3`): what a request, a task or a Solved
      before entry says, never its history or somebody's word. Where nothing
      of that differs, or they may not, it is left alone (`skipped`), as
      messages, files and alerts are;
    * the request types are a tenant admin's and a developer's, as the links
      and the plan of a request are.

  Whoever imports, what is written says so. A message said by someone else
  is recorded by the importer, as when a member writes down what someone
  said (`Conversations.Changes.DefaultAuthor`); a file says who imported it
  after its author's name; a request, a task, an alert and an entry gain a
  line of history. A file can be written by hand, so nothing it says of who
  said or did something is taken as that person's own word.

  No actor, and the system actor, is an import the proxy runs itself: it
  writes the file as it is (`nil` here).
  """

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.MemberName

  defstruct [:id, :name, :email, :actor, restores?: false, builds?: false]

  @type t :: %__MODULE__{
          id: String.t() | nil,
          name: String.t(),
          email: String.t() | nil,
          actor: term(),
          restores?: boolean(),
          builds?: boolean()
        }

  @max_name 200

  @doc "The importer, or `nil` for an import the proxy runs itself."
  @spec of(term(), String.t()) :: t() | nil
  def of(nil, _tenant_id), do: nil
  def of(%{system: true}, _tenant_id), do: nil

  def of(actor, tenant_id) do
    %__MODULE__{
      id: Map.get(actor, :id),
      name: name(actor),
      email: actor |> Map.get(:email) |> email(),
      actor: actor,
      restores?: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin]),
      builds?: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :developer])
    }
  end

  defp name(actor) do
    if match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(actor)),
      do: "Assistant",
      else: MemberName.shown(actor)
  end

  defp email(nil), do: nil
  defp email(email), do: email |> to_string() |> String.downcase()

  @doc "Whether the import brings a record the tenant has up to the file, and a new one in as it was."
  @spec restores?(t() | nil) :: boolean()
  def restores?(nil), do: true
  def restores?(%__MODULE__{restores?: restores?}), do: restores?

  @doc "Whether the import writes request types, links and plans."
  @spec builds?(t() | nil) :: boolean()
  def builds?(nil), do: true
  def builds?(%__MODULE__{builds?: builds?}), do: builds?

  @doc "Whether the importer may do `action` on `record` by hand."
  @spec may?(t(), struct(), atom()) :: boolean()
  def may?(%__MODULE__{actor: actor}, record, action),
    do: Ash.can?({record, action}, actor, tenant: record.tenant_id)

  @doc "The preview's warning for `count` records an import that does not restore changes."
  @spec changed_in_part(non_neg_integer(), String.t(), t() | nil) :: [String.t()]
  def changed_in_part(count, what, by) do
    if count == 0 or restores?(by),
      do: [],
      else: [
        "#{what}: #{count} the tenant has get what you may edit by hand; their history and " <>
          "what other people said or decided stay as they are here"
      ]
  end

  @doc "The preview's warning for `count` records left alone, none for 0."
  @spec left_alone(non_neg_integer(), String.t()) :: [String.t()]
  def left_alone(0, _what), do: []

  def left_alone(count, what),
    do: [
      "#{what}: #{count} the tenant has differ from the file in what you may not change by " <>
        "hand and are left as they are: bringing them up to it needs the tenant admin role"
    ]

  @doc "The preview's warning for request types the importer may not write."
  @spec types_left_out([map()], t() | nil) :: [String.t()]
  def types_left_out([], _by), do: []

  def types_left_out(_types, by) do
    if builds?(by),
      do: [],
      else: [
        "the request types are left out: changing them needs the developer or tenant admin role"
      ]
  end

  # ---- Messages and files ------------------------------------------------------

  @doc """
  A message's attributes as the importer writes them. Their own word stays
  theirs; anyone else's is recorded by them. Only a restore keeps that a
  copy was mailed.
  """
  @spec message(map(), t() | nil) :: map()
  def message(attrs, nil), do: attrs

  def message(attrs, by) do
    own? = same_name?(attrs[:author_name], by.name)

    attrs
    |> Map.put(:author_user_id, by.id)
    |> Map.put(:recorded_by, if(own?, do: nil, else: clip(by.name)))
    |> then(
      &if(by.restores?, do: &1, else: Map.merge(&1, %{copy_sent_to: nil, copy_sent_at: nil}))
    )
  end

  @doc "A file's attributes as the importer writes them: who imported it stands after its author."
  @spec file(map(), t() | nil) :: map()
  def file(attrs, nil), do: attrs

  def file(attrs, by) do
    author = author(attrs[:author_name])

    shown =
      if author == nil or same_name?(author, by.name),
        do: clip(by.name),
        else: String.slice(author, 0, 90) <> " (imported by #{String.slice(by.name, 0, 90)})"

    Map.merge(attrs, %{author_name: shown, author_user_id: by.id})
  end

  @doc "A file's author without who imported it."
  @spec author(String.t() | nil) :: String.t() | nil
  def author(name) when is_binary(name) and name != "",
    do: Regex.replace(~r/( \(imported by [^()]*\))+$/, name, "")

  def author(_none), do: nil

  # What the importer's marks replace: a record that differs in these alone
  # is the one the file has.
  @marks [:author_user_id, :recorded_by, :copy_sent_to, :copy_sent_at]

  @doc "The attributes that are compared with what the tenant has."
  @spec compared(map(), t() | nil) :: map()
  def compared(attrs, nil), do: attrs
  def compared(attrs, _by), do: Map.drop(attrs, @marks)

  # ---- Requests ----------------------------------------------------------------

  # What only a restore takes from the file: the words and states of others,
  # and the marks of a flow the request has not been through here.
  @flow ~w(assignee yeses yes_waived built_version build_number decision_version
           decision_changed_at request_version events versions)

  # What a builder writes on a request (`Intake`'s `:plan`, `IntakeLink`).
  @plan ~w(section_checks estimate analysis decisions handover_draft links)

  @doc """
  A new request's document as the importer may write it: whole for a
  restore, else their own request, a draft or just submitted.
  """
  @spec request(map(), t() | nil) :: map()
  def request(doc, nil), do: doc
  def request(doc, %{restores?: true}), do: doc

  def request(doc, by) do
    draft? = doc["status"] in [nil, "draft"]

    doc
    |> Map.drop(@flow)
    |> then(&if(by.builds?, do: &1, else: Map.drop(&1, @plan)))
    |> Map.merge(%{
      "requester" => by.email,
      "status" => if(draft?, do: "draft", else: "submitted"),
      "versions" => if(draft?, do: [], else: [submitted(doc, by)])
    })
    |> update_rows("scenario_changes", &Map.delete(&1, "landed_build"))
    |> update_rows(
      "links",
      &(&1 |> Map.delete("built_version") |> Map.put("created_by", by.email))
    )
  end

  defp submitted(doc, by) do
    %{
      "number" => 1,
      "state" => "saved",
      "why" => "Submitted",
      "source" => %{"kind" => "submit"},
      "by" => by.name,
      "saved_by" => by.email,
      "applied_at" => doc["submitted_at"]
    }
  end

  defp update_rows(doc, key, change) do
    case doc do
      %{^key => rows} when is_list(rows) ->
        Map.put(doc, key, for(%{} = row <- rows, do: change.(row)))

      _none ->
        doc
    end
  end

  # ---- Tasks -------------------------------------------------------------------

  @doc """
  A new task's document as the importer may write it: whole for a restore,
  else added by them, with only the time and the entries that are theirs.
  """
  @spec task(map(), t() | nil) :: map()
  def task(doc, nil), do: doc
  def task(doc, %{restores?: true}), do: doc

  def task(doc, by) do
    own = fn rows ->
      for %{"user" => user} = row <- List.wrap(rows),
          is_binary(user),
          email(user) == by.email,
          do: row
    end

    Map.merge(doc, %{
      "created_by" => by.email,
      "time" => own.(doc["time"]),
      "activity" => Enum.map(own.(doc["activity"]), &Map.put(&1, "by", by.name))
    })
  end

  # ---- Alerts and Solved before entries ----------------------------------------

  @doc """
  A new alert's document as the importer may write it: whole for a restore,
  else raised by them, with no timeline and no word of who was told.
  """
  @spec alert(map(), t() | nil) :: map()
  def alert(doc, nil), do: doc
  def alert(doc, %{restores?: true}), do: doc

  def alert(doc, by) do
    doc
    |> Map.drop(~w(rule told events))
    |> Map.merge(%{"raised_by_kind" => "person", "raised_by" => by.name})
  end

  @doc "The line of an alert's timeline that says it was imported, as a file has one."
  @spec alert_event(t() | nil) :: [map()]
  def alert_event(nil), do: []

  def alert_event(by),
    do: [%{"kind" => "note", "text" => "Imported from a file by #{by.name}.", "at" => now()}]

  @doc """
  A new Solved before entry's document as the importer may write it: whole
  for a restore, else written, and where it is published checked, by them.
  """
  @spec entry(map(), t() | nil) :: map()
  def entry(doc, nil), do: doc
  def entry(doc, %{restores?: true}), do: doc

  def entry(doc, by) do
    doc = doc |> Map.drop(~w(uses additions history)) |> Map.put("written_by", by.email)

    if doc["state"] == "published",
      do: Map.merge(doc, %{"checked_by" => by.email, "checked_at" => now()}),
      else: Map.drop(doc, ~w(checked_by checked_at))
  end

  @doc """
  `history` of an entry with the line that says it was imported. `written` is
  when what the entry says now was last written or checked: the import did not
  write it, so a later import compares with that time (`entry_moment/2`).
  """
  @spec entry_history([map()] | nil, t() | nil, DateTime.t() | nil) :: [map()] | nil
  def entry_history(history, nil, _written), do: history

  def entry_history(history, by, written) do
    line = %{"at" => now(), "text" => "Imported from a file by #{by.name}.", "how" => "Imported"}
    line = if written, do: Map.put(line, "written", DateTime.to_iso8601(written)), else: line
    (history || []) ++ [line]
  end

  @doc """
  When an entry was last written or checked, by its `checked_at` and its
  history: an import counts as the time it says the entry was written, and
  covers what is dated before it.
  """
  @spec entry_moment(DateTime.t() | nil, [map()]) :: DateTime.t() | nil
  def entry_moment(checked_at, history) do
    {imports, own} = Enum.split_with(history, &(&1["how"] == "Imported"))
    times = [checked_at | Enum.map(own, &time(&1["at"]))]

    case imports
         |> Enum.filter(&time(&1["at"]))
         |> Enum.max_by(&time(&1["at"]), DateTime, fn -> nil end) do
      nil ->
        latest(times)

      import ->
        imported_at = time(import["at"])
        since = Enum.filter(times, &(&1 && DateTime.after?(&1, imported_at)))
        latest([time(import["written"]) | since])
    end
  end

  defp latest(times), do: times |> Enum.filter(& &1) |> Enum.max(DateTime, fn -> nil end)

  defp time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_other), do: nil

  defp now, do: DateTime.to_iso8601(DateTime.utc_now())

  defp same_name?(a, b), do: String.downcase(to_string(a)) == String.downcase(to_string(b))
  defp clip(name), do: String.slice(name, 0, @max_name)
end
