defmodule ReactiveProxy.Pipelines.ApiActions do
  @moduledoc """
  The bodies of the pipeline capabilities a program reaches over the
  JSON:API (generic actions on `Pipelines.Pipeline`) and over MCP (actions
  on `Mcp.PipelinesTools`): each surface declares the action's arguments
  and policy, and both run the function here with the action's arguments
  and context, so the two answer the same input with the same result.

  Every function takes the arguments (atom keys, as Ash hands them) and
  the action context (`:actor`, `:tenant`), and returns `{:ok, map}` or
  `{:error, error}`, an Ash error the JSON:API renders with its status
  (a missing pipeline or exchange is 404, a bad argument 400) and MCP as
  its message. A failure is logged before it is returned.
  """

  require Logger

  alias Ash.Error.Action.InvalidArgument
  alias Ash.Error.Query.NotFound
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Pipelines.MatchTest
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Preview
  alias ReactiveProxy.Pipelines.Validation
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Testing.ExchangeSnapshot

  @doc """
  `Pipelines.Validation.validate/2` on the arguments: a create check, or
  with `pipeline_id` an update check against that stored pipeline.
  """
  @spec validate(map(), map()) :: {:ok, Validation.result()} | {:error, term()}
  def validate(arguments, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, pipeline} <- stored(Map.get(arguments, :pipeline_id), tenant_id, context) do
      # An argument left out arrives as nil; it is not a change.
      attrs = arguments |> Map.delete(:pipeline_id) |> Map.reject(fn {_k, v} -> is_nil(v) end)

      {:ok,
       Validation.validate(attrs,
         tenant_id: tenant_id,
         pipeline: pipeline,
         actor: Map.get(context, :actor)
       )}
    end
  end

  @preview_fields [
    :name,
    :host_pattern,
    :conditions,
    :on_receive,
    :on_send,
    :on_error,
    :deadline_ms
  ]

  @doc """
  `Pipelines.Preview` of a pipeline against a recorded exchange, as the
  editor's preview shows it: masked for the actor, made JSON-ready
  (`Preview.external/1`). Nothing is sent, recorded or written.

  The pipeline is the stored one (`pipeline_id`) with any of
  #{Enum.map_join(@preview_fields, ", ", &"`#{&1}`")} given replacing its
  own, or, without `pipeline_id`, those given alone (an unsaved
  pipeline). The exchange is `exchange_id`, else the stored pipeline's
  linked exchange, else the pipeline's copy of it once it is no longer
  stored. The result carries `exchange`: its id, and `copy_at` when the
  copy was used.
  """
  @spec preview(map(), map()) :: {:ok, map()} | {:error, term()}
  def preview(arguments, context) do
    actor = Map.get(context, :actor)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, stored} <- stored(Map.get(arguments, :pipeline_id), tenant_id, context),
         {:ok, exchange, source} <-
           preview_exchange(Map.get(arguments, :exchange_id), stored, actor, tenant_id) do
      pipeline = preview_pipeline(stored, arguments, tenant_id)
      run_preview(pipeline, exchange, source, actor, tenant_id)
    end
  end

  defp preview_pipeline(stored, arguments, tenant_id) do
    base =
      case stored do
        nil -> %{host_pattern: "", conditions: [], on_receive: [], on_send: [], on_error: []}
        pipeline -> Map.take(pipeline, [:id | @preview_fields])
      end

    given = arguments |> Map.take(@preview_fields) |> Map.reject(fn {_k, v} -> is_nil(v) end)
    base |> Map.merge(given) |> Map.put(:tenant_id, tenant_id)
  end

  defp preview_exchange(exchange_id, _stored, actor, tenant_id) when is_binary(exchange_id) do
    case Preview.load_exchange(exchange_id, actor, tenant_id) do
      {:ok, exchange} -> {:ok, exchange, %{id: exchange_id}}
      :gone -> {:error, NotFound.exception(resource: HttpExchange, primary_key: exchange_id)}
      :error -> {:error, "Exchange #{exchange_id} could not be read"}
    end
  end

  defp preview_exchange(nil, %{source_exchange_id: id} = stored, actor, tenant_id)
       when is_binary(id) do
    case Preview.load_exchange(id, actor, tenant_id) do
      {:ok, exchange} -> {:ok, exchange, %{id: id}}
      :gone -> linked_copy(stored, id, tenant_id)
      :error -> {:error, "The linked exchange #{id} could not be read"}
    end
  end

  defp preview_exchange(nil, _stored, _actor, _tenant_id) do
    Logger.info("Pipeline preview asked for without an exchange")

    {:error,
     invalid(
       :exchange_id,
       "no exchange to preview against: pass exchange_id, or link the pipeline to an exchange"
     )}
  end

  # The pipeline's copy of its linked exchange, made when it was linked, for
  # once the exchange itself is gone (`linked_exchange_snapshot`).
  defp linked_copy(stored, id, tenant_id) do
    case Map.get(stored, :linked_exchange_snapshot) do
      %{"exchange_id" => ^id} = copy ->
        Logger.info("Pipeline preview: exchange #{id} is gone; previewing against the copy")

        {:ok, ExchangeSnapshot.as_exchange(copy, tenant_id),
         %{id: id, copy_at: Map.get(stored, :linked_exchange_snapshot_at)}}

      _none ->
        Logger.info("Pipeline preview: the linked exchange #{id} is gone and has no copy")
        {:error, NotFound.exception(resource: HttpExchange, primary_key: id)}
    end
  end

  # A preview that raises is a failed request, not a crashed caller.
  defp run_preview(pipeline, exchange, source, actor, tenant_id) do
    result =
      pipeline
      |> Preview.run(exchange)
      |> Preview.mask(MaskingAccess.scope(actor, tenant_id))
      |> Map.put(:exchange, source)
      |> Preview.external()

    {:ok, result}
  rescue
    error ->
      Logger.error(
        "Pipeline preview failed for exchange #{source.id}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      {:error, "The preview failed: #{Exception.message(error)}"}
  end

  @doc """
  `Pipelines.MatchTest.run/3` on the arguments (`method`, `url`,
  `headers`, and `pipeline_id` for `matched`), JSON-ready.
  """
  @spec match_test(map(), map()) :: {:ok, map()} | {:error, term()}
  def match_test(arguments, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, result} <-
           MatchTest.run(tenant_id, arguments, pipeline_id: Map.get(arguments, :pipeline_id)) do
      {:ok, Preview.external(result)}
    end
  end

  @doc false
  @spec tenant(map()) :: {:ok, String.t()} | {:error, term()}
  def tenant(context) do
    case Map.get(context, :tenant) do
      nil ->
        Logger.warning("Pipeline API action called without a tenant")
        {:error, invalid(:tenant, "no tenant selected: switch to a tenant first")}

      tenant_id ->
        {:ok, to_string(tenant_id)}
    end
  end

  @doc false
  @spec stored(String.t() | nil, String.t(), map()) :: {:ok, struct() | nil} | {:error, term()}
  def stored(nil, _tenant_id, _context), do: {:ok, nil}

  def stored(id, tenant_id, context) do
    case Ash.get(Pipeline, id, actor: Map.get(context, :actor), tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.warning(
          "Pipeline #{id} of tenant #{tenant_id} could not be read: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc false
  @spec invalid(atom(), String.t()) :: Exception.t()
  def invalid(field, message), do: InvalidArgument.exception(field: field, message: message)
end
