# frozen_string_literal: true

RSpec.describe "hgpacker tasks", type: :task do
  def installs(commands)
    commands.filter_map {|c| c[%r{^sudo install .* (\S+)$}, 1] }
  end

  describe "deploy hooks" do
    let(:tasks) { Cap.run("production", "deploy", "--trace").executed_tasks }

    def position(task) = tasks.index(task) || raise("#{task} did not run")

    it "checks for stale resque masters before the deploy starts" do
      expect(position("hgpacker:resque:check_stale")).to be < position("deploy")
    end

    it "sets the host up right after deploy:check, before any release is created" do
      expect(position("hgpacker:setup")).to be > position("deploy:check")
      expect(position("hgpacker:setup")).to be < position("deploy:started")
      expect(position("hgpacker:required_packages")).to be < position("hgpacker:host_files")
    end

    it "restarts services through deploy:restart after publishing" do
      expect(position("deploy:restart")).to be > position("deploy:publishing")
      expect(position("hgpacker:restart")).to be > position("deploy:restart")
      expect(position("hgpacker:restart")).to be < position("deploy:finished")
    end

    it "starts the resque pool on resque hosts only when a deploy fails" do
      failed = Cap.run("production", "deploy:failed").commands
      expect(failed["aws0"]).to eq(["sudo systemctl start resque-pool@talaria"])
      expect(failed["aws1"]).to be_empty
    end

    it "does not start a resque pool the app removed from its services" do
      expect(Cap.run("poolless", "deploy:failed").all_commands).to be_empty
    end
  end

  context "with an app that uses every setting" do
    let(:setup) { Cap.run("production", "hgpacker:setup").commands }
    let(:restart) { Cap.run("production", "hgpacker:restart") }

    it "installs the app's packages on every host, after an apt-get update" do
      %w[aws0 aws1].each do |host|
        apt = setup[host].grep(%r{apt-get})
        expect(apt.first).to eq("sudo apt-get update -qq")
        expect(apt.last).to start_with("sudo env DEBIAN_FRONTEND=noninteractive apt-get install")
        expect(apt.last).to end_with("libvips poppler-utils")
      end
    end

    it "installs resque files only on the resque host, minus the one the app removed" do
      expect(installs(setup["aws0"])).to eq(%w[
                                              /etc/systemd/system/resque-pool@.service
                                              /usr/local/bin/resque-pool-app
                                              /etc/systemd/system/resque-pool-watchdog@.service
                                              /etc/systemd/system/resque-pool@talaria.service.d/10-memory.conf
                                              /etc/systemd/system/user-1001.slice.d/10-memory.conf
                                              /etc/systemd/system/caduceus@.service
                                              /etc/hgpacker/talaria.manifest
                                            ])
      expect(installs(setup["aws1"])).to eq(%w[/etc/systemd/system/caduceus@.service /etc/hgpacker/talaria.manifest])
    end

    it "installs the wrapper executable and everything else 0644 root:root" do
      expect(setup["aws0"]).to include(a_string_matching(%r{^sudo install -D -m 0755 -o root -g root \S+ /usr/local/bin/resque-pool-app$}))
      expect(setup["aws0"]).to include(a_string_matching(%r{^sudo install -D -m 0644 -o root -g root \S+ /etc/systemd/system/resque-pool@\.service$}))
    end

    it "reloads systemd after the unit files and before writing the manifest" do
      commands = setup["aws0"]
      reload = commands.index("sudo systemctl daemon-reload")
      expect(reload).to be > commands.index {|c| c.end_with?("/etc/systemd/system/caduceus@.service") }
      expect(reload).to be < commands.index {|c| c.end_with?("/etc/hgpacker/talaria.manifest") }
    end

    it "removes the uploaded temp file after each install" do
      uploads = setup["aws0"].filter_map {|c| c[%r{^sudo install .* (hgpacker-\h+) }, 1] }
      expect(uploads).not_to be_empty
      uploads.each {|tmp| expect(setup["aws0"]).to include("rm -f #{tmp}") }
    end

    it "enables and restarts each service on its own roles, defaults first, app additions after" do
      expect(restart.commands["aws0"]).to eq([
                                               "sudo systemctl enable resque-pool@talaria",
                                               "sudo systemctl reload-or-restart resque-pool@talaria",
                                               "sudo systemctl enable caduceus@talaria",
                                               "sudo systemctl reload-or-restart caduceus@talaria"
                                             ])
      expect(restart.commands["aws1"]).to eq([
                                               "sudo systemctl enable passenger@talaria",
                                               "sudo systemctl reload-or-restart passenger@talaria",
                                               "sudo systemctl enable caduceus@talaria",
                                               "sudo systemctl reload-or-restart caduceus@talaria"
                                             ])
      order = restart.all_commands.grep(%r{reload-or-restart}).map {|c| c.split.last }.uniq
      expect(order).to eq(%w[resque-pool@talaria passenger@talaria caduceus@talaria])
    end
  end

  context "with an app that sets nothing" do
    let(:setup) { Cap.run("plain", "hgpacker:setup").commands }
    let(:restart) { Cap.run("plain", "hgpacker:restart").commands }

    it "installs no packages and no files on a web host" do
      expect(setup["web0"]).to be_empty
    end

    it "starts nothing when a deploy fails" do
      expect(Cap.run("plain", "deploy:failed").all_commands).to be_empty
    end

    it "restarts only passenger" do
      expect(restart["web0"]).to eq(["sudo systemctl enable passenger@talaria", "sudo systemctl reload-or-restart passenger@talaria"])
    end
  end

  describe "hgpacker_servers" do
    def instances(*specs)
      { "Reservations" => [{ "Instances" => specs.map do |id, name, roles|
        tags = [{ "Key" => "Name", "Value" => name }]
        tags << { "Key" => "Roles", "Value" => roles } if roles
        { "InstanceId" => id, "State" => { "Name" => "running" }, "Tags" => tags }
      end }] }.to_json
    end

    it "gives each deploy host the roles from its own tag, so only :web hosts restart passenger" do
      env = { "DEPLOY_HOSTS" => "i-web,i-app", "FAKE_AWS_JSON" => instances(["i-web", "w", "web+app"], %w[i-app a app]) }
      expect(Cap.run("tagged", "hgpacker:restart", env: env).commands.keys).to eq(["i-web"])
    end

    it "gives an untagged host the stage's default roles" do
      env = { "DEPLOY_HOSTS" => "i-x", "FAKE_AWS_JSON" => instances(%w[i-x x]) }
      expect(Cap.run("tagged", "hgpacker:restart", env: env).commands.keys).to eq(["i-x"])
    end

    it "ignores DEPLOY_ROLES" do
      env = { "DEPLOY_HOSTS" => "i-a", "DEPLOY_ROLES" => "i-a=resque", "FAKE_AWS_JSON" => instances(%w[i-a a web]) }
      expect(Cap.run("tagged", "hgpacker:restart", env: env).commands.keys).to eq(["i-a"])
    end

    it "discovers the running instances, by Name tag plus the suffix, when DEPLOY_HOSTS is unset" do
      env = { "FAKE_AWS_JSON" => instances(["i-1", "aws1-next", "web+app+db"], %w[i-2 aws0-next app]) }
      expect(Cap.run("tagged", "hgpacker:restart", env: env).commands.keys).to eq(["aws1-next.us-east-1"])
    end

    it "fails the deploy when discovery finds nothing" do
      expect { Cap.run("tagged", "hgpacker:restart", env: { "FAKE_AWS_JSON" => instances }) }.to raise_error(%r{no instances tagged Application=talaria, Environment=tagged})
    end
  end
end
