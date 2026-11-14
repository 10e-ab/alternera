defmodule AlterneraProxy.Pipelines.PreviewCalledDraftsTest do
  @moduledoc """
  The preview's `:called_drafts`: a call to a pipeline given there runs
  that draft instead of the saved pipeline, at any depth and on both sides
  of the exchange; a call to one not given runs the saved pipeline, as
  before (the Workbench passes the drafts of the pipeline editors open
  beside the previewed one).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp exchange(tenant) do
    %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: tenant,
      method: "GET",
      url: "https://api.example.com/orders",
      request_headers: %{},
      request_text_body: nil,
      request_body_size: 0,
      status_code: 200,
      response_headers: %{"content-type" => "text/plain"},
      response_text_body: "ok"
    }
  end

  # A pipeline as the cache holds it (and as the editor's preview map
  # shapes it): the same steps in Before and After, so a call runs them on
  # either side.
  defp callee(tenant, id, steps) do
    %{
      id: id,
      name: "name-of-" <> id,
      tenant_id: tenant,
      before: steps,
      after: steps,
      implementation: [],
      on_error: []
    }
  end

  defp set_header(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp call(target), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => target}}

  defp caller(tenant, :request, steps) do
    %{
      id: "caller",
      name: "caller",
      tenant_id: tenant,
      host_pattern: "api.example.com",
      conditions: [],
      before: steps,
      implementation: [],
      after: [],
      on_error: []
    }
  end

  # In the shape before the sections, as the preview reads it too: the
  # steps after a Continue, on the recorded response.
  defp caller(tenant, :response, steps) do
    %{
      id: "caller",
      name: "caller",
      tenant_id: tenant,
      host_pattern: "api.example.com",
      conditions: [],
      on_receive: [],
      on_send: steps,
      continue: true
    }
  end

  defp run(pipeline, tenant, opts \\ []),
    do: Preview.run(pipeline, exchange(tenant), Keyword.merge([body_cap: 1_000], opts))

  test "a call runs the saved pipeline without a draft, the draft with one", %{tenant: tenant} do
    saved = callee(tenant, "b", [set_header("X-B", "saved")])
    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [saved]})
    a = caller(tenant, :request, [call("b")])

    assert run(a, tenant).request.after.headers["X-B"] == "saved"

    draft = callee(tenant, "b", [set_header("X-B", "draft")])
    result = run(a, tenant, called_drafts: %{"b" => draft})

    assert result.request.after.headers["X-B"] == "draft"
    # The drafts ride the message, never the request the preview shows.
    refute Map.has_key?(result.request.after, :pipeline_called_drafts)
  end

  test "a draft is found by its name too, as a call by name finds it", %{tenant: tenant} do
    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee(tenant, "b", [])]})
    a = caller(tenant, :request, [call("name-of-b")])
    draft = callee(tenant, "b", [set_header("X-B", "draft")])

    assert run(a, tenant, called_drafts: %{"b" => draft}).request.after.headers["X-B"] ==
             "draft"
  end

  test "a draft of a pipeline not called changes nothing", %{tenant: tenant} do
    :ets.insert(
      :pipelines_cache,
      {{tenant, :pipelines}, [callee(tenant, "b", [set_header("X-B", "saved")])]}
    )

    a = caller(tenant, :request, [call("b")])
    other = callee(tenant, "c", [set_header("X-B", "other")])

    assert run(a, tenant, called_drafts: %{"c" => other}).request.after.headers["X-B"] ==
             "saved"
  end

  test "nested calls take every draft given, at any depth", %{tenant: tenant} do
    saved_b = callee(tenant, "b", [call("c")])
    saved_c = callee(tenant, "c", [set_header("X-C", "saved")])
    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [saved_b, saved_c]})
    a = caller(tenant, :request, [call("b")])

    draft_b = callee(tenant, "b", [set_header("X-B", "draft"), call("c")])
    draft_c = callee(tenant, "c", [set_header("X-C", "draft")])

    both = run(a, tenant, called_drafts: %{"b" => draft_b, "c" => draft_c})
    assert both.request.after.headers["X-B"] == "draft"
    assert both.request.after.headers["X-C"] == "draft"

    # Only C's draft: the saved B calls it.
    only_c = run(a, tenant, called_drafts: %{"c" => draft_c})
    refute Map.has_key?(only_c.request.after.headers, "X-B")
    assert only_c.request.after.headers["X-C"] == "draft"
  end

  test "a call on the response side takes the draft too", %{tenant: tenant} do
    :ets.insert(
      :pipelines_cache,
      {{tenant, :pipelines}, [callee(tenant, "b", [set_header("X-B", "saved")])]}
    )

    a = caller(tenant, :response, [call("b")])
    draft = callee(tenant, "b", [set_header("X-B", "draft")])

    assert run(a, tenant).response.after.headers["X-B"] == "saved"

    assert run(a, tenant, called_drafts: %{"b" => draft}).response.after.headers["X-B"] ==
             "draft"
  end

  test "a draft whose step runs in the request body phase answers the call", %{tenant: tenant} do
    # The callee only as a draft: the phase checks find it there too, so
    # the caller's request side asks for the body phase and its
    # Implementation answers with what the call returned.
    :ets.insert(:pipelines_cache, {{tenant, :pipelines}, []})

    script = %{
      "id" => "greet",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => ~s(return "hi")}
    }

    draft = %{callee(tenant, "b", []) | implementation: [script]}

    a = %{
      caller(tenant, :request, [])
      | implementation: [
          %{
            "id" => "callit",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => "b",
              "targets" => [%{"output" => "body", "to" => %{"in" => "response_body"}}]
            }
          }
        ]
    }

    posted = %{
      exchange(tenant)
      | method: "POST",
        request_headers: %{"content-type" => "text/plain"},
        request_text_body: "x=1",
        request_body_size: 3
    }

    result =
      Preview.run(a, posted,
        body_cap: 1_000,
        body_transformations_enabled: true,
        called_drafts: %{"b" => draft}
      )

    assert result.response.after.status == 200, inspect(result.response)
    assert result.bodies.response.after == "hi", inspect(result.bodies)
  end

  describe "a wrapper's draft on the way out" do
    # A wrapper: a Continue, and an After that sets a header.
    defp wrapper(tenant, value) do
      %{
        id: "w",
        name: "wrapper",
        tenant_id: tenant,
        host_pattern: "api.example.com",
        conditions: [],
        before: [],
        implementation: [%{"id" => "continue", "type" => "continue"}],
        after: [set_header("request-id", value)],
        on_error: []
      }
    end

    defp endpoint(tenant) do
      %{
        id: "e",
        name: "endpoint",
        tenant_id: tenant,
        host_pattern: "api.example.com",
        conditions: [],
        before: [],
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "ok"}
          }
        ],
        after: [],
        on_error: []
      }
    end

    test "runs the saved wrapper without a draft, the draft with one", %{tenant: tenant} do
      saved = wrapper(tenant, "saved")
      e = endpoint(tenant)

      assert run(e, tenant, outer: [saved]).way_out.response.after.headers["request-id"] ==
               "saved"

      draft = Map.put(wrapper(tenant, "draft"), :name, "wrapper, unsaved")
      result = run(e, tenant, outer: [saved], called_drafts: %{"w" => draft})

      assert result.way_out.response.after.headers["request-id"] == "draft"
      assert [%{id: "w", name: "wrapper, unsaved", draft?: true}] = result.way_out.pipelines
    end

    test "a disabled wrapper stays out, draft or not", %{tenant: tenant} do
      saved = Map.put(wrapper(tenant, "saved"), :enabled, false)
      draft = wrapper(tenant, "draft")

      assert run(endpoint(tenant), tenant, outer: [saved], called_drafts: %{"w" => draft}).way_out ==
               nil
    end
  end
end
