# frozen_string_literal: true

require "sshkit"
require "capistrano/doctor/output_helpers"

module Capistrano
  module Hgpacker
    # Read-only checks that an app's deploy config suits an hg-packer AMI. Each check takes a
    # Context (a snapshot of the config, so the checks run without Capistrano) and returns
    # Results.
    module Doctor
      Result = Struct.new(:status, :name, :detail, :fix) do
        def failed? = status == :fail
      end

      # Prints results the way Capistrano's own doctor does: a blue title, then a table
      # indented four spaces, warnings in yellow, and failures in red.
      class Printer
        include Capistrano::Doctor::OutputHelpers

        COLORS = { warn: :yellow, fail: :red }.freeze

        def call(results)
          title("hgpacker (#{results.size} checks)")
          rows = results.map {|r| [r, [r.name, r.status.to_s.upcase, r.detail]] }
          widths = rows.map {|_, cells| cells.map(&:length) }.transpose.map(&:max)
          rows.each do |result, cells|
            line = cells.each_with_index.map {|cell, i| cell.ljust(widths[i]) }.join(" ").rstrip
            puts COLORS.key?(result.status) ? color.colorize(line, COLORS[result.status]) : line
          end
          fixes = results.select(&:fix)
          unless fixes.empty?
            puts
            fixes.each {|r| puts color.colorize("#{r.name}: #{r.fix}", COLORS.fetch(r.status)) }
          end
          counts = results.group_by(&:status).transform_values(&:size)
          puts "\n#{counts.fetch(:pass, 0)} passed, #{counts.fetch(:warn, 0)} warning(s), #{counts.fetch(:fail, 0)} failed"
          puts
        end
      end

      Context = Struct.new(
        :application, :stages, :deploy_to, :users,
        :passenger_tasks, :passenger_settings, :servers_call, :declared_hosts, :server_hostnames,
        :instances, :lookup_error, :linked_dirs, :config_files, :task_files,
        keyword_init: true
      )

      NAME = %r{\A[A-Za-z0-9_-]+\z}
      INSTANCE_ID = %r{\bi-[0-9a-f]{17}\b|\bi-[0-9a-f]{8}\b}
      IPV4 = %r{\b(?:\d{1,3}\.){3}\d{1,3}\b}

      CHECKS = %i[names deploy_to deploy_user passenger servers discovery host_names linked_log hard_coded_hosts own_resque_restart].freeze

      module_function

      def run(context)
        CHECKS.flat_map do |check|
          [public_send(:"check_#{check}", context)].flatten(1).compact
        rescue StandardError => e
          failure(check.to_s, "the check itself failed: #{e.class}: #{e.message}")
        end
      end

      def pass(name, detail) = Result.new(:pass, name, detail)
      def warning(name, detail, fix = nil) = Result.new(:warn, name, detail, fix)
      def failure(name, detail, fix = nil) = Result.new(:fail, name, detail, fix)

      def check_names(c)
        bad = []
        bad << "application #{c.application.inspect}" unless NAME.match?(c.application.to_s)
        c.stages.each {|s| bad << "stage #{s.inspect}" unless NAME.match?(s.to_s) }
        return pass("names", "application and stages are plain names") if bad.empty?

        failure("names", "#{bad.join(', ')} must match [A-Za-z0-9_-]+", "rename to letters, digits, _ and - only")
      end

      def check_deploy_to(c)
        expected = "/var/www/#{c.application}"
        return pass("deploy_to", c.deploy_to) if c.deploy_to.to_s == expected

        failure("deploy_to", "is #{c.deploy_to.inspect}", "remove your :deploy_to, or set it to #{expected.inspect}")
      end

      def check_deploy_user(c)
        users = Array(c.users)
        return failure("deploy user", "no user is set for the servers", 'pass user: "deployer" to hgpacker_servers') if users.empty?
        return pass("deploy user", "deployer") if users.all?("deployer")

        failure("deploy user", "servers use #{users.map {|u| u.nil? ? 'no user' : u.inspect }.uniq.join(', ')}", 'use user: "deployer"')
      end

      def check_passenger(c)
        found = []
        found << "passenger:restart is defined" if c.passenger_tasks
        found << "#{c.passenger_settings.sort.join(', ')} set" if c.passenger_settings.any?
        return pass("passenger", "capistrano/passenger is not loaded") if found.empty?

        failure("passenger", "#{found.join(', ')}; Passenger would restart twice", 'remove require "capistrano/passenger" from the Capfile and any :passenger_* settings')
      end

      def check_servers(c)
        hard_coded = Array(c.server_hostnames) - Array(c.declared_hosts)
        return failure("servers", "hard-coded server/role lines: #{hard_coded.join(', ')}", "replace them with hgpacker_servers") if hard_coded.any?
        return failure("servers", "the stage does not call hgpacker_servers", "add hgpacker_servers to the stage file") unless c.servers_call

        pass("servers", "from hgpacker_servers")
      end

      def check_discovery(c)
        return failure("discovery", "not run: the stage does not call hgpacker_servers") unless c.servers_call
        return failure("discovery", lookup_failure(c.lookup_error)) if c.lookup_error

        instances = Array(c.instances)
        return failure("discovery", "no instance found for this stage", "tag instances Application=#{c.application}, Environment=<stage>, or set DEPLOY_HOSTS") if instances.empty?

        defaults = Array(c.servers_call[:default_roles]).map(&:to_s)
        roles = instances.flat_map {|i| i.roles.empty? ? defaults : i.roles }
        [
          pass("discovery", "#{instances.size} host(s)"),
          role_result("web role", roles, "web", "give an instance the web role in its Roles tag"),
          role_result("db role", roles, "db", "give one instance the db role in its Roles tag (migrations run there)")
        ]
      end

      def role_result(name, roles, role, fix)
        roles.include?(role) ? pass(name, "present") : failure(name, "no discovered host has #{role}", fix)
      end

      def lookup_failure(message)
        hint = message.match?(%r{credentials|expired|SSO|token|sign in}i) ? "; AWS credentials are missing or expired (aws sso login), or set DEPLOY_HOSTS" : ""
        "lookup failed: #{message}#{hint}"
      end

      def check_host_names(c)
        instances = Array(c.instances)
        return if instances.empty?

        bad = instances.reject {|i| Servers::HOSTNAME.match?(i.name.to_s) }
        return pass("host names", "every Name tag is a plain hostname") if bad.empty?

        # With DEPLOY_HOSTS the id is the ssh host and the Name is never read, so only developers' runs are affected.
        report = Servers.split(c.servers_call&.dig(:hosts)).empty? ? :failure : :warning
        send(report, "host names", bad.map {|i| "#{i.id} (#{i.name.to_s.empty? ? 'no Name tag' : i.name.inspect})" }.join(", "), "tag the instance Name=<hostname> using letters, digits, . _ -")
      end

      def check_linked_log(c)
        return pass("linked log", "log is linked") if Array(c.linked_dirs).any? {|d| d.to_s == "log" }

        warning("linked log", "log is not in linked_dirs, so it is lost on each release", 'append :linked_dirs, "log"')
      end

      def check_hard_coded_hosts(c)
        hits = scan(c.config_files) {|line| line.match?(INSTANCE_ID) || line.match?(IPV4) }
        return pass("hard-coded hosts", "no instance ids or IPs in the stage config") if hits.empty?

        warning("hard-coded hosts", "instance id or IP at #{hits.join(', ')}", "let hgpacker_servers discover the hosts")
      end

      def check_own_resque_restart(c)
        hits = scan(c.config_files.merge(c.task_files)) {|line| line.include?("resque-pool@") && line.match?(%r{\b(?:re)?start\b}) }
        return pass("resque restart", "the app doesn't restart resque-pool itself") if hits.empty?

        warning("resque restart", "restarts resque-pool at #{hits.join(', ')}; the gem already does on :resque hosts", "remove the app's own restart")
      end

      # "path:line" for each non-comment line the block accepts. `files` is path => text.
      def scan(files)
        files.flat_map do |path, text|
          text.each_line.with_index(1).filter_map {|line, n| "#{path}:#{n}" if !line.lstrip.start_with?("#") && yield(line) }
        end
      end
    end
  end
end
