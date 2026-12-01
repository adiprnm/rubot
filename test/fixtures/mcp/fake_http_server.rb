#!/usr/bin/env ruby
# frozen_string_literal: true

# A fake MCP server that speaks the protocol over HTTP, for the tests that must
# not stub the SDK (ticket 06). It answers the legacy handshake, lists one tool
# and runs it, and it can be told to refuse the protocol outright so a
# definition problem is exercised rather than assumed.
#
# It writes the port it bound to into MCP_FIXTURE_PORT_FILE, and every request
# it saw into MCP_FIXTURE_REQUEST_LOG, so a test can read both back.

require "json"
require "webrick"

def log_request(entry)
  path = ENV["MCP_FIXTURE_REQUEST_LOG"]
  return if path.to_s.empty?

  File.open(path, "a") { |file| file.puts(JSON.generate(entry)) }
rescue StandardError
  nil
end

def tool_catalog
  [
    {
      "name" => "echo",
      "description" => "Echoes the text it is given",
      "inputSchema" => {
        "type" => "object",
        "properties" => { "text" => { "type" => "string" } },
        "required" => [ "text" ]
      }
    }
  ]
end

def answer(payload)
  case payload["method"].to_s
  when "initialize"
    if ENV["MCP_FIXTURE_REFUSE"].to_s == "1"
      return [ 400, nil, { "jsonrpc" => "2.0", "id" => payload["id"],
                           "error" => { "code" => -32022,
                                        "message" => "Unsupported protocol version" } } ]
    end
    [ 200, { "Mcp-Session-Id" => "fixture-session" },
      { "jsonrpc" => "2.0", "id" => payload["id"],
        "result" => { "protocolVersion" => "2025-06-18",
                      "capabilities" => { "tools" => {} },
                      "serverInfo" => { "name" => "fake-http", "version" => "1.0.0" } } } ]
  when "notifications/initialized"
    [ 202, nil, nil ]
  when "tools/list"
    [ 200, nil, { "jsonrpc" => "2.0", "id" => payload["id"],
                  "result" => { "tools" => tool_catalog } } ]
  when "tools/call"
    arguments = payload.dig("params", "arguments") || {}
    name = payload.dig("params", "name").to_s
    text = name == "echo" ? "echo: #{arguments["text"]}" : "unknown tool #{name}"
    [ 200, nil, { "jsonrpc" => "2.0", "id" => payload["id"],
                  "result" => { "content" => [ { "type" => "text", "text" => text } ] } } ]
  else
    [ 200, nil, { "jsonrpc" => "2.0", "id" => payload["id"],
                  "error" => { "code" => -32601, "message" => "Method not found" } } ]
  end
end

server = WEBrick::HTTPServer.new(
  Port: (ENV["MCP_FIXTURE_PORT"] || "0").to_i,
  BindAddress: "127.0.0.1",
  Logger: WEBrick::Log.new(File::NULL),
  AccessLog: []
)

server.mount_proc("/") do |request, response|
  payload = begin
    JSON.parse(request.body.to_s)
  rescue StandardError
    nil
  end
  log_request({ "method" => request.request_method, "path" => request.path,
                "authorization" => request["authorization"],
                "body" => payload })

  status, headers, body = payload ? answer(payload) : [ 400, nil, { "error" => "not json" } ]
  response.status = status
  (headers || {}).each { |key, value| response[key] = value }
  if body
    response["Content-Type"] = "application/json"
    response.body = JSON.generate(body)
  else
    response.body = ""
  end
end

port_file = ENV["MCP_FIXTURE_PORT_FILE"]
# The listener exists as soon as the server does, so the port can be published
# before the first request is served and a test never polls a half-open socket.
File.write(port_file, server.listeners.first.addr[1].to_s) if port_file

%w[INT TERM].each { |signal| trap(signal) { server.shutdown } }
server.start
