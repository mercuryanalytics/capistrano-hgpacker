# frozen_string_literal: true

namespace :hgpacker do
  def hgpacker_doctor_context
    call = Capistrano::Hgpacker::Servers.call
    declared = Capistrano::Hgpacker::Servers.declared
    servers = env.servers.to_a
    instances = lookup_error = nil
    if call&.dig(:error)
      lookup_error = call[:error]
    elsif call
      begin
        instances = Capistrano::Hgpacker::Servers.instances(hosts: call[:hosts], application: fetch(:application), stage: fetch(:stage), names: call[:names])
      rescue ArgumentError => e
        lookup_error = e.message
      end
    end
    config_files = [deploy_config_path, stage_config_path.join("#{fetch(:stage)}.rb")].select {|p| File.file?(p) }.to_h {|p| [p.to_s, File.read(p)] }
    task_files = Dir.glob("lib/capistrano/tasks/*.rake").to_h {|p| [p, File.read(p)] }
    default_user = fetch(:ssh_options, {})&.dig(:user)

    Capistrano::Hgpacker::Doctor::Context.new(
      application: fetch(:application), stages: stages,
      deploy_to: fetch(:deploy_to), users: servers.empty? ? [call&.fetch(:user, nil) || default_user].compact : servers.map {|s| s.user || default_user },
      passenger_tasks: Rake::Task.task_defined?("passenger:restart"), passenger_settings: env.keys.select {|k| k.to_s.start_with?("passenger_") },
      servers_call: call, declared_hosts: declared, server_hostnames: servers.map(&:hostname),
      instances: instances, lookup_error: lookup_error, linked_dirs: fetch(:linked_dirs, []), config_files: config_files, task_files: task_files
    )
  end

  desc "Check the deploy config suits an hg-packer AMI (read-only; non-zero exit if any check fails)"
  task :doctor do
    results = Capistrano::Hgpacker::Doctor.run(hgpacker_doctor_context)
    Capistrano::Hgpacker::Doctor::Printer.new.call(results)
    exit 1 if results.any?(&:failed?)
  end
end
after "doctor", "hgpacker:doctor"
