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

  Not swept: create, update and destroy actions one by one. `Ash.can?`
  answers "yes" for a create whose policy follows a relationship (it is
  decided when the row is written), so it cannot tell; a guest reaches no
  form that writes, and the JSON:API refuses their session.

  The tenant is filled with what a guest might see through a gap: systems
  the guest has a part in, requests naming them and one they asked for,
  messages, people and a member's membership.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  require Ash.Expr
  require Ash.Query

  alias Ash.DataLayer.Simple
  alias Ash.Policy.Authorizer
  alias Ash.Resource.Info

  alias Alternera.Accounts.{EffectiveRole, GuestLogins, User, UserTenantMembership}
  alias Alternera.Conversations.Threads
  alias Alternera.Intakes.{Intake, Types}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.SystemActor

  # What a guest reads of their own, by resource: the field that must be
  # the guest's id on every row read.
  @readable %{
    Alternera.Accounts.User => :id,
    Alternera.Accounts.GuestLogin => :user_id
  }

  # Routes a guest reaches that an anonymous visitor does not, and why.
  @guest_routes %{
    "/guest" => "the guest's own pages",
    "/guest/systems/:key" => "the guest's own pages",
    "/guest/clients/:id" => "the guest's own pages: a client whose keys they handle",
    "/guest/requests" => "the guest's own pages",
    "/guest/requests/new" => "the guest's own pages",
    "/guest/requests/:id" => "the guest's own pages",
    "/change-password" => "a page of its own for the user's own password, with no tenant in it"
  }

  # Files that may read guest memberships (`include_guests`) or query the
  # memberships table in SQL, each checked for guests.
  @include_guests_files [
    "lib/alternera/accounts/guest_logins.ex",
    "lib/alternera/accounts/preparations/leave_out_guests.ex"
  ]
  @membership_sql_files %{
    "lib/alternera/policies/shares_tenant_with_actor.ex" => "tenant_admin only",
    "lib/alternera/alerts/book.ex" => "tenant_admin only",
    "lib/alternera/accounts/tenant_deletion.ex" => "deletes every membership of a deleted tenant",
    "lib/alternera/conversations/inbound.ex" => "leaves guests out (role <> 'guest')",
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
    {:ok, sam} = People.get(tenant.id, admin, sam.id)
    {:ok, _} = Guests.invite(sam, admin, %{"email" => sam.email})
    login = GuestLogins.of_person(tenant.id, sam.id)
    {:ok, guest} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, guest} = Ash.get(User, guest.id, actor: SystemActor.new())

    {:ok, types} = Types.list(tenant.id, admin)
    type = hd(types)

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
      guest_conn: log_in_user(conn, guest),
      anon_conn: conn
    }
  end

  test "the guest has a membership with the role Guest, which no member read sees", ctx do
    assert [%{role: :guest, tenant_id: tenant_id}] = GuestLogins.guest_memberships(ctx.guest.id)
    assert tenant_id == ctx.tenant.id

    assert {:ok, []} =
             UserTenantMembership
             |> Ash.Query.filter(user_id == ^ctx.guest.id)
             |> Ash.read(actor: SystemActor.new())

    refute EffectiveRole.membership?(ctx.guest.id, ctx.tenant.id, nil)
  end

  test "no resource gives a guest anything to read", ctx do
    checked =
      for resource <- resources(), Authorizer in Info.authorizers(resource) do
        {resource, guest_read(resource, ctx)}
      end

    leaks =
      for {resource, {:rows, rows}} <- checked,
          field <- [@readable[resource]],
          is_nil(field) or Enum.any?(rows, &(Map.get(&1, field) != ctx.guest.id)) do
        {inspect(resource), length(rows)}
      end

    assert leaks == [], "a guest reads rows of: #{inspect(leaks)}"

    # Every resource was read: none failed for another reason.
    assert for({resource, :error} <- checked, do: resource) == []
  end

  test "every page refuses a guest or shows what anyone sees", ctx do
    reached =
      for route <- AlterneraWeb.Router.__routes__(),
          route.verb == :get,
          not Map.has_key?(@guest_routes, route.path),
          path <- [fill(route.path, ctx.tenant.id)],
          guest <- [status(ctx.guest_conn, path)],
          not refused?(guest),
          guest != status(ctx.anon_conn, path),
          do: {route.path, guest}

    assert reached == [], "a guest reaches: #{inspect(reached)}"
  end

  test "the JSON:API refuses a guest's session", ctx do
    conn = get(ctx.guest_conn, "/api/json/tenants/#{ctx.tenant.id}/memberships")
    assert conn.status == 403

    conn = post(ctx.guest_conn, "/api/json/saved_searches", %{})
    assert conn.status == 403
  end

  test "a key of a guest gets no tenant over MCP or the API", ctx do
    key = create_api_key(ctx.guest, ctx.tenant, %{role: :log_viewer})
    bearer = "Bearer " <> key.__metadata__[:plaintext_api_key]

    mcp =
      ctx.anon_conn
      |> put_req_header("authorization", bearer)
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list"}))

    assert mcp.status in [401, 403],
           "MCP answered #{mcp.status}: #{String.slice(mcp.resp_body, 0, 200)}"

    api =
      ctx.anon_conn
      |> put_req_header("authorization", bearer)
      |> get("/api/json/tenants/#{ctx.tenant.id}/memberships")

    assert api.status in [401, 403] or match?(%{"data" => []}, Jason.decode!(api.resp_body))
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

  defp guest_read(resource, ctx) do
    case Info.primary_action(resource, :read) do
      nil -> :no_read
      action -> resource |> recent() |> Ash.read(read_opts(resource, action, ctx)) |> outcome()
    end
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

  defp read_opts(resource, action, ctx) do
    opts = [actor: ctx.guest, authorize?: true]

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
  # query for the routes that take it there.
  defp fill(path, tenant_id) do
    Regex.replace(~r{:[a-z_]+|\*[a-z_]+}, path, fn
      ":tenant_id" -> tenant_id
      _ -> Ecto.UUID.generate()
    end) <> "?tenant_id=" <> tenant_id
  end

  defp status(conn, path) do
    conn = get(conn, path)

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
