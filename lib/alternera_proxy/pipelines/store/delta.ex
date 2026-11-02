defmodule AlterneraProxy.Pipelines.Store.Delta do
  @moduledoc """
  What a cache container's steps did in one phase (spec 062 R5,
  data-model PhaseDelta), and that again on another exchange.

  `snapshot/2` takes the parts of a runner frame the steps write: the
  heads (the phase's message, and the exchange's request and response),
  the variables, the step outputs of the frame's scope, the response an
  Implementation of own steps is making (`building`), the directives, the
  body and its content type, the last value, and the parts holding a
  stamped secret. `diff/2` of the snapshots before and after the steps is
  the delta; `apply/3` makes the same changes to another frame.

  A delta holds **edits**, never a copy: a header the steps set, appended
  or removed, by name, a variable set or deleted, a head field changed.
  A header or variable the steps left alone is not in it, so a hit keeps
  the exchange's own (its `Authorization`, its cookies). A header set
  where the other frame spells the name differently keeps that frame's
  spelling (`HeaderUtils.put_header_case_insensitive/3`), as a Rewrite
  does. The variable holding what inner pipelines wrote for their
  wrappers (`Location.outer_key/0`) is a map and is diffed per key.

  A body or value held in a file (`Plugin.Body`) is read: an entry
  outlives the exchange whose files it would name.
  """

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Location

  require Body

  @type header_edit :: {:set | :append | :delete, String.t(), term()}
  @type head_delta :: %{headers: [header_edit()], fields: map(), dropped: [atom()]}
  @type t :: %{
          heads: %{optional(:msg | :request | :response) => head_delta()},
          vars: %{set: map(), delete: [String.t()], outer: %{set: map(), delete: [String.t()]}},
          steps: map(),
          building: map() | nil,
          directives: map(),
          body: nil | %{body: Body.t(), content_type: String.t() | nil},
          last_value: term(),
          secrets?: boolean()
        }

  # Fields of a head that are not the message's own: the runner's state
  # and the variables, which ride on the request in its head phase.
  @not_fields [:headers, :pipeline_vars, :pipeline_state]

  @doc "The parts of `frame` its steps may change, with the outputs of the scope `scope_key`."
  @spec snapshot(map(), term()) :: map()
  def snapshot(frame, scope_key) do
    ex = frame.ex

    %{
      heads: %{msg: frame.msg, request: Map.get(ex, :request), response: Map.get(ex, :response)},
      vars: vars(frame),
      steps: ex |> Map.get(:steps, %{}) |> Kernel.||(%{}) |> Map.get(scope_key, %{}),
      building: Map.get(ex, :building),
      directives: Map.get(frame, :directives) || %{},
      body: Map.get(frame, :body),
      content_type: Map.get(frame, :content_type),
      last_value: Map.get(frame, :last_value),
      secrets: Map.get(ex, :secrets, [])
    }
  end

  @doc "The delta from snapshot `before` to snapshot `after_snapshot`."
  @spec diff(map(), map()) :: t()
  def diff(before, after_snapshot) do
    %{
      heads:
        for(
          part <- [:msg, :request, :response],
          delta = head_diff(before.heads[part], after_snapshot.heads[part]),
          delta != nil,
          into: %{},
          do: {part, delta}
        ),
      vars: vars_diff(before.vars, after_snapshot.vars),
      steps:
        changed(before.steps, after_snapshot.steps) |> Map.new(fn {k, v} -> {k, readable(v)} end),
      building:
        if(after_snapshot.building != before.building, do: readable(after_snapshot.building)),
      directives: changed(before.directives, after_snapshot.directives),
      body: body_diff(before, after_snapshot),
      last_value:
        if(after_snapshot.last_value != before.last_value,
          do: {:set, readable(after_snapshot.last_value)},
          else: :unset
        ),
      secrets?: after_snapshot.secrets -- before.secrets != []
    }
  end

  @doc "Whether `delta` changes nothing."
  @spec empty?(t()) :: boolean()
  def empty?(delta) do
    delta.heads == %{} and delta.vars == %{set: %{}, delete: [], outer: %{set: %{}, delete: []}} and
      delta.steps == %{} and is_nil(delta.building) and delta.directives == %{} and
      is_nil(delta.body) and delta.last_value == :unset
  end

  @doc "`frame` with the changes of `delta`; step outputs go to the scope `scope_key`."
  @spec apply(map(), t(), term()) :: map()
  def apply(frame, delta, scope_key) do
    frame
    |> apply_heads(delta.heads)
    |> apply_vars(delta.vars)
    |> apply_steps(delta.steps, scope_key)
    |> apply_building(delta.building)
    |> apply_directives(delta.directives)
    |> apply_body(delta.body)
    |> apply_last_value(delta.last_value)
  end

  # ── heads ──────────────────────────────────────────────────────────────

  defp head_diff(same, same), do: nil
  defp head_diff(nil, _after_head), do: nil
  defp head_diff(_before, nil), do: nil

  defp head_diff(before, after_head) when is_map(before) and is_map(after_head) do
    headers = header_edits(Map.get(before, :headers), Map.get(after_head, :headers))
    before_fields = Map.drop(before, @not_fields)
    after_fields = Map.drop(after_head, @not_fields)
    fields = changed(before_fields, after_fields)
    dropped = Map.keys(before_fields) -- Map.keys(after_fields)

    if headers == [] and fields == %{} and dropped == [],
      do: nil,
      else: %{headers: headers, fields: fields, dropped: dropped}
  end

  defp head_diff(_before, _after_head), do: nil

  # Grouped by name without regard to case; a name whose values changed is
  # deleted and written again (a map's one value is a `:set`), so the
  # other frame's own headers of that name are replaced as the steps
  # replaced them here.
  defp header_edits(same, same), do: []

  defp header_edits(before, after_headers) do
    before_groups = group(before)
    after_groups = group(after_headers)

    deleted =
      for {name, pairs} <- before_groups,
          not Map.has_key?(after_groups, name),
          do: {:delete, pairs |> hd() |> elem(0), nil}

    written =
      for {name, pairs} <- after_groups, Map.get(before_groups, name) != pairs do
        case {after_headers, pairs} do
          {%{}, [{key, value}]} ->
            [{:set, key, value}]

          _list ->
            [{:delete, name, nil} | Enum.map(pairs, fn {key, value} -> {:append, key, value} end)]
        end
      end

    Enum.sort_by(deleted, &elem(&1, 1)) ++
      (written |> Enum.sort_by(&(&1 |> hd() |> elem(1))) |> List.flatten())
  end

  # `%{downcased name => [{name, value}]}`, in the order the pairs come.
  defp group(nil), do: %{}

  defp group(headers) when is_map(headers) or is_list(headers) do
    headers
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      Map.update(
        acc,
        key |> to_string() |> String.downcase(),
        [{to_string(key), value}],
        &(&1 ++ [{to_string(key), value}])
      )
    end)
  end

  defp group(_other), do: %{}

  defp apply_heads(frame, heads) do
    Enum.reduce(heads, frame, fn
      {:msg, delta}, frame ->
        %{frame | msg: apply_head(frame.msg, delta)}

      {part, delta}, frame ->
        %{frame | ex: Map.put(frame.ex, part, apply_head(Map.get(frame.ex, part), delta))}
    end)
  end

  defp apply_head(nil, _delta), do: nil

  defp apply_head(head, delta) do
    head
    |> Map.drop(delta.dropped)
    |> Map.merge(delta.fields)
    |> Map.put(:headers, Enum.reduce(delta.headers, Map.get(head, :headers), &edit_header/2))
  end

  defp edit_header({:delete, name, _value}, headers), do: drop_header(headers, name)

  defp edit_header({:set, name, value}, headers) when is_map(headers) or is_nil(headers),
    do: HeaderUtils.put_header_case_insensitive(headers, name, value)

  defp edit_header({:set, name, value}, headers) when is_list(headers),
    do: drop_header(headers, name) ++ [{name, value}]

  defp edit_header({:append, name, value}, headers) when is_list(headers),
    do: headers ++ [{name, value}]

  defp edit_header({:append, name, value}, headers) when is_map(headers) or is_nil(headers) do
    case HeaderUtils.get_header_case_insensitive(headers, name) do
      nil -> HeaderUtils.put_header_case_insensitive(headers, name, value)
      _present -> append_value(headers, name, value)
    end
  end

  defp append_value(headers, name, value) do
    wanted = String.downcase(name)

    Map.new(headers, fn {key, old} ->
      if String.downcase(to_string(key)) == wanted,
        do: {key, List.wrap(old) ++ List.wrap(value)},
        else: {key, old}
    end)
  end

  defp drop_header(nil, _name), do: nil

  defp drop_header(headers, name) do
    wanted = String.downcase(name)
    kept = Enum.reject(headers, fn {key, _value} -> String.downcase(to_string(key)) == wanted end)
    if is_map(headers), do: Map.new(kept), else: kept
  end

  # ── variables ──────────────────────────────────────────────────────────

  defp vars(%{phase: :request, msg: %{} = request}), do: Map.get(request, :pipeline_vars) || %{}
  defp vars(frame), do: Map.get(frame.ex, :vars) || %{}

  defp put_vars(%{phase: :request, msg: %{} = request} = frame, vars) do
    request =
      if map_size(vars) == 0,
        do: Map.delete(request, :pipeline_vars),
        else: Map.put(request, :pipeline_vars, vars)

    %{frame | msg: request}
  end

  defp put_vars(frame, vars), do: %{frame | ex: Map.put(frame.ex, :vars, vars)}

  defp vars_diff(before, after_vars) do
    outer = Location.outer_key()

    %{
      set: changed(Map.delete(before, outer), Map.delete(after_vars, outer)),
      delete: Map.keys(Map.delete(before, outer)) -- Map.keys(after_vars),
      outer: %{
        set: changed(outer_map(before), outer_map(after_vars)),
        delete: Map.keys(outer_map(before)) -- Map.keys(outer_map(after_vars))
      }
    }
  end

  defp outer_map(vars) do
    case Map.get(vars, Location.outer_key()) do
      %{} = map -> map
      _none -> %{}
    end
  end

  defp apply_vars(frame, %{set: set, delete: delete, outer: outer}) do
    if set == %{} and delete == [] and outer == %{set: %{}, delete: []} do
      frame
    else
      vars = frame |> vars() |> Map.drop(delete) |> Map.merge(set)

      vars =
        case outer do
          %{set: outer_set, delete: []} when outer_set == %{} ->
            vars

          %{set: outer_set, delete: outer_delete} ->
            merged = vars |> outer_map() |> Map.drop(outer_delete) |> Map.merge(outer_set)
            Map.put(vars, Location.outer_key(), merged)
        end

      put_vars(frame, vars)
    end
  end

  # ── the rest ───────────────────────────────────────────────────────────

  defp apply_steps(frame, steps, _scope_key) when steps == %{}, do: frame

  defp apply_steps(frame, steps, scope_key) do
    all = Map.get(frame.ex, :steps) || %{}
    scope = all |> Map.get(scope_key, %{}) |> Map.merge(steps)
    %{frame | ex: Map.put(frame.ex, :steps, Map.put(all, scope_key, scope))}
  end

  defp apply_building(frame, nil), do: frame

  defp apply_building(frame, building) do
    case Map.get(frame.ex, :building) do
      %{} = current ->
        own = Map.take(building, [:status, :headers, :body, :step_id, :written?, :would_write?])
        %{frame | ex: Map.put(frame.ex, :building, Map.merge(current, own))}

      _none ->
        frame
    end
  end

  defp apply_directives(frame, directives) when directives == %{}, do: frame

  defp apply_directives(frame, directives),
    do: %{frame | directives: Map.merge(Map.get(frame, :directives) || %{}, directives)}

  defp body_diff(before, after_snapshot) do
    if before.body != after_snapshot.body or before.content_type != after_snapshot.content_type,
      do: %{body: inline(after_snapshot.body), content_type: after_snapshot.content_type}
  end

  defp apply_body(frame, nil), do: frame

  defp apply_body(frame, %{body: body, content_type: content_type}),
    do: %{frame | body: body, content_type: content_type}

  defp apply_last_value(frame, :unset), do: frame
  defp apply_last_value(frame, {:set, value}), do: Map.put(frame, :last_value, value)

  # The keys of `after_map` whose values differ from `before`'s.
  defp changed(before, after_map) when is_map(before) and is_map(after_map) do
    for {key, value} <- after_map,
        Map.get(before, key, :__absent__) != value,
        into: %{},
        do: {key, value}
  end

  defp changed(_before, after_map) when is_map(after_map), do: after_map
  defp changed(_before, _after_map), do: %{}

  defp inline(nil), do: nil
  defp inline(body) when Body.is_body(body), do: {:inline, Body.read(body)}
  defp inline(other), do: other

  # A value that may hold a body handle, read: plain data stays as it is.
  defp readable(value) when is_tuple(value) and Body.is_body(value), do: Body.read(value)

  defp readable(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, readable(value)} end)

  defp readable(list) when is_list(list), do: Enum.map(list, &readable/1)
  defp readable(other), do: other
end
