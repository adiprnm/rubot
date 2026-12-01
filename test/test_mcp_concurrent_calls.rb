# frozen_string_literal: true

require_relative "test_helper"
require "tmpdir"

# Two tools called at the same moment must not read each other's frames, and
# closing a session must not pull a pipe out from under a call still using it.
#
# The connection is one pipe with one line per response, so a second reader on
# it steals whatever line arrives first: the call that lost its frame either
# parses half of someone else's response ("Failed to parse server response") or
# waits until its timeout. This is what made a batch of Instagram calls fail
# while every one of them worked when sent alone.
class TestMcpConcurrentCalls < Minitest::Test
  FIXTURE = File.expand_path("fixtures/mcp/fake_stdio_server.rb", __dir__)

  # Enough callers that overlapping reads are the normal case, not luck.
  CALLERS = 10

  def setup
    @tmpdir = Dir.mktmpdir
    @spawn_log = File.join(@tmpdir, "spawn.log")
    FileUtils.touch(@spawn_log)
  end

  def teardown
    FileUtils.remove_entry(@tmpdir)
  end

  def definition(catalog, timeout: 5)
    Rubot::Mcp::Definition.new(
      name: "fake",
      command: RbConfig.ruby,
      args: [ FIXTURE ],
      env: { "MCP_FIXTURE_SPAWN_LOG" => @spawn_log },
      trust: true,
      timeout: timeout,
      catalog: catalog
    )
  end

  def catalog
    [
      { "name" => "echo", "description" => "", "input_schema" => { "type" => "object" } },
      { "name" => "late", "description" => "", "input_schema" => { "type" => "object" } },
      { "name" => "hang", "description" => "", "input_schema" => { "type" => "object" } }
    ]
  end

  def spawns
    File.readlines(@spawn_log).reject(&:empty?)
  end

  # Every caller must see its own answer. A stolen frame shows up either as an
  # error line or as another caller's text, and both are failures here.
  def test_concurrent_calls_each_get_their_own_answer
    session = Rubot::Mcp::Session.new([ definition(catalog) ])
    tools = session.tools.to_h { |tool| [ tool.published_name, tool ] }

    results = Array.new(CALLERS) do |index|
      Thread.new do
        tool = index.even? ? tools["echo"] : tools["late"]
        arguments = index.even? ? { "text" => "call-#{index}" } : {}
        [ index, session.call(tool, arguments).to_s ]
      end
    end.map(&:value).to_h

    CALLERS.times do |index|
      text = results[index]
      if index.even?
        assert_equal "echo: call-#{index}", text,
                     "caller #{index} got someone else's frame: #{text.inspect}"
      else
        assert_equal "late answered", text,
                     "caller #{index} got someone else's frame: #{text.inspect}"
      end
    end
  ensure
    session&.close
  end

  # Closing while a call is in flight waits for that call instead of shutting
  # its pipe underneath it. The call ends the way the definition says it ends —
  # cut off at its own timeout — not with "stream closed in another thread".
  def test_close_waits_for_a_call_that_is_still_running
    session = Rubot::Mcp::Session.new([ definition(catalog, timeout: 1) ])
    tools = session.tools.to_h { |tool| [ tool.published_name, tool ] }

    running = Thread.new { session.call(tools["hang"], {}).to_s }
    sleep 0.2 # let the call open the connection and own it

    closed = Thread.new { session.close }
    text = running.value

    assert_includes text, "ERROR:", "the hung call must end with its timeout error, got #{text.inspect}"
    refute_includes text, "stream closed",
                    "close pulled the pipe out from under the call: #{text.inspect}"
    refute_nil closed.join(10), "close must return once the call has finished"
  ensure
    session&.close
  end

  # A closed session stays closed: the next call reports it instead of waking a
  # process that nothing is left to shut down.
  def test_a_closed_session_does_not_start_another_process
    session = Rubot::Mcp::Session.new([ definition(catalog) ])
    tools = session.tools.to_h { |tool| [ tool.published_name, tool ] }

    assert_equal "echo: first", session.call(tools["echo"], { "text" => "first" }).to_s
    assert_equal 1, spawns.length

    session.close
    text = session.call(tools["echo"], { "text" => "after" }).to_s

    assert_includes text, "ERROR:", "a call on a closed session must report an error, got #{text.inspect}"
    assert_equal 1, spawns.length, "a closed session must not start a second process"
  end
end
