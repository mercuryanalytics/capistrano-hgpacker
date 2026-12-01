# frozen_string_literal: true

require "capistrano/hgpacker/version"
require "capistrano/hgpacker/settings"
require "capistrano/hgpacker/host_file"
require "capistrano/hgpacker/manifest"
require "capistrano/hgpacker/servers"
require "capistrano/hgpacker/verify"
require "capistrano/hgpacker/doctor"

load File.expand_path("tasks/hgpacker.rake", __dir__)
load File.expand_path("tasks/services.rake", __dir__)
load File.expand_path("tasks/resque.rake", __dir__)
load File.expand_path("tasks/verify.rake", __dir__)
load File.expand_path("tasks/doctor.rake", __dir__)
