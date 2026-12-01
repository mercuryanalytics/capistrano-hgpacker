# frozen_string_literal: true

require "open3"
require "socket"

RSpec.describe "verify_app.rb", :aggregate_failures, type: :task do
  subject(:results) do
    base = { "HGPACKER_TIMEOUT" => "1", "HGPACKER_MARKER" => Capistrano::Hgpacker::Verify::MARKER }
    output, = Open3.capture2e(base.merge(env), "ruby", "-e", "#{prelude}\n#{File.read(script)}")
    entries = Capistrano::Hgpacker::Verify.parse_app_output(output)
    raise "no results line:\n#{output}" unless entries

    entries.to_h {|r| [r["name"], r] }
  end

  let(:script) { File.join(Capistrano::Hgpacker::FILES_PATH, "verify_app.rb") }
  let(:prelude) { "" }
  let(:env) { {} }
  let(:db_value) { 1 }
  let(:active_record) do
    "module ActiveRecord; class Base; def self.connection = new; def select_value(_sql) = #{db_value}; end; end"
  end

  context "with ActiveRecord" do
    let(:prelude) { active_record }

    it "passes the database check when select 1 returns 1" do
      expect(results["database select 1"]).to include("status" => "pass", "role" => "db")
    end

    context "when the query outlasts the timeout" do
      let(:db_value) { "sleep(3)" }

      it "fails the check" do
        expect(results["database select 1"]).to include("status" => "fail", "detail" => "timed out after 1s")
      end
    end
  end

  context "when the connection raises" do
    let(:prelude) { "module ActiveRecord; class Base; def self.connection = raise(IOError, 'no route'); end; end" }

    it "fails the database check with the reason" do
      expect(results["database select 1"]).to include("status" => "fail", "detail" => "IOError: no route")
    end
  end

  context "without ActiveRecord or redis" do
    it "runs no checks" do
      expect(results).to be_empty
    end
  end

  context "with a redis expression" do
    let(:prelude) { "REDIS = Struct.new(:reply) { def ping = reply }" }

    context "when it answers PONG" do
      let(:env) { { "HGPACKER_REDIS" => "REDIS.new('PONG')" } }

      it "passes" do
        expect(results["redis ping"]).to include("status" => "pass")
      end
    end

    context "when it answers LOADING" do
      let(:env) { { "HGPACKER_REDIS" => "REDIS.new('LOADING')" } }

      it "fails" do
        expect(results["redis ping"]).to include("status" => "fail")
      end
    end
  end

  context "with the resque role" do
    let(:env) { { "HGPACKER_ROLES" => "app+resque" } }
    let(:workers) { ["#{Socket.gethostname}:42:default"] }
    let(:prelude) { "Resque = Struct.new(:x) { def self.workers = #{workers.inspect} }" }

    it "passes when a worker on this host is registered" do
      expect(results["resque workers registered"]).to include("status" => "pass", "detail" => "1 worker(s)")
    end

    context "when only other hosts' workers are registered" do
      let(:workers) { ["elsewhere:42:default"] }

      it "fails" do
        expect(results["resque workers registered"]).to include("status" => "fail")
      end
    end

    context "without the role" do
      let(:env) { { "HGPACKER_ROLES" => "web" } }

      it "does not check workers" do
        expect(results).not_to have_key("resque workers registered")
      end
    end
  end
end
