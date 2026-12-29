RSpec.describe Vidar::HoneycombNotification do
  subject do
    described_class.new(
      github: "RenoFi/vidar",
      revision: "059082da8b8733d46a9a9a3d82e3a7afa8cf8cbd",
      revision_name: "Release 1.0.0",
      build_url: "https://ci.company.com/builds/123",
      deploy_config:
    )
  end

  let(:deploy_config) do
    Vidar::DeployConfig.new(
      name: "staging",
      url: "https://console.cloud.google.com/kubernetes/workload?namespace=foo",
      honeycomb_dataset: dataset
    )
  end

  let(:dataset) { "foo" }

  before { ENV["HONEYCOMB_API_KEY_FOO"] = "foo-secret" }
  after { ENV.delete("HONEYCOMB_API_KEY_FOO") }

  context "when not configured" do
    let(:dataset) { nil }

    it "does not send a success notification" do
      expect(subject.success).to be(false)
    end

    it "does not send a failure notification" do
      expect(subject.failure).to be(false)
    end
  end

  %i[success failure].each do |result|
    describe "##{result}" do
      it "sends a notification" do
        create_marker = stub_request(:post, "https://api.honeycomb.io/1/markers/__all__")
          .with(headers: {"Content-Type" => "application/json", "X-Honeycomb-Team" => "foo-secret"})
          .to_return(status: 201)

        expect(subject.public_send(result)).to be(true)
        expect(create_marker).to have_been_requested.once
      end
    end
  end

  describe "when the endpoint returns a non-201 status" do
    before do
      stub_request(:post, "https://api.honeycomb.io/1/markers/__all__").to_return(status: 500, body: "Server Error")
    end

    it "warns about the failure and returns false" do
      result = nil
      expect { result = subject.failure }.to output(/Honeycomb marker not created: status: 500/).to_stderr
      expect(result).to be(false)
    end
  end

  describe "when a network error occurs" do
    before do
      stub_request(:post, "https://api.honeycomb.io/1/markers/__all__").to_raise(Faraday::TimeoutError)
    end

    it "warns about the failure and returns false" do
      result = nil
      expect { result = subject.success }.to output(/Honeycomb marker request failed/).to_stderr
      expect(result).to be(false)
    end
  end

  describe "when the environment has no api key" do
    before do
      ENV.delete("HONEYCOMB_API_KEY_FOO")
      ENV["HONEYCOMB_API_KEY"] = "legacy-secret"
    end

    after { ENV.delete("HONEYCOMB_API_KEY") }

    it "is not configured" do
      expect(subject.configured?).to be(false)
    end

    it "does not make any HTTP requests" do
      expect(subject.success).to be(false)
      expect(a_request(:post, /honeycomb/)).not_to have_been_made
    end
  end
end
