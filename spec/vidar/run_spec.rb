RSpec.describe Vidar::Run do
  let(:deploy_config) { instance_double(Vidar::DeployConfig, https_proxy: nil) }

  before { allow(Vidar::Config).to receive(:deploy_config).and_return(deploy_config) }

  describe ".kubectl_envs_hash" do
    context "when no https_proxy is configured" do
      it "returns an empty hash" do
        expect(described_class.kubectl_envs_hash).to eq({})
      end
    end

    context "when https_proxy is configured" do
      let(:deploy_config) { instance_double(Vidar::DeployConfig, https_proxy: "http://proxy.internal:3128") }

      it "returns hash with HTTPS_PROXY key" do
        expect(described_class.kubectl_envs_hash).to eq({"HTTPS_PROXY" => "http://proxy.internal:3128"})
      end
    end
  end

  describe ".kubectl_envs_string" do
    context "when no https_proxy is configured" do
      it "returns an empty string" do
        expect(described_class.kubectl_envs_string).to eq("")
      end
    end

    context "when https_proxy is configured" do
      let(:deploy_config) { instance_double(Vidar::DeployConfig, https_proxy: "http://proxy.internal:3128") }

      it "returns HTTPS_PROXY= prefixed string" do
        expect(described_class.kubectl_envs_string).to eq("HTTPS_PROXY=http://proxy.internal:3128 ")
      end
    end
  end

  describe ".kubectl_capture3" do
    let(:namespace) { "staging" }

    before do
      allow(Vidar::Config).to receive(:get!).with(:namespace).and_return(namespace)
    end

    it "calls kubectl with the namespace flag" do
      expect(Open3).to receive(:capture3)
        .with({}, "kubectl", "-n", "staging", "get", "pods")
        .and_return(["output", "", double(success?: true)])

      described_class.kubectl_capture3("get pods", namespace: "staging")
    end

    it "returns stdout, stderr, and status" do
      allow(Open3).to receive(:capture3).and_return(["out", "err", double(success?: true)])
      stdout, stderr, status = described_class.kubectl_capture3("get pods", namespace: "staging")
      expect(stdout).to eq("out")
      expect(stderr).to eq("err")
      expect(status.success?).to be(true)
    end
  end

  describe ".docker_compose" do
    before do
      allow(Vidar::Config).to receive(:get!).and_call_original
      allow(Vidar::Config).to receive(:get!).with(:revision).and_return("abc123")
      allow(Vidar::Config).to receive(:get!).with(:current_branch).and_return("main")
    end

    it "runs compose with the compose file" do
      expect(described_class).to receive(:system)
        .with({}, "REVISION=abc123 CURRENT_BRANCH=main docker compose -f docker-compose.ci.yml build base")
        .and_return(true)

      described_class.docker_compose("build base")
    end

    it "adds extra compose files and env" do
      expect(described_class).to receive(:system)
        .with({"BUILDX_BUILDER" => "vidar"}, "REVISION=abc123 CURRENT_BRANCH=main docker compose -f docker-compose.ci.yml -f /tmp/override.yml build base")
        .and_return(true)

      described_class.docker_compose("build base", extra_files: ["/tmp/override.yml"], env: {"BUILDX_BUILDER" => "vidar"})
    end

    it "shell-escapes extra compose file paths" do
      expect(described_class).to receive(:system)
        .with({}, "REVISION=abc123 CURRENT_BRANCH=main docker compose -f docker-compose.ci.yml -f /tmp/a\\;b.yml build base")
        .and_return(true)

      described_class.docker_compose("build base", extra_files: ["/tmp/a;b.yml"])
    end
  end

  describe ".docker_compose_build" do
    it "builds without an override when the registry cache is off" do
      allow(Vidar::RegistryCache).to receive(:with_override).with(["base"]).and_yield(nil, {})
      expect(described_class).to receive(:docker_compose).with("build base", extra_files: [], env: {})

      described_class.docker_compose_build("base")
    end

    it "builds with the registry cache override when it is on" do
      allow(Vidar::RegistryCache).to receive(:with_override).with(%w[base test]).and_yield("/tmp/override.yml", {"BUILDX_BUILDER" => "vidar"})
      expect(described_class).to receive(:docker_compose)
        .with("build base test", extra_files: ["/tmp/override.yml"], env: {"BUILDX_BUILDER" => "vidar"})

      described_class.docker_compose_build("base test")
    end
  end
end
