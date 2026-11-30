# frozen_string_literal: true

require_relative "test_helper"

# The tool set an agent has is a value the caller supplies. Handed nothing it is
# the install's defaults; handed a list it is exactly that list, which is what
# lets a tool that exists only for one session reach that session without the
# default registry having to know about it.
class TestToolList < Minitest::Test
  # A tool that lives nowhere in the default registry, standing in for one a
  # session brings with it.
  class ProbeTool < Rubot::Tool
    attr_reader :received

    def name
      "probe"
    end

    def description
      "A tool that is not one of the defaults"
    end

    def execute(arguments)
      @received = arguments
      "probed"
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir
    @workspace = File.join(@tmpdir, "workspace")
    FileUtils.mkdir_p(@workspace)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir) if File.directory?(@tmpdir)
  end

  def build_config(tools: nil)
    data = {
      "agents" => { "defaults" => { "workspace" => @workspace } },
      "models" => [ { "name" => "model-a", "model" => "openai/gpt-4o-mini", "api_key" => "sk-test" } ]
    }
    data["tools"] = tools if tools
    path = File.join(@tmpdir, "config.yml")
    File.write(path, data.to_yaml)
    Rubot::Config.new(path)
  end

  def build_agent(tools: nil, config: build_config)
    Rubot::Agent.new(config: config, session_id: "tool-list", tools: tools)
  end

  # The turn's offered set is what the provider is sent and what a call is
  # checked against, so it is the thing "offered exactly that list" means.
  def test_an_agent_offers_exactly_the_list_it_was_handed
    agent = build_agent(tools: Rubot::Tools::Registry.new(tools: [ ProbeTool.new ]))

    assert_equal [ "probe" ], agent.tool_definitions.map(&:name)
  end

  def test_a_plain_array_is_a_list_too
    agent = build_agent(tools: [ ProbeTool.new ])

    assert_equal [ "probe" ], agent.tool_definitions.map(&:name)
  end

  # No list keeps today's path, which grazes the memory tool onto the defaults
  # when the workspace MEMORY.md is enabled. The defaults are still all there;
  # the caller-supplied path below is the one that must not gain a tool.
  def test_an_agent_with_no_list_offers_the_defaults_unchanged
    agent = build_agent
    offered = agent.tool_definitions.map(&:name)

    assert_equal (Rubot::Tools::Registry.new.names + [ "memory" ]).sort, offered.sort
    assert agent.memory.enabled?
  end

  def test_a_tool_outside_the_registry_receives_the_workspace_and_answers_like_a_builtin
    probe = ProbeTool.new
    build_agent(tools: [ probe ])

    assert_equal @workspace, probe.workspace
    assert probe.writes?, "the base Tool says a tool writes unless it opts out"
    refute probe.dangerous_action?({ "path" => "x" })
  end

  def test_a_config_naming_a_tool_outside_the_list_is_reported_like_an_unknown_name
    error = assert_raises(ArgumentError) do
      build_agent(tools: [ ProbeTool.new ], config: build_config(tools: { "probe" => {}, "missing" => {} }))
    end

    assert_match(/tools names unknown tool\(s\): missing/, error.message)
  end

  def test_a_listed_tool_in_the_config_is_offered
    agent = build_agent(tools: [ ProbeTool.new ], config: build_config(tools: { "probe" => {} }))

    assert_equal [ "probe" ], agent.tool_definitions.map(&:name)
  end
end
