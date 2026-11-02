defmodule AlterneraProxy.Testing.AuthTokenFetcher do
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

  A token request meets the pipelines of its host like any other request,
  and with the token endpoint on the API's host it meets the ones that need
  the token it is fetching. It names the fetch it is (`token_fetch`, the
  profile and environment, on the exchange's `auth_info`), so a pipeline
  call that would wait for that same token fails at once instead
  (`Plugins.Request`); the Authorize step passes a request to its profile's
  token URL through (`Plugins.Authorize`).

  ## Refresh tokens across nodes

  A rotating partner's refresh token works once, and some revoke the whole
  family when a spent one comes back. So a refresh-token fetch runs inside a
  transaction holding a per-profile advisory lock, from reading the token to
  saving its successor: a node that was waiting then reads the token the other
  one just saved. The profile it was handed may be stale, so it reads the row
  itself. The transaction keeps a pool connection for the length of the fetch,
  which for this grant is rare and short.

  ## Errors

  All failures normalize to `{:error, %{type: :auth_token_fetch_failed,
  detail: String.t()}}`. The detail is human-readable and never contains
  secret or token material.

  ## Testing

  The request always rides the proxy, in every environment — there is no
  in-process stub seam. Tests point a profile's `token_url` at a real
  ephemeral-port server (`AlterneraProxy.Test.H2TestClient.start_bandit/1`) and
  assert on the bytes that actually cross the wire.
  """

  require Logger

  alias AlterneraProxy.Proxy.InternalHttpClient
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache
  alias AlterneraProxy.Testing.VariableSubstitutor
  alias AlterneraProxy.VariablePlaceholders

  @default_lifetime_s 300
  @error_type :auth_token_fetch_failed
  @telemetry [:alternera_proxy, :auth_profile, :token_fetch]
  # Outlives the 30 s a waiting node gives the lock plus a fetch of its own.
  @refresh_transaction_ms 70_000

  @type ok :: %{token: String.t(), expires_at: DateTime.t() | nil, header_prefix: String.t()}
  @type error :: %{type: :auth_token_fetch_failed, detail: String.t()}

  @doc """
  Fetches a token for the profile. `opts`: `:trace_id`, the trace the token
  request is recorded in (`Proxy.TraceContext`), that of the replay or probe
  that needed the token.
  """
  @spec fetch(AuthProfile.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, ok()} | {:error, error()}
  def fetch(%AuthProfile{} = profile, tenant_id, environment_id, opts \\ []) do
    metadata = %{tenant_id: tenant_id, profile_id: profile.id, grant_type: profile.grant_type}
    :telemetry.execute(@telemetry ++ [:start], %{system_time: System.system_time()}, metadata)
    start = System.monotonic_time()

    result = do_fetch(profile, tenant_id, environment_id, Keyword.get(opts, :trace_id))

    measurements = %{duration: System.monotonic_time() - start}

    case result do
      {:ok, _} -> :telemetry.execute(@telemetry ++ [:stop], measurements, metadata)
      {:error, _} -> :telemetry.execute(@telemetry ++ [:failure], measurements, metadata)
    end

    result
  end

  ## ── grant dispatch ──────────────────────────────────────────────────────

  defp do_fetch(
         %AuthProfile{grant_type: :static_token} = profile,
         _tenant_id,
         _environment_id,
         _trace_id
       ) do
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

  defp do_fetch(
         %AuthProfile{grant_type: :oauth2_refresh_token} = profile,
         tenant_id,
         environment_id,
         trace_id
       ) do
    Repo.transaction(
      fn ->
        Repo.query!("SET LOCAL lock_timeout = '30s'")
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [profile.id])

        with {:ok, current} <- current_profile(profile, tenant_id),
             {:ok, token} <- request_token(current, tenant_id, environment_id, trace_id) do
          {token, rotated?(current, tenant_id)}
        else
          {:error, error} -> Repo.rollback(error)
        end
      end,
      timeout: @refresh_transaction_ms
    )
    |> case do
      {:ok, {token, rotated?}} ->
        if rotated?, do: refresh_rotated(profile, tenant_id)
        {:ok, token}

      {:error, %{type: @error_type} = error} ->
        {:error, error}

      {:error, reason} ->
        refresh_failed(profile, reason)
    end
  rescue
    error in Postgrex.Error ->
      refresh_failed(profile, error)
  end

  defp do_fetch(%AuthProfile{} = profile, tenant_id, environment_id, trace_id) do
    request_token(profile, tenant_id, environment_id, trace_id)
  end

  defp rotated?(%AuthProfile{} = before, tenant_id) do
    case current_profile(before, tenant_id) do
      {:ok, saved} -> saved.encrypted_refresh_token != before.encrypted_refresh_token
      {:error, _} -> false
    end
  end

  # Runs once the rotation has committed, so that what a node reads next is the
  # new row. A rotation changes the refresh token and nothing a cached access
  # token depends on, so the other nodes keep theirs: each would otherwise
  # refresh, rotate and send the rest of the cluster round again.
  defp refresh_rotated(profile, tenant_id) do
    AuthTokenCache.invalidate_profile(profile.id)
    AuthHostMatcher.invalidate(tenant_id)
    AuthTokenCache.broadcast_rotated(tenant_id)
  end

  defp refresh_failed(profile, reason) do
    Logger.error(
      "[AuthTokenFetcher] Refresh for profile #{profile.id} failed: #{inspect(reason)}"
    )

    {:error, err("token refresh could not take the profile's lock or save its result")}
  end

  defp current_profile(profile, tenant_id) do
    case Ash.get(AuthProfile, profile.id, tenant: tenant_id, authorize?: false) do
      {:ok, current} ->
        {:ok, current}

      {:error, error} ->
        Logger.error("[AuthTokenFetcher] Could not read profile #{profile.id}: #{inspect(error)}")

        {:error, err("auth profile could not be read")}
    end
  end

  defp request_token(%AuthProfile{} = profile, tenant_id, environment_id, trace_id) do
    variables = VariableSubstitutor.load_variables(tenant_id, environment_id)

    with {:ok, token_url} <- resolve(profile.token_url, variables, "token_url"),
         {:ok, client_id} <- resolve(profile.client_id, variables, "client_id"),
         {:ok, scope} <- resolve_optional(profile.scope, variables, "scope"),
         {:ok, username} <- resolve_optional(profile.username, variables, "username"),
         {:ok, {body_params, extra_headers}} <- build_request(profile, client_id, scope, username),
         {:ok, response} <-
           post(token_url, body_params, extra_headers, tenant_id, trace_id, %{
             profile_id: profile.id,
             environment_id: environment_id
           }),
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
      [] -> {:ok, VariablePlaceholders.substitute(template, variables)}
      [var | _] -> {:error, "unresolved variable {{#{var}}} in #{field}"}
    end
  end

  defp resolve_optional(value, _variables, _field) when value in [nil, ""], do: {:ok, nil}
  defp resolve_optional(template, variables, field), do: resolve(template, variables, field)

  defp unresolved(template, variables) do
    template
    |> VariablePlaceholders.extract_variables()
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

  # `Req`'s `form:` option did two things this has to do by hand: percent-encode
  # the params AND set the content type. Omitting either makes the token
  # endpoint see a bodyless or unparseable POST.
  defp post(token_url, body_params, extra_headers, tenant_id, trace_id, token_fetch) do
    headers = [{"content-type", "application/x-www-form-urlencoded"} | extra_headers]
    body = URI.encode_query(body_params)

    case InternalHttpClient.request("POST", token_url, headers, body,
           tenant_id: tenant_id,
           record_exchange: true,
           trace_id: trace_id,
           # The body carries the client secret, password or refresh token,
           # the header a Basic client credential and the response the tokens.
           redact_credentials: true,
           # The fetch this request is: a pipeline it meets must not wait for
           # the token it is fetching (`Plugins.Request`).
           token_fetch: token_fetch
         ) do
      {:ok, response} ->
        {:ok, response}

      {:error, {:unreachable, reason}} ->
        Logger.warning(
          "[AuthTokenFetcher] Token endpoint unreachable for tenant #{tenant_id}: " <>
            "#{inspect(reason)}"
        )

        {:error, "token endpoint unreachable (#{inspect(reason)})"}

      {:error, reason} ->
        Logger.warning(
          "[AuthTokenFetcher] Token request failed for tenant #{tenant_id}: #{inspect(reason)}"
        )

        {:error, "token request failed (#{InternalHttpClient.format_error(reason)})"}
    end
  rescue
    error ->
      # The stacktrace is the whole diagnosis here: a bare `inspect(error)` is
      # what made a Mint/Finch forward-proxy regression read as an unattributable
      # one-line ArgumentError for two days.
      Logger.error(
        "[AuthTokenFetcher] Token request crashed for tenant #{tenant_id}: #{inspect(error)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      {:error, "token request crashed (#{inspect(error)})"}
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
      actor: AlterneraProxy.SystemActor.new(),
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
