# Shared helper for byte-faithful load-test scenarios (6–9).
# Loaded via Code.require_file/1 from each scenario script.

defmodule LoadTest.Scenarios.ByteFaithfulHelper do
  @moduledoc """
  Helpers for the byte-faithful load-test scenarios:

    - parse `--mode byte_faithful|parse_reserialize` from argv
    - flip the tenant's `force_parse_reserialize` setting via RPC against the
      running proxy node
    - print Observatory-friendly run banner

  Tenant ID comes from `LOAD_TEST_TENANT_ID` (same convention as the other
  load-test scripts).
  """

  @target_node :"reactive_proxy@127.0.0.1"
  @cookie :reactive_proxy_secret

  @doc """
  Parse argv. Returns `%{mode: :byte_faithful | :parse_reserialize, opts: keyword}`.
  """
  def parse_args(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [mode: :string, requests: :integer, concurrency: :integer, duration: :integer],
        aliases: [m: :mode, n: :requests, c: :concurrency, d: :duration]
      )

    mode =
      case opts[:mode] do
        "byte_faithful" -> :byte_faithful
        "parse_reserialize" -> :parse_reserialize
        nil -> raise "Missing --mode (byte_faithful | parse_reserialize)"
        other -> raise "Unknown --mode #{inspect(other)}"
      end

    %{mode: mode, opts: opts}
  end

  @doc """
  Flip the tenant's `force_parse_reserialize` to match the requested mode.

  byte_faithful      → force_parse_reserialize: false
  parse_reserialize  → force_parse_reserialize: true
  """
  def set_path_mode(mode) do
    tenant_id = require_env!("LOAD_TEST_TENANT_ID")
    ensure_distributed!()
    ensure_connected!()

    force = mode == :parse_reserialize

    # RPC reaches modules that are loaded on the proxy node — never the
    # script's local module. Drive the toggle through Ash, which is compiled
    # into the running proxy. The `:update_protocol` Ash action accepts
    # `force_parse_reserialize` (see lib/reactive_proxy/accounts/tenant.ex).
    tenant_mod = ReactiveProxy.Accounts.Tenant

    case :rpc.call(@target_node, tenant_mod, :get_by_id, [%{id: tenant_id}, [authorize?: false]]) do
      {:ok, tenant} ->
        cs =
          :rpc.call(@target_node, Ash.Changeset, :for_update, [
            tenant,
            :update_protocol,
            %{force_parse_reserialize: force}
          ])

        case :rpc.call(@target_node, Ash, :update, [cs, [authorize?: false]]) do
          {:ok, _updated} ->
            IO.puts("  Path mode set: #{mode} (force_parse_reserialize: #{force})")
            :ok

          {:badrpc, reason} ->
            raise "RPC update to #{inspect(@target_node)} failed: #{inspect(reason)}"

          {:error, reason} ->
            raise "Ash.update failed: #{inspect(reason)}"
        end

      {:badrpc, reason} ->
        raise "RPC get_by_id to #{inspect(@target_node)} failed: #{inspect(reason)}"

      {:error, reason} ->
        raise "Failed to fetch tenant #{tenant_id}: #{inspect(reason)}"
    end
  end

  @doc """
  Banner line for Observatory log correlation.
  """
  def banner(scenario_id, scenario_name, mode) do
    run_id =
      System.get_env("LOAD_TEST_RUN_ID") ||
        ("lt_" <> (:crypto.strong_rand_bytes(6) |> Base.hex_encode32(case: :lower, padding: false)))

    IO.puts(String.duplicate("=", 70))
    IO.puts("Scenario #{scenario_id}: #{scenario_name}")
    IO.puts("Mode:      #{mode}")
    IO.puts("Run ID:    #{run_id}")
    IO.puts("Tenant:    #{System.get_env("LOAD_TEST_TENANT_ID") || "<unset>"}")
    IO.puts(String.duplicate("=", 70))
    run_id
  end

  @doc """
  Standard `x-load-test-*` headers for proxy-side correlation.
  """
  def correlation_headers(run_id, scenario_id) do
    [
      {"x-load-test-run-id", run_id},
      {"x-load-test-scenario", to_string(scenario_id)}
    ]
  end

  defp require_env!(name) do
    case System.get_env(name) do
      v when is_binary(v) and v != "" -> v
      _ -> raise "Missing required env var #{name}"
    end
  end

  defp ensure_distributed! do
    case Node.alive?() do
      true ->
        :ok

      false ->
        raise """
        Run this script with distribution enabled, e.g.:

            elixir --name lt_$$@127.0.0.1 --cookie reactive_proxy_secret \\
              load_test/scenarios/06_connection_burst.exs --mode byte_faithful
        """
    end
  end

  defp ensure_connected! do
    Node.set_cookie(@cookie)

    case Node.connect(@target_node) do
      true ->
        :ok

      false ->
        raise "Could not connect to #{inspect(@target_node)} — is the proxy running with --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret?"

      :ignored ->
        raise "Distribution not started in this script"
    end
  end
end
