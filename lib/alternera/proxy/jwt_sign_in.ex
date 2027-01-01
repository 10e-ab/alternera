defmodule Alternera.Proxy.JwtSignIn do
  @moduledoc """
  Signs a request in at a reverse site with a token from one of the site's
  trusted issuers (`Accounts.TrustedIssuer`, `ReverseSite.trusted_issuer_ids`),
  for `Proxy.ReverseSignIn`. An issuer of kind `:jwt` is checked as below;
  one of kind `:introspection` is asked (`Proxy.IntrospectionCache`), for a
  JWT whose `iss` is its `issuer` and for a bearer token that is no JWT at
  all, which goes to the site's introspection issuers in turn until one
  answers active. An active answer is checked as a JWT's claims are, with
  `exp` optional and an `iss` naming another issuer refused; an inactive
  one everywhere refuses the token; a provider that could not be asked,
  with none active, is the proxy's failure.

  The token is read from `Authorization` as `Bearer <token>`. It counts as
  presented only when it is shaped as a JWT and its `iss` is one the site
  trusts: under `:optional` another bearer token, meant for the upstream,
  goes on as it came. A presented token signs in when all of these hold:

  * its header names an asymmetric algorithm (`RS256`, `RS384`, `RS512`,
    `PS256`, `PS384`, `PS512`, `ES256`, `ES384`, `ES512`, `EdDSA`), never
    `none` or an HMAC one, and it verifies with a key of the issuer's key
    set (`Proxy.JwksCache`) of that algorithm and the token's `kid`;
  * `exp` is present and not past, and `nbf`, when present, is not ahead,
    each with 60 seconds of leeway for clocks apart;
  * `aud` names one of the issuer's `audiences`;
  * it is not typed as another kind of token: a header `typ`, when present,
    is `JWT` or `at+jwt` (`application/` before it allowed, case ignored),
    and a payload `typ`, as some providers write, is not `ID`, `Refresh` or
    `Logout`. An untyped token passes: many providers still type an access
    token plain `JWT`, as they type an ID token, so the audience check is
    what keeps an ID token out (an issuer's `audiences` name the API, never
    an app's client id);
  * the claim `subject_claim` names is a string;
  * the subject is mapped to a client (`ClientJwtSubject`) who is
    active and may sign in at the site, or the issuer accepts unmapped
    subjects.

  A mapped client signs in as its client, and its groups are that user's
  (`ClientGroups`). An unmapped one has no client; its groups are the
  list the issuer's `groups_claim` names. Either carries
  the token's scopes, from `scope_claim`, for a pipeline's access block.

  Issuers and mapped subjects are cached in the ETS table
  `:proxy_jwt_sign_in` for `client_api_key_cache_ttl_ms`, as API keys are,
  and dropped on this node when they change (`forget_issuer/1`,
  `forget_user/1`, `forget_tenant/1`). A failed read is logged and refuses
  the request.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ClientJwtSubject
  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.HeaderUtils
  alias Alternera.Proxy.IntrospectionCache
  alias Alternera.Proxy.JwksCache
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :proxy_jwt_sign_in
  @leeway_s 60
  @algorithms ~w(RS256 RS384 RS512 PS256 PS384 PS512 ES256 ES384 ES512 EdDSA)
  @header_types ~w(jwt at+jwt)
  @other_payload_types ~w(id refresh logout)

  @typedoc "What the request carries once signed in, merged into `auth_info`."
  @type identity :: %{
          required(:method) => :jwt,
          required(:client_id) => String.t() | nil,
          required(:display_name) => String.t(),
          required(:tenant_id) => String.t(),
          required(:trusted_issuer_id) => String.t(),
          required(:token_iss) => String.t(),
          required(:subject) => String.t(),
          required(:scopes) => [String.t()],
          optional(:groups) => [String.t()]
        }

  @doc "Creates the cache table if it does not exist. Called with `Authenticator.init_cache/0`."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc "The algorithms a token may be signed with."
  @spec algorithms() :: [String.t()]
  def algorithms, do: @algorithms

  @doc """
  The answer for the bearer `token` at `reverse` (`site_id`,
  `trusted_issuer_ids`) of tenant `tenant_id`: `:absent` when it is no JWT of
  an issuer the site trusts, `{:ok, identity}`, `{:error, detail}` when it
  does not sign in, or `{:unavailable, detail}` when the proxy could not
  check it: the issuer, its key set or the token's subject mapping could
  not be read. An unavailable check is not the client's failure, and
  `Proxy.ReverseSignIn` does not count it against the address.
  """
  @spec check(map(), String.t() | nil, String.t()) ::
          :absent | {:ok, identity()} | {:error, String.t()} | {:unavailable, String.t()}
  def check(_reverse, nil, _tenant_id), do: :absent

  def check(reverse, token, tenant_id) do
    case peek(token) do
      {:ok, header, claims} -> check_jwt(reverse, token, header, claims, tenant_id)
      :absent -> check_opaque(reverse, token, tenant_id)
    end
  end

  # A JWT goes to the site's issuer its `iss` names: verified against the
  # issuer's key set, or asked about at its introspection endpoint, whose
  # answer then decides (the token's own claims only picked the issuer).
  defp check_jwt(reverse, token, header, claims, tenant_id) do
    case site_issuer(reverse, claims["iss"], tenant_id) do
      {:ok, %{kind: :introspection} = issuer} ->
        issuer |> in_run(reverse) |> introspected(token, reverse.site_id)

      {:ok, issuer} ->
        case issuer |> in_run(reverse) |> verify(header, token) do
          {:ok, claims} -> sign_in(issuer, claims, reverse.site_id)
          {:error, detail} -> {:error, "token of issuer #{issuer.id}: #{detail}"}
          {:unavailable, detail} -> {:unavailable, "token of issuer #{issuer.id}: #{detail}"}
        end

      other ->
        other
    end
  end

  # The issuer as a simulated request asks it (`Simulated.sign_in_at/3`).
  defp in_run(issuer, %{simulation: %{} = run}), do: Map.put(issuer, :simulation, run)
  defp in_run(issuer, _reverse), do: issuer

  # A token that is no JWT names no issuer: each introspection issuer of the
  # site is asked in turn until one answers active. Inactive everywhere is
  # the client's failure; a provider that could not be asked, with none
  # active, is the proxy's. A site with no introspection issuer does not
  # take such a token as presented.
  defp check_opaque(reverse, token, tenant_id) do
    case introspection_issuers(reverse, tenant_id) do
      {[], []} ->
        :absent

      {issuers, unreadable} ->
        issuers
        |> Enum.reduce_while(unreadable, fn issuer, failures ->
          case issuer |> in_run(reverse) |> introspected(token, reverse.site_id) do
            {:error, detail} -> {:cont, [{:error, detail} | failures]}
            {:unavailable, detail} -> {:cont, [{:unavailable, detail} | failures]}
            signed_in -> {:halt, signed_in}
          end
        end)
        |> opaque_result()
    end
  end

  defp opaque_result({:ok, _identity} = signed_in), do: signed_in

  defp opaque_result(failures) when is_list(failures) do
    unavailable = for {:unavailable, detail} <- failures, do: detail
    errors = for {:error, detail} <- failures, do: detail

    if unavailable == [],
      do: {:error, Enum.join(Enum.reverse(errors), "; ")},
      else: {:unavailable, Enum.join(Enum.reverse(unavailable), "; ")}
  end

  # The site's introspection issuers that are on, and the ones that could
  # not be read (each one a failure the proxy cannot decide past).
  defp introspection_issuers(reverse, tenant_id) do
    reverse
    |> Map.get(:trusted_issuer_ids, [])
    |> Enum.reduce({[], []}, fn id, {issuers, unreadable} ->
      case issuer(id) do
        {:ok, %{kind: :introspection, active: true, tenant_id: ^tenant_id} = issuer} ->
          {[issuer | issuers], unreadable}

        {:ok, _other} ->
          {issuers, unreadable}

        {:unavailable, detail} ->
          Logger.error("[JwtSignIn] trusted issuer #{id} could not be read: #{detail}")
          {issuers, [{:unavailable, "issuer #{id}: #{detail}"} | unreadable]}
      end
    end)
    |> then(fn {issuers, unreadable} -> {Enum.reverse(issuers), unreadable} end)
  end

  @doc """
  Whether the site `reverse` has an introspection issuer, so that a bearer
  token that is no JWT counts as presented there: what
  `ReverseSignIn.strip_credentials/2` keeps out of a refused request's
  recording.
  """
  @spec introspects?(map()) :: boolean()
  def introspects?(reverse) do
    reverse
    |> Map.get(:trusted_issuer_ids, [])
    |> Enum.any?(&match?({:ok, %{kind: :introspection}}, issuer(&1)))
  end

  defp introspected(issuer, token, site_id) do
    case IntrospectionCache.introspect(issuer, token) do
      {:active, claims} ->
        case check_answer(issuer, claims) do
          {:ok, claims} -> sign_in(issuer, claims, site_id)
          {:error, detail} -> {:error, "token of issuer #{issuer.id}: #{detail}"}
        end

      :inactive ->
        {:error, "token of issuer #{issuer.id}: not active"}

      {:unavailable, detail} ->
        {:unavailable, "token of issuer #{issuer.id}: #{detail}"}
    end
  end

  # An active answer is checked as a JWT's claims are, but `exp` may be
  # left out (RFC 7662 §2.2 makes every member but `active` optional), and
  # an `iss` that names another issuer is refused.
  defp check_answer(issuer, claims) do
    if is_binary(claims["iss"]) and claims["iss"] != issuer.issuer do
      {:error, "the answer names issuer #{inspect(claims["iss"])}"}
    else
      with :ok <- check_answer_time(claims),
           :ok <- access_token_type(%{}, claims) do
        check_subject_claims(issuer, claims)
      end
    end
  end

  defp check_answer_time(%{"exp" => exp} = claims) when is_number(exp), do: check_time(claims)

  defp check_answer_time(claims) do
    now = System.system_time(:second)

    if is_number(claims["nbf"]) and claims["nbf"] - @leeway_s > now,
      do: {:error, "not valid yet"},
      else: :ok
  end

  @doc """
  The token's header and claims, unverified, when it is shaped as a JWT:
  what picks the issuer and its key. `:absent` otherwise.
  """
  @spec peek(String.t()) :: {:ok, map(), map()} | :absent
  def peek(token) do
    with [header, payload, _signature] <- String.split(token, "."),
         {:ok, header} <- decode_segment(header),
         {:ok, claims} <- decode_segment(payload) do
      {:ok, header, claims}
    else
      _ -> :absent
    end
  end

  defp decode_segment(segment) do
    with {:ok, json} <- Base.url_decode64(segment, padding: false),
         {:ok, %{} = map} <- Jason.decode(json) do
      {:ok, map}
    else
      _ -> :error
    end
  end

  defp site_issuer(_reverse, iss, _tenant_id) when not is_binary(iss), do: :absent

  # An issuer that cannot be read is passed over, so it fails only its own
  # tokens: the first such error is the answer only when no other issuer of
  # the site is the token's.
  defp site_issuer(reverse, iss, tenant_id) do
    reverse
    |> Map.get(:trusted_issuer_ids, [])
    |> Enum.reduce_while(:absent, fn id, acc ->
      case issuer(id) do
        {:ok, %{issuer: ^iss, tenant_id: ^tenant_id} = issuer} ->
          {:halt, {:ok, issuer}}

        {:ok, _other} ->
          {:cont, acc}

        {:unavailable, detail} ->
          Logger.error("[JwtSignIn] trusted issuer #{id} could not be read: #{detail}")
          {:cont, if(acc == :absent, do: {:unavailable, detail}, else: acc)}
      end
    end)
    |> case do
      {:ok, %{active: false} = issuer} -> {:error, "issuer #{issuer.id} is turned off"}
      other -> other
    end
  end

  defp verify(issuer, header, token) do
    alg = header["alg"]
    kid = header["kid"]

    with :ok <- allowed_alg(alg),
         {:ok, keys} <- issuer_keys(issuer, kid),
         {:ok, claims} <- verify_with(keys, alg, kid, token),
         :ok <- access_token_type(header, claims) do
      check_claims(issuer, claims)
    end
  end

  # A key set that cannot be had (`JwksCache` logs why) is the proxy's
  # failure, not the client's.
  defp issuer_keys(issuer, kid) do
    case JwksCache.keys(issuer, kid) do
      {:ok, keys} -> {:ok, keys}
      {:error, detail} -> {:unavailable, detail}
    end
  end

  # The header was read before the signature was checked; the signature
  # covers it, so by now it is the issuer's.
  defp access_token_type(header, claims) do
    cond do
      is_binary(header["typ"]) and media_type(header["typ"]) not in @header_types ->
        {:error, "typ #{inspect(header["typ"])} is not an access token"}

      is_binary(claims["typ"]) and HeaderUtils.lower_in?(claims["typ"], @other_payload_types) ->
        {:error, "payload typ #{inspect(claims["typ"])} is not an access token"}

      true ->
        :ok
    end
  end

  # RFC 7515 §4.1.9: compared case-insensitively, `application/` optional.
  defp media_type(typ) do
    typ |> String.downcase() |> String.replace_prefix("application/", "")
  end

  defp allowed_alg(alg) when alg in @algorithms, do: :ok
  defp allowed_alg(alg), do: {:error, "algorithm #{inspect(alg)} is not accepted"}

  defp verify_with(keys, alg, kid, token) do
    candidates = if kid, do: Enum.filter(keys, &(JwksCache.kid_of(&1) == kid)), else: keys

    Enum.find_value(candidates, {:error, "no key of the issuer verifies the signature"}, fn jwk ->
      case safe_verify(jwk, alg, token) do
        {true, %JOSE.JWT{fields: claims}, _jws} -> {:ok, claims}
        _ -> nil
      end
    end)
  end

  # A key or token JOSE cannot handle is a refusal, logged without the token
  # so a provider's broken key can be found.
  defp safe_verify(jwk, alg, token) do
    JOSE.JWT.verify_strict(jwk, [alg], token)
  rescue
    error ->
      Logger.warning(
        "[JwtSignIn] verifying with key #{inspect(JwksCache.kid_of(jwk))} (#{alg}) raised: " <>
          Exception.message(error)
      )

      false
  catch
    kind, reason ->
      Logger.warning(
        "[JwtSignIn] verifying with key #{inspect(JwksCache.kid_of(jwk))} (#{alg}) failed: " <>
          "#{kind} #{inspect(reason, limit: 5)}"
      )

      false
  end

  @doc """
  Checks `exp` (required, not past) and `nbf` (when present, not ahead),
  each with 60 seconds of leeway for clocks apart.
  """
  @spec check_time(map()) :: :ok | {:error, String.t()}
  def check_time(claims) do
    now = System.system_time(:second)

    cond do
      not is_number(claims["exp"]) -> {:error, "no exp"}
      claims["exp"] + @leeway_s <= now -> {:error, "expired"}
      is_number(claims["nbf"]) and claims["nbf"] - @leeway_s > now -> {:error, "not valid yet"}
      true -> :ok
    end
  end

  defp check_claims(issuer, claims) do
    case check_time(claims) do
      :ok -> check_subject_claims(issuer, claims)
      error -> error
    end
  end

  defp check_subject_claims(issuer, claims) do
    cond do
      not audience?(claims["aud"], issuer.audiences) ->
        {:error, "aud names none of the issuer's audiences"}

      not is_binary(claims[issuer.subject_claim]) ->
        {:error, "no #{issuer.subject_claim}"}

      true ->
        {:ok, claims}
    end
  end

  defp audience?(aud, audiences) when is_binary(aud), do: aud in audiences
  defp audience?(aud, audiences) when is_list(aud), do: Enum.any?(aud, &(&1 in audiences))
  defp audience?(_aud, _audiences), do: false

  defp sign_in(issuer, claims, site_id) do
    subject = claims[issuer.subject_claim]
    scopes = scopes(claims[issuer.scope_claim])

    case mapped_subject(issuer.id, subject) do
      {:ok, nil} when issuer.accept_unmapped_subjects ->
        {:ok,
         %{
           method: :jwt,
           client_id: nil,
           display_name: subject,
           tenant_id: issuer.tenant_id,
           trusted_issuer_id: issuer.id,
           token_iss: issuer.issuer,
           subject: subject,
           scopes: scopes,
           groups: claim_groups(issuer, claims)
         }}

      {:ok, nil} ->
        {:error, "subject #{inspect(subject)} of issuer #{issuer.id} is mapped to no client"}

      {:ok, user} ->
        with :ok <- usable(user, site_id) do
          {:ok,
           %{
             method: :jwt,
             client_id: user.client_id,
             display_name: user.display_name,
             tenant_id: issuer.tenant_id,
             trusted_issuer_id: issuer.id,
             token_iss: issuer.issuer,
             subject: subject,
             scopes: scopes
           }}
        end

      {:unavailable, detail} ->
        {:unavailable, detail}
    end
  end

  defp usable(user, site_id) do
    cond do
      not user.user_active ->
        {:error, "client #{user.client_id} is inactive"}

      user.tenant_disabled ->
        {:error, "client #{user.client_id}: tenant disabled"}

      not site_allowed?(user, site_id) ->
        {:error, "client #{user.client_id}: site not allowed"}

      true ->
        :ok
    end
  end

  defp site_allowed?(%{all_reverse_sites: true}, _site_id), do: true
  defp site_allowed?(%{reverse_site_ids: ids}, site_id), do: site_id in ids

  @doc "The scopes of a scope claim: a space-separated string or a list of strings."
  @spec scopes(term()) :: [String.t()]
  def scopes(value) when is_binary(value), do: String.split(value, " ", trim: true)
  def scopes(value) when is_list(value), do: Enum.filter(value, &is_binary/1)
  def scopes(_value), do: []

  defp claim_groups(%{groups_claim: claim}, claims) when is_binary(claim) and claim != "" do
    case claims[claim] do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      name when is_binary(name) -> [name]
      _ -> []
    end
  end

  defp claim_groups(_issuer, _claims), do: []

  # ── cache ──────────────────────────────────────────────────────────

  @doc """
  Drops one issuer's cached settings, mapped subjects and key set after a
  change to it, and has `Proxy.SignInCopy` take the change.
  """
  @spec forget_issuer(String.t()) :: :ok
  def forget_issuer(issuer_id) do
    forget_issuer_here(issuer_id)
    SignInCopy.changed({:issuer, issuer_id})
  end

  @doc "Drops what this node has cached of one issuer."
  @spec forget_issuer_here(String.t()) :: :ok
  def forget_issuer_here(issuer_id) do
    TtlCache.delete(@table, {:issuer, issuer_id})
    TtlCache.match_delete(@table, {{:subject, issuer_id, :_}, :_, :_})

    JwksCache.forget(issuer_id)
    IntrospectionCache.forget(issuer_id)
  end

  @doc """
  Drops the cached subjects of one client, and every cached "mapped to
  no one", since a new mapping may be this user's.
  """
  @spec forget_user(String.t()) :: :ok
  def forget_user(client_id) do
    TtlCache.match_delete(@table, {{:subject, :_, :_}, %{client_id: client_id}, :_})
    TtlCache.match_delete(@table, {{:subject, :_, :_}, nil, :_})
  end

  @doc "Drops what is cached for one tenant."
  @spec forget_tenant(String.t()) :: :ok
  def forget_tenant(tenant_id) do
    TtlCache.match_delete(@table, {:_, %{tenant_id: tenant_id}, :_})
    TtlCache.match_delete(@table, {{:subject, :_, :_}, nil, :_})
  end

  @doc "Drops everything cached."
  @spec clear() :: :ok
  def clear do
    TtlCache.clear(@table)
    JwksCache.clear()
    IntrospectionCache.clear()
  end

  defp issuer(id) do
    cached({:issuer, id}, fn ->
      from_database = fn ->
        Ash.get(TrustedIssuer, id, authorize?: false, not_found_error?: false)
      end

      case SignInCopy.read(from_database, fn -> {:ok, SignInCopy.issuer(id)} end) do
        {:ok, nil} -> {:ok, nil}
        {:ok, issuer} -> {:ok, issuer_entry(issuer)}
        {:error, error} -> {:error, error}
      end
    end)
    |> case do
      {:ok, nil} -> {:ok, :missing}
      other -> other
    end
  end

  defp issuer_entry(issuer) do
    Map.take(issuer, [
      :id,
      :tenant_id,
      :issuer,
      :kind,
      :jwks_url,
      :introspection_url,
      :introspection_auth_profile_id,
      :introspection_cache_s,
      :audiences,
      :subject_claim,
      :scope_claim,
      :groups_claim,
      :accept_unmapped_subjects,
      :active
    ])
  end

  defp mapped_subject(issuer_id, subject) do
    cached({:subject, issuer_id, subject}, fn ->
      from_database = fn ->
        ClientJwtSubject
        |> Ash.Query.filter(trusted_issuer_id == ^issuer_id and subject == ^subject)
        |> Ash.Query.load(client: [:tenant])
        |> Ash.read(authorize?: false)
      end

      from_copy = fn -> {:ok, SignInCopy.subjects(issuer_id, subject)} end

      case SignInCopy.read(from_database, from_copy) do
        {:ok, [mapping]} -> {:ok, user_entry(mapping.client)}
        {:ok, []} -> {:ok, nil}
        {:error, error} -> {:error, error}
      end
    end)
  end

  defp user_entry(user) do
    %{
      client_id: user.id,
      display_name: user.display_name,
      tenant_id: user.tenant_id,
      user_active: user.active,
      tenant_disabled: user.tenant.disabled == true,
      all_reverse_sites: user.all_reverse_sites,
      reverse_site_ids: user.reverse_site_ids || []
    }
  end

  defp cached(key, load) do
    case TtlCache.fetch(@table, key, Defaults.client_api_key_cache_ttl_ms(), load) do
      {:ok, value} ->
        {:ok, value}

      {:error, error} ->
        Logger.error(
          "Could not read #{inspect(elem(key, 0))} to sign a request in with a JWT; " <>
            "refused: #{inspect(error)}"
        )

        {:unavailable, "lookup failed"}
    end
  rescue
    error ->
      Logger.error(
        "Could not read #{inspect(elem(key, 0))} to sign a request in with a JWT; " <>
          "refused: #{Exception.message(error)}"
      )

      {:unavailable, "lookup failed"}
  end
end
