defmodule ReactiveProxy.Testing.AuthTokenFetcher do
  @moduledoc """
  Acquires an access token for an `AuthProfile` (025 FR-012 / FR-014).

  For the three OAuth2 grants a form-encoded `POST` is sent to the profile's
  token endpoint; for `:static_token` the managed token is decrypted and
  returned with no HTTP call. `{{VAR}}` references in `token_url`, `client_id`,
  `scope`, and `username` are resolved against the tenant's variables for the
  given environment — an unresolvable placeholder is an error and **no HTTP
  request is sent**.

  ## Egress through the proxy (FR-012)

  Token requests egress through the local proxy — never directly to the
  upstream — attributed to the owning tenant via a single-use `InternalAuth`
  token (`Proxy-Authorization: Internal <token>`), exactly like probe
  execution. They are therefore recorded like any other proxied traffic.

  ## Errors

  All failures normalize to `{:error, %{type: :auth_token_fetch_failed,
  detail: String.t()}}`. The detail is human-readable and never contains
  secret or token material.

  ## Test seam

  In production the request rides the proxy via `connect_options`. Tests may
  set `config :reactive_proxy, :auth_token_fetcher_req_options, plug: {Req.Test,
  name}` to stub the token endpoint in-process; the option is empty in prod so
  the proxy path is always taken there.
  """

  require Logger

  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Proxy.InternalAuth
  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.VariableSubstitutor

  @proxy_host "127.0.0.1"
  @default_lifetime_s 300
  @error_type :auth_token_fetch_failed
  @telemetry [:reactive_proxy, :auth_profile, :token_fetch]

  @type ok :: %{token: String.t(), expires_at: DateTime.t() | nil, header_prefix: String.t()}
  @type error :: %{type: :auth_token_fetch_failed, detail: String.t()}

  @spec fetch(AuthProfile.t(), String.t(), String.t() | nil) :: {:ok, ok()} | {:error, error()}
  def fetch(%AuthProfile{} = profile, tenant_id, environment_id) do
    metadata = %{tenant_id: tenant_id, profile_id: profile.id, grant_type: profile.grant_type}
    :telemetry.execute(@telemetry ++ [:start], %{system_time: System.system_time()}, metadata)
    start = System.monotonic_time()

    result = do_fetch(profile, tenant_id, environment_id)

    measurements = %{duration: System.monotonic_time() - start}

    case result do
      {:ok, _} -> :telemetry.execute(@telemetry ++ [:stop], measurements, metadata)
      {:error, _} -> :telemetry.execute(@telemetry ++ [:failure], measurements, metadata)
    end

    result
  end

  ## ── grant dispatch ──────────────────────────────────────────────────────

  defp do_fetch(%AuthProfile{grant_type: :static_token} = profile, _tenant_id, _environment_id) do
    case AuthProfile.get_decrypted_static_token(profile) do
      {:ok, nil} ->
        {:error, err("static token is not set")}

      {:error, :decrypt_failed} ->
        {:error, err(decrypt_failed_detail("static token"))}

      {:ok, token} ->
        case profile.static_token_expires_at do
          nil ->
            # nil expiry = never expires
            {:ok, ok(token, nil, profile)}

          expires_at ->
            if DateTime.compare(expires_at, DateTime.utc_now()) == :gt do
              {:ok, ok(token, expires_at, profile)}
            else
              {:error, err("static token expired")}
            end
        end
    end
  end

  defp do_fetch(%AuthProfile{} = profile, tenant_id, environment_id) do
    variables = VariableSubstitutor.load_variables(tenant_id, environment_id)

    with {:ok, token_url} <- resolve(profile.token_url, variables, "token_url"),
         {:ok, client_id} <- resolve(profile.client_id, variables, "client_id"),
         {:ok, scope} <- resolve_optional(profile.scope, variables, "scope"),
         {:ok, username} <- resolve_optional(profile.username, variables, "username"),
         {:ok, {body_params, extra_headers}} <- build_request(profile, client_id, scope, username),
         {:ok, response} <- post(token_url, body_params, extra_headers, tenant_id),
         {:ok, parsed} <- parse_response(response, profile, tenant_id) do
      {:ok, parsed}
    else
      {:error, detail} when is_binary(detail) -> {:error, err(detail)}
    end
  end

  ## ── variable resolution ─────────────────────────────────────────────────

  defp resolve(nil, _variables, field), do: {:error, "#{field} is not configured"}
  defp resolve("", _variables, field), do: {:error, "#{field} is not configured"}

  defp resolve(template, variables, field) do
    case unresolved(template, variables) do
      [] -> {:ok, VariableSubstitutor.substitute(template, variables)}
      [var | _] -> {:error, "unresolved variable {{#{var}}} in #{field}"}
    end
  end

  defp resolve_optional(value, _variables, _field) when value in [nil, ""], do: {:ok, nil}
  defp resolve_optional(template, variables, field), do: resolve(template, variables, field)

  defp unresolved(template, variables) do
    template
    |> VariableSubstitutor.extract_variables()
    |> Enum.reject(&Map.has_key?(variables, &1))
  end

  ## ── request building ─────────────────────────────────────────────────────

  # Returns {:ok, {body_params, extra_headers}} or {:error, detail}. Client
  # credentials go into the body (:body) or a Basic Authorization header
  # (:basic_header) per the profile. An undecryptable stored secret (rotated
  # CLOAK_KEY) fails HERE, before any HTTP call — it must never be sent as a
  # bogus placeholder value.
  defp build_request(profile, client_id, scope, username) do
    with {:ok, secret} <- client_secret(profile),
         {:ok, grant_params} <- grant_params(profile, username) do
      params =
        [{"grant_type", grant_string(profile.grant_type)}] ++
          grant_params ++ scope_param(scope)

      case profile.client_auth_method do
        :basic_header ->
          basic = Base.encode64(client_id <> ":" <> secret)
          {:ok, {params, [{"authorization", "Basic " <> basic}]}}

        _body ->
          {:ok, {params ++ [{"client_id", client_id}, {"client_secret", secret}], []}}
      end
    end
  end

  defp client_secret(profile) do
    case AuthProfile.get_decrypted_client_secret(profile) do
      {:ok, secret} -> {:ok, secret || ""}
      {:error, :decrypt_failed} -> {:error, decrypt_failed_detail("client secret")}
    end
  end

  defp grant_params(%AuthProfile{grant_type: :oauth2_client_credentials}, _username),
    do: {:ok, []}

  defp grant_params(%AuthProfile{grant_type: :oauth2_password} = profile, username) do
    case AuthProfile.get_decrypted_password(profile) do
      {:ok, password} ->
        {:ok, [{"username", username || ""}, {"password", password || ""}]}

      {:error, :decrypt_failed} ->
        {:error, decrypt_failed_detail("password")}
    end
  end

  defp grant_params(%AuthProfile{grant_type: :oauth2_refresh_token} = profile, _username) do
    case AuthProfile.get_decrypted_refresh_token(profile) do
      {:ok, token} -> {:ok, [{"refresh_token", token || ""}]}
      {:error, :decrypt_failed} -> {:error, decrypt_failed_detail("refresh token")}
    end
  end

  defp decrypt_failed_detail(what) do
    "stored #{what} cannot be decrypted (encryption key changed?) — re-enter it on the profile"
  end

  defp grant_string(:oauth2_client_credentials), do: "client_credentials"
  defp grant_string(:oauth2_password), do: "password"
  defp grant_string(:oauth2_refresh_token), do: "refresh_token"

  defp scope_param(nil), do: []
  defp scope_param(scope), do: [{"scope", scope}]

  ## ── HTTP egress (through the proxy) ──────────────────────────────────────

  defp post(token_url, body_params, extra_headers, tenant_id) do
    token = InternalAuth.issue(tenant_id, record_exchange: true)

    req_opts =
      [
        method: :post,
        url: token_url,
        headers: extra_headers,
        form: body_params,
        connect_options:
          [
            proxy: {:http, @proxy_host, HttpProxyServer.bound_port(), []},
            proxy_headers: [{"proxy-authorization", "Internal " <> token}]
          ] ++ inner_tls_opts(token_url),
        retry: false,
        decode_body: false
      ]
      |> Keyword.merge(extra_req_options())

    case Req.request(req_opts) do
      {:ok, response} ->
        {:ok, response}

      {:error, %Req.TransportError{reason: reason}} ->
        Logger.warning(
          "[AuthTokenFetcher] Token endpoint unreachable for tenant #{tenant_id}: " <>
            "#{inspect(reason)}"
        )

        {:error, "token endpoint unreachable (#{inspect(reason)})"}

      {:error, error} ->
        Logger.warning(
          "[AuthTokenFetcher] Token request failed for tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "token request failed (#{inspect(error)})"}
    end
  rescue
    error ->
      Logger.error(
        "[AuthTokenFetcher] Token request crashed for tenant #{tenant_id}: #{inspect(error)}"
      )

      {:error, "token request crashed (#{inspect(error)})"}
  end

  # The inner TLS (through the CONNECT tunnel) terminates at the proxy's forged
  # MITM leaf, which can never verify against public roots — skip verification.
  # This is only safe because the proxy FORCES interception of internal traffic
  # (`Connect.should_intercept_connect?/3` returns true for `method: "internal"`
  # regardless of the tenant's ignored_hosts/record_selected config), so this
  # token request can never fall through to a raw passthrough tunnel where
  # verify_none would apply to the real upstream and expose the client
  # credentials. The real upstream certificate is verified on the
  # proxy→upstream leg per the tenant's `ssl_verification_mode`. TLS-only
  # options would error on the plain-TCP transport, so add them only for https.
  defp inner_tls_opts("https://" <> _rest), do: [transport_opts: [verify: :verify_none]]
  defp inner_tls_opts(_token_url), do: []

  defp extra_req_options do
    Application.get_env(:reactive_proxy, :auth_token_fetcher_req_options, [])
  end

  ## ── response parsing ─────────────────────────────────────────────────────

  defp parse_response(%{status: status, body: body}, profile, tenant_id)
       when status in 200..299 do
    case Jason.decode(IO.iodata_to_binary(body)) do
      {:ok, %{"access_token" => access_token} = json} when is_binary(access_token) ->
        maybe_persist_rotated_refresh_token(profile, tenant_id, json)
        {:ok, ok(access_token, expires_at_from(json), profile)}

      {:ok, _json} ->
        {:error, "token response missing access_token"}

      {:error, _reason} ->
        {:error, "token endpoint returned a non-JSON response (HTTP #{status})"}
    end
  end

  defp parse_response(%{status: status, body: body}, _profile, _tenant_id) do
    {:error, "token endpoint returned HTTP #{status}#{oauth_error_detail(body)}"}
  end

  # IdPs that rotate refresh tokens return a fresh one on every refresh_token
  # grant and invalidate the old (some revoke the whole token family on reuse).
  # Persist it so the next refresh doesn't fail permanently. Only for this grant,
  # only when the value actually changed, and never fatal: the access token in
  # hand is still valid, so a persistence failure is logged but the fetch
  # succeeds.
  defp maybe_persist_rotated_refresh_token(
         %AuthProfile{grant_type: :oauth2_refresh_token} = profile,
         tenant_id,
         %{"refresh_token" => new_token}
       )
       when is_binary(new_token) and new_token != "" do
    current =
      case AuthProfile.get_decrypted_refresh_token(profile) do
        {:ok, token} -> token
        {:error, :decrypt_failed} -> nil
      end

    if new_token != current do
      persist_rotated_refresh_token(profile, tenant_id, new_token)
    end
  end

  defp maybe_persist_rotated_refresh_token(_profile, _tenant_id, _json), do: :ok

  defp persist_rotated_refresh_token(profile, tenant_id, new_token) do
    profile
    |> Ash.Changeset.for_update(:rotate_refresh_token, %{refresh_token: new_token},
      actor: ReactiveProxy.SystemActor.new(),
      tenant: tenant_id
    )
    |> Ash.update()
    |> case do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[AuthTokenFetcher] Failed to persist rotated refresh token for profile " <>
            "#{profile.id}: #{inspect(error)}"
        )

        :ok
    end
  end

  # RFC 6749 error responses carry machine-readable `error` /
  # `error_description` fields — surface them so a 401 says WHY (e.g.
  # "unauthorized_client: Invalid client credentials"). IdP-authored text, no
  # secret material; capped so a misbehaving endpoint can't bloat the detail.
  defp oauth_error_detail(body) do
    case Jason.decode(IO.iodata_to_binary(body)) do
      {:ok, %{"error" => error} = json} when is_binary(error) ->
        description = json["error_description"]

        detail =
          if is_binary(description) and description != "",
            do: "#{error}: #{description}",
            else: error

        " (#{String.slice(detail, 0, 200)})"

      _ ->
        ""
    end
  rescue
    _ -> ""
  end

  defp expires_at_from(%{"expires_in" => seconds}) when is_integer(seconds) do
    DateTime.add(DateTime.utc_now(), seconds, :second)
  end

  defp expires_at_from(%{"expires_in" => seconds}) when is_binary(seconds) do
    case Integer.parse(seconds) do
      {n, _rest} -> DateTime.add(DateTime.utc_now(), n, :second)
      :error -> default_expiry()
    end
  end

  defp expires_at_from(_json), do: default_expiry()

  defp default_expiry, do: DateTime.add(DateTime.utc_now(), @default_lifetime_s, :second)

  ## ── helpers ──────────────────────────────────────────────────────────────

  defp ok(token, expires_at, profile) do
    %{token: token, expires_at: expires_at, header_prefix: header_prefix(profile)}
  end

  # An empty prefix is deliberate (a bare token); only nil means the default.
  defp header_prefix(%AuthProfile{header_prefix: prefix}) when is_binary(prefix), do: prefix
  defp header_prefix(_profile), do: "Bearer"

  defp err(detail), do: %{type: @error_type, detail: detail}
end
