defmodule ReactiveProxy.SystemTest.PipelineScenarioHelper do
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

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @restored_settings [
    :allowed_inbound_protocols,
    :inbound_protocol_preference,
    :ssl_skip_verification_hostnames
  ]

  @doc "The JSON:API base URL of the running Phoenix server."
  def api_base, do: "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"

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
  Creates a pipeline named `"<prefix> <name>"` for `localhost`, matching
  paths that start with `path_prefix`, with `sections` (`on_receive`,
  `on_send`, `on_error`, `deadline_ms`, `continue`, `priority`).
  Returns its id.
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
          host_pattern: "^localhost.*$",
          priority: 1,
          tenant_id: ctx.tenant.id,
          conditions: conditions
        },
        sections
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
    found = SystemTestHelper.wait_for_exchange_by_test_id(ctx.tenant.id, test_id, timeout: 5_000)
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
