defmodule AlterneraProxy.Pipelines.ResponsesTest do
  @moduledoc """
  What a pipeline may answer (`Pipelines.Responses`): its steps' statuses
  (`responses/1`, the refusals of a step that skips to After), the steps
  whose status only the run knows, the pivot, the statuses of errors
  nothing answers; the pipelines around it; the proxy's own answers from
  the reverse sites its host matches, its access block and the tenant's
  outage policy.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Raises
  alias AlterneraProxy.Pipelines.Responses
  alias AlterneraProxy.Plugins.Fail
  alias AlterneraProxy.Plugins.Respond
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.TestHelpers

  defp step(id, plugin, settings \\ %{}, extra \\ %{}),
    do: Map.merge(%{"id" => id, "plugin" => plugin, "settings" => settings}, extra)

  defp statuses(responses),
    do: Map.new(responses.answers, &{&1.status, Enum.map(&1.from, fn from -> from.id end)})

  defp errors(responses), do: Map.new(responses.errors, &{&1.status, &1.types})

  describe "of/1" do
    test "lists each status its steps answer with, in every section, with where" do
      responses =
        Responses.of(%{
          "before" => [
            step("not-found", "respond", %{"status" => 404}),
            step("limit", "rate_limit", %{
              "requests" => 1,
              "per_seconds" => 1,
              "on_refusal" => "skip_to_after"
            })
          ],
          "implementation" => [step("ok", "respond", %{"body" => "{}"})],
          "after" => [step("replace", "respond", %{"status" => "503"})],
          "on_error" => [step("answer", "respond", %{"status" => 500})]
        })

      assert statuses(responses) == %{
               "200" => ["ok"],
               "404" => ["not-found"],
               "429" => ["limit"],
               "500" => ["answer"],
               "503" => ["replace"]
             }

      assert Enum.map(responses.answers, & &1.status) == ~w(200 404 429 500 503)

      assert [%{section: "before", path: "before/0", plugin: "respond"}] =
               hd(Enum.filter(responses.answers, &(&1.status == "404"))).from

      assert responses.pivot == nil
      assert responses.on_error_answers?
    end

    test "a refusal that fails the step is an error, not an answer" do
      responses =
        Responses.of(%{
          "before" => [step("limit", "rate_limit", %{"requests" => 1, "per_seconds" => 1})],
          "implementation" => [step("upstream", "upstream")]
        })

      assert responses.answers == []
      assert "rate_limited" in errors(responses)["429"]
    end

    test "a status only the run knows: a template, a script, a To row to the status" do
      responses =
        Responses.of(%{
          "implementation" => [
            step("echo", "respond", %{"status" => "${error.status}"}),
            step("set", "set", %{
              "value" => "201",
              "targets" => [%{"to" => %{"in" => "response_status"}}]
            })
          ],
          "after" => [
            step("script", "script", %{
              "direction" => "response",
              "source" => "outputs.status = 418 -- teapot\n-- outputs.status = 999\nreturn 'x'"
            })
          ]
        })

      assert Enum.map(responses.run_time, & &1.id) == ~w(echo set script)
      assert statuses(responses) == %{"418" => ["script"]}
    end

    test "the pivot, and what an error nothing answers gets" do
      responses =
        Responses.of(%{
          "before" => [step("no-route", "fail", %{"type" => "no_route", "status" => 404})],
          "implementation" => [step("upstream", "upstream")],
          "deadline_ms" => 5_000
        })

      assert responses.pivot == :upstream
      refute responses.on_error_answers?
      errors = errors(responses)
      assert errors["404"] == ["no_route"]
      assert "connection" in errors["502"]
      assert "deadline" in errors["504"]
      assert "timeout" in errors["504"]
      assert "crashed" in errors["500"]

      assert Responses.of(%{"implementation" => [%{"id" => "next", "type" => "continue"}]}).pivot ==
               :continue
    end

    test "disabled steps and what a disabled container holds answer nothing" do
      responses =
        Responses.of(%{
          "before" => [
            step("off", "respond", %{"status" => 403}, %{"enabled" => false}),
            %{
              "type" => "try",
              "enabled" => false,
              "steps" => [step("inside", "respond", %{"status" => 401})],
              "catches" => []
            }
          ],
          "implementation" => [step("ok", "respond")]
        })

      assert statuses(responses) == %{"200" => ["ok"]}
    end

    test "a step that holds a body adds body_too_large unless over_limit bypasses" do
      pipeline = %{
        "implementation" => [%{"id" => "upstream", "type" => "upstream"}],
        "after" => [
          step("shape", "transform", %{"actions" => [%{"action" => "append", "value" => "!"}]})
        ]
      }

      assert errors(Responses.of(pipeline))["413 for a request body, else 502"] ==
               ["body_too_large"]

      bypass = errors(Responses.of(Map.put(pipeline, "over_limit", "bypass")))
      refute Map.has_key?(bypass, "413 for a request body, else 502")

      # The proxy may have no memory to spare for it either way.
      assert bypass["503 for a request, else 502"] == ["memory_limit"]
      assert errors(Responses.of(pipeline))["503 for a request, else 502"] == ["memory_limit"]
    end

    test "a pipeline with no step that holds a body lists no memory_limit" do
      pipeline = %{"implementation" => [%{"id" => "upstream", "type" => "upstream"}]}
      refute Map.has_key?(errors(Responses.of(pipeline)), "503 for a request, else 502")
    end
  end

  describe "of/3 with a tenant" do
    # A step naming an API definition is prepared from the tenant's
    # definitions, so an editor's draft, which carries no tenant, is given it.
    setup do
      tenant = TestHelpers.create_tenant()

      user =
        TestHelpers.create_user(%{
          email: "responses-#{System.unique_integer([:positive])}@example.com",
          current_tenant_id: tenant.id,
          role: :tenant_admin
        })

      {:ok, _definition} =
        ApiDefinition.create(
          %{
            tenant_id: tenant.id,
            name: "Shop",
            namespace: "shop",
            hosts: ["responses.example.com"],
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Shop", "version" => "1"},
              "paths" => %{}
            }
          },
          actor: user,
          tenant: tenant.id
        )

      draft = %{
        "before" => [step("check", "validate_api", %{"api_definition" => "Shop"})],
        "implementation" => [%{"id" => "upstream", "type" => "upstream"}]
      }

      {:ok, tenant: tenant, draft: draft}
    end

    test "a draft's API-definition step holds a body: body_too_large, nothing logged", ctx do
      log =
        capture_log(fn ->
          assert errors(Responses.of(ctx.draft, nil, ctx.tenant.id))[
                   "413 for a request body, else 502"
                 ] == ["body_too_large"]
        end)

      refute log =~ "no tenant to read API definition"
    end

    test "a stored pipeline's own tenant serves", ctx do
      pipeline = Map.put(ctx.draft, :tenant_id, ctx.tenant.id)

      log =
        capture_log(fn ->
          assert errors(Responses.of(pipeline))["413 for a request body, else 502"] ==
                   ["body_too_large"]
        end)

      refute log =~ "no tenant to read API definition"
    end
  end

  describe "plugins' responses/1" do
    test "Respond, Fail, Script" do
      assert Respond.responses(%{}) == [200]
      assert Respond.responses(%{"status" => "${var.s}"}) == [:others]
      assert Fail.responses(%{"status" => 404}) == []
      # A script that writes no response answers nothing.
      assert Script.responses(%{
               "source" => "outputs.status = 404",
               "target" => %{"in" => "vars"}
             }) ==
               []

      # A `--` inside a string starts no comment; a comment's status is none.
      source =
        "local s = \"a--b\"; outputs.status = 418\n-- outputs.status = 999\n" <>
          "--[[ outputs.status = 998 ]] local t = [[ -- ]] outputs.status = 201"

      assert Script.responses(%{"source" => source}) == [201, 418, :others]
    end
  end

  describe "the errors list's refusal statuses" do
    test "a refusal a plugin declares shows its own status" do
      types =
        %{"before" => [step("limit", "rate_limit", %{"requests" => 1, "per_seconds" => 1})]}
        |> Raises.of()
        |> Map.fetch!(:types)

      assert [%{type: "rate_limited", status: "429"}] = types
    end

    test "a plain entry does not hide the status another entry declares for the type" do
      entries = [{"twice", nil}, {"other", nil}, {"twice", 409}]
      assert Raises.declared_first(entries) == [{"twice", 409}, {"other", nil}]
    end

    test "a type declared with several statuses keeps each" do
      entries = [{"v", nil}, {"v", 404}, {"other", nil}, {"v", 400}, {"v", 404}]
      assert Raises.declared_first(entries) == [{"v", 404}, {"v", 400}, {"other", nil}]
    end

    test "a request check lists every status a mismatch answers, a response check 502" do
      validation = fn section, plugin, settings ->
        %{section => [step("check", plugin, settings)]}
        |> Raises.of()
        |> Map.fetch!(:types)
        |> Enum.find(&(&1.type == "validation"))
      end

      api = %{"api_definition" => "D"}

      assert %{status: "400 or 404 or 405"} =
               validation.("before", "validate_api", Map.put(api, "direction", "request"))

      assert %{status: "502"} =
               validation.("after", "validate_api", Map.put(api, "direction", "response"))

      assert %{status: "400"} =
               validation.("before", "validate", %{"direction" => "request", "schema" => %{}})
    end
  end

  describe "around/2 and proxy/2" do
    setup do
      {:ok, tenant: TestHelpers.create_tenant()}
    end

    defp pipeline(tenant, attrs) do
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "responses #{System.unique_integer([:positive])}",
            priority: 100
          },
          attrs
        ),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)
    end

    test "a wrapper's own answers, classed", %{tenant: tenant} do
      host = "responses-#{tenant.id}.example.com"

      wrapper =
        pipeline(tenant, %{
          name: "gate",
          host_pattern: host,
          priority: 10,
          before: [step("deny", "respond", %{"status" => 401})],
          implementation: [%{"id" => "next", "type" => "continue"}]
        })

      endpoint =
        pipeline(tenant, %{
          host_pattern: host,
          implementation: [step("ok", "respond")]
        })

      assert [%{id: id, name: "gate", class: :matches, responses: responses}] =
               Responses.around(endpoint, [wrapper])

      assert id == to_string(wrapper.id)
      assert statuses(responses) == %{"401" => ["deny"]}
    end

    test "the proxy's answers: both doors, a signing site, an answer-only site, the access block",
         %{tenant: tenant} do
      host = "proxy-#{tenant.id}.example.com"

      forward =
        pipeline(tenant, %{
          host_pattern: host,
          implementation: [%{"id" => "up", "type" => "upstream"}]
        })

      assert forward |> Responses.proxy(tenant.id) |> Enum.map(& &1.status) == ~w(407 429)

      site =
        ReverseProxyTestHelpers.create_reverse_site!(tenant,
          name: "Shop",
          hostname: host,
          upstream_port: 9
        )

      # An open site adds nothing; the forward door still takes the host.
      assert forward |> Responses.proxy(tenant.id) |> Enum.map(& &1.status) == ~w(407 429)

      Repo.query!("UPDATE reverse_sites SET sign_in = 'required' WHERE id = $1", [
        Ecto.UUID.dump!(site.id)
      ])

      answers = Responses.proxy(forward, tenant.id)
      assert Enum.map(answers, & &1.status) == ~w(401 403 407 429 429 429)
      assert hd(answers).reason =~ "Shop"

      answer_host = "answer-#{tenant.id}.example.com"

      ReverseProxyTestHelpers.create_reverse_site!(tenant,
        hostname: answer_host,
        answer_only: true
      )

      wrapper =
        pipeline(tenant, %{
          host_pattern: answer_host,
          access_groups: ["staff"],
          implementation: [%{"id" => "next", "type" => "continue"}]
        })

      assert wrapper |> Responses.proxy(tenant.id) |> Enum.map(& &1.status) == ~w(403 404 407 429)

      answering =
        pipeline(tenant, %{host_pattern: answer_host, implementation: [step("ok", "respond")]})

      assert answering |> Responses.proxy(tenant.id) |> Enum.map(& &1.status) == ~w(407 429)

      # A catch-all pattern takes every site's hosts.
      catch_all =
        pipeline(tenant, %{
          host_pattern: "*",
          implementation: [%{"id" => "up", "type" => "upstream"}]
        })

      assert "401" in Enum.map(Responses.proxy(catch_all, tenant.id), & &1.status)
    end

    test "a disabled site answers 421 to everything and adds nothing", %{tenant: tenant} do
      host = "disabled-#{tenant.id}.example.com"

      site =
        ReverseProxyTestHelpers.create_reverse_site!(tenant, hostname: host, answer_only: true)

      Repo.query!(
        "UPDATE reverse_sites SET enabled = false, sign_in = 'required' WHERE id = $1",
        [
          Ecto.UUID.dump!(site.id)
        ]
      )

      wrapper =
        pipeline(tenant, %{
          host_pattern: host,
          implementation: [%{"id" => "next", "type" => "continue"}]
        })

      assert wrapper |> Responses.proxy(tenant.id) |> Enum.map(& &1.status) == ~w(407 429)
    end
  end
end
