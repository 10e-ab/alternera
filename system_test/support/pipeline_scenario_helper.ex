defmodule Alternera.SystemTest.PipelineScenarioHelper do
  @moduledoc """
  Shared plumbing for the pipeline system tests of feature 043
  (`pipeline_respond_test.exs`, `pipeline_on_error_test.exs`,
  `pipeline_upstream_failure_test.exs`, `pipeline_choice_try_test.exs`,
  `pipeline_call_test.exs`): creating pipelines with sections over the
  JSON:API, recompiling a compiled tenant after every change so it keeps
  its mode, and sweeping the pipelines a file created (by name prefix) on
  entry and exit.
  """

  import ExUnit.Assertions

  require Logger

  alias Alternera.Accounts.ProxyUser
  alias Alternera.Proxy.Authenticator
  alias Alternera.SystemTest.SystemTestHelper

  @restored_settings [
    :allowed_inbound_protocols,
    :inbound_protocol_preference,
    :ssl_skip_verification_hostnames
  ]

  @doc "The JSON:API base URL of the running Phoenix server (`API_BASE_URL` for a playground)."
  def api_base do
    base =
      System.get_env("API_BASE_URL") ||
        "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}"

    base <> "/api"
  end

  @doc """
  The context a test file runs with: the system test tenant, its API key,
  whether it runs compiled, and `prefix`, the name prefix of every
  pipeline the file creates. Sweeps leftovers now and on exit.
  """
  def setup_context!(prefix) do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()
    {:ok, mode} = SystemTestHelper.get_evaluation_mode_via_api(tenant.id)

    ctx = %{
      tenant: tenant,
      api_key: api_key,
      compiled?: String.starts_with?(mode, "compiled"),
      prefix: prefix
    }

    # The HTTP/2 cases switch the tenant's inbound protocol and TLS skip
    # list; both are put back on exit.
    original = Map.take(tenant, @restored_settings)

    sweep(ctx)

    ExUnit.Callbacks.on_exit(fn ->
      sweep(ctx)

      case SystemTestHelper.update_tenant_via_api(tenant.id, original) do
        {:ok, _} -> :ok
        {:error, error} -> Logger.error("Failed to restore tenant settings: #{inspect(error)}")
      end
    end)

    ctx
  end

  @doc """
  Creates a pipeline named `"<prefix> <name>"` for the context's host
  (`ctx.host_pattern`; `localhost` unless a `PipelineMatrix` reverse row
  set the site's host), matching paths that start with `path_prefix`, with
  `sections` (`before`, `implementation`, `after`, `on_error`,
  `deadline_ms`, `priority`, `body_max_bytes`, `over_limit`; the old
  `on_receive`, `on_send` and `continue` are converted with
  `SystemTestHelper.with_sections/1`). Returns its id.
  """
  def create_pipeline!(ctx, name, path_prefix, sections) do
    conditions =
      if path_prefix,
        do: [%{"type" => "path", "operator" => "starts_with", "pattern" => path_prefix}],
        else: []

    attrs =
      Map.merge(
        %{
          name: "#{ctx.prefix} #{name}",
          enabled: true,
          host_pattern: Map.get(ctx, :host_pattern, "localhost"),
          priority: 1,
          tenant_id: ctx.tenant.id,
          conditions: conditions
        },
        SystemTestHelper.with_sections(sections)
      )

    url = "#{api_base()}/tenants/#{ctx.tenant.id}/pipelines"
    body = Jason.encode!(%{data: %{type: "pipeline", attributes: attrs}})

    id =
      case Req.post(url, body: body, headers: auth_headers(ctx.api_key), retry: false) do
        {:ok, %{status: status, body: resp}} when status in [200, 201] ->
          get_in(resp, ["data", "id"])

        other ->
          flunk("failed to create pipeline #{attrs.name}: #{inspect(other)}")
      end

    propagate(ctx)
    id
  end

  @doc "The exchange recorded for `test_id`, waiting for the recorder."
  def recorded!(ctx, test_id) do
    found = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id, timeout: 10_000)
    assert found != nil, "exchange #{test_id} was not recorded"
    found
  end

  @doc "A Rewrite step setting header `name` to `value`."
  def set_header(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  @doc "A Respond step."
  def respond(status, body, extra \\ %{}),
    do: %{
      "plugin" => "respond",
      "settings" =>
        Map.merge(%{"status" => status, "body" => body, "content_type" => "text/plain"}, extra)
    }

  @doc "A Fail step."
  def fail(type, message, extra \\ %{}),
    do: %{
      "plugin" => "fail",
      "settings" => Map.merge(%{"type" => type, "message" => message}, extra)
    }

  @doc "A Transform step with `actions` (and `extra` settings: source, target, content_type)."
  def transform(actions, extra \\ %{}),
    do: %{"plugin" => "transform", "settings" => Map.merge(%{"actions" => actions}, extra)}

  @doc "A Lua Script step."
  def script(source, extra \\ %{}),
    do: %{
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  @doc "A Validate step with a JSON Schema."
  def validate(schema), do: %{"plugin" => "validate", "settings" => %{"schema" => schema}}

  @doc "A Configuration step (`retry_policy`, `timeout_ms`, `protocol_preference`)."
  def configuration(settings), do: %{"plugin" => "configuration", "settings" => settings}

  @doc "A Call step running the pipeline `pipeline_id`."
  def call(pipeline_id), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => pipeline_id}}

  @doc "An Upstream step: the site's upstream answers, the matched set ends (the old `continue: false`)."
  def upstream_step, do: %{"type" => "upstream"}

  @doc "A Continue step: the next matched pipeline, then the upstream (the old `continue: true`)."
  def continue_step, do: %{"type" => "continue"}

  @doc "A Request step."
  def request(settings), do: %{"plugin" => "request", "settings" => settings}

  @doc """
  A proxy user pipelines may act as, for Request steps (`request_as/2`);
  removed when the run ends.
  """
  def caller!(ctx) do
    {:ok, caller} =
      ProxyUser.create(
        %{
          tenant_id: ctx.tenant.id,
          display_name: "#{ctx.prefix} caller #{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}",
          auth_methods: [:password],
          auth_match: :any,
          active: true,
          pipelines_may_act_as: true
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

    SystemTestHelper.ResourceTracker.track_proxy_user(caller.id)
    caller
  end

  @doc "A Request step acting as `caller` (`caller!/1`)."
  def request_as(caller, settings),
    do: request(Map.merge(%{"proxy_user_id" => caller.id}, settings))

  @doc "A choice: `branches` is a list of `{conditions, steps}`, `otherwise` a step list."
  def choice(branches, otherwise \\ []),
    do: %{
      "type" => "choice",
      "branches" =>
        Enum.map(branches, fn {conditions, steps} -> %{"when" => conditions, "steps" => steps} end),
      "otherwise" => otherwise
    }

  @doc ~S'A try: `steps` guarded by `catches` (`%{"errors" => [...], "steps" => [...], "then" => ...}`).'
  def try_catch(steps, catches), do: %{"type" => "try", "steps" => steps, "catches" => catches}

  @doc ~S'A Response cache `id` around `steps`, with its `settings` (`"key"`, `"ttl"`, `"wait_ms"`, `"limits"`, …).'
  def response_cache(id, settings, steps),
    do: %{
      "type" => "around",
      "plugin" => "response_cache",
      "id" => id,
      "settings" => settings,
      "steps" => steps
    }

  @doc """
  The pipeline execution rows recorded for the exchange of `test_id`,
  waiting for them: they are written after the exchange row. Returns them
  in the order they were written. `count:` is how many to wait for (1).
  The rows of the pipelines a step called (`summary.called_by`) are left
  out unless `called: true`: they are written with their caller's.
  """
  def executions!(ctx, test_id, opts \\ []) do
    exchange = recorded!(ctx, test_id)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, 5_000)
    called? = Keyword.get(opts, :called, false)
    wait_executions(ctx, exchange.id, Keyword.get(opts, :count, 1), called?, deadline)
  end

  defp wait_executions(ctx, exchange_id, count, called?, deadline) do
    {:ok, all} =
      SystemTestHelper.list_pipeline_executions(ctx.tenant.id, limit: 500, since_seconds: 600)

    mine =
      Enum.filter(
        all,
        &(&1["exchange_id"] == exchange_id and
            (called? or not is_map(get_in(&1, ["summary", "called_by"]))))
      )

    cond do
      length(mine) >= count ->
        Enum.sort_by(mine, & &1["inserted_at"])

      System.monotonic_time(:millisecond) > deadline ->
        flunk(
          "expected #{count} execution row(s) for exchange #{exchange_id}, found #{length(mine)}"
        )

      true ->
        Process.sleep(150)
        wait_executions(ctx, exchange_id, count, called?, deadline)
    end
  end

  @doc "The last execution row for `test_id`."
  def execution!(ctx, test_id), do: ctx |> executions!(test_id) |> List.last()

  @doc """
  The step `step_id` in an execution row's summary (`summary.steps`,
  searched depth-first, so a step inside a branch, a catch or a later
  phase's entry is found too).
  """
  def step!(execution, step_id) do
    steps = get_in(execution, ["summary", "steps"]) || []

    case find_step(steps, step_id) do
      nil -> flunk("no step #{inspect(step_id)} in #{inspect(steps, pretty: true)}")
      step -> step
    end
  end

  defp find_step(steps, step_id) when is_list(steps) do
    Enum.find_value(steps, &find_step(&1, step_id))
  end

  defp find_step(%{"id" => step_id} = step, step_id), do: step
  defp find_step(%{} = map, step_id), do: find_step(Map.values(map), step_id)
  defp find_step(_other, _step_id), do: nil

  @doc """
  Asserts the outcome of `step_id` (`"applied"`, `"failed"`, `"caught"`,
  …) and of any field given in `opts` (`error_type: "timeout"`,
  `branch: 0`). Returns the step.
  """
  def assert_outcome(execution, step_id, outcome, opts \\ []) do
    step = step!(execution, step_id)
    assert step["outcome"] == outcome, "step #{step_id}: #{inspect(step)}"

    for {key, expected} <- opts do
      assert step[Atom.to_string(key)] == expected, "step #{step_id} #{key}: #{inspect(step)}"
    end

    step
  end

  @doc "A port nothing listens on."
  def unused_port do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    port
  end

  @doc "Recompiles a compiled tenant and clears the pipeline cache."
  def propagate(ctx) do
    if ctx.compiled? do
      case SystemTestHelper.compile_and_activate_pipelines(ctx.tenant.id) do
        {:ok, _} -> :ok
        {:error, reason} -> raise "failed to recompile pipelines: #{inspect(reason)}"
      end
    end

    SystemTestHelper.invalidate_pipelines_cache(ctx.tenant.id)
    Process.sleep(400)
  end

  @doc """
  Deletes the pipelines whose name starts with the context's prefix.
  Callers first: a pipeline another one calls cannot be deleted, so the
  sweep retries until nothing is left or nothing more can go.
  """
  def sweep(ctx), do: sweep(ctx, 5)

  defp sweep(_ctx, 0), do: :ok

  defp sweep(ctx, attempts) do
    url = "#{api_base()}/tenants/#{ctx.tenant.id}/pipelines"

    case Req.get(url, headers: auth_headers(ctx.api_key), retry: false) do
      {:ok, %{status: 200, body: body}} ->
        mine =
          Enum.filter(
            body["data"] || [],
            &String.starts_with?(get_in(&1, ["attributes", "name"]) || "", ctx.prefix)
          )

        deleted =
          Enum.count(mine, fn item ->
            case Req.delete("#{url}/#{item["id"]}",
                   headers: auth_headers(ctx.api_key),
                   retry: false
                 ) do
              {:ok, %{status: s}} when s in [200, 204, 404] ->
                true

              other ->
                Logger.warning("Could not delete pipeline #{item["id"]} yet: #{inspect(other)}")
                false
            end
          end)

        if deleted > 0, do: propagate(ctx)
        if deleted < length(mine), do: sweep(ctx, attempts - 1), else: :ok

      other ->
        Logger.error("Failed to list pipelines for cleanup: #{inspect(other)}")
        :ok
    end
  end

  defp auth_headers(api_key),
    do: [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
end
