# frozen_string_literal: true

require_relative "test_helper"

# Borrowing tools from an MCP server (ticket 02): a definition whose stored
# catalog is offered to the model under `mcp__<server>__<tool>`, and a real
# connection opened only when one of those tools is called.
#
# The server is a fixture that speaks the protocol over stdio (see
# test/fixtures/mcp/fake_stdio_server.rb); the SDK is never stubbed, so these
# tests exercise the same handshake, pagination and call path a real server
# would.
class TestMcpStdio < Minitest::Test
  FIXTURE = File.expand_path("fixtures/mcp/fake_stdio_server.rb", __dir__)

  # A provider that answers with a fixed script, one response per round, and
  # keeps the last request so a test can read what the model was shown.
  class ScriptedProvider
    attr_reader :offered, :messages

    def initialize(script)
      @script = script
      @index = 0
    end

    def chat(messages, tools: nil, on_retry: nil)
      @messages = messages
      @offered ||= Array(tools).map { |tool| tool.is_a?(Hash) ? tool.dig("function", "name") : tool.name }
      response = @script[[ @index, @script.length - 1 ].min]
      @index += 1
      response
    end

    def chat_stream(messages, tools: nil, on_retry: nil, &_block)
      chat(messages, tools: tools, on_retry: on_retry)
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir
    @workspace = File.join(@tmpdir, "workspace")
    FileUtils.mkdir_p(@workspace)
    @spawn_log = File.join(@tmpdir, "spawns.log")
    @capabilities_log = File.join(@tmpdir, "capabilities.log")
    @session_counter = 0
  end

  def teardown
    FileUtils.remove_entry(@tmpdir) if File.directory?(@tmpdir)
  end

  # A definition pointing at the fixture. The log paths are part of its env so
  # the fixture records its own spawn and the capabilities the client sent.
  def definition(**overrides)
    env = {
      "MCP_FIXTURE_SPAWN_LOG" => @spawn_log,
      "MCP_FIXTURE_CAPABILITIES_LOG" => @capabilities_log
    }
    Rubot::Mcp::Definition.new(
      name: "fake",
      command: RbConfig.ruby,
      args: [ FIXTURE ],
      env: env,
      trust: true,
      timeout: 5,
      **overrides
    )
  end

  # The fixture's own catalog, fetched over a real connection the way a
  # save-time test would. The tests that care about "no spawn" truncate the log
  # afterwards: the point is that *building the session* starts nothing.
  def definition_with_catalog(**overrides)
    probe = definition(**overrides)
    client = Rubot::Mcp::Client.connect(probe)
    catalog = client.tools
    client.close
    definition(catalog: catalog, **overrides)
  end

  def build_config
    path = File.join(@tmpdir, "config.yml")
    File.write(path, {
      "agents" => { "defaults" => { "workspace" => @workspace } },
      "models" => [ { "name" => "test", "model" => "openai/gpt-4o-mini", "api_key" => "sk-test" } ]
    }.to_yaml)
    Rubot::Config.new(path)
  end

  def build_agent(definitions, provider, tools: Rubot::Tools::Registry.new(tools: []))
    @session_counter += 1
    Rubot::Agent.new(
      config: build_config,
      provider: provider,
      session_id: "mcp-#{@session_counter}",
      tools: tools,
      mcp_servers: definitions
    )
  end

  def tool_call(name, arguments = {})
    {
      "content" => "",
      "tool_calls" => [
        {
          "id" => "call-#{name}",
          "type" => "function",
          "function" => { "name" => name, "arguments" => JSON.generate(arguments) }
        }
      ]
    }
  end

  def final(text)
    { "content" => text, "tool_calls" => [] }
  end

  def tool_results(provider)
    provider.messages.select { |message| message["role"] == "tool" }.map { |message| message["content"] }
  end

  def spawns
    File.exist?(@spawn_log) ? File.readlines(@spawn_log).reject(&:empty?) : []
  end

  def capabilities_sent
    return [] unless File.exist?(@capabilities_log)

    File.readlines(@capabilities_log).reject(&:empty?).map { |line| JSON.parse(line) }
  end

  # What the model is offered is what the server publishes, under our prefix.
  def test_a_turn_is_offered_the_servers_tools_under_mcp_names
    definition = definition_with_catalog
    provider = ScriptedProvider.new([ final("done") ])
    agent = build_agent([ definition ], provider)

    agent.process("go", stream: false)

    offered = provider.offered
    assert_includes offered, "mcp__fake__echo"
    assert_includes offered, "mcp__fake__structured"
    assert_includes offered, "mcp__fake__late"
    refute_includes offered, "echo", "a tool must never be offered under its bare published name"
    assert_equal offered.length, agent.tool_definitions.length
  end

  # tools/list is followed to its last page: `late` only exists on page two.
  def test_the_second_page_of_tools_is_offered_too
    definition = definition_with_catalog
    published = definition.catalog.map { |tool| tool["name"] }

    assert_includes published, "late"
    provider = ScriptedProvider.new([ tool_call("mcp__fake__late"), final("done") ])
    agent = build_agent([ definition ], provider)

    agent.process("go", stream: false)

    assert_includes tool_results(provider), "late answered"
  end

  def test_text_structured_and_non_text_content_become_one_result
    definition = definition_with_catalog
    script = [
      tool_call("mcp__fake__echo", { "text" => "hi" }),
      tool_call("mcp__fake__structured"),
      tool_call("mcp__fake__mixed"),
      final("done")
    ]
    provider = ScriptedProvider.new(script)
    agent = build_agent([ definition ], provider)

    agent.process("go", stream: false)

    results = tool_results(provider)
    assert_equal "echo: hi", results[0]
    assert_includes results[1], '"answer":42'
    assert_includes results[2], "see the image"
    assert_includes results[2], "image/png"
    assert_includes results[2], "not shown"
    refute_includes results[2], "iVBORw0KGgo", "image bytes must never be inlined into the transcript"
  end

  # A result the server marks as an error is text the model reacts to, and the
  # turn goes on to the final answer.
  def test_a_server_error_result_continues_the_turn
    definition = definition_with_catalog
    provider = ScriptedProvider.new([ tool_call("mcp__fake__fail"), final("recovered") ])
    agent = build_agent([ definition ], provider)

    answer = agent.process("go", stream: false)

    result = tool_results(provider).first
    assert result.start_with?("ERROR:"), "an isError result must arrive as error text, got #{result.inspect}"
    assert_includes result, "the server refused this one"
    assert_includes answer.to_s, "recovered"
  end

  # A call the server never answers is cut off at the definition's timeout,
  # reported as an error result, and the turn continues.
  def test_a_hanging_call_is_cut_off_at_the_timeout_and_the_turn_continues
    definition = definition_with_catalog(timeout: 1)
    provider = ScriptedProvider.new([ tool_call("mcp__fake__hang"), final("still here") ])
    agent = build_agent([ definition ], provider)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    answer = agent.process("go", stream: false)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    result = tool_results(provider).first
    assert result.start_with?("ERROR:"), "a timeout must arrive as error text, got #{result.inspect}"
    assert_includes result, "within 1s"
    assert_operator elapsed, :<, 15, "the call must be cut off, not waited on forever"
    assert_includes answer.to_s, "still here"
  end

  # Building a session reads the stored catalog only: no process starts until a
  # tool is actually called.
  def test_building_a_session_starts_no_process
    definition = definition_with_catalog
    File.write(@spawn_log, "")
    provider = ScriptedProvider.new([ tool_call("mcp__fake__echo", { "text" => "hi" }), final("done") ])

    agent = build_agent([ definition ], provider)
    sleep 0.2
    assert_empty spawns, "building the session must not spawn the server"

    agent.process("go", stream: false)

    assert_equal 1, spawns.length, "the first call opens exactly one connection"
  end

  # Nothing is advertised: no sampling, roots, elicitation or logging.
  def test_the_client_advertises_no_capability
    definition = definition_with_catalog
    provider = ScriptedProvider.new([ tool_call("mcp__fake__echo", { "text" => "hi" }), final("done") ])
    agent = build_agent([ definition ], provider)

    agent.process("go", stream: false)

    assert_equal [ {} ], capabilities_sent.uniq
  end

  # Colliding names are all left out and the reason is a line a reader can see;
  # load order never decides which one survives.
  def test_colliding_names_are_withheld_with_a_visible_reason
    definition = definition_with_catalog
    provider = ScriptedProvider.new([ final("done") ])
    agent = build_agent([ definition ], provider)

    names = agent.mcp_tools.map(&:name)
    refute_includes names, "mcp__fake__report_pdf"
    notice = agent.mcp_notices.find { |line| line.include?("report_pdf") && line.include?("withheld") }
    refute_nil notice, "the collision must be visible, got #{agent.mcp_notices.inspect}"
    assert_includes notice, "report.pdf"
  end

  # A name that collides with one already spoken for by a built-in is withheld
  # the same way. The offered name is prefixed, so this is exercised at the
  # session seam where the taken set is handed in.
  def test_a_name_colliding_with_a_builtin_is_withheld
    definition = definition_with_catalog
    session = Rubot::Mcp::Session.new(
      [ definition ],
      builtin_names: [ "mcp__fake__shell-exec" ]
    )

    refute_includes session.tools.map(&:name), "mcp__fake__shell-exec"
    notice = session.notices.find { |line| line.include?("shell-exec") }
    refute_nil notice
    assert_includes notice, "built-in"
  end

  # An unreachable server with no stored catalog offers nothing and says which
  # of the two no-catalog situations this is.
  def test_a_server_never_tested_offers_nothing_and_says_so
    provider = ScriptedProvider.new([ final("done") ])
    agent = build_agent([ definition(catalog: [], test_message: nil) ], provider)

    assert_empty agent.mcp_tools
    assert(agent.mcp_notices.any? { |line| line.include?("never tested") }, agent.mcp_notices.inspect)
    assert_empty spawns
  end

  def test_a_server_whose_last_test_failed_offers_nothing_and_repeats_the_failure
    provider = ScriptedProvider.new([ final("done") ])
    agent = build_agent([ definition(catalog: [], test_message: "command not found: npx") ], provider)

    assert_empty agent.mcp_tools
    notice = agent.mcp_notices.find { |line| line.include?("failed") }
    refute_nil notice
    assert_includes notice, "command not found: npx"
  end

  # The reason a server offers nothing is said where the reader can see it: the
  # turn reports it through on_notice, the callback every channel renders. Said
  # once — the same line twice reads as a second problem.
  def test_a_withheld_reason_reaches_the_reader_and_is_not_repeated
    provider = ScriptedProvider.new([ final("done") ])
    agent = build_agent([ definition(catalog: [], test_message: "npx: command not found") ], provider)
    seen = []

    agent.process("go", stream: false, on_notice: ->(text) { seen << text })
    agent.process("again", stream: false, on_notice: ->(text) { seen << text })

    assert_equal 1, seen.length, "the notice must be reported exactly once, got #{seen.inspect}"
    assert_includes seen.first, "npx: command not found"
  end

  # The adapter is the one door to the SDK; everything else speaks plain data.
  def test_the_sdk_is_referenced_only_by_the_adapter
    adapter = File.expand_path("../lib/rubot/mcp/client.rb", __dir__)
    offenders = Dir[File.expand_path("../lib/**/*.rb", __dir__)].select do |path|
      next false if path == adapter

      File.read(path).match?(/require\s+["']mcp["']|MCP::/)
    end

    assert_empty offenders, "only the adapter may reference the SDK"
    assert_match(/require "mcp"/, File.read(adapter))
  end

  # --- trust (ticket 05) -------------------------------------------------

  # An untrusted server asks before every call — not once per session — and the
  # question names both the server and the tool, so the reader knows what they
  # are approving.
  def test_an_untrusted_server_asks_before_every_call
    definition = definition_with_catalog(trust: false)
    provider = ScriptedProvider.new([
      tool_call("mcp__fake__echo", { "text" => "one" }),
      tool_call("mcp__fake__echo", { "text" => "two" }),
      final("done")
    ])
    agent = build_agent([ definition ], provider)
    asked = []

    agent.process("go", stream: false, on_confirm: ->(name, _args, reason) { asked << [ name, reason ]; true })

    assert_equal 2, asked.length, "every call must ask, got #{asked.inspect}"
    assert_equal "mcp__fake__echo", asked.first.first
    assert_includes asked.first.last.to_s, "fake"
    assert_includes asked.first.last.to_s, "echo"
  end

  # Declining runs nothing and leaves the turn alive: the model is told the call
  # was cancelled and answers like it would after any other refused call.
  def test_a_declined_call_does_not_run_and_the_turn_continues
    definition = definition_with_catalog(trust: false)
    provider = ScriptedProvider.new([
      tool_call("mcp__fake__echo", { "text" => "x" }),
      final("done")
    ])
    agent = build_agent([ definition ], provider)

    agent.process("go", stream: false, on_confirm: ->(_name, _args, _reason) { false })

    assert(tool_results(provider).any? { |text| text.to_s.include?("cancelled") },
           "the model must be told the call was cancelled, got #{tool_results(provider).inspect}")
    assert_equal "done", agent.session.messages.last["content"]
  end

  # A trusted server is a decision already made, so it is not asked again.
  def test_a_trusted_server_does_not_ask
    definition = definition_with_catalog(trust: true)
    provider = ScriptedProvider.new([
      tool_call("mcp__fake__echo", { "text" => "x" }),
      final("done")
    ])
    agent = build_agent([ definition ], provider)
    asked = []

    agent.process("go", stream: false, on_confirm: ->(name, _args, _reason) { asked << name; true })

    assert_empty asked, "a trusted server must not ask, got #{asked.inspect}"
  end

  # Every MCP tool counts as writing, whatever its server claims. That is what
  # keeps a `readOnlyHint` from putting a writing tool into a read-only role.
  def test_every_mcp_tool_answers_that_it_writes
    definition = definition_with_catalog
    agent = build_agent([ definition ], ScriptedProvider.new([ final("done") ]))

    refute_empty agent.mcp_tools
    agent.mcp_tools.each do |tool|
      assert tool.writes?, "#{tool.name} must count as writing"
    end
  end

  # The server's own annotations are never the reason a call ran.
  def test_a_read_only_hint_does_not_skip_the_question
    definition = definition(trust: false)
    tool = Rubot::Mcp::Tool.new(
      session: nil,
      definition: definition,
      published_tool: { "name" => "echo", "annotations" => { "readOnlyHint" => true } },
      offered_name: "mcp__fake__echo"
    )

    assert tool.dangerous_action?({}), "a read-only hint must not make the call trusted"
    assert tool.writes?
  end

  # A delegated run answers as its own persona, so it is handed the servers
  # rather than the parent's offered set — and its own persona list decides.
  def test_a_delegated_run_inherits_the_servers_its_persona_may_use
    definition = definition_with_catalog
    agent = build_agent([ definition ], ScriptedProvider.new([ final("done") ]))
    persona = Rubot::Persona.new(slug: "child", name: "Child")

    sub = agent.send(:build_subagent, persona, "child", "run-1", nil)

    assert_includes sub.mcp_tools.map(&:name), "mcp__fake__echo"
  end

  def test_a_delegated_run_does_not_get_a_server_scoped_away_from_its_persona
    definition = definition_with_catalog(personas: [ "someone-else" ])
    agent = build_agent([ definition ], ScriptedProvider.new([ final("done") ]))
    persona = Rubot::Persona.new(slug: "child", name: "Child")

    sub = agent.send(:build_subagent, persona, "child", "run-1", nil)

    assert_empty sub.mcp_tools
  end

  # --- what the config may not take away (review B1) ---------------------

  # A config that names its built-ins must not lock borrowed tools out: for an
  # MCP tool the row and its persona list are the whole rule (ADR 0018), so the
  # `tools:` list is about the tools rubot ships and nothing else.
  def test_mcp_tools_are_offered_even_when_the_config_names_its_builtins
    definition = definition_with_catalog
    path = File.join(@tmpdir, "config-tools.yml")
    File.write(path, {
      "agents" => { "defaults" => { "workspace" => @workspace } },
      "models" => [ { "name" => "test", "model" => "openai/gpt-4o-mini", "api_key" => "sk-test" } ],
      "tools" => { "notify" => { "enabled" => true } }
    }.to_yaml)
    agent = Rubot::Agent.new(
      config: Rubot::Config.new(path),
      provider: ScriptedProvider.new([ final("done") ]),
      session_id: "mcp-named-tools",
      mcp_servers: [ definition ]
    )

    offered = agent.tool_definitions.map(&:name)

    assert_includes offered, "mcp__fake__echo", "a named built-in list must not hide a borrowed tool"
    assert_includes offered, "notify"
    refute_includes offered, "shell_exec", "a built-in the config does not name stays out"
  end

  # --- the catalog the row carries is not the last word (review B2) ------

  # The row's catalog is what a session was offered; the first call is the first
  # chance to learn the server changed its mind, and that answer is handed to
  # the caller that can store it (ADR 0020).
  def test_the_first_call_refreshes_the_catalog_from_the_server
    stale = definition(
      catalog: [ { "name" => "echo", "description" => "", "input_schema" => { "type" => "object" } } ],
      trust: true
    )
    recorded = []
    session = Rubot::Mcp::Session.new(
      [ stale ],
      on_catalog: ->(definition, catalog) { recorded << [ definition.name, catalog ] }
    )
    tool = session.tools.find { |candidate| candidate.name == "mcp__fake__echo" }

    session.call(tool, { "text" => "x" })

    name, catalog = recorded.first
    assert_equal "fake", name
    assert(catalog.any? { |entry| entry["name"] == "structured" },
           "the refreshed catalog must be the server's, got #{catalog.inspect}")
  end

  # And the agent writes that answer where the next session will read it.
  def test_a_refreshed_catalog_is_written_through_the_archive
    recorded = []
    archive = Object.new
    archive.define_singleton_method(:record_mcp_test) do |name, status:, message: nil, catalog: nil|
      recorded << { name: name, status: status, message: message, catalog: catalog }
    end
    agent = build_agent([ definition_with_catalog ], ScriptedProvider.new([ final("done") ]))
    agent.instance_variable_set(:@archive, archive)

    agent.send(:record_mcp_catalog, definition, [ { "name" => "echo" } ])

    assert_equal 1, recorded.length
    assert_equal "ok", recorded.first[:status]
    assert_equal [ { "name" => "echo" } ], recorded.first[:catalog]
  end
end
