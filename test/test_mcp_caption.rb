# frozen_string_literal: true

require_relative "test_helper"

# How an MCP call reads in the timeline (ticket 07): the server that answered
# and the tool it ran, rather than the sanitized name the model was handed.
class TestMcpCaption < Minitest::Test
  def test_an_mcp_call_reads_as_server_and_tool
    assert_equal "github: create_issue", Rubot::ToolCaption.caption("mcp__github__create_issue", {})
  end

  # A name that does not split into a server and a tool is still shown: an
  # unreadable row would be worse than a sanitized one.
  def test_a_name_that_does_not_split_falls_back_to_the_offered_name
    assert_equal "mcp__github", Rubot::ToolCaption.caption("mcp__github", {})
  end

  def test_a_builtin_tool_is_unchanged
    assert_equal Rubot::I18n.t("tool.notify"), Rubot::ToolCaption.caption("notify", {})
  end

  # The row no longer carries the name, so the hover still has to.
  def test_the_tooltip_keeps_the_name_the_model_was_shown
    assert_includes Rubot::ToolCaption.tooltip("mcp__github__create_issue", {}),
                    "mcp__github__create_issue"
  end

  # A name the server published with a dot had to be sanitized to be offered, so
  # the caption cannot recover it by parsing. The definition that was read for
  # the page still knows it (review B4).
  def test_a_sanitized_name_reads_as_the_published_one_when_the_definition_is_known
    definition = Rubot::Mcp::Definition.new(
      name: "github",
      catalog: [ { "name" => "create.issue", "description" => "", "input_schema" => { "type" => "object" } } ]
    )
    Rubot::Mcp::Labels.remember([ definition ])

    assert_equal "github: create.issue", Rubot::ToolCaption.caption("mcp__github__create_issue", {})
  ensure
    Rubot::Mcp::Labels.clear
  end

  # Nothing registered for it: the offered name is still truer than nothing.
  def test_an_unknown_mcp_name_falls_back_to_the_offered_name
    Rubot::Mcp::Labels.clear

    assert_equal "github: create_issue", Rubot::ToolCaption.caption("mcp__github__create_issue", {})
  end
end
