# frozen_string_literal: true

RSpec.describe Capistrano::Hgpacker::Servers do
  describe ".parse" do
    it "reads each host's roles from DEPLOY_ROLES, split on +" do
      expect(described_class.parse("i-a,i-b", "i-a=web+app+db,i-b=app")).to eq([["i-a", %i[web app db]], ["i-b", [:app]]])
    end

    it "gives a host without a tag the default roles" do
      expect(described_class.parse("i-a,i-b", "i-a=app", default_roles: %w[web app])).to eq([["i-a", [:app]], ["i-b", %i[web app]]])
    end

    it "fails for an untagged host when there is no default" do
      expect { described_class.parse("i-a,i-b", "i-a=app") }.to raise_error(ArgumentError, %r{i-b has no Roles tag})
    end

    it "ignores roles for hosts that aren't being deployed and tolerates spacing" do
      expect(described_class.parse(" i-a , ", "i-z=web, i-a = app ")).to eq([["i-a", [:app]]])
    end

    it "fails when no hosts were selected" do
      expect { described_class.parse("", "i-a=app") }.to raise_error(ArgumentError, %r{DEPLOY_HOSTS is empty})
      expect { described_class.parse(nil, nil) }.to raise_error(ArgumentError, %r{DEPLOY_HOSTS is empty})
    end
  end
end
