module Vidar
  # Opt-in BuildKit registry cache for `docker compose build`.
  #
  # The inline cache (`BUILDKIT_INLINE_CACHE=1` + `cache_from`) only stores
  # the layers of the exported image, so stages that are only used through
  # `COPY --from` never hit the cache in CI. When enabled, every service vidar
  # builds also imports and exports a registry cache with `mode=max`, which
  # stores every stage:
  #
  #   cache_from: <image>:buildcache-<service>.<current branch>
  #               <image>:buildcache-<service>.<default branch>
  #   cache_to:   <image>:buildcache-<service>.<current branch> (mode=max)
  #
  # The cache entries are added through a generated compose override file, so
  # the service's own `cache_from` entries (and its image tags) are kept.
  #
  # Exporting a cache needs a BuildKit builder that supports it: a
  # docker-container (or other non-docker) buildx builder, or the docker
  # driver with the containerd image store. When the current builder cannot
  # export, vidar creates a docker-container builder named `vidar` and builds
  # with it. If that fails too, vidar builds without the registry cache.
  class RegistryCache
    ENV_FLAG = "VIDAR_REGISTRY_CACHE".freeze
    TAG_PREFIX = "buildcache".freeze
    DEFAULT_BUILDER_NAME = "vidar".freeze
    MAX_TAG_LENGTH = 128
    DIGEST_LENGTH = 12
    CONTAINERD_SNAPSHOTTER = "io.containerd.snapshotter.v1".freeze
    TRUTHY = %w[1 true yes on].freeze
    # Options appended to every exported cache. `ignore-error` keeps a failed
    # cache upload from failing the build; `image-manifest` stores the cache
    # as a plain OCI image manifest, which every registry accepts.
    CACHE_TO_OPTIONS = "mode=max,oci-mediatypes=true,image-manifest=true,ignore-error=true".freeze

    class << self
      # The `VIDAR_REGISTRY_CACHE` env var wins over `registry_cache` in vidar.yml,
      # so a pipeline can turn the cache on or off without editing the manifest.
      #
      # @return [Boolean] true if the registry cache is turned on
      def enabled?
        env_value = ENV[ENV_FLAG].to_s.strip
        return truthy?(env_value) unless env_value.empty?

        truthy?(Config.get(:registry_cache))
      end

      # The branch comes after the last `.` in the tag. A normalized branch name
      # never has a `.`, so two service and branch pairs never share a tag, as
      # `base` + `release-main` and `base-release` + `main` would with a `-`.
      #
      # Tags longer than docker's limit are cut short and end with a digest of
      # the full tag, so two long branch names never share a cache.
      #
      # @param service [String] compose service name
      # @param branch [String] branch name
      # @return [String] registry reference of the cache for the service and branch
      def ref(service, branch)
        tag = "#{TAG_PREFIX}-#{service}.#{tag_safe(branch)}"
        if tag.length > MAX_TAG_LENGTH
          digest = Digest::SHA256.hexdigest(tag)[0, DIGEST_LENGTH]
          tag = "#{tag[0, MAX_TAG_LENGTH - DIGEST_LENGTH - 1]}-#{digest}"
        end
        "#{Config.get!(:image)}:#{tag}"
      end

      # @param services [Array<String>] compose services being built
      # @return [String] compose override YAML adding cache_from/cache_to to each service
      def override_yaml(services)
        current_branch = Config.get!(:current_branch)
        branches = [current_branch, Config.get!(:default_branch)].map { |branch| tag_safe(branch) }.uniq

        definitions = services.to_h do |service|
          build = {
            "cache_from" => branches.map { |branch| "type=registry,ref=#{ref(service, branch)}" },
            "cache_to" => ["type=registry,ref=#{ref(service, current_branch)},#{CACHE_TO_OPTIONS}"]
          }
          [service, {"build" => build}]
        end

        {"services" => definitions}.to_yaml
      end

      # Picks the buildx builder used for the build.
      #
      # @return [Hash, nil] extra env for the compose command ({} keeps the current builder),
      #   or nil when no builder can export the cache
      def builder_env
        configured = Config.get(:registry_cache_builder)
        return ensure_builder(configured) if configured

        return {} if current_builder_exports_cache?

        ensure_builder(DEFAULT_BUILDER_NAME)
      end

      # Writes the override file and yields its path and the compose env.
      # Yields nil for both when the registry cache is disabled or unsupported.
      #
      # @param services [Array<String>] compose services being built
      def with_override(services)
        return yield(nil, {}) unless enabled?

        env = builder_env
        if env.nil?
          Log.error "Registry cache: no buildx builder can export a cache, building without it"
          return yield(nil, {})
        end

        Log.info "Registry cache (mode=max): #{services.map { |service| ref(service, Config.get!(:current_branch)) }.join(", ")}"

        Tempfile.create(["vidar-registry-cache", ".yml"]) do |file|
          file.write(override_yaml(services))
          file.flush
          yield(file.path, env)
        end
      end

      private

      # Normalizes a branch name the same way Config does for current_branch,
      # so a default branch such as `release/1` maps to a valid tag.
      def tag_safe(branch)
        branch.to_s.gsub(/[^a-zA-Z0-9_]+/, "-").delete_prefix("-").delete_suffix("-")
      end

      def truthy?(value)
        TRUTHY.include?(value.to_s.strip.downcase)
      end

      def current_builder_exports_cache?
        stdout, _stderr, status = Open3.capture3("docker buildx inspect")
        status.success? && exports_cache?(stdout)
      end

      # @param inspect_output [String] output of `docker buildx inspect`
      # @return [Boolean] true if the builder can export a registry cache
      def exports_cache?(inspect_output)
        driver = inspect_output[/^Driver:\s*(\S+)/, 1]
        return false if driver.nil?
        return true unless driver == "docker"

        containerd_image_store?(inspect_output[/^Endpoint:\s*(\S+)/, 1])
      end

      # The docker driver can only export a cache with the containerd image
      # store, which is a setting of the Docker endpoint the builder runs on.
      def containerd_image_store?(endpoint)
        # Endpoint is a Docker context name, or a daemon URL such as
        # tcp://docker:2375 when the builder was created from DOCKER_HOST.
        context = if endpoint.nil?
          []
        elsif endpoint.include?("://")
          ["--host", endpoint]
        else
          ["--context", endpoint]
        end
        stdout, _stderr, status = Open3.capture3("docker", *context, "info", "--format", "{{json .DriverStatus}}")
        status.success? && stdout.include?(CONTAINERD_SNAPSHOTTER)
      end

      def ensure_builder(name)
        stdout, _stderr, status = Open3.capture3("docker", "buildx", "inspect", name)
        if status.success?
          unless exports_cache?(stdout)
            Log.error "Registry cache: buildx builder #{name} cannot export a cache"
            return nil
          end
        else
          Log.info "Creating docker-container buildx builder #{name}"
          _stdout, stderr, status = Open3.capture3("docker", "buildx", "create", "--name", name, "--driver", "docker-container", "--bootstrap")
          unless status.success?
            Log.error "Registry cache: could not create buildx builder #{name}: #{stderr.strip}"
            return nil
          end
        end

        {"BUILDX_BUILDER" => name}
      end
    end
  end
end
