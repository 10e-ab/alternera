defmodule AlterneraProxy.Mcp.AdminTools do
  @moduledoc """
  MCP tools for proxy user management, tenant membership, and variables.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Accounts.ProxyUserJwtSubject
  alias AlterneraProxy.Accounts.TrustedIssuer
  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.Pipelines.Conventions
  alias AlterneraProxy.Pipelines.Runtime, as: PipelinesRuntime
  alias AlterneraProxy.Proxy.CallerAssertion
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache
  alias AlterneraProxy.Testing.TestsRuntime
  alias AlterneraProxy.Testing.Variable
  require Ash.Query
  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Mcp.ErrorLog

  # What a trusted issuer trusts: written by create_trusted_issuer and
  # update_trusted_issuer, and licence-gated (`TrustedIssuer`).
  @issuer_fields [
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
    :unmapped_usage_plan_id
  ]

  @auth_profile_grant_types [
    :oauth2_client_credentials,
    :oauth2_password,
    :oauth2_refresh_token,
    :static_token
  ]

  @auth_profile_masks [
    :display_client_secret,
    :display_password,
    :display_refresh_token,
    :display_static_token
  ]

  # clear_version_pins argument atom -> ProxyUser attribute
  @version_pin_fields %{
    mock: :mock_version,
    spy: :spy_version,
    pipeline: :compiled_pipelines_version
  }

  actions do
    # --- User Lookup ---

    action :search_users, :map do
      description """
      Search for users by email or name. Requires super_admin role.

      Useful for finding user IDs when adding tenant members.
      Returns matching users with their ID, email, name, and admin status.
      """

      argument :email, :string do
        description "Filter by email (partial match, case-insensitive)"
      end

      argument :name, :string do
        description "Filter by name (partial match, case-insensitive)"
      end

      argument :limit, :integer do
        description "Maximum number of results"
        default 20
        constraints max: 100, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          opts = [actor: actor]

          import Ash.Query

          query =
            User
            |> sort(email: :asc)
            |> limit(input.arguments[:limit] || 20)

          query =
            case input.arguments[:email] do
              nil -> query
              email -> filter query, contains(email, ^email)
            end

          query =
            case input.arguments[:name] do
              nil -> query
              name -> filter query, contains(name, ^name)
            end

          case Ash.read(query, opts) do
            {:ok, users} ->
              {:ok,
               %{
                 users:
                   Enum.map(users, fn u ->
                     %{
                       id: u.id,
                       email: to_string(u.email),
                       name: u.name,
                       is_super_admin: u.is_super_admin,
                       disabled: u.disabled,
                       last_signed_in_at: u.last_signed_in_at,
                       inserted_at: u.inserted_at
                     }
                   end),
                 count: length(users)
               }}

            {:error, error} ->
              ErrorLog.log("search users", error)
              {:error, "Failed to search users: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in search_users: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :create_user, :map do
      description """
      Create a new user account. Requires super_admin role.

      The user receives an email confirmation link when email is enabled
      under Admin → System; with email off no mail is sent.
      Returns the created user's ID, email, and admin status.
      """

      argument :email, :string do
        description "Email address for the new user"
        allow_nil? false
      end

      argument :password, :string do
        description "Initial password (min 8 characters)"
        allow_nil? false
      end

      argument :name, :string do
        description "Display name"
      end

      argument :is_super_admin, :boolean do
        description "Whether user should be a super admin"
        default false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)

          case Ash.create(
                 User,
                 %{
                   email: input.arguments[:email],
                   password: input.arguments[:password],
                   password_confirmation: input.arguments[:password],
                   name: input.arguments[:name]
                 },
                 action: :register_with_password,
                 actor: actor,
                 upsert?: false
               ) do
            {:ok, user} ->
              # Set admin status if requested
              {user, admin_warning} =
                if input.arguments[:is_super_admin] do
                  case Ash.update(user, %{is_super_admin: true},
                         action: :update_admin_status,
                         actor: actor
                       ) do
                    {:ok, updated} ->
                      {updated, nil}

                    {:error, error} ->
                      Logger.error("Failed to set admin status for #{user.id}: #{inspect(error)}")
                      {user, "User created but admin promotion failed: #{inspect(error)}"}
                  end
                else
                  {user, nil}
                end

              result =
                %{
                  id: user.id,
                  email: to_string(user.email),
                  name: user.name,
                  is_super_admin: user.is_super_admin,
                  disabled: user.disabled
                }

              result =
                if admin_warning, do: Map.put(result, :warning, admin_warning), else: result

              {:ok, result}

            {:error, error} ->
              ErrorLog.log("create user", error)
              {:error, "Failed to create user: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_user: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :update_user_admin_status, :map do
      description """
      Update a user's admin status or disable/enable their account. Requires super_admin role.
      """

      argument :user_id, :string do
        description "UUID of the user to update"
        allow_nil? false
      end

      argument :is_super_admin, :boolean do
        description "Set super admin status"
      end

      argument :disabled, :boolean do
        description "Disable or enable the user account"
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)

          case Ash.get(User, input.arguments[:user_id], actor: actor) do
            {:ok, user} when user.id == actor.id ->
              # Same business rule as UserShowLive: self-modification would
              # let a (sole) admin disable their own account — in Free mode a
              # hard lockout, since sign-in and console reset only consider
              # enabled admins.
              Logger.warning(
                "MCP update_user_admin_status refused: actor #{actor.id} targeted their own account"
              )

              {:error, "Cannot modify your own account status"}

            {:ok, user} ->
              attrs =
                %{}
                |> maybe_put(:is_super_admin, input.arguments[:is_super_admin])
                |> maybe_put(:disabled, input.arguments[:disabled])

              case Ash.update(user, attrs, action: :update_admin_status, actor: actor) do
                {:ok, updated} ->
                  {:ok,
                   %{
                     id: updated.id,
                     email: to_string(updated.email),
                     name: updated.name,
                     is_super_admin: updated.is_super_admin,
                     disabled: updated.disabled
                   }}

                {:error, error} ->
                  ErrorLog.log("update user admin status", error)
                  {:error, "Failed to update: #{inspect(error)}"}
              end

            {:error, _} ->
              {:error, "User not found"}
          end
        rescue
          error ->
            Logger.error("Error in update_user_admin_status: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    # --- Proxy Users ---

    action :list_proxy_users, :map do
      description """
      List proxy users for the current tenant.

      Returns proxy users with their display names, auth modes, and activity status.
      """

      argument :active, :boolean do
        description "Filter by active status"
      end

      argument :limit, :integer do
        description "Maximum number of results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            ProxyUser
            |> filter(tenant_id == ^tenant_id)
            |> sort(display_name: :asc)
            |> limit(input.arguments[:limit] || 100)

          query =
            case input.arguments[:active] do
              nil -> query
              active -> filter query, active == ^active
            end

          case Ash.read(query, opts) do
            {:ok, users} ->
              {:ok, %{proxy_users: Enum.map(users, &format_proxy_user/1), count: length(users)}}

            {:error, error} ->
              ErrorLog.log("list proxy users", error)
              {:error, "Failed to list proxy users: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_proxy_users: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_proxy_user, :map do
      description """
      Create a new proxy user for proxy authentication.

      Returns the created user including the generated username and plaintext password
      (password is only available at creation time, and only when the password
      method is selected).
      """

      argument :display_name, :string do
        description "Display name shown in logs"
        allow_nil? false
      end

      argument :auth_methods, {:array, :atom} do
        description """
        How this user proves who it is, at both doors: any subset of
        password (forward proxy port), api_key (its API keys and the
        tenant's tokens minted from one, at reverse sites), jwt (a trusted
        issuer's token for one of its subjects, at reverse sites),
        client_cert (a registered access certificate, at both) and ip (a
        reserved address, at the forward port and at reverse sites that
        accept the client address). Each door checks the methods it can.
        api_key and jwt require the client_auth licence. Where the user may
        call from is allowed_networks, not a method.
        """

        default [:password]
        constraints items: [one_of: [:password, :api_key, :jwt, :client_cert, :ip]]
      end

      argument :auth_match, :atom do
        description "How the selected methods combine at each door: any (OR, default) or all (AND, every method the door can check)"
        default :any
        constraints one_of: [:any, :all]
      end

      argument :active, :boolean do
        description "Whether the user is active"
        default true
      end

      argument :test_control_headers, :boolean do
        description """
        Whether requests authenticated as this user may carry the
        ALTERNERA-PROXY-TEST-CREATE, -UPDATE and -DELETE headers, which
        create, overwrite and delete the tenant's tests. Default false. The
        tenant's own switches for those headers must be on as well.
        """

        default false
      end

      argument :relay_client_address, :boolean do
        description """
        Whether this user may assert the end client's address when it
        connects as a relay (rpsr/1). Without it the address the proxy
        observes is recorded. Default false.
        """

        default false
      end

      argument :pipelines_may_act_as, :boolean do
        description """
        Whether pipelines' Request steps may call the forward side as this
        user. Default false. Only a tenant admin may set it.
        """

        default false
      end

      argument :groups, {:array, :string} do
        description """
        The groups this user belongs to, which pipelines' caller_group
        conditions match: lower-case letters, digits, ., _ and -, starting
        with a letter or digit, at most 64 characters each, at most 32.
        Default none. Requires the client_auth licence.
        """

        default []
      end

      argument :token_scopes, {:array, :string} do
        description """
        The scopes the tenant's token endpoint may grant this user (at most
        32, each 1 to 128 printable characters without space, " or \\). A
        token request naming no scope gets all of them. Default none.
        Requires the client_auth licence.
        """

        default []
      end

      argument :allowed_networks, {:array, :string} do
        description """
        The networks this user may call from: IP addresses or CIDR blocks
        (203.0.113.0/24, 2001:db8::/32), at most 32. Empty (the default):
        anywhere. Set: however the user signs in, a request from another
        address is refused (403 at reverse sites and the token endpoint,
        407 at the forward port). These never sign anyone in. Requires the
        client_auth licence.
        """

        default []
      end

      argument :all_reverse_sites, :boolean do
        description """
        Whether this user's API keys sign in at every reverse site of the
        tenant. Default false. Requires the client_auth licence.
        """

        default false
      end

      argument :reverse_site_ids, {:array, :uuid} do
        description """
        The reverse sites this user's API keys sign in at, when
        all_reverse_sites is false (at most 100). Default none. Requires the
        client_auth licence.
        """

        default []
      end

      argument :usage_plan_id, :uuid do
        description """
        The usage plan (list_usage_plans) this user's requests are counted
        against, at the forward door and at every reverse site. Default none.
        Requires the client_auth licence.
        """
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          attrs = %{
            tenant_id: tenant_id,
            display_name: input.arguments[:display_name],
            auth_methods: input.arguments[:auth_methods] || [:password],
            auth_match: input.arguments[:auth_match] || :any,
            active: input.arguments[:active],
            test_control_headers: input.arguments[:test_control_headers] || false,
            relay_client_address: input.arguments[:relay_client_address] || false,
            pipelines_may_act_as: input.arguments[:pipelines_may_act_as] || false,
            groups: input.arguments[:groups] || [],
            token_scopes: input.arguments[:token_scopes] || [],
            allowed_networks: input.arguments[:allowed_networks] || [],
            all_reverse_sites: input.arguments[:all_reverse_sites] || false,
            reverse_site_ids: input.arguments[:reverse_site_ids] || [],
            usage_plan_id: input.arguments[:usage_plan_id]
          }

          with :ok <- client_auth_gate(nil, attrs),
               {:ok, user} <- Ash.create(ProxyUser, attrs, opts) do
            result = format_proxy_user(user)

            # Include plaintext password if available (only at creation)
            result =
              case user.__metadata__[:plaintext_password] do
                nil -> result
                password -> Map.put(result, :password, password)
              end

            {:ok, result}
          else
            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              ErrorLog.log("create proxy user", error)
              {:error, "Failed to create proxy user: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_proxy_user: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_proxy_user, :map do
      description """
      Update a proxy user's display name, active status, authentication
      methods, groups or the reverse sites its API keys sign in at.

      Also pins the compiled mock/spy/pipeline version served to this proxy
      user via mock_version/spy_version/compiled_pipelines_version (0 = interpreted, N =
      that compiled version). Setting one of these to a non-nil value
      requires the compiled_proxy_users licence; this tool takes no version
      arguments to mean "leave unchanged", so clearing a pin back to the
      tenant default (nil) — always allowed, even unlicensed — is done via
      clear_version_pins instead of passing a version argument as null.
      """

      argument :proxy_user_id, :string do
        description "UUID of the proxy user"
        allow_nil? false
      end

      argument :display_name, :string, description: "Updated display name"
      argument :active, :boolean, description: "Updated active status"

      argument :auth_methods, {:array, :atom} do
        description """
        Updated sign-in methods, as for create_proxy_user: any subset of
        password, api_key, jwt, client_cert and ip (at least one). Adding
        password to a user that never had one mints a new password, returned
        once in the response.
        """

        constraints items: [one_of: [:password, :api_key, :jwt, :client_cert, :ip]],
                    min_length: 1
      end

      argument :auth_match, :atom do
        description "How the selected methods combine: any (OR) or all (AND)"
        constraints one_of: [:any, :all]
      end

      argument :test_control_headers, :boolean do
        description """
        Whether requests authenticated as this user may carry the
        ALTERNERA-PROXY-TEST-CREATE, -UPDATE and -DELETE headers, which
        create, overwrite and delete the tenant's tests (true = allow,
        false = refuse, omitted = leave unchanged). The tenant's own
        switches for those headers must be on as well.
        """
      end

      argument :relay_client_address, :boolean do
        description """
        Whether this user may assert the end client's address when it
        connects as a relay (rpsr/1). Without it the address the proxy
        observes is recorded (true = allow, false = refuse, omitted = leave
        unchanged).
        """
      end

      argument :pipelines_may_act_as, :boolean do
        description """
        Whether pipelines' Request steps may call the forward side as this
        user (true = allow, false = revoke, omitted = leave unchanged).
        Only a tenant admin may change it.
        """
      end

      argument :groups, {:array, :string} do
        description """
        Replaces the user's groups, which pipelines' caller_group
        conditions match (omitted = leave unchanged, [] = none). Same form
        as on create_proxy_user. Setting any requires the client_auth
        licence; clearing them never does.
        """
      end

      argument :token_scopes, {:array, :string} do
        description """
        Replaces the scopes the tenant's token endpoint may grant this user
        (omitted = leave unchanged, [] = none). Same form as on
        create_proxy_user. Setting any requires the client_auth licence;
        clearing them never does.
        """
      end

      argument :allowed_networks, {:array, :string} do
        description """
        Replaces the networks this user may call from (omitted = leave
        unchanged, [] = anywhere). Same form as on create_proxy_user.
        Setting any requires the client_auth licence; clearing them never
        does.
        """
      end

      argument :all_reverse_sites, :boolean do
        description """
        Whether this user's API keys sign in at every reverse site of the
        tenant (omitted = leave unchanged). Turning it on requires the
        client_auth licence; turning it off never does.
        """
      end

      argument :reverse_site_ids, {:array, :uuid} do
        description """
        Replaces the reverse sites this user's API keys sign in at
        (omitted = leave unchanged, [] = none). Setting any requires the
        client_auth licence; clearing them never does.
        """
      end

      argument :usage_plan_id, :uuid do
        description """
        The usage plan this user's requests are counted against (omitted =
        leave unchanged, null = none). Setting one requires the client_auth
        licence; clearing it never does.
        """
      end

      argument :mock_version, :integer do
        description """
        Pin the compiled mock version (0 = interpreted, N = that version,
        omitted = leave unchanged). Requires the compiled_proxy_users
        licence; use clear_version_pins to reset to the tenant default.
        """
      end

      argument :spy_version, :integer do
        description """
        Pin the compiled spy version (0 = interpreted, N = that version,
        omitted = leave unchanged). Requires the compiled_proxy_users
        licence; use clear_version_pins to reset to the tenant default.
        """
      end

      argument :compiled_pipelines_version, :integer do
        description """
        Pin the compiled pipeline version (0 = interpreted, N = that
        version, omitted = leave unchanged). Requires the
        compiled_proxy_users licence; use clear_version_pins to reset to
        the tenant default.
        """
      end

      argument :clear_version_pins, {:array, :atom} do
        description """
        Pins to reset to the tenant default (nil): any subset of mock,
        spy, pipeline. Never gated by the compiled_proxy_users licence — an
        absent argument and an explicit null are indistinguishable to this
        tool, so this is the only way to clear a pin (do not rely on
        passing mock_version/spy_version/compiled_pipelines_version as null).
        """

        constraints items: [one_of: [:mock, :spy, :pipeline]]
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          case Ash.get(ProxyUser, input.arguments[:proxy_user_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Proxy user not found"}

            {:ok, user} ->
              case version_pin_attrs(input.arguments) do
                {:ok, version_attrs} ->
                  attrs =
                    input.arguments
                    |> Map.drop([
                      :proxy_user_id,
                      :mock_version,
                      :spy_version,
                      :compiled_pipelines_version,
                      :clear_version_pins
                    ])
                    |> Map.reject(fn {k, v} -> is_nil(v) and k != :usage_plan_id end)
                    |> Map.merge(version_attrs)

                  updated =
                    with :ok <- client_auth_gate(user, attrs),
                         do: Ash.update(user, attrs, opts)

                  case updated do
                    {:ok, updated} ->
                      # ProxyUser's own :update change already invalidates the
                      # auth cache and the client-cert store for ANY update
                      # (InvalidateProxyUserAuthCache / RefreshProxyClientCertStore)
                      # — only eagerly loading the pinned compiled module (a
                      # performance nicety mirroring ProxyUsersTab's
                      # apply_user_version_update) is specific to version pins.
                      Enum.each(version_attrs, fn {attr, version} ->
                        eagerly_load_version_module(attr, tenant_id, version)
                      end)

                      result = format_proxy_user(updated)

                      # Enabling the password method on a previously
                      # password-less user mints a password — surfaced once,
                      # exactly like create.
                      result =
                        case updated.__metadata__[:plaintext_password] do
                          nil -> result
                          password -> Map.put(result, :password, password)
                        end

                      {:ok, result}

                    {:error, message} when is_binary(message) ->
                      {:error, message}

                    {:error, error} ->
                      ErrorLog.log("update proxy user", error)
                      {:error, "Failed to update proxy user: #{inspect(error)}"}
                  end

                {:error, message} ->
                  {:error, message}
              end

            {:error, error} ->
              ErrorLog.log("get proxy user", error)
              {:error, "Failed to get proxy user: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_proxy_user: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_proxy_user, :map do
      description """
      Delete a proxy user. Fails if the user served traffic in the last 24 hours;
      deactivate it instead, and delete it once a day has passed without traffic.
      """

      argument :proxy_user_id, :string do
        description "UUID of the proxy user"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(ProxyUser, input.arguments[:proxy_user_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Proxy user not found"}

            {:ok, user} ->
              case Ash.destroy(user, opts) do
                :ok ->
                  {:ok, %{deleted: true, proxy_user_id: input.arguments[:proxy_user_id]}}

                {:error, error} ->
                  ErrorLog.log("delete proxy user", error)
                  {:error, "Failed to delete proxy user: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get proxy user", error)
              {:error, "Failed to get proxy user: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_proxy_user: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :regenerate_proxy_user, :map do
      description """
      Regenerate credentials for a proxy user.
      Returns the new plaintext password (only available at this time).
      """

      argument :proxy_user_id, :string do
        description "UUID of the proxy user"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(ProxyUser, input.arguments[:proxy_user_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Proxy user not found"}

            {:ok, user} ->
              case Ash.update(user, %{}, Keyword.put(opts, :action, :regenerate)) do
                {:ok, updated} ->
                  result = format_proxy_user(updated)

                  result =
                    case updated.__metadata__[:plaintext_password] do
                      nil -> result
                      password -> Map.put(result, :password, password)
                    end

                  {:ok, result}

                {:error, error} ->
                  ErrorLog.log("regenerate proxy user", error)
                  {:error, "Failed to regenerate: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get proxy user", error)
              {:error, "Failed to get proxy user: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in regenerate_proxy_user: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    # --- Proxy user API keys ---

    action :list_proxy_user_api_keys, :map do
      description """
      List the API keys of a proxy user: the keys it signs in with at
      reverse sites that ask callers to sign in. A key itself is never
      listed, only its first characters (key_hint).
      """

      argument :proxy_user_id, :uuid do
        description "UUID of the proxy user"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          ProxyUserApiKey
          |> Ash.Query.filter(proxy_user_id == ^input.arguments[:proxy_user_id])
          |> Ash.Query.sort(inserted_at: :asc)
          |> Ash.read(opts)
          |> case do
            {:ok, keys} ->
              {:ok, %{api_keys: Enum.map(keys, &format_api_key/1), count: length(keys)}}

            {:error, error} ->
              ErrorLog.log("list proxy user API keys", error)
              {:error, "Failed to list API keys: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_proxy_user_api_keys: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_proxy_user_api_key, :map do
      description """
      Mint an API key for a proxy user. The key is returned once, in `key`,
      and never again: only its hash is stored. A caller sends it as
      `Authorization: Bearer <key>`, or in the header a reverse site names. Requires the client_auth licence.
      """

      argument :proxy_user_id, :uuid do
        description "UUID of the proxy user"
        allow_nil? false
      end

      argument :name, :string do
        description "What the key is for, shown in lists (1-100 characters)"
        allow_nil? false
      end

      argument :expires_at, :utc_datetime do
        description "When the key stops signing in (ISO 8601); omitted = never"
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          if AlterneraProxy.Licensing.feature_enabled?(:client_auth) do
            attrs = %{
              proxy_user_id: input.arguments[:proxy_user_id],
              tenant_id: tenant_id,
              name: input.arguments[:name],
              expires_at: input.arguments[:expires_at]
            }

            case Ash.create(ProxyUserApiKey, attrs, opts) do
              {:ok, key} ->
                {:ok, Map.put(format_api_key(key), :key, key.__metadata__.plaintext_key)}

              {:error, error} ->
                ErrorLog.log("create proxy user API key", error)
                {:error, "Failed to create API key: #{inspect(error)}"}
            end
          else
            Logger.warning("MCP create_proxy_user_api_key blocked: :client_auth not licensed")
            {:error, "feature_not_licensed: API keys require the client_auth licence"}
          end
        rescue
          error ->
            Logger.error("Error in create_proxy_user_api_key: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_proxy_user_api_key, :map do
      description """
      Rename, turn off or on, or change the expiry of a proxy user's API
      key. A key turned off stops signing in on the next request. Never
      needs a licence, so a key can always be revoked.
      """

      argument :api_key_id, :uuid do
        description "UUID of the API key"
        allow_nil? false
      end

      argument :name, :string, description: "New name (omitted = leave unchanged)"

      argument :active, :boolean,
        description: "false turns the key off, true on (omitted = leave unchanged)"

      argument :expires_at, :utc_datetime,
        description: "New expiry (ISO 8601; omitted = leave unchanged)"

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(ProxyUserApiKey, input.arguments[:api_key_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "API key not found"}

            {:ok, key} ->
              attrs =
                input.arguments
                |> Map.take([:name, :active, :expires_at])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)

              case Ash.update(key, attrs, opts) do
                {:ok, updated} ->
                  {:ok, format_api_key(updated)}

                {:error, error} ->
                  ErrorLog.log("update proxy user API key", error)
                  {:error, "Failed to update API key: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get proxy user API key", error)
              {:error, "Failed to get API key: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_proxy_user_api_key: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_proxy_user_api_key, :map do
      description """
      Delete a proxy user's API key. It stops signing in on the next request.
      Never needs a licence.
      """

      argument :api_key_id, :uuid do
        description "UUID of the API key"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(ProxyUserApiKey, input.arguments[:api_key_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "API key not found"}

            {:ok, key} ->
              case Ash.destroy(key, opts) do
                :ok ->
                  {:ok, %{deleted: true, api_key_id: key.id}}

                {:error, error} ->
                  ErrorLog.log("delete proxy user API key", error)
                  {:error, "Failed to delete API key: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get proxy user API key", error)
              {:error, "Failed to get API key: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_proxy_user_api_key: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    # --- Trusted issuers and JWT subjects ---

    action :list_trusted_issuers, :map do
      description """
      List the tenant's trusted issuers: identity providers whose tokens a
      reverse site may sign callers in with, when it names them in
      trusted_issuer_ids and accepts the jwt method. kind jwt: the proxy
      verifies their JWTs itself; kind introspection: it asks the provider.
      """

      run fn _input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          TrustedIssuer
          |> Ash.Query.sort(name: :asc)
          |> Ash.read(opts)
          |> case do
            {:ok, issuers} ->
              {:ok,
               %{trusted_issuers: Enum.map(issuers, &format_issuer/1), count: length(issuers)}}

            {:error, error} ->
              ErrorLog.log("list trusted issuers", error)
              {:error, "Failed to list trusted issuers: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_trusted_issuers: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_trusted_issuer, :map do
      description """
      Trust an identity provider. A jwt issuer (the default kind): a reverse
      site that names it signs in a caller whose JWT has this iss, is signed
      by a key of the key set at jwks_url and names one of audiences. An
      introspection issuer: the site asks introspection_url (RFC 7662) about
      a JWT with this iss, or about any bearer token that is no JWT, and
      signs the caller in when the answer is active and names one of
      audiences; the proxy authenticates there with the client id and secret
      of introspection_auth_profile_id, and keeps an active answer for
      introspection_cache_s seconds. Requires the client_auth licence.
      """

      argument :name, :string do
        description "What the provider is, shown in lists (1-100 characters)"
        allow_nil? false
      end

      argument :issuer, :string do
        description "The token's iss, exactly as the provider writes it"
        allow_nil? false
      end

      argument :kind, :atom do
        description "How its tokens are checked: jwt (default) or introspection"
        constraints one_of: [:jwt, :introspection]
      end

      argument :jwks_url, :string,
        description:
          "The provider's JSON Web Key Set URL, https:// (http:// only on loopback); required for jwt"

      argument :introspection_url, :string,
        description:
          "The provider's token introspection endpoint, https:// (http:// only on loopback); required for introspection"

      argument :introspection_auth_profile_id, :uuid,
        description:
          "The auth profile (list_auth_profiles) whose client id and secret the proxy sends as Basic to introspection_url; required for introspection"

      argument :introspection_cache_s, :integer,
        description:
          "Seconds an active answer is kept, never past the token's exp: how long a revoked token still works (0-300, default 30, 0 = ask every time)"

      argument :audiences, {:array, :string} do
        description "The aud values a token must name one of (at least one)"
        allow_nil? false
      end

      argument :subject_claim, :string,
        description:
          "The claim naming the caller (default sub; often client_id for a client-credentials token)"

      argument :scope_claim, :string,
        description: "The claim carrying the scopes (default scope; scp is another common name)"

      argument :groups_claim, :string,
        description: "The claim an unmapped caller's groups are read from (omitted = none)"

      argument :accept_unmapped_subjects, :boolean,
        description:
          "Sign in a caller whose subject is mapped to no proxy user, for that request (default false)"

      argument :unmapped_usage_plan_id, :uuid,
        description:
          "The usage plan (list_usage_plans) of the callers it signs in with no proxy user, each counted by its subject (omitted = none)"

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          if AlterneraProxy.Licensing.feature_enabled?(:client_auth) do
            attrs =
              input.arguments
              |> Map.take([:name | @issuer_fields])
              |> Map.reject(fn {_k, v} -> is_nil(v) end)
              |> Map.put(:tenant_id, tenant_id)

            case Ash.create(TrustedIssuer, attrs, opts) do
              {:ok, issuer} ->
                {:ok, format_issuer(issuer)}

              {:error, error} ->
                ErrorLog.log("create trusted issuer", error)
                {:error, "Failed to create trusted issuer: #{ErrorMessage.detailed(error)}"}
            end
          else
            Logger.warning("MCP create_trusted_issuer blocked: :client_auth not licensed")
            {:error, "feature_not_licensed: trusted issuers require the client_auth licence"}
          end
        rescue
          error ->
            Logger.error("Error in create_trusted_issuer: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_trusted_issuer, :map do
      description """
      Change a trusted issuer. Renaming it and turning it off or on never
      need a licence; changing what it trusts needs the client_auth licence.
      A change applies on the next request.
      """

      argument :trusted_issuer_id, :uuid do
        description "UUID of the trusted issuer"
        allow_nil? false
      end

      argument :name, :string, description: "New name (omitted = leave unchanged)"

      argument :active, :boolean,
        description:
          "false: its tokens sign no one in; true: they do again (omitted = leave unchanged)"

      argument :issuer, :string, description: "New iss (omitted = leave unchanged)"

      argument :kind, :atom do
        description "New kind, jwt or introspection (omitted = leave unchanged)"
        constraints one_of: [:jwt, :introspection]
      end

      argument :jwks_url, :string, description: "New key set URL (omitted = leave unchanged)"

      argument :introspection_url, :string,
        description: "New introspection endpoint (omitted = leave unchanged)"

      argument :introspection_auth_profile_id, :uuid,
        description: "New auth profile for the introspection call (omitted = leave unchanged)"

      argument :introspection_cache_s, :integer,
        description: "New cache time in seconds, 0-300 (omitted = leave unchanged)"

      argument :audiences, {:array, :string},
        description: "New audiences, the whole list (omitted = leave unchanged)"

      argument :subject_claim, :string,
        description: "New subject claim (omitted = leave unchanged)"

      argument :scope_claim, :string, description: "New scope claim (omitted = leave unchanged)"

      argument :groups_claim, :string,
        description: "New groups claim; an empty string for none (omitted = leave unchanged)"

      argument :accept_unmapped_subjects, :boolean,
        description: "Whether unmapped subjects sign in (omitted = leave unchanged)"

      argument :unmapped_usage_plan_id, :uuid,
        description:
          "The usage plan of its unmapped callers (omitted = leave unchanged, null = none)"

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(TrustedIssuer, input.arguments[:trusted_issuer_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Trusted issuer not found"}

            {:ok, issuer} ->
              # A groups_claim sent empty (cast to nil) clears it; another
              # nil is an argument left out.
              attrs =
                input.arguments
                |> Map.take([:name, :active | @issuer_fields])
                |> Map.reject(fn {k, v} ->
                  is_nil(v) and k not in [:groups_claim, :unmapped_usage_plan_id]
                end)

              with :ok <- issuer_licence_gate(issuer, attrs) do
                case Ash.update(issuer, attrs, opts) do
                  {:ok, updated} ->
                    {:ok, format_issuer(updated)}

                  {:error, error} ->
                    ErrorLog.log("update trusted issuer", error)
                    {:error, "Failed to update trusted issuer: #{ErrorMessage.detailed(error)}"}
                end
              end

            {:error, error} ->
              ErrorLog.log("get trusted issuer", error)
              {:error, "Failed to get trusted issuer: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_trusted_issuer: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_caller_assertion_keys, :map do
      description """
      Show where upstreams verify the tenant's caller assertions (the
      Alternera-Caller token an Assert caller step adds): the issuer (iss)
      and the key set URL, and the key that signs now (none until the first
      assertion is signed). Never needs a licence.
      """

      run fn _input, context ->
        try do
          {_actor, tenant_id, _opts} = extract_context(context)

          case CallerAssertion.current_key(tenant_id) do
            {:ok, key} ->
              {:ok,
               %{
                 issuer: CallerAssertion.issuer(tenant_id),
                 key_set_url: CallerAssertion.key_set_url(tenant_id),
                 signing_key: format_signing_key(key),
                 retired_key_published_seconds: CallerAssertion.retired_key_ttl_s()
               }}

            {:error, detail} ->
              {:error, "Failed to read the signing key: #{detail}"}
          end
        rescue
          error ->
            Logger.error("Error in get_caller_assertion_keys: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :rotate_caller_signing_key, :map do
      description """
      Retire the tenant's caller-assertion signing key and make a new one.
      The old key stops signing at once on this node and within 30 seconds
      on the others, and stays in the published key set for a day. Never
      needs a licence.
      """

      run fn _input, context ->
        try do
          {_actor, tenant_id, _opts} = extract_context(context)

          case CallerAssertion.rotate(tenant_id) do
            {:ok, key} -> {:ok, %{signing_key: format_signing_key(key)}}
            {:error, detail} -> {:error, "Failed to rotate the signing key: #{detail}"}
          end
        rescue
          error ->
            Logger.error("Error in rotate_caller_signing_key: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_trusted_issuer, :map do
      description """
      Delete a trusted issuer and its subject mappings. Its tokens stop
      signing in on the next request. Never needs a licence.
      """

      argument :trusted_issuer_id, :uuid do
        description "UUID of the trusted issuer"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(TrustedIssuer, input.arguments[:trusted_issuer_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Trusted issuer not found"}

            {:ok, issuer} ->
              case Ash.destroy(issuer, opts) do
                :ok ->
                  {:ok, %{deleted: true, trusted_issuer_id: issuer.id}}

                {:error, error} ->
                  ErrorLog.log("delete trusted issuer", error)
                  {:error, "Failed to delete trusted issuer: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get trusted issuer", error)
              {:error, "Failed to get trusted issuer: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_trusted_issuer: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :list_proxy_user_jwt_subjects, :map do
      description """
      List the token subjects a proxy user signs in as: a JWT of the named
      trusted issuer whose subject claim has this value signs in as the user.
      """

      argument :proxy_user_id, :uuid do
        description "UUID of the proxy user"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          ProxyUserJwtSubject
          |> Ash.Query.filter(proxy_user_id == ^input.arguments[:proxy_user_id])
          |> Ash.Query.sort(inserted_at: :asc)
          |> Ash.read(opts)
          |> case do
            {:ok, subjects} ->
              {:ok, %{subjects: Enum.map(subjects, &format_subject/1), count: length(subjects)}}

            {:error, error} ->
              ErrorLog.log("list proxy user JWT subjects", error)
              {:error, "Failed to list subjects: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_proxy_user_jwt_subjects: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_proxy_user_jwt_subject, :map do
      description """
      Map a token subject to a proxy user: a JWT of the trusted issuer whose
      subject claim is `subject` signs in as the user, with its groups.
      Requires the client_auth licence.
      """

      argument :proxy_user_id, :uuid do
        description "UUID of the proxy user"
        allow_nil? false
      end

      argument :trusted_issuer_id, :uuid do
        description "UUID of the trusted issuer"
        allow_nil? false
      end

      argument :subject, :string do
        description "The value of the issuer's subject claim (1-500 characters)"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          if AlterneraProxy.Licensing.feature_enabled?(:client_auth) do
            attrs =
              input.arguments
              |> Map.take([:proxy_user_id, :trusted_issuer_id, :subject])
              |> Map.put(:tenant_id, tenant_id)

            case Ash.create(ProxyUserJwtSubject, attrs, opts) do
              {:ok, subject} ->
                {:ok, format_subject(subject)}

              {:error, error} ->
                ErrorLog.log("create proxy user JWT subject", error)
                {:error, "Failed to map the subject: #{ErrorMessage.detailed(error)}"}
            end
          else
            Logger.warning("MCP create_proxy_user_jwt_subject blocked: :client_auth not licensed")
            {:error, "feature_not_licensed: subject mappings require the client_auth licence"}
          end
        rescue
          error ->
            Logger.error("Error in create_proxy_user_jwt_subject: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_proxy_user_jwt_subject, :map do
      description """
      Remove a subject mapping; the token stops signing in as the user on
      the next request. Never needs a licence.
      """

      argument :subject_id, :uuid do
        description "UUID of the subject mapping"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(ProxyUserJwtSubject, input.arguments[:subject_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Subject mapping not found"}

            {:ok, subject} ->
              case Ash.destroy(subject, opts) do
                :ok ->
                  {:ok, %{deleted: true, subject_id: subject.id}}

                {:error, error} ->
                  ErrorLog.log("delete proxy user JWT subject", error)
                  {:error, "Failed to delete the subject mapping: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get proxy user JWT subject", error)
              {:error, "Failed to get the subject mapping: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_proxy_user_jwt_subject: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    # --- Tenant Members ---

    action :list_tenant_members, :map do
      description "List members of the current tenant with their roles."

      run fn _input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            UserTenantMembership
            |> filter(tenant_id == ^tenant_id)
            |> load([:user])
            |> sort(joined_at: :asc)

          case Ash.read(query, opts) do
            {:ok, members} ->
              {:ok,
               %{
                 members: Enum.map(members, &format_membership/1),
                 count: length(members)
               }}

            {:error, error} ->
              ErrorLog.log("list members", error)
              {:error, "Failed to list members: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_tenant_members: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :add_tenant_member, :map do
      description """
      Add a user to the current tenant with a specific role.

      Roles: tenant_admin, test_admin, log_viewer.
      """

      argument :user_id, :string do
        description "UUID of the user to add"
        allow_nil? false
      end

      argument :role, :atom do
        description "Role: tenant_admin, test_admin, or log_viewer"
        allow_nil? false
        constraints one_of: [:tenant_admin, :test_admin, :log_viewer]
      end

      argument :view_unmasked, :boolean do
        description """
        Whether this membership may see recorded data unmasked below \
        tenant_admin. Requires the masking_access feature; defaults to false.
        """
      end

      run fn input, context ->
        try do
          ensure_multi_tenant_enabled!()
          ensure_masking_access_enabled!(input.arguments[:view_unmasked])
          {_actor, tenant_id, opts} = extract_context(context)

          attrs =
            %{
              user_id: input.arguments[:user_id],
              tenant_id: tenant_id,
              role: input.arguments[:role],
              view_unmasked: input.arguments[:view_unmasked]
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(UserTenantMembership, attrs, opts) do
            {:ok, membership} ->
              {:ok, format_membership(membership)}

            {:error, error} ->
              ErrorLog.log("add member", error)
              {:error, "Failed to add member: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in add_tenant_member: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_member_role, :map do
      description "Update a tenant member's role or disabled status."

      argument :membership_id, :string do
        description "UUID of the membership to update"
        allow_nil? false
      end

      argument :role, :atom do
        description "New role"
        constraints one_of: [:tenant_admin, :test_admin, :log_viewer]
      end

      argument :disabled, :boolean do
        description "Whether the membership is disabled"
      end

      argument :view_unmasked, :boolean do
        description """
        Whether this membership may see recorded data unmasked below \
        tenant_admin. Requires the masking_access feature; clearing it is \
        always allowed.
        """
      end

      run fn input, context ->
        try do
          ensure_multi_tenant_enabled!()
          ensure_masking_access_enabled!(input.arguments[:view_unmasked])
          {_actor, tenant_id, opts} = extract_context(context)

          case Ash.get(UserTenantMembership, input.arguments[:membership_id], get_opts(opts)) do
            {:ok, membership} when not is_nil(membership) ->
              # Verify membership belongs to current tenant
              if membership.tenant_id != tenant_id do
                {:error, "Membership not found"}
              else
                attrs =
                  input.arguments
                  |> Map.drop([:membership_id])
                  |> Map.reject(fn {_k, v} -> is_nil(v) end)

                case Ash.update(membership, attrs, opts) do
                  {:ok, updated} ->
                    {:ok, format_membership(updated)}

                  {:error, error} ->
                    ErrorLog.log("update member", error)
                    {:error, "Failed to update member"}
                end
              end

            _ ->
              {:error, "Membership not found"}
          end
        rescue
          error ->
            Logger.error("Error in update_member_role: #{Exception.message(error)}")
            {:error, "Error processing request"}
        end
      end
    end

    action :remove_tenant_member, :map do
      description "Remove a member from the current tenant."

      argument :membership_id, :string do
        description "UUID of the membership to remove"
        allow_nil? false
      end

      run fn input, context ->
        try do
          # Deliberately NOT license-gated: removing a member moves back toward
          # the free-tier single-user shape, and must stay possible after a
          # license lapse (adding/updating members stays gated).
          {_actor, tenant_id, opts} = extract_context(context)

          case Ash.get(UserTenantMembership, input.arguments[:membership_id], get_opts(opts)) do
            {:ok, membership} when not is_nil(membership) ->
              # Verify membership belongs to current tenant
              if membership.tenant_id != tenant_id do
                {:error, "Membership not found"}
              else
                case Ash.destroy(membership, opts) do
                  :ok ->
                    {:ok, %{deleted: true, membership_id: input.arguments[:membership_id]}}

                  {:error, error} ->
                    ErrorLog.log("remove member", error)
                    {:error, "Failed to remove member"}
                end
              end

            _ ->
              {:error, "Membership not found"}
          end
        rescue
          error ->
            Logger.error("Error in remove_tenant_member: #{Exception.message(error)}")
            {:error, "Error processing request"}
        end
      end
    end

    # --- Variables ---

    action :list_variables, :map do
      description """
      List variables for the current tenant.

      Secret variable values are masked. Use get_variable for individual access.
      """

      argument :limit, :integer do
        description "Maximum number of results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            Variable
            |> filter(tenant_id == ^tenant_id)
            |> sort(key: :asc)
            |> limit(input.arguments[:limit] || 100)

          case Ash.read(query, opts) do
            {:ok, vars} ->
              {:ok, %{variables: Enum.map(vars, &format_variable/1), count: length(vars)}}

            {:error, error} ->
              ErrorLog.log("list variables", error)
              {:error, "Failed to list variables: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_variables: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_variable, :map do
      description "Get a variable by ID."

      argument :variable_id, :string do
        description "UUID of the variable"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(Variable, input.arguments[:variable_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Variable not found"}

            {:ok, var} ->
              {:ok, format_variable(var)}

            {:error, error} ->
              ErrorLog.log("get variable", error)
              {:error, "Failed to get variable: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_variable: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_variable, :map do
      description """
      Create a variable. Secret variables have their values encrypted at rest.

      Variables are referenced in tests as {{VARIABLE_NAME}}.
      """

      argument :key, :string do
        description "Variable name (used as {{KEY}} in tests)"
        allow_nil? false
      end

      argument :value, :string do
        description "Variable value"
        allow_nil? false
      end

      argument :description, :string, description: "Optional description"
      argument :is_secret, :boolean, description: "Encrypt value at rest (default: false)"

      argument :is_global, :boolean,
        description: "Global variable (default: true unless environment_id is given)"

      argument :environment_id, :string, description: "Environment ID (for non-global)"

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)
          environment_id = input.arguments[:environment_id]

          is_global =
            case input.arguments[:is_global] do
              nil -> is_nil(environment_id)
              flag -> flag
            end

          attrs =
            %{
              tenant_id: tenant_id,
              key: input.arguments[:key],
              value: input.arguments[:value],
              description: input.arguments[:description],
              is_secret: input.arguments[:is_secret],
              is_global: is_global,
              environment_id: environment_id
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(Variable, attrs, opts) do
            {:ok, var} ->
              {:ok,
               var
               |> format_variable()
               |> Conventions.with_warnings(:variable_key, var.key, var.tenant_id)}

            {:error, error} ->
              ErrorLog.log("create variable", error)
              {:error, "Failed to create variable: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_variable: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_variable, :map do
      description "Update a variable's key, value, description, or secret status."

      argument :variable_id, :string do
        description "UUID of the variable"
        allow_nil? false
      end

      argument :key, :string, description: "Updated key"
      argument :value, :string, description: "Updated value"
      argument :description, :string, description: "Updated description"

      argument :is_secret, :boolean,
        description:
          "Updated secret status. Turning it off needs a new value in the same call; the stored secret is never revealed"

      argument :is_global, :boolean, description: "Updated global status"
      argument :environment_id, :string, description: "Updated environment ID"

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(Variable, input.arguments[:variable_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Variable not found"}

            {:ok, var} ->
              attrs =
                input.arguments
                |> Map.drop([:variable_id])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)

              case Ash.update(var, attrs, opts) do
                {:ok, updated} ->
                  {:ok,
                   updated
                   |> format_variable()
                   |> Conventions.with_warnings(
                     :variable_key,
                     Map.get(attrs, :key) && updated.key,
                     updated.tenant_id
                   )}

                {:error, error} ->
                  ErrorLog.log("update variable", error)
                  {:error, "Failed to update variable: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get variable", error)
              {:error, "Failed to get variable: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_variable: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_variable, :map do
      description "Delete a variable."

      argument :variable_id, :string do
        description "UUID of the variable"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(Variable, input.arguments[:variable_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Variable not found"}

            {:ok, var} ->
              case Ash.destroy(var, opts) do
                :ok ->
                  {:ok, %{deleted: true, variable_id: input.arguments[:variable_id]}}

                {:error, error} ->
                  ErrorLog.log("delete variable", error)
                  {:error, "Failed to delete variable: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get variable", error)
              {:error, "Failed to get variable: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_variable: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    # --- Auth Profiles ---

    action :list_auth_profiles, :map do
      description """
      List host-bound authorization profiles for the current tenant.

      Secret values are masked. Use get_auth_profile for token status.
      """

      argument :limit, :integer do
        description "Maximum number of results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            AuthProfile
            |> filter(tenant_id == ^tenant_id)
            |> sort(host_pattern: :asc)
            |> limit(input.arguments[:limit] || 100)
            |> load(@auth_profile_masks)

          case Ash.read(query, opts) do
            {:ok, profiles} ->
              {:ok,
               %{
                 auth_profiles: Enum.map(profiles, &format_auth_profile/1),
                 count: length(profiles)
               }}

            {:error, error} ->
              ErrorLog.log("list auth profiles", error)
              {:error, "Failed to list auth profiles: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_auth_profiles: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :get_auth_profile, :map do
      description "Get an auth profile by ID, including token status."

      argument :auth_profile_id, :string do
        description "UUID of the auth profile"
        allow_nil? false
      end

      argument :environment_id, :string do
        description "Environment ID scope for token status (optional)"
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          get_opts = Keyword.put(get_opts(opts), :load, @auth_profile_masks)

          case Ash.get(AuthProfile, input.arguments[:auth_profile_id], get_opts) do
            {:ok, nil} ->
              {:error, "Auth profile not found"}

            {:ok, profile} ->
              token_status =
                AuthTokenCache.status(tenant_id, profile.id, input.arguments[:environment_id])

              {:ok,
               Map.put(
                 format_auth_profile(profile),
                 :token_status,
                 format_token_status(token_status)
               )}

            {:error, error} ->
              ErrorLog.log("get auth profile", error)
              {:error, "Failed to get auth profile: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_auth_profile: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :create_auth_profile, :map do
      description """
      Create a host-bound authorization profile. Requires tenant_admin role.

      The profile's token is sent only over https, and only to one port: the
      `port` argument, or 443 when it is empty. Set `allow_http` to also send
      it over plain http (to the port, or 80 when it is empty).

      Secret arguments (client_secret, password, refresh_token, static_token)
      are write-only: encrypted at rest and masked in the response.
      """

      argument :name, :string, allow_nil?: false
      argument :host_pattern, :string, allow_nil?: false

      argument :grant_type, :atom do
        allow_nil? false
        constraints one_of: @auth_profile_grant_types
      end

      argument :token_url, :string, description: "OAuth2 token endpoint URL; may contain {{VARS}}"
      argument :client_id, :string, description: "OAuth2 client id; may contain {{VARS}}"
      argument :client_secret, :string, sensitive?: true
      argument :username, :string, description: ":oauth2_password only; may contain {{VARS}}"
      argument :password, :string, sensitive?: true
      argument :refresh_token, :string, sensitive?: true
      argument :static_token, :string, sensitive?: true
      argument :static_token_expires_at, :utc_datetime_usec
      argument :scope, :string, description: "OAuth2 scope; may contain {{VARS}}"

      argument :client_auth_method, :atom do
        description "How client credentials are sent: body or basic_header"
        constraints one_of: [:body, :basic_header]
      end

      argument :header_prefix, :string,
        description: "Prefix written before the token in the Authorization header"

      argument :port, :integer,
        description:
          "Port the profile applies to (1-65535); empty means the scheme's default (443)"

      argument :allow_http, :boolean,
        description:
          "Also send the token over plain http (for a local or test upstream); off by default, so the token only travels over https"

      argument :enabled, :boolean

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          attrs =
            input.arguments
            |> Map.put(:tenant_id, tenant_id)
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(AuthProfile, attrs, opts) do
            {:ok, profile} ->
              {:ok, format_auth_profile(load_auth_profile_masks!(profile, opts))}

            {:error, error} ->
              ErrorLog.log("create auth profile", error)
              {:error, "Failed to create auth profile: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_auth_profile: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :update_auth_profile, :map do
      description "Update an auth profile. Only provided fields are changed."

      argument :auth_profile_id, :string do
        description "UUID of the auth profile"
        allow_nil? false
      end

      argument :name, :string
      argument :host_pattern, :string

      argument :grant_type, :atom do
        constraints one_of: @auth_profile_grant_types
      end

      argument :token_url, :string
      argument :client_id, :string
      argument :client_secret, :string, sensitive?: true
      argument :username, :string
      argument :password, :string, sensitive?: true
      argument :refresh_token, :string, sensitive?: true
      argument :static_token, :string, sensitive?: true
      argument :static_token_expires_at, :utc_datetime_usec
      argument :scope, :string

      argument :client_auth_method, :atom do
        constraints one_of: [:body, :basic_header]
      end

      argument :header_prefix, :string

      argument :port, :integer,
        description:
          "Port the profile applies to (1-65535); empty means the scheme's default (443)"

      argument :allow_http, :boolean,
        description:
          "Also send the token over plain http (for a local or test upstream); off by default, so the token only travels over https"

      argument :enabled, :boolean

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(AuthProfile, input.arguments[:auth_profile_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Auth profile not found"}

            {:ok, profile} ->
              attrs =
                input.arguments
                |> Map.drop([:auth_profile_id])
                |> Map.reject(fn {_k, v} -> is_nil(v) end)

              case Ash.update(profile, attrs, opts) do
                {:ok, updated} ->
                  {:ok, format_auth_profile(load_auth_profile_masks!(updated, opts))}

                {:error, error} ->
                  ErrorLog.log("update auth profile", error)
                  {:error, "Failed to update auth profile: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get auth profile", error)
              {:error, "Failed to get auth profile: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_auth_profile: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_auth_profile, :map do
      description "Delete an auth profile."

      argument :auth_profile_id, :string do
        description "UUID of the auth profile"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(AuthProfile, input.arguments[:auth_profile_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Auth profile not found"}

            {:ok, profile} ->
              case Ash.destroy(profile, opts) do
                :ok ->
                  {:ok, %{deleted: true, auth_profile_id: input.arguments[:auth_profile_id]}}

                {:error, error} ->
                  ErrorLog.log("delete auth profile", error)
                  {:error, "Failed to delete auth profile: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get auth profile", error)
              {:error, "Failed to get auth profile: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_auth_profile: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :set_auth_profile_token, :map do
      description """
      Paste a new static token for a profile, replacing the managed current
      token. Only valid for grant_type: static_token.
      """

      argument :auth_profile_id, :string do
        description "UUID of the auth profile"
        allow_nil? false
      end

      argument :static_token, :string do
        description "New static token value"
        allow_nil? false
        sensitive? true
      end

      argument :static_token_expires_at, :utc_datetime_usec,
        description: "Optional manual expiry (ISO8601)"

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(AuthProfile, input.arguments[:auth_profile_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Auth profile not found"}

            {:ok, %{grant_type: :static_token} = profile} ->
              attrs =
                %{
                  static_token: input.arguments[:static_token],
                  static_token_expires_at: input.arguments[:static_token_expires_at]
                }
                |> Map.reject(fn {_k, v} -> is_nil(v) end)

              case Ash.update(profile, attrs, Keyword.put(opts, :action, :set_static_token)) do
                {:ok, updated} ->
                  {:ok, format_auth_profile(load_auth_profile_masks!(updated, opts))}

                {:error, error} ->
                  ErrorLog.log("set auth profile token", error)
                  {:error, "Failed to set auth profile token: #{inspect(error)}"}
              end

            {:ok, _profile} ->
              {:error, "set_auth_profile_token is only valid for grant_type: static_token"}

            {:error, error} ->
              ErrorLog.log("get auth profile", error)
              {:error, "Failed to get auth profile: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in set_auth_profile_token: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end

    action :fetch_auth_profile_token, :map do
      description """
      Force a token fetch for a profile now (e.g. verification). Never
      returns the token value itself.
      """

      argument :auth_profile_id, :string do
        description "UUID of the auth profile"
        allow_nil? false
      end

      argument :environment_id, :string, description: "Environment ID scope (optional)"

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          case Ash.get(AuthProfile, input.arguments[:auth_profile_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Auth profile not found"}

            {:ok, profile} ->
              environment_id = input.arguments[:environment_id]

              case AuthTokenCache.fetch_now(tenant_id, profile, environment_id) do
                {:ok, token} ->
                  status = AuthTokenCache.status(tenant_id, profile.id, environment_id)

                  {:ok,
                   %{
                     ok: true,
                     expires_at: status.expires_at,
                     cooldown: Map.get(token, :suppressed, false)
                   }}

                {:error, %{detail: detail}} ->
                  {:ok, %{ok: false, error: detail}}
              end

            {:error, error} ->
              ErrorLog.log("get auth profile", error)
              {:error, "Failed to get auth profile: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in fetch_auth_profile_token: #{Exception.message(error)}")
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Read: any authenticated role
    policy action([
             :list_proxy_users,
             :list_tenant_members
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Variables read: requires :variables feature to be enabled
    policy action([:list_variables, :get_variable]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :variables}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # User management: super_admin only
    policy action([:search_users, :create_user, :update_user_admin_status]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:super_admin]}
    end

    # Proxy user management: tenant_admin
    policy action([
             :create_proxy_user,
             :update_proxy_user,
             :delete_proxy_user,
             :regenerate_proxy_user
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # API keys: the roles ProxyUserApiKey's own policy allows.
    policy action([
             :list_proxy_user_api_keys,
             :create_proxy_user_api_key,
             :update_proxy_user_api_key,
             :delete_proxy_user_api_key
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end

    # Trusted issuers, JWT subjects and the caller-assertion key: tenant_admin,
    # as their own policies.
    policy action([
             :list_trusted_issuers,
             :create_trusted_issuer,
             :update_trusted_issuer,
             :delete_trusted_issuer,
             :list_proxy_user_jwt_subjects,
             :create_proxy_user_jwt_subject,
             :delete_proxy_user_jwt_subject,
             :get_caller_assertion_keys,
             :rotate_caller_signing_key
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # Membership management: tenant_admin
    policy action([:add_tenant_member, :update_member_role, :remove_tenant_member]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # Variable writes: test_admin or tenant_admin, requires :variables feature.
    policy action([:create_variable, :update_variable]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :variables}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end

    # :delete_variable is deliberately NOT gated by the :variables feature —
    # deleting a variable moves the tenant toward the free-tier default (no
    # stored variables) and must stay possible after a licence lapse (see
    # AlterneraProxy.Testing.Variable's policy block and TenantDeletion's
    # `variables` blocker). The role requirement is unchanged.
    policy action([:delete_variable]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end

    # Auth profile reads: any authenticated role may read. Requires the
    # :auth_profiles feature — these tools run authorize?: false (see
    # extract_context), so the resource data-layer gate does not apply; gate
    # explicitly here.
    policy action([:list_auth_profiles, :get_auth_profile]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :auth_profiles}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Forcing a token fetch spends the profile's credentials at its token
    # endpoint. It needs the role that may run a probe by hand, which spends
    # them the same way; reading a profile's status does not.
    policy action([:fetch_auth_profile_token]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :auth_profiles}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end

    # Auth profile writes: tenant_admin only (holds live upstream credentials,
    # intentionally stricter than Variable). Also requires the :auth_profiles
    # feature.
    policy action([
             :create_auth_profile,
             :update_auth_profile,
             :set_auth_profile_token
           ]) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :auth_profiles}

      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # :delete_auth_profile is deliberately NOT gated by the :auth_profiles
    # feature — deleting a profile moves the tenant toward the free-tier
    # default (no stored auth profiles) and must stay possible after a
    # licence lapse (see AlterneraProxy.Testing.AuthProfile's policy block
    # and TenantDeletion's `auth_profiles` blocker). The tenant_admin role
    # requirement is unchanged.
    policy action([:delete_auth_profile]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Shared context extraction
  # Uses SystemActor for underlying Ash operations since MCP policy already verified access
  defp extract_context(context) do
    actor = Map.get(context, :actor)
    tenant_id = context.tenant

    unless tenant_id do
      raise "Tenant context required"
    end

    opts = [actor: actor, tenant: tenant_id, authorize?: false]
    {actor, tenant_id, opts}
  end

  # Ash.get needs error?: false to return {:ok, nil} instead of {:error, NotFound}.
  # This option is invalid for Ash.read/Ash.destroy, so only use for Ash.get calls.
  defp get_opts(opts), do: Keyword.put(opts, :error?, false)

  # Tenant-membership management is a licensed feature (:multi_tenant). These MCP
  # tools run with authorize?: false (see extract_context), so the
  # UserTenantMembership data-layer policy does NOT apply here — gate explicitly.
  # Only add/update are gated; remove_tenant_member stays open (it moves back
  # toward the free-tier single-user shape).
  # Raised message is surfaced/logged by each action's rescue clause.
  defp ensure_multi_tenant_enabled! do
    unless AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) do
      Logger.warning("Tenant-membership MCP action blocked: :multi_tenant not enabled")
      raise "Managing tenant members requires a license"
    end
  end

  # `view_unmasked` is also enforced by UserTenantMembership's own validation
  # (which runs regardless of authorize?: false, unlike a policy), but that
  # surfaces as a generic "Failed to add/update member" here — check it
  # first for a clear message, the same courtesy `ensure_multi_tenant_enabled!`
  # gives the :multi_tenant gate above.
  defp ensure_masking_access_enabled!(true) do
    unless AlterneraProxy.Licensing.feature_enabled?(:masking_access) do
      Logger.warning("Tenant-membership MCP action blocked: :masking_access not enabled")
      raise "Granting unmasked viewing requires a license for masking_access"
    end
  end

  defp ensure_masking_access_enabled!(_view_unmasked), do: :ok

  # Builds the {mock_version, spy_version, compiled_pipelines_version} attrs update_proxy_user
  # should apply, from `clear_version_pins` (never gated — resets to nil) and
  # the explicit mock_version/spy_version/compiled_pipelines_version arguments (gated: a
  # non-nil value requires :compiled_proxy_users). Mirrors the free/gated
  # split ProxyUsersTab.handle_event("update_user_version", ...) applies in
  # the LiveView. Returns {:ok, attrs} or {:error, message} on the first
  # unlicensed pin attempt.
  defp version_pin_attrs(arguments) do
    cleared =
      (arguments[:clear_version_pins] || [])
      |> Enum.reduce(%{}, fn pin, acc ->
        case Map.fetch(@version_pin_fields, pin) do
          {:ok, attr} -> Map.put(acc, attr, nil)
          :error -> acc
        end
      end)

    [:mock_version, :spy_version, :compiled_pipelines_version]
    |> Enum.reduce_while({:ok, cleared}, fn attr, {:ok, acc} ->
      case Map.get(arguments, attr) do
        nil ->
          {:cont, {:ok, acc}}

        version ->
          if AlterneraProxy.Licensing.feature_enabled?(:compiled_proxy_users) do
            {:cont, {:ok, Map.put(acc, attr, version)}}
          else
            Logger.warning(
              "MCP update_proxy_user blocked: :compiled_proxy_users not licensed " <>
                "(attempted #{attr}=#{version})"
            )

            {:halt,
             {:error,
              "Pinning a compiled proxy-user version requires a license for compiled_proxy_users"}}
          end
      end
    end)
  end

  # Groups, token scopes, allowed networks, the reverse sites a user's API
  # keys sign in at, and a user with no forward methods (a reverse-only
  # client) are the licensed client auth.
  # These tools run with authorize?: false, so ProxyUser's policy over them
  # does not apply here: gate explicitly. As in the policy, writing a value
  # back to its default, or the value the user already has, stays free.
  @client_auth_attributes [
    :groups,
    :token_scopes,
    :allowed_networks,
    :all_reverse_sites,
    :reverse_site_ids,
    :usage_plan_id
  ]

  defp client_auth_gated(user, attrs) do
    gated = Enum.filter(@client_auth_attributes, &client_auth_change?(user, attrs, &1))

    # The methods only a reverse site checks need the licence to add, as
    # the reverse-site settings do; one the user already has stays.
    had = if user, do: user.auth_methods || [], else: []

    adds_reverse_method? =
      attrs
      |> Map.get(:auth_methods, [])
      |> List.wrap()
      |> Enum.any?(&(&1 in [:api_key, :jwt] and &1 not in had))

    if adds_reverse_method?, do: gated ++ [:auth_methods], else: gated
  end

  defp client_auth_change?(user, attrs, attr) do
    case Map.fetch(attrs, attr) do
      {:ok, value} ->
        (is_nil(user) or Map.get(user, attr) != value) and
          AlterneraProxy.Licensing.sets_non_default?(ProxyUser, attr, value)

      :error ->
        false
    end
  end

  defp client_auth_gate(user, attrs) do
    if AlterneraProxy.Licensing.feature_enabled?(:client_auth) do
      :ok
    else
      case client_auth_gated(user, attrs) do
        [] ->
          :ok

        attrs ->
          Logger.warning(
            "MCP proxy user write blocked: :client_auth not licensed (#{inspect(attrs)})"
          )

          {:error,
           "feature_not_licensed: #{Enum.join(attrs, ", ")} requires the client_auth licence"}
      end
    end
  end

  # Eagerly loads the newly-pinned compiled module, mirroring
  # ProxyUsersTab.eagerly_load_version_module/3 — a performance nicety (the
  # runtime otherwise loads it on-demand from the next matching request), not
  # required for correctness. No-op for a clear (nil) or the interpreted
  # sentinel (0).
  defp eagerly_load_version_module(_attr, _tenant_id, version)
       when not is_integer(version) or version <= 0,
       do: :ok

  defp eagerly_load_version_module(:mock_version, tenant_id, version),
    do: TestsRuntime.load_module(tenant_id, :mock, version)

  defp eagerly_load_version_module(:spy_version, tenant_id, version),
    do: TestsRuntime.load_module(tenant_id, :spy, version)

  defp eagerly_load_version_module(:compiled_pipelines_version, tenant_id, version),
    do: PipelinesRuntime.load_module(tenant_id, version)

  # Formatters

  defp format_proxy_user(user) do
    %{
      id: user.id,
      username: user.username,
      display_name: user.display_name,
      active: user.active,
      auth_methods: Enum.map(user.auth_methods, &to_string/1),
      auth_match: to_string(user.auth_match),
      test_control_headers: user.test_control_headers,
      relay_client_address: user.relay_client_address,
      pipelines_may_act_as: user.pipelines_may_act_as,
      groups: user.groups,
      token_scopes: user.token_scopes,
      allowed_networks: user.allowed_networks,
      all_reverse_sites: user.all_reverse_sites,
      reverse_site_ids: user.reverse_site_ids,
      usage_plan_id: user.usage_plan_id,
      mock_version: user.mock_version,
      spy_version: user.spy_version,
      compiled_pipelines_version: user.compiled_pipelines_version,
      inserted_at: user.inserted_at,
      updated_at: user.updated_at
    }
  end

  # TrustedIssuer's client_auth gate on what it trusts is a policy, and
  # these tools run with authorize?: false, so it is enforced here. Renaming
  # and turning an issuer off or on stay free, as do resending a stored
  # value and moving a field back to its default (clearing its plan), as in
  # the policy.
  defp issuer_licence_gate(issuer, attrs) do
    changed =
      Enum.filter(@issuer_fields, fn field ->
        Map.has_key?(attrs, field) and Map.get(issuer, field) != attrs[field] and
          AlterneraProxy.Licensing.sets_non_default?(TrustedIssuer, field, attrs[field])
      end)

    if changed == [] or AlterneraProxy.Licensing.feature_enabled?(:client_auth) do
      :ok
    else
      Logger.warning(
        "MCP update_trusted_issuer blocked: :client_auth not licensed (#{inspect(changed)})"
      )

      {:error,
       "feature_not_licensed: changing #{Enum.join(changed, ", ")} requires the client_auth licence"}
    end
  end

  defp format_signing_key(nil), do: nil

  defp format_signing_key(key),
    do: %{kid: key.kid, algorithm: key.algorithm, created_at: key.inserted_at}

  defp format_issuer(issuer) do
    Map.take(issuer, [
      :id,
      :name,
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
      :unmapped_usage_plan_id,
      :active,
      :inserted_at,
      :updated_at
    ])
  end

  defp format_subject(subject) do
    Map.take(subject, [:id, :proxy_user_id, :trusted_issuer_id, :subject, :inserted_at])
  end

  defp format_api_key(key) do
    %{
      id: key.id,
      proxy_user_id: key.proxy_user_id,
      name: key.name,
      key_hint: key.key_hint,
      active: key.active,
      expires_at: key.expires_at,
      inserted_at: key.inserted_at,
      updated_at: key.updated_at
    }
  end

  defp format_membership(membership) do
    base = %{
      id: membership.id,
      user_id: membership.user_id,
      tenant_id: membership.tenant_id,
      role: to_string(membership.role),
      disabled: membership.disabled,
      view_unmasked: membership.view_unmasked,
      joined_at: membership.joined_at
    }

    # Add user info if loaded
    case membership.user do
      %{email: email, name: name} ->
        Map.merge(base, %{user_email: email, user_name: name})

      _ ->
        base
    end
  end

  defp format_variable(var) do
    %{
      id: var.id,
      key: var.key,
      value: if(var.is_secret, do: Variable.masked_value(), else: var.value),
      description: var.description,
      is_secret: var.is_secret,
      is_global: var.is_global,
      environment_id: var.environment_id,
      inserted_at: var.inserted_at,
      updated_at: var.updated_at
    }
  end

  defp format_auth_profile(profile) do
    %{
      id: profile.id,
      name: profile.name,
      host_pattern: profile.host_pattern,
      grant_type: to_string(profile.grant_type),
      token_url: profile.token_url,
      client_id: profile.client_id,
      client_secret: profile.display_client_secret,
      username: profile.username,
      password: profile.display_password,
      refresh_token: profile.display_refresh_token,
      static_token: profile.display_static_token,
      static_token_expires_at: profile.static_token_expires_at,
      scope: profile.scope,
      client_auth_method: to_string(profile.client_auth_method),
      header_prefix: profile.header_prefix,
      port: profile.port,
      allow_http: profile.allow_http,
      enabled: profile.enabled
    }
  end

  defp format_token_status(%{
         state: state,
         expires_at: expires_at,
         fetched_at: fetched_at,
         last_result: last_result
       }) do
    %{
      state: to_string(state),
      expires_at: expires_at,
      fetched_at: fetched_at,
      last_result: format_last_result(last_result)
    }
  end

  defp format_last_result(:ok), do: "ok"
  defp format_last_result(nil), do: nil
  defp format_last_result({:error, detail}), do: detail

  # Secret masking calculations aren't loaded by default; ensure they're
  # present before formatting a create/update/set-token result.
  defp load_auth_profile_masks!(profile, opts), do: Ash.load!(profile, @auth_profile_masks, opts)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
