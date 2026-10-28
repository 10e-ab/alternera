Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/pipeline_scenario_helper.ex")
Code.require_file("system_test/support/body_gen.ex")
Code.require_file("system_test/support/proxy_probe.ex")
Code.require_file("system_test/support/reverse_site.ex")
Code.require_file("system_test/support/pipeline_upstream.ex")
Code.require_file("system_test/support/pipeline_client.ex")
Code.require_file("system_test/support/secret_vars.ex")

defmodule AlterneraProxy.SystemTest.PipelineMatrix do
  @moduledoc """
  The rows a pipeline system test runs in (spec 047): every door
  (`:forward`, `:reverse`) × evaluation mode (`:interpreted`, `:compiled`)
  × client protocol the file asks for, as ExUnit `parameterize:` rows.

      use ExUnit.Case,
        async: false,
        parameterize: PipelineMatrix.rows(protocols: [:http1, :h2c, :http2])

      setup_all ctx, do: {:ok, PipelineMatrix.setup!(ctx, "ST047 Smoke")}

  `PIPELINE_DOORS`, `PIPELINE_MODES` and `PIPELINE_PROTOCOLS`
  (comma-separated; `run_system_test.sh --door/--mode` sets the first two)
  narrow the rows. Rows are ordered mode-major so the tenant changes mode
  as rarely as the order allows; `setup_all` puts the row's mode on the
  tenant and the original mode back on exit. Evaluation mode is
  tenant-wide, which is why these files stay `async: false`.

  Protocols per door: the forward door takes `:http1`, `:h2c`, `:http2`
  and `:https1`, and the two bridges, `:bridge_h1_h2` (an HTTP/1.1 client,
  the upstream dialled with h2c) and `:bridge_h2_h1` (an h2c client, the
  upstream dialled with HTTP/1.1), which set the tenant's outbound
  protocol for the row; the reverse door `:http1` (plain listener),
  `:https1` and `:http2` (TLS listener). A forward-only protocol asked of the reverse
  door is dropped, and so is every reverse row when the reverse listener
  does not answer — each drop is printed with its reason, never silent.
  """

  alias AlterneraProxy.SystemTest.PipelineClient
  alias AlterneraProxy.SystemTest.PipelineScenarioHelper
  alias AlterneraProxy.SystemTest.PipelineUpstream
  alias AlterneraProxy.SystemTest.ReverseSite
  alias AlterneraProxy.SystemTest.SystemTestHelper

  require Logger

  @doors [:forward, :reverse]
  @modes [:interpreted, :compiled]
  @door_protocols %{
    forward: [:http1, :h2c, :http2, :https1, :bridge_h1_h2, :bridge_h2_h1],
    reverse: [:http1, :https1, :http2]
  }

  @doc """
  The parameterize rows. Options: `:protocols` (default `[:http1]`),
  `:doors` and `:modes` (default both) for a file that only applies to
  one door or one mode.
  """
  def rows(opts \\ []) do
    doors = narrow(Keyword.get(opts, :doors, @doors), "PIPELINE_DOORS")
    modes = narrow(Keyword.get(opts, :modes, @modes), "PIPELINE_MODES")
    protocols = narrow(Keyword.get(opts, :protocols, [:http1]), "PIPELINE_PROTOCOLS")
    doors = drop_unreachable_reverse(doors)

    rows =
      for mode <- modes,
          door <- doors,
          protocol <- protocols,
          supported?(door, protocol) do
        %{
          door: door,
          mode: mode,
          protocol: protocol,
          label: "door=#{door} mode=#{mode} proto=#{protocol}"
        }
      end

    if rows == [] do
      IO.puts(
        "PipelineMatrix: no rows left (doors=#{inspect(doors)} modes=#{inspect(modes)} " <>
          "protocols=#{inspect(protocols)}) — nothing to run"
      )
    end

    rows
  end

  defp narrow(values, env) do
    case System.get_env(env) do
      blank when blank in [nil, "", "both", "all"] ->
        values

      list ->
        wanted = list |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
        Enum.filter(values, &(Atom.to_string(&1) in wanted))
    end
  end

  defp supported?(door, protocol) do
    if protocol in Map.fetch!(@door_protocols, door) do
      true
    else
      IO.puts("PipelineMatrix: dropping door=#{door} proto=#{protocol} (not served at that door)")
      false
    end
  end

  defp drop_unreachable_reverse(doors) do
    if :reverse in doors do
      case ReverseSite.available?() do
        :ok ->
          doors

        {:skip, reason} ->
          IO.puts("PipelineMatrix: skipping the reverse door: #{reason}")
          List.delete(doors, :reverse)
      end
    else
      doors
    end
  end

  @doc """
  `setup_all` for a row: the system test tenant context
  (`PipelineScenarioHelper.setup_context!/1`, which sweeps the file's
  pipelines by `prefix`), the row's evaluation mode, the file's upstream
  and, for a reverse row, its reverse site. Everything is undone on exit.

  Returns the context the helpers take: the row's keys plus `:upstream`
  (where a forward request is addressed), `:upstreams` (both listeners),
  `:site`, `:host_pattern` and `:compiled?`.
  """
  def setup!(row, prefix) do
    base = PipelineScenarioHelper.setup_context!(prefix)
    was_compiled? = base.compiled?

    upstreams = PipelineUpstream.start!()
    ExUnit.Callbacks.on_exit(fn -> PipelineUpstream.stop(upstreams) end)

    ctx =
      base
      |> Map.merge(Map.take(row, [:door, :mode, :protocol, :label]))
      |> Map.put(:compiled?, row.mode == :compiled)
      |> Map.put(:upstreams, upstreams)
      |> Map.put(:upstream, forward_upstream(row.protocol, upstreams))
      |> Map.put(:site, nil)
      |> Map.put(:host_pattern, "localhost")

    put_mode!(ctx, row.mode)
    ExUnit.Callbacks.on_exit(fn -> restore_mode(base.tenant.id, was_compiled?) end)
    put_outbound!(ctx, row.protocol)

    # The TLS listener's certificate is self-signed; setup_context! puts the
    # tenant's skip list back on exit.
    skip =
      Enum.uniq((base.tenant.ssl_skip_verification_hostnames || []) ++ ["localhost", "127.0.0.1"])

    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(base.tenant, skip)

    case row.door do
      :forward -> ctx
      :reverse -> with_site!(ctx, prefix, upstreams)
    end
  end

  # A TLS client protocol on the forward door tunnels to the TLS listener.
  defp forward_upstream(protocol, upstreams) when protocol in [:http2, :https1], do: upstreams.tls
  defp forward_upstream(_protocol, upstreams), do: upstreams.plain

  defp with_site!(ctx, prefix, upstreams) do
    slug =
      prefix
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")

    upstream = %{scheme: "http", host: "127.0.0.1", port: upstreams.plain.port}

    case ReverseSite.start(ctx, "#{slug}-#{ctx.mode}", upstream) do
      {:ok, site} ->
        ExUnit.Callbacks.on_exit(fn -> ReverseSite.stop(site) end)
        # A host pattern is a host, `*.suffix` or `*` (no regular
        # expression); it matches the host whatever the port.
        %{ctx | site: site, host_pattern: site.host}

      {:skip, reason} ->
        raise """
        the reverse door is not usable: #{reason}
        Run this file with --door forward, or enable and license reverse proxy.
        """
    end
  end

  @outbound_keys [
    :allowed_outbound_protocols,
    :outbound_protocol_preference,
    :http2_fallback_to_http1
  ]

  # A bridge row dials the upstream in the other HTTP version than the
  # client speaks; the tenant's outbound settings are put back on exit.
  defp put_outbound!(ctx, protocol) when protocol in [:bridge_h1_h2, :bridge_h2_h1] do
    original = Map.take(SystemTestHelper.get_system_test_tenant(), @outbound_keys)
    outbound = if protocol == :bridge_h1_h2, do: :http2, else: :http1

    case SystemTestHelper.update_tenant_outbound_protocol(ctx.tenant, outbound) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        raise "could not set the outbound protocol for #{protocol}: #{inspect(error)}"
    end

    ExUnit.Callbacks.on_exit(fn ->
      case SystemTestHelper.update_tenant_via_api(ctx.tenant.id, original) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "PipelineMatrix: could not restore #{inspect(original)}: #{inspect(error)}"
          )
      end
    end)
  end

  defp put_outbound!(_ctx, _protocol), do: :ok

  defp put_mode!(ctx, :compiled) do
    case SystemTestHelper.compile_and_activate_pipelines(ctx.tenant.id) do
      {:ok, _} -> :ok
      {:error, reason} -> raise "could not switch the tenant to compiled mode: #{inspect(reason)}"
    end
  end

  defp put_mode!(ctx, :interpreted) do
    case SystemTestHelper.deactivate_compiled_mode(ctx.tenant.id) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "could not switch the tenant to interpreted mode: #{inspect(reason)}"
    end
  end

  defp restore_mode(tenant_id, true) do
    case SystemTestHelper.compile_and_activate_pipelines(tenant_id) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error("PipelineMatrix: could not restore compiled mode: #{inspect(reason)}")
    end
  end

  defp restore_mode(tenant_id, false) do
    case SystemTestHelper.deactivate_compiled_mode(tenant_id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("PipelineMatrix: could not restore interpreted mode: #{inspect(reason)}")
    end
  end

  @doc """
  Sets tenant settings for the rest of the file (`%{body_transformations_enabled: true}`)
  and puts the values they had back on exit.
  """
  def put_tenant_settings!(ctx, attrs) do
    original = Map.take(SystemTestHelper.get_system_test_tenant(), Map.keys(attrs))

    case SystemTestHelper.update_tenant_via_api(ctx.tenant.id, attrs) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        raise "could not set tenant settings #{inspect(attrs)}: #{inspect(error)}"
    end

    ExUnit.Callbacks.on_exit(fn ->
      case SystemTestHelper.update_tenant_via_api(ctx.tenant.id, original) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "PipelineMatrix: could not restore #{inspect(original)}: #{inspect(error)}"
          )
      end
    end)

    :ok
  end

  @doc """
  Sends one request through the row's door and protocol
  (`PipelineClient.request/2`). `opts` as there, plus `:path`.
  """
  def send!(ctx, opts), do: PipelineClient.request(ctx, opts)
end
