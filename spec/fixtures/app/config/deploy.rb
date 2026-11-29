# frozen_string_literal: true

set :application, "talaria"
set :repo_url, "git@example.com:mercuryanalytics/talaria.git"
set :format, :pretty
set :log_level, ENV.fetch("LOG_LEVEL", "info").to_sym
