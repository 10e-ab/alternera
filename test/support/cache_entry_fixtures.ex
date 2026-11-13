defmodule AlterneraProxy.CacheEntryFixtures do
  @moduledoc """
  A cache container's store entry as the runner keeps it
  (`Runner.store_fill/5`): the phase deltas of `Store.Delta`, with header
  edit tuples, atom keys, a last value `{:set, ordered object}` and a
  gzipped body `{:inline, bytes}`, which is not UTF-8.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Delta

  @doc "The gzipped body the entry holds."
  def gzipped_body, do: :zlib.gzip("{}")

  @doc "The entry: `%{phases: %{request: delta}, result: :cont, result_phase: :request}`."
  def container_entry do
    nodes = Jason.decode!(~s({"b": 1, "a": [2, 3]}), objects: :ordered_objects)
    before = frame(request(%{"X-Old" => "1"}), nil, nil)
    after_frame = frame(request(%{"X-New" => "n"}), {:inline, gzipped_body()}, nodes)
    scope = {"p", "p"}
    delta = Delta.diff(Delta.snapshot(before, scope), Delta.snapshot(after_frame, scope))
    %{phases: %{request: delta}, result: :cont, result_phase: :request}
  end

  @doc "Stores `container_entry/0` under `key` of the named store `store`."
  def put_container_entry!(tenant_id, store, key) do
    :ok =
      Store.put(tenant_id, {:named, store}, key, container_entry(),
        kind: :cache,
        limits: Store.Limits.new(%{})
      )
  end

  defp frame(msg, body, last_value) do
    %{
      phase: :request,
      msg: msg,
      body: body,
      content_type: if(body, do: "application/json"),
      directives: %{},
      last_value: last_value,
      ex: %{vars: %{}, request: nil, response: nil, steps: %{}, building: nil, secrets: []}
    }
  end

  defp request(headers), do: %{method: "GET", path: "/a", headers: headers, pipeline_vars: %{}}
end
