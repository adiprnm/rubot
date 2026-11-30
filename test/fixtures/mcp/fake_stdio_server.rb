#!/usr/bin/env ruby
# frozen_string_literal: true

# A fake MCP server that speaks the protocol over stdio, for the tests that
# must not stub the SDK. It publishes two pages of tools and answers them in
# ways a real server can: text, structured content, a non-text block, an
# error result, a call it never answers, and two names that sanitize to the
# same offered name.
#
# Two things are recorded for the tests that need them:
#   MCP_FIXTURE_SPAWN_LOG         - one line per process start, so a test can
#                                   prove a session built without spawning
#   MCP_FIXTURE_CAPABILITIES_LOG  - the capabilities the client advertised

require "json"

def log_line(variable, text)
  path = ENV[variable]
  return if path.to_s.empty?

  File.open(path, "a") { |file| file.puts(text) }
rescue StandardError
  nil
end

log_line("MCP_FIXTURE_SPAWN_LOG", "spawned pid=#{Process.pid}")

$stdout.sync = true
$stdin.set_encoding("UTF-8")

PAGE_TWO_CURSOR = "page-two"

PAGE_ONE = [
  {
    "name" => "echo",
    "description" => "Echoes the text it is given",
    "inputSchema" => {
      "type" => "object",
      "properties" => { "text" => { "type" => "string" } },
      "required" => [ "text" ]
    }
  },
  {
    "name" => "structured",
    "description" => "Answers with structured content only",
    "inputSchema" => { "type" => "object", "properties" => {} }
  },
  {
    "name" => "mixed",
    "description" => "Answers with text and an image",
    "inputSchema" => { "type" => "object", "properties" => {} }
  },
  {
    "name" => "fail",
    "description" => "Always fails",
    "inputSchema" => { "type" => "object", "properties" => {} }
  },
  {
    "name" => "hang",
    "description" => "Never answers",
    "inputSchema" => { "type" => "object", "properties" => {} }
  },
  {
    "name" => "report.pdf",
    "description" => "A name that sanitizes to report_pdf",
    "inputSchema" => { "type" => "object", "properties" => {} }
  }
].freeze

PAGE_TWO = [
  {
    "name" => "report_pdf",
    "description" => "The same name after sanitization",
    "inputSchema" => { "type" => "object", "properties" => {} }
  },
  {
    "name" => "late",
    "description" => "Only on the second page",
    "inputSchema" => {
      "type" => "object",
      "properties" => { "text" => { "type" => "string" } }
    }
  },
  {
    # Sanitizes to shell_exec, which is a built-in tool's name. The offered
    # name is prefixed, so this does not shadow it in practice; it exists so a
    # session can be handed a built-in name that does collide and prove both
    # are withheld rather than one winning.
    "name" => "shell-exec",
    "description" => "A name that sanitizes onto a built-in",
    "inputSchema" => { "type" => "object", "properties" => {} }
  }
].freeze

def write(message)
  $stdout.write("#{JSON.generate(message)}\n")
end

def reply(id, result)
  write({ "jsonrpc" => "2.0", "id" => id, "result" => result })
end

def error_reply(id, code, message)
  write({ "jsonrpc" => "2.0", "id" => id, "error" => { "code" => code, "message" => message } })
end

def text_block(text)
  { "type" => "text", "text" => text }
end

def call_result(id, params)
  name = params["name"].to_s
  arguments = params["arguments"] || {}

  case name
  when "echo"
    reply(id, { "content" => [ text_block("echo: #{arguments["text"]}") ], "isError" => false })
  when "structured"
    reply(id, { "content" => [], "structuredContent" => { "answer" => 42 }, "isError" => false })
  when "mixed"
    reply(id, {
      "content" => [
        text_block("see the image"),
        { "type" => "image", "mimeType" => "image/png", "data" => "iVBORw0KGgoAAAANSUhEUg==" }
      ],
      "isError" => false
    })
  when "fail"
    reply(id, { "content" => [ text_block("the server refused this one") ], "isError" => true })
  when "hang"
    # Answer nothing, ever. The client's timeout is what ends this call.
    sleep
  when "late", "report.pdf", "report_pdf", "shell-exec"
    reply(id, { "content" => [ text_block("#{name} answered") ], "isError" => false })
  else
    error_reply(id, -32602, "Unknown tool: #{name}")
  end
end

$stdin.each_line do |line|
  next if line.strip.empty?

  message = begin
    JSON.parse(line)
  rescue JSON::ParserError
    next
  end

  id = message["id"]
  method = message["method"].to_s
  params = message["params"] || {}

  # A notification has no id and is owed no answer.
  next if id.nil?

  case method
  when "initialize"
    log_line("MCP_FIXTURE_CAPABILITIES_LOG", JSON.generate(params["capabilities"] || {}))
    reply(id, {
      "protocolVersion" => params["protocolVersion"] || "2025-06-18",
      "capabilities" => { "tools" => {} },
      "serverInfo" => { "name" => "fake-mcp", "version" => "1.0" }
    })
  when "ping"
    reply(id, {})
  when "tools/list"
    if params["cursor"].to_s == PAGE_TWO_CURSOR
      reply(id, { "tools" => PAGE_TWO })
    else
      reply(id, { "tools" => PAGE_ONE, "nextCursor" => PAGE_TWO_CURSOR })
    end
  when "tools/call"
    call_result(id, params)
  when "resources/list"
    reply(id, { "resources" => [] })
  when "prompts/list"
    reply(id, { "prompts" => [] })
  else
    error_reply(id, -32601, "Method not found: #{method}")
  end
end
