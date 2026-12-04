# frozen_string_literal: true

RSpec.describe Capistrano::Hgpacker::Servers do
  def instance(id, name, roles = "", state = "running")
    described_class::Instance.new(id, name, roles.split("+"), state)
  end

  let(:calls) { [] }
  let(:found) { [] }
  let(:aws) { ->(args) { calls << args && found } }

  def resolve(hosts: nil, **options)
    described_class.resolve(hosts: hosts, application: "talaria", stage: "production", aws: aws, **options)
  end

  describe ".resolve with DEPLOY_HOSTS" do
    it "looks the ids up and uses each instance's Roles tag, with the id as the host" do
      found.push(instance("i-b", "aws1-next", "app"), instance("i-a", "aws0-next", "web+app+db"))
      expect(resolve(hosts: "i-a,i-b")).to eq([["i-a", %i[web app db]], ["i-b", [:app]]])
      expect(calls).to eq([["--instance-ids", "i-a", "i-b"]])
    end

    it "ignores host_suffix" do
      found.push(instance("i-a", "aws0-next", "app"))
      expect(resolve(hosts: "i-a", host_suffix: ".us-east-1")).to eq([["i-a", [:app]]])
    end

    it "gives an untagged instance web, app and db" do
      found.push(instance("i-a", "x"))
      expect(resolve(hosts: "i-a")).to eq([["i-a", %i[web app db]]])
    end

    it "gives an untagged instance the stage's default_roles instead" do
      found.push(instance("i-a", "x"))
      expect(resolve(hosts: "i-a", default_roles: %w[web app])).to eq([["i-a", %i[web app]]])
    end

    it "fails for an untagged instance when the default is empty" do
      found.push(instance("i-a", "x"))
      expect { resolve(hosts: "i-a", default_roles: []) }.to raise_error(ArgumentError, %r{i-a has no Roles tag})
    end

    it "fails when an id isn't returned" do
      found.push(instance("i-a", "x", "app"))
      expect { resolve(hosts: "i-a, i-z") }.to raise_error(ArgumentError, %r{i-z not found})
    end
  end

  describe ".resolve without DEPLOY_HOSTS" do
    it "finds running instances by Application and Environment, host being Name plus suffix, sorted" do
      found.push(instance("i-b", "aws1-next", "web+app"), instance("i-a", "aws0-next", "app"))
      expect(resolve(host_suffix: ".us-east-1")).to eq([["aws0-next.us-east-1", [:app]], ["aws1-next.us-east-1", %i[web app]]])
      expect(calls).to eq([["--filters", "Name=instance-state-name,Values=pending,running,stopping,stopped", "Name=tag:Application,Values=talaria", "Name=tag:Environment,Values=production"]])
    end

    it "finds instances by Name tag when names are given" do
      found.push(instance("i-a", "aws0", "app"))
      expect(resolve(names: %w[aws0])).to eq([["aws0", [:app]]])
      expect(calls).to eq([["--filters", "Name=instance-state-name,Values=pending,running,stopping,stopped", "Name=tag:Name,Values=aws0"]])
    end

    it "fails when nothing is found" do
      expect { resolve }.to raise_error(ArgumentError, %r{no instances tagged Application=talaria, Environment=production})
    end

    it "fails, saying so, when a matching instance is stopped, even if others are running" do
      found.push(instance("i-a", "aws0", "app"), instance("i-b", "aws1", "app", "stopped"))
      expect { resolve }.to raise_error(ArgumentError, %r{i-b \(aws1\) is stopped; start it before deploying})
    end

    it "fails, saying so, when a named instance is stopped" do
      found.push(instance("i-a", "aws0", "app", "stopped"))
      expect { resolve(names: %w[aws0]) }.to raise_error(ArgumentError, %r{i-a \(aws0\) is stopped; start it})
    end

    it "asks to wait for an instance that is stopping or pending" do
      found.push(instance("i-a", "aws0", "app", "stopping"))
      expect { resolve }.to raise_error(ArgumentError, %r{i-a \(aws0\) is stopping; wait until it is running})
    end

    it "fails when a requested name isn't found" do
      found.push(instance("i-a", "aws0", "app"))
      expect { resolve(names: %w[aws0 aws1]) }.to raise_error(ArgumentError, %r{no instance named aws1})
    end

    it "fails for an instance with no Name tag" do
      found.push(instance("i-a", nil, "app"))
      expect { resolve }.to raise_error(ArgumentError, %r{i-a has no Name tag})
    end

    it "gives an untagged instance web, app and db" do
      found.push(instance("i-a", "aws0"))
      expect(resolve).to eq([["aws0", %i[web app db]]])
    end

    it "fails for a Name tag that isn't a plain hostname" do
      ["-oProxyCommand=x", "a b", "a;b", "a/b"].each do |name|
        found.replace([instance("i-a", name, "app")])
        expect { resolve }.to raise_error(ArgumentError, %r{isn't a plain hostname})
      end
    end

    it "fails for an untagged instance when the default is empty" do
      found.push(instance("i-a", "aws0"))
      expect { resolve(default_roles: []) }.to raise_error(ArgumentError, %r{aws0 has no Roles tag})
    end
  end

  describe ".parse_instances" do
    it "reads id, Name and Roles from describe-instances output" do
      json = { "Reservations" => [{ "Instances" => [
        { "InstanceId" => "i-a", "State" => { "Name" => "running" }, "Tags" => [{ "Key" => "Name", "Value" => "aws0" }, { "Key" => "Roles", "Value" => "web+app" }] },
        { "InstanceId" => "i-b", "State" => { "Name" => "stopped" } }
      ] }] }.to_json
      expect(described_class.parse_instances(json)).to eq([described_class::Instance.new("i-a", "aws0", %w[web app], "running"), described_class::Instance.new("i-b", nil, [], "stopped")])
    end
  end

  describe ".instances" do
    it "looks up DEPLOY_HOSTS ids, without validating them" do
      found.push(instance("i-a", nil))
      expect(described_class.instances(hosts: "i-a", application: "talaria", stage: "production", aws: aws)).to eq(found)
      expect(calls).to eq([["--instance-ids", "i-a"]])
    end

    it "otherwise filters by Application and Environment, and returns stopped instances too" do
      found.push(instance("i-a", "aws0", "web", "stopped"))
      expect(described_class.instances(hosts: nil, application: "talaria", stage: "production", aws: aws)).to eq(found)
      expect(calls.first).to include("Name=tag:Application,Values=talaria", "Name=tag:Environment,Values=production")
    end
  end
end
