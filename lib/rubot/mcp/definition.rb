# frozen_string_literal: true

module Rubot
  module Mcp
    # One MCP server as rubot knows it before it connects: where it lives, how
    # long to wait, who may see it, and the tool catalog it published last time
    # it was asked.
    #
    # A value, not a row: the session pool reads rows in the main Ractor and
    # hands these across the boundary as plain data, so a session actor never
    # holds a database handle. `Store::McpServers` is the only thing that turns
    # one into the other.
    class Definition
      DEFAULT_TIMEOUT = 60
      TRANSPORTS = %w[stdio http].freeze

      attr_reader :name, :transport, :command, :args, :env, :url, :headers,
                  :personas, :timeout, :catalog, :tested_at, :test_message

      # A definition built back from plain data, which is how one crosses into
      # a session actor: the pool reads the row in the main Ractor and hands
      # over a hash, never a row or a database handle.
      def self.from_h(hash)
        data = (hash || {}).to_h { |key, value| [ key.to_s, value ] }
        new(
          name: data["name"],
          transport: data["transport"],
          command: data["command"],
          args: data["args"],
          env: data["env"],
          url: data["url"],
          headers: data["headers"],
          trust: data["trust"],
          personas: data["personas"],
          enabled: data["enabled"],
          timeout: data["timeout"],
          catalog: data["catalog"],
          tested_at: data["tested_at"],
          test_message: data["test_message"]
        )
      end

      # A definition a caller already built, or one rebuilt from a hash.
      def self.coerce(value)
        value.is_a?(self) ? value : from_h(value)
      end

      def initialize(name:, transport: "stdio", command: nil, args: [], env: {},
                     url: nil, headers: {}, trust: false, personas: [], enabled: true,
                     timeout: DEFAULT_TIMEOUT, catalog: [], tested_at: nil,
                     test_message: nil)
        @name = name.to_s
        @transport = (transport || "stdio").to_s
        @command = command
        @args = Array(args).map(&:to_s)
        @env = string_map(env)
        @url = url
        @headers = string_map(headers)
        @trust = trust == true
        @personas = Array(personas).map(&:to_s).reject(&:empty?)
        @enabled = enabled != false
        @timeout = timeout.to_i.positive? ? timeout.to_i : DEFAULT_TIMEOUT
        @catalog = Array(catalog).map { |tool| normalize_tool(tool) }
        @tested_at = tested_at
        @test_message = test_message
      end

      def trusted?
        @trust
      end

      def enabled?
        @enabled
      end

      def stdio?
        @transport != "http"
      end

      def http?
        !stdio?
      end

      # An empty list means every persona, which is what makes the common case
      # need no configuration at all.
      def offered_to?(slug)
        return true if @personas.empty?

        @personas.include?(slug.to_s)
      end

      def ever_tested?
        !@catalog.empty? || !@tested_at.nil?
      end

      def to_h
        {
          "name" => @name, "transport" => @transport, "command" => @command,
          "args" => @args, "env" => @env, "url" => @url, "headers" => @headers,
          "trust" => @trust, "personas" => @personas, "enabled" => @enabled,
          "timeout" => @timeout, "catalog" => @catalog, "tested_at" => @tested_at,
          "test_message" => @test_message
        }
      end

      private

      def string_map(value)
        (value || {}).to_h { |key, item| [ key.to_s, item.to_s ] }
      end

      # The catalog is stored as JSON, so the shape a session reads back must be
      # the shape it can offer: a name, a description and a JSON schema.
      def normalize_tool(tool)
        source = tool.respond_to?(:to_h) ? tool.to_h : tool
        source = source.transform_keys(&:to_s)
        {
          "name" => source["name"].to_s,
          "description" => source["description"].to_s,
          "input_schema" => normalize_schema(source["input_schema"] || source["inputSchema"])
        }
      end

      def normalize_schema(schema)
        return { "type" => "object", "properties" => {}, "required" => [] } unless schema.is_a?(Hash)

        deep_stringify(schema)
      end

      def deep_stringify(value)
        case value
        when Hash then value.to_h { |key, item| [ key.to_s, deep_stringify(item) ] }
        when Array then value.map { |item| deep_stringify(item) }
        else value
        end
      end
    end
  end
end
