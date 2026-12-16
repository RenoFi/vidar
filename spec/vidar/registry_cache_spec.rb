RSpec.describe Vidar::RegistryCache do
  let(:success) { instance_double(Process::Status, success?: true) }
  let(:failure) { instance_double(Process::Status, success?: false) }

  before do
    allow(Vidar::Config).to receive(:get).and_call_original
    allow(Vidar::Config).to receive(:get!).and_call_original
    allow(Vidar::Config).to receive(:get!).with(:image).and_return("registry.example.com/app")
    allow(Vidar::Config).to receive(:get!).with(:current_branch).and_return("feature-x")
    allow(Vidar::Config).to receive(:get!).with(:default_branch).and_return("main")
  end

  around do |example|
    original = ENV.delete(described_class::ENV_FLAG)
    example.run
  ensure
    original.nil? ? ENV.delete(described_class::ENV_FLAG) : ENV[described_class::ENV_FLAG] = original
  end

  describe ".enabled?" do
    it "is off by default" do
      expect(described_class.enabled?).to be(false)
    end

    it "is on when registry_cache is true in vidar.yml" do
      allow(Vidar::Config).to receive(:get).with(:registry_cache).and_return(true)
      expect(described_class.enabled?).to be(true)
    end

    it "is on when VIDAR_REGISTRY_CACHE is truthy" do
      ENV[described_class::ENV_FLAG] = "1"
      expect(described_class.enabled?).to be(true)
    end

    it "lets VIDAR_REGISTRY_CACHE turn off a vidar.yml opt-in" do
      allow(Vidar::Config).to receive(:get).with(:registry_cache).and_return(true)
      ENV[described_class::ENV_FLAG] = "false"
      expect(described_class.enabled?).to be(false)
    end

    it "ignores an empty VIDAR_REGISTRY_CACHE" do
      allow(Vidar::Config).to receive(:get).with(:registry_cache).and_return(true)
      ENV[described_class::ENV_FLAG] = ""
      expect(described_class.enabled?).to be(true)
    end
  end

  describe ".ref" do
    it "builds a per-service, per-branch cache tag on the vidar image" do
      expect(described_class.ref("base", "main")).to eq("registry.example.com/app:buildcache-base.main")
    end

    it "keeps service and branch pairs that join to the same text apart" do
      expect(described_class.ref("base", "release-main")).not_to eq(described_class.ref("base-release", "main"))
    end

    it "normalizes the branch, so a dot in it can't be read as the separator" do
      expect(described_class.ref("base", "x.main")).not_to eq(described_class.ref("base.x", "main"))
    end

    it "keeps the tag within docker's 128 character limit" do
      ref = described_class.ref("release", "b" * 200)
      expect(ref.split(":").last.length).to eq(128)
    end

    it "keeps long branch names that share a prefix apart" do
      one = described_class.ref("release", "#{"a" * 109}-one")
      two = described_class.ref("release", "#{"a" * 109}-two")

      expect(one).not_to eq(two)
      expect([one, two].map { |ref| ref.split(":").last.length }).to all(be <= 128)
    end

    it "leaves tags within the limit unchanged" do
      branch = "b" * (128 - "buildcache-release.".length)
      expect(described_class.ref("release", branch)).to end_with(":buildcache-release.#{branch}")
    end
  end

  describe ".override_yaml" do
    subject(:override) { YAML.safe_load(described_class.override_yaml(%w[base release])) }

    it "imports the current and default branch caches and exports the current branch cache with mode=max" do
      expect(override["services"]["base"]["build"]).to eq(
        "cache_from" => [
          "type=registry,ref=registry.example.com/app:buildcache-base.feature-x",
          "type=registry,ref=registry.example.com/app:buildcache-base.main"
        ],
        "cache_to" => [
          "type=registry,ref=registry.example.com/app:buildcache-base.feature-x,mode=max,oci-mediatypes=true,image-manifest=true,ignore-error=true"
        ]
      )
      expect(override["services"].keys).to eq(%w[base release])
    end

    it "only adds build cache settings, leaving image and other keys to the compose file" do
      expect(override["services"]["release"].keys).to eq(["build"])
      expect(override["services"]["release"]["build"].keys).to eq(%w[cache_from cache_to])
    end

    context "when the default branch name has characters a tag can't hold" do
      before { allow(Vidar::Config).to receive(:get!).with(:default_branch).and_return("release/1") }

      it "normalizes it the same way as the current branch" do
        expect(override["services"]["base"]["build"]["cache_from"]).to include(
          "type=registry,ref=registry.example.com/app:buildcache-base.release-1"
        )
      end
    end

    context "when building the default branch" do
      before { allow(Vidar::Config).to receive(:get!).with(:current_branch).and_return("main") }

      it "imports the default branch cache once" do
        expect(override["services"]["base"]["build"]["cache_from"]).to eq(
          ["type=registry,ref=registry.example.com/app:buildcache-base.main"]
        )
      end
    end
  end

  describe ".builder_env" do
    def stub_capture(*command, stdout: "", status: success)
      allow(Open3).to receive(:capture3).with(*command).and_return([stdout, "", status])
    end

    context "when the current builder uses the docker-container driver" do
      before { stub_capture("docker buildx inspect", stdout: "Name:   ci\nDriver: docker-container\n") }

      it "keeps the current builder" do
        expect(described_class.builder_env).to eq({})
      end
    end

    context "when the current builder uses the docker driver with the containerd image store" do
      before do
        stub_capture("docker buildx inspect", stdout: "Name:   default\nDriver: docker\n")
        stub_capture("docker", "info", "--format", "{{json .DriverStatus}}", stdout: '[["driver-type","io.containerd.snapshotter.v1"]]')
      end

      it "keeps the current builder" do
        expect(described_class.builder_env).to eq({})
      end
    end

    context "when the current builder uses the docker driver with the classic image store" do
      before do
        stub_capture("docker buildx inspect", stdout: "Name:   default\nDriver: docker\n")
        stub_capture("docker", "info", "--format", "{{json .DriverStatus}}", stdout: '[["Backing Filesystem","extfs"]]')
      end

      it "reuses an existing vidar builder" do
        stub_capture("docker", "buildx", "inspect", "vidar", stdout: "Name:   vidar\nDriver: docker-container\n")
        expect(Open3).not_to receive(:capture3).with("docker", "buildx", "create", any_args)

        expect(described_class.builder_env).to eq("BUILDX_BUILDER" => "vidar")
      end

      it "creates a docker-container vidar builder when there is none" do
        stub_capture("docker", "buildx", "inspect", "vidar", status: failure)
        expect(Open3).to receive(:capture3)
          .with("docker", "buildx", "create", "--name", "vidar", "--driver", "docker-container", "--bootstrap")
          .and_return(["", "", success])

        expect { expect(described_class.builder_env).to eq("BUILDX_BUILDER" => "vidar") }.to output(/Creating/).to_stdout
      end

      it "returns nil when the builder cannot be created" do
        stub_capture("docker", "buildx", "inspect", "vidar", status: failure)
        stub_capture("docker", "buildx", "create", "--name", "vidar", "--driver", "docker-container", "--bootstrap", status: failure)

        expect { expect(described_class.builder_env).to be_nil }.to output(/could not create/).to_stdout
      end
    end

    context "when registry_cache_builder is set in vidar.yml" do
      before { allow(Vidar::Config).to receive(:get).with(:registry_cache_builder).and_return("ci-builder") }

      it "uses that builder without inspecting the current one" do
        stub_capture("docker", "buildx", "inspect", "ci-builder", stdout: "Name:   ci-builder\nDriver: docker-container\n")
        expect(Open3).not_to receive(:capture3).with("docker buildx inspect")

        expect(described_class.builder_env).to eq("BUILDX_BUILDER" => "ci-builder")
      end

      it "checks the image store on the builder's own Docker endpoint" do
        stub_capture("docker", "buildx", "inspect", "ci-builder", stdout: "Name:   ci-builder\nDriver: docker\n\nNodes:\nName:     ci-builder\nEndpoint: other-context\n")
        stub_capture("docker", "--context", "other-context", "info", "--format", "{{json .DriverStatus}}", stdout: '[["driver-type","io.containerd.snapshotter.v1"]]')

        expect(described_class.builder_env).to eq("BUILDX_BUILDER" => "ci-builder")
      end

      it "checks a daemon URL endpoint with --host" do
        stub_capture("docker", "buildx", "inspect", "ci-builder", stdout: "Name:   ci-builder\nDriver: docker\n\nNodes:\nName:     ci-builder\nEndpoint: tcp://docker:2375\n")
        stub_capture("docker", "--host", "tcp://docker:2375", "info", "--format", "{{json .DriverStatus}}", stdout: '[["driver-type","io.containerd.snapshotter.v1"]]')

        expect(described_class.builder_env).to eq("BUILDX_BUILDER" => "ci-builder")
      end

      it "falls back when that builder cannot export a cache" do
        stub_capture("docker", "buildx", "inspect", "ci-builder", stdout: "Name:   ci-builder\nDriver: docker\n\nNodes:\nName:     ci-builder\nEndpoint: default\n")
        stub_capture("docker", "--context", "default", "info", "--format", "{{json .DriverStatus}}", stdout: '[["Backing Filesystem","extfs"]]')

        expect { expect(described_class.builder_env).to be_nil }.to output(/cannot export a cache/).to_stdout
      end
    end
  end

  describe ".with_override" do
    it "yields no override when disabled" do
      expect { |block| described_class.with_override(["base"], &block) }.to yield_with_args(nil, {})
    end

    context "when enabled" do
      before { ENV[described_class::ENV_FLAG] = "true" }

      it "yields an override file and the builder env" do
        allow(described_class).to receive(:builder_env).and_return("BUILDX_BUILDER" => "vidar")
        contents = nil
        path = nil

        expect {
          described_class.with_override(["base"]) do |override_file, env|
            path = override_file
            contents = YAML.safe_load_file(override_file)
            expect(env).to eq("BUILDX_BUILDER" => "vidar")
          end
        }.to output(/buildcache-base\.feature-x/).to_stdout

        expect(contents["services"]["base"]["build"]["cache_to"].first).to include("mode=max")
        expect(File.exist?(path)).to be(false)
      end

      it "falls back to no override when no builder can export a cache" do
        allow(described_class).to receive(:builder_env).and_return(nil)

        expect {
          expect { |block| described_class.with_override(["base"], &block) }.to yield_with_args(nil, {})
        }.to output(/building without it/).to_stdout
      end
    end
  end
end
