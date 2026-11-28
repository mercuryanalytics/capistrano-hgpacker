# frozen_string_literal: true

# Hosts and roles come from the deploy workflow's DEPLOY_HOSTS / DEPLOY_ROLES.
hgpacker_servers default_roles: %w[web app], user: "deployer"
