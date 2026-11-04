defmodule AlterneraProxy.SystemTest.ReverseSite do
  @moduledoc """
  A reverse site for the pipeline system tests' reverse door: the system
  test tenant with reverse proxy enabled, a throwaway self-signed
  certificate and a site whose fixed upstream is the test file's upstream.

  Built on `AlterneraProxy.Conformance.Fixtures`, whose `with_*/N` helpers
  run a function and undo their fixture afterwards. A test file needs the
  site for all of its tests, from `setup_all` to its `on_exit`, so
  `start!/3` runs the nested `with_*` calls in a holder process that parks
  inside the innermost function until `stop/1`: teardown then happens in
  the fixtures' own reverse order (site, certificate, tenant flag), and a
  crashed test VM still lets the conformance reclaim path remove a leaked
  site on the next run.

  Requests go to the reverse listeners directly, never through the forward
  port: plain on `ALTERNERA_REVERSE_PROXY_HTTP_PORT` (8080) and TLS on
  `ALTERNERA_REVERSE_PROXY_TLS_PORT` (8443), with Host and SNI set to the site host.
  """

  require Logger

  alias AlterneraProxy.Conformance.Fixtures

  @suite_tag "systest-047"

  @doc "The reverse listener ports."
  def http_port,
    do:
      String.to_integer(
        System.get_env("ALTERNERA_REVERSE_PROXY_HTTP_PORT") ||
          System.get_env("REVERSE_PROXY_HTTP_PORT", "8080")
      )

  def tls_port,
    do:
      String.to_integer(
        System.get_env("ALTERNERA_REVERSE_PROXY_TLS_PORT") ||
          System.get_env("REVERSE_PROXY_TLS_PORT", "8443")
      )

  @doc """
  `:ok` when the plain reverse listener accepts connections, else
  `{:skip, reason}`. Whether the feature is licensed shows only when the
  tenant flag is set, so `start!/3` reports that case.
  """
  def available? do
    case :gen_tcp.connect(~c"127.0.0.1", http_port(), [:binary, active: false], 2_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        {:skip,
         "reverse listener 127.0.0.1:#{http_port()} unreachable (#{inspect(reason)}); " <>
           "start the proxy with ALTERNERA_REVERSE_PROXY_ENABLED=true"}
    end
  end

  @doc """
  Creates the site for `slug` (`"<slug>.alternera-systest.test"`) pointing at
  `upstream` (`%{scheme: "http" | "https", host, port}`) and returns
  `{:ok, site}` with `%{id, host, cert_id, holder}`, or `{:skip, reason}`
  when the reverse door cannot be used (not licensed, listener down).
  """
  def start(ctx, slug, upstream) do
    host = "#{slug}.alternera-systest.test"

    api =
      Fixtures.new(
        api_base_url: api_base_url(),
        api_key: ctx.api_key,
        tenant_id: ctx.tenant.id,
        tag: @suite_tag
      )

    parent = self()
    log = fn line -> Logger.info(line) end

    attributes = %{
      upstream_scheme: upstream.scheme,
      upstream_host: upstream.host,
      upstream_port: upstream.port
    }

    {holder, monitor} =
      spawn_monitor(fn ->
        result =
          Fixtures.with_reverse_proxy_enabled(api, log, fn ->
            Fixtures.with_certificate(api, log, [host], fn cert_id ->
              Fixtures.with_site(
                api,
                log,
                [host],
                Map.put(attributes, :server_certificate_id, cert_id),
                fn site_id ->
                  send(
                    parent,
                    {:reverse_site_up, self(), %{id: site_id, host: host, cert_id: cert_id}}
                  )

                  receive do
                    {:reverse_site_down, from} -> {:released, from}
                  end
                end
              )
            end)
          end)

        case result do
          {:released, from} -> send(from, {:reverse_site_gone, self()})
          {:error, message} -> send(parent, {:reverse_site_failed, self(), message})
          other -> send(parent, {:reverse_site_failed, self(), inspect(other)})
        end
      end)

    receive do
      {:reverse_site_up, ^holder, site} ->
        Process.demonitor(monitor, [:flush])
        wait_until_routed(host)
        {:ok, Map.put(site, :holder, holder)}

      {:reverse_site_failed, ^holder, message} ->
        Process.demonitor(monitor, [:flush])
        {:skip, "reverse site not available: #{message}"}

      {:DOWN, ^monitor, :process, ^holder, reason} ->
        {:skip, "reverse site setup crashed: #{inspect(reason)}"}
    after
      30_000 ->
        Process.exit(holder, :kill)
        {:skip, "reverse site setup timed out"}
    end
  end

  @doc "Removes the site, its certificate and (if this run set it) the tenant flag."
  def stop(%{holder: holder}) do
    ref = Process.monitor(holder)
    send(holder, {:reverse_site_down, self()})

    receive do
      {:reverse_site_gone, ^holder} -> :ok
      {:DOWN, ^ref, :process, ^holder, _} -> :ok
    after
      30_000 -> Logger.error("ReverseSite: teardown did not finish within 30 s")
    end
  end

  # The serving node refreshes its site cache synchronously on the JSON:API
  # write, but the listener may still be finishing a reload: wait until the
  # site is served. The probe is a TLS handshake with the site host as SNI.
  # The TLS listener answers it only for a site it matches and has a
  # certificate for, and it sends no request, so it never reaches the
  # upstream (which may be a one-connection capture or a TestServer that
  # fails on a route it was not given). A request-level probe cannot do
  # both: CONNECT is refused with 405 before routing, so it answers 405
  # whether or not the site is routed, and any other method is forwarded.
  defp wait_until_routed(host, attempts \\ 20) do
    {:ok, _} = Application.ensure_all_started(:ssl)

    result =
      :ssl.connect(
        ~c"127.0.0.1",
        tls_port(),
        [
          :binary,
          active: false,
          verify: :verify_none,
          server_name_indication: String.to_charlist(host)
        ],
        2_000
      )

    served =
      with {:ok, socket} <- result do
        served = served_for?(socket, host)
        :ssl.close(socket)
        if served, do: :ok, else: {:error, :certificate_not_for_host}
      end

    case served do
      :ok ->
        :ok

      {:error, reason} when attempts == 0 ->
        Logger.warning("ReverseSite: #{host} still not served (#{inspect(reason)})")

      {:error, _} ->
        Process.sleep(100)
        wait_until_routed(host, attempts - 1)
    end
  end

  # The handshake counts only when the certificate is the site's own, so a
  # listener that answered an unknown SNI with some default certificate
  # would not pass for a routed site.
  defp served_for?(socket, host) do
    case :ssl.peercert(socket) do
      {:ok, der} ->
        cert = :public_key.pkix_decode_cert(der, :otp)
        :public_key.pkix_verify_hostname(cert, dns_id: String.to_charlist(host))

      {:error, _} ->
        false
    end
  end

  defp api_base_url do
    System.get_env("API_BASE_URL") ||
      "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}"
  end
end
