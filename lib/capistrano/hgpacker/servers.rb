# frozen_string_literal: true

require "json"
require "open3"

module Capistrano
  module Hgpacker
    # Turns EC2 instances into Capistrano servers. Roles always come from each instance's
    # `Roles` tag (values joined with `+`, e.g. `web+app+db`, since tag values cannot
    # contain commas). Two ways to pick the instances:
    #
    # - DEPLOY_HOSTS (comma-separated instance ids), set by the deploy workflow. The host
    #   is the instance id, which the workflow's SSH config knows how to reach.
    # - Otherwise (a developer's `cap <stage> deploy`), running instances found by their
    #   `Name` tags, or by Application/Environment tags. The host is the Name tag plus
    #   `host_suffix`, so it matches the developer's ssh alias.
    module Servers
      Instance = Struct.new(:id, :name, :roles)

      # Capistrano's own base roles. Roles beyond these (resque, cron, ...) belong to other
      # gems or the app, and must be on the instance's Roles tag.
      DEFAULT_ROLES = %w[web app db].freeze

      module_function

      # => [[host, [role, ...]], ...]. An instance without a Roles tag gets `default_roles`
      # (web, app and db unless told otherwise); with none it is an error, so an untagged
      # box can't silently get the wrong commands (pass `default_roles: []` to require the tag). `aws` takes describe-instances arguments and returns [Instance, ...].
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
        filters = ["Name=instance-state-name,Values=running"]
        filters += names.empty? ? ["Name=tag:Application,Values=#{application}", "Name=tag:Environment,Values=#{stage}"] : ["Name=tag:Name,Values=#{names.join(',')}"]
        instances = aws.call(["--filters", *filters])
        what = names.empty? ? "tagged Application=#{application}, Environment=#{stage}" : "named #{names.join(', ')}"
        raise ArgumentError, "no running instances #{what}" if instances.empty?

        missing = names - instances.map(&:name)
        raise ArgumentError, "no running instance named #{missing.join(', ')}" unless missing.empty?

        instances
      end

      # The Name tag becomes an ssh host, and tags are free text, so it must look like a
      # hostname (and can't start with `-`).
      HOSTNAME = %r{\A[A-Za-z0-9][A-Za-z0-9._-]*\z}

      def require_name(instance)
        name = instance.name.to_s
        raise ArgumentError, "#{instance.id} has no Name tag, so there is nothing to ssh to" if name.empty?
        raise ArgumentError, "#{instance.id} has a Name tag that isn't a plain hostname: #{name.inspect}" unless HOSTNAME.match?(name)

        name
      end

      # Runs `aws ec2 describe-instances` with the developer's (or runner's) credentials.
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
          Instance.new(i.fetch("InstanceId"), tags["Name"], tags.fetch("Roles", "").split("+").map(&:strip).reject(&:empty?))
        end
      end

      def split(value)
        value.to_s.split(",").map(&:strip).reject(&:empty?)
      end
    end
  end
end
