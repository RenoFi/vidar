module Vidar
  class Run
    class << self
      def docker(command)
        system("docker #{command}") || exit(1)
      end

      def docker_compose(command, extra_files: [], env: {})
        args = %w[revision current_branch].map { |arg| "#{arg.upcase}=#{Config.get!(arg.to_sym)}" }
        files = [Config.get!(:compose_file), *extra_files].map { |file| "-f #{Shellwords.escape(file)}" }
        system(env.to_h { |key, value| [key.to_s, value.to_s] }, "#{args.join(" ")} #{Config.get!(:compose_cmd)} #{files.join(" ")} #{command}") || exit(1)
      end

      # Builds the given compose services, adding the BuildKit registry cache
      # when it is enabled (see RegistryCache).
      def docker_compose_build(*services)
        services = services.flatten.flat_map { |service| service.to_s.split }
        RegistryCache.with_override(services) do |override_file, env|
          docker_compose("build #{services.join(" ")}", extra_files: Array(override_file), env:)
        end
      end

      def kubectl(command, namespace: Config.get!(:namespace))
        system(kubectl_envs_hash, "kubectl", "-n", namespace, *command.split) || exit(1)
      end

      def kubectl_capture3(command, namespace: Config.get!(:namespace))
        Open3.capture3(kubectl_envs_hash, "kubectl", "-n", namespace, *command.split) || exit(1)
      end

      def kubectl_envs_string
        https_proxy = Config.deploy_config.https_proxy
        https_proxy ? "HTTPS_PROXY=#{https_proxy} " : ""
      end

      def kubectl_envs_hash
        {"HTTPS_PROXY" => Config.deploy_config.https_proxy}.compact
      end
    end
  end
end
