{ config, lib, pkgs, ... }:

# claude-otel: Claude Code telemetry kept on the machine. A local OpenTelemetry collector (OTLP on 127.0.0.1:4317/4318)
# fans out to a local OpenObserve (storage + SQL/HTTP query API), rotated JSONL files (the zero-dependency fallback; fileExport.enable),
# and any extra exporters you add; Claude Code's OTEL_* environment points at it, in the session and in settings.json.
# Spans from the browsing service (`browsing.serviceName`, e.g. a tab-focus extension) go to their own OpenObserve
# stream, so URLs can get their own retention.
let
  cfg = config.programs.claudeOtel;
  # Each pipeline's exporters: OpenObserve, the extra ones, and the signal's JSONL file when fileExport is on.
  exportersFor = signal: lib.concatStringsSep ", "
    ([ "otlphttp/openobserve" ] ++ cfg.extraExporterNames ++ lib.optional cfg.fileExport.enable "file/${signal}");
  browsingExporters = lib.concatStringsSep ", " ([ "otlphttp/openobserve-browsing" ] ++ lib.optional cfg.fileExport.enable "file/traces");
  # Fragments are written at column 0 and sit under a top-level key, two spaces in.
  indent = text: lib.concatMapStrings (l: (if l == "" then "" else "  " + l) + "\n") (lib.splitString "\n" (lib.removeSuffix "\n" text));
  extraYaml = lib.optionalString (cfg.extraExportersYaml != "") (indent cfg.extraExportersYaml);

  # Caddy's access log, tailed as service `caddy`, so a request through the proxy can be found by trace ID. Caddy runs as root
  # and writes the file; this collector runs as the user and reads it (bdelanghe/darwin proxy.nix, which makes it world-readable).
  # Traefik's logs reach this collector by OTLP push from inside the Lima VM (--accesslog.otlp); this is the one file tailed here.
  #
  # The `traceparent` field is the W3C header, which Caddy logs as is; the trace parser puts its parts on the log record's own
  # trace fields, and the regex leaves `trace_id` as an attribute too. A request without the header logs "" and is sent unparsed.
  #
  # start_at end, with no stored offset: lines written while the collector is down are not sent, though they stay in the file.
  caddyReceiverName = "filelog/caddy";
  caddyEnabled = cfg.caddyAccessLog.path != null;
  caddyReceiver = lib.optionalString caddyEnabled (indent ''
    ${caddyReceiverName}:
      include: [ ${builtins.toJSON cfg.caddyAccessLog.path} ]
      start_at: end
      resource: { service.name: caddy }
      operators:
        - type: json_parser
          timestamp: { parse_from: attributes.ts, layout_type: epoch, layout: s.us }
          severity: { parse_from: attributes.level }
        - type: regex_parser
          if: 'attributes.traceparent matches "^00-"'
          parse_from: attributes.traceparent
          regex: '^00-(?P<trace_id>[0-9a-f]{32})-(?P<span_id>[0-9a-f]{16})-(?P<trace_flags>[0-9a-f]{2})$'
          on_error: send_quiet
          trace:
            trace_id: { parse_from: attributes.trace_id }
            span_id: { parse_from: attributes.span_id }
            trace_flags: { parse_from: attributes.trace_flags }
  '');
  logsReceivers = lib.concatStringsSep ", " ([ "otlp" ] ++ lib.optional caddyEnabled caddyReceiverName);

  # This machine's own metrics (CPU, memory, load, disk, filesystems, network) as OTel `system.*` semantic-convention metrics,
  # read from the kernel the way top does (Mach host calls, sysctl, IOKit) by the hostmetrics receiver. No `process` scraper:
  # per-process detail needs other processes' task ports, a privilege this collector must not hold.
  hostMetricsName = "host_metrics";
  hostMetricsEnabled = cfg.hostMetrics.enable;
  hostMetricsReceiver = lib.optionalString hostMetricsEnabled (indent ''
    ${hostMetricsName}:
      collection_interval: ${toString cfg.hostMetrics.intervalSeconds}s
      scrapers:
        cpu: {}
        memory: {}
        # cpu_average: load divided by the logical CPU count (per core), as the capacity budget is written.
        load: { cpu_average: true }
        disk: {}
        filesystem:
          # APFS volumes share one container's free space: report the data volume only, so nothing is counted twice.
          include_mount_points: { mount_points: [ "/System/Volumes/Data" ], match_type: strict }
          exclude_fs_types: { fs_types: [ devfs, autofs, nullfs ], match_type: strict }
        # processes: process counts (running, blocked), top's "N total, M stuck" line, cheaply; no per-process scraper.
        processes: {}
        network:
          include: { interfaces: [ ${lib.concatMapStringsSep ", " builtins.toJSON cfg.hostMetrics.interfaces} ], match_type: regexp }
  '');
  metricsReceivers = lib.concatStringsSep ", " ([ "otlp" ] ++ lib.optional hostMetricsEnabled hostMetricsName);

  stateDir = "${config.home.homeDirectory}/.local/state";
  authFile = "${stateDir}/openobserve/auth.env";

  # The collector config — production-shaped: memory_limiter + batch processors
  # on every pipeline, OTLP in, sinks: the openobserve backend (storage +
  # SQL/HTTP query API — the agent-facing surface), rotated JSONL files (the
  # zero-dependency fallback any process can read), and `extraExporters*`.
  # The Authorization header is env-expanded at start from the
  # locally-generated credential, never stored in the nix store.
  #
  # Extra exporters FAN OUT rather than switch over: producers change nothing,
  # every store sees byte-identical traffic, and they can be compared for as
  # long as it takes before one is torn down. Backing one out is deleting it
  # from extraExporterNames.
  collectorConfig = pkgs.writeText "otelcol-claude.yaml" (''
    receivers:
      otlp:
        protocols:
          grpc: { endpoint: 127.0.0.1:4317 }
          http: { endpoint: 127.0.0.1:4318 }
  '' + caddyReceiver + hostMetricsReceiver + ''
    processors:
      memory_limiter: { check_interval: 1s, limit_mib: 256, spike_limit_mib: 64 }
      batch: { timeout: 5s }

      # BROWSING IS SPLIT OFF THE MAIN TRACE STREAM, and the reason is
      # retention rather than tidiness.
      #
      # Browsing spans carry the tab URL and title — the single most
      # sensitive thing anything on a machine emits, even after an extension
      # drops query strings and fragments. Every other trace
      # here is token spend, tool calls and app focus, which are worth keeping
      # for months because that is the point of the witnesses.
      #
      # OpenObserve applies `data_retention` PER STREAM, and every trace
      # currently lands in one stream called `default`. So a retention policy
      # for URLs is impossible until they have a stream of their own — this
      # split is the mechanism, not a preference.
      filter/drop-browsing:
        error_mode: ignore
        traces:
          span:
            - 'resource.attributes["service.name"] == "${cfg.browsing.serviceName}"'
      filter/only-browsing:
        error_mode: ignore
        traces:
          span:
            - 'resource.attributes["service.name"] != "${cfg.browsing.serviceName}"'
    exporters:
      otlphttp/openobserve:
        endpoint: http://127.0.0.1:5080/api/default
        headers: { Authorization: "Basic ''${env:OO_TOKEN}" }
      # Same endpoint, different stream. `stream-name` is how OpenObserve's
      # OTLP route chooses one; without it everything defaults to `default`.
      otlphttp/openobserve-browsing:
        endpoint: http://127.0.0.1:5080/api/default
        headers:
          Authorization: "Basic ''${env:OO_TOKEN}"
          stream-name: browsing
  '' + extraYaml + lib.optionalString cfg.fileExport.enable (indent ''
      file/metrics:
        path: ${stateDir}/otelcol/metrics.jsonl
        rotation: { max_megabytes: 20, max_backups: 2 }
      file/traces:
        path: ${stateDir}/otelcol/traces.jsonl
        rotation: { max_megabytes: 20, max_backups: 2 }
      file/logs:
        path: ${stateDir}/otelcol/logs.jsonl
        rotation: { max_megabytes: 20, max_backups: 2 }
  '') + ''
    service:
      pipelines:
        metrics:
          receivers: [${metricsReceivers}]
          processors: [memory_limiter, batch]
          exporters: [${exportersFor "metrics"}]
        logs:
          receivers: [${logsReceivers}]
          processors: [memory_limiter, batch]
          exporters: [${exportersFor "logs"}]
        traces:
          receivers: [otlp]
          processors: [memory_limiter, filter/drop-browsing, batch]
          exporters: [${exportersFor "traces"}]

        # Browsing, to its own stream and NOT to the extra exporters.
        #
        # Shipping URLs to a second store with its own unbounded retention
        # would defeat the retention set here — a policy that covers one sink
        # of three is not a policy. If an extra store ever needs them, that is
        # a decision to make deliberately rather than by inheriting a default
        # pipeline.
        #
        # file/traces stays while fileExport is on: it rotates at 20MB with 2
        # backups, so it is already self-bounding, and it is the local copy
        # that makes the collector debuggable when OpenObserve is down. With
        # fileExport off, no URL reaches a file at all.
        traces/browsing:
          receivers: [otlp]
          processors: [memory_limiter, filter/only-browsing, batch]
          exporters: [${browsingExporters}]
  '');

  collectorWrapper = pkgs.writeShellScript "otelcol-claude" ''
    set -a; . ${authFile}; set +a
    export OO_TOKEN
    exec ${pkgs.opentelemetry-collector-contrib}/bin/otelcol-contrib --config=${collectorConfig}
  '';

  openobserveWrapper = pkgs.writeShellScript "openobserve-local" ''
    set -a; . ${authFile}; set +a
    export ZO_ROOT_USER_EMAIL="$OO_EMAIL" ZO_ROOT_USER_PASSWORD="$OO_PASSWORD"
    export ZO_DATA_DIR="${stateDir}/openobserve/data"
    export ZO_HTTP_ADDR=127.0.0.1 ZO_HTTP_PORT=5080
    # Pin the internal querier address to loopback. Left unset, openobserve
    # registers the node at whatever LAN address it holds at startup and keeps
    # calling itself there — so a DHCP lease change makes every search time out
    # ("tcp connect error … :5081") while ingestion carries on fine, which
    # reads as "the witnesses are empty" rather than as a network fault. This
    # is a single-node install on one machine; it never needs to be reachable
    # at a routable address.
    export ZO_GRPC_ADDR=127.0.0.1
    export ZO_TELEMETRY=false
    # RETENTION. Without this, openobserve keeps every stream for 3650 days —
    # its default — and this instance ingests real PII: prompts, tool
    # arguments, file paths and URLs, off three OTLP pipelines. Applies as the
    # DEFAULT for streams with no per-stream override; a stream with an
    # explicit `data_retention` keeps it. Set your own number
    # (openobserve.retentionDays). The name is ZO_COMPACT_…: the compactor
    # does the deleting, and an unknown ZO_* name is silently ignored.
    export ZO_COMPACT_DATA_RETENTION_DAYS=${toString cfg.openobserve.retentionDays}
    exec ${pkgs.openobserve}/bin/openobserve
  '';

  # Defined once, delivered twice — see the two consumers below. A second
  # literal here is how the shell and settings.json routes would drift apart.
  telemetryEnv = {
    CLAUDE_CODE_ENABLE_TELEMETRY = "1";
    OTEL_METRICS_EXPORTER = "otlp";
    # Default metric export cadence is 60s, which makes anything reading the
    # meters lag a fresh session by over a minute. 5s is cheap against a
    # localhost collector.
    OTEL_METRIC_EXPORT_INTERVAL = "5000";
    OTEL_LOGS_EXPORT_INTERVAL = "5000";
    OTEL_LOGS_EXPORTER = "otlp";
    OTEL_EXPORTER_OTLP_PROTOCOL = "grpc";
    OTEL_EXPORTER_OTLP_ENDPOINT = "http://localhost:4317";
    # Prompt text in the user_prompt events. Off by default upstream because
    # it puts what you typed into the telemetry pipeline; on here because the
    # pipeline is this machine — a collector on loopback writing to an
    # openobserve on loopback.
    OTEL_LOG_USER_PROMPTS = "1";
  };

  cfgFile = cfg.claudeSettingsFile;
in
{
  options.programs.claudeOtel = {
    enable = lib.mkEnableOption "a local OTel collector + OpenObserve for Claude Code telemetry, and the OTEL_* environment pointing at it";
    claudeSettingsFile = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.claude/settings.json";
      defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/.claude/settings.json"'';
      description = "The Claude Code settings.json whose `env` gets the telemetry variables merged in at each switch (created as {} if missing; other keys kept).";
    };
    openobserve = {
      rootEmail = lib.mkOption {
        # OpenObserve's own EMAIL_REGEX (src/config/src/utils/str.rs): it will not create a root user from anything else, and
        # panics at startup instead. A bare host such as `admin@localhost` has no dotted domain and is rejected.
        type = lib.types.strMatching "[a-zA-Z0-9_+-]+(\\.[a-zA-Z0-9_+-]+)*@[a-zA-Z0-9]+([.-][a-zA-Z0-9]+)*\\.[a-zA-Z]{2,63}";
        default = "admin@localhost.localdomain";
        description = "Root user of the local OpenObserve (its password is generated once into ~/.local/state/openobserve/auth.env, 0600). Needs a dotted domain (OpenObserve rejects `admin@localhost`); it is only a login, never mailed. Read once, when auth.env is first written.";
      };
      retentionDays = lib.mkOption { type = lib.types.addCheck lib.types.ints.positive (n: n >= 3) // { description = "integer, at least 3"; }; default = 30; description = "Default stream retention in days (ZO_COMPACT_DATA_RETENTION_DAYS; OpenObserve will not start below 3); the data is prompts, tool arguments, paths and URLs."; };
    };
    caddyAccessLog.path = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "/var/log/local-proxy-access.log";
      description = "Caddy's JSON access log, tailed as service `caddy` with trace_id parsed from its `traceparent` field. A file that does not exist yet is picked up when it appears. null turns the receiver off.";
    };
    hostMetrics = {
      enable = lib.mkOption { type = lib.types.bool; default = false; description = "Scrape this machine's CPU, memory, load, disk, filesystem and network metrics (OTel system.* semantic conventions) into the metrics pipeline. No per-process scraper."; };
      intervalSeconds = lib.mkOption { type = lib.types.ints.positive; default = 60; description = "Seconds between host metric scrapes."; };
      interfaces = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ "^en[0-9]+$" ]; description = "Network interfaces to report (regexps); the default skips loopback, utun and bridge interfaces, which carried 176 points a scrape on phobos."; };
    };
    fileExport.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Also write every signal to rotated JSONL files under ~/.local/state/otelcol (20 MB, 2 backups each; browsing spans included). The local fallback when OpenObserve is down. Off, OpenObserve and the extra exporters are the only sinks, and nothing is written to disk by the collector itself.";
    };
    browsing.serviceName = lib.mkOption { type = lib.types.str; default = "focus-observer-tabs"; description = "service.name of the spans routed to the separate `browsing` stream."; };
    extraExportersYaml = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Extra collector exporters, as YAML at column 0 (the module indents them under `exporters:`). Name each in extraExporterNames.";
    };
    extraExporterNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Exporters from extraExportersYaml added to the metrics, logs and (non-browsing) traces pipelines.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Claude Code (and every OTLP-speaking tool)
    # export here. The collector is the single ingest door; openobserve is the
    # backend with storage and a query API. UI: http://localhost:5080 —
    # credentials in ~/.local/state/openobserve/auth.env.
    home.sessionVariables = telemetryEnv;

    # Route two: the same variables written into claude's own settings, because
    # a login shell is not where every claude session comes from. A session
    # spawned by a daemon inherits that daemon's environment — a snapshot of
    # whichever shell first started it, which `home-manager switch` cannot
    # reach; the same is true of anything launchd, cron, or a long-lived
    # supervisor starts. settings.json travels with the config dir instead of
    # the process tree, so it reaches all of them.
    #
    # Additive merge via jq's `*`: settings.json is hand-maintained state (and
    # Claude Code's own), and `*` recurses into objects, so other .env keys
    # survive.
    #
    # Note: settings.json .env OVERRIDES a real environment variable. Harmless
    # for telemetry; it is why nothing with an emergency-bypass story (e.g.
    # ANTHROPIC_BASE_URL) belongs here.
    #
    # An empty file counts as {} (jq prints nothing for no input, so it would
    # stay empty); anything else that is not one JSON object fails the switch,
    # untouched, rather than being skipped in silence with a temp file left.
    #
    # Both activation blocks only report under DRY_RUN (`home-manager switch
    # --dry-run`), as Home Manager asks of every block.
    home.activation.claudeTelemetryEnv =
      config.lib.dag.entryAfter [ "writeBoundary" ] ''
        f="${cfgFile}"
        if [[ -v DRY_RUN ]]; then
          echo "would merge the telemetry env into $f"
        else
          mkdir -p "$(dirname "$f")"
          [ -f "$f" ] || echo '{}' > "$f"
          tmp=$(mktemp "''${f}.XXXXXX")
          if ! ${pkgs.jq}/bin/jq --slurp --argjson add '${builtins.toJSON { env = telemetryEnv; }}' \
            'if length == 0 then {} elif length == 1 then .[0] else error("more than one JSON value") end
             | if type == "object" then . * $add else error("not a JSON object") end' "$f" > "$tmp"; then
            rm -f "$tmp"
            echo "claude-otel: $f is not a JSON object; telemetry env not merged" >&2
            exit 1
          fi
          mv "$tmp" "$f"
        fi
      '';

    home.packages = [ pkgs.opentelemetry-collector-contrib pkgs.openobserve ];

    # Machine-local credential, generated once at activation, 0600, outside the
    # store. Both daemons and any querying agent read it from here.
    home.activation.openobserveAuth =
      config.lib.dag.entryAfter [ "writeBoundary" ] ''
        run mkdir -p "${stateDir}/otelcol" "${stateDir}/openobserve/data"
        if [ ! -f "${authFile}" ] && [[ -v DRY_RUN ]]; then
          echo "would generate the OpenObserve credential in ${authFile}"
        elif [ ! -f "${authFile}" ]; then
          # openobserve enforces complexity: upper+lower+digit+special. Prefix
          # guarantees all classes; the hex tail carries the entropy.
          pass="Aa1!$(/usr/bin/openssl rand -hex 24)"
          email=${lib.escapeShellArg cfg.openobserve.rootEmail}
          umask 077
          {
            echo "OO_EMAIL=$email"
            echo "OO_PASSWORD=$pass"
            echo "OO_TOKEN=$(printf '%s' "$email:$pass" | /usr/bin/base64)"
          } > "${authFile}"
        fi
      '';

    launchd.agents.openobserve = {
      enable = true;
      config = {
        ProgramArguments = [ "${openobserveWrapper}" ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${stateDir}/openobserve/out.log";
        StandardErrorPath = "${stateDir}/openobserve/err.log";
      };
    };


    launchd.agents.otelcol-claude = {
      enable = true;
      config = {
        ProgramArguments = [ "${collectorWrapper}" ];
        RunAtLoad = true;
        KeepAlive = true;
        StandardOutPath = "${stateDir}/otelcol/out.log";
        StandardErrorPath = "${stateDir}/otelcol/err.log";
      };
    };
  };
}
