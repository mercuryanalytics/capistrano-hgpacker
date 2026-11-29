# frozen_string_literal: true

# The in-app half of `hgpacker:verify`. Capistrano pipes this to `bin/rails runner -`
# in the release; the gem is in the app's development group, so the app never loads it.
# Reads HGPACKER_ROLES (joined with "+") and HGPACKER_REDIS (a Ruby expression for an
# object that answers `ping`). Prints one line, HGPACKER_VERIFY_RESULTS followed by a
# JSON array of { name, role, status, detail, duration }.
require "json"
require "socket"
require "timeout"

hgpacker_roles = ENV.fetch("HGPACKER_ROLES", "").split("+")
hgpacker_limit = Integer(ENV.fetch("HGPACKER_TIMEOUT", "20"))
hgpacker_results = []

hgpacker_run = lambda do |name, role, &block|
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  begin
    detail = Timeout.timeout(hgpacker_limit, &block)
    status = "pass"
  rescue Timeout::Error
    status = "fail"
    detail = "timed out after #{hgpacker_limit}s"
  rescue StandardError => e
    status = "fail"
    detail = "#{e.class}: #{e.message.lines.first.to_s.strip}"
  end
  hgpacker_results << { name: name, role: role, status: status, detail: detail.to_s, duration: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2) }
end

begin
  if defined?(ActiveRecord::Base)
    hgpacker_run.call("database select 1", "db") do
      value = ActiveRecord::Base.connection.select_value("select 1")
      raise "select 1 returned #{value.inspect}" unless value.to_i == 1

      "ok"
    end
  end

  if (expression = ENV.fetch("HGPACKER_REDIS", "")) != ""
    hgpacker_run.call("redis ping", "all") do
      reply = TOPLEVEL_BINDING.eval(expression).ping
      raise "ping returned #{reply.inspect}" unless reply.to_s.casecmp?("pong")

      "PONG"
    end
  end

  if hgpacker_roles.include?("resque")
    hgpacker_run.call("resque workers registered", "resque") do
      host = Socket.gethostname
      mine = Resque.workers.map(&:to_s).select {|w| w.start_with?("#{host}:") }
      raise "no worker on #{host} in Resque's worker list" if mine.empty?

      "#{mine.size} worker(s)"
    end
  end
ensure
  puts "HGPACKER_VERIFY_RESULTS #{JSON.generate(hgpacker_results)}"
end
