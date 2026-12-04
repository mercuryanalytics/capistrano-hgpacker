# frozen_string_literal: true

require "base64"
require "json"
require "shellwords"
require "timeout"

module Capistrano
  module Hgpacker
    # Named pass/fail results for `hgpacker:verify`, collected across hosts without
    # raising so that one report shows every outcome.
    module Verify
      MARKER = "HGPACKER_VERIFY_RESULTS "

      Result = Struct.new(:name, :host, :role, :status, :detail, :duration) do
        def passed? = status == "pass"
      end

      class Recorder
        def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
          @clock = clock
          @results = []
          @lock = Mutex.new
        end

        def check(name, host:, role: "all", timeout: 30, skip: [], &block)
          return if skip.include?(name)

          started = @clock.call
          status, detail = outcome(timeout, &block)
          add(Result.new(name, host.to_s, role.to_s, status, detail, (@clock.call - started).round(2)))
        end

        def add(result)
          @lock.synchronize { @results << result }
          result
        end

        def results = @lock.synchronize { @results.dup }
        def failed = results.reject(&:passed?)
        def failed? = failed.any?

        def to_json(*)
          JSON.pretty_generate(results.map(&:to_h))
        end

        def summary
          lines = results.group_by(&:host).flat_map do |host, rs|
            [host] + rs.map {|r| "  #{r.passed? ? 'ok  ' : 'FAIL'} #{r.name}#{" - #{r.detail}" unless r.detail.to_s.empty?}" }
          end
          lines << "#{results.size - failed.size}/#{results.size} checks passed"
          lines.join("\n")
        end

        private

        def outcome(timeout, &)
          result = Timeout.timeout(timeout, &)
          return ["fail", "check returned #{result.inspect}"] unless result

          ["pass", result.is_a?(String) ? result : ""]
        rescue Timeout::Error
          ["fail", "timed out after #{timeout}s"]
        rescue StandardError => e
          ["fail", "#{e.class}: #{e.message.lines.first.to_s.strip}"]
        end
      end

      # Shared by every host: Capistrano runs each host's block in its own backend object.
      RECORDER = Recorder.new

      module_function

      def parse_app_output(output)
        line = output.to_s.lines.reverse.find {|l| l.start_with?(MARKER) }
        return unless line

        JSON.parse(line.delete_prefix(MARKER))
      rescue JSON::ParserError
        nil
      end

      # The in-app script as one shell string. SSHKit applies `within` and the env only to
      # commands without whitespace, so the `cd` and the variables are part of the string.
      def in_app_command(script, env:, release_path:, timeout:)
        vars = env.map {|k, v| "#{k}=#{v.to_s.shellescape}" }.join(" ")
        "cd #{release_path.to_s.shellescape} && echo #{Base64.strict_encode64(script)} | base64 -d | #{vars} timeout #{timeout} bin/rails runner - 2>&1"
      end

      def app_failure_detail(output)
        tail = output.to_s.lines.map(&:strip).reject(&:empty?).last(3).join(" ")
        tail.empty? ? "no output from the in-app script" : "no results from the in-app script: #{tail[0, 300]}"
      end

      def partition_units(services, host_roles)
        present, absent = services.partition {|_unit, spec| Settings.applies_to?(spec, host_roles) }
        [present, absent].map {|pairs| pairs.map {|unit, spec| [unit, Settings.roles(spec).first.to_s] } }
      end

      def journal_errors(journal, ignore)
        journal.each_line.map(&:chomp).reject {|l| l.empty? || l.start_with?("-- ") || ignore.any? {|re| l.match?(re) } }
      end
    end
  end
end
