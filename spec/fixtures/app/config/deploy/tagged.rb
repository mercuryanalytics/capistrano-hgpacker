# frozen_string_literal: true

# Hosts and roles come from EC2: the deploy workflow's DEPLOY_HOSTS, or else discovery.
hgpacker_servers default_roles: %w[web app], host_suffix: ".us-east-1", user: "deployer"
