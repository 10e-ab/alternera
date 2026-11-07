defmodule AlterneraProxy.Assistant.PageContextModalTest do
  @moduledoc """
  The open viewer modal in the page context (spec 066): its name and the id
  it shows, both or neither, ids only; the prompt line that names it and,
  where the agent may read traffic, how to read it; and the link to it.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext

  @uuid "019a0b6e-7c1d-7f00-8000-0123456789ab"

  defp prompt(context, data_access),
    do: PageContext.system_prompt(context, data_access: data_access)

  defp trace_context,
    do: PageContext.new(tenant_id: "t", page: :monitor, modal: :trace, modal_id: @uuid)

  describe "new/1" do
    test "keeps the modal and its id" do
      assert %PageContext{modal: :trace, modal_id: @uuid} = trace_context()
    end

    test "drops one without the other" do
      assert %PageContext{modal: nil, modal_id: nil} = PageContext.new(modal: :trace)
      assert %PageContext{modal: nil, modal_id: nil} = PageContext.new(modal_id: @uuid)
    end

    test "drops both when the id is not id-like" do
      for value <- ["a/b", "a b", String.duplicate("a", 81)] do
        assert %PageContext{modal: nil, modal_id: nil} =
                 PageContext.new(modal: :trace, modal_id: value)
      end
    end
  end

  describe "the prompt" do
    test "names the open trace modal and its exchange" do
      for level <- [:config_only, :masked, :unmasked] do
        assert prompt(trace_context(), level) =~
                 "open modal trace (the trace of exchange #{@uuid})."
      end
    end

    test "says how to read the trace where the agent may read traffic" do
      for level <- [:masked, :unmasked] do
        prompt = prompt(trace_context(), level)

        assert prompt =~
                 "Read that exchange with search_http_proxy_logs (id = that value), " <>
                   "then the trace with search_http_proxy_logs (trace_id = its trace_id)."
      end
    end

    test "at Configuration only it names the modal and no tool" do
      refute prompt(trace_context(), :config_only) =~ "Read that exchange"
    end

    test "a selected exchange names get_pipeline_text as the way in, where traffic may be read" do
      context = PageContext.new(tenant_id: "t", page: :monitor, exchange_id: @uuid)

      for level <- [:masked, :unmasked] do
        assert prompt(context, level) =~
                 "call get_pipeline_text with exchange_id (that value) first"
      end

      refute prompt(context, :config_only) =~ "get_pipeline_text with exchange_id"
    end

    test "without an open modal nothing is said about one" do
      refute prompt(PageContext.new(tenant_id: "t", page: :monitor), :masked) =~ "open modal"
    end
  end

  describe "the other viewer modals" do
    defp line(modal, level),
      do:
        PageContext.new(tenant_id: "t", modal: modal, modal_id: @uuid)
        |> prompt(level)
        |> String.split("\n")
        |> hd()

    test "each is named with what its id is" do
      assert line(:pipeline_executions, :masked) =~
               "open modal pipeline executions (those of exchange #{@uuid})."

      assert line(:test_execution, :masked) =~ "open modal test execution #{@uuid}."
      assert line(:test_history, :masked) =~ "open modal version history (of test #{@uuid})."

      assert line(:certificate, :masked) =~
               "open modal certificate details (certificate #{@uuid})."

      assert line(:ca_certificate, :masked) =~
               "open modal upstream CA certificate details (CA certificate #{@uuid})."
    end

    test "the exchange of pipeline executions is read only where traffic may be" do
      assert line(:pipeline_executions, :unmasked) =~
               "Read that exchange with search_http_proxy_logs (id = that value)."

      refute line(:pipeline_executions, :config_only) =~ "search_http_proxy_logs"
    end

    test "configuration is read with its tool at every level" do
      for level <- [:config_only, :masked, :unmasked] do
        assert line(:test_history, level) =~ "list_test_versions (test_id = that value)"
        assert line(:certificate, level) =~ "get_tenant_certificate (certificate_id = that value)"
        assert line(:ca_certificate, level) =~ "list_upstream_ca_certs lists it"
      end
    end

    test "a test execution names no tool: none reads one by id" do
      refute line(:test_execution, :unmasked) =~ "Read"
    end
  end

  describe "the trace link" do
    test "is offered where traffic may be read" do
      for level <- [:masked, :unmasked] do
        assert prompt(PageContext.new(tenant_id: "t"), level) =~
                 "app:/monitor?monitor_tab=http&trace=<exchange id>"
      end
    end

    test "is not offered at Configuration only" do
      refute prompt(PageContext.new(tenant_id: "t"), :config_only) =~ "trace=<exchange id>"
    end
  end
end
