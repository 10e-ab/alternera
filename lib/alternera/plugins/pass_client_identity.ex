defmodule Alternera.Plugins.PassClientIdentity do
  @moduledoc """
  Tells the upstream who the client is: adds a short JWT signed with the
  tenant's key (`Proxy.ClientIdentityToken`) to the request, in the
  `Alternera-Client` header unless `header` names another. The upstream
  checks it against the tenant's published key set, for its `iss`, its
  `aud` (the step's `audience`) and its `exp`, and reads the client from
  its claims, instead of being handed the credential the client signed in
  with.

      %{"audience" => "orders-service", "lifetime_seconds" => 60}

  `audience` is required: what the upstream calls itself, so a token
  minted for one service is no good at another. `lifetime_seconds` is
  5..3600, 60 when left out. `anonymous` says what a request with no
  signed-in client gets: `fail` (the default) fails the step with
  `unauthenticated` and status 401, `skip` sends it on without the header.

  A header of the same name the client sent is replaced, never passed on,
  so a client cannot speak for someone else. The header is added to the
  exchange's `redact_headers`, so the recording keeps the redaction marker,
  not the token. In the editor's preview it signs nothing: the header
  names the audience instead.

  It is written as `call/3`: the client and the signature come through
  `Plugin.Provisional.Identity`, which the proxy answers from the request's
  sign-in (`Plugins.PluginHost.Identity`, `Proxy.ClientIdentityToken`), and it
  writes its header, or removes the client's (`:remove`) when it skips an
  anonymous client.
  """

  use Alternera.Plugin,
    id: "pass_client_identity",
    docs: "pass_client_identity/docs/user.md",
    name: "Pass client identity",
    description:
      "Adds a short-lived JWT the tenant signs, naming the signed-in client (client or token subject, groups, scopes), for an upstream to check against the tenant's key set; fails with unauthenticated for an anonymous client unless told to skip.",
    settings: :cast,
    inline: true

  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Identity
  alias Alternera.Plugin.SettingError

  @default_header "alternera-client"
  @default_lifetime 60
  @lifetime_range 5..3600
  @max_audience_bytes 500
  # A header name (a token), or empty for the default.
  @token_header "^(?:[!#$%&'*+\\-.^_`|~0-9A-Za-z]{1,64})?$"
  @token_header_regex Regex.compile!(@token_header)

  # Headers the request needs as they are: its credentials and framing, the
  # hop-by-hop ones a forwarder strips or acts on, and those the proxy writes
  # itself (`Forwarded`, `X-Forwarded-*`).
  @reserved_headers ~w(authorization proxy-authorization host content-length
                       transfer-encoding cookie connection keep-alive
                       proxy-connection te trailer upgrade forwarded)

  @impl true
  def sides, do: [:request]

  # `audience` is required, but a Configuration step may fill it: the
  # runner fails the step `not_configured` when it is still empty. The
  # header's location is built here, once, with its lower-case name.
  @impl true
  def settings_opts(%{values: values}) do
    case header(values["header"]) do
      {:ok, header} ->
        {:ok,
         %{
           audience: values["audience"],
           lifetime: values["lifetime_seconds"],
           header: header,
           location: header_location(header),
           anonymous: if(values["anonymous"] == "skip", do: :skip, else: :fail)
         }}

      {:error, error} ->
        {:error, [error]}
    end
  end

  defp header(header) when header in [nil, ""], do: {:ok, @default_header}

  defp header(header) do
    if reserved_header?(header),
      do:
        {:error,
         SettingError.new(
           ["header"],
           "header #{inspect(header)} is one the request needs for itself"
         )},
      else: {:ok, String.downcase(header)}
  end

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

  # The header it writes, named by the settings (or the default, which the
  # schema cannot say: its `at` is `[]`).
  @impl true
  def signature(settings, derived) do
    raw = if is_map(settings), do: Map.get(settings, "header"), else: nil
    raw = if is_binary(raw), do: String.trim(raw), else: raw

    {name, at} =
      case is_binary(raw) && Regex.match?(@token_header_regex, raw) && header(raw) do
        {:ok, name} when raw != "" -> {name, ["header"]}
        _default -> {@default_header, []}
      end

    %{derived | writes: derived.writes ++ [%{location: header_location(name), at: at}]}
  end

  defp header_location(name), do: Location.header(:request_headers, name)

  @impl true
  def call(_inputs, opts, context) do
    case Map.get(context, :tenant_id) do
      nil ->
        {:error, "unauthenticated", "the request belongs to no tenant, so no key signs for it",
         %{status: 401}}

      _tenant_id ->
        assert(opts, context)
    end
  end

  # The header the client sent goes whatever happens, every spelling of
  # it, so the upstream sees only the one the step writes, or none.
  defp assert(opts, context) do
    header = opts.location

    case {Identity.client(context, opts.audience, opts.lifetime), opts.anonymous} do
      {:anonymous, :skip} ->
        {:ok, [{header, :remove}], %{client: :anonymous}}

      {:anonymous, :fail} ->
        {:error, "unauthenticated", "no signed-in client to assert", %{status: 401}}

      {{:ok, claims}, _anonymous} ->
        with {:ok, token} <- token(claims, opts, context) do
          {:ok, [{header, token}], %{client: claims["sub"], audience: opts.audience},
           %{directives: %{redact_headers: [opts.header]}}}
        end
    end
  end

  # A preview signs nothing: the header says what it would hold.
  defp token(_claims, opts, %{dry_run?: true}),
    do: {:ok, "(client identity token for #{inspect(opts.audience)})"}

  defp token(claims, _opts, context) do
    case Identity.sign(context, claims) do
      {:ok, token} -> {:ok, token}
      {:error, detail} -> {:error, "assertion_failed", detail}
    end
  end

  @impl true
  def editor, do: {:builtin, :pass_client_identity}

  @impl true
  def settings_schema do
    [
      %{
        key: "audience",
        type: :string,
        required: true,
        trim: true,
        max_length: @max_audience_bytes,
        description:
          "The token's `aud`: what the upstream calls itself, which it checks. At most #{@max_audience_bytes} bytes."
      },
      %{
        key: "lifetime_seconds",
        type: :integer,
        required: false,
        range: {@lifetime_range.first, @lifetime_range.last},
        default: @default_lifetime,
        description:
          "How long the token is valid, in seconds; #{@default_lifetime} when left out."
      },
      %{
        key: "header",
        # It names the header the step writes, which the signature holds.
        configurable: false,
        type: :string,
        required: false,
        trim: true,
        pattern: @token_header,
        description:
          "The header the token goes in, `Alternera-Client` when left out. A header of that name the client sent is replaced."
      },
      %{
        key: "anonymous",
        type: :enum,
        required: false,
        values: ["fail", "skip"],
        default: "fail",
        description:
          "What a request with no signed-in client gets: `fail` (the default) fails the step with `unauthenticated` (401), `skip` sends it on without the header."
      }
    ]
  end

  @impl true
  def describe(settings) when is_map(settings) do
    case Map.get(settings, "audience") do
      audience when is_binary(audience) and audience != "" -> "Asserts the client to #{audience}"
      _ -> "Asserts the client"
    end
  end

  def describe(_settings), do: "Asserts the client"
end
