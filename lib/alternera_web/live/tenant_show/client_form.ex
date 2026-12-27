defmodule AlterneraWeb.TenantShow.ClientForm do
  @moduledoc """
  What the client editors share: the form a client is edited in
  (string keys, as a browser posts them), what a submit of it changes, and
  the reads and writes around a client (its certificates, IP addresses, API
  keys, token subjects and version pins).

  The Workbench's client tab (`AlterneraWeb.Workbench.ClientItem`)
  edits with it, and the Clients tab
  (`AlterneraWeb.TenantShow.ClientsTab`) reads with it. Nothing here holds a
  socket; each function takes the tenant and the signed-in user it acts as.

  The `*_change/1` functions read the form the way the modals always have:
  a key the form does not carry leaves the stored value alone, so a field
  the editor did not show (not licensed) is never cleared by a save, and the
  licence is read again at the save.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.{
    Client,
    ClientApiKey,
    ClientJwtSubject,
    ClientKeys,
    ProxyIpAddress,
    TenantRole,
    TrustedIssuer
  }

  alias Alternera.Partition.UUIDv7
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.{Authenticator, ReverseSite}
  alias Alternera.SSL.ProxyClientCertificate
  alias Alternera.Testing.{TestsRuntime, TestsStorage}
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Live.Shared.CompiledVersions
  alias AlterneraWeb.TenantShow.UsagePlansTab

  # ---- The form --------------------------------------------------------------

  # The rows of the method list: form key, method, label, where it signs in.
  @method_rows [
    {"method_password", :password, "Password", "Forward proxy port"},
    {"method_api_key", :api_key, "API key",
     "Reverse sites and the token endpoint; keys are on the client's row"},
    {"method_jwt", :jwt, "Token from a trusted issuer",
     "Reverse sites, for the client's issuer subjects"},
    {"method_client_cert", :client_cert, "Client certificate",
     "Forward proxy port and reverse sites"},
    {"method_ip", :ip, "IP address",
     "Forward proxy port, and reverse sites that accept Client address. Single " <>
       "addresses, each reserved by one client, under Manage IP addresses"}
  ]

  @doc "The sign-in methods: `{form key, method, label, where it signs in}`."
  @spec method_rows() :: [{String.t(), atom(), String.t(), String.t()}]
  def method_rows, do: @method_rows

  @doc "The form of a client not created yet: Password on, everything else off."
  @spec default_form() :: map()
  def default_form do
    %{
      "display_name" => "",
      "method_password" => "true",
      "method_api_key" => "false",
      "method_jwt" => "false",
      "method_ip" => "false",
      "method_client_cert" => "false",
      "auth_match" => "any",
      "test_control_headers" => "false",
      "pipelines_may_act_as" => "false",
      "relay_client_address" => "false",
      "groups" => "",
      "token_scopes" => "",
      "allowed_networks" => "",
      "all_reverse_sites" => "false",
      "reverse_site_ids" => [],
      "usage_plan_id" => "",
      "environment_id" => ""
    }
  end

  @doc "The form of a saved client (`get_client/3`), as the editor opens it."
  @spec form_for(struct()) :: map()
  def form_for(client) do
    %{
      "display_name" => client.display_name,
      "method_password" => to_string(:password in client.auth_methods),
      "method_ip" => to_string(:ip in client.auth_methods),
      "method_api_key" => to_string(:api_key in client.auth_methods),
      "method_jwt" => to_string(:jwt in client.auth_methods),
      "method_client_cert" => to_string(:client_cert in client.auth_methods),
      "auth_match" => Atom.to_string(client.auth_match),
      "test_control_headers" => to_string(client.test_control_headers == true),
      "pipelines_may_act_as" => to_string(client.pipelines_may_act_as == true),
      "relay_client_address" => to_string(client.relay_client_address == true),
      "groups" => Enum.join(client.groups || [], ", "),
      "token_scopes" => Enum.join(client.token_scopes || [], " "),
      "allowed_networks" => Enum.join(client.allowed_networks || [], ", "),
      "all_reverse_sites" => to_string(client.all_reverse_sites == true),
      "reverse_site_ids" => client.reverse_site_ids || [],
      "usage_plan_id" => client.usage_plan_id || "",
      "environment_id" => client.environment_id || ""
    }
  end

  # HTML checkboxes don't submit when unchecked — each checkbox is paired with
  # a hidden "false" input, so every method key is always present as
  # "true"/"false". Filtering on == "true" is robust to missing keys too.
  @doc "The sign-in methods the form has on, in the order of `method_rows/0`."
  @spec parse_auth_methods(map()) :: [atom()]
  def parse_auth_methods(form_params) do
    for {key, method, _label, _where} <- @method_rows, form_params[key] == "true", do: method
  end

  @doc "`\"all\"` is `:all`; anything else is `:any`."
  @spec parse_auth_match(term()) :: :all | :any
  def parse_auth_match("all"), do: :all
  def parse_auth_match(_), do: :any

  # The box has the same hidden "false" partner as the method checkboxes, so
  # unticking it on edit submits "false" and switches the flag off. A submit
  # without the key at all reads as off too: the flag lets a client rewrite
  # the tenant's tests, so nothing but an explicit "true" turns it on.
  @doc "Whether the form turns the test-control headers on (only an explicit `\"true\"`)."
  @spec parse_test_control_headers(map()) :: boolean()
  def parse_test_control_headers(form_params), do: form_params["test_control_headers"] == "true"

  @doc """
  What a save changes about the client, beside its display name, methods and
  matching: every `*_change` below merged. `can_grant_pipelines?` is whether
  the signed-in user may change the pipelines grant (`can_grant_pipelines?/2`),
  `usage_plans` the plans the editor offered. The Environment select's
  change is `EnvironmentTag.change/1`.
  """
  @spec changes(map(), boolean(), list()) :: map()
  def changes(form_params, can_grant_pipelines?, usage_plans) do
    form_params
    |> relay_client_address_change()
    |> Map.merge(pipelines_grant_change(form_params, can_grant_pipelines?))
    |> Map.merge(groups_change(form_params))
    |> Map.merge(token_scopes_change(form_params))
    |> Map.merge(allowed_networks_change(form_params))
    |> Map.merge(reverse_sites_change(form_params))
    |> Map.merge(usage_plan_change(form_params, usage_plans))
    |> Map.merge(EnvironmentTag.change(form_params))
  end

  # What a submit changes about `relay_client_address`, as a map to merge into
  # the action's input. The box has the hidden "false" partner too, so an
  # unticked box submits "false" and switches the flag off. A submit without
  # the key leaves the flag alone: the box is not rendered when licensing does
  # not cover the companion relay, and an edit of another field must not
  # clear a flag the modal never showed. For the same reason "true" only
  # switches the flag on while the relay is covered; a lapsed box that is left
  # ticked keeps the stored value, it cannot be the way to set one.
  @doc false
  @spec relay_client_address_change(map()) :: map()
  def relay_client_address_change(form_params) do
    case form_params["relay_client_address"] do
      "false" ->
        %{relay_client_address: false}

      "true" ->
        if Alternera.Licensing.feature_enabled?(:secure_relay),
          do: %{relay_client_address: true},
          else: %{}

      _ ->
        %{}
    end
  end

  # What a submit changes about `groups`. A submit without the key comes
  # from a form that never showed it and leaves the stored groups alone.
  @doc false
  @spec groups_change(map()) :: map()
  def groups_change(form_params) do
    case form_params["groups"] do
      text when is_binary(text) ->
        %{groups: parse_groups(text)}

      _ ->
        %{}
    end
  end

  # What a submit changes about `token_scopes`, as `groups_change/1`.
  # Space- or comma-separated, the first of each kept; the resource refuses a
  # scope in another form.
  @doc false
  @spec token_scopes_change(map()) :: map()
  def token_scopes_change(form_params) do
    case form_params["token_scopes"] do
      text when is_binary(text) ->
        %{token_scopes: text |> String.split([" ", ","], trim: true) |> Enum.uniq()}

      _ ->
        %{}
    end
  end

  # What a submit changes about `allowed_networks`, as `groups_change/1`.
  # Space-, comma- or newline-separated; the resource checks each entry and
  # stores it in canonical form.
  @doc false
  @spec allowed_networks_change(map()) :: map()
  def allowed_networks_change(form_params) do
    case form_params["allowed_networks"] do
      text when is_binary(text) ->
        %{allowed_networks: String.split(text, [" ", ",", "\n", "\r"], trim: true)}

      _ ->
        %{}
    end
  end

  # What a submit changes about where the client's API keys sign in. Like
  # Groups, a submit without the keys leaves the stored values alone. The site list carries a hidden ""
  # partner so that unticking every site still submits an (empty) list, and
  # it stays in the form (hidden) while "All reverse sites" is ticked, so
  # ticking that box does not forget the sites picked before.
  @doc false
  @spec reverse_sites_change(map()) :: map()
  def reverse_sites_change(form_params) do
    all_change =
      case form_params["all_reverse_sites"] do
        "true" -> %{all_reverse_sites: true}
        "false" -> %{all_reverse_sites: false}
        _ -> %{}
      end

    ids_change =
      case form_params["reverse_site_ids"] do
        ids when is_list(ids) ->
          %{reverse_site_ids: ids |> Enum.reject(&(&1 == "")) |> Enum.uniq()}

        _ ->
          %{}
      end

    Map.merge(all_change, ids_change)
  end

  # What a submit changes about the client's usage plan, as `groups_change/1`:
  # a submit without the key leaves the stored plan alone. "" (No plan) clears it; a plan the
  # modal did not list (deleted since) is none too.
  @doc false
  @spec usage_plan_change(map(), list()) :: map()
  def usage_plan_change(form_params, plans) do
    case form_params["usage_plan_id"] do
      id when is_binary(id) ->
        %{usage_plan_id: UsagePlansTab.known_plan_id(id, plans)}

      _ ->
        %{}
    end
  end

  # What a submit changes about `pipelines_may_act_as`. Only a tenant admin
  # (or a super admin, whom the resource policy lets through as well) is shown
  # the box, and the box carries the hidden "false" partner, so a submit
  # without the key comes from a modal that never offered it and leaves the
  # grant alone. The resource policy refuses anyone else regardless.
  @doc false
  @spec pipelines_grant_change(map(), boolean()) :: map()
  def pipelines_grant_change(form_params, can_grant?) do
    case {can_grant?, form_params["pipelines_may_act_as"]} do
      {true, "true"} -> %{pipelines_may_act_as: true}
      {true, "false"} -> %{pipelines_may_act_as: false}
      _ -> %{}
    end
  end

  # "Ops, billing , ops,, " -> ["ops", "billing"]: split on commas, trim,
  # lower-case, drop blanks, keep the first of each name. Nothing else is
  # rewritten: a name in another form reaches the resource, whose constraint
  # refuses it with an error shown in the modal.
  @doc false
  @spec parse_groups(String.t()) :: [String.t()]
  def parse_groups(text) do
    text
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc "The reverse site ids the form has ticked."
  @spec selected_reverse_site_ids(map()) :: [String.t()]
  def selected_reverse_site_ids(form) do
    case form["reverse_site_ids"] do
      ids when is_list(ids) -> ids
      id when is_binary(id) -> [id]
      _ -> []
    end
  end

  @doc "The certificate ids the form has ticked."
  @spec selected_cert_ids(map()) :: [String.t()]
  def selected_cert_ids(form_params) do
    case form_params["cert_ids"] do
      ids when is_list(ids) -> Enum.reject(ids, &(&1 == ""))
      "" -> []
      id when is_binary(id) -> [id]
      _ -> []
    end
  end

  # The certificate picker is drawn only while Client certificate is ticked,
  # and posts an empty `cert_ids` entry whenever it is. A change sent while it
  # was not drawn (ticking the method itself) has no `cert_ids`: the ticks
  # the form had stand, so a certificate already bound to the client is not
  # shown unticked and released on save.
  @doc false
  @spec keep_cert_ids(map(), map() | nil) :: map()
  def keep_cert_ids(form_params, _previous) when is_map_key(form_params, "cert_ids"),
    do: form_params

  def keep_cert_ids(form_params, previous),
    do: Map.put(form_params, "cert_ids", Map.get(previous || %{}, "cert_ids", []))

  # ---- Who may do what -------------------------------------------------------

  # The same rule as the Client policy (a tenant admin of this tenant, or
  # a super admin while licensing covers the bypass). Read each time an
  # editor opens, so a role changed mid-session takes the box away before
  # the policy would refuse the save.
  @doc "Whether `user` may change a client's `pipelines_may_act_as` in `tenant_id`."
  @spec can_grant_pipelines?(term(), String.t()) :: boolean()
  def can_grant_pipelines?(user, tenant_id),
    do: SuperAdminCheck.user?(user) or TenantRole.tenant_admin?(user, tenant_id)

  # Creating a ProxyIpAddress claims the address for the whole installation,
  # and who may do that is the resource's create policy, so the policy is
  # asked rather than restated here: the licensed super admin always, a
  # tenant admin only while the installation has a single tenant. This
  # decides what is offered; the insert is still what is authorized.
  @doc "Whether the editor offers the Add IP inputs for `client_id`."
  @spec can_claim_ip?(term(), String.t(), String.t()) :: boolean()
  def can_claim_ip?(user, tenant_id, client_id) do
    case ProxyIpAddress.can_create(
           user,
           %{client_id: client_id, tenant_id: tenant_id},
           tenant: tenant_id
         ) do
      {:ok, false} ->
        false

      # `true`, or `:maybe` for a check only the insert can settle: offer the
      # inputs and let the insert answer.
      {:ok, _} ->
        true

      {:error, error} ->
        Logger.error(
          "[ClientForm] could not check whether user #{inspect(user.id)} may add an IP " <>
            "address in tenant #{inspect(tenant_id)}: #{inspect(error)}"
        )

        false
    end
  end

  @doc "Shown where the Add IP inputs would be, and as the answer to a refused add."
  @spec ip_claim_refused_message() :: String.t()
  def ip_claim_refused_message,
    do: "Only a super admin can add an IP address on an installation with more than one tenant."

  # The relay channel needs the `:secure_relay` licence feature, so the box is
  # offered only while that is on. The one exception follows the version
  # pins: a client that already HOLDS the flag keeps the box in its editor, so
  # a flag set while licensed can still be seen and switched off. A client not
  # created yet is `nil`.
  @doc "Whether the editor offers the Relay client address box."
  @spec relay_client_address_offered?(boolean(), map() | nil) :: boolean()
  def relay_client_address_offered?(true, _client), do: true

  def relay_client_address_offered?(false, client),
    do: is_map(client) and Map.get(client, :relay_client_address) == true

  # ---- Reads -----------------------------------------------------------------

  @doc """
  The client `client_id`, with every field an edit writes:
  `{:ok, user}`, `{:error, :not_found}` or `{:error, error}`.
  """
  @spec get_client(String.t(), String.t(), term()) :: {:ok, struct()} | {:error, term()}
  def get_client(client_id, tenant_id, current_user) do
    query =
      Client
      |> Ash.Query.filter(id == ^client_id)
      # :password_hash is needed by the :update action's "newly adds :password"
      # detection (it compares against the "not_used" sentinel on
      # changeset.data) — without selecting it here the edit flow would never
      # mint a password. It is never rendered.
      |> Ash.Query.select([
        :id,
        :display_name,
        :username,
        :active,
        :auth_methods,
        :auth_match,
        :password_hash,
        :tenant_id,
        # The destroy guard bounds its look for recent traffic by the
        # client's creation (`Client`'s used_recently?); without it Delete
        # raises.
        :inserted_at,
        # Prefills the edit modal's box, and has to be loaded for unticking
        # it to land, for the same reason as the pins below.
        :test_control_headers,
        :relay_client_address,
        :pipelines_may_act_as,
        # Prefills the Groups field, and has to be loaded for an edit of it
        # to land, for the same reason as the pins below.
        :groups,
        :token_scopes,
        :allowed_networks,
        :all_reverse_sites,
        :reverse_site_ids,
        # Prefills the Usage plan select, and has to be loaded for No plan
        # to land, for the same reason as the pins below.
        :usage_plan_id,
        # Prefills the Environment select, and has to be loaded for None to
        # land, for the same reason as the pins below.
        :environment_id,
        # The pins must be loaded for a CLEAR to land: Ash drops a change to
        # nil on an attribute the record was read without, so with these
        # unselected "Tenant Default" reported success and wrote nothing.
        :mock_version,
        :spy_version
      ])

    case Ash.read_one(query, actor: current_user, tenant: tenant_id) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, client} -> {:ok, client}
      error -> error
    end
  end

  @doc "The tenant's reverse sites, `%{id, name}`, by name."
  @spec load_reverse_sites(String.t(), term()) :: [map()]
  def load_reverse_sites(tenant_id, current_user) do
    ReverseSite
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, sites} ->
        Enum.map(sites, &%{id: &1.id, name: &1.name})

      {:error, error} ->
        Logger.error("Failed to load reverse sites for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  @doc "The tenant's usage plans (`UsagePlansTab.load_plans/2`)."
  @spec load_usage_plans(String.t(), term()) :: list()
  def load_usage_plans(tenant_id, current_user),
    do: UsagePlansTab.load_plans(tenant_id, current_user)

  # Binding a certificate goes through the resource's :update action, which is
  # gated on the :secure_ingress licence — offering a picker that could only
  # fail would be worse than not offering one.
  @doc "The certificates the editor offers `client_id` (nil: a new client), none unlicensed."
  @spec offerable_certificates(boolean(), String.t(), term(), String.t() | nil) :: [map()]
  def offerable_certificates(false, _tenant_id, _current_user, _client_id), do: []

  def offerable_certificates(true, tenant_id, current_user, client_id),
    do: assignable_certificates(tenant_id, current_user, client_id)

  # Certificates a client may be given: every UNASSIGNED one, plus the
  # ones already bound to this client (nil when creating). A certificate binds
  # to exactly one client, so offering someone else's would mean silently
  # stealing it.
  defp assignable_certificates(tenant_id, current_user, client_id) do
    ProxyClientCertificate
    |> Ash.Query.new()
    |> assignable_filter(client_id)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, certs} ->
        Enum.map(certs, fn cert ->
          %{
            id: cert.id,
            name: cert.name,
            assigned?: cert.client_id != nil,
            not_after: Map.get(cert, :not_after)
          }
        end)

      {:error, error} ->
        Logger.error("Failed to load assignable client certificates: #{inspect(error)}")
        []
    end
  end

  # Creating a client (no id yet): only unassigned certificates are on offer.
  defp assignable_filter(query, nil), do: Ash.Query.filter(query, is_nil(client_id))

  defp assignable_filter(query, client_id),
    do: Ash.Query.filter(query, is_nil(client_id) or client_id == ^client_id)

  @doc """
  Binds the selected certificates to the client and releases the ones that
  were offered but left unchecked. Only certificates that were ON the form
  are touched, so a concurrent assignment elsewhere is never silently undone.
  """
  @spec apply_certificate_selection(list(), [String.t()], String.t(), String.t(), term()) :: :ok
  def apply_certificate_selection(offered, selected_ids, client_id, tenant_id, current_user) do
    Enum.each(offered, fn cert ->
      desired = if cert.id in selected_ids, do: client_id, else: nil
      currently = if cert.assigned?, do: client_id, else: nil

      if desired != currently do
        bind_certificate(cert, desired, tenant_id, current_user)
      end
    end)
  end

  defp bind_certificate(cert, client_id, tenant_id, current_user) do
    with {:ok, record} <-
           Ash.get(ProxyClientCertificate, cert.id, actor: current_user, tenant: tenant_id),
         {:ok, _updated} <-
           ProxyClientCertificate.update(record, %{client_id: client_id},
             actor: current_user,
             tenant: tenant_id
           ) do
      :ok
    else
      {:error, error} ->
        Logger.error(
          "Failed to bind client certificate #{cert.id} to client " <>
            "#{inspect(client_id)}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc "How many access certificates are bound to `client_id`."
  @spec count_client_certificates(String.t(), String.t(), term()) :: non_neg_integer()
  def count_client_certificates(client_id, tenant_id, current_user) do
    ProxyClientCertificate
    |> Ash.Query.new()
    |> Ash.Query.do_filter(client_id: client_id)
    |> Ash.count(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.error(
          "Failed to count client certificates for client #{client_id}: #{inspect(error)}"
        )

        0
    end
  end

  @doc "The client's IP addresses, with their last day's request counts."
  @spec load_ip_addresses(String.t(), String.t(), term()) :: list()
  def load_ip_addresses(client_id, tenant_id, current_user) do
    query =
      ProxyIpAddress
      |> Ash.Query.filter(client_id == ^client_id)
      |> Ash.Query.select([:id, :ip_address, :description, :active, :tenant_id])
      |> Ash.Query.load([:total_requests, :last_used_at])

    case Ash.read(query, actor: current_user, tenant: tenant_id) do
      {:ok, addresses} ->
        addresses

      {:error, error} ->
        Logger.error("Failed to load the IP addresses of client #{client_id}: #{inspect(error)}")

        []
    end
  end

  @doc "The client's API keys, newest first."
  @spec load_api_keys(String.t(), String.t(), term()) :: list()
  def load_api_keys(client_id, tenant_id, current_user) do
    ClientApiKey
    |> Ash.Query.filter(client_id == ^client_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, keys} ->
        keys

      {:error, error} ->
        Logger.error("Failed to load the API keys of client #{client_id}: #{inspect(error)}")

        []
    end
  end

  @doc """
  What happened with the client's API keys, newest first, at most 20 entries
  (`Accounts.ClientKeys.log/4`); empty when it cannot be read (logged there).
  """
  @spec load_key_log(String.t(), String.t(), term()) :: [map()]
  def load_key_log(client_id, tenant_id, current_user) do
    case ClientKeys.log(tenant_id, client_id, current_user, 20) do
      {:ok, log} -> log
      {:error, _logged} -> []
    end
  end

  @doc "The client's token subjects, oldest first, with their issuers."
  @spec load_jwt_subjects(String.t(), String.t(), term()) :: list()
  def load_jwt_subjects(client_id, tenant_id, current_user) do
    ClientJwtSubject
    |> Ash.Query.filter(client_id == ^client_id)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.load(:trusted_issuer)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, subjects} ->
        subjects

      {:error, error} ->
        Logger.error(
          "Failed to load the token subjects of client #{client_id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc "The tenant's trusted issuers, by name."
  @spec load_trusted_issuers(String.t(), term()) :: list()
  def load_trusted_issuers(tenant_id, current_user) do
    TrustedIssuer
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
    |> case do
      {:ok, issuers} ->
        issuers

      {:error, error} ->
        Logger.error(
          "Failed to load the trusted issuers of tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  # ---- Credentials -----------------------------------------------------------

  @doc """
  Adds `ip_address` to the client: `:ok` or `{:error, message}` to show. A
  refusal by the create policy says who may add one; it carries no field,
  and the address may be perfectly valid.
  """
  @spec add_ip_address(String.t(), String.t(), term(), String.t(), String.t() | nil) ::
          :ok | {:error, String.t()}
  def add_ip_address(client_id, tenant_id, current_user, ip_address, description) do
    description = String.trim(description || "")

    if String.trim(ip_address || "") == "" do
      {:error, "Please enter an IP address"}
    else
      case ProxyIpAddress.create(
             %{
               client_id: client_id,
               tenant_id: tenant_id,
               ip_address: ip_address,
               description: if(description == "", do: nil, else: description),
               active: true
             },
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, _ip_address} -> :ok
        {:error, error} -> {:error, add_ip_error(error, current_user, tenant_id)}
      end
    end
  end

  # What a refused add says. The create policy's refusal carries no field,
  # and the address may be perfectly valid, so it must not read as "in use".
  defp add_ip_error(%Ash.Error.Forbidden{}, current_user, tenant_id) do
    Logger.warning(
      "[ClientForm] add_ip_address refused for user #{inspect(current_user.id)} in " <>
        "tenant #{inspect(tenant_id)}: the client may not claim a source address"
    )

    ip_claim_refused_message()
  end

  defp add_ip_error(%Ash.Error.Invalid{errors: errors}, _current_user, _tenant_id) do
    Logger.error("Failed to add IP address: #{inspect(errors)}")

    case errors do
      [%{message: msg} | _] when is_binary(msg) -> msg
      _ -> ip_in_use_message()
    end
  end

  defp add_ip_error(error, _current_user, _tenant_id) do
    Logger.error("Failed to add IP address: #{inspect(error)}")
    ip_in_use_message()
  end

  defp ip_in_use_message,
    do: "This IP address is already in use or is invalid. Each IP can only be assigned once."

  @doc "Turns the address `ip_id` of `ip_addresses` on or off (only one in that list)."
  @spec toggle_ip_address(String.t(), list(), term()) :: {:ok, term()} | {:error, term()}
  def toggle_ip_address(ip_id, ip_addresses, current_user) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        ProxyIpAddress.update(ip_address, %{active: !ip_address.active},
          actor: current_user,
          tenant: ip_address.tenant_id
        )
    end
  end

  @doc "Deletes the address `ip_id` of `ip_addresses` (only one in that list)."
  @spec delete_ip_address(String.t(), list(), term()) :: {:ok, term()} | {:error, term()}
  def delete_ip_address(ip_id, ip_addresses, current_user) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        case ProxyIpAddress.destroy(ip_address, actor: current_user, tenant: ip_address.tenant_id) do
          :ok -> {:ok, ip_address}
          error -> error
        end
    end
  end

  @doc """
  Creates an API key for the client from `params` (`"name"`, `"expires_on"`):
  `{:ok, %{id, name, key}}` with the plaintext key, shown once, or
  `{:error, message}`.
  """
  @spec create_api_key(String.t(), String.t(), term(), map()) ::
          {:ok, map()} | {:error, String.t()}
  def create_api_key(client_id, tenant_id, current_user, params) do
    name = String.trim(params["name"] || "")

    with {:ok, expires_at} <- parse_expiry(params["expires_on"]),
         {:ok, key} <-
           ClientApiKey.create(
             %{
               client_id: client_id,
               tenant_id: tenant_id,
               name: name,
               expires_at: expires_at
             },
             actor: current_user,
             tenant: tenant_id
           ) do
      {:ok, %{id: key.id, name: key.name, key: key.__metadata__[:plaintext_key]}}
    else
      {:error, message} when is_binary(message) ->
        Logger.warning("[ClientForm] API key for client #{client_id} refused: #{message}")

        {:error, message}

      {:error, error} ->
        Logger.error("Failed to create an API key for client #{client_id}: #{inspect(error)}")

        {:error, format_errors(error)}
    end
  end

  @doc """
  Adds a client ID and secret the client has from another platform, from
  `params` (`"name"`, `"existing_id"`, `"secret"`, `"expires_on"`): `:ok` or
  `{:error, message}`. The secret is never logged.
  """
  @spec add_client_secret(String.t(), String.t(), term(), map()) :: :ok | {:error, String.t()}
  def add_client_secret(client_id, tenant_id, current_user, params) do
    existing_id = String.trim(params["existing_id"] || "")

    with {:ok, expires_at} <- parse_expiry(params["expires_on"]),
         {:ok, _key} <-
           ClientApiKey.add_existing(
             %{
               client_id: client_id,
               tenant_id: tenant_id,
               name: String.trim(params["name"] || ""),
               existing_client_id: existing_id,
               secret: params["secret"],
               expires_at: expires_at
             },
             actor: current_user,
             tenant: tenant_id
           ) do
      :ok
    else
      {:error, message} when is_binary(message) ->
        Logger.warning("[ClientForm] client secret for client #{client_id} refused: #{message}")
        {:error, message}

      {:error, error} ->
        message = format_errors(error)
        Logger.error("Failed to add a client secret for client #{client_id}: #{message}")
        {:error, message}
    end
  end

  # The form takes a date; the key stops signing in at the end of that day
  # (UTC). Blank: no expiry.
  @doc false
  @spec parse_expiry(term()) :: {:ok, DateTime.t() | nil} | {:error, String.t()}
  def parse_expiry(value) when value in [nil, ""], do: {:ok, nil}

  def parse_expiry(value) when is_binary(value) do
    with {:ok, date} <- Date.from_iso8601(value),
         {:ok, expires_at} <- DateTime.new(date, ~T[23:59:59], "Etc/UTC") do
      if Date.compare(date, Date.utc_today()) == :lt,
        do: {:error, "The expiry date has already passed"},
        else: {:ok, expires_at}
    else
      _ -> {:error, "The expiry date is not a valid date"}
    end
  end

  def parse_expiry(_), do: {:error, "The expiry date is not a valid date"}

  @doc "Turns the key `key_id` of `keys` on or off (only one in that list)."
  @spec toggle_api_key(String.t(), list(), String.t(), term()) :: {:ok, term()} | {:error, term()}
  def toggle_api_key(key_id, keys, tenant_id, current_user) do
    case Enum.find(keys, &(&1.id == key_id)) do
      nil ->
        {:error, :not_found}

      key ->
        ClientApiKey.update(key, %{active: !key.active},
          actor: current_user,
          tenant: tenant_id
        )
    end
  end

  @doc "Deletes the key `key_id` of `keys` (only one in that list)."
  @spec delete_api_key(String.t(), list(), String.t(), term()) :: :ok | {:error, term()}
  def delete_api_key(key_id, keys, tenant_id, current_user) do
    case Enum.find(keys, &(&1.id == key_id)) do
      nil -> {:error, :not_found}
      key -> ClientApiKey.destroy(key, actor: current_user, tenant: tenant_id)
    end
  end

  @doc "What tells `key` apart in a list: a key's first characters, or a pair's whole client ID."
  @spec key_hint(map()) :: String.t()
  def key_hint(key),
    do: if(ClientApiKey.existing?(key), do: key.key_hint, else: key.key_hint <> "…")

  @doc "Whether the key has expired."
  @spec api_key_expired?(map()) :: boolean()
  def api_key_expired?(%{expires_at: nil}), do: false

  def api_key_expired?(%{expires_at: expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt

  @doc """
  Adds a token subject for the client from `params` (`"trusted_issuer_id"`,
  `"subject"`), with an issuer of `issuers` only: `:ok` or `{:error, message}`.
  """
  @spec create_jwt_subject(String.t(), String.t(), term(), list(), map()) ::
          :ok | {:error, String.t()}
  def create_jwt_subject(client_id, tenant_id, current_user, issuers, params) do
    subject = String.trim(params["subject"] || "")
    issuer_id = params["trusted_issuer_id"] || ""

    cond do
      not Enum.any?(issuers, &(&1.id == issuer_id)) ->
        Logger.warning(
          "[ClientForm] token subject for client #{client_id} refused: " <>
            "no trusted issuer #{inspect(issuer_id)} in the list"
        )

        {:error, "Pick a trusted issuer"}

      subject == "" ->
        Logger.warning(
          "[ClientForm] token subject for client #{client_id} refused: blank subject"
        )

        {:error, "The subject cannot be blank"}

      true ->
        case ClientJwtSubject.create(
               %{
                 client_id: client_id,
                 trusted_issuer_id: issuer_id,
                 tenant_id: tenant_id,
                 subject: subject
               },
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, _subject} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Failed to add a token subject for client #{client_id}: #{inspect(error)}"
            )

            {:error, format_errors(error)}
        end
    end
  end

  @doc "Removes the subject `subject_id` of `subjects` (only one in that list)."
  @spec delete_jwt_subject(String.t(), list(), String.t(), term()) :: :ok | {:error, term()}
  def delete_jwt_subject(subject_id, subjects, tenant_id, current_user) do
    case Enum.find(subjects, &(&1.id == subject_id)) do
      nil -> {:error, :not_found}
      subject -> ClientJwtSubject.destroy(subject, actor: current_user, tenant: tenant_id)
    end
  end

  # ---- Version pins ----------------------------------------------------------

  @doc """
  The compiled mock and spy versions the tenant has, for the version pins:
  `%{available_versions, active_versions}`, each list capped by the
  tenant's retention.
  """
  @spec version_data(String.t()) :: map()
  def version_data(tenant_id) do
    # By id, not a tenant struct read earlier: the setting can be lowered on
    # the Storage tab, and an old struct would keep offering versions the
    # pruner has since deleted.
    limit = CompiledVersions.limit(tenant_id)

    {available_versions, active_versions} =
      case TestsStorage.get_compilation_status(tenant_id) do
        {:ok, status} ->
          available =
            (status.available_versions_by_type || %{})
            |> Map.new(fn {type, versions} ->
              {type, CompiledVersions.recent(versions, nil, limit)}
            end)

          {available, status.active_versions || %{}}

        _ ->
          {%{}, %{}}
      end

    %{available_versions: available_versions, active_versions: active_versions}
  end

  # Options for one select: the capped list, plus this client's pinned version
  # when it is older than the window. `nil` (tenant default) and `0`
  # (interpreted) have their own static options.
  @doc false
  @spec version_options(list(), term()) :: list()
  def version_options(available, selected) when is_integer(selected) and selected > 0 do
    if selected in available, do: available, else: Enum.sort([selected | available], :desc)
  end

  def version_options(available, _selected), do: available

  @doc "A version select's value: `\"\"` is nil (tenant default), else the number."
  @spec parse_version(String.t()) :: integer() | nil
  def parse_version(""), do: nil
  def parse_version(version_str), do: String.to_integer(version_str)

  @doc "The client attribute a version type pins."
  @spec version_type_to_attr(String.t()) :: atom()
  def version_type_to_attr("mock"), do: :mock_version
  def version_type_to_attr("spy"), do: :spy_version

  @doc """
  Pins (or clears, `nil`) the client's `type` version and refreshes what the
  data plane holds: `:ok`, `{:error, :unlicensed}` (pinning is licensed,
  clearing never is) or `{:error, error}`.
  """
  @spec pin_version(struct(), String.t(), integer() | nil, String.t(), term()) ::
          :ok | {:error, term()}
  def pin_version(client, type, version, tenant_id, current_user) do
    if not is_nil(version) and
         not Alternera.Licensing.feature_enabled?(:compiled_clients) do
      Logger.warning(
        "[ClientForm] pin_version blocked: :compiled_clients feature not licensed " <>
          "(user_id=#{client.id}, type=#{type})"
      )

      {:error, :unlicensed}
    else
      case Client.update(client, %{version_type_to_attr(type) => version},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, _updated} ->
          Authenticator.invalidate_client_cache(client.id)
          eagerly_load_version_module(type, tenant_id, version)
          :ok

        {:error, error} ->
          Logger.error("Failed to update client version: #{inspect(error)}")
          {:error, error}
      end
    end
  end

  # Eagerly load the module if a specific (non-zero) version was selected
  defp eagerly_load_version_module(_type, _tenant_id, version)
       when not is_integer(version) or version <= 0,
       do: :ok

  defp eagerly_load_version_module(type, tenant_id, version) do
    test_type = String.to_existing_atom(type)
    TestsRuntime.load_module(tenant_id, test_type, version)
  end

  # Pins a client still HOLDS after licensing stopped covering per-client versions.
  # The data plane keeps honouring a stored pin, and clearing one is never
  # gated (see the Client policy), so the editor keeps a reduced selector
  # for exactly these: `{type, label, pinned_version}`. Empty while licensed
  # — the full selectors cover it — and for a client without pins.
  @doc false
  @spec lapsed_version_pins(map(), boolean()) :: list()
  def lapsed_version_pins(_user, true), do: []

  def lapsed_version_pins(user, false) do
    for {type, label, attr} <- [
          {"mock", "Mock", :mock_version},
          {"spy", "Spy", :spy_version}
        ],
        version = Map.get(user, attr),
        not is_nil(version) do
      {type, label, version}
    end
  end

  @doc false
  @spec pinned_version_label(integer()) :: String.t()
  def pinned_version_label(0), do: "Interpreted (pinned)"
  def pinned_version_label(version), do: "v#{version} (pinned)"

  # ---- Errors and labels -----------------------------------------------------

  # The code interface returns an `Ash.Error.Invalid` rather than the
  # changeset, so both shapes are read. A message keeps its `%{var}`
  # placeholders until it is formatted; they are filled in here.
  @doc "An Ash error as the line an editor shows."
  @spec format_errors(term()) :: String.t()
  def format_errors(%{errors: errors}) when is_list(errors) and errors != [],
    do: Enum.map_join(errors, ", ", &format_error/1)

  def format_errors(_), do: "Unknown error"

  # A group name the resource's pattern refuses: name the offending entry
  # instead of printing the regex.
  defp format_error(%{field: :groups, value: value, vars: vars} = error)
       when is_list(value) and is_list(vars) do
    with index when is_integer(index) <- Keyword.get(vars, :index),
         name when is_binary(name) <- Enum.at(value, index) do
      "groups: \"#{name}\" is not a valid group name (lower-case letters, digits, " <>
        "'.', '_' and '-', starting with a letter or digit, up to 64 characters)"
    else
      _ -> format_error(Map.delete(error, :value))
    end
  end

  defp format_error(%{field: field, message: message} = error)
       when not is_nil(field) and is_binary(message),
       do: "#{field}: #{interpolate_error_vars(message, Map.get(error, :vars))}"

  defp format_error(%{message: message} = error) when is_binary(message),
    do: interpolate_error_vars(message, Map.get(error, :vars))

  defp format_error(_), do: "Unknown error"

  defp interpolate_error_vars(message, vars) when is_list(vars) do
    Enum.reduce(vars, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp interpolate_error_vars(message, _vars), do: message

  @doc "A sign-in method's short name, for a chip."
  @spec format_auth_method(atom()) :: String.t()
  def format_auth_method(:password), do: "Password"
  def format_auth_method(:api_key), do: "API key"
  def format_auth_method(:jwt), do: "Issuer token"
  def format_auth_method(:ip), do: "IP"
  def format_auth_method(:client_cert), do: "Cert"
  def format_auth_method(other), do: to_string(other)

  @doc "A date and time as the editors show one, or \"never\"."
  @spec format_datetime(term()) :: String.t()
  def format_datetime(nil), do: "never"
  def format_datetime(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")
  def format_datetime(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  @request_stats_sql """
  SELECT COUNT(*), MAX(requested_at)
  FROM http_exchanges
  WHERE tenant_id = $1 AND client_id = $2 AND id >= $3::uuid
    AND simulation_run_id IS NULL
  """

  @doc """
  The client's requests over the last 24 hours and when it was last seen:
  `%{total_requests, last_used_at}`. The tab's list reads all clients at once
  the same way (`ClientsTab`); the id bound prunes the partitions, as
  UUIDv7 ids encode their time.
  """
  @spec request_stats(String.t(), String.t()) :: map()
  def request_stats(tenant_id, client_id) do
    cutoff_id = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -24, :hour))

    with {:ok, tenant} <- Ecto.UUID.dump(to_string(tenant_id)),
         {:ok, user} <- Ecto.UUID.dump(to_string(client_id)),
         {:ok, cutoff} <- Ecto.UUID.dump(to_string(cutoff_id)),
         {:ok, %{rows: [[count, last_used_at]]}} <-
           Alternera.Repo.query(@request_stats_sql, [tenant, user, cutoff]) do
      %{total_requests: count, last_used_at: last_used_at}
    else
      error ->
        Logger.error("Failed to read the request stats of client #{client_id}: #{inspect(error)}")

        %{total_requests: 0, last_used_at: nil}
    end
  end

  # ---- The list -----------------------------------------------------------

  @doc """
  The PubSub topic a change to the tenant's clients is broadcast on,
  so a page that lists them reloads when an editor in another LiveView
  (the Workbench's) saves.
  """
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "clients:" <> tenant_id

  @doc "Tells the pages listing `tenant_id`'s clients that one changed."
  @spec broadcast_changed(String.t()) :: :ok
  def broadcast_changed(tenant_id) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           topic(tenant_id),
           {:clients_changed, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "[ClientForm] Could not broadcast a client change in tenant " <>
            "#{tenant_id}: #{inspect(error)}"
        )

        :ok
    end
  end
end
