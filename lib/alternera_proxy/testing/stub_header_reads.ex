defmodule AlterneraProxy.Testing.StubHeaderReads do
  @moduledoc """
  Which response headers of a pipeline test's stub the pipelines read,
  found in the pipeline's stored steps: the headers a structure-only
  staleness comparison watches (`Testing.StubDiff`), beside the ones a
  person adds (`Testing.StubStaleness`).

  A call stub answers the Request step `step_id` of the pipeline
  `pipeline_id` (the test's own or one it calls); in that pipeline:

    * `${steps.<id>.headers.<name>}` templates, `{"in": "steps", "id": …,
      "output": "headers", "key": name}` locations and `step` conditions
      with that key (`Pipelines.Refs.sites/2`, `:step_output`, over
      `Plugin.StepOutputs.sites/2`);
    * the step's own To rows of output `headers` with a `key`
      (`Plugin.Targets`), which also feed `${error.outputs.…}`;
    * in On error and in the catches of a Try whose body holds the step,
      `${error.response.headers.<name>}` templates and `error` conditions
      on `response` at the path `headers.<name>` (the response that
      failed the step);
    * a Script's `steps.<id>.headers` (`Script.Reads` records it without
      a name), `steps.<id>` read whole, or `steps` reached by a computed
      name: `lua_unknown?`, no name. A template, location or To row that
      takes the headers whole is in `unknown` the same way.

  The upstream stub's answer is read by the owner pipeline's response
  side: `{"in": "response_headers", "name": …}` locations a step reads
  (not a To row's `to` or a step's `target`, which write) and
  `response_header` conditions; a Script's `res.headers`, or a script in
  After or On error that reaches `res` in a way its analysis cannot
  follow, sets `lua_unknown?`.

  Known gaps: only the pipeline that holds the step (or, for the upstream,
  the owner) is read, not the pipelines that run around it or receive its
  outputs; a Script's `err.response.headers` is not seen; a template or
  location that names the header by a computed value is not seen.

  Names are lower-case. `sources` say which step reads each name and how
  (`:location`, `:condition`, `:template`, `:target`, `:error`), for a
  screen to say "read by step X".
  """

  require Logger

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.Refs.Ref
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Plugin.StepOutputs

  @type source :: %{header: String.t(), step_id: String.t() | nil, form: atom()}
  @type unknown :: %{step_id: String.t() | nil, form: atom()}
  @type t :: %{
          headers: [String.t()],
          sources: [source()],
          unknown: [unknown()],
          lua_unknown?: boolean()
        }

  @sections ~w(before implementation after on_error)a
  @error_template ~r/\$\{error\.response\.headers\.([^}.\s\[]+)/

  @doc "Nothing read: what an answer the check cannot place reads."
  @spec none() :: t()
  def none, do: %{headers: [], sources: [], unknown: [], lua_unknown?: false}

  @doc """
  What the pipelines read of `stub`'s response headers (a
  `PipelineTestStub` or a `StubView`), its pipeline read from the tenant:
  the stub's own pipeline for a call, `owner_id` (the test's) for the
  upstream. A pipeline that cannot be read reads nothing (logged).
  """
  @spec for_stub(map(), String.t() | nil, String.t()) :: t()
  def for_stub(stub, owner_id, tenant_id) do
    pipeline_id =
      if stub.kind in [:upstream, "upstream"],
        do: owner_id,
        else: Map.get(stub, :stub_pipeline_id) || stub.pipeline_id

    case load(pipeline_id, tenant_id) do
      {:ok, pipeline} -> reads(pipeline, stub.kind, stub.step_id)
      :error -> none()
    end
  end

  defp load(nil, _tenant_id), do: :error

  defp load(pipeline_id, tenant_id) do
    case Ash.get(Pipeline, pipeline_id, tenant: tenant_id, authorize?: false) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.warning(
          "[StubHeaderReads] Pipeline #{pipeline_id} could not be read; no header of its " <>
            "stubs is watched for it: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  What `pipeline` (a record or its stored form) reads of the response
  headers of the answer of `kind` (`:upstream` or `:call`) to the step
  `step_id`.
  """
  @spec reads(map(), atom() | String.t(), String.t() | nil) :: t()
  def reads(pipeline, kind, step_id) do
    lists = lists(pipeline)

    {sources, unknown} =
      if kind in [:upstream, "upstream"],
        do: upstream_reads(lists),
        else: call_reads(lists, step_id)

    sources =
      sources
      |> Enum.map(
        &Map.update!(&1, :header, fn name -> name |> String.trim() |> String.downcase() end)
      )
      |> Enum.reject(&(&1.header == ""))
      |> Enum.uniq()

    unknown = Enum.uniq(unknown)

    %{
      headers: sources |> Enum.map(& &1.header) |> Enum.uniq() |> Enum.sort(),
      sources: sources,
      unknown: unknown,
      lua_unknown?: Enum.any?(unknown, &(&1.form == :lua))
    }
  end

  # The pipeline's step lists alone: its conditions read the request.
  defp lists(pipeline) do
    pipeline = if is_struct(pipeline), do: Map.from_struct(pipeline), else: pipeline

    for section <- @sections,
        key = Walk.section_key(pipeline, section),
        key != nil,
        into: %{},
        do: {section, Map.fetch!(pipeline, key)}
  end

  # -- a call's answer ----------------------------------------------------------

  defp call_reads(_lists, nil), do: {[], []}

  defp call_reads(lists, step_id) do
    index = Walk.index(lists)
    reader = fn path -> reader(index, path) end

    output_sites = Refs.sites(lists, :step_output)

    keyed =
      for %Ref{scope: {^step_id, "headers"}, name: name, form: form} = ref <- output_sites,
          is_binary(name),
          do: %{header: name, step_id: ref.node, form: form}

    whole =
      for %{id: ^step_id, output: "headers", key: nil, form: form, path: path} <-
            StepOutputs.sites(lists),
          do: %{step_id: reader.(path), form: form}

    lua =
      for %Ref{form: :lua, name: nil, scope: scope} = ref <- output_sites,
          scope in [{step_id, "headers"}, {step_id, nil}, nil],
          do: %{step_id: ref.node, form: :lua}

    {targets, whole_targets} = own_targets(lists, step_id)
    errors = error_reads(lists, step_id, index)

    {keyed ++ targets ++ errors, whole ++ whole_targets ++ lua}
  end

  defp reader(index, path) do
    case Walk.place(index, path) do
      %{node: node, label: label} -> Walk.step_id(node) || to_string(label)
      nil -> nil
    end
  end

  defp own_targets(lists, step_id) do
    rows =
      for %{node: node} <- Walk.nodes(lists),
          Walk.step_id(node) == step_id,
          %{} = row <- List.wrap(Walk.field(Walk.fetch_settings(node), "targets")),
          Walk.field(row, "output") == "headers",
          do: row

    Enum.reduce(rows, {[], []}, fn row, {named, whole} ->
      case Walk.field(row, "key") do
        key when is_binary(key) and key != "" ->
          {[%{header: key, step_id: step_id, form: :target} | named], whole}

        _whole ->
          {named, [%{step_id: step_id, form: :target} | whole]}
      end
    end)
    |> then(fn {named, whole} -> {Enum.reverse(named), Enum.reverse(whole)} end)
  end

  # On error, and the catches of a Try whose body holds the step: what
  # they read of the response that failed it.
  defp error_reads(lists, step_id, index) do
    on_error =
      case Map.get(lists, :on_error) do
        nodes when is_list(nodes) -> [{nodes, [:on_error]}]
        _none -> []
      end

    catches =
      for %{node: node, at: at} <- Walk.nodes(lists),
          Node.type(node) == :try,
          holds_step?(node, step_id),
          key = Walk.key_in(node, "catches"),
          do: {Map.get(node, key), at ++ [key]}

    for {term, base} <- on_error ++ catches,
        {path, value} <- Walk.values(term, base),
        name <- error_header_names(value),
        do: %{header: name, step_id: reader(index, path), form: :error}
  end

  defp holds_step?(node, step_id) do
    case Node.children(node) do
      [{"try", body} | _catches] ->
        body
        |> Walk.list_nodes(:implementation, [])
        |> Enum.any?(&(Walk.step_id(&1.node) == step_id))

      _other ->
        false
    end
  end

  defp error_header_names(text) when is_binary(text) do
    for [_all, name] <- Regex.scan(@error_template, text), do: name
  end

  defp error_header_names(%{} = map) do
    with "error" <- Walk.field(map, "type"),
         "response" <- Walk.field(map, "name"),
         "headers." <> name when name != "" <- Walk.field(map, "path") do
      [name |> String.split(".", parts: 2) |> hd()]
    else
      _other -> []
    end
  end

  # -- the upstream's answer ------------------------------------------------------

  defp upstream_reads(lists) do
    index = Walk.index(lists)

    named =
      for {path, %{} = map} <- Walk.values(lists),
          name = response_header_read(path, map),
          is_binary(name),
          do: %{header: name, step_id: reader(index, path), form: form_of(map)}

    lua =
      for {path, step} <- Walk.steps(lists),
          upstream_headers_unknown?(step, reader_section(index, path)),
          do: %{step_id: Walk.step_id(step), form: :lua}

    {named, lua}
  end

  # A location a step reads (a To row's `to` and a step's `target` write)
  # or a `response_header` condition.
  defp response_header_read(path, map) do
    cond do
      Walk.field(map, "in") == "response_headers" and
          List.last(path) not in ["to", "target", :to, :target] ->
        name_of(map)

      Walk.field(map, "type") == "response_header" ->
        name_of(map)

      true ->
        nil
    end
  end

  defp name_of(map) do
    case Walk.field(map, "name") do
      name when is_binary(name) and name != "" -> name
      _none -> nil
    end
  end

  defp form_of(map), do: if(Walk.field(map, "in"), do: :location, else: :condition)

  defp reader_section(index, path) do
    case Walk.place(index, path) do
      %{section: section} -> section
      nil -> nil
    end
  end

  defp upstream_headers_unknown?(step, section) do
    case StepAnalysis.reads(step) do
      %{fields: fields} = reads when is_list(fields) ->
        "res.headers" in fields or "res" in fields or
          (Map.get(reads, :unknown) == true and section in [:after, :on_error])

      _none ->
        false
    end
  end
end
