defmodule Alternera.Assistant.ToolScopeTest do
  use ExUnit.Case, async: true

  alias Alternera.Assistant.AutoApprove
  alias Alternera.Assistant.RequestWork
  alias Alternera.Assistant.ToolScope

  @tools Alternera.Mcp |> AshAi.Info.tools() |> Enum.map(&{&1.name, &1.resource})
  @names Enum.map(@tools, &elem(&1, 0))

  defp lists,
    do: [ToolScope.offered(), ToolScope.traffic_tools(), ToolScope.never_for_assistant()]

  test "every listed tool is a declared tool" do
    for tool <- List.flatten(lists()) do
      assert tool in @names, "#{tool} is not a declared MCP tool"
    end
  end

  test "the lists do not overlap" do
    all = List.flatten(lists())
    assert all -- Enum.uniq(all) == []
  end

  test "every declared tool is classified: offered, traffic or never" do
    unclassified = (@names -- [:assistant_permission]) -- List.flatten(lists())

    assert unclassified == [],
           "put these in ToolScope's offered, traffic or never list " <>
             "(until then a conversation key does not get them): #{inspect(unclassified)}"
  end

  # Names that delete, purge or change tenant settings: such a tool, once
  # offered, must be on the explicit card list.
  # Plus every create or update of a pipeline, test or variable: those take
  # effect on live traffic once saved. A request's draft of a pipeline does
  # not: `create_pipeline_draft` asks only for its `without_plan`.
  @card_pattern ~r/^(delete|remove|purge|destroy|drop|wipe|clear|reset|activate|deactivate)_|^update_tenant_|^(create|update)_(pipeline(?!_draft$)|test|variable)/

  test "every card tool is in exactly one group, and the groups are AutoApprove's" do
    grouped = Enum.flat_map(ToolScope.card_groups(), &elem(&1, 1))
    assert grouped -- Enum.uniq(grouped) == [], "a card tool is in two groups"
    assert Enum.sort(grouped) == Enum.sort(ToolScope.needs_card())

    assert Keyword.keys(ToolScope.card_groups()) ==
             AutoApprove.groups()

    assert ToolScope.card_group(:delete_pipeline) == :deletes
    assert ToolScope.card_group(:update_tenant_basic) == :settings
    assert ToolScope.card_group(:create_reverse_site) == :trust
    assert ToolScope.card_group(:create_trusted_issuer) == :trust
    assert ToolScope.card_group(:run_pipeline_step) == :outbound
    assert ToolScope.card_group(:save_pipeline_text) == :writes
    assert ToolScope.card_group(:list_pipelines) == nil
  end

  test "every offered delete-like or tenant settings tool needs a card; the rest is pre-approved" do
    offered = ToolScope.offered() ++ ToolScope.traffic_tools()

    for tool <- offered do
      if Regex.match?(@card_pattern, Atom.to_string(tool)) do
        assert tool in ToolScope.needs_card(), "#{tool} should ask first: add it to @needs_card"
        refute tool in ToolScope.pre_approved()
      else
        assert tool in ToolScope.pre_approved() or tool in ToolScope.needs_card() or
                 tool in ToolScope.asks_by_argument()
      end
    end

    assert ToolScope.needs_card() -- offered == [], "every card tool is an offered tool"

    for tool <- [
          :create_upstream_ca_cert,
          :create_proxy_client_cert,
          :upload_server_certificate,
          :create_reverse_site,
          :create_trusted_issuer,
          :create_usage_plan,
          :create_client_jwt_subject,
          :set_auth_profile_token,
          :create_auth_profile,
          :update_auth_profile,
          :save_pipeline_text,
          :commit_editing_session,
          :run_scenario,
          :run_pipeline_step,
          :create_test,
          :update_test,
          :create_variable,
          :update_variable,
          :create_test_from_exchange,
          :create_pipeline_from_exchange,
          :apply_review_verdict
        ] do
      assert tool in ToolScope.needs_card()
    end

    assert :delete_pipeline in ToolScope.needs_card()
    assert :update_tenant_basic in ToolScope.needs_card()
    assert :check_pipeline_text in ToolScope.pre_approved()

    # What the request's rule may ask about never runs unasked.
    guarded = [:create_pipeline_draft | Enum.map(RequestWork.guarded_tools(), &String.to_atom/1)]
    assert Enum.filter(guarded, &(&1 in ToolScope.pre_approved())) == []
    assert :propose_review_verdict in ToolScope.pre_approved()
    assert :get_review_item in ToolScope.traffic_tools()
  end

  # Text the agent read may ask for these: each can put words of the
  # agent's in a mail, name who gets it, or stop the tenant's TLS.
  test "a tool that ends in a mail to someone asks first, each time" do
    for tool <- [
          :raise_alert,
          :update_alert,
          :add_message,
          :create_person,
          :update_person,
          :set_person_part
        ] do
      assert ToolScope.card_group(tool) == :outbound, "#{tool} runs without a card"
      refute tool in ToolScope.pre_approved()
    end

    assert ToolScope.card_group(:block_certificate_for_tenant) == :trust
  end

  test "a tool nobody classified is not offered to a conversation key, at any level" do
    for level <- [:config_only, :masked, :unmasked] do
      assert ToolScope.narrow([:brand_new_tool, :list_pipelines], %{conversation_id: "c"}, level) ==
               [:list_pipelines]
    end
  end

  # What a tool's action puts into its result when it hands out a secret
  # it just minted: a client's password, a generated private key.
  @secret_markers ~r/plaintext_password|private_key_pem/

  test "every tool whose action can return a minted secret is never offered" do
    returning_secrets =
      for tool <- AshAi.Info.tools(Alternera.Mcp),
          block = action_source(tool.resource, tool.action),
          Regex.match?(@secret_markers, block),
          do: tool.name

    # The scan finds the known ones, so it reads the right blocks.
    assert :create_client in returning_secrets
    assert :generate_proxy_client_cert in returning_secrets

    assert returning_secrets -- ToolScope.never_for_assistant() == [],
           "these tools can return a minted secret; add them to ToolScope's never list"
  end

  # The source of one `action :name` block of a tools module, up to the
  # next action or the end of the actions block.
  defp action_source(resource, action) do
    source = resource.__info__(:compile)[:source] |> to_string() |> File.read!()

    case String.split(source, ~r/\n    action :#{action}[ ,]/, parts: 2) do
      [_before, rest] -> rest |> String.split(~r/\n    action :|\n  end\n/, parts: 2) |> hd()
      [_whole] -> nil
    end
  end

  test "an ordinary key keeps every tool but the assistant's own" do
    expected = @names -- [:assistant_permission, :propose_form_values, :propose_picture]
    assert :assistant_permission in @names
    assert :propose_form_values in @names
    assert :propose_picture in @names

    assert ToolScope.own_tools() == [
             :assistant_permission,
             :propose_form_values,
             :propose_picture
           ]

    assert ToolScope.narrow(@names, %{conversation_id: nil}, :config_only) == expected
    assert ToolScope.narrow(@names, nil, :config_only) == expected
  end

  test "a conversation key keeps the permission prompt and the proposals" do
    narrowed = ToolScope.narrow(@names, %{conversation_id: Ecto.UUID.generate()}, :config_only)

    assert :assistant_permission in narrowed
    assert :propose_form_values in narrowed
    assert :propose_picture in narrowed
  end

  test "the proposals run without a card: they write nothing" do
    for tool <- [:propose_form_values, :propose_picture] do
      assert tool in ToolScope.pre_approved()
      refute tool in ToolScope.needs_card()
      refute ToolScope.write_tool?("mcp__alternera__#{tool}")
    end
  end

  test "config_only drops traffic and the never list" do
    narrowed = ToolScope.narrow(@names, %{conversation_id: Ecto.UUID.generate()}, :config_only)

    refute :search_http_proxy_logs in narrowed
    refute :fetch_auth_profile_token in narrowed
    refute :regenerate_client in narrowed
    assert :list_pipelines in narrowed
    assert :join_editing_session in narrowed
  end

  test "masked and unmasked keep traffic, never the never list" do
    for level <- [:masked, :unmasked] do
      narrowed = ToolScope.narrow(@names, %{conversation_id: Ecto.UUID.generate()}, level)
      assert :search_http_proxy_logs in narrowed
      refute :fetch_auth_profile_token in narrowed
      refute :export_all in narrowed
    end
  end

  describe "write_tool?/1" do
    test "a tool that only reads is not a write; any other is" do
      for read <- ~w(list_pipelines get_pipeline search_http_proxy_logs query_resource_records
                     check_pipeline_text describe_pipelines preview_pipeline) do
        refute ToolScope.write_tool?(read), read
      end

      for write <- ~w(create_resource_record update_pipeline delete_pipeline save_pipeline_text
                      activate_pipeline_release run_pipeline_tests
                      check_pipeline_test_staleness fetch_auth_profile_token) do
        assert ToolScope.write_tool?(write), write
      end
    end

    test "takes the MCP server's prefix and an atom; the agent's own and built-in tools are not writes" do
      assert ToolScope.write_tool?("mcp__alternera__create_saved_search")
      refute ToolScope.write_tool?("mcp__alternera__list_saved_searches")
      assert ToolScope.write_tool?(:update_pipeline)
      refute ToolScope.write_tool?("mcp__alternera__propose_form_values")
      refute ToolScope.write_tool?("mcp__alternera__run_resource_calculation")
      refute ToolScope.write_tool?("Read")
      refute ToolScope.write_tool?(nil)
    end
  end
end
