# OpenObserve refuses to create its root user from an address without a dotted domain (it panics at startup, and launchd's
# KeepAlive restarts it forever). The module's default root email must be one it accepts, and one it rejects must fail at
# evaluation instead of at runtime.
{ pkgs, lib, hm, ... }:
let
  emailOf = cfg: (hm { programs.claudeOtel = { enable = true; } // cfg; }).programs.claudeOtel.openobserve.rootEmail;
  email = emailOf { };
  rejected = !(builtins.tryEval (emailOf { openobserve.rootEmail = "me@localhost"; })).success;
  password = "Aa1!claude-otel-test";
in
assert lib.assertMsg rejected "openobserve.rootEmail = \"me@localhost\" evaluated; OpenObserve would panic on it";
pkgs.runCommand "claude-otel-openobserve-root-email" { nativeBuildInputs = [ pkgs.openobserve pkgs.curl ]; } ''
  export HOME=$TMPDIR SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
  port=$((20000 + RANDOM % 10000))
  ZO_ROOT_USER_EMAIL=${lib.escapeShellArg email} ZO_ROOT_USER_PASSWORD=${lib.escapeShellArg password} \
    ZO_DATA_DIR=$TMPDIR/data ZO_HTTP_ADDR=127.0.0.1 ZO_HTTP_PORT=$port ZO_GRPC_ADDR=127.0.0.1 ZO_GRPC_PORT=$((port + 1)) \
    ZO_TELEMETRY=false openobserve > oo.log 2>&1 &
  pid=$!
  # Up, and the root user exists: its credential is accepted.
  for _ in $(seq 240); do
    if curl -sf --noproxy '*' -u ${lib.escapeShellArg "${email}:${password}"} "http://127.0.0.1:$port/api/default/streams" >/dev/null; then
      kill $pid; touch $out; exit 0
    fi
    kill -0 $pid 2>/dev/null || { echo "openobserve exited with root email ${email}:" >&2; grep -A1 panicked oo.log >&2 || tail -5 oo.log >&2; exit 1; }
    sleep 0.5
  done
  echo "openobserve did not come up with root email ${email}" >&2; tail -5 oo.log >&2; kill $pid; exit 1
''
