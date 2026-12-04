# frozen_string_literal: true

require "tmpdir"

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

  describe "hgpacker:doctor" do
    def instances(*specs)
      { "Reservations" => [{ "Instances" => specs.map do |id, name, roles|
        tags = [{ "Key" => "Name", "Value" => name }]
        tags << { "Key" => "Roles", "Value" => roles } if roles
        { "InstanceId" => id, "State" => { "Name" => "running" }, "Tags" => tags }
      end }] }.to_json
    end

    let(:fleet) { { "FAKE_AWS_JSON" => instances(["i-1", "aws0", "web+app+db"]) } }

    it "runs after cap's own doctor, and exits 0 for a conforming stage" do
      run = Cap.run("healthy", "doctor", "--trace", env: fleet)
      expect(run.executed_tasks).to include("doctor", "hgpacker:doctor")
      expect(run.executed_tasks.index("hgpacker:doctor")).to be > run.executed_tasks.index("doctor")
      expect(run.output).to include("12 passed, 0 warning(s), 0 failed")
    end

    it "exits non-zero, and still runs every check, when one fails" do
      run = Cap.run("production", "hgpacker:doctor", allow_failure: true)
      expect(run.status.exitstatus).to eq(1)
      expect(run.output).to match(%r{deploy user +PASS.*\n.*passenger +PASS.*\n.*servers +FAIL.*\n.*\n.*linked log +WARN.*\n.*hard-coded hosts +PASS}m)
    end

    it "reports a failed lookup instead of failing to load the stage" do
      run = Cap.run("healthy", "hgpacker:doctor", env: { "FAKE_AWS_JSON" => "" }, allow_failure: true)
      expect(run.output).to include("lookup failed")
    end

    it "fails discovery with resolve's own error when an instance is stopped" do
      json = JSON.parse(instances(["i-1", "aws0", "web+app+db"]))
      json["Reservations"][0]["Instances"][0]["State"]["Name"] = "stopped"
      run = Cap.run("healthy", "hgpacker:doctor", env: { "FAKE_AWS_JSON" => json.to_json }, allow_failure: true)
      expect(run.status.exitstatus).to eq(1)
      expect(run.output).to match(%r{discovery +FAIL.*is stopped; start it before deploying})
    end

    it "fails when no discovered host has the db role" do
      run = Cap.run("healthy", "hgpacker:doctor", env: { "FAKE_AWS_JSON" => instances(["i-1", "aws0", "web+resque"]) }, allow_failure: true)
      expect(run.output).to match(%r{db role +FAIL})
    end

    it "sends no command to any host" do
      expect(Cap.run("healthy", "hgpacker:doctor", env: fleet).all_commands).to be_empty
    end
  end

  describe "hgpacker:verify", :aggregate_failures do
    let(:report) { File.join(Dir.mktmpdir, "report.json") }
    let(:run) { Cap.run("production", "hgpacker:verify", "--trace", env: { "HGPACKER_VERIFY_REPORT" => report, "LOG_LEVEL" => "debug" }, allow_failure: true) }
    let(:results) { run && JSON.parse(File.read(report)) }

    it "runs the checks, then an app's hooked checks, then the report" do
      order = %w[hgpacker:verify:checks app:verify_extra hgpacker:verify:report]
      expect(run.executed_tasks & order).to eq(order)
    end

    it "does not run deploy:check or setup, so it cannot rewrite the manifest" do
      expect(run.executed_tasks).not_to include("deploy:check", "hgpacker:setup")
      expect(run.all_commands.grep(%r{\bsudo install\b})).to be_empty
    end

    it "exits non-zero when any check failed (a dry run finds nothing on the hosts)" do
      expect(run.status).not_to be_success
    end

    it "checks units by role: web hosts have passenger and lack resque, resque hosts the reverse" do
      by_host = results.group_by {|r| r["host"] }.transform_values {|rs| rs.map {|r| r["name"] } }
      expect(by_host["aws1"]).to include("passenger@talaria is active", "resque-pool@talaria is absent")
      expect(by_host["aws1"]).not_to include("resque-pool@talaria is active")
      expect(by_host["aws0"]).to include("resque-pool@talaria is active", "passenger@talaria is absent", "extra cron check")
      expect(by_host["aws1"]).not_to include("extra cron check")
    end

    it "reports name, host, role, status, detail and duration for each check" do
      expect(results).to all(include("name", "host", "role", "status", "detail", "duration"))
    end

    it "runs the in-app script in the release with the host's roles, and no deploy-time secrets" do
      command = run.commands["aws1"].find {|c| c.include?("rails runner") }
      expect(command).to start_with("cd /var/www/talaria/current && ")
      expect(command).to include("base64 -d", "HGPACKER_ROLES=web+app+db", "RAILS_ENV=production", "bin/rails runner -")
    end

    it "records one failed entry when the in-app script gives no results" do
      app = results.find {|r| r["host"] == "aws1" && r["name"] == "in-app checks ran" }
      expect(app).to include("status" => "fail")
      expect(app["detail"]).to include("no output from the in-app script")
    end

    it "skips the manifest check from a checkout that is not the deployed ref" do
      manifest = results.find {|r| r["host"] == "aws1" && r["name"] == "manifest matches" }
      expect(manifest["detail"]).to include("skipped: checkout is not the deployed ref")
    end
  end
end
