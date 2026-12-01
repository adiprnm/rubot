# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# Opening a connection is not news. The notice sink is drawn in the error
# colour (`app.css`, `.notice`), and a fresh session is built every turn, so a
# "connected" line read as a failure on every turn that used the server.
class TestMcpConnectedNotice < Minitest::Test
  FIXTURE = File.expand_path("fixtures/mcp/fake_stdio_server.rb", __dir__)

  def setup
    @tmpdir = Dir.mktmpdir
    @spawn_log = File.join(@tmpdir, "spawn.log")
    FileUtils.touch(@spawn_log)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir)
  end

  def definition(**overrides)
    Rubot::Mcp::Definition.new(
      name: "fake",
      command: RbConfig.ruby,
      args: [ FIXTURE ],
      env: { "MCP_FIXTURE_SPAWN_LOG" => @spawn_log },
      trust: true,
      timeout: 5,
      catalog: [
        { "name" => "echo", "description" => "", "input_schema" => { "type" => "object" } }
      ],
      **overrides
    )
  end

  # A call that works says nothing at all.
  def test_a_working_connection_says_nothing
    session = Rubot::Mcp::Session.new([ definition ])
    tool = session.tools.first

    assert_equal "echo: hi", session.call(tool, { "text" => "hi" }).to_s
    assert_empty session.notices, "a healthy call must not borrow the error colour: #{session.notices.inspect}"
  ensure
    session&.close
  end

  # Silence on success must not become silence on failure: a server that cannot
  # be reached still reaches the reader.
  def test_an_unreachable_server_still_speaks
    session = Rubot::Mcp::Session.new([ definition(command: "/nonexistent/mcp-server-binary") ])
    tool = session.tools.first

    text = session.call(tool, { "text" => "hi" }).to_s

    assert_includes text, "ERROR:"
    assert(session.notices.any? { |line| line.include?("fake") },
           "an unreachable server must still be reported, got #{session.notices.inspect}")
  ensure
    session&.close
  end
end
