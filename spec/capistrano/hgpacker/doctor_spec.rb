# frozen_string_literal: true

RSpec.describe Capistrano::Hgpacker::Doctor do
  def self.instance(id, name, roles = []) = Capistrano::Hgpacker::Servers::Instance.new(id, name, roles, "running")
  def instance(...) = self.class.instance(...)

  def context(**overrides)
    described_class::Context.new(
      application: "talaria", stages: %w[production staging],
      deploy_to: "/var/www/talaria", users: %w[deployer], passenger_tasks: false, passenger_settings: [],
      servers_call: { default_roles: %w[web app db] }, declared_hosts: ["aws0"], server_hostnames: ["aws0"],
      instances: [instance("i-1", "aws0")], lookup_error: nil, linked_dirs: ["log"], config_files: {}, task_files: {}
    ).tap {|c| overrides.each {|k, v| c[k] = v } }
  end

  def statuses(**overrides) = described_class.run(context(**overrides)).to_h {|r| [r.name, r.status] }

  it "passes a conforming config" do
    expect(described_class.run(context)).to all(have_attributes(status: :pass))
  end

  describe "failures" do
    {
      "an application name with a dot" => [{ application: "my.app" }, "names"],
      "a stage name with a space" => [{ stages: ["pro duction"] }, "names"],
      "a custom deploy_to" => [{ deploy_to: "/srv/talaria" }, "deploy_to"],
      "another deploy user" => [{ users: %w[deployer ubuntu] }, "deploy user"],
      "no deploy user" => [{ users: [] }, "deploy user"],
      "a passenger task" => [{ passenger_tasks: true }, "passenger"],
      "a passenger setting" => [{ passenger_settings: [:passenger_restart_with_touch] }, "passenger"],
      "a hard-coded server" => [{ server_hostnames: %w[aws0 other] }, "servers"],
      "no hgpacker_servers call" => [{ servers_call: nil }, "servers"],
      "an AWS lookup failure" => [{ instances: nil, lookup_error: "aws ec2 describe-instances failed: x" }, "discovery"],
      "no instances" => [{ instances: [] }, "discovery"],
      "no web host" => [{ instances: [instance("i-1", "a", %w[resque db])] }, "web role"],
      "no db host" => [{ instances: [instance("i-1", "a", %w[web resque])] }, "db role"],
      "a Name that is not a hostname" => [{ instances: [instance("i-1", "web 1")] }, "host names"],
      "a missing Name" => [{ instances: [instance("i-1", nil)] }, "host names"]
    }.each do |description, (overrides, name)|
      it "fails #{name} for #{description}" do
        expect(statuses(**overrides)[name]).to eq(:fail)
      end
    end

    it "gives an untagged instance the stage's default roles" do
      expect(statuses(instances: [instance("i-1", "a")])).to include("web role" => :pass, "db role" => :pass)
    end

    it "doesn't give an untagged instance roles the stage doesn't default" do
      expect(statuses(instances: [instance("i-1", "a")], servers_call: { default_roles: %w[web app] })["db role"]).to eq(:fail)
    end

    it "suggests signing in when the lookup failed for credentials" do
      result = described_class.run(context(instances: nil, lookup_error: "Unable to locate credentials")).find {|r| r.name == "discovery" }
      expect(result.detail).to include("aws sso login")
    end

    it "names the smallest fix" do
      result = described_class.run(context(deploy_to: "/srv/talaria")).find {|r| r.name == "deploy_to" }
      expect(result.fix).to eq('remove your :deploy_to, or set it to "/var/www/talaria"')
    end
  end

  describe "warnings" do
    it "warns when log is not linked" do
      expect(statuses(linked_dirs: [])["linked log"]).to eq(:warn)
    end

    it "warns, rather than failing, on a bad Name when DEPLOY_HOSTS selects the hosts" do
      expect(statuses(servers_call: { hosts: "i-1", default_roles: %w[web app db] }, instances: [instance("i-1", nil)])["host names"]).to eq(:warn)
    end

    it "warns that shared/log links nothing" do
      expect(statuses(linked_dirs: ["shared/log"])["linked log"]).to eq(:warn)
    end

    it "warns about an instance id or an IP in the stage config" do
      expect(statuses(config_files: { "config/deploy/production.rb" => "server \"10.0.0.4\"\n" })["hard-coded hosts"]).to eq(:warn)
      expect(statuses(config_files: { "config/deploy/production.rb" => "ENV[\"X\"] = \"i-0123456789abcdef0\"\n" })["hard-coded hosts"]).to eq(:warn)
    end

    it "ignores commented-out lines" do
      expect(statuses(config_files: { "config/deploy/production.rb" => "# server \"10.0.0.4\"\n" })["hard-coded hosts"]).to eq(:pass)
    end

    it "warns when the app restarts resque-pool itself" do
      files = { "lib/capistrano/tasks/app.rake" => "execute :sudo, :systemctl, :restart, \"resque-pool@\#{fetch(:application)}\"\n" }
      expect(statuses(task_files: files)["resque restart"]).to eq(:warn)
    end

    it "does not count mentioning the unit as restarting it" do
      files = { "config/deploy.rb" => "set :hgpacker_services, \"resque-pool@talaria\" => nil\n" }
      expect(statuses(config_files: files)["resque restart"]).to eq(:pass)
    end
  end

  it "keeps going when a check itself raises" do
    results = described_class.run(context(stages: nil))
    expect(results.find {|r| r.name == "names" }).to have_attributes(status: :fail, detail: %r{check itself failed})
    expect(results.size).to be > 5
  end

  describe Capistrano::Hgpacker::Doctor::Printer do
    let(:results) { [Capistrano::Hgpacker::Doctor.pass("a", "fine"), Capistrano::Hgpacker::Doctor.warning("bb", "hmm", "do x"), Capistrano::Hgpacker::Doctor.failure("c", "bad", "do y")] }
    let(:output) { capture_stdout { described_class.new.call(results) } }

    def capture_stdout
      original = $stdout
      $stdout = StringIO.new
      yield
      $stdout.string
    ensure
      $stdout = original
    end

    it "prints a title, then an aligned table indented four spaces, like cap doctor" do
      expect(output).to start_with("\nhgpacker (3 checks)\n    a  PASS fine\n    bb WARN hmm\n    c  FAIL bad\n")
    end

    it "lists the fixes, then the counts" do
      expect(output).to end_with("\n    bb: do x\n    c: do y\n    \n    1 passed, 1 warning(s), 1 failed\n    \n")
    end
  end
end
