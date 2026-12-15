defmodule Alternera.Alerts.About do
  @moduledoc """
  What an alert is about: a list of things, never one owner. A thing is a
  string-keyed map, as the alert stores it (`Alert.about`):

    * `"kind"`: `"system"`, `"host"` (a host nobody has named as a system),
      `"pipeline"`, `"api"` (an API definition the tenant publishes) or
      `"client"`;
    * `"ref"`: the system's, pipeline's, API's or client's id, or the host;
    * `"name"`: what it was called when the alert was raised, shown when
      the thing itself is gone.

  `refs/1` gives the sorted `"kind:ref"` strings an alert keeps beside the
  list (`Alert.about_refs`): "the same alert" is the same key about the
  same things, and a page or tool finds the alerts about one thing by its
  ref.
  """

  @kinds ~w(system host pipeline api client)

  @typedoc "A thing an alert is about."
  @type thing :: %{required(String.t()) => String.t()}

  @doc "The kinds of thing, in the order the pages list them."
  def kinds, do: @kinds

  @doc "A system as a thing."
  def system(%{id: id, name: name}), do: thing("system", id, name)

  @doc "A host nobody has named as a system."
  def host(host) when is_binary(host), do: thing("host", host, host)

  @doc "A pipeline as a thing."
  def pipeline(%{id: id, name: name}), do: thing("pipeline", id, name)
  def pipeline(id, name), do: thing("pipeline", id, name)

  @doc "An API the tenant publishes."
  def api(id, name), do: thing("api", id, name)

  @doc "A client of an API."
  def client(id, name), do: thing("client", id, name)

  @doc "A thing of `kind` with `ref` and `name`."
  def thing(kind, ref, name) when kind in @kinds and is_binary(ref),
    do: %{"kind" => kind, "ref" => ref, "name" => name || ref}

  @doc "A thing's ref, `kind:ref`."
  def ref(%{"kind" => kind, "ref" => ref}), do: kind <> ":" <> ref

  @doc "The sorted, distinct refs of `things`."
  def refs(things), do: things |> Enum.map(&ref/1) |> Enum.uniq() |> Enum.sort()

  @doc "`things` without a thing twice, in their order."
  def distinct(things), do: Enum.uniq_by(things, &ref/1)

  @doc "The ids of the systems among `things`."
  def system_ids(things), do: for(%{"kind" => "system", "ref" => id} <- things || [], do: id)

  @doc "The first system among `things`, or nil."
  def first_system_id(things), do: things |> system_ids() |> List.first()

  @doc "Whether `things` hold a host nobody has named."
  def unnamed_host?(things), do: Enum.any?(things || [], &(&1["kind"] == "host"))

  @doc "What a kind is called on a chip or in a sentence."
  def kind_word("system"), do: "system"
  def kind_word("host"), do: "host, not named"
  def kind_word("pipeline"), do: "pipeline"
  def kind_word("api"), do: "API"
  def kind_word("client"), do: "client"
  def kind_word(_kind), do: ""

  @doc """
  The things as words: `"the pipeline orders-to-erp, Web shop and ERP"`.
  A system is its name alone; the other kinds say what they are first.
  """
  def words([]), do: "nothing named"

  def words(things) do
    things
    |> Enum.map(fn
      %{"kind" => "system", "name" => name} -> name
      %{"kind" => "host", "name" => name} -> "#{name} (host, not named)"
      %{"kind" => kind, "name" => name} -> "the #{kind_word(kind)} #{name}"
    end)
    |> join()
  end

  defp join([one]), do: one
  defp join(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)

  @doc """
  `things` with each system's current name from `systems` (a list with
  `id` and `name`), so a renamed system is shown as it is called now.
  """
  def current(things, systems) do
    names = Map.new(systems, &{&1.id, &1.name})

    Enum.map(things || [], fn
      %{"kind" => "system", "ref" => id} = thing ->
        Map.put(thing, "name", Map.get(names, id, thing["name"]))

      thing ->
        thing
    end)
  end

  @doc """
  Which list of the Alerts page's "What they are about" a kind falls in:
  `"systems"`, `"pipelines"`, `"apis"` (APIs and clients) or `"hosts"`.
  """
  def group("system"), do: "systems"
  def group("pipeline"), do: "pipelines"
  def group(kind) when kind in ["api", "client"], do: "apis"
  def group("host"), do: "hosts"
end
