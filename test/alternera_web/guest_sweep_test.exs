defmodule AlterneraWeb.GuestSweepTest do
  @moduledoc """
  A guest (plan 072 phase 9) is a membership with the role `:guest`, and
  every "is a member" question leaves it out (`Preparations.LeaveOutGuests`,
  the filtered `memberships` relationships). This test goes through
  everything a member could reach and expects a guest to be refused, except
  for the short lists below, so that a new resource or page that forgets
  guests fails here:

    * every Ash resource with policies, in every loaded application: its
      read as the guest in their own tenant returns nothing or is
      forbidden (the guest's own user and login records aside);
    * every routed GET (LiveView or controller), with the guest's tenant
      in the path: the guest is refused (sent elsewhere, 401/403/404) or
      gets what an anonymous visitor gets, so a public page gives a guest
      nothing more;
    * the doors that take a guest's session or a key: the JSON:API, MCP,
      the tenant switch;
    * the code: the escape hatch that lets a read see guest memberships,
      and raw SQL on the memberships table, stay where they are reviewed.

  Reads go through every read action without a required argument, not
  only the primary one. Routes are tried with random ids and with the ids
  of real rows (systems, requests, the person, both clients, keys), and
  every route that writes (POST, PUT, PATCH, DELETE) is tried too. The
  guest's session token is tried as a bearer token, and a user who is a
  member of one tenant and a guest of this one is swept as well.

  Not swept: create, update and destroy actions one by one. `Ash.can?`
  answers "yes" for a create whose policy follows a relationship (it is
  decided when the row is written), so it cannot tell; a guest reaches no
  form that writes, and every API door refuses a guest
  (`AlterneraWeb.Router`'s `refuse_guest_actor`). Nor LiveView events on
  member pages: a guest is sent away before any of them mounts.

  The tenant is filled with what a guest might see through a gap: systems
  the guest has a part in, requests naming them and one they asked for,
  messages, people, a member's membership, a client whose keys the guest
  handles (so the guest reads that client's keys) and one they do not.
  """

  use AlterneraWeb.ConnCase, async: true

  # The first sweep to run loads every module of every application to find
  # the resources (about 6 s on a quiet machine; a domain list would miss
  # the resource packages and fixtures). On a busy CI runner, with the
  # other async tests loading code too, that passed the default 60 s.
  @moduletag timeout: 180_000

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest, only: [live: 2]

  require Ash.Expr
  require Ash.Query

  alias Ash.DataLayer.Simple
  alias Ash.Policy.Authorizer
  alias Ash.Resource.Info

  alias Alternera.Accounts.{ClientKeys, EffectiveRole, GuestLogins, User, UserTenantMembership}
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Intake, Types}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.SystemActor

  # What a guest reads of their own, by resource: the field that must be
  # the guest's id on every row read, or `{:handled, field}`: the client
  # whose keys the guest handles.
  @readable %{
    Alternera.Accounts.User => :id,
    Alternera.Accounts.GuestLogin => :user_id,
    # `:with_guests` (the escape hatch, reviewed below): their own
    # membership, which `GuestAuth` reads.
    Alternera.Accounts.UserTenantMembership => :user_id,
    Alternera.Accounts.ClientApiKey => {:handled, :client_id},
    Alternera.Accounts.ClientApiKey.Version => {:handled, :client_id},
    Alternera.Accounts.ClientPart => {:handled, :client_id},
    Alternera.Accounts.ClientPart.Version => {:handled, :client_id}
  }

  # Routes a guest reaches that an anonymous visitor does not, and why.
  @guest_routes %{
    "/guest" => "the guest's own pages",
    "/guest/systems/:key" => "the guest's own pages",
    "/guest/clients/:id" => "the guest's own pages: a client whose keys they handle",
    "/guest/requests" => "the guest's own pages",
    "/guest/requests/new" => "the guest's own pages",
    "/guest/requests/:id" => "the guest's own pages",
    "/guest/sign-in" => "the guest's own pages: how they sign in",
    "/guest/mail" => "the guest's own pages: what they are sent by mail",
    "/guest/turned-off" => "the guest's own pages: told that they are turned off, no data",
    "/change-password" => "a page of its own for the user's own password, with no tenant in it"
  }

  # Files that may read guest memberships (`include_guests`) or query the
  # memberships table in SQL, each checked for guests.
  @include_guests_files [
    # Only the user ids, to tell their open pages that the tenant changed.
    "lib/alternera/accounts/changes/broadcast_access_changed.ex",
    "lib/alternera/accounts/guest_logins.ex",
    "lib/alternera/accounts/preparations/leave_out_guests.ex"
  ]
  @membership_sql_files %{
    "lib/alternera/policies/shares_tenant_with_actor.ex" => "tenant_admin only",
    "lib/alternera/alerts/book.ex" => "tenant_admin only",
    "lib/alternera/accounts/tenant_deletion.ex" => "deletes every membership of a deleted tenant",
    "lib/alternera/conversations/inbound.ex" => "leaves guests out (role <> 'guest')",
    "lib/alternera/proxy/draft_call.ex" =>
      "a draft token's owner: works for an enabled tenant_admin or developer only",
    "lib/alternera/changes/in_tenant.ex" =>
      "counts a guest on purpose: a task may be given to one; answers yes or no, reads no row out",
    "lib/alternera/checks/handles_client_keys.ex" =>
      "counts a guest's membership on purpose: a person who handles a client's keys, any role, enabled"
  }

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})

    {:ok, sam} =
      People.create(tenant.id, admin, %{
        name: "Sam Cole",
        email: "sam#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    shop = create_client(tenant, %{display_name: "Web shop"})
    warehouse = create_client(tenant, %{display_name: "Warehouse"})
    {:ok, sam} = People.get(tenant.id, admin, sam.id)
    {:ok, _} = People.set_client_part(sam, shop, admin, true)
    {:ok, sam} = People.get(tenant.id, admin, sam.id)
    {:ok, _} = Guests.invite(sam, admin, %{"email" => sam.email})
    login = GuestLogins.of_person(tenant.id, sam.id)
    {:ok, guest, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, guest} = Ash.get(User, guest.id, actor: SystemActor.new())

    {:ok, shop_key, _text} = ClientKeys.make(tenant.id, shop.id, "checkout", admin)
    {:ok, warehouse_key, _text} = ClientKeys.make(tenant.id, warehouse.id, "stock", admin)

    {:ok, types} = Types.list(tenant.id, admin)
    type = hd(types)

    requests =
      for {title, requester, systems} <- [
            {"Orders into the ERP", admin, [erp]},
            {"Leads into the CRM", admin, [crm]},
            {"Sam's own", guest, [erp]}
          ] do
        request =
          Ash.create!(
            Intake,
            %{
              title: title,
              intake_type_id: type.id,
              source_text: "Please. " <> title,
              requester_id: requester.id,
              systems: Enum.map(systems, &%{"id" => &1.id, "role" => "receives"})
            },
            action: :ask,
            actor: SystemActor.new(),
            tenant: tenant.id
          )

        {:ok, _} =
          Threads.add_message(tenant.id, admin, {:intake, request.id}, %{
            kind: :note,
            body: "On " <> title
          })

        request.id
      end

    {:ok, _} =
      Threads.add_message(tenant.id, admin, {:system, erp.id}, %{
        kind: :note,
        body: "About the ERP"
      })

    %{
      tenant: tenant,
      admin: admin,
      guest: guest,
      shop: shop,
      guest_conn: log_in_user(conn, guest),
      anon_conn: conn,
      ids:
        [erp.id, crm.id, sam.id, shop.id, warehouse.id, shop_key.id, warehouse_key.id] ++
          requests
    }
  end

  # A member of another tenant who is a guest of this one, signed in.
  defp hybrid(ctx) do
    home = create_tenant(%{name: "Northwind"})
    user = create_user(%{current_tenant_id: home.id})

    {:ok, ann} =
      People.create(ctx.tenant.id, ctx.admin, %{name: "Ann Lee", email: to_string(user.email)})

    {:ok, _} = Guests.invite(ann, ctx.admin, %{"email" => to_string(user.email)})
    :ok = GuestLogins.accept_signed_in(GuestLogins.of_person(ctx.tenant.id, ann.id), user)
    conn = log_in_user(build_conn(), user)
    # Visiting the guest pages here does not move the member's tenant.
    {:ok, _view, _html} = live(conn, "/guest?tenant=#{ctx.tenant.id}")
    user = Ash.get!(User, user.id, actor: SystemActor.new())
    assert user.current_tenant_id == home.id
    assert user.guest_tenant_id == ctx.tenant.id
    {user, conn}
  end

  test "the guest has a membership with the role Guest, which no member read sees", ctx do
    assert {:ok, [%{role: :guest, tenant_id: tenant_id}]} =
             GuestLogins.guest_memberships(ctx.guest.id)

    assert tenant_id == ctx.tenant.id

    assert {:ok, []} =
             UserTenantMembership
             |> Ash.Query.filter(user_id == ^ctx.guest.id)
             |> Ash.read(actor: SystemActor.new())

    refute EffectiveRole.membership?(ctx.guest.id, ctx.tenant.id, nil)
  end

  test "no resource gives a guest anything to read", ctx do
    assert_reads_nothing(ctx.guest, ctx, true)
  end

  test "no resource gives a member of another tenant anything to read here as a guest", ctx do
    {user, _conn} = hybrid(ctx)
    assert_reads_nothing(user, ctx, false)
  end

  # Every read action without a required argument, as `actor` in the
  # guest's tenant. A primary read must not fail for another reason; the
  # others may need what a caller gives them, so an error there is a
  # refusal.
  defp assert_reads_nothing(actor, ctx, handles?) do
    checked =
      for resource <- resources(),
          Authorizer in Info.authorizers(resource),
          action <- reads(resource),
          do: {resource, action, guest_read(resource, action, actor, ctx)}

    leaks =
      for {resource, action, {:rows, rows}} <- checked,
          not Enum.all?(rows, &readable?(resource, &1, actor, ctx, handles?)) do
        {inspect(resource), action.name, length(rows)}
      end

    assert leaks == [], "#{actor.email} reads rows of: #{inspect(leaks)}"

    failed = for {resource, %{primary?: true}, :error} <- checked, do: resource
    assert failed == []
  end

  # A member of another tenant reads that tenant's row, never this one's.
  defp readable?(Alternera.Accounts.Tenant, row, actor, ctx, _handles?),
    do: actor.current_tenant_id == row.id and row.id != ctx.tenant.id

  defp readable?(resource, row, actor, ctx, handles?) do
    case @readable[resource] do
      {:handled, field} -> handles? and Map.get(row, field) == ctx.shop.id
      nil -> false
      field -> Map.get(row, field) == actor.id
    end
  end

  test "every page refuses a guest or shows what anyone sees", ctx do
    assert_routes_refused(ctx.guest_conn, ctx, [:get])
  end

  test "every route that writes refuses a guest or does what it does for anyone", ctx do
    assert_routes_refused(ctx.guest_conn, ctx, [:post, :put, :patch, :delete])
  end

  # Each route with a random id and with each real row's id in its id
  # params: refused, or the same as for an anonymous visitor.
  defp assert_routes_refused(conn, ctx, verbs) do
    reached =
      for route <- AlterneraWeb.Router.__routes__(),
          route.verb in verbs,
          not Map.has_key?(@guest_routes, route.path),
          path <- fills(route.path, ctx),
          guest <- [status(conn, route.verb, path)],
          not refused?(guest),
          guest != status(ctx.anon_conn, route.verb, path),
          uniq: true,
          do: {route.verb, route.path, guest}

    assert reached == [], "a guest reaches: #{inspect(reached)}"
  end

  test "the JSON:API refuses a guest's session", ctx do
    conn = get(ctx.guest_conn, "/api/json/tenants/#{ctx.tenant.id}/memberships")

    assert {403, %{"error" => "Guests have no API"}} ==
             {conn.status, Jason.decode!(conn.resp_body)}

    conn = post(ctx.guest_conn, "/api/json/saved_searches", %{})

    assert {403, %{"error" => "Guests have no API"}} ==
             {conn.status, Jason.decode!(conn.resp_body)}
  end

  test "every API door refuses a guest's session token used as a bearer token", ctx do
    token = get_session(ctx.guest_conn, "user_token") || session_token(ctx.guest)
    bearer = "Bearer " <> token

    for {method, path, body} <- [
          {:get, "/api/json/tenants/#{ctx.tenant.id}/memberships", nil},
          {:post, "/api/json/saved_searches", %{}},
          {:post, "/api/json/api_keys", %{}},
          {:patch, "/api/json/users/#{ctx.guest.id}/preferences", %{}},
          {:get, "/api/json/users/#{ctx.guest.id}", nil}
        ] do
      conn =
        build_conn()
        |> put_req_header("authorization", bearer)
        |> put_req_header("content-type", "application/vnd.api+json")
        |> dispatch(@endpoint, method, path, body && Jason.encode!(body))

      # Refused by the router's `refuse_guest_actor`, as a guest, before
      # anything is looked up: not a 401 or a 404 that some other check
      # happened to give.
      assert {conn.status, conn.resp_body} == {403, ~s({"error":"Guests have no API"})},
             "#{method} #{path} answered #{conn.status} to a guest's bearer token"
    end
  end

  defp session_token(user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)
    token
  end

  test "a key of a guest gets no tenant over MCP or the API", ctx do
    key = create_api_key(ctx.guest, ctx.tenant, %{role: :log_viewer})
    bearer = "Bearer " <> key.__metadata__[:plaintext_api_key]

    mcp =
      ctx.anon_conn
      |> put_req_header("authorization", bearer)
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list"}))

    assert mcp.status == 401,
           "MCP answered #{mcp.status}: #{String.slice(mcp.resp_body, 0, 200)}"

    api =
      ctx.anon_conn
      |> put_req_header("authorization", bearer)
      |> get("/api/json/tenants/#{ctx.tenant.id}/memberships")

    assert api.status == 401,
           "the API answered #{api.status}: #{String.slice(api.resp_body, 0, 200)}"
  end

  test "a guest cannot switch the member pages to their tenant", ctx do
    conn = post(ctx.guest_conn, "/switch-tenant/#{ctx.tenant.id}")
    assert conn.status in [302, 403]

    {:ok, user} = Ash.get(User, ctx.guest.id, actor: SystemActor.new())
    assert get(log_in_user(build_conn(), user), "/monitor") |> redirected_to() == "/guest"
  end

  test "only the reviewed files see guest memberships or query memberships in SQL" do
    files = Path.wildcard("lib/**/*.ex")

    hatch = for f <- files, File.read!(f) =~ "include_guests", do: f
    assert Enum.sort(hatch) == Enum.sort(@include_guests_files)

    with_guests = for f <- files, File.read!(f) =~ ":with_guests", do: f

    assert Enum.sort(with_guests) ==
             Enum.sort([
               "lib/alternera/accounts/preparations/leave_out_guests.ex",
               "lib/alternera/accounts/user.ex",
               "lib/alternera/accounts/user_tenant_membership.ex"
             ])

    sql =
      for f <- files,
          File.read!(f) =~
            ~r/(FROM|JOIN|UPDATE|INTO)\s+user_tenant_memberships|in "user_tenant_memberships"/i,
          do: f

    assert Enum.sort(sql) == Enum.sort(Map.keys(@membership_sql_files))
  end

  # ── reads ───────────────────────────────────────────────────────────

  defp resources do
    for {app, _, _} <- Application.loaded_applications(),
        {:ok, modules} = :application.get_key(app, :modules),
        module <- modules,
        Code.ensure_loaded?(module),
        Info.resource?(module),
        not Info.embedded?(module),
        Ash.DataLayer.data_layer(module) != Simple,
        uniq: true,
        do: module
  end

  # Read actions that can be called with no argument.
  defp reads(resource) do
    for %{type: :read} = action <- Info.actions(resource),
        Enum.all?(action.arguments, &(&1.allow_nil? or not is_nil(&1.default))),
        do: action
  end

  defp guest_read(resource, action, actor, ctx) do
    {page, opts} = Keyword.pop(read_opts(resource, action, actor, ctx), :page)

    resource
    |> recent()
    |> Ash.Query.for_read(action.name, %{}, opts)
    |> Ash.read(if(page, do: [page: page], else: []))
    |> outcome()
  rescue
    _ -> :error
  end

  # A partitioned traffic table refuses a read with no time bound; every
  # row here is from this test, so the last day holds them all.
  defp recent(resource) do
    since = DateTime.add(DateTime.utc_now(), -1, :day)

    case Enum.find([:inserted_at, :requested_at], &Info.attribute(resource, &1)) do
      nil -> resource
      field -> Ash.Query.filter(resource, ^Ash.Expr.ref(field) > ^since)
    end
  end

  defp read_opts(resource, action, actor, ctx) do
    opts = [actor: actor, authorize?: true]

    opts =
      if Info.multitenancy_strategy(resource), do: [{:tenant, ctx.tenant.id} | opts], else: opts

    if action.pagination && action.pagination.required?,
      do: [{:page, [limit: 5]} | opts],
      else: opts
  end

  defp outcome({:ok, %{results: rows}}), do: outcome({:ok, rows})
  defp outcome({:ok, []}), do: :empty
  defp outcome({:ok, rows}), do: {:rows, rows}
  defp outcome({:error, %Ash.Error.Forbidden{}}), do: :forbidden
  defp outcome({:error, _other}), do: :error

  # ── routes ──────────────────────────────────────────────────────────

  # The guest's own tenant wherever a route names a tenant, and on the
  # query for the routes that take it there; every other param a random id
  # and then, for a route that takes one, each real row's id.
  defp fills(path, ctx) do
    with_ids =
      if Regex.match?(~r{:[a-z_]*id\b}, String.replace(path, ":tenant_id", "")),
        do: ctx.ids,
        else: []

    for id <- [nil | with_ids] do
      Regex.replace(~r{:[a-z_]+|\*[a-z_]+}, path, fn
        ":tenant_id" -> ctx.tenant.id
        param -> if id && String.ends_with?(param, "id"), do: id, else: Ecto.UUID.generate()
      end) <> "?tenant_id=" <> ctx.tenant.id
    end
  end

  defp status(conn, verb, path) do
    conn = dispatch(conn, @endpoint, verb, path, nil)

    case conn.status do
      status when status in 300..399 -> {:redirect, redirect_target(conn)}
      status -> status
    end
  rescue
    error -> {:raised, error.__struct__}
  end

  defp redirect_target(conn) do
    conn
    |> Plug.Conn.get_resp_header("location")
    |> List.first("")
    |> URI.parse()
    |> Map.get(:path)
  end

  # A redirect carries nothing of the tenant.
  defp refused?({:redirect, _to}), do: true
  defp refused?(status) when status in [401, 403, 404], do: true
  defp refused?({:raised, _}), do: true
  defp refused?(_), do: false
end
