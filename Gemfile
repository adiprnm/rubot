# frozen_string_literal: true

source "https://rubygems.org"

ruby ">= 4.0.0"

# Optional: only needed for the Telegram webhook server.
# WEBrick is no longer bundled with Ruby 4.
gem "webrick", "~> 1.8"

# The terminal REPL is a full TUI app built on ruby-tui.
# Not yet published on rubygems.org; pin to the git repository.
gem "ruby-tui", path: "vendor/ruby-tui"

# Direct dependency for the OSC 52 clipboard write in the TUI. A bundled gem
# since Ruby 3.4, so it has to be required (and declared) explicitly.
gem "base64", "~> 0.3"

# The session store (SQLite) and its full-text search. The connection is not
# Ractor-safe: SQLite3::Database must live in the main Ractor (see
# Rubot::Store), which is why the store is reached through a port rather than
# opened inside a SessionActor.
gem "sqlite3", "~> 2.10"

# The official Ruby MCP SDK, so rubot can borrow tools from MCP servers
# (ADR 0014, 0015). Every protocol call goes through Rubot::Mcp::Client and
# nothing else requires the gem, so replacing it touches one file. Pinned
# exactly: the API of a 1.x library may still move under us.
gem "mcp", "1.12.0"

# The HTTP transport of that SDK is built on Faraday, which the SDK does not
# pull in itself: a stdio-only install should not pay for it. Rubot supports
# remote servers (ticket 06), so it does.
gem "faraday", "~> 2.0"

group :development, :test do
  gem "minitest", "~> 5.0"
  gem "rake"
end

group :development do
  gem "rubocop", require: false
  gem "rubocop-rails-omakase", require: false
end
