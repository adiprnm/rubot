# frozen_string_literal: true

require "json"

module Rubot
  class Store
    # The MCP server definitions, as the store sees them.
    #
    # A definition is install-wide and outlives every conversation (ADR 0017),
    # so it is a row here beside the settings rather than a value built by hand.
    # The row is read in the main Ractor — where SQLite is allowed — and what
    # crosses into a session actor is `Mcp::Definition`, plain data: no database
    # handle and no new port travels between Ractors.
    #
    # The name is the namespace, so it is the primary key: a second definition
    # under the same name is refused instead of quietly shadowing the first.
    module McpServers
      # A definition saved under a name another row already holds. Rubot says
      # so rather than the row disappearing under a neighbour's tools.
      class DuplicateName < StandardError; end

      # Save a new definition. Returns true; raises DuplicateName when the name
      # is taken.
      def create_mcp_server(definition)
        now = Time.now.utc.iso8601
        @db.execute(<<~SQL, mcp_server_params(definition) + [ now, now ])
          INSERT INTO mcp_servers(
            name, transport, command, args, env, url, headers, trust, personas,
            enabled, timeout, catalog, catalog_at, test_status, tested_at,
            test_message, created_at, updated_at
          ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        SQL
        true
      rescue SQLite3::ConstraintException
        raise DuplicateName, "an MCP server named #{definition.name} already exists"
      end

      # Rewrite a definition in place, by name. Returns false when no row has
      # that name, so a caller can tell a save from a no-op.
      def update_mcp_server(definition)
        params = mcp_server_params(definition)
        name = params.shift
        @db.execute(<<~SQL, params + [ Time.now.utc.iso8601, name ])
          UPDATE mcp_servers SET
            transport = ?, command = ?, args = ?, env = ?, url = ?, headers = ?,
            trust = ?, personas = ?, enabled = ?, timeout = ?, catalog = ?,
            catalog_at = ?, test_status = ?, tested_at = ?, test_message = ?,
            updated_at = ?
          WHERE name = ?
        SQL
        @db.changes.positive?
      end

      def delete_mcp_server(name)
        @db.execute("DELETE FROM mcp_servers WHERE name = ?", [ text_id(name) ])
        @db.changes.positive?
      end

      # One definition, or nil when no row holds that name.
      def mcp_server(name)
        row = mcp_server_row(name)
        row && mcp_definition(row)
      end

      # Every definition, optionally only those offered to `persona`. An empty
      # persona list means every persona, so the common case needs no
      # configuration. These are the values a session actor is spawned with.
      def mcp_servers(persona: nil)
        mcp_server_rows
          .map { |row| mcp_definition(row) }
          .select { |definition| persona.nil? || definition.offered_to?(persona) }
      end

      # The rows themselves, for a page that edits them. Passwords are in here;
      # a caller that renders one is responsible for not showing them back.
      def mcp_server_rows
        @db.execute(<<~SQL).map { |row| mcp_server_hash(row) }
          SELECT name, transport, command, args, env, url, headers, trust,
                 personas, enabled, timeout, catalog, catalog_at, test_status,
                 tested_at, test_message, created_at, updated_at
          FROM mcp_servers ORDER BY name
        SQL
      end

      def mcp_server_row(name)
        row = @db.execute(<<~SQL, [ text_id(name) ]).first
          SELECT name, transport, command, args, env, url, headers, trust,
                 personas, enabled, timeout, catalog, catalog_at, test_status,
                 tested_at, test_message, created_at, updated_at
          FROM mcp_servers WHERE name = ?
        SQL
        row && mcp_server_hash(row)
      end

      # What the last save-time test found. `catalog` is only rewritten when
      # the test actually listed something: a failed test must not wipe the
      # tools a working connection left behind, because those are what a
      # session offers while the server is down.
      def record_mcp_test(name, status:, message: nil, catalog: nil, at: Time.now.utc.iso8601)
        fields = [ "test_status = ?", "test_message = ?", "tested_at = ?" ]
        params = [ status.to_s, message, at.to_s ]
        unless catalog.nil?
          fields << "catalog = ?"
          fields << "catalog_at = ?"
          params << JSON.generate(catalog)
          params << at.to_s
        end
        @db.execute(
          "UPDATE mcp_servers SET #{fields.join(', ')} WHERE name = ?",
          params + [ text_id(name) ]
        )
        @db.changes.positive?
      end

      private

      # One row as a Definition: the shape a session and a settings page both
      # read, whatever the row looked like in the database.
      def mcp_definition(row)
        Mcp::Definition.new(
          name: row["name"],
          transport: row["transport"],
          command: row["command"],
          args: row["args"],
          env: row["env"],
          url: row["url"],
          headers: row["headers"],
          trust: row["trust"],
          personas: row["personas"],
          enabled: row["enabled"],
          timeout: row["timeout"],
          catalog: row["catalog"],
          tested_at: row["tested_at"],
          test_message: row["test_message"]
        )
      end

      def mcp_server_hash(row)
        {
          "name" => row[0].to_s,
          "transport" => (row[1] || "stdio").to_s,
          "command" => row[2],
          "args" => parse_json(row[3], []),
          "env" => parse_json(row[4], {}),
          "url" => row[5],
          "headers" => parse_json(row[6], {}),
          "trust" => row[7].to_i == 1,
          "personas" => parse_json(row[8], []),
          "enabled" => row[9].to_i != 0,
          "timeout" => row[10].to_i,
          "catalog" => parse_json(row[11], []),
          "catalog_at" => row[12],
          "test_status" => row[13],
          "tested_at" => row[14],
          "test_message" => row[15],
          "created_at" => row[16],
          "updated_at" => row[17]
        }
      end

      # Column order shared by insert and update, so the two cannot drift.
      def mcp_server_params(definition)
        status = if definition.catalog.empty?
          definition.test_message.to_s.strip.empty? ? nil : "failed"
        else
          "ok"
        end
        [
          text_id(definition.name),
          definition.transport.to_s,
          definition.command,
          JSON.generate(definition.args),
          JSON.generate(definition.env),
          definition.url,
          JSON.generate(definition.headers),
          definition.trusted? ? 1 : 0,
          JSON.generate(definition.personas),
          definition.enabled? ? 1 : 0,
          definition.timeout.to_i,
          JSON.generate(definition.catalog),
          definition.catalog.empty? ? nil : definition.tested_at,
          status,
          definition.tested_at,
          definition.test_message
        ]
      end

      def parse_json(text, fallback)
        return fallback if text.nil? || text.to_s.strip.empty?

        parsed = JSON.parse(text)
        parsed.is_a?(fallback.class) ? parsed : fallback
      rescue JSON::ParserError
        fallback
      end
    end
  end
end
