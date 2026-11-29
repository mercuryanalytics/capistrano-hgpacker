# frozen_string_literal: true

require "json"
require "timeout"

module Capistrano
  module Hgpacker
    # Named pass/fail results for `hgpacker:verify`, collected across hosts without
    # raising so that one report shows every outcome.
    module Verify
      MARKER = "HGPACKER_VERIFY_RESULTS "

      Result = Struct.new(:name, :host, :role, :status, :detail, :duration) do
        def passed? = status == "pass"
        def to_h = super.transform_keys(&:to_s)
      end

      class Recorder
        def initialize(clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
          @clock = clock
          @results = []
          @lock = Mutex.new
        end

        # Runs the block, recording a pass unless it returns false or nil, raises, or
        # outlasts `timeout`. A String it returns becomes the detail.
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

      module_function

      # The one Recorder for the run: Capistrano runs each host's block in its own
      # backend object, so instance state would not be shared. Call it before `on`.
      def recorder = (@recorder ||= Recorder.new)

      # Results the in-app script (files/verify_app.rb) printed, as hashes; nil if the
      # output has no results line.
      def parse_app_output(output)
        line = output.to_s.lines.reverse.find {|l| l.start_with?(MARKER) } or return nil
        JSON.parse(line.delete_prefix(MARKER))
      rescue JSON::ParserError
        nil
      end

      def app_failure_detail(output)
        tail = output.to_s.lines.map(&:strip).reject(&:empty?).last(3).join(" ")
        tail.empty? ? "no output from the in-app script" : "no results from the in-app script: #{tail[0, 300]}"
      end

      # Units the host's roles call for, and units for roles it lacks: [[unit, role], ...] each.
      def partition_units(services, host_roles)
        present, absent = services.partition {|_unit, spec| Settings.applies_to?(spec, host_roles) }
        [present, absent].map {|pairs| pairs.map {|unit, spec| [unit, Settings.roles(spec).first.to_s] } }
      end

      # Journal lines at error priority that no ignore pattern matches.
      def journal_errors(journal, ignore)
        journal.each_line.map(&:chomp).reject {|l| l.empty? || l.start_with?("-- ") || ignore.any? {|re| l.match?(re) } }
      end
    end
  end
end
