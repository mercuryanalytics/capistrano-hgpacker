# frozen_string_literal: true

require "open3"
require "socket"

# Runs files/verify_app.rb under plain ruby with stand-ins for the app's constants,
# the way `bin/rails runner -` would define the real ones.
RSpec.describe "verify_app.rb", type: :task do
  let(:script) { File.join(Capistrano::Hgpacker::FILES_PATH, "verify_app.rb") }
  let(:active_record) do
    <<~RUBY
      module ActiveRecord; class Base; def self.connection = new; def select_value(_sql) = #{db_value}; end; end
    RUBY
  end
  let(:db_value) { 1 }

  def run_script(prelude, env = {})
    output, = Open3.capture2e({ "HGPACKER_TIMEOUT" => "1" }.merge(env), "ruby", "-e", "#{prelude}\n#{File.read(script)}")
    JSON.parse(output.lines.grep(%r{\AHGPACKER_VERIFY_RESULTS }).last.delete_prefix("HGPACKER_VERIFY_RESULTS ")).to_h {|r| [r["name"], r] }
  end

  it "passes the database check when select 1 returns 1" do
    expect(run_script(active_record)["database select 1"]).to include("status" => "pass", "role" => "db")
  end

  it "fails it, with the reason, when the connection raises" do
    result = run_script("module ActiveRecord; class Base; def self.connection = raise(IOError, 'no route'); end; end")
    expect(result["database select 1"]).to include("status" => "fail", "detail" => "IOError: no route")
  end

  it "skips the database check without ActiveRecord" do
    expect(run_script("")).to be_empty
  end

  it "pings the app's redis expression, and fails on a bad reply" do
    prelude = "REDIS = Struct.new(:reply) { def ping = reply }"
    expect(run_script(prelude, "HGPACKER_REDIS" => "REDIS.new('PONG')")["redis ping"]).to include("status" => "pass")
    expect(run_script(prelude, "HGPACKER_REDIS" => "REDIS.new('LOADING')")["redis ping"]).to include("status" => "fail")
  end

  it "does not ping without a configured redis" do
    expect(run_script("")).not_to have_key("redis ping")
  end

  context "with the resque role" do
    let(:env) { { "HGPACKER_ROLES" => "app+resque" } }

    it "passes when a worker on this host is registered" do
      result = run_script("require 'socket'; Resque = Struct.new(:x) { def self.workers = ['#{Socket.gethostname}:42:default'] }", env)
      expect(result["resque workers registered"]).to include("status" => "pass", "detail" => "1 worker(s)")
    end

    it "fails when only other hosts' workers are registered" do
      result = run_script("Resque = Struct.new(:x) { def self.workers = ['elsewhere:42:default'] }", env)
      expect(result["resque workers registered"]).to include("status" => "fail")
    end

    it "does not check workers on a host without the role" do
      prelude = "Resque = Struct.new(:x) { def self.workers = [] }"
      expect(run_script(prelude, "HGPACKER_ROLES" => "web")).not_to have_key("resque workers registered")
    end
  end

  it "fails a check that outlasts the timeout" do
    prelude = "module ActiveRecord; class Base; def self.connection = new; def select_value(_sql) = sleep(3); end; end"
    expect(run_script(prelude)["database select 1"]).to include("status" => "fail", "detail" => "timed out after 1s")
  end
end
