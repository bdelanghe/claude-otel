# fileExport.enable: on (the default), every pipeline also writes its JSONL file, browsing spans included; off, no file exporter is
# defined or named anywhere, the extra exporters keep their places, and the config still validates with otelcol-contrib itself.
{ pkgs, lib, hm, ... }:
let
  cfgWith = extra: hm { programs.claudeOtel = { enable = true; openobserve.rootEmail = "me@example.test"; } // extra; };
  confOf = c: builtins.head c.launchd.agents.otelcol-claude.config.ProgramArguments;
  on = confOf (cfgWith { });
  off = confOf (cfgWith {
    fileExport.enable = false;
    extraExportersYaml = ''
      otlphttp/extra:
        endpoint: http://127.0.0.1:4399
        encoding: json
    '';
    extraExporterNames = [ "otlphttp/extra" ];
  });
in
pkgs.runCommand "claude-otel-file-export" { nativeBuildInputs = [ pkgs.opentelemetry-collector-contrib pkgs.yq-go ]; } ''
  onConf=$(grep -o '/nix/store/[^ ]*-otelcol-claude.yaml' ${on})
  offConf=$(grep -o '/nix/store/[^ ]*-otelcol-claude.yaml' ${off})
  for p in metrics logs traces; do yq -e ".service.pipelines.$p.exporters | contains([\"file/$p\"])" "$onConf" >/dev/null; done
  yq -e '.service.pipelines["traces/browsing"].exporters | contains(["file/traces"])' "$onConf" >/dev/null
  OO_TOKEN=x otelcol-contrib validate --config="$offConf"
  yq -e '[.exporters | keys | .[] | select(test("^file/"))] | length == 0' "$offConf" >/dev/null || { echo "fileExport.enable = false still defines a file exporter" >&2; exit 1; }
  for p in metrics logs traces; do yq -e ".service.pipelines.$p.exporters | join(\",\") == \"otlphttp/openobserve,otlphttp/extra\"" "$offConf" >/dev/null; done
  yq -e '.service.pipelines["traces/browsing"].exporters | join(",") == "otlphttp/openobserve-browsing"' "$offConf" >/dev/null
  touch $out
''
