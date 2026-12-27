defmodule AlterneraWeb.TenantShow.ReverseSiteForm do
  @moduledoc """
  A reverse site's form and writes, for the Workbench's site editor
  (`Workbench.ReverseSiteItem`), and the reads the Reverse sites tab shares
  with it (`TenantShow.ReverseSitesTab`).

  The form is a map of string fields as the browser posts them
  (`default_form/0`, `form_for/1`); `attrs/2` turns it into the resource's
  attributes, or the message of what the form still lacks. Writes made from
  the editor tell the tenant page (`broadcast_changed/1`), which reads its
  site list again.
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Callout, only: [callout: 1]

  require Logger
  require Ash.Query

  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.Proxy.ReverseSite
  alias Alternera.SSL.ServerCertificate
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.TenantShow.UsagePlansTab

  @sign_in_methods ~w(api_key client_secret jwt tenant_token client_certificate client_address)

  # ---- Form ------------------------------------------------------------------

  @doc "The form of a site not created yet."
  @spec default_form() :: map()
  def default_form do
    %{
      "name" => "",
      "hostnames" => "",
      "answer_only" => "false",
      "upstream_scheme" => "http",
      "upstream_host" => "",
      "upstream_port" => "",
      "host_header_policy" => "preserve",
      "forward_headers" => "true",
      "send_traceparent" => "false",
      "send_correlation_id" => "false",
      "send_request_start" => "false",
      "accept_draft_calls" => "false",
      "send_server_timing" => "false",
      "max_concurrent_connections" => "",
      "upstream_pool_size" => "",
      "upstream_http2_connections" => "",
      "enabled" => "true",
      "server_certificate_id" => "",
      "client_certificate" => "off",
      "client_ca_pem" => "",
      "key_exchange_client" => "tenant",
      "key_exchange_client_report_only" => "true",
      "sign_in" => "open",
      "sign_in_methods" => ["api_key"],
      "api_key_header" => "",
      "client_id_header" => "client-id",
      "client_secret_header" => "client-secret",
      "upstream_checks_client_secret" => "false",
      "trusted_issuer_ids" => [],
      "pass_token_upstream" => "false",
      "default_usage_plan_id" => "",
      "anonymous_usage_plan_id" => "",
      "rate_limit_fields" => "false",
      "environment_id" => ""
    }
  end

  @doc "The form of a saved site, its hostnames loaded."
  @spec form_for(ReverseSite.t()) :: map()
  def form_for(site) do
    %{
      "name" => site.name || "",
      "hostnames" => Enum.join(site.hostnames || [], "\n"),
      "answer_only" => to_string(is_nil(site.upstream_host)),
      # An answer-only site has none; the scheme box still needs a choice
      # for when the box is unchecked.
      "upstream_scheme" => to_string(site.upstream_scheme || :http),
      "upstream_host" => site.upstream_host || "",
      "upstream_port" => to_string(site.upstream_port),
      "host_header_policy" => to_string(site.host_header_policy),
      "forward_headers" => to_string(site.forward_headers),
      "send_traceparent" => to_string(site.send_traceparent),
      "send_correlation_id" => to_string(site.send_correlation_id),
      "send_request_start" => to_string(site.send_request_start),
      "accept_draft_calls" => to_string(site.accept_draft_calls),
      "send_server_timing" => to_string(site.send_server_timing),
      # nil (no cap of the site's own) shows as an empty box.
      "max_concurrent_connections" => to_string(site.max_concurrent_connections),
      # nil (the default size) shows as an empty box.
      "upstream_pool_size" => to_string(site.upstream_pool_size),
      # nil (the tenant's value) shows as an empty box.
      "upstream_http2_connections" => to_string(site.upstream_http2_connections),
      "enabled" => to_string(site.enabled),
      "server_certificate_id" => site.server_certificate_id || "",
      "client_certificate" => to_string(site.client_certificate),
      "client_ca_pem" => site.client_ca_pem || "",
      "sign_in" => to_string(site.sign_in),
      "sign_in_methods" => Enum.map(site.sign_in_methods || [:api_key], &to_string/1),
      "api_key_header" => site.api_key_header || "",
      "client_id_header" => site.client_id_header,
      "client_secret_header" => site.client_secret_header,
      "upstream_checks_client_secret" => to_string(site.upstream_checks_client_secret),
      "trusted_issuer_ids" => site.trusted_issuer_ids || [],
      "pass_token_upstream" => to_string(site.pass_token_upstream == true)
    }
    |> Map.merge(usage_plan_form(site))
    |> Map.merge(key_exchange_form(site))
  end

  # The site's own client key exchange setting; "tenant" when it has none.
  defp key_exchange_form(site) do
    %{
      "key_exchange_client" => to_string(site.key_exchange_client || :tenant),
      "key_exchange_client_report_only" =>
        to_string(site.key_exchange_client_report_only != false)
    }
  end

  # The usage plans and the environment: the site's other references.
  defp usage_plan_form(site) do
    %{
      "default_usage_plan_id" => site.default_usage_plan_id || "",
      "anonymous_usage_plan_id" => site.anonymous_usage_plan_id || "",
      "rate_limit_fields" => to_string(site.rate_limit_fields == true),
      "environment_id" => site.environment_id || ""
    }
  end

  @doc """
  The resource's attributes for `form`, or the message of what it lacks.
  `context` holds what the form may name: `trusted_issuers` and
  `usage_plans`. The Environment select's change is
  `EnvironmentTag.change/1`, which reads the licence itself.
  """
  @spec attrs(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def attrs(form, context) do
    case parse_hostnames(form["hostnames"]) do
      [] ->
        {:error, "At least one hostname is required"}

      hostnames ->
        with {:ok, sign_in} <- sign_in_attrs(form, context) do
          {:ok,
           form
           |> site_attrs(hostnames)
           |> Map.merge(sign_in)
           |> Map.merge(EnvironmentTag.change(form))}
        end
    end
  end

  defp site_attrs(params, hostnames) do
    params
    |> upstream_attrs()
    |> Map.merge(%{
      name: params["name"],
      enabled: params["enabled"] == "true",
      host_header_policy: params["host_header_policy"],
      forward_headers: params["forward_headers"] == "true",
      send_traceparent: params["send_traceparent"] == "true",
      send_correlation_id: params["send_correlation_id"] == "true",
      send_request_start: params["send_request_start"] == "true",
      accept_draft_calls: params["accept_draft_calls"] == "true",
      send_server_timing: params["send_server_timing"] == "true",
      # An empty box is nil: no cap, and on an edit it clears a stored one.
      # Anything else goes to the resource as typed, which refuses what is
      # not an integer of 1 or more.
      max_concurrent_connections: blank_to_nil(params["max_concurrent_connections"]),
      # The same: empty is the default size, and clears a stored one.
      upstream_pool_size: blank_to_nil(params["upstream_pool_size"]),
      upstream_http2_connections: blank_to_nil(params["upstream_http2_connections"]),
      server_certificate_id: blank_to_nil(params["server_certificate_id"]),
      hostnames: hostnames
    })
    |> Map.merge(client_certificate_attrs(params))
    |> Map.merge(key_exchange_attrs(params))
  end

  # "Tenant setting" is nil, the site following the tenant. Report only
  # matters only under Require; it is kept as posted otherwise, so switching
  # back to Require brings the choice back.
  defp key_exchange_attrs(params) do
    %{
      key_exchange_client:
        case params["key_exchange_client"] do
          "prefer" -> :prefer
          "require" -> :require
          _tenant -> nil
        end,
      key_exchange_client_report_only: params["key_exchange_client_report_only"] != "false"
    }
  end

  # "Off" sends no bundle, which also clears a stored one on an edit, the
  # way "No upstream" clears the upstream. The resource refuses another mode
  # without a server certificate or a readable bundle.
  defp client_certificate_attrs(%{"client_certificate" => mode} = params)
       when mode in ["optional", "required"] do
    %{client_certificate: mode, client_ca_pem: blank_to_nil(params["client_ca_pem"])}
  end

  defp client_certificate_attrs(_params), do: %{client_certificate: :off, client_ca_pem: nil}

  # The sign-in fields. An empty header is nil, the Authorization: Bearer
  # default.
  #
  # The methods and issuers post as checkbox lists after a hidden "". While
  # Open they are hidden fields, kept so going back brings them back; a site
  # that signs clients in needs a method, and the token method an issuer.
  # Only issuers of this tenant that the form lists are saved, so a deleted
  # one drops out on the next save. Pass the token on is a checkbox under
  # the issuers, and a hidden field whenever they are hidden.
  #
  # The plans follow the same rule: only a plan of this tenant that the form
  # lists is saved. The anonymous plan applies only where sign-in is
  # optional, so any other mode clears it in the same write (the resource
  # refuses it otherwise); the plan for signed-in clients and the RateLimit
  # fields switch are hidden fields while Open, kept for going back.
  defp sign_in_attrs(params, context) do
    sign_in = params["sign_in"] || "open"
    methods = posted_methods(params)
    known_issuers = MapSet.new(context.trusted_issuers, & &1.id)

    issuer_ids =
      params["trusted_issuer_ids"]
      |> List.wrap()
      |> Enum.filter(&MapSet.member?(known_issuers, &1))
      |> Enum.uniq()

    base = %{
      sign_in: sign_in,
      api_key_header: params["api_key_header"] |> to_string() |> String.trim() |> blank_to_nil(),
      client_id_header: header_or(params["client_id_header"], "client-id"),
      client_secret_header: header_or(params["client_secret_header"], "client-secret"),
      upstream_checks_client_secret: params["upstream_checks_client_secret"] == "true",
      trusted_issuer_ids: issuer_ids,
      pass_token_upstream: params["pass_token_upstream"] == "true",
      default_usage_plan_id:
        UsagePlansTab.known_plan_id(params["default_usage_plan_id"], context.usage_plans),
      anonymous_usage_plan_id:
        if(sign_in == "optional",
          do: UsagePlansTab.known_plan_id(params["anonymous_usage_plan_id"], context.usage_plans),
          else: nil
        ),
      rate_limit_fields: params["rate_limit_fields"] == "true"
    }

    cond do
      sign_in != "open" and methods == [] ->
        {:error, "Pick at least one way clients sign in"}

      sign_in != "open" and "jwt" in methods and issuer_ids == [] ->
        {:error, "Pick at least one trusted issuer for sign-in by token"}

      # Open with every method unticked: keep the stored methods.
      methods == [] ->
        {:ok, base}

      true ->
        {:ok, Map.put(base, :sign_in_methods, methods)}
    end
  end

  defp header_or(value, default),
    do: value |> to_string() |> String.trim() |> blank_to_nil() || default

  defp posted_methods(params) do
    params["sign_in_methods"]
    |> List.wrap()
    |> Enum.filter(&(&1 in @sign_in_methods))
    |> Enum.uniq()
  end

  # "No upstream" sends all three as nil, which also clears a stored
  # upstream on an edit; the resource holds them all-or-none.
  defp upstream_attrs(%{"answer_only" => "true"}),
    do: %{upstream_scheme: nil, upstream_host: nil, upstream_port: nil}

  defp upstream_attrs(params) do
    %{
      upstream_scheme: params["upstream_scheme"],
      upstream_host: params["upstream_host"],
      upstream_port: params["upstream_port"]
    }
  end

  @doc "The hostnames of the form's box: one a line, blank lines dropped."
  @spec parse_hostnames(String.t() | nil) :: [String.t()]
  def parse_hostnames(nil), do: []

  def parse_hostnames(raw) do
    raw
    |> String.split(~r/[\r\n]+/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # ---- Reads -----------------------------------------------------------------

  @doc "One of `tenant_id`'s sites, its hostnames loaded, as `actor` may read it."
  @spec get_site(String.t(), String.t(), term()) :: {:ok, ReverseSite.t()} | {:error, term()}
  def get_site(site_id, tenant_id, actor) do
    query =
      ReverseSite
      |> Ash.Query.filter(id == ^site_id)
      |> Ash.Query.load(:hostnames)

    case Ash.read_one(query, tenant: tenant_id, actor: actor) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, site} -> {:ok, site}
      {:error, error} -> {:error, error}
    end
  end

  @doc "The tenant's sites, oldest first, their hostnames loaded; none on a failed read."
  @spec load_sites(String.t(), term()) :: [ReverseSite.t()]
  def load_sites(tenant_id, actor) do
    query =
      ReverseSite
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.Query.load(:hostnames)

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, sites} ->
        sites

      {:error, error} ->
        Logger.error("Failed to load reverse sites for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  @doc "The tenant's server certificates by name; none on a failed read."
  @spec load_certificates(String.t(), term()) :: [ServerCertificate.t()]
  def load_certificates(tenant_id, actor) do
    case Ash.read(ServerCertificate |> Ash.Query.sort(name: :asc),
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, certs} ->
        certs

      {:error, error} ->
        Logger.error(
          "Failed to load server certificates for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc "The tenant's trusted issuers by name; none on a failed read."
  @spec load_trusted_issuers(String.t(), term()) :: [TrustedIssuer.t()]
  def load_trusted_issuers(tenant_id, actor) do
    case Ash.read(TrustedIssuer |> Ash.Query.sort(name: :asc), actor: actor, tenant: tenant_id) do
      {:ok, issuers} ->
        issuers

      {:error, error} ->
        Logger.error("Failed to load trusted issuers for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  # ---- Writes ----------------------------------------------------------------

  @doc "Creates a site in `tenant_id`."
  @spec create(map(), String.t(), term()) :: {:ok, ReverseSite.t()} | {:error, term()}
  def create(attrs, tenant_id, actor) do
    ReverseSite
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant_id, actor: actor)
    |> Ash.create()
  end

  @doc """
  Updates `site_id`. The site is read again first: Ash skips a write it
  thinks changes nothing, judged against the struct it is given, so a stale
  copy could leave a plan in place that the form cleared.
  """
  @spec update(String.t(), map(), String.t(), term()) :: {:ok, ReverseSite.t()} | {:error, term()}
  def update(site_id, attrs, tenant_id, actor) do
    with {:ok, fresh} <- get_site(site_id, tenant_id, actor) do
      fresh
      |> Ash.Changeset.for_update(:update, attrs, tenant: tenant_id, actor: actor)
      |> Ash.update()
    end
  end

  @doc """
  Starts (`true`) or stops (`false`) serving `site_id`. The caller names
  the state it wants rather than flipping its own copy of the site, which
  another tab may have made stale; the site is read again for the same
  reason as in `update/4`.
  """
  @spec set_enabled(String.t(), boolean(), String.t(), term()) ::
          {:ok, ReverseSite.t()} | {:error, term()}
  def set_enabled(site_id, enabled?, tenant_id, actor) do
    action = if enabled?, do: :enable, else: :disable

    with {:ok, fresh} <- get_site(site_id, tenant_id, actor) do
      fresh
      |> Ash.Changeset.for_update(action, %{}, tenant: tenant_id, actor: actor)
      |> Ash.update()
    end
  end

  @doc "Deletes `site`."
  @spec delete(ReverseSite.t(), String.t(), term()) :: :ok | {:error, term()}
  def delete(site, tenant_id, actor), do: Ash.destroy(site, tenant: tenant_id, actor: actor)

  # ---- Errors ----------------------------------------------------------------

  @doc "A write's error in words."
  @spec format_error(term()) :: String.t()
  def format_error(%Ash.Error.Forbidden{} = error) do
    # A policy refusal surfaces as Forbidden; show the underlying messages
    # when present instead of a generic permission error.
    case error.errors do
      [_ | _] = errors -> Enum.map_join(errors, ", ", &error_message/1)
      _ -> "You don't have permission to perform this action"
    end
  end

  def format_error(%Ash.Error.Invalid{} = error) do
    Enum.map_join(error.errors, ", ", &error_message/1)
  end

  def format_error(error) when is_binary(error), do: error

  # Any other shape is an internal term: every caller has logged it, so the
  # user is told where to look instead of shown it.
  def format_error(_error), do: "Something went wrong; the details are in the server log"

  defp error_message(err) when is_exception(err) do
    message = Exception.message(err)

    case err do
      %{field: field} when not is_nil(field) -> "#{field}: #{message}"
      _ -> message
    end
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(err), do: inspect(err)

  # ---- Change notices --------------------------------------------------------

  @doc "The PubSub topic of `tenant_id`'s site changes."
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "reverse_sites:" <> tenant_id

  @doc "Tells the pages listing `tenant_id`'s sites that one changed."
  @spec broadcast_changed(String.t()) :: :ok
  def broadcast_changed(tenant_id) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           topic(tenant_id),
           {:reverse_sites_changed, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to announce a reverse site change in tenant #{tenant_id}: #{inspect(error)}"
        )

        :ok
    end
  end

  @doc "What the Accept draft calls box says, in both site forms."
  @spec draft_calls_help() :: String.t()
  def draft_calls_help do
    "A call may name a request's draft with the Alternera-Draft header and a token from the " <>
      "request's Pipeline drafts tab. It then runs that draft instead of what is live, and its " <>
      "steps call the real systems. A token works only for a client that signs in: with " <>
      "Sign-in Open, every draft call is refused. Off, a call with the header is refused."
  end

  attr :id, :string, required: true
  attr :form, :map, required: true

  @doc "Says, under a switch that is on, that no draft call can sign in at the site."
  def draft_calls_need_sign_in(assigns) do
    ~H"""
    <.callout
      :if={@form["accept_draft_calls"] == "true" and @form["sign_in"] == "open"}
      id={@id}
      kind={:warning}
      size={:sm}
    >
      <:title>Draft calls need sign-in</:title>
      A draft token works only together with a client's own sign-in. Set Sign-in to Optional or
      Required; until then this site refuses every draft call.
    </.callout>
    """
  end
end
