defmodule Alternera.Specs.Document do
  @moduledoc """
  A whole spec written in one go (`Specs.Library.write_document/3`): how
  the assistant drafts a spec, and how it brings one up to what it has
  learned. Everything is written in one transaction or not at all.

  ## The document

  A map, under atom or string keys:

    * `id`: the spec to update; without it a spec is created.
    * `name`, `summary`: as on the spec. `name` is needed to create; on an
      update a key that is left out leaves the value as it is.
    * `headings`: a list, in order, of `%{name: …, scenarios: […]}`.
    * each scenario: `%{text: …}` with, optionally, `id`, `given` (a list),
      `when`, `then` (a list) and `question`.
    * `replace`: `true` when the document is the whole spec (see below).

  ## How scenarios are matched

  A scenario with an `id` is that scenario of the spec; an id that is not
  one of the spec's refuses the document. A scenario without an id whose
  `text` is exactly an existing scenario's (one the document does not
  name by id) is that scenario, so sending the same draft twice does not
  double it; any other is new. A matched scenario takes the heading and
  place the document gives it; of its Given, When, Then and question only
  the keys the document carries change.

  ## What the document leaves out

  By default nothing is removed: a heading of the spec that the document
  does not name stays, after the document's, and a scenario it does not
  name stays under its heading, after the document's scenarios there.
  With `replace: true` the document is the whole spec: the headings
  become exactly the document's and every scenario it does not name is
  deleted (with its test links). Links to systems, pipelines and API
  definitions are never touched here.
  """

  alias Alternera.Specs.Reading
  alias Alternera.Specs.Scenario
  alias Alternera.Specs.Spec
  alias Alternera.Specs.Writing

  @parts [:text, :given, :when, :then, :question]

  @doc false
  def write(tenant_id, actor, document) when is_map(document) do
    with {:ok, document} <- parse(document) do
      Writing.transaction(fn ->
        with {:ok, spec} <- spec(tenant_id, actor, document),
             {:ok, existing} <- Writing.under(spec, actor, nil),
             {:ok, plan} <- plan(document, existing),
             {:ok, spec} <- Writing.put_headings(spec, actor, headings(document, spec)),
             :ok <- Writing.each(plan.remove, &destroy(&1, actor)),
             :ok <- Writing.each(plan.rows, &row(&1, spec, actor)),
             :ok <- leftovers(spec, actor, plan) do
          require_view(Reading.get(tenant_id, actor, spec.id))
        end
      end)
    end
  end

  defp require_view({:ok, nil}), do: {:error, :not_found}
  defp require_view(result), do: result

  # The document under atom keys, each scenario as `%{id, heading, position,
  # attrs}` with only the parts it carries.
  defp parse(document) do
    top = Writing.take(document, [:id, :name, :summary, :headings, :replace])
    headings = Enum.map(List.wrap(top[:headings]), &heading/1)

    case Enum.find_value(headings, &problem/1) do
      nil ->
        {:ok,
         %{
           id: top[:id],
           attrs: Map.take(top, [:name, :summary]),
           replace: top[:replace] in [true, "true"],
           names: Enum.map(headings, &String.trim(&1.name)),
           rows: Enum.flat_map(headings, &rows/1)
         }}

      message ->
        {:error, message}
    end
  end

  # A heading may be given as its name alone: an empty heading.
  defp heading(name) when is_binary(name), do: %{name: name, scenarios: []}

  defp heading(%{} = heading),
    do: Map.merge(%{name: nil, scenarios: []}, Writing.take(heading, [:name, :scenarios]))

  defp heading(_other), do: %{name: nil, scenarios: []}

  defp problem(%{name: name}) when not is_binary(name),
    do: "Each heading of the document needs a name."

  defp problem(%{scenarios: scenarios}) when not is_list(scenarios),
    do: "A heading's scenarios are a list."

  defp problem(%{scenarios: scenarios}),
    do: if(Enum.all?(scenarios, &is_map/1), do: nil, else: "A scenario is a map with its text.")

  defp rows(heading) do
    for {scenario, index} <- Enum.with_index(heading.scenarios) do
      %{
        id: Writing.take(scenario, [:id])[:id],
        heading: String.trim(heading.name),
        position: index,
        attrs: Writing.take(scenario, @parts)
      }
    end
  end

  defp spec(tenant_id, actor, %{id: nil, attrs: attrs, names: names}),
    do: Ash.create(Spec, Map.put(attrs, :headings, names), actor: actor, tenant: tenant_id)

  defp spec(tenant_id, actor, %{id: id, attrs: attrs}) do
    with {:ok, spec} <- Writing.fetch(Spec, tenant_id, actor, id) do
      if Enum.all?(attrs, fn {key, value} -> Map.fetch!(spec, key) == value end),
        do: {:ok, spec},
        else: Ash.update(spec, attrs, actor: actor)
    end
  end

  defp headings(%{replace: true, names: names}, _spec), do: names
  defp headings(%{names: names}, spec), do: names ++ (spec.headings -- names)

  # Which existing scenario each row of the document is, and which existing
  # ones it does not name.
  defp plan(document, existing) do
    by_id = Map.new(existing, &{&1.id, &1})
    ids = for %{id: id} <- document.rows, id != nil, do: id

    cond do
      bad = Enum.find(ids, &(not Map.has_key?(by_id, &1))) ->
        {:error, "#{inspect(bad)} is not a scenario of this spec."}

      length(Enum.uniq(ids)) != length(ids) ->
        {:error, "The document names a scenario twice."}

      true ->
        {rows, unnamed} = match(document.rows, by_id, Enum.reject(existing, &(&1.id in ids)))
        {:ok, split(document, rows, unnamed)}
    end
  end

  defp match(rows, by_id, unnamed) do
    Enum.map_reduce(rows, unnamed, fn
      %{id: nil} = row, unnamed ->
        found = Enum.find(unnamed, &(&1.text == text(row)))
        {Map.put(row, :scenario, found), List.delete(unnamed, found)}

      row, unnamed ->
        {Map.put(row, :scenario, Map.fetch!(by_id, row.id)), unnamed}
    end)
  end

  defp text(%{attrs: %{text: text}}) when is_binary(text), do: String.trim(text)
  defp text(_row), do: nil

  defp split(%{replace: true}, rows, unnamed), do: %{rows: rows, remove: unnamed, keep: []}
  defp split(_document, rows, unnamed), do: %{rows: rows, remove: [], keep: unnamed}

  defp destroy(%Scenario{} = scenario, actor) do
    with :ok <- Ash.destroy(scenario, actor: actor), do: {:ok, scenario}
  end

  defp row(%{scenario: nil} = row, spec, actor) do
    attrs = Map.merge(row.attrs, %{heading: row.heading, position: row.position})
    Writing.insert(spec, actor, attrs)
  end

  defp row(%{scenario: scenario} = row, _spec, actor) do
    with {:ok, scenario} <- Writing.edit(scenario, actor, row.attrs),
         do: Writing.move(scenario, actor, %{heading: row.heading, position: row.position})
  end

  # The scenarios the document does not name keep their order, after the
  # document's under each heading.
  defp leftovers(_spec, actor, %{keep: keep, rows: rows}) do
    taken = Enum.frequencies_by(rows, & &1.heading)

    keep
    |> Enum.group_by(& &1.heading)
    |> Enum.flat_map(fn {heading, scenarios} ->
      Enum.with_index(scenarios, Map.get(taken, heading, 0))
    end)
    |> Writing.each(fn {scenario, position} ->
      Writing.move(scenario, actor, %{position: position})
    end)
  end
end
