defmodule AlterneraProxy.Testing.PipelineTestCreator do
  @moduledoc """
  Pipeline tests captured from live traffic (spec 067 S9, FR-047 to
  FR-053): `pipeline` as a value of `ALTERNERA-PROXY-TEST-CREATE`, `-UPDATE`
  and `-DELETE`, beside `mock` and `spy`. `AutoMockDispatch` calls it, after
  the same gates a mock's capture passes (a forward-door client whose proxy
  user has `test_control_headers`, the tenant's switches), in a task.

    * **CREATE** saves the recorded exchange as a test of the innermost
      pipeline that applied (the endpoint, not its wrappers), with its
      snapshot taken from a run on the stored inputs
      (`PipelineTests.save/5`). The depth and URL filters a mock's capture
      obeys apply (`AutoMockCreator.capture_skip_reason/3`). A request that
      already has a test with that owner, test id and input digest is not
      saved again. An exchange no pipeline applied to creates nothing.
    * **UPDATE** refreshes the matching tests' stubs and re-takes the
      snapshot at once (`PipelineTests.refresh/4`).
    * **DELETE** removes the tests with that test id.

  The header is needed only on the request that enters the pipelines: its
  Request steps' calls become stubs through the parent-exchange link
  (`PipelineTestFromExchange`), and the proxy copies no test header onto
  them.

  The recording and the pipeline executions may still be on their way to
  the database when the task starts (both are written asynchronously), so
  the exchange is read, and the test built, with a few short retries.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Pipelines.TestRun
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.AutoMockCreator
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestFromExchange
  alias AlterneraProxy.Testing.PipelineTests

  @attempts 10
  @pause_ms 500

  @doc "CREATE: saves `view`'s exchange as a pipeline test, unless filtered out or saved already."
  @spec create_from_view(map(), String.t(), String.t(), map()) ::
          {:ok, PipelineTest.t()} | {:skipped, atom()} | {:error, term()}
  def create_from_view(view, test_id, tenant_id, opts) do
    with nil <- AutoMockCreator.capture_skip_reason(view, tenant_id, opts),
         {:ok, exchange} <- read_exchange(view, tenant_id),
         {:ok, owner} <- owner(exchange),
         {:ok, params} <- built(exchange, owner, tenant_id),
         :new <- saved_already(test_id, owner, params, tenant_id) do
      case PipelineTests.save(params, owner, SystemActor.new(), tenant_id,
             capture_test_id: test_id,
             labels: Map.get(opts, :labels) || %{}
           ) do
        {:ok, test} ->
          case PipelineTestFromExchange.cut_note(test) do
            nil ->
              Logger.info("[PipelineTestCreator] Saved test #{test.id} of pipeline #{owner}")

            note ->
              Logger.warning(
                "[PipelineTestCreator] Saved test #{test.id} of pipeline #{owner}. #{note}"
              )
          end

          {:ok, test}

        {:error, message} = error ->
          Logger.warning("[PipelineTestCreator] Could not save a test of #{owner}: #{message}")
          error
      end
    else
      {:skipped, reason} = skipped ->
        Logger.info("[PipelineTestCreator] Not capturing #{view_url(view)}: #{reason}")
        skipped

      {:error, reason} = error ->
        Logger.warning(
          "[PipelineTestCreator] Not capturing #{view_url(view)}: #{inspect(reason)}"
        )

        error
    end
  end

  @doc "UPDATE: refreshes the tests with `test_id` that this exchange's request matches."
  @spec update_from_view(map(), String.t(), String.t()) :: :ok
  def update_from_view(view, test_id, tenant_id) do
    with {:ok, exchange} <- read_exchange(view, tenant_id),
         {:ok, owner} <- owner(exchange),
         {:ok, params} <- built(exchange, owner, tenant_id) do
      captured(test_id, tenant_id)
      |> Enum.filter(
        &(to_string(&1.pipeline_id) == owner and &1.input_digest == params.input_digest)
      )
      |> case do
        [] ->
          Logger.info(
            "[PipelineTestCreator] Not updating from #{view_url(view)}: no test #{test_id} of this request"
          )

        tests ->
          Enum.each(tests, &PipelineTests.refresh(&1, params, SystemActor.new(), tenant_id))
      end
    else
      {:skipped, reason} ->
        Logger.info("[PipelineTestCreator] Not updating from #{view_url(view)}: #{reason}")

      other ->
        Logger.warning(
          "[PipelineTestCreator] Not updating from #{view_url(view)}: #{inspect(other)}"
        )
    end

    :ok
  end

  @doc "DELETE: removes the pipeline tests captured with `test_id`."
  @spec delete(String.t(), String.t()) :: :ok
  def delete(test_id, tenant_id) do
    for test <- captured(test_id, tenant_id) do
      case PipelineTest.destroy(test, actor: SystemActor.new(), tenant: tenant_id) do
        :ok ->
          :ok

        {:error, error} ->
          Logger.error(
            "[PipelineTestCreator] Could not delete test #{test.id}: #{inspect(error)}"
          )
      end
    end

    :ok
  end

  # -- helpers ---------------------------------------------------------------

  defp read_exchange(view, tenant_id) do
    id = Map.get(view, :id) || Map.get(view, :exchange_id)

    retrying(fn ->
      case Ash.get(HttpExchange, id, actor: SystemActor.new(), tenant: tenant_id) do
        {:ok, exchange} ->
          {:ok, exchange}

        {:error, error} ->
          if not_found?(error) do
            :retry
          else
            Logger.error("[PipelineTestCreator] Could not read exchange #{id}: #{inspect(error)}")
            {:error, error}
          end
      end
    end)
  end

  # Not written yet: the recording is batched.
  defp not_found?(%Ash.Error.Invalid{errors: errors}), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(_error), do: false

  defp owner(exchange) do
    case PipelineTestFromExchange.owner_choices(exchange) do
      [innermost | _outer] -> {:ok, innermost}
      [] -> {:skipped, :no_pipeline}
    end
  end

  # The executions that name the calls are written after the exchange, so a
  # build whose snapshot misses a call's stub is tried again.
  defp built(exchange, owner, tenant_id) do
    retrying(fn ->
      with {:ok, params} <-
             PipelineTestFromExchange.build(exchange, owner, SystemActor.new(), tenant_id),
           :ok <- complete(params, owner, tenant_id) do
        {:ok, params}
      else
        # A refusal (cut off, not applied) is final; only a missing stub waits.
        {:error, _message} = refused -> refused
        :retry -> :retry
      end
    end)
  end

  # Whether the built test runs on the saved pipelines without a missing
  # stub: the sign that every execution has been read.
  defp complete(params, owner, tenant_id) do
    test = %{
      owner_id: owner,
      input: %{
        method: params.input["method"],
        url: params.input["url"],
        headers: params.input["headers"] || %{},
        body: params.input["body"]
      },
      upstream: Enum.find(params.stubs, &(&1.kind == :upstream)),
      calls: Enum.filter(params.stubs, &(&1.kind == :call)),
      seed: []
    }

    case TestRun.run(test, PipelineTests.tenant_pipelines(tenant_id), tenant_id: tenant_id) do
      %{outcome: :error, detail: %{reason: :no_stub_for_call}} -> :retry
      _ran -> :ok
    end
  end

  defp saved_already(test_id, owner, params, tenant_id) do
    if Enum.any?(
         captured(test_id, tenant_id),
         &(to_string(&1.pipeline_id) == owner and &1.input_digest == params.input_digest)
       ),
       do: {:skipped, :already_exists},
       else: :new
  end

  defp captured(test_id, tenant_id) do
    PipelineTest
    |> Ash.Query.filter(capture_test_id == ^test_id)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, tests} ->
        tests

      {:error, error} ->
        Logger.error("[PipelineTestCreator] Could not read tests #{test_id}: #{inspect(error)}")
        []
    end
  end

  defp retrying(fun, attempt \\ 1) do
    case fun.() do
      :retry when attempt < @attempts ->
        Process.sleep(@pause_ms)
        retrying(fun, attempt + 1)

      :retry ->
        {:error, :not_recorded_in_time}

      result ->
        result
    end
  end

  defp view_url(view), do: Map.get(view, :url) || "exchange #{Map.get(view, :id)}"
end
