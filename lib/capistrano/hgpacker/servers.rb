# frozen_string_literal: true

require "json"
require "open3"

module Capistrano
  module Hgpacker
    # Roles come from each instance's `Roles` tag, joined with `+` because tag values
    # cannot contain commas.
    module Servers
      Instance = Struct.new(:id, :name, :roles, :state)

      # Terminated instances keep their tags for a while after a replace, so they are left out.
      LIVE_STATES = %w[pending running stopping stopped].freeze

      DEFAULT_ROLES = %w[web app db].freeze

      # What the stage's hgpacker_servers call asked for, and the hosts it declared, for
      # hgpacker:doctor. Not Capistrano settings: unknown ones are flagged by `cap doctor`.
      class << self
        attr_accessor :call

        def declared = (@declared ||= [])
      end

      module_function

      # An untagged instance with no default roles is an error, so it can't silently get
      # the wrong commands.
      def resolve(hosts:, application:, stage:, names: nil, default_roles: DEFAULT_ROLES, host_suffix: nil, aws: method(:describe))
        ids = split(hosts)
        if ids.empty?
          instances = discover(aws, application, stage, Array(names))
          pairs = instances.map {|i| ["#{require_name(i)}#{host_suffix}", i] }.sort_by(&:first)
        else
          found = aws.call(["--instance-ids", *ids]).to_h {|i| [i.id, i] }
          missing = ids - found.keys
          raise ArgumentError, "#{missing.join(', ')} not found in EC2" unless missing.empty?

          pairs = ids.map {|id| [id, found.fetch(id)] }
        end

        pairs.map do |host, instance|
          roles = instance.roles.empty? ? Array(default_roles).map(&:to_s) : instance.roles
          raise ArgumentError, "#{host} has no Roles tag, so its Capistrano roles are unknown" if roles.empty?

          [host, roles.map(&:to_sym)]
        end
      end

      def discover(aws, application, stage, names)
        instances = aws.call(["--filters", *filters(application, stage, names)])
        what = names.empty? ? "tagged Application=#{application}, Environment=#{stage}" : "named #{names.join(', ')}"
        raise ArgumentError, "no instances #{what}" if instances.empty?

        not_running = instances.reject {|i| i.state == "running" }
        raise ArgumentError, not_running.map {|i| not_running_message(i) }.join("; ") unless not_running.empty?

        missing = names - instances.map(&:name)
        raise ArgumentError, "no instance named #{missing.join(', ')}" unless missing.empty?

        instances
      end

      def filters(application, stage, names)
        ["Name=instance-state-name,Values=#{LIVE_STATES.join(',')}"] +
          (names.empty? ? ["Name=tag:Application,Values=#{application}", "Name=tag:Environment,Values=#{stage}"] : ["Name=tag:Name,Values=#{names.join(',')}"])
      end

      # The instances `resolve` would choose from, unvalidated, for hgpacker:doctor to inspect.
      def instances(hosts:, application:, stage:, names: nil, aws: method(:describe))
        ids = split(hosts)
        ids.empty? ? aws.call(["--filters", *filters(application, stage, Array(names))]) : aws.call(["--instance-ids", *ids])
      end

      # Tags are free text and the Name becomes an ssh host.
      HOSTNAME = %r{\A[A-Za-z0-9][A-Za-z0-9._-]*\z}

      def not_running_message(instance)
        "#{instance.id} (#{instance.name}) is #{instance.state}; " + (instance.state == "stopped" ? "start it before deploying" : "wait until it is running")
      end

      def require_name(instance)
        name = instance.name.to_s
        raise ArgumentError, "#{instance.id} has no Name tag, so there is nothing to ssh to" if name.empty?
        raise ArgumentError, "#{instance.id} has a Name tag that isn't a plain hostname: #{name.inspect}" unless HOSTNAME.match?(name)

        name
      end

      def describe(args)
        out, err, status = Open3.capture3("aws", "ec2", "describe-instances", *args, "--output", "json")
        raise ArgumentError, "aws ec2 describe-instances failed: #{err.strip}" unless status.success?

        parse_instances(out)
      rescue Errno::ENOENT
        raise ArgumentError, "the aws CLI is required to look up instances (install it and sign in, or set DEPLOY_HOSTS)"
      end

      def parse_instances(json)
        JSON.parse(json).fetch("Reservations", []).flat_map {|r| r.fetch("Instances", []) }.map do |i|
          tags = i.fetch("Tags", []).to_h {|t| [t["Key"], t["Value"]] }
          Instance.new(i.fetch("InstanceId"), tags["Name"], tags.fetch("Roles", "").split("+").map(&:strip).reject(&:empty?), i.dig("State", "Name"))
        end
      end

      def split(value)
        value.to_s.split(",").map(&:strip).reject(&:empty?)
      end
    end
  end
end
