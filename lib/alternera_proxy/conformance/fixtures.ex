defmodule AlterneraProxy.Conformance.Fixtures do
  @moduledoc """
  JSON:API fixture scaffolding shared by the conformance runners.

  Every suite needs the same things from the target before it can run: a
  tenant whose gates are open, somewhere for the proxy to forward to, and
  a reverse site pointing at it — created through the target's **JSON:API**
  rather than the local repo, so the SERVING node refreshes its
  `SiteCache` synchronously and so a runner bundle with no database
  credentials can still set a run up.

  Each `with_*/N` wraps its teardown in an `after`, so a crash anywhere
  inside unwinds the fixtures it created in reverse order. Tenant flags
  that were already in the state the suite needs are left ALONE on the way
  out: a suite must not turn off a feature the operator had turned on.

  `api` is the map returned by `new/1`; its `:tag` prefixes every log line
  (`[h2spec] …`, `[autobahn-server] …`) so interleaved runner output stays
  attributable.
  """

  alias X509.Certificate.Extension

  require Logger

  # `AlterneraProxy.Accounts.Tenant`'s own default for
  # `allowed_outbound_protocols`, so a tenant that reads back as `nil`
  # ("never narrowed") can still be restored with a concrete PATCH.
  @default_outbound_protocols [:http1, :https1, :h2c, :h2]

  @type api :: %{base: String.t(), key: String.t(), tenant_id: String.t(), tag: String.t()}

  @doc """
  Builds the API handle. `:api_base_url`, `:api_key`, `:tenant_id` and
  `:tag` are all required.
  """
  @spec new(keyword()) :: api()
  def new(opts) do
    %{
      base: Keyword.fetch!(opts, :api_base_url) <> "/api/json",
      key: Keyword.fetch!(opts, :api_key),
      tenant_id: Keyword.fetch!(opts, :tenant_id),
      tag: Keyword.fetch!(opts, :tag)
    }
  end

  @doc "Performs one JSON:API call. Returns `{:ok, status, body}` or `{:error, message}`."
  @spec json_api(api(), atom(), String.t(), map() | nil) ::
          {:ok, integer(), term()} | {:error, String.t()}
  def json_api(api, method, path, body \\ nil) do
    request =
      Req.new(
        url: api.base <> path,
        method: method,
        headers: [
          {"authorization", "Bearer #{api.key}"},
          {"accept", "application/vnd.api+json"},
          {"content-type", "application/vnd.api+json"}
        ],
        receive_timeout: 15_000,
        retry: false
      )

    request = if body, do: Req.merge(request, json: body), else: request

    case Req.request(request) do
      {:ok, %{status: status, body: resp_body}} -> {:ok, status, resp_body}
      {:error, error} -> {:error, "JSON:API #{method} #{path} failed: #{inspect(error)}"}
    end
  end

  @doc """
  Error bodies can be whole `Plug.Debugger` pages in dev — truncate so run
  history stays readable.
  """
  def brief(body) when is_binary(body), do: String.slice(body, 0, 300)
  def brief(body), do: body |> inspect() |> String.slice(0, 300)

  @doc """
  Reads tenant attributes by name.

  Sparse fieldsets are REQUIRED here: the tenant resource's
  `default_fields` carries neither `reverse_proxy_enabled` nor the
  protocol lists, so a plain GET returns none of the flags a suite needs
  to read before flipping — and a flag that reads as `nil` looks exactly
  like a flag that is off.
  """
  @spec tenant_attributes(api(), [atom() | String.t()]) :: {:ok, map()} | {:error, String.t()}
  def tenant_attributes(api, fields) do
    query = fields |> Enum.map_join(",", &to_string/1) |> URI.encode_www_form()

    case json_api(api, :get, "/tenants/#{api.tenant_id}?fields[tenant]=#{query}") do
      {:ok, 200, body} -> {:ok, get_in(body, ["data", "attributes"]) || %{}}
      {:ok, status, resp} -> {:error, "could not read tenant: #{status} #{brief(resp)}"}
      {:error, _} = error -> error
    end
  end

  @doc """
  Warns about tenant state that silently changes what a suite measures.

  Conformance suites compare BYTES. Two kinds of tenant state quietly
  invalidate that comparison without failing anything:

    * an enabled **mock or spy** whose conditions can match a corpus
      request answers it from the tenant instead of the upstream, so the
      suite scores our test fixtures rather than our parser;
    * an enabled **pipeline** that matches makes the forwarder rebuild
      the head from its parsed view, which erases exactly the
      lenient-parse findings the differential suites exist to measure.

  `:probe` tests are deliberately NOT reported: `Testing.TestMatcher`
  rejects them before matching (they are executed on demand, never against
  traffic), so a tenant full of leftover probes cannot affect a run. This
  is worth stating because they LOOK dangerous — a probe with empty
  conditions reads like a catch-all mock — and a 2026-08-29 triage lost
  time to exactly that misreading.

  A warning, not a refusal, and read-only: the operator may know the mocks
  and pipelines cannot match this corpus, and suites must not disable state
  the operator turned on. Restoring a snapshot after a crashed run is the
  worse failure mode — it ratchets settings back to whatever was true when
  the snapshot was taken.
  """
  @spec warn_interfering_state(api(), (String.t() -> term())) :: :ok
  def warn_interfering_state(api, log) do
    warn_enabled_pipelines(api, log)
    warn_enabled_mocks(api, log)
    warn_upstream_protocol_steering(api, log)
    :ok
  end

  # The one that actually bit us, 2026-08-29. `outbound_protocol_preference:
  # :http2` auto-engages the H1→H2 bridge for EVERY H1 request (condition 2 in
  # `H1PoolForwarder`'s dispatch), so the door speaks h2c prior-knowledge to
  # the suite's HTTP/1.1-only echo. There is no ALPN to fall back from: the
  # echo sees a SETTINGS frame where a request line should be, and every
  # well-formed case dies while the malformed ones still get their 400 from
  # the ingress parser BEFORE dispatch. The run then looks plausible and
  # measures nothing — 0 / 53, every case `[poisoned]`.
  #
  # A leftover, not an operator choice, in every case seen so far: the
  # resource default is `:http1` and the H1→H2 bridge system tests set it,
  # so a run killed mid-file leaves it flipped.
  defp warn_upstream_protocol_steering(api, log) do
    case tenant_attributes(api, [:outbound_protocol_preference, :allowed_outbound_protocols]) do
      {:ok, attributes} ->
        steer_warnings(attributes)
        |> Enum.each(fn warning ->
          log.("[#{api.tag}] WARNING: #{warning} — the suite's echo speaks HTTP/1.1 only")
        end)

      {:error, message} ->
        Logger.warning("[Conformance.#{api.tag}] could not read tenant protocols: #{message}")
    end
  end

  @doc """
  Tenant protocol settings that make an H1 door dial something other than
  HTTP/1.1. Returns operator-readable sentences, empty when the tenant is
  in the shape every conformance suite assumes.
  """
  @spec steer_warnings(map()) :: [String.t()]
  def steer_warnings(attributes) do
    preference = Map.get(attributes, "outbound_protocol_preference")
    allowed = Map.get(attributes, "allowed_outbound_protocols")

    preference_warning(preference) ++ allowed_warning(allowed)
  end

  defp preference_warning(preference) when preference in ["http2", "h2", "h2c"] do
    ["outbound_protocol_preference is #{preference}, so every H1 request bridges to h2c"]
  end

  defp preference_warning(_), do: []

  defp allowed_warning(allowed) when is_list(allowed) do
    if Enum.any?(["http1", "https1"], &(&1 in allowed)) do
      []
    else
      [
        "allowed_outbound_protocols is #{inspect(allowed)} — with no H1 variant the bridge " <>
          "is the only serving path, so every request goes out as H2"
      ]
    end
  end

  defp allowed_warning(_), do: []

  defp warn_enabled_pipelines(api, log) do
    path = "/tenants/#{api.tenant_id}/pipelines?filter[enabled]=true&page[limit]=100"

    case json_api(api, :get, path) do
      {:ok, 200, %{"data" => [_ | _] = rules}} ->
        log.(
          "[#{api.tag}] WARNING: #{length(rules)} enabled pipeline(s) in tenant " <>
            "#{api.tenant_id} (#{names(rules)}) — a pipeline that matches a corpus request " <>
            "re-serialises its head, which hides the lenient-parse findings"
        )

      {:ok, 200, _} ->
        :ok

      other ->
        log_unreadable(api, "pipelines", other)
    end
  end

  defp warn_enabled_mocks(api, log) do
    path = "/tenants/#{api.tenant_id}/tests?filter[enabled]=true&page[limit]=100"

    case json_api(api, :get, path) do
      {:ok, 200, %{"data" => tests}} when is_list(tests) ->
        case interfering_tests(tests) do
          [] ->
            :ok

          matching ->
            log.(
              "[#{api.tag}] WARNING: #{length(matching)} enabled mock/spy test(s) in tenant " <>
                "#{api.tenant_id} (#{names(matching)}) — one whose conditions match a corpus " <>
                "request answers it from the tenant, so the suite scores the mock, not the proxy"
            )
        end

      {:ok, 200, _} ->
        :ok

      other ->
        log_unreadable(api, "tests", other)
    end
  end

  @doc """
  The enabled tests that can actually answer a corpus request.

  Only `:mock` and `:spy` tests are matched against traffic —
  `Testing.TestMatcher` rejects `:probe` before matching, twice, because a
  probe is executed on demand against its own target URL. So a leftover
  probe cannot intercept anything no matter what its conditions say, and a
  probe with empty conditions (which reads exactly like a catch-all mock)
  is not evidence of anything.
  """
  @spec interfering_tests([map()]) :: [map()]
  def interfering_tests(tests) when is_list(tests) do
    Enum.reject(tests, &(get_in(&1, ["attributes", "type"]) in ["probe", :probe]))
  end

  defp names(records) do
    Enum.map_join(records, ", ", &(get_in(&1, ["attributes", "name"]) || "unnamed"))
  end

  defp log_unreadable(api, what, {:ok, status, body}) do
    Logger.warning("[Conformance.#{api.tag}] could not list #{what} (#{status}): #{brief(body)}")
  end

  defp log_unreadable(api, what, {:error, message}) do
    Logger.warning("[Conformance.#{api.tag}] could not list #{what}: #{message}")
  end

  @doc """
  Runs `fun` with the tenant's `reverse_proxy_enabled` on, restoring the
  previous value afterwards. Flipping it on is also the license probe.
  """
  @spec with_reverse_proxy_enabled(api(), (-> term()), (-> term())) :: term()
  def with_reverse_proxy_enabled(api, log, fun) do
    with {:ok, was_enabled} <- read_reverse_proxy(api),
         :ok <- ensure_reverse_proxy(api, was_enabled, log) do
      try do
        fun.()
      after
        restore_reverse_proxy(api, was_enabled, log)
      end
    end
  end

  defp read_reverse_proxy(api) do
    with {:ok, attributes} <- tenant_attributes(api, [:reverse_proxy_enabled]) do
      {:ok, Map.get(attributes, "reverse_proxy_enabled") == true}
    end
  end

  defp ensure_reverse_proxy(_api, true, _log), do: :ok

  defp ensure_reverse_proxy(api, false, log) do
    case set_reverse_proxy(api, true) do
      {:ok, 200, _} ->
        log.("[#{api.tag}] enabled reverse_proxy on tenant #{api.tenant_id} for this run")
        :ok

      {:ok, status, resp} ->
        if brief(resp) =~ ~r/licens/i do
          {:error,
           "reverse proxy is not licensed on the target (PATCH reverse-proxy -> #{status})"}
        else
          {:error, "could not enable reverse proxy on the tenant: #{status} #{brief(resp)}"}
        end

      {:error, _} = error ->
        error
    end
  end

  defp set_reverse_proxy(api, enabled?) do
    json_api(api, :patch, "/tenants/#{api.tenant_id}/reverse-proxy", %{
      data: %{
        type: "tenant",
        id: api.tenant_id,
        attributes: %{reverse_proxy_enabled: enabled?}
      }
    })
  end

  defp restore_reverse_proxy(_api, true, _log), do: :ok

  defp restore_reverse_proxy(api, false, log) do
    case set_reverse_proxy(api, false) do
      {:ok, 200, _} ->
        log.("[#{api.tag}] restored reverse_proxy_enabled=false on tenant #{api.tenant_id}")

      {:ok, status, resp} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to restore reverse_proxy_enabled=false: " <>
            "#{status} #{brief(resp)}"
        )

      {:error, message} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to restore reverse_proxy_enabled: #{message}"
        )
    end
  end

  @doc """
  Runs `fun` with `inbound` added to the tenant's allowed inbound
  protocols and `outbound` to its allowed outbound protocols, restoring
  both lists afterwards.

  WebSocket upgrades are gated twice inside
  `Streaming.WebSocketUpgrade` — `:ws`/`:wss` on the way in and an H1
  protocol on the way out — and both gates fail CLOSED, so a tenant that
  someone narrowed would refuse every case of an Autobahn run with a
  proxy-generated 400 and no clue why. The lists are restored verbatim,
  including when they were `nil` (meaning "resource default").
  """
  @spec with_protocols(api(), (-> term()), [atom()], [atom()], (-> term())) :: term()
  def with_protocols(api, log, inbound, outbound, fun) do
    with {:ok, original} <- read_protocols(api),
         {:ok, widened} <- widen_protocols(api, original, inbound, outbound, log) do
      try do
        fun.()
      after
        if widened, do: restore_protocols(api, original, log)
      end
    end
  end

  @doc """
  Runs `fun` with the tenant's allowed OUTBOUND protocols pinned to exactly
  `protocols`, restoring the previous list afterwards.

  Unlike `with_protocols/5`, which only ever WIDENS, this narrows — and it
  exists for one measurement. A forward-proxy H2 request for an `http://`
  upstream takes the H2 holder's **h2c prior-knowledge** dial whenever the
  tenant allows any H2 outbound: no ALPN to fall back from, no carve-out
  like the reverse door's plaintext-site rule, so an HTTP/1.1-only origin
  answers the preface as a request and the connection 502s (measured
  2026-08-23; see `docs/CONFORMANCE_FINDINGS.md`). Removing the H2 variants
  is the tenant-level lever that makes the H2→H1 bridge engage, which is
  the stack the reverse suite measures — so pinning it here is what holds
  the bridge constant across the two doors.

  A tenant that never narrowed the list reads back as `nil` ("resource
  default"), which cannot be PATCHed back; the resource's own default is
  written instead, so the restore is still exact.
  """
  @spec with_outbound_protocols_pinned(api(), (-> term()), [atom()], (-> term())) :: term()
  def with_outbound_protocols_pinned(api, log, protocols, fun) do
    with {:ok, original} <- read_protocols(api),
         :ok <- pin_outbound(api, protocols, log) do
      try do
        fun.()
      after
        restore_outbound(api, original.outbound || @default_outbound_protocols, log)
      end
    end
  end

  defp pin_outbound(api, protocols, log) do
    case patch_protocols(api, %{allowed_outbound_protocols: protocols}) do
      {:ok, 200, _} ->
        log.(
          "[#{api.tag}] pinned tenant #{api.tenant_id} outbound protocols to #{inspect(protocols)}"
        )

        :ok

      {:ok, status, resp} ->
        {:error,
         "could not pin the tenant's allowed outbound protocols: #{status} #{brief(resp)}"}

      {:error, _} = error ->
        error
    end
  end

  defp restore_outbound(api, protocols, log) do
    case patch_protocols(api, %{allowed_outbound_protocols: protocols}) do
      {:ok, 200, _} ->
        log.("[#{api.tag}] restored tenant #{api.tenant_id} outbound protocols")

      {:ok, status, resp} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to restore the tenant's allowed outbound " <>
            "protocols: #{status} #{brief(resp)} — the tenant is left narrowed"
        )

      {:error, message} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to restore the tenant's allowed outbound " <>
            "protocols: #{message} — the tenant is left narrowed"
        )
    end
  end

  defp read_protocols(api) do
    with {:ok, attributes} <-
           tenant_attributes(api, [:allowed_inbound_protocols, :allowed_outbound_protocols]) do
      {:ok,
       %{
         inbound: Map.get(attributes, "allowed_inbound_protocols"),
         outbound: Map.get(attributes, "allowed_outbound_protocols")
       }}
    end
  end

  # A nil list means the tenant never narrowed the defaults, which already
  # allow every protocol a suite asks for — nothing to widen, nothing to
  # restore.
  defp widen_protocols(api, original, inbound, outbound, log) do
    new_inbound = add_missing(original.inbound, inbound)
    new_outbound = add_missing(original.outbound, outbound)

    if new_inbound == nil and new_outbound == nil do
      {:ok, false}
    else
      attributes =
        %{}
        |> maybe_put(:allowed_inbound_protocols, new_inbound || original.inbound)
        |> maybe_put(:allowed_outbound_protocols, new_outbound || original.outbound)

      case patch_protocols(api, attributes) do
        {:ok, 200, _} ->
          log.(
            "[#{api.tag}] widened tenant #{api.tenant_id} protocols for this run " <>
              "(#{inspect(attributes)})"
          )

          {:ok, true}

        {:ok, status, resp} ->
          {:error, "could not widen the tenant's allowed protocols: #{status} #{brief(resp)}"}

        {:error, _} = error ->
          error
      end
    end
  end

  defp add_missing(nil, _needed), do: nil

  defp add_missing(current, needed) when is_list(current) do
    present = Enum.map(current, &to_string/1)
    missing = needed |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in present))
    if missing == [], do: nil, else: present ++ missing
  end

  defp add_missing(_current, _needed), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp restore_protocols(api, original, log) do
    attributes =
      %{}
      |> maybe_put(:allowed_inbound_protocols, original.inbound)
      |> maybe_put(:allowed_outbound_protocols, original.outbound)

    case patch_protocols(api, attributes) do
      {:ok, 200, _} ->
        log.("[#{api.tag}] restored tenant #{api.tenant_id} allowed protocols")

      {:ok, status, resp} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to restore the tenant's allowed protocols: " <>
            "#{status} #{brief(resp)} — the tenant is left widened"
        )

      {:error, message} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to restore the tenant's allowed protocols: " <>
            "#{message} — the tenant is left widened"
        )
    end
  end

  defp patch_protocols(api, attributes) do
    json_api(api, :patch, "/tenants/#{api.tenant_id}/protocol", %{
      data: %{type: "tenant", id: api.tenant_id, attributes: attributes}
    })
  end

  @doc """
  Uploads a throwaway self-signed certificate covering `hostnames`, runs
  `fun` with its id, and deletes it afterwards.
  """
  @spec with_certificate(api(), (-> term()), [String.t()], (String.t() -> term())) :: term()
  def with_certificate(api, log, hostnames, fun) do
    with {:ok, cert_id} <- upload_certificate(api, log, hostnames) do
      try do
        fun.(cert_id)
      after
        delete_resource(
          api,
          "/tenants/#{api.tenant_id}/server-certificates/#{cert_id}",
          "certificate",
          log
        )
      end
    end
  end

  defp upload_certificate(api, log, hostnames) do
    material = generate_self_signed_cert(hostnames)

    body = %{
      data: %{
        type: "server_certificate",
        attributes: %{
          name: "conformance-#{api.tag}-#{System.unique_integer([:positive])}",
          cert_pem: material.cert_pem,
          key_pem: material.key_pem
        }
      }
    }

    case json_api(api, :post, "/tenants/#{api.tenant_id}/server-certificates", body) do
      {:ok, 201, resp} ->
        id = resp["data"]["id"]
        log.("[#{api.tag}] uploaded server certificate #{id}")
        {:ok, id}

      {:ok, status, resp} ->
        {:error, "server-certificate upload failed: #{status} #{brief(resp)}"}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Creates a reverse site from `attributes` (merged over a name and the
  given hostnames), runs `fun` with its id, and deletes it afterwards.
  """
  @spec with_site(api(), (-> term()), [String.t()], map(), (String.t() -> term())) :: term()
  def with_site(api, log, hostnames, attributes, fun) do
    with {:ok, site_id} <- create_site(api, log, hostnames, attributes) do
      try do
        fun.(site_id)
      after
        delete_resource(api, "/tenants/#{api.tenant_id}/reverse-sites/#{site_id}", "site", log)
      end
    end
  end

  defp create_site(api, log, hostnames, attributes, reclaimed? \\ false) do
    body = %{
      data: %{
        type: "reverse_site",
        attributes:
          Map.merge(
            %{
              name: site_name(api),
              hostnames: hostnames
            },
            attributes
          )
      }
    }

    case json_api(api, :post, "/tenants/#{api.tenant_id}/reverse-sites", body) do
      {:ok, 201, resp} ->
        id = resp["data"]["id"]
        log.("[#{api.tag}] created reverse site #{id} for #{Enum.join(hostnames, ", ")}")
        {:ok, id}

      # Reverse-site hostnames are globally unique, and these are fixed
      # fixture names, so a run killed before its `after` block permanently
      # blocks every later run. Reclaim OUR OWN leftover and retry once.
      {:ok, 409, resp} when not reclaimed? ->
        case reclaim_leaked_site(api, log, hostnames) do
          :ok -> create_site(api, log, hostnames, attributes, true)
          {:error, why} -> {:error, hostname_taken_message(hostnames, 409, resp, why)}
        end

      {:ok, 422, resp} ->
        without_reserved_hostname(api, log, hostnames, attributes, reclaimed?, resp)

      {:ok, status, resp} ->
        {:error, hostname_taken_message(hostnames, status, resp, nil)}

      {:error, _} = error ->
        error
    end
  end

  # The installation reserves the hostname its dashboard is served on (a
  # deployment with `PHX_HOST=localhost`, say). Every suite registers each
  # name its driver might send and uses one, so the site goes up without the
  # reserved name; a driver that needed it fails naming it.
  defp without_reserved_hostname(api, log, hostnames, attributes, reclaimed?, resp) do
    host = reserved_hostname(resp)

    if host != nil and host in hostnames and length(hostnames) > 1 do
      log.(
        "[#{api.tag}] #{host} is reserved on this installation (the dashboard " <>
          "is served on it); registering the reverse site without it"
      )

      create_site(api, log, List.delete(hostnames, host), attributes, reclaimed?)
    else
      {:error, "reverse-site create refused: 422 #{brief(resp)}"}
    end
  end

  @doc false
  # The hostname a 422 says the installation reserves, or nil for any other
  # refusal. Public for its test.
  @spec reserved_hostname(term()) :: String.t() | nil
  def reserved_hostname(%{"errors" => errors}) when is_list(errors) do
    Enum.find_value(errors, fn
      %{"code" => "invalid_hostname", "meta" => %{"reason" => "reserved", "hostname" => host}}
      when is_binary(host) ->
        host

      _ ->
        nil
    end)
  end

  def reserved_hostname(_resp), do: nil

  defp site_name(api), do: "conformance-#{api.tag}-#{System.unique_integer([:positive])}"

  # Only a site THIS SUITE created is ever deleted, identified by the name
  # `site_name/1` writes: `conformance-<tag>-<n>`. Matching on the name and
  # not on the conflicting hostname is deliberate — the JSON:API reports
  # `hostnames` as `[]` for every reverse site (the aggregate is public and
  # in `default_fields`, yet renders empty on both index and show), so a
  # hostname match here can never succeed. The name is also the stricter
  # test: it identifies the suite, where the hostname only identifies the
  # collision.
  defp reclaim_leaked_site(api, log, hostnames) do
    case json_api(api, :get, "/tenants/#{api.tenant_id}/reverse-sites") do
      {:ok, 200, %{"data" => sites}} ->
        delete_suite_sites(api, log, hostnames, Enum.filter(sites, &suite_site?(&1, api.tag)))

      {:ok, status, resp} ->
        {:error, "could not list reverse sites: #{status} #{brief(resp)}"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp delete_suite_sites(api, _log, hostnames, []) do
    {:error,
     "no site of this suite's own (conformance-#{api.tag}-*) is left in tenant " <>
       "#{api.tenant_id} — #{inspect(hostnames)} is claimed by a site this suite did " <>
       "not create, or by one in ANOTHER tenant (hostnames are unique across all " <>
       "tenants). Find it with: SELECT s.id, s.name, s.tenant_id FROM reverse_sites s " <>
       "JOIN reverse_site_hostnames h ON h.reverse_site_id = s.id WHERE h.hostname = " <>
       "'#{List.first(hostnames)}';"}
  end

  defp delete_suite_sites(api, log, _hostnames, leaked) do
    for %{"id" => id} <- leaked do
      log.("[#{api.tag}] reclaiming leaked reverse site #{id} from an earlier run")
      delete_resource(api, "/tenants/#{api.tenant_id}/reverse-sites/#{id}", "leaked site", log)
    end

    :ok
  end

  @doc false
  @spec suite_site?(map(), String.t()) :: boolean()
  def suite_site?(site, tag) do
    site
    |> get_in(["attributes", "name"])
    |> to_string()
    |> String.starts_with?("conformance-#{tag}-")
  end

  defp hostname_taken_message(hostnames, status, resp, why) do
    "reverse-site create failed (a leaked #{inspect(hostnames)} site from an earlier " <>
      "run? hostnames are globally unique): #{status} #{brief(resp)}" <>
      if(why, do: " — could not reclaim it: #{why}", else: "")
  end

  @doc "Deletes a resource, logging rather than raising when it cannot."
  def delete_resource(api, path, what, log) do
    case json_api(api, :delete, path) do
      {:ok, status, _} when status in [200, 204, 404] ->
        log.("[#{api.tag}] deleted #{what}")

      {:ok, status, resp} ->
        Logger.error(
          "[Conformance.#{api.tag}] failed to delete #{what} #{path}: #{status} #{brief(resp)}"
        )

      {:error, message} ->
        Logger.error("[Conformance.#{api.tag}] failed to delete #{what} #{path}: #{message}")
    end
  end

  @doc """
  Uploads a throwaway certificate signed by a throwaway CA, runs `fun`
  with `{cert_id, ca_pem}`, and deletes the certificate afterwards.

  Unlike `with_certificate/4`, the leaf sits under a two-level CA minted
  for the run, and it is the ROOT that is handed back to the caller.

  That distinction is the whole point. The uploaded `chain_pem` is the
  INTERMEDIATE, and the caller trusts only the ROOT — so the leaf alone
  does not verify, and a scanner reports a good chain only if the
  listener actually served the intermediate it was given. (A one-level CA
  would not test this at all: the leaf verifies directly against the
  anchor whether or not a chain is served.) `SiteCache` concatenates
  `chain_pem` onto the leaf when it materializes the certificate, so this
  exercises that concatenation end to end.

  Neither CA leaves the run: they sign one leaf, are trusted by one
  scanner process, and are dropped when `fun` returns.
  """
  @spec with_ca_signed_certificate(
          api(),
          (-> term()),
          [String.t()],
          ({String.t(), String.t()} -> term())
        ) :: term()
  def with_ca_signed_certificate(api, log, hostnames, fun) do
    material = generate_ca_signed_cert(hostnames)

    body = %{
      data: %{
        type: "server_certificate",
        attributes: %{
          name: "conformance-#{api.tag}-#{System.unique_integer([:positive])}",
          cert_pem: material.cert_pem,
          key_pem: material.key_pem,
          # The intermediate only. The root is the scanner's anchor and is
          # deliberately NOT served — see the moduledoc.
          chain_pem: material.chain_pem
        }
      }
    }

    case json_api(api, :post, "/tenants/#{api.tenant_id}/server-certificates", body) do
      {:ok, 201, resp} ->
        cert_id = resp["data"]["id"]
        log.("[#{api.tag}] uploaded CA-signed server certificate #{cert_id}")

        try do
          fun.({cert_id, material.root_pem})
        after
          delete_resource(
            api,
            "/tenants/#{api.tenant_id}/server-certificates/#{cert_id}",
            "certificate",
            log
          )
        end

      {:ok, status, resp} ->
        {:error, "CA-signed server-certificate upload failed: #{status} #{brief(resp)}"}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  A throwaway two-level CA and a leaf covering `hostnames` beneath it.

  Returns `%{cert_pem:, key_pem:, chain_pem:, root_pem:}` — the leaf, its
  key, the INTERMEDIATE that must be served alongside the leaf for it to
  verify, and the ROOT to hand a verifier as its only trust anchor.

  The leaf key is RSA-2048 rather than EC on purpose: X509's `:server`
  template sets `keyUsage` to `digitalSignature, keyEncipherment`, which
  is correct for RSA but wrong for an EC key (testssl flags an EC leaf
  with `keyEncipherment` as "incorrectly used for key agreement"). Using
  RSA keeps the fixture from manufacturing a finding of its own.
  """
  def generate_ca_signed_cert(hostnames) do
    root_key = X509.PrivateKey.new_ec(:secp256r1)

    root =
      X509.Certificate.self_signed(
        root_key,
        "/CN=AlterneraProxy Conformance Root CA/O=AlterneraProxy",
        template: :root_ca
      )

    intermediate_key = X509.PrivateKey.new_ec(:secp256r1)

    intermediate =
      X509.Certificate.new(
        X509.PublicKey.derive(intermediate_key),
        "/CN=AlterneraProxy Conformance Intermediate CA/O=AlterneraProxy",
        root,
        root_key,
        template: :ca
      )

    leaf_key = X509.PrivateKey.new_rsa(2048)

    leaf =
      X509.Certificate.new(
        X509.PublicKey.derive(leaf_key),
        "/CN=#{hd(hostnames)}",
        intermediate,
        intermediate_key,
        template: :server,
        extensions: [subject_alt_name: Extension.subject_alt_name(hostnames)]
      )

    %{
      cert_pem: X509.Certificate.to_pem(leaf),
      key_pem: X509.PrivateKey.to_pem(leaf_key),
      chain_pem: X509.Certificate.to_pem(intermediate),
      root_pem: X509.Certificate.to_pem(root)
    }
  end

  @doc "Throwaway self-signed server certificate covering `hostnames`."
  def generate_self_signed_cert(hostnames) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{hd(hostnames)}",
        template: :server,
        extensions: [subject_alt_name: Extension.subject_alt_name(hostnames)]
      )

    %{cert_pem: X509.Certificate.to_pem(cert), key_pem: X509.PrivateKey.to_pem(key)}
  end
end
