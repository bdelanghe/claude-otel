{
  description = "claude-otel: Claude Code telemetry kept on the machine — a local OpenTelemetry collector + OpenObserve, and the OTEL_* environment pointing at it (Home Manager module)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    # Only for the module-eval check; consumers already carry home-manager and should `follows` it.
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, home-manager }:
    let
      lib = nixpkgs.lib;
      systems = [ "aarch64-darwin" "x86_64-darwin" "x86_64-linux" "aarch64-linux" ];
      forAll = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      hmFor = pkgs: extra: (home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        modules = [ self.homeManagerModules.default { home = { username = "t"; homeDirectory = "/Users/t"; stateVersion = "24.11"; }; } extra ];
      }).config;
      # Every tests/*.nix is a check on every system (a function of { pkgs, lib, hm, home-manager } to a derivation):
      # the module evaluates under Home Manager on Linux too, so these run wherever `nix flake check` does.
      tests = pkgs: lib.mapAttrs'
        (f: _: lib.nameValuePair (lib.removeSuffix ".nix" f) (import (./tests + "/${f}") { inherit pkgs lib home-manager; hm = hmFor pkgs; }))
        (lib.filterAttrs (f: t: t == "regular" && lib.hasSuffix ".nix" f) (builtins.readDir ./tests));
    in
    {
      homeManagerModules.default = import ./nix/module.nix;

      checks = forAll (pkgs: tests pkgs // lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin (
        let
          hm = hmFor pkgs;
          on = hm {
            programs.claudeOtel = {
              enable = true;
              openobserve = { rootEmail = "me@example.test"; retentionDays = 7; };
              extraExportersYaml = ''
                otlphttp/extra:
                  endpoint: http://127.0.0.1:4399
                  encoding: json
              '';
              extraExporterNames = [ "otlphttp/extra" ];
            };
          };
          off = hm { };
          noCaddy = hm { programs.claudeOtel = { enable = true; caddyAccessLog.path = null; }; };
          withHost = hm { programs.claudeOtel = { enable = true; hostMetrics.enable = true; }; };
          wrapperOf = c: builtins.head c.launchd.agents.otelcol-claude.config.ProgramArguments;
          wrapper = wrapperOf on;
          oo = builtins.head on.launchd.agents.openobserve.config.ProgramArguments;
        in
        {
          # Under Home Manager: nothing by default; on, both agents, the session env, the settings.json merge and the credential step;
          # and the rendered collector config VALIDATES with otelcol-contrib itself, extra exporter in every non-browsing pipeline.
          module-eval =
            assert !(off.launchd.agents ? otelcol-claude && off.launchd.agents.otelcol-claude.enable) && !(off.home.sessionVariables ? OTEL_EXPORTER_OTLP_ENDPOINT);
            assert on.home.sessionVariables.OTEL_EXPORTER_OTLP_ENDPOINT == "http://localhost:4317";
            assert lib.hasInfix "/Users/t/.claude/settings.json" on.home.activation.claudeTelemetryEnv.data;
            assert lib.hasInfix "email=me@example.test" on.home.activation.openobserveAuth.data;
            pkgs.runCommand "claude-otel-module-eval" { nativeBuildInputs = [ pkgs.opentelemetry-collector-contrib pkgs.yq-go ]; } ''
              conf=$(grep -o '/nix/store/[^ ]*-otelcol-claude.yaml' ${wrapper})
              OO_TOKEN=x otelcol-contrib validate --config="$conf"
              for p in metrics logs traces; do yq -e ".service.pipelines.$p.exporters | contains([\"otlphttp/extra\"])" "$conf" >/dev/null; done
              if yq -e '.service.pipelines["traces/browsing"].exporters | contains(["otlphttp/extra"])' "$conf" >/dev/null; then echo "unexpected match: yq -e '.service.pipelines[traces/browsi" >&2; exit 1; fi
              # Caddy's log, in the logs pipeline only, as service `caddy`; and with no path, the config still validates and has no receiver.
              yq -e '.service.pipelines.logs.receivers | contains(["filelog/caddy"])' "$conf" >/dev/null
              yq -e '.receivers["filelog/caddy"].resource["service.name"] == "caddy"' "$conf" >/dev/null
              if yq -e '.service.pipelines.traces.receivers | contains(["filelog/caddy"])' "$conf" >/dev/null; then echo "unexpected match: yq -e '.service.pipelines.traces.receive" >&2; exit 1; fi
              noCaddyConf=$(grep -o '/nix/store/[^ ]*-otelcol-claude.yaml' ${wrapperOf noCaddy})
              OO_TOKEN=x otelcol-contrib validate --config="$noCaddyConf"
              if grep -q 'filelog' "$noCaddyConf"; then echo "unexpected match: grep -q 'filelog' $noCaddyConf" >&2; exit 1; fi
              # Host metrics: off by default (no receiver); on, in the metrics pipeline only, without a process scraper, and valid.
              if grep -q 'host_metrics' "$conf"; then echo "unexpected match: grep -q 'host_metrics' $conf" >&2; exit 1; fi
              hostConf=$(grep -o '/nix/store/[^ ]*-otelcol-claude.yaml' ${wrapperOf withHost})
              OO_TOKEN=x otelcol-contrib validate --config="$hostConf"
              yq -e '.service.pipelines.metrics.receivers | contains(["host_metrics"])' "$hostConf" >/dev/null
              yq -e '.receivers.host_metrics.scrapers.network.include.interfaces | length > 0' "$hostConf" >/dev/null
              yq -e '.receivers.host_metrics.scrapers.filesystem.include_mount_points.mount_points[0] == "/System/Volumes/Data"' "$hostConf" >/dev/null
              yq -e '.receivers.host_metrics.scrapers.load.cpu_average == true' "$hostConf" >/dev/null
              if yq -e '.service.pipelines.logs.receivers | contains(["host_metrics"])' "$hostConf" >/dev/null; then echo "unexpected match: yq -e '.service.pipelines.logs.receivers" >&2; exit 1; fi
              if yq -e '.receivers.host_metrics.scrapers | has("process")' "$hostConf" >/dev/null; then echo "unexpected match: yq -e '.receivers.host_metrics.scrapers |" >&2; exit 1; fi
              grep -q 'ZO_COMPACT_DATA_RETENTION_DAYS=7' ${oo}
              grep -q 'ZO_HTTP_ADDR=127.0.0.1' ${oo}
              touch $out
            '';
        }));
    };
}
