defmodule AlterneraProxy.Pipelines.ReleasesTest do
  @moduledoc """
  Release control (`Pipelines.Releases`): what is live while a candidate is
  saved, what a preview request gets, and that its token never goes on.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.TenantDeletion
  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Pipelines.Cache
  alias AlterneraProxy.Pipelines.CallTargets
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Pipelines.Storage
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Live.Shared.PipelineEditorHost

  @host "releases.example.com"

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{tenant: tenant, user: user, pipeline: create!(tenant, user, "Released")}
  end

  defp create!(tenant, user, name, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp update!(pipeline, attrs, ctx) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  defp turn_on!(ctx) do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    tenant
  end

  defp release(ctx, opts \\ []) do
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, opts)
    Releases.activate(ctx.tenant, ready.id, ctx.user)
  end

  defp live!(tenant_id) do
    {:ok, pipelines} = Releases.live_pipelines(tenant_id)
    Map.new(pipelines, &{&1.id, &1.revision})
  end

  defp request(headers \\ %{}, query \\ nil) do
    %{
      method: "GET",
      host: @host,
      path: "/",
      url: "http://#{@host}/" <> if(query, do: "?" <> query, else: ""),
      query_string: query,
      headers: headers
    }
  end

  defp applied_revisions(applied), do: Map.new(applied, &{&1.id, &1.revision})

  describe "with release control off" do
    test "turning it off revokes the token", ctx do
      tenant = turn_on!(ctx)
      {:ok, _token, tenant} = Releases.new_preview_token(tenant, ctx.user)

      {:ok, tenant} = Releases.turn_off(tenant, ctx.user)

      refute tenant.release_control
      assert tenant.release_preview_token_hash == nil
      assert tenant.release_preview_expires_at == nil
    end

    test "a save is live at once", ctx do
      updated = update!(ctx.pipeline, %{priority: 50}, ctx)
      assert live!(ctx.tenant.id) == %{updated.id => updated.revision}
    end

    test "a token is not redacted either", ctx do
      assert DataRedactor.redact_headers(%{Releases.header() => "ordinary"}, ctx.tenant.id) ==
               %{Releases.header() => "ordinary"}
    end

    test "a token is ordinary traffic and goes on as it came", ctx do
      headers = %{Releases.header() => "anything"}
      assert {:live, request} = Releases.preview(request(headers), ctx.tenant.id)
      assert request.headers == headers
    end
  end

  describe "with release control on" do
    test "turning it on changes nothing for traffic", ctx do
      updated = update!(ctx.pipeline, %{priority: 50}, ctx)
      turn_on!(ctx)
      assert live!(ctx.tenant.id) == %{updated.id => updated.revision}
    end

    test "a save waits for the release, and the released definition is what runs", ctx do
      turn_on!(ctx)
      updated = update!(ctx.pipeline, %{priority: 7}, ctx)

      assert live!(ctx.tenant.id) == %{ctx.pipeline.id => 1}
      assert {:ok, [released]} = Releases.live_pipelines(ctx.tenant.id)
      assert released.priority == 100

      assert {:ok, [listed]} = Releases.unreleased(ctx.tenant.id, ctx.user)
      assert listed.id == updated.id

      {:ok, _release} = release(ctx)
      assert live!(ctx.tenant.id) == %{updated.id => updated.revision}
      assert {:ok, []} = Releases.unreleased(ctx.tenant.id, ctx.user)
    end

    test "a release neither takes a revision nor moves updated_at", ctx do
      turn_on!(ctx)
      saved = update!(ctx.pipeline, %{priority: 7}, ctx)
      {:ok, _release} = release(ctx)

      after_release = Ash.get!(Pipeline, saved.id, tenant: ctx.tenant.id, actor: ctx.user)
      assert after_release.revision == saved.revision
      assert after_release.updated_at == saved.updated_at
    end

    test "a new pipeline is not live until it is released", ctx do
      turn_on!(ctx)
      other = create!(ctx.tenant, ctx.user, "New")

      refute Map.has_key?(live!(ctx.tenant.id), other.id)
      {:ok, _release} = release(ctx, pipeline_ids: [other.id])
      assert Map.has_key?(live!(ctx.tenant.id), other.id)
    end

    test "a release of one pipeline leaves another's candidate unreleased", ctx do
      other = create!(ctx.tenant, ctx.user, "Other")
      turn_on!(ctx)
      first = update!(ctx.pipeline, %{priority: 7}, ctx)
      second = update!(other, %{priority: 8}, ctx)

      {:ok, _release} = release(ctx, pipeline_ids: [first.id])

      assert live!(ctx.tenant.id) == %{first.id => first.revision, second.id => 1}
    end

    test "rolling back releases the earlier set under a new number", ctx do
      turn_on!(ctx)
      saved = update!(ctx.pipeline, %{priority: 7}, ctx)
      {:ok, before} = Releases.list(ctx.tenant.id, ctx.user)
      {:ok, release} = release(ctx)
      assert live!(ctx.tenant.id) == %{saved.id => saved.revision}

      {:ok, back} = Releases.roll_back(ctx.tenant.id, hd(before).id, ctx.user)

      assert back.number == release.number + 1
      assert live!(ctx.tenant.id) == %{saved.id => 1}
    end

    test "disabling is immediate", ctx do
      turn_on!(ctx)
      update!(ctx.pipeline, %{enabled: false}, ctx)
      assert live!(ctx.tenant.id) == %{}
    end

    test "a member who is no tenant admin cannot release", ctx do
      turn_on!(ctx)
      viewer = create_user(%{})

      assert {:error, %Ash.Error.Forbidden{}} = Releases.create(ctx.tenant.id, viewer)
    end
  end

  describe "a ready release" do
    setup ctx do
      %{tenant: turn_on!(ctx)}
    end

    test "changes nothing live until it is activated, and pins what was saved", ctx do
      before = live!(ctx.tenant.id)
      saved = update!(ctx.pipeline, %{priority: 50}, ctx)

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Pinned")
      assert ready.items == nil
      assert ready.activated_at == nil
      assert ready.created_by_id == ctx.user.id
      assert live!(ctx.tenant.id) == before

      update!(saved, %{priority: 60}, ctx)
      {:ok, active} = Releases.activate(ctx.tenant, ready.id, ctx.user)

      assert active.activated_at
      assert active.released_by_id == ctx.user.id
      assert live!(ctx.tenant.id) == %{saved.id => saved.revision}
    end

    test "two made side by side do not undo each other", ctx do
      other = create!(ctx.tenant, ctx.user, "Other")
      saved = update!(ctx.pipeline, %{priority: 50}, ctx)

      {:ok, first} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [saved.id])
      {:ok, second} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [other.id])

      {:ok, _active} = Releases.activate(ctx.tenant, first.id, ctx.user)
      {:ok, _active} = Releases.activate(ctx.tenant, second.id, ctx.user)

      assert live!(ctx.tenant.id) == %{saved.id => saved.revision, other.id => other.revision}
    end

    test "is activated once", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      {:ok, _active} = Releases.activate(ctx.tenant, ready.id, ctx.user)
      assert {:error, _logged} = Releases.activate(ctx.tenant, ready.id, ctx.user)
    end

    test "can be deleted; an activated one cannot, and is no rollback target before", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      assert {:error, _never_active} = Releases.roll_back(ctx.tenant.id, ready.id, ctx.user)
      assert :ok = Releases.discard(ctx.tenant, ready.id, ctx.user)

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      {:ok, _active} = Releases.activate(ctx.tenant, ready.id, ctx.user)
      assert {:error, _logged} = Releases.discard(ctx.tenant, ready.id, ctx.user)
    end

    test "a Delete that read it ready is refused once it is activated", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      {:ok, active} = Releases.activate(ctx.tenant, ready.id, ctx.user)

      # What a Delete in flight holds: the row as it was before the commit,
      # which its validation passes.
      assert {:error, _refused} =
               ready
               |> Ash.Changeset.for_destroy(:discard, %{}, actor: ctx.user, tenant: ctx.tenant.id)
               |> Ash.destroy()

      assert {:ok, %{id: id}} = Releases.get(ctx.tenant.id, active.id, ctx.user)
      assert id == active.id
    end

    test "a preview aimed at it gets its revisions, not what was saved since", ctx do
      pinned = update!(ctx.pipeline, %{priority: 50}, ctx)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      newer = update!(pinned, %{priority: 60}, ctx)

      {:ok, tenant} = Releases.set_preview_release(ctx.tenant, ready.id, ctx.user)
      assert {:ok, [%{revision: revision}]} = Releases.preview_pipelines(tenant.id)
      assert revision == pinned.revision

      {:ok, tenant} = Releases.set_preview_release(tenant, nil, ctx.user)
      assert {:ok, [%{revision: revision}]} = Releases.preview_pipelines(tenant.id)
      assert revision == newer.revision
    end

    test "a change from a stale tenant keeps a token made since", ctx do
      stale = ctx.tenant
      {:ok, token, _fresh} = Releases.new_preview_token(ctx.tenant, ctx.user)

      {:ok, tenant} = Releases.set_preview_release(stale, nil, ctx.user)

      assert tenant.release_preview_token_hash
      headers = %{Releases.header() => token}
      assert {:candidate, _request} = Releases.preview(request(headers), ctx.tenant.id)
    end

    test "activating or deleting it ends a preview aimed at it", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user)
      {:ok, tenant} = Releases.set_preview_release(ctx.tenant, ready.id, ctx.user)

      {:ok, _active} = Releases.activate(tenant, ready.id, ctx.user)

      assert SettingsCache.get_setting(tenant.id, :release_preview_release_id, nil) == nil
    end
  end

  describe "served/2, what a side of a comparison serves" do
    setup ctx do
      %{tenant: turn_on!(ctx)}
    end

    defp served!(tenant_id, side) do
      {:ok, pipelines, []} = Releases.served(tenant_id, side)
      Map.new(pipelines, &{&1.id, &1.revision})
    end

    test "live, saved and a ready release as its activation would serve it", ctx do
      other = create!(ctx.tenant, ctx.user, "Other")
      saved = update!(ctx.pipeline, %{priority: 50}, ctx)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [saved.id])

      assert served!(ctx.tenant.id, :live) == %{ctx.pipeline.id => 1}
      assert served!(ctx.tenant.id, :saved) == %{saved.id => saved.revision, other.id => 1}
      assert served!(ctx.tenant.id, ready) == %{saved.id => saved.revision}

      assert served!(ctx.tenant.id, {:selected, [other.id]}) == %{
               ctx.pipeline.id => 1,
               other.id => 1
             }
    end

    test "an activated release as it served then, whatever was saved since", ctx do
      saved = update!(ctx.pipeline, %{priority: 50}, ctx)
      {:ok, active} = release(ctx)
      update!(saved, %{priority: 60}, ctx)
      {:ok, _next} = release(ctx)

      assert served!(ctx.tenant.id, active) == %{saved.id => saved.revision}
      assert {:ok, [pipeline], []} = Releases.served(ctx.tenant.id, active)
      assert pipeline.priority == 50
    end
  end

  describe "change_selection/4, what a ready release holds" do
    setup ctx do
      %{tenant: turn_on!(ctx)}
    end

    test "adds pipelines at their saved revision, moves a held one, takes others out", ctx do
      other = create!(ctx.tenant, ctx.user, "Other")
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
      saved = update!(ctx.pipeline, %{priority: 50}, ctx)

      assert {:ok, grown} =
               Releases.change_selection(ctx.tenant.id, ready.id, ctx.user,
                 add: [other.id, saved.id]
               )

      assert grown.selection == %{saved.id => saved.revision, other.id => other.revision}
      assert Map.keys(grown.pinned_tests || %{}) -- [saved.id, other.id] == []

      assert {:ok, shrunk} =
               Releases.change_selection(ctx.tenant.id, ready.id, ctx.user, remove: [saved.id])

      assert shrunk.selection == %{other.id => other.revision}
      assert shrunk.activated_at == nil
    end

    test "holds an exact earlier revision", ctx do
      first = update!(ctx.pipeline, %{priority: 50}, ctx)
      latest = update!(first, %{priority: 60}, ctx)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [latest.id])

      assert {:ok, %{selection: selection}} =
               Releases.change_selection(ctx.tenant.id, ready.id, ctx.user,
                 revisions: %{first.id => first.revision}
               )

      assert selection == %{first.id => first.revision}

      assert {:ok, revisions} =
               Revisions.whole_revisions(ctx.tenant.id, first.id)

      assert first.revision in revisions
    end

    test "leave_out takes changes out of the release and keeps them saved", ctx do
      rewrite = fn id, v ->
        %{
          "id" => id,
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-#{id}" => v}}]}
        }
      end

      live = update!(ctx.pipeline, %{before: [rewrite.("keep", "1")]}, ctx)
      {:ok, _active} = release(ctx)

      changed =
        update!(
          live,
          %{priority: 5, before: [rewrite.("keep", "2"), rewrite.("extra", "1")]},
          ctx
        )

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [changed.id])

      assert {:ok, release} =
               Releases.leave_out(
                 ctx.tenant.id,
                 ready.id,
                 changed.id,
                 ["step:extra", "setting:priority"],
                 ctx.user
               )

      # Saved stays as it was, two saves on; the release holds the one
      # between, without the changes.
      {:ok, saved} = Ash.get(Pipeline, changed.id, tenant: ctx.tenant.id, actor: ctx.user)
      assert saved.revision == changed.revision + 2
      assert {saved.before, saved.priority} == {changed.before, 5}

      held = changed.revision + 1
      assert release.selection == %{saved.id => held}
      {:ok, without, _at} = Revisions.fetch_whole(ctx.tenant.id, saved.id, held)
      assert {without.before, without.priority} == {[rewrite.("keep", "2")], live.priority}

      # Again, from what the release holds now; saved still untouched.
      assert {:ok, again} =
               Releases.leave_out(ctx.tenant.id, ready.id, saved.id, ["step:keep"], ctx.user)

      {:ok, held_again, _at} =
        Revisions.fetch_whole(ctx.tenant.id, saved.id, again.selection[saved.id])

      assert held_again.before == [rewrite.("keep", "1")]
      {:ok, still} = Ash.get(Pipeline, changed.id, tenant: ctx.tenant.id, actor: ctx.user)
      assert still.before == changed.before
    end

    test "refuses an activated release and one left empty", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])

      assert {:error, _empty} =
               Releases.change_selection(ctx.tenant.id, ready.id, ctx.user,
                 remove: [ctx.pipeline.id]
               )

      {:ok, active} = Releases.activate(ctx.tenant, ready.id, ctx.user)
      other = create!(ctx.tenant, ctx.user, "Other")

      assert {:error, _activated} =
               Releases.change_selection(ctx.tenant.id, active.id, ctx.user, add: [other.id])

      assert {:ok, %{selection: selection}} = Releases.get(ctx.tenant.id, active.id, ctx.user)
      assert Map.keys(selection) == [ctx.pipeline.id]
    end
  end

  describe "on a tenant with an active compiled version" do
    setup ctx do
      saved = update!(ctx.pipeline, %{priority: 50}, ctx)

      :ok =
        Storage.store_bytecode(
          ctx.tenant.id,
          1,
          :"releases_test_#{ctx.tenant.id}",
          "beam",
          nil,
          %{
            pipeline_revisions: %{ctx.pipeline.id => 1}
          }
        )

      {:ok, _status} = Storage.set_active_version(ctx.tenant.id, 1)
      %{saved: saved}
    end

    defp active_version(ctx) do
      {:ok, status} = Storage.get_compilation_status(ctx.tenant.id)
      status.active_version
    end

    test "turning control on releases what that version runs and keeps it active", ctx do
      turn_on!(ctx)

      assert live!(ctx.tenant.id) == %{ctx.pipeline.id => 1}
      assert active_version(ctx) == 1
      assert {:ok, [_saved_since]} = Releases.unreleased(ctx.tenant.id, ctx.user)
    end

    test "a release takes the tenant off that version at once", ctx do
      turn_on!(ctx)
      {:ok, _release} = release(ctx)

      assert active_version(ctx) == nil
      assert live!(ctx.tenant.id) == %{ctx.saved.id => ctx.saved.revision}
    end

    test "a compile from before a release is not current", ctx do
      turn_on!(ctx)
      old = [%{"id" => ctx.pipeline.id, "revision" => 1}]

      assert Releases.compiled_current?(ctx.tenant.id, old)

      {:ok, _release} = release(ctx)
      refute Releases.compiled_current?(ctx.tenant.id, old)
    end
  end

  describe "the save note" do
    test "says so only under release control", ctx do
      assert PipelineEditorHost.saved_message(:updated, ctx.tenant.id) ==
               PipelineEditorHost.saved_message(:updated)

      turn_on!(ctx)
      assert Releases.save_note(ctx.tenant.id) =~ "not live"
      assert PipelineEditorHost.saved_message(:updated, ctx.tenant.id) =~ "not live"
    end
  end

  # "Pipeline tests and the editor's preview run what is saved" (the user
  # guide): a call in the preview finds the saved callee, though the
  # engine's list, which a call otherwise reads, holds only what is
  # released.
  describe "the editor's preview" do
    defp header_step(value),
      do: %{
        "id" => "mark",
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Callee" => value}}]}
      }

    defp preview(caller, tenant_id) do
      exchange = %{
        id: "019a0000-0000-7000-8000-000000000002",
        tenant_id: tenant_id,
        method: "GET",
        url: "https://#{@host}/orders",
        request_headers: %{},
        request_text_body: nil,
        request_body_size: 0,
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "ok"
      }

      Preview.run(caller, exchange, body_cap: 1_000)
    end

    test "calls the saved callee, never released or changed since", ctx do
      callee =
        create!(ctx.tenant, ctx.user, "Callee", %{
          private: true,
          before: [header_step("released")],
          implementation: []
        })

      call = %{"id" => "call", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}

      caller =
        create!(ctx.tenant, ctx.user, "Caller", %{
          before: [call],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        })

      turn_on!(ctx)
      update!(callee, %{before: [header_step("saved")]}, ctx)
      Cache.clear(ctx.tenant.id)

      # Live, a call finds the released revision.
      {:ok, live} = Releases.live_pipelines(ctx.tenant.id)
      assert [%{"settings" => released}] = Enum.find(live, &(&1.id == callee.id)).before
      assert get_in(released, ["rewrites", Access.at(0), "set", "X-Callee"]) == "released"

      assert preview(caller, ctx.tenant.id).request.after.headers["X-Callee"] == "saved"

      # A pipeline never released is called too.
      new =
        create!(ctx.tenant, ctx.user, "New callee", %{
          private: true,
          before: [header_step("new")],
          implementation: []
        })

      call_new = %{call | "settings" => %{"pipeline_id" => new.id}}
      caller = update!(caller, %{before: [call_new]}, ctx)

      assert CallTargets.fetch(ctx.tenant.id, new.id) == :error
      assert preview(caller, ctx.tenant.id).request.after.headers["X-Callee"] == "new"
    end
  end

  describe "preview traffic" do
    setup ctx do
      tenant = turn_on!(ctx)
      {:ok, token, tenant} = Releases.new_preview_token(tenant, ctx.user)
      candidate = update!(ctx.pipeline, %{priority: 7}, ctx)
      %{tenant: tenant, token: token, candidate: candidate}
    end

    test "a replay's pass works once, with no token, and goes no further", ctx do
      {:ok, tenant} = Releases.revoke_preview_token(ctx.tenant, ctx.user)
      headers = %{Releases.header() => Releases.replay_pass(tenant.id)}

      assert {:candidate, seen} = Releases.preview(request(headers), tenant.id)
      assert seen.headers == %{}

      assert {:live, _request} = Releases.preview(request(headers), tenant.id)
    end

    test "a replay's pass is for its own tenant", ctx do
      other = create_tenant()
      headers = %{Releases.header() => Releases.replay_pass(other.id)}

      assert {:live, seen} = Releases.preview(request(headers), ctx.tenant.id)
      assert seen.headers == %{}
    end

    test "with the token a request runs the candidate, without it the release", ctx do
      assert {:ok, _request, live} = Engine.apply_pipelines(request(), ctx.tenant.id)
      assert applied_revisions(live) == %{ctx.pipeline.id => 1}

      headers = %{"Alternera-Release-Preview" => ctx.token}
      assert {:ok, seen, candidate} = Engine.apply_pipelines(request(headers), ctx.tenant.id)
      assert applied_revisions(candidate) == %{ctx.pipeline.id => ctx.candidate.revision}
      assert seen.headers == %{}
    end

    test "a row is prepared again only when it changed; a cache clear drops them all", ctx do
      headers = %{"Alternera-Release-Preview" => ctx.token}
      key = {ctx.tenant.id, :candidates_prepared}

      assert {:ok, _seen, [_]} = Engine.apply_pipelines(request(headers), ctx.tenant.id)
      assert [{^key, {nil, prepared}}] = :ets.lookup(:pipelines_cache, key)
      assert [{{id, _stamp, _hash} = row, _pipeline}] = Map.to_list(prepared)
      assert id == ctx.pipeline.id

      # The next request takes the prepared form as it is kept.
      :ets.insert(
        :pipelines_cache,
        {key, {nil, Map.update!(prepared, row, &Map.put(&1, :probe, true))}}
      )

      assert {:ok, _seen, [again]} = Engine.apply_pipelines(request(headers), ctx.tenant.id)
      assert Map.get(again, :probe) == true

      # A save is a new row: prepared afresh, and the old one is not kept.
      saved = update!(ctx.candidate, %{priority: 8}, ctx)
      assert {:ok, _seen, [fresh]} = Engine.apply_pipelines(request(headers), ctx.tenant.id)
      assert fresh.revision == saved.revision
      refute Map.has_key?(fresh, :probe)
      assert [{^key, {nil, after_save}}] = :ets.lookup(:pipelines_cache, key)
      assert map_size(after_save) == 1
      refute Map.has_key?(after_save, row)

      Cache.clear(ctx.tenant.id, :test)
      assert :ets.lookup(:pipelines_cache, key) == []
    end

    test "a wrong token gets the release and is removed all the same", ctx do
      headers = %{Releases.header() => "wrong"}
      assert {:live, request} = Releases.preview(request(headers), ctx.tenant.id)
      assert request.headers == %{}
    end

    test "the token is redacted from what is recorded, the tenant's lists or not", ctx do
      scope = DataRedactor.scope(ctx.tenant.id)

      assert DataRedactor.redact_headers(%{Releases.header() => ctx.token}, scope) ==
               %{Releases.header() => DataRedactor.redacted_value()}

      url = "https://a.test/p?#{Releases.query_param()}=#{ctx.token}&keep=1"
      redacted = DataRedactor.redact_url_query(url, scope)
      refute redacted =~ ctx.token
      assert redacted =~ "keep=1"

      params = DataRedactor.redact_query_params(%{Releases.query_param() => ctx.token}, scope)
      assert params == %{Releases.query_param() => DataRedactor.redacted_value()}
    end

    test "the token leaves the URL when it came in the query", ctx do
      query = "a=1&#{Releases.query_param()}=#{ctx.token}&b=2"
      assert {:candidate, request} = Releases.preview(request(%{}, query), ctx.tenant.id)
      assert request.query_string == "a=1&b=2"
      assert request.url == "http://#{@host}/?a=1&b=2"
    end

    test "a Referer on the request's host carries the token, for a page's own files", ctx do
      referer = "http://#{@host}:8443/docs?a=1&#{Releases.query_param()}=#{ctx.token}"

      for headers <- [%{"Referer" => referer}, %{"referer" => referer}] do
        assert {:candidate, request} = Releases.preview(request(headers), ctx.tenant.id)
        assert Map.values(request.headers) == ["http://#{@host}:8443/docs?a=1"]
      end

      only = "http://#{@host}/docs?#{Releases.query_param()}=#{ctx.token}"

      assert {:candidate, request} =
               Releases.preview(request(%{"Referer" => only}), ctx.tenant.id)

      assert request.headers == %{"Referer" => "http://#{@host}/docs"}

      # The request's own token is the one that counts.
      headers = %{Releases.header() => "wrong", "Referer" => only}
      assert {:live, request} = Releases.preview(request(headers), ctx.tenant.id)
      assert request.headers == %{"Referer" => "http://#{@host}/docs"}
    end

    test "a Referer on another host gives no token, and loses it all the same", ctx do
      referer = "https://elsewhere.test/p?#{Releases.query_param()}=#{ctx.token}"

      assert {:live, request} = Releases.preview(request(%{"Referer" => referer}), ctx.tenant.id)
      assert request.headers == %{"Referer" => "https://elsewhere.test/p"}
      assert request.release_token_stripped

      # A Referer without it is left as it came.
      plain = %{"Referer" => "http://#{@host}/docs?a=1"}
      assert {:live, request} = Releases.preview(request(plain), ctx.tenant.id)
      assert request == request(plain)
    end

    test "the token is redacted from a recorded Referer", ctx do
      scope = DataRedactor.scope(ctx.tenant.id)
      referer = "http://#{@host}/docs?#{Releases.query_param()}=#{ctx.token}&keep=1"

      assert %{"Referer" => redacted} =
               DataRedactor.redact_headers(%{"Referer" => referer}, scope)

      refute redacted =~ ctx.token
      assert redacted =~ "keep=1"

      # A name is told in any case (`HeaderUtils.lower?/2`).
      for name <- ["referer", "REFERER"] do
        assert %{^name => redacted} = DataRedactor.redact_headers(%{name => referer}, scope)
        refute redacted =~ ctx.token
      end
    end

    test "every casing of the header comes off", ctx do
      headers = %{"Alternera-Release-Preview" => "one", Releases.header() => "two"}

      assert {:live, request} = Releases.preview(request(headers), ctx.tenant.id)
      assert request.headers == %{}
    end

    test "a query value that is no token comes off the URL too", ctx do
      for pair <- ["#{Releases.query_param()}=%zz", Releases.query_param()] do
        query = "a=1&#{pair}"
        assert {:live, request} = Releases.preview(request(%{}, query), ctx.tenant.id)
        assert request.query_string == "a=1"
        assert request.url == "http://#{@host}/?a=1"
      end
    end

    test "a request that lost its token is never forwarded as received", ctx do
      headers = %{Releases.header() => "wrong"}
      other_host = %{request(headers) | host: "nothing-here.example.com"}

      assert {:transformed, seen, []} = Engine.apply_with_decision(other_host, ctx.tenant.id)
      assert seen.headers == %{}
    end

    test "the decision after the body keeps the answer", ctx do
      headers = %{Releases.header() => ctx.token}
      {:candidate, stripped} = Releases.preview(request(headers), ctx.tenant.id)

      assert {:candidate, _again} = Releases.preview(stripped, ctx.tenant.id)
    end

    test "a token lasts 30 days unless it is revoked", ctx do
      {:ok, _token, tenant} = Releases.new_preview_token(ctx.tenant, ctx.user)

      days = DateTime.diff(tenant.release_preview_expires_at, DateTime.utc_now(), :day)
      assert days in 29..30
    end

    test "an expired token gets the release", ctx do
      {:ok, _token, tenant} = Releases.new_preview_token(ctx.tenant, ctx.user, hours: -1)
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      assert {:live, _request} =
               Releases.preview(request(%{Releases.header() => ctx.token}), ctx.tenant.id)
    end

    test "a revoked token gets the release", ctx do
      {:ok, _tenant} = Releases.revoke_preview_token(ctx.tenant, ctx.user)

      assert {:live, _request} =
               Releases.preview(request(%{Releases.header() => ctx.token}), ctx.tenant.id)
    end

    test "a proxy user on the list gets the candidate", ctx do
      id = Ecto.UUID.generate()
      {:ok, _tenant} = Releases.set_preview_proxy_users(ctx.tenant, [id], ctx.user)

      as_user = Map.put(request(), :auth_info, %{proxy_user_id: id})
      as_other = Map.put(request(), :auth_info, %{proxy_user_id: Ecto.UUID.generate()})

      assert {:candidate, _request} = Releases.preview(as_user, ctx.tenant.id)
      assert {:live, _request} = Releases.preview(as_other, ctx.tenant.id)
    end
  end

  describe "Call steps" do
    test "a live call finds the released callee", ctx do
      turn_on!(ctx)
      update!(ctx.pipeline, %{priority: 7}, ctx)

      assert {:ok, callee} = CallTargets.fetch(ctx.tenant.id, ctx.pipeline.id)
      assert callee.revision == 1
    end

    test "a preview call finds the candidate", ctx do
      turn_on!(ctx)
      saved = update!(ctx.pipeline, %{priority: 7}, ctx)

      {:ok, candidates} = Releases.candidate_pipelines(ctx.tenant.id)
      targets = Releases.call_targets(candidates, ctx.tenant.id)

      assert targets[saved.id].revision == saved.revision
    end
  end

  describe "a deleted tenant" do
    test "leaves no list behind", ctx do
      turn_on!(ctx)
      assert [_pipeline] = Engine.tenant_pipelines(ctx.tenant.id)
      assert [{_key, list_key}] = :ets.lookup(:pipelines_cache, served_key(ctx))

      TenantDeletion.invalidate_caches(ctx.tenant.id, [])

      assert :ets.lookup(:pipelines_cache, served_key(ctx)) == []
      assert :persistent_term.get(list_key, :gone) == :gone
    end

    defp served_key(ctx), do: {ctx.tenant.id, :pipelines_served}
  end

  describe "a pinned revision outlives the pipeline's next save" do
    defp forget_versions(pipeline) do
      Repo.query!("DELETE FROM pipelines_versions WHERE version_source_id = $1", [
        Ecto.UUID.dump!(to_string(pipeline.id))
      ])
    end

    defp live_names(tenant) do
      {:ok, pipelines} = Releases.live_pipelines(tenant.id)
      Enum.map(pipelines, & &1.name)
    end

    test "a pipeline older than its versions gets one when it is pinned", ctx do
      forget_versions(ctx.pipeline)
      turn_on!(ctx)

      update!(ctx.pipeline, %{priority: 7}, ctx)

      assert live_names(ctx.tenant) == ["Released"]
      assert {:ok, [%{priority: 100}]} = Releases.live_pipelines(ctx.tenant.id)
    end

    test "a version that holds only what its save changed is replaced by a whole one", ctx do
      Repo.query!(
        "UPDATE pipelines_versions SET changes = changes - 'name' - 'implementation' " <>
          "WHERE version_source_id = $1",
        [Ecto.UUID.dump!(to_string(ctx.pipeline.id))]
      )

      turn_on!(ctx)
      update!(ctx.pipeline, %{name: "Renamed"}, ctx)

      assert live_names(ctx.tenant) == ["Released"]
    end

    test "a revision no version holds is refused rather than pinned", ctx do
      moved_on = update!(ctx.pipeline, %{priority: 7}, ctx)
      forget_versions(moved_on)

      assert {:error, _logged} =
               Releases.create(ctx.tenant.id, ctx.user,
                 revisions: %{to_string(moved_on.id) => ctx.pipeline.revision}
               )
    end

    test "a node that served no list refuses the request rather than running none", ctx do
      turn_on!(ctx)
      update!(ctx.pipeline, %{priority: 7}, ctx)
      forget_versions(ctx.pipeline)
      assert :error = Releases.live_pipelines(ctx.tenant.id)
      Engine.clear_cache(ctx.tenant.id)
      :ets.delete(:pipelines_cache, served_key(ctx))

      # Pipeline calls read an empty list there; a request is refused.
      assert Engine.tenant_pipelines(ctx.tenant.id) == []

      request = %{
        method: "GET",
        host: "api.example.com",
        path: "/v1",
        url: "http://api.example.com/v1",
        headers: %{"Accept" => "*/*"},
        query_string: "",
        tenant_id: ctx.tenant.id
      }

      assert {:unchanged, tracked, []} = Engine.apply_with_decision(request, ctx.tenant.id)

      assert %{
               status: :error,
               error: %{type: "pipelines_unavailable", status: 503},
               fail_closed_answer: %{status: 503}
             } = tracked.pipeline_result
    end

    test "an unreadable revision keeps the list last served, not none", ctx do
      create!(ctx.tenant, ctx.user, "Other", %{priority: 200})
      turn_on!(ctx)

      assert ["Released", "Other"] == Enum.map(Engine.tenant_pipelines(ctx.tenant.id), & &1.name)

      update!(ctx.pipeline, %{priority: 7}, ctx)
      forget_versions(ctx.pipeline)
      assert :error = Releases.live_pipelines(ctx.tenant.id)
      Engine.clear_cache(ctx.tenant.id)

      assert ["Released", "Other"] == Enum.map(Engine.tenant_pipelines(ctx.tenant.id), & &1.name)
    end
  end

  describe "live_access/1" do
    setup do
      features = Map.new(AlterneraProxy.Licensing.configured_features())

      AlterneraProxy.Licensing.put_test_override(
        :features,
        Map.put(features, :client_auth, true)
      )

      :ok
    end

    defp reread(pipeline, ctx),
      do: Ash.get!(Pipeline, pipeline.id, tenant: ctx.tenant.id, authorize?: false)

    test "the saved block is live while release control is off", ctx do
      updated = update!(ctx.pipeline, %{access_groups: ["partners"]}, ctx)
      assert Releases.live_access(updated) == :saved
    end

    test "a saved block waits for the release, which then makes it live", ctx do
      turn_on!(ctx)
      updated = update!(ctx.pipeline, %{access_groups: ["partners"]}, ctx) |> reread(ctx)

      assert {:revision, 1, %{access_groups: [], access_proxy_users: [], access_scopes: []}} =
               Releases.live_access(updated)

      {:ok, _release} = release(ctx)
      assert Releases.live_access(reread(updated, ctx)) == :saved
    end

    test "a save that leaves the block alone has nothing to say", ctx do
      ctx.pipeline |> update!(%{access_groups: ["partners"]}, ctx)
      turn_on!(ctx)

      updated = ctx.pipeline |> reread(ctx) |> update!(%{priority: 7}, ctx) |> reread(ctx)
      refute updated.revision == updated.released_revision
      assert Releases.live_access(updated) == :saved
    end

    test "a pipeline no release holds says so", ctx do
      turn_on!(ctx)
      fresh = create!(ctx.tenant, ctx.user, "Fresh", %{access_groups: ["ops"]}) |> reread(ctx)
      assert Releases.live_access(fresh) == :not_released
    end
  end
end
