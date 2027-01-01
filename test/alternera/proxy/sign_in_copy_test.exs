defmodule Alternera.Proxy.SignInCopyTest do
  @moduledoc """
  Signing in while the database is away: every answer here is given without a
  query, which the test counts, and is what the database would have said.
  """
  # async: false — the offline mode's snapshot, the vault's key and the node's
  # health check and copy are global.
  use AlterneraWeb.ConnCase, async: false

  import Alternera.SpoolHelpers, only: [key: 0, replace_spool: 0]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.DatabaseOfflineMode
  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Plugins.RaiseAlert
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Proxy.GrantedClients
  alias Alternera.Proxy.RecordingAndCleanupSupervisor
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Repo
  alias Alternera.Testing.Environment
  alias Alternera.Testing.TestsStorage
  alias Alternera.Vault

  @on %{enabled: true, spool_max_bytes: 1_073_741_824}
  @gone {:error, %RuntimeError{message: "connection refused"}}

  setup do
    vault = Application.get_env(:alternera, Vault)

    Application.put_env(:alternera, Vault,
      ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "T", key: key(), iv_length: 12}]
    )

    Alternera.RecordingBuffers.suspend()
    # Another test, or a slow insert of one, may have left it set.
    RecordingOutage.database_up()
    :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, DatabaseHealth)
    replace_spool()
    answers = start_supervised!({Agent, fn -> {:ok, %{rows: [[false]]}} end})
    ask = fn _sql, _params -> Agent.get(answers, & &1) end
    start_supervised!({DatabaseHealth, interval: 5, connect: fn -> {:ok, ask} end, pool: ask})

    on_exit(fn ->
      DatabaseOfflineMode.clear()
      # The loader hears of it from the topic; the next test must not find rows.
      DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
      Loader.settle()
      Application.put_env(:alternera, Vault, vault)
      {:ok, _pid} = Supervisor.restart_child(RecordingAndCleanupSupervisor, DatabaseHealth)
      RecordingOutage.database_up()
    end)

    raise_module_level(SignInCopy, :error)
    raise_module_level(Loader, :error)
    raise_module_level(Persistent, :error)
    raise_module_level(RaiseAlert, :error)
    tenant = create_tenant()
    %{tenant: tenant, answers: answers}
  end

  defp turn_on do
    DatabaseOfflineMode.put(@on)
    assert_eventually(fn -> assert SignInCopy.loaded?() and DatabaseHealth.active?() end)
  end

  # From the first check without an answer the copy signs clients in.
  defp go_away(ctx) do
    Loader.settle()
    Agent.update(ctx.answers, fn _ -> @gone end)
    assert_eventually(fn -> assert SignInCopy.answers?() end, timeout: 3_000)
  end

  defp go_offline(ctx) do
    go_away(ctx)
    assert_eventually(fn -> assert DatabaseHealth.offline?() end, timeout: 3_000)
  end

  defp come_back(ctx) do
    Agent.update(ctx.answers, fn _ -> {:ok, %{rows: [[false]]}} end)
    assert_eventually(fn -> assert DatabaseHealth.readable?() end, timeout: 3_000)
  end

  # What `fun` answers, having asked the database nothing.
  defp without_queries(fun) do
    test = self()
    handler = "sign-in-copy-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test, do: send(test, {:queried, query})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
      refute_received {:queried, _query}
    end
  end

  defp basic(client, password),
    do: %{"proxy-authorization" => "Basic " <> Base.encode64("#{client.username}:#{password}")}

  # Its password is made with it, and is in its metadata.
  defp password_client(tenant, attrs \\ %{}), do: create_client(tenant, attrs)

  defp sign_in(client, password \\ nil) do
    Authenticator.forget_client(client.id)
    password = password || client.__metadata__.plaintext_password
    without_queries(fn -> Authenticator.authenticate(basic(client, password), "198.51.100.7") end)
  end

  describe "with the mode off" do
    test "nothing is held, and the database is asked", ctx do
      client = password_client(ctx.tenant)
      assert :ok = SignInCopy.changed({:client, client.id})
      Loader.settle()
      refute SignInCopy.loaded?()
      refute SignInCopy.answers?()
      assert SignInCopy.read(fn -> :database end, fn -> :copy end) == :database

      assert_raise RuntimeError, fn ->
        SignInCopy.read(fn -> raise "away" end, fn -> :copy end)
      end
    end
  end

  describe "read/2" do
    test "a read that fails while the mode is on is answered from the copy, and logged" do
      turn_on()
      assert SignInCopy.read(fn -> :database end, fn -> :copy end) == :database

      log =
        capture_log(fn ->
          assert SignInCopy.read(fn -> {:error, :closed} end, fn -> :copy end) == :copy
          assert SignInCopy.read(fn -> raise "away" end, fn -> :copy end) == :copy
        end)

      assert log =~ "the database did not answer"
    end

    test "a read under way is left when the database is found away", ctx do
      turn_on()
      test = self()

      slow = fn ->
        send(test, :asked)
        Process.sleep(:infinity)
      end

      reading = Task.async(fn -> SignInCopy.read(slow, fn -> :copy end) end)
      assert_receive :asked

      capture_log(fn ->
        go_away(ctx)
        assert Task.await(reading, 1_500) == :copy
      end)
    end
  end

  describe "a client, with the database away" do
    test "signs in with its password, and not with another", ctx do
      client = password_client(ctx.tenant)
      turn_on()
      go_away(ctx)

      assert {:ok, id, %{method: "basic"}} = sign_in(client)
      assert id == client.id
      # Again, from the cache that the first one filled.
      assert {:ok, ^id, _info} =
               without_queries(fn ->
                 Authenticator.authenticate(
                   basic(client, client.__metadata__.plaintext_password),
                   "198.51.100.7"
                 )
               end)

      assert {:error, :authentication_failed} = sign_in(client, "another-password")
    end

    test "signs in by its address, from its networks alone", ctx do
      client = create_client(ctx.tenant, %{auth_methods: [:ip]})
      create_proxy_ip(client, ctx.tenant, "198.51.100.20")

      fenced = password_client(ctx.tenant, %{allowed_networks: ["10.0.0.0/8"]})
      turn_on()
      go_away(ctx)
      Authenticator.clear_ip_cache()

      assert {:ok, id, %{method: "ip"}} =
               without_queries(fn -> Authenticator.authenticate(%{}, "198.51.100.20") end)

      assert id == client.id
      assert {:error, _reason} = sign_in(fenced)
    end

    test "signs in with its key until the key ends", ctx do
      site_id = Ecto.UUID.generate()
      client = create_client(ctx.tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})
      reverse = %{site_id: site_id, sign_in: :required, api_key_header: nil}
      past = DateTime.add(DateTime.utc_now(), -1, :second)
      [lasting, ended] = for ends <- [nil, past], do: client_key(client, ctx.tenant, ends)
      turn_on()
      go_away(ctx)

      check = fn key ->
        without_queries(fn ->
          ReverseSignIn.check(reverse, [{"authorization", "Bearer " <> key}], ctx.tenant.id)
        end)
      end

      assert {:signed_in, %{client_id: id}, ["authorization"]} = check.(lasting)
      assert id == client.id
      assert {:failed, _reason} = check.(ended)
      assert {:failed, _reason} = check.(lasting <> "x")
    end

    test "is lent to a pipeline when it was before, and has its environment", ctx do
      environment =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "Staging", tenant_id: ctx.tenant.id},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      granted = create_client(ctx.tenant, %{pipelines_may_act_as: true})
      plain = create_client(ctx.tenant, %{environment_id: environment.id})
      turn_on()
      go_away(ctx)

      without_queries(fn ->
        assert {:ok, %{id: id}} = GrantedClients.fetch(ctx.tenant.id, granted.id)
        assert id == granted.id
        assert {:error, :not_found} = GrantedClients.fetch(ctx.tenant.id, plain.id)
        assert {:ok, %{}} = GrantedClients.fetch_active(ctx.tenant.id, plain.id)
        assert {:error, :not_found} = GrantedClients.fetch_active(Ecto.UUID.generate(), plain.id)
        assert RequestEnvironment.resolve(plain.id, nil) == environment.id
        assert RequestEnvironment.resolve(granted.id, nil) == nil
      end)
    end
  end

  describe "a change" do
    test "counts from the next sign-in on: turned off, turned on, added and removed", ctx do
      kept = password_client(ctx.tenant)
      stopped = password_client(ctx.tenant)
      removed = password_client(ctx.tenant)
      turn_on()

      stopped
      |> Ash.Changeset.for_update(:update, %{active: false}, tenant: ctx.tenant.id)
      |> Ash.update!(authorize?: false)

      Ash.destroy!(removed, authorize?: false, tenant: ctx.tenant.id)
      added = password_client(ctx.tenant)
      go_away(ctx)

      assert {:ok, _, _} = sign_in(kept)
      assert {:ok, _, _} = sign_in(added)
      assert {:error, :authentication_failed} = sign_in(stopped)
      assert {:error, :authentication_failed} = sign_in(removed)
      assert SignInCopy.client(removed.id) == nil
    end

    test "a disabled tenant signs nobody in", ctx do
      client = password_client(ctx.tenant)
      turn_on()

      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{disabled: true})
      |> Ash.update!(authorize?: false)

      go_away(ctx)
      assert {:error, :authentication_failed} = sign_in(client)
    end

    test "that cannot be read signs the client out until the database is back", ctx do
      client = password_client(ctx.tenant)
      turn_on()
      Loader.settle()

      # An id the database refuses fails the read as an outage does.
      SignInCopy.put({:client, "not-an-id"}, [
        {{:client, "not-an-id"},
         %{id: "not-an-id", tenant_id: ctx.tenant.id, username: "broken"}},
        {{:by, :username, "broken"}, "not-an-id"}
      ])

      log =
        capture_log(fn ->
          SignInCopy.changed({:client, "not-an-id"})
          Loader.settle()
        end)

      assert log =~ "signs nobody in until the database is back"
      assert SignInCopy.client_by_username("broken") == nil
      assert %{id: id} = SignInCopy.client_by_username(client.username)
      assert id == client.id
    end

    test "made in a transaction counts as unread when its second read fails", ctx do
      turn_on()
      scope = {:client, "not-an-id"}
      row = %{id: "not-an-id", tenant_id: ctx.tenant.id, username: "broken"}
      objects = [{{:client, "not-an-id"}, row}, {{:by, :username, "broken"}, "not-an-id"}]
      SignInCopy.put(scope, objects)

      capture_log(fn ->
        # Committed before it was told of: the first read has settled it.
        send(Loader, {:take_again, %{scope => false}})
        Loader.settle()
        assert :ets.member(:proxy_sign_in_copy, {:client, "not-an-id"})

        send(Loader, {:take_again, %{scope => true}})
        Loader.settle()
        refute :ets.member(:proxy_sign_in_copy, {:client, "not-an-id"})
      end)
    end

    test "a deleted tenant leaves nothing of its own behind", ctx do
      client = password_client(ctx.tenant)
      client_key(client, ctx.tenant, nil)
      user = create_user()
      create_membership(user, ctx.tenant, "tenant_admin")
      create_api_key(user, ctx.tenant, %{role: :tenant_admin})
      other = create_tenant()
      kept = password_client(other)
      turn_on()

      own = fn ->
        for {{kind, _id}, %{tenant_id: id}} <- :ets.tab2list(:proxy_sign_in_copy),
            id == ctx.tenant.id,
            do: kind
      end

      assert MapSet.subset?(
               MapSet.new([:client, :client_key, :membership, :api_key]),
               MapSet.new(own.())
             )

      # As its deletion does, with the rows gone.
      SignInCopy.put({:deleted_tenant, ctx.tenant.id}, [])
      assert own.() == []
      assert SignInCopy.tenant(ctx.tenant.id) == nil
      assert SignInCopy.client_by_username(client.username) == nil
      assert %{} = SignInCopy.client_by_username(kept.username)
    end

    test "from another node is taken, encrypted, and garbage is not", ctx do
      client = password_client(ctx.tenant)
      turn_on()
      row = :proxy_sign_in_copy |> :ets.lookup({:client, client.id}) |> hd() |> elem(1)
      off = [{{:client, client.id}, %{row | active: false}}]
      scope = {:client, client.id}

      log =
        capture_log(fn ->
          send(Loader, {:sign_in_copy, :other@host, scope, :crypto.strong_rand_bytes(60)})
          Loader.settle()
        end)

      assert log =~ "could not read a change"
      assert %{active: true} = SignInCopy.client(client.id)

      send(
        Loader,
        {:sign_in_copy, :other@host, scope, Vault.encrypt!(:erlang.term_to_binary(off))}
      )

      Loader.settle()
      assert %{active: false} = SignInCopy.client(client.id)
      go_away(ctx)
      assert {:error, :authentication_failed} = sign_in(client)
    end
  end

  describe "after an outage, or as it ends" do
    test "a client that was taken out signs in again by its address", ctx do
      client = create_client(ctx.tenant, %{auth_methods: [:ip]})
      create_proxy_ip(client, ctx.tenant, "198.51.100.21")
      turn_on()
      by_address = fn -> Authenticator.authenticate(%{}, "198.51.100.21") end
      Authenticator.refresh_ip_cache()
      assert {:ok, _, _} = by_address.()
      go_away(ctx)

      # As from a node that could not read a change to it.
      gone = Vault.encrypt!(:erlang.term_to_binary([]))
      send(Loader, {:sign_in_copy, :other@host, {:client, client.id}, gone})
      Loader.settle()
      assert {:error, _} = by_address.()

      come_back(ctx)
      send(Loader, :reload)
      Loader.settle()
      assert {:ok, id, _} = by_address.()
      assert id == client.id
    end

    test "a change that is saved before the health check knows is taken", ctx do
      client = password_client(ctx.tenant)
      turn_on()
      capture_log(fn -> go_offline(ctx) end)

      client
      |> Ash.Changeset.for_update(:update, %{active: false}, tenant: ctx.tenant.id)
      |> Ash.update!(authorize?: false)

      Loader.settle()
      assert %{active: false} = SignInCopy.client(client.id)
    end

    test "the ID and secret of a client that is gone stay known as removed", ctx do
      turn_on()
      id = Ecto.UUID.generate()
      key = Ecto.UUID.generate()
      held = %{id: key, tenant_id: ctx.tenant.id, client_id: id, key_hash: "hash"}
      pair = Map.put(held, :existing_client_id, "partner")
      SignInCopy.put({:client, id}, [{{:client_key, key}, pair}])
      assert SignInCopy.pair_hashes(ctx.tenant.id) == MapSet.new(["hash"])

      SignInCopy.put({:client, id}, [])
      assert :ets.lookup(:proxy_sign_in_copy, {:client_key, key}) == []
      assert SignInCopy.pair_hashes(ctx.tenant.id) == MapSet.new(["hash"])
    end

    test "an environment made just before it is in the copy", ctx do
      turn_on()

      environment =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "New", tenant_id: ctx.tenant.id},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      Loader.settle()
      assert %{source: _} = SignInCopy.environment(environment.id)
    end
  end

  test "the copy is emptied when the mode is turned off" do
    turn_on()
    DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
    assert_eventually(fn -> refute SignInCopy.loaded?() end)
    assert :ets.info(:proxy_sign_in_copy, :size) == 0
  end

  describe "the API, with the database away" do
    setup ctx do
      user = create_user()
      create_membership(user, ctx.tenant, "tenant_admin")
      api_key = create_api_key(user, ctx.tenant, %{role: :tenant_admin})
      %{user: user, api_key: api_key, key: api_key.__metadata__.plaintext_api_key}
    end

    defp with_key(conn, key) do
      conn
      |> put_req_header("authorization", "Bearer " <> key)
      |> put_req_header("accept", "application/json")
      |> put_req_header("content-type", "application/json")
    end

    test "a key signs its user in with their role, and a wrong or stopped one does not", ctx do
      turn_on()

      assert {:ok, user} = SignInCopy.api_user(ctx.key)
      assert user.id == ctx.user.id
      assert {:ok, :tenant_admin} = EffectiveRole.fetch(user, ctx.tenant.id)
      assert :error = SignInCopy.api_user(ctx.key <> "x")
      assert :error = SignInCopy.api_user("apikey_" <> String.duplicate("z", 5_000) <> "_1")
      assert :error = SignInCopy.api_user("no key")

      ctx.api_key
      |> Ash.Changeset.for_update(:update, %{disabled: true}, tenant: ctx.tenant.id)
      |> Ash.update!(authorize?: false)

      Loader.settle()
      assert :error = SignInCopy.api_user(ctx.key)
    end

    test "status answers, and the rest says that the database is offline", ctx do
      turn_on()
      go_offline(ctx)

      capture_log(fn ->
        without_queries(fn ->
          assert %{"status" => "ok"} =
                   ctx.conn
                   |> with_key(ctx.key)
                   |> get("/api/system/health")
                   |> json_response(200)

          assert ctx.conn
                 |> with_key(ctx.key)
                 |> get("/api/system/tenant-connection-stats/#{ctx.tenant.id}")
                 |> json_response(200)

          assert ctx.conn
                 |> with_key(ctx.key)
                 |> get("/api/system/pool-stats")
                 |> json_response(200)

          assert ctx.conn |> with_key("nope") |> get("/api/system/health") |> json_response(401)

          for path <- ["/api/json/clients", "/api/tenants/#{ctx.tenant.id}/members"] do
            conn = ctx.conn |> with_key(ctx.key) |> get(path)
            assert %{"error" => "The database is offline." <> _} = json_response(conn, 503)
            assert [_seconds] = get_resp_header(conn, "retry-after")
          end
        end)
      end)
    end

    test "an MCP session opens, and a tool call says why it cannot run", ctx do
      turn_on()
      go_offline(ctx)

      call = fn method, params ->
        ctx.conn
        |> with_key(ctx.key)
        |> post(
          "/mcp",
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
        )
      end

      capture_log(fn ->
        without_queries(fn ->
          opened =
            call.("initialize", %{
              "protocolVersion" => "2025-03-26",
              "capabilities" => %{},
              "clientInfo" => %{"name" => "test", "version" => "1"}
            })

          assert opened.status == 200
          assert opened.resp_body =~ "serverInfo"

          assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
                   "tools/call"
                   |> call.(%{"name" => "list_pipelines", "arguments" => %{}})
                   |> json_response(200)

          assert text =~ "The database is offline"

          assert %{"error" => %{"message" => "The database is offline" <> _}} =
                   "tools/list" |> call.(%{}) |> json_response(200)
        end)
      end)
    end

    test "answers from the database again when it is back", ctx do
      turn_on()
      go_offline(ctx)
      come_back(ctx)
      assert ctx.conn |> with_key(ctx.key) |> get("/api/system/health") |> json_response(200)
      assert_eventually(fn -> refute DatabaseHealth.offline?() end)
      refute (ctx.conn |> with_key(ctx.key) |> get("/api/json/clients")).status == 503
    end
  end

  defp client_key(client, tenant, ends) do
    ClientApiKey
    |> Ash.Changeset.for_create(
      :create,
      %{client_id: client.id, tenant_id: tenant.id, name: "key", expires_at: ends},
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
    |> then(& &1.__metadata__.plaintext_key)
  end

  test "a query waits for no connection while the database is offline", ctx do
    turn_on()
    assert Repo.default_options(:all) == []

    capture_log(fn ->
      go_offline(ctx)
      assert Repo.default_options(:all) == [queue: false]

      DatabaseOfflineMode.clear()
      send(Process.whereis(DatabaseHealth), {:database_offline_mode, %{enabled: false}})
      assert_eventually(fn -> assert Repo.default_options(:all) == [] end)
    end)
  end

  test "a tenant without traffic has its pipelines and tests there", ctx do
    turn_on()
    Loader.warm_tenants()
    go_away(ctx)

    without_queries(fn ->
      assert Engine.read_tenant_pipelines(ctx.tenant.id) == {:ok, []}
      assert AccessTable.entries(ctx.tenant.id, :live) == {:ok, []}
      assert {:ok, true} = TestsStorage.compiled_enabled?(ctx.tenant.id)
    end)
  end

  describe "pipeline steps" do
    test "a persistent store and Raise an alert answer at once, and say why", ctx do
      turn_on()
      go_offline(ctx)
      tenant = ctx.tenant.id

      log =
        capture_log(fn ->
          without_queries(fn ->
            assert Persistent.delete(tenant, "kept", "k") == {:error, :store_unavailable}

            {:ok, opts} = RaiseAlert.init(%{"title" => "It went wrong"})
            context = %{tenant_id: tenant, pipeline_id: nil, pipeline_name: "orders"}

            assert {:ok, [], %{reason: "nothing raised or ended: the database is offline"}} =
                     RaiseAlert.call(%{}, opts, context)
          end)
        end)

      assert log =~ "could not delete in persistent store kept"
      assert log =~ "pipeline orders could not raise its alert"
    end

    test "what a query raises is raised, not taken for an outage" do
      turn_on()

      assert_raise ArgumentError, "its own", fn ->
        Waiting.ask_patiently(fn -> raise ArgumentError, "its own" end)
      end
    end

    test "with a copy to go on with, a query is left at the first missed check", ctx do
      turn_on()
      go_away(ctx)
      asking = Task.async(fn -> Waiting.ask_patiently(fn -> Process.sleep(:infinity) end, 0) end)
      assert {:failed, "left after " <> _} = Task.await(asking, 1_000)
    end

    test "a query that waits is given up once the health check misses an answer", ctx do
      turn_on()
      test = self()

      asking =
        Task.async(fn ->
          Waiting.ask_patiently(fn ->
            send(test, {:asked, self()})
            Process.sleep(:infinity)
          end)
        end)

      assert_receive {:asked, query}
      # The database answers the checks: a slow query is waited for.
      refute Task.yield(asking, 2_200)
      capture_log(fn -> go_away(ctx) end)
      assert {:failed, "left after " <> _} = Task.await(asking, 1_000)
      refute Process.alive?(query)
    end
  end
end
