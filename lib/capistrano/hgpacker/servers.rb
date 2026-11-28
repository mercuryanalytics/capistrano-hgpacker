# frozen_string_literal: true

module Capistrano
  module Hgpacker
    # Turns the deploy workflow's host selection into Capistrano servers.
    #
    # The workflow exports DEPLOY_HOSTS (comma-separated instance ids) and DEPLOY_ROLES
    # (`id=role+role,id=role`), the latter built from each instance's `Roles` tag. Tag
    # values cannot contain commas, so roles within a host are joined with `+`.
    module Servers
      module_function

      # => [[host, [role, ...]], ...]. A host without a Roles entry gets `default_roles`;
      # with no default it is an error, so an untagged box can't silently get the wrong
      # commands. Instance ids in DEPLOY_ROLES that aren't in DEPLOY_HOSTS are ignored.
      def parse(hosts, roles, default_roles: nil)
        hosts = split(hosts)
        raise ArgumentError, "DEPLOY_HOSTS is empty: deploys come from the deploy workflow" if hosts.empty?

        by_host = split(roles).to_h do |pair|
          id, list = pair.split("=", 2)
          [id.strip, list.to_s.split("+").map(&:strip).reject(&:empty?)]
        end

        hosts.map do |host|
          list = by_host.fetch(host, []).then {|r| r.empty? ? Array(default_roles).map(&:to_s) : r }
          raise ArgumentError, "#{host} has no Roles tag, so its Capistrano roles are unknown" if list.empty?

          [host, list.map(&:to_sym)]
        end
      end

      def split(value)
        value.to_s.split(",").map(&:strip).reject(&:empty?)
      end
    end
  end
end
