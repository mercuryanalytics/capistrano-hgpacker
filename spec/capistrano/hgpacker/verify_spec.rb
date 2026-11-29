# frozen_string_literal: true

RSpec.describe Capistrano::Hgpacker::Verify do
  describe Capistrano::Hgpacker::Verify::Recorder do
    subject(:recorder) { described_class.new }

    def record(name = "c", **options, &block) = recorder.check(name, host: "aws0", **options, &block)

    it "records a pass, with a String result as the detail" do
      record("units") { "all active" }
      expect(recorder.results.first.to_h).to include("name" => "units", "host" => "aws0", "status" => "pass", "detail" => "all active")
    end

    it "records a false or nil result as a failure" do
      record("a") { false }
      record("b") { nil }
      expect(recorder.results.map(&:status)).to eq(%w[fail fail])
    end

    it "records a raise as a failure and carries on" do
      record("boom") { raise ArgumentError, "bad\nsecond line" }
      record("after") { true }
      expect(recorder.results.map(&:status)).to eq(%w[fail pass])
      expect(recorder.results.first.detail).to eq("ArgumentError: bad")
    end

    it "fails a check that outlasts its timeout" do
      record("hang", timeout: 0.05) { sleep 2 }
      expect(recorder.results.first).to have_attributes(status: "fail", detail: "timed out after 0.05s")
    end

    it "skips checks named in skip" do
      record("noisy", skip: ["noisy"]) { false }
      expect(recorder.results).to be_empty
    end

    it "keeps results from concurrent hosts" do
      Array.new(8) {|i| Thread.new { 10.times { recorder.check("c", host: "h#{i}") { true } } } }.each(&:join)
      expect(recorder.results.size).to eq(80)
    end

    it "reports failures, JSON, and a summary" do
      record("ok") { true }
      record("bad") { raise "nope" }
      expect(recorder).to be_failed
      expect(JSON.parse(recorder.to_json).map {|r| r["status"] }).to eq(%w[pass fail])
      expect(recorder.summary).to include("FAIL bad - RuntimeError: nope", "1/2 checks passed")
    end
  end

  describe ".parse_app_output" do
    let(:entries) { [{ "name" => "database select 1", "status" => "pass" }] }

    it "reads the results line among other output" do
      output = "warning: x\n#{described_class::MARKER}#{JSON.generate(entries)}\n"
      expect(described_class.parse_app_output(output)).to eq(entries)
    end

    it "is nil without a results line or with a mangled one" do
      expect(described_class.parse_app_output("Error booting\n")).to be_nil
      expect(described_class.parse_app_output("#{described_class::MARKER}[{")).to be_nil
    end

    it "explains a missing results line from the output's tail" do
      expect(described_class.app_failure_detail("a\nb\nc\nd\n")).to eq("no results from the in-app script: b c d")
      expect(described_class.app_failure_detail("")).to eq("no output from the in-app script")
    end
  end

  describe ".partition_units" do
    let(:services) do
      { "resque-pool@talaria" => { roles: :resque }, "passenger@talaria" => { roles: :web }, "caduceus@talaria" => { roles: %i[app cron] } }
    end

    it "separates the units a host's roles call for from those it lacks" do
      present, absent = described_class.partition_units(services, %w[web app])
      expect(present).to eq([["passenger@talaria", "web"], ["caduceus@talaria", "app"]])
      expect(absent).to eq([["resque-pool@talaria", "resque"]])
    end
  end

  describe ".journal_errors" do
    it "drops blank lines, journalctl's banners, and ignored patterns" do
      journal = "-- No entries --\n\nNov 29 app[1]: boom\nNov 29 app[1]: known noise\n"
      expect(described_class.journal_errors(journal, [%r{known noise}])).to eq(["Nov 29 app[1]: boom"])
    end
  end
end
