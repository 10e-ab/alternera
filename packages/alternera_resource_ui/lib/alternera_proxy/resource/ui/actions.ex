defmodule AlterneraProxy.Resource.UI.Actions do
  @moduledoc """
  The declared actions of a resource (`action :id, "Label"` in its `ui`):
  who may run one, what it asks for, and running it. The host's buttons,
  its dialog (`AlterneraProxy.Resource.UI.ActionRunner`) and the contract
  kit's harness all run actions through here, so an action behaves the same
  wherever it is drawn.

  An action with `run:` runs that Ash action of the resource with the
  context's tenant and actor: the policies decide, the history records the
  change. Its input is the Ash action's public arguments and the attributes
  it accepts. An action with `handler:` calls
  `c:AlterneraProxy.Resource.UI.ActionHandler.handle_action/4` with the
  arguments it declares. A selection runs the action once per record, so
  each record gets its own policy check and version.
  """

  require Logger

  alias AlterneraProxy.Resource.Extension.Action
  alias AlterneraProxy.Resource.UI
  alias AlterneraProxy.Resource.UI.Context
  alias AlterneraProxy.Resource.UI.Host

  @typedoc "An input the dialog asks for."
  @type input :: %{
          name: atom(),
          type: module(),
          constraints: keyword(),
          label: String.t(),
          description: String.t() | nil,
          default: term(),
          required?: boolean()
        }

  @typedoc "What running an action came to."
  @type result :: %{
          status: :ok | :error,
          message: String.t(),
          failed: [%{key: String.t(), message: String.t()}],
          open: tuple() | nil,
          download: {String.t(), iodata()} | nil
        }

  @doc "The actions of `actions` that act on `on` (`:resource`, `:record` or `:selection`)."
  @spec on([Action.t()], Action.on()) :: [Action.t()]
  def on(actions, on), do: Enum.filter(actions, &(&1.on == on))

  @doc """
  Whether the viewer may run `action`: a read-only action always, any other
  only with `can_write?`. The resource's policies still decide when it runs.
  """
  @spec allowed?(Action.t(), Context.t()) :: boolean()
  def allowed?(%Action{read_only: true}, _ctx), do: true
  def allowed?(%Action{}, %Context{can_write?: can_write?}), do: can_write? == true

  @doc """
  Whether to offer `action` for `record` (nil for the resource or a
  selection): allowed, and its `visible` function, if any, says yes. A
  `visible` function that raises is logged and hides the action.
  """
  @spec offered?(Action.t(), struct() | nil, Context.t()) :: boolean()
  def offered?(action, record, ctx), do: allowed?(action, ctx) and visible?(action, record, ctx)

  defp visible?(%Action{visible: nil}, _record, _ctx), do: true
  defp visible?(%Action{visible: _}, nil, _ctx), do: true

  defp visible?(%Action{visible: {module, function}, id: id}, record, ctx) do
    apply(module, function, [record, ctx]) == true
  rescue
    error ->
      Logger.error(
        "Resource action #{inspect(id)}: #{inspect(module)}.#{function}/2 raised: " <>
          Exception.message(error)
      )

      false
  end

  @doc "The inputs the dialog asks for, in order."
  @spec inputs(module(), Action.t()) :: [input()]
  def inputs(_resource, %Action{handler: handler, arguments: arguments})
      when not is_nil(handler) do
    for argument <- arguments do
      %{
        name: argument.name,
        type: Ash.Type.get_type(argument.type),
        constraints: argument.constraints || [],
        label: argument.label || label(argument.name),
        description: argument.description,
        default: argument.default,
        required?: argument.allow_nil? == false
      }
    end
  end

  def inputs(resource, %Action{run: run}) do
    action = Ash.Resource.Info.action(resource, run)

    arguments =
      for argument <- action.arguments, Map.get(argument, :public?, true) do
        %{
          name: argument.name,
          type: argument.type,
          constraints: argument.constraints || [],
          label: label(argument.name),
          description: argument.description,
          default: static(argument.default),
          required?: argument.allow_nil? == false
        }
      end

    attributes =
      for name <- Map.get(action, :accept, []) || [],
          attribute = Ash.Resource.Info.attribute(resource, name),
          attribute.public? do
        %{
          name: attribute.name,
          type: attribute.type,
          constraints: attribute.constraints || [],
          label: label(attribute.name),
          description: attribute.description,
          default: if(action.type == :create, do: static(attribute.default)),
          required?: action.type == :create and attribute.allow_nil? == false
        }
      end

    attributes ++ arguments
  end

  defp static(default) when is_function(default), do: nil
  defp static({_m, _f, _a}), do: nil
  defp static(default), do: default

  @doc false
  def label(name),
    do: name |> to_string() |> String.replace("_", " ") |> String.capitalize()

  @doc """
  What the dialog shows first for `target`: on one record, each input
  that is one of its attributes holds the record's value (string keys, as
  the dialog's params), so an update starts from what is there. Elsewhere
  nothing; the inputs show their defaults.
  """
  @spec prefill([input()], :resource | {:record, struct()} | {:selection, [struct()]}) :: map()
  def prefill(inputs, {:record, %resource{} = record}) do
    for input <- inputs,
        Ash.Resource.Info.attribute(resource, input.name),
        value = Map.get(record, input.name),
        not is_nil(value) and String.Chars.impl_for(value) != nil,
        into: %{},
        do: {to_string(input.name), value}
  end

  def prefill(_inputs, _target), do: %{}

  @doc """
  The dialog's params (string keys) cast to the inputs' types:
  `{:ok, input}` with atom keys, or `{:error, %{name => message}}`. A blank
  value is nil; a required input that is nil is refused; a missing one
  takes its default.

  With `clear: true` (one record, its values prefilled) an optional input
  without a default that the reader emptied is passed as nil, so the
  action clears it; otherwise a blank input is left out (unchanged).
  """
  @spec cast([input()], map(), keyword()) :: {:ok, map()} | {:error, %{atom() => String.t()}}
  def cast(inputs, params, opts \\ []) do
    clear? = Keyword.get(opts, :clear, false)

    {values, errors} =
      Enum.reduce(inputs, {%{}, %{}}, fn input, {values, errors} ->
        key = to_string(input.name)

        case cast_one(input, Map.get(params, key)) do
          {:ok, nil} ->
            if clear? and Map.has_key?(params, key) and is_nil(input.default),
              do: {Map.put(values, input.name, nil), errors},
              else: {values, errors}

          {:ok, value} ->
            {Map.put(values, input.name, value), errors}

          {:error, message} ->
            {values, Map.put(errors, input.name, message)}
        end
      end)

    if errors == %{}, do: {:ok, values}, else: {:error, errors}
  end

  defp cast_one(input, raw) do
    raw = if is_binary(raw) and String.trim(raw) == "", do: nil, else: raw
    raw = if is_nil(raw) and input.type == Ash.Type.Boolean, do: false, else: raw

    cond do
      is_nil(raw) and input.required? and is_nil(input.default) ->
        {:error, "is required"}

      is_nil(raw) ->
        {:ok, input.default}

      true ->
        with {:ok, value} <- Ash.Type.cast_input(input.type, raw, input.constraints),
             {:ok, value} <- Ash.Type.apply_constraints(input.type, value, input.constraints) do
          {:ok, value}
        else
          {:error, error} -> {:error, cast_message(error)}
          :error -> {:error, "is invalid"}
        end
    end
  end

  defp cast_message(error) when is_binary(error), do: error

  defp cast_message(errors) when is_list(errors) do
    case Keyword.keyword?(errors) && Keyword.get(errors, :message) do
      message when is_binary(message) -> interpolate(message, errors)
      _ -> Enum.map_join(errors, "; ", &cast_message/1)
    end
  end

  defp cast_message(_error), do: "is invalid"

  defp interpolate(message, vars) do
    Enum.reduce(vars, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string_safe(value))
    end)
  end

  defp to_string_safe(value) do
    if String.Chars.impl_for(value), do: to_string(value), else: inspect(value)
  end

  @doc """
  Runs `action` on `target` (`:resource`, `{:record, record}` or
  `{:selection, records}`) with the cast `input`. Every error is logged.
  """
  @spec run(
          module(),
          Action.t(),
          :resource | {:record, struct()} | {:selection, [struct()]},
          map(),
          Context.t()
        ) ::
          result()
  def run(resource, %Action{} = action, target, input, %Context{} = ctx) do
    if allowed?(action, ctx) do
      do_run(resource, action, target, input, ctx)
    else
      Logger.warning(
        "Resource action #{inspect(action.id)} on #{inspect(resource)} refused in tenant " <>
          "#{ctx.tenant_id}: the viewer may not write"
      )

      error("Only a tenant administrator may run #{action.label}")
    end
  end

  defp do_run(resource, %Action{handler: handler} = action, target, input, ctx)
       when not is_nil(handler) do
    case handler.handle_action(action.id, target, input, ctx) do
      {:ok, message} ->
        ok(message)

      {:ok, message, open: target} ->
        %{ok(message) | open: target}

      {:ok, message, download: {name, data}} ->
        %{ok(message) | download: {name, data}}

      {:error, message} ->
        Logger.warning(
          "Resource action #{inspect(action.id)} on #{inspect(resource)}: #{message}"
        )

        error(message)

      other ->
        Logger.error(
          "Resource action #{inspect(action.id)}: #{inspect(handler)}.handle_action/4 answered " <>
            inspect(other)
        )

        error("#{action.label} failed")
    end
  rescue
    exception ->
      Logger.error(
        "Resource action #{inspect(action.id)}: #{inspect(handler)}.handle_action/4 raised: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      error("#{action.label} failed")
  end

  defp do_run(resource, action, {:selection, records}, input, ctx) do
    failed =
      for record <- records,
          {:error, message} <- [run_ash(resource, action, {:record, record}, input, ctx)],
          do: %{key: key(resource, record), message: message}

    done = length(records) - length(failed)

    %{
      ok("#{action.label}: #{done} of #{length(records)} done")
      | status: if(failed == [], do: :ok, else: :error),
        failed: failed
    }
  end

  defp do_run(resource, action, target, input, ctx) do
    case run_ash(resource, action, target, input, ctx) do
      :ok -> ok("#{action.label}: done")
      {:error, message} -> error("#{action.label} failed: #{message}")
    end
  end

  defp run_ash(resource, action, target, input, ctx) do
    ash_action = Ash.Resource.Info.action(resource, action.run)

    case call(resource, action.run, ash_action.type, target, input, ctx) do
      :unfit ->
        # Rule 10 matches the Ash action's type to `on`; a host that sends
        # another target (a forged event) lands here.
        Logger.error(
          "Resource action #{inspect(action.id)} runs #{inspect(action.run)} " <>
            "(#{ash_action.type}), which cannot act on #{inspect(target_kind(target))}"
        )

        {:error, "#{action.label} cannot act on that"}

      {:error, error} ->
        Logger.warning(
          "Resource action #{inspect(action.id)} (#{inspect(action.run)}) on #{inspect(resource)} " <>
            "in tenant #{ctx.tenant_id} failed: #{inspect(error)}"
        )

        {:error, Enum.map_join(Host.impl().field_errors(error), "; ", &message/1)}

      _ok ->
        :ok
    end
  end

  defp call(_resource, run, :update, {:record, record}, input, ctx),
    do: record |> Ash.Changeset.for_update(run, input, UI.opts(ctx)) |> Ash.update()

  defp call(_resource, run, :destroy, {:record, record}, input, ctx),
    do: record |> Ash.Changeset.for_destroy(run, input, UI.opts(ctx)) |> Ash.destroy()

  defp call(resource, run, :create, :resource, input, ctx),
    do: resource |> Ash.Changeset.for_create(run, input, UI.opts(ctx)) |> Ash.create()

  defp call(resource, run, :action, :resource, input, ctx),
    do: resource |> Ash.ActionInput.for_action(run, input, UI.opts(ctx)) |> Ash.run_action()

  defp call(_resource, _run, _type, _target, _input, _ctx), do: :unfit

  defp target_kind({kind, _}), do: kind
  defp target_kind(kind), do: kind

  defp message(%{field: nil, message: message}), do: message
  defp message(%{field: field, message: message}), do: "#{label(field)}: #{message}"

  defp key(resource, record) do
    field =
      AlterneraProxy.Resource.Info.lookup_key(resource) ||
        hd(Ash.Resource.Info.primary_key(resource))

    to_string(Map.get(record, field))
  end

  defp ok(message), do: %{status: :ok, message: message, failed: [], open: nil, download: nil}
  defp error(message), do: %{ok(message) | status: :error}
end
