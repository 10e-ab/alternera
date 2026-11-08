defmodule AlterneraProxy.Plugins.AssertCaller do
  @moduledoc """
  Tells the upstream who the caller is: adds a short JWT signed with the
  tenant's key (`Proxy.CallerAssertion`) to the request, in the
  `Alternera-Caller` header unless `header` names another. The upstream
  checks it against the tenant's published key set, for its `iss`, its
  `aud` (the step's `audience`) and its `exp`, and reads the caller from
  its claims, instead of being handed the credential the caller signed in
  with.

      %{"audience" => "orders-service", "lifetime_seconds" => 60}

  `audience` is required: what the upstream calls itself, so an assertion
  minted for one service is no good at another. `lifetime_seconds` is
  5..3600, 60 when left out. `anonymous` says what a request with no
  signed-in caller gets: `fail` (the default) fails the step with
  `unauthenticated` and status 401, `skip` sends it on without the header.

  A header of the same name the client sent is replaced, never passed on,
  so a client cannot speak for someone else. The header is added to the
  exchange's `redact_headers`, so the recording keeps the redaction marker,
  not the token. In the editor's preview it signs nothing: the header
  names the audience instead. The step needs the `client_auth` licence.
  """

  use AlterneraProxy.Plugin,
    id: "assert_caller",
    docs: "assert_caller/docs/user.md",
    name: "Assert caller",
    description:
      "Adds a short-lived JWT the tenant signs, naming the signed-in caller (proxy user or token subject, groups, scopes), for an upstream to check against the tenant's key set; fails with unauthenticated for an anonymous caller unless told to skip.",
    feature: :client_auth

  alias AlterneraProxy.Proxy.CallerAssertion

  @keys ~w(audience lifetime_seconds header anonymous)
  @default_header "alternera-caller"
  @default_lifetime 60
  @lifetime_range 5..3600
  @max_audience_bytes 500
  @token_header ~r/^[!#$%&'*+\-.^_`|~0-9A-Za-z]{1,64}$/

  # Headers the request needs as they are: its credentials and framing, the
  # hop-by-hop ones a forwarder strips or acts on, and those the proxy writes
  # itself (`Forwarded`, `X-Forwarded-*`).
  @reserved_headers ~w(authorization proxy-authorization host content-length
                       transfer-encoding cookie connection keep-alive
                       proxy-connection te trailer upgrade forwarded)

  @impl true
  def sides, do: [:request]

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, audience} <- audience(Map.get(settings, "audience")),
         {:ok, lifetime} <- lifetime(Map.get(settings, "lifetime_seconds")),
         {:ok, header} <- header(Map.get(settings, "header")),
         {:ok, anonymous} <- anonymous(Map.get(settings, "anonymous")) do
      {:ok, %{audience: audience, lifetime: lifetime, header: header, anonymous: anonymous}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Assert caller settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error, "unknown Assert caller setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp audience(audience) when is_binary(audience) do
    case String.trim(audience) do
      "" ->
        {:error, "the audience is required: what the upstream calls itself"}

      trimmed when byte_size(trimmed) <= @max_audience_bytes ->
        {:ok, trimmed}

      _long ->
        {:error, "the audience is over #{@max_audience_bytes} bytes"}
    end
  end

  defp audience(nil), do: {:error, "the audience is required: what the upstream calls itself"}
  defp audience(_other), do: {:error, "the audience must be text"}

  defp lifetime(nil), do: {:ok, @default_lifetime}
  defp lifetime(""), do: {:ok, @default_lifetime}

  defp lifetime(seconds) when is_integer(seconds) and seconds in @lifetime_range,
    do: {:ok, seconds}

  defp lifetime(seconds) when is_binary(seconds) do
    case Integer.parse(String.trim(seconds)) do
      {number, ""} -> lifetime(number)
      _ -> {:error, "the lifetime #{inspect(seconds)} is not a number"}
    end
  end

  defp lifetime(seconds),
    do:
      {:error,
       "the lifetime #{inspect(seconds)} is not in #{@lifetime_range.first}..#{@lifetime_range.last} seconds"}

  defp header(nil), do: {:ok, @default_header}
  defp header(""), do: {:ok, @default_header}

  defp header(header) when is_binary(header) do
    header = String.trim(header)

    cond do
      not Regex.match?(@token_header, header) ->
        {:error, "the header #{inspect(header)} is not a header name"}

      reserved_header?(String.downcase(header)) ->
        {:error, "the header #{inspect(header)} is one the request needs for itself"}

      true ->
        {:ok, String.downcase(header)}
    end
  end

  defp header(_other), do: {:error, "the header must be text"}

  @doc """
  Whether the token may not go in the header `name` (any case): one the
  request needs as it is, a hop-by-hop one or one the proxy writes itself.
  The editor leaves these out of the names it suggests.
  """
  @spec reserved_header?(String.t()) :: boolean()
  def reserved_header?(name) do
    name = String.downcase(name)
    name in @reserved_headers or String.starts_with?(name, "x-forwarded-")
  end

  defp anonymous(nil), do: {:ok, :fail}
  defp anonymous(""), do: {:ok, :fail}
  defp anonymous("fail"), do: {:ok, :fail}
  defp anonymous("skip"), do: {:ok, :skip}
  defp anonymous(other), do: {:error, "anonymous #{inspect(other)} is neither fail nor skip"}

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def request(request, opts, context) do
    case Map.get(context, :tenant_id) do
      nil ->
        {:error, "unauthenticated", "the request belongs to no tenant, so no key signs for it",
         %{status: 401}}

      tenant_id ->
        assert(request, tenant_id, opts, context)
    end
  end

  defp assert(request, tenant_id, opts, context) do
    headers = drop_header(Map.get(request, :headers) || %{}, opts.header)

    claims =
      CallerAssertion.claims(
        Map.get(request, :auth_info),
        tenant_id,
        opts.audience,
        opts.lifetime
      )

    case {claims, opts.anonymous} do
      {nil, :skip} ->
        {:cont, Map.put(request, :headers, headers), %{summary: %{caller: :anonymous}}}

      {nil, :fail} ->
        {:error, "unauthenticated", "no signed-in caller to assert", %{status: 401}}

      {claims, _anonymous} ->
        with {:ok, token} <- token(tenant_id, claims, opts, context) do
          {:cont, Map.put(request, :headers, Map.put(headers, opts.header, token)),
           %{
             directives: %{redact_headers: [opts.header]},
             summary: %{caller: claims["sub"], audience: opts.audience}
           }}
        end
    end
  end

  # A preview signs nothing: the header says what it would hold.
  defp token(_tenant_id, _claims, opts, %{dry_run?: true}),
    do: {:ok, "(caller assertion for #{inspect(opts.audience)})"}

  defp token(tenant_id, claims, _opts, _context) do
    case CallerAssertion.sign(tenant_id, claims) do
      {:ok, token} -> {:ok, token}
      {:error, detail} -> {:error, "assertion_failed", detail}
    end
  end

  # Every spelling of the header the client sent goes, so the upstream
  # sees only the one the step writes, or none.
  defp drop_header(headers, name) do
    Map.reject(headers, fn {key, _value} -> String.downcase(to_string(key)) == name end)
  end

  @impl true
  def editor, do: {:builtin, :assert_caller}

  @impl true
  def settings_schema do
    [
      %{
        key: "audience",
        type: :string,
        required: true,
        description:
          "The assertion's `aud`: what the upstream calls itself, which it checks. At most #{@max_audience_bytes} bytes."
      },
      %{
        key: "lifetime_seconds",
        type: :integer,
        required: false,
        range: {@lifetime_range.first, @lifetime_range.last},
        description:
          "How long the assertion is valid, in seconds; #{@default_lifetime} when left out."
      },
      %{
        key: "header",
        type: :string,
        required: false,
        description:
          "The header the assertion goes in, `Alternera-Caller` when left out. A header of that name the client sent is replaced."
      },
      %{
        key: "anonymous",
        type: :enum,
        required: false,
        values: ["fail", "skip"],
        description:
          "What a request with no signed-in caller gets: `fail` (the default) fails the step with `unauthenticated` (401), `skip` sends it on without the header."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    case Map.get(settings, "audience") do
      audience when is_binary(audience) and audience != "" -> "Asserts the caller to #{audience}"
      _ -> "Asserts the caller"
    end
  end

  def describe(_settings), do: "Asserts the caller"
end
