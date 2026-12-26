defmodule Alternera.Specs.ScenarioRows do
  @moduledoc """
  The rows of a request's `scenario_changes`, in the one form everything
  reads: what the request adds to, rewords in or removes from the
  scenarios of its spec, one row per change, under string keys.

    * `"id"`: the row's own id, kept across changes; a row that comes
      without one gets one.
    * `"kind"`: `"added"`, `"reworded"` or `"removed"`.
    * `"scenario_id"`: the spec's scenario the row rewords or removes. An
      added row has none until it has landed; then it is the scenario the
      row created.
    * `"feature"`: the feature the scenario sits under after the change.
      Left out: not placed yet (an added row), or where the scenario is
      (a reworded one). It may name a feature the spec does not have yet.
    * `"text"`, `"given"`, `"when"`, `"then"`, `"question"`: what the
      scenario says after the change; `"text"` and the two lists are
      always there. A removed row keeps only `"text"`, the sentence as it
      was.
    * `"was"`: the spec's scenario when the row last met it, `%{"text",
      "given", "when", "then", "question", "feature"}`: when the change
      was made (reworded, removed) and again each time the row lands.
    * `"why"`: why the change is made.
    * `"test_ids"`: the pipeline tests that prove it.
    * `"note"`: what else shows it, or why no test can.
    * `"landed_build"`: the request's `build_number` at which the row was
      written into the spec; left out while it has not landed.

  Optional keys with nothing in them are left out, unknown keys are
  dropped (as a flow's are, `Alternera.Landscape.FlowRows`), and text is
  trimmed. `normalize/3` refuses, with a sentence, what cannot be tidied:
  a kind that is none of the three, a row without its sentence, text over
  its limit, a test or scenario id that is not a UUID, two rows with one
  id and two rows for one scenario of the spec.

  ## What the request holds, not the caller

  `"landed_build"` and an added row's `"scenario_id"` say what a build
  wrote, so `normalize/3` gives each row the ones the request holds for
  the row with its id (`held`). A row the request does not hold has not
  landed, and keeps the scenario it names: one that comes back from the
  request's history names the scenario an earlier build wrote, and the
  next build rewrites that one where the spec still has it. A row
  that landed and now says something else (its kind, feature, wording,
  scenario or tests) loses `"landed_build"`: it is a change again, and the
  next build writes it. `import: true` takes both as they come, for an
  export read back, and lets a reworded or removed row come without its
  `"scenario_id"` (the importer names it once the spec is there).
  """

  @kinds ~w(added reworded removed)
  @parts ~w(text given when then question)
  @limits %{"feature" => 120, "why" => 1000, "note" => 4000}
  @text_limit 2000
  @max_lines 100
  @max_tests 200

  @typedoc "One row of `scenario_changes` (see the module doc)."
  @type row :: %{String.t() => term()}

  @doc "The three kinds of a row."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The keys of what a scenario says: text, given, when, then, question."
  @spec parts() :: [String.t()]
  def parts, do: @parts

  @doc """
  `rows` tidied (see the module doc), against the rows the request holds:
  `{:ok, rows}` or `{:error, sentence}`. `opts`: `import: true`.
  """
  @spec normalize(term(), [row()] | nil, keyword()) :: {:ok, [row()]} | {:error, String.t()}
  def normalize(rows, held \\ [], opts \\ []) do
    held = Map.new(for(%{"id" => id} = row <- List.wrap(held), do: {id, row}))
    import? = Keyword.get(opts, :import, false)

    rows
    |> List.wrap()
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      case tidy(row, held, import?) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, rows} -> rows |> Enum.reverse() |> unique()
      error -> error
    end
  end

  @doc "Whether the row was written into the spec and says the same since."
  @spec landed?(row()) :: boolean()
  def landed?(row), do: is_integer(row["landed_build"])

  @doc """
  What a row says of its scenario, to compare with another row or with
  `"was"`: `%{"text", "given", "when", "then", "question", "feature"}`,
  every key there.
  """
  @spec said(map()) :: map()
  def said(row) do
    %{
      "text" => text(row["text"]),
      "given" => lines(row["given"]),
      "when" => text(row["when"]),
      "then" => lines(row["then"]),
      "question" => text(row["question"]),
      "feature" => text(row["feature"])
    }
  end

  @doc "The same of a spec's scenario (a struct or a map under atom keys)."
  @spec said_by(map()) :: map()
  def said_by(scenario) do
    said(%{
      "text" => scenario.text,
      "given" => scenario.given,
      "when" => scenario.when,
      "then" => scenario.then,
      "question" => scenario.question,
      "feature" => scenario.feature
    })
  end

  @doc """
  Whether the spec's scenario says something else than the row's
  `"was"`: it was changed in the spec since the row last met it. The
  feature it sits under does not count (a feature renamed, or the
  scenario moved, changes nothing it says). A row without `"was"` has
  nothing to compare with, so it never differs.
  """
  @spec changed_since?(row(), map()) :: boolean()
  def changed_since?(%{"was" => %{} = was}, scenario),
    do: Map.delete(said(was), "feature") != Map.delete(said_by(scenario), "feature")

  def changed_since?(_row, _scenario), do: false

  @doc """
  Whether the row puts its scenario under another feature than the one
  it was under: it names a feature, and not the one in `"was"` (whatever
  its case). A row without `"was"` that names a feature moves it there.
  """
  @spec moved?(row()) :: boolean()
  def moved?(row) do
    case {text(row["feature"]), text(get_in(row, ["was", "feature"]))} do
      {nil, _was} -> false
      {_feature, nil} -> true
      {feature, was} -> String.downcase(feature) != String.downcase(was)
    end
  end

  # ── one row ────────────────────────────────────────────────────────

  defp tidy(row, _held, _import?) when not is_map(row),
    do: {:error, "a scenario change is a map"}

  defp tidy(row, held, import?) do
    row = Map.new(row, fn {key, value} -> {to_string(key), value} end)
    id = text(row["id"]) || Ecto.UUID.generate()
    kind = row["kind"] && to_string(row["kind"])

    with :ok <- check(kind in @kinds, "a scenario change is added, reworded or removed"),
         {:ok, tidied} <- content(row, kind),
         {:ok, scenario_id} <- uuid(row["scenario_id"], "a scenario change's scenario_id"),
         :ok <-
           check(
             import? or kind == "added" or scenario_id != nil,
             "a #{kind} scenario names the scenario of the spec it changes"
           ),
         {:ok, landed} <- landed_build(row["landed_build"]) do
      tidied
      |> Map.merge(%{"id" => id, "kind" => kind})
      |> put("scenario_id", scenario_id)
      |> put("landed_build", landed)
      |> marks(Map.get(held, id), import?)
      |> then(&{:ok, &1})
    end
  end

  defp content(row, kind) do
    with {:ok, text} <- limited(row["text"], "text", @text_limit),
         :ok <- check(text != nil, "a scenario needs its sentence"),
         {:ok, feature} <- limited(row["feature"], "feature", @limits["feature"]),
         {:ok, why} <- limited(row["why"], "why", @limits["why"]),
         {:ok, note} <- limited(row["note"], "note", @limits["note"]),
         {:ok, was} <- was(row["was"]),
         {:ok, rest} <- rest(row, kind) do
      %{"text" => text}
      |> Map.merge(rest)
      |> put("feature", feature)
      |> put("why", why)
      |> put("note", note)
      |> put("was", was)
      |> then(&{:ok, &1})
    end
  end

  # A removed row says only the sentence that goes; nothing proves it.
  defp rest(_row, "removed"), do: {:ok, %{}}

  defp rest(row, _kind) do
    with {:ok, given} <- limited_lines(row["given"], "given"),
         {:ok, then_} <- limited_lines(row["then"], "then"),
         {:ok, when_} <- limited(row["when"], "when", @text_limit),
         {:ok, question} <- limited(row["question"], "question", @text_limit),
         {:ok, tests} <- test_ids(row["test_ids"]) do
      %{"given" => given, "then" => then_, "test_ids" => tests}
      |> put("when", when_)
      |> put("question", question)
      |> then(&{:ok, &1})
    end
  end

  defp was(nil), do: {:ok, nil}

  defp was(%{} = was) do
    was = Map.new(was, fn {key, value} -> {to_string(key), value} end)

    with {:ok, text} <- limited(was["text"], "text", @text_limit),
         :ok <- check(text != nil, "what a scenario was needs its sentence"),
         {:ok, given} <- limited_lines(was["given"], "given"),
         {:ok, then_} <- limited_lines(was["then"], "then"),
         {:ok, when_} <- limited(was["when"], "when", @text_limit),
         {:ok, question} <- limited(was["question"], "question", @text_limit),
         {:ok, feature} <- limited(was["feature"], "feature", @limits["feature"]) do
      %{"text" => text, "given" => given, "then" => then_}
      |> put("when", when_)
      |> put("question", question)
      |> put("feature", feature)
      |> then(&{:ok, &1})
    end
  end

  defp was(_other), do: {:error, "what a scenario was is a map"}

  # The marks of a build are the request's own (see the module doc).
  defp marks(row, _held, true), do: row

  # A row the request does not hold has not landed. Its scenario stays
  # with it: a row that was dropped and comes back from the request's
  # history (`Intakes.Versions.undo/3`) names the scenario an earlier
  # build wrote, and without it the next build would write a second one.
  defp marks(row, nil, false), do: Map.delete(row, "landed_build")

  defp marks(row, held, false) do
    row =
      if row["kind"] == "added",
        do: row |> Map.delete("scenario_id") |> put("scenario_id", held["scenario_id"]),
        else: row

    if landed?(held) and same_change?(row, held),
      do: Map.put(row, "landed_build", held["landed_build"]),
      else: Map.delete(row, "landed_build")
  end

  defp same_change?(row, held) do
    keys = ["kind", "scenario_id", "test_ids"]
    Map.take(row, keys) == Map.take(held, keys) and said(row) == said(held)
  end

  # ── the list ───────────────────────────────────────────────────────

  defp unique(rows) do
    ids = Enum.map(rows, & &1["id"])
    scenarios = for %{"scenario_id" => id} <- rows, do: id

    cond do
      length(Enum.uniq(ids)) != length(ids) ->
        {:error, "two scenario changes have one id"}

      length(Enum.uniq(scenarios)) != length(scenarios) ->
        {:error, "a scenario of the spec has one change in a request"}

      true ->
        {:ok, rows}
    end
  end

  # ── values ─────────────────────────────────────────────────────────

  defp check(true, _message), do: :ok
  defp check(false, message), do: {:error, message}

  defp put(row, _key, nil), do: row
  defp put(row, key, value), do: Map.put(row, key, value)

  defp text(text) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp text(_other), do: nil

  # Lines as a list, or as one text with a line each.
  defp lines(lines) when is_list(lines),
    do: lines |> Enum.map(&text/1) |> Enum.reject(&is_nil/1)

  defp lines(lines) when is_binary(lines), do: lines |> String.split(~r/\R/u) |> lines()
  defp lines(_other), do: []

  defp limited(value, _key, _max) when is_nil(value), do: {:ok, nil}

  defp limited(value, key, max) when is_binary(value) do
    case text(value) do
      nil ->
        {:ok, nil}

      text ->
        if String.length(text) > max,
          do: {:error, "a scenario change's #{key} is at most #{max} characters"},
          else: {:ok, text}
    end
  end

  defp limited(_value, key, _max), do: {:error, "a scenario change's #{key} is text"}

  defp limited_lines(value, key) when is_nil(value) or is_list(value) or is_binary(value) do
    lines = lines(value)

    cond do
      is_list(value) and not Enum.all?(value, &is_binary/1) ->
        {:error, "a scenario change's #{key} is lines of text"}

      length(lines) > @max_lines ->
        {:error, "a scenario change's #{key} is at most #{@max_lines} lines"}

      Enum.any?(lines, &(String.length(&1) > @text_limit)) ->
        {:error, "a line of a scenario change's #{key} is at most #{@text_limit} characters"}

      true ->
        {:ok, lines}
    end
  end

  defp limited_lines(_value, key), do: {:error, "a scenario change's #{key} is lines of text"}

  defp test_ids(nil), do: {:ok, []}

  defp test_ids(ids) when is_list(ids) do
    cond do
      not Enum.all?(ids, &uuid?/1) -> {:error, "a scenario change's test_ids are test ids"}
      length(ids) > @max_tests -> {:error, "a scenario change has at most #{@max_tests} tests"}
      true -> {:ok, Enum.uniq(ids)}
    end
  end

  defp test_ids(_other), do: {:error, "a scenario change's test_ids are test ids"}

  defp uuid(nil, _what), do: {:ok, nil}
  defp uuid("", _what), do: {:ok, nil}
  defp uuid(id, what), do: if(uuid?(id), do: {:ok, id}, else: {:error, "#{what} is an id"})

  defp uuid?(id), do: is_binary(id) and byte_size(id) == 36 and Ecto.UUID.cast(id) != :error

  defp landed_build(nil), do: {:ok, nil}
  defp landed_build(build) when is_integer(build) and build > 0, do: {:ok, build}
  defp landed_build(_other), do: {:error, "a scenario change's landed_build is a build number"}
end
