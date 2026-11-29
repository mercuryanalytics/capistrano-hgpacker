# frozen_string_literal: true

require "base64"
require "shellwords"

namespace :hgpacker do
  def hgpacker_verify_results
    Capistrano::Hgpacker::Verify.recorder
  end

  # Records a named pass or fail for the current host and carries on, so one report
  # shows every result. Call it inside `on`. The block passes unless it returns
  # false/nil or raises; a String it returns is the detail. A check that outlasts
  # `timeout` (default `:hgpacker_verify_timeout`) fails.
  def hgpacker_check(name, role: "all", timeout: fetch(:hgpacker_verify_timeout), &block)
    hgpacker_verify_results.check(name, host: host, role: role, timeout: timeout, skip: fetch(:hgpacker_verify_skip), &block)
  end

  task :verify_defaults do
    set :hgpacker_verify_timeout, 30
    set :hgpacker_verify_skip, []
    set :hgpacker_verify_redis, nil
    set :hgpacker_verify_journal_ignore, []
    set :hgpacker_verify_report_path, -> { ENV.fetch("HGPACKER_VERIFY_REPORT", nil) }
  end
  after "load:defaults", "hgpacker:verify_defaults"

  desc "Run the smoke checks, then print the report (non-zero exit if any check failed)"
  task verify: %w[hgpacker:verify:checks hgpacker:verify:report]

  namespace :verify do
    desc "Run the built-in smoke checks on every host, recording each result"
    task :checks do
      revision = `git rev-parse HEAD 2>/dev/null`.strip
      files = hgpacker_host_files
      services = hgpacker_merged_services
      script = File.read(File.join(Capistrano::Hgpacker::FILES_PATH, "verify_app.rb"))
      deployer_uid = "1001"
      hgpacker_verify_results # create the recorder before the hosts' threads race to

      on release_roles(:all) do |host|
        roles = host.roles.to_a.map(&:to_s)
        next unless hgpacker_check("reachable") { execute(:echo, "ok") || true }&.passed?

        deployed = nil
        hgpacker_check("checkout matches the deployed release") do
          deployed = capture(:cat, current_path.join("REVISION"), raise_on_non_zero_exit: false).strip
          raise "this checkout is #{revision[0, 8].inspect}, the release is #{deployed[0, 8].inspect}; run verify from a checkout of the deployed ref" if revision.empty? || revision != deployed

          deployed[0, 8]
        end

        hgpacker_check("deployer is uid #{deployer_uid}") do
          uid = capture(:id, "-u", "deployer").strip
          raise "deployer is uid #{uid.inspect}" unless uid == deployer_uid

          uid
        end

        present, absent = Capistrano::Hgpacker::Verify.partition_units(services, roles)
        present.each do |unit, role|
          hgpacker_check("#{unit} is active", role: role) do
            state = capture(:systemctl, "is-active", unit, raise_on_non_zero_exit: false).strip
            raise "#{unit} is #{state.empty? ? 'unknown' : state}" unless state == "active"

            state
          end
        end
        absent.each do |unit, role|
          hgpacker_check("#{unit} is absent", role: role) do
            state = capture(:systemctl, "is-active", unit, raise_on_non_zero_exit: false).strip
            raise "#{unit} is active but this host lacks #{role}" if state == "active"

            state.empty? ? "absent" : state
          end
        end

        hgpacker_check("manifest matches") do
          raise "skipped: checkout is not the deployed ref" unless !revision.empty? && revision == deployed

          problems = hgpacker_manifest_problems(files, fetch(:hgpacker_manifest_path), host)
          raise problems.map {|path, problem| "#{path}: #{problem}" }.join("; ") if problems.any?

          "no drift"
        end

        hgpacker_check("no errors in the journal since boot") do
          args = present.flat_map {|unit, _role| ["-u", unit] }
          journal = capture(:sudo, :journalctl, "-b", "-p", "err", "--no-pager", "-q", *args, raise_on_non_zero_exit: false)
          errors = Capistrano::Hgpacker::Verify.journal_errors(journal, fetch(:hgpacker_verify_journal_ignore))
          raise "#{errors.size} error line(s), e.g. #{errors.first[0, 200]}" if errors.any?

          "clean"
        end

        limit = fetch(:hgpacker_verify_timeout)
        output = nil
        hgpacker_check("in-app checks ran", timeout: limit * 3) do
          env = { "RAILS_ENV" => fetch(:rails_env, fetch(:stage)), "HGPACKER_ROLES" => roles.join("+"), "HGPACKER_REDIS" => fetch(:hgpacker_verify_redis).to_s, "HGPACKER_TIMEOUT" => limit.to_s }
          command = "echo #{Base64.strict_encode64(script)} | base64 -d | #{env.map {|k, v| "#{k}=#{v.to_s.shellescape}" }.join(' ')} timeout #{limit * 2} bin/rails runner - 2>&1"
          within(current_path) { output = capture(command, raise_on_non_zero_exit: false) }
          entries = Capistrano::Hgpacker::Verify.parse_app_output(output) or raise Capistrano::Hgpacker::Verify.app_failure_detail(output)

          entries.each do |e|
            hgpacker_verify_results.add(Capistrano::Hgpacker::Verify::Result.new(e["name"], host.to_s, e["role"], e["status"], e["detail"], e["duration"]))
          end
          "#{entries.size} check(s)"
        end
      end
    end

    desc "Print the recorded results as JSON and a summary; exit 1 if any check failed"
    task :report do
      results = hgpacker_verify_results
      json = results.to_json
      File.write(fetch(:hgpacker_verify_report_path), json) if fetch(:hgpacker_verify_report_path)
      $stdout.puts json, "", results.summary
      exit 1 if results.failed? || results.results.empty?
    end
  end
end
