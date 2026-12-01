# frozen_string_literal: true

require "json"
require "timeout"

# The official MCP SDK. This is the only file in rubot that may require it:
# every protocol call lives behind Rubot::Mcp::Client, so replacing the gem
# touches this file and its tests and nothing else (ADR 0015).
require "mcp"

module Rubot
  module Mcp
    # Something the adapter could not do, in words a reader can act on.
    class Error < StandardError; end

    # What one tool call came back with. `error?` is the server's own word
    # (`isError`), kept apart from a transport failure, which raises.
    Result = Struct.new(:text, :error, keyword_init: true) do
      def error?
        !!error
      end
    end

    # The one adapter over the MCP SDK.
    #
    # It opens a connection, lists what the server publishes, and runs one
    # tool call, flattening the protocol's shapes into the plain strings the
    # rest of rubot deals in. Nothing above this file knows a method name from
    # the protocol, and nothing else requires the gem.
    class Client
      def self.connect(definition)
        new(definition).tap(&:connect)
      end

      def initialize(definition)
        @definition = definition
      end

      attr_reader :definition

      # The handshake. The client advertises no capability at all: rubot does
      # not sample for the server, serve roots, elicit input or accept log
      # messages, and claiming otherwise would invite a server to ask.
      def connect
        transport = if @definition.http?
          sdk_http_transport
        else
          sdk_stdio_transport
        end
        @sdk = MCP::Client.new(transport: transport)
        within_timeout do
          @sdk.connect(
            client_info: { name: "rubot", version: Rubot::VERSION },
            capabilities: {},
            mode: :legacy
          )
        end
        self
      rescue Timeout::Error
        raise Error, "#{@definition.name} did not answer its handshake within #{@definition.timeout}s"
      rescue Error
        raise
      rescue StandardError => e
        raise Error, "#{@definition.name} could not be reached: #{e.message}"
      end

      # Every tool the server publishes, following `tools/list` to its last
      # page. The SDK walks the cursors for us; the adapter only flattens.
      def tools
        within_timeout do
          @sdk.tools.map do |tool|
            {
              "name" => tool.name.to_s,
              "description" => tool.description.to_s,
              "input_schema" => tool.input_schema || { "type" => "object", "properties" => {}, "required" => [] }
            }
          end
        end
      rescue Timeout::Error
        raise Error, "#{@definition.name} did not list its tools within #{@definition.timeout}s"
      rescue StandardError => e
        raise Error, "#{@definition.name} could not list its tools: #{e.message}"
      end

      # Run one tool and flatten the result into one string. Text blocks keep
      # their text, structured content arrives as JSON, and a block that is not
      # text becomes a one-line note instead of inlined bytes.
      def call(name, arguments)
        result = within_timeout do
          @sdk.call_tool(name: name, arguments: arguments || {})
        end
        flatten(result)
      rescue Timeout::Error
        raise Error, "#{@definition.name} did not answer #{name} within #{@definition.timeout}s"
      rescue StandardError => e
        raise Error, "#{@definition.name} failed #{name}: #{e.message}"
      end

      def close
        @sdk&.transport&.close
      rescue StandardError
        nil
      end

      private

      def within_timeout(&block)
        Timeout.timeout(@definition.timeout, &block)
      end

      def sdk_stdio_transport
        MCP::Client::Stdio.new(
          command: @definition.command.to_s,
          args: @definition.args,
          env: resolve(@definition.env)
        )
      end

      def sdk_http_transport
        MCP::Client::HTTP.new(
          url: @definition.url.to_s,
          headers: resolve(@definition.headers)
        )
      end

      # A value written as `$VAR` is read from the process environment when the
      # connection opens, so rotating it on the host reaches rubot without the
      # definition being edited. A variable that is not set is a definition
      # problem, not an empty header.
      def resolve(values)
        (values || {}).to_h do |key, value|
          text = value.to_s
          if text.start_with?("$")
            variable = text[1..]
            resolved = ENV[variable]
            raise Error, "#{@definition.name}: #{variable} is not set in the environment" if resolved.nil? || resolved.empty?

            [ key.to_s, resolved ]
          else
            [ key.to_s, text ]
          end
        end
      end

      def flatten(result)
        # `call_tool` answers with the whole JSON-RPC envelope, so the server's
        # own result is one level down.
        body = result.is_a?(Hash) && result["result"].is_a?(Hash) ? result["result"] : result
        content = Array(body["content"])
        parts = content.filter_map { |block| render_block(block) }

        structured = body["structuredContent"]
        parts << JSON.generate(structured) unless structured.nil?

        text = parts.join("\n")
        text = "(the server returned no content)" if text.strip.empty?
        Result.new(text: text, error: body["isError"] == true)
      end

      def render_block(block)
        return nil unless block.is_a?(Hash)

        case block["type"].to_s
        when "text"
          block["text"].to_s
        when "image", "audio"
          "[#{block["type"]} block, #{bytes_of(block)} — not shown]"
        when "resource"
          uri = block.dig("resource", "uri")
          "[resource block#{uri ? " #{uri}" : ""}]"
        when "resource_link"
          "[resource link #{block["uri"]}]"
        else
          "[#{block["type"] || "unknown"} block — not shown]"
        end
      end

      def bytes_of(block)
        size = block["data"].to_s.bytesize
        mime = block["mimeType"]
        return "#{size} bytes" if mime.to_s.empty?

        "#{mime}, #{size} bytes"
      end
    end
  end
end
