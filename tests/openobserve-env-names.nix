# OpenObserve ignores environment variables it does not know, so a misspelt ZO_* name is a silent no-op (for retention,
# data kept for its 3650-day default). Every ZO_* name the wrapper exports must be one compiled into the binary it runs.
# And OpenObserve refuses to start with a retention of 1 or 2 days, so those must fail at evaluation.
{ pkgs, lib, hm, ... }:
let
  cfgWith = oo: hm { programs.claudeOtel = { enable = true; openobserve = { rootEmail = "me@example.test"; } // oo; }; };
  wrapper = builtins.head (cfgWith { retentionDays = 7; }).launchd.agents.openobserve.config.ProgramArguments;
  rejected = !(builtins.tryEval (cfgWith { retentionDays = 2; }).programs.claudeOtel.openobserve.retentionDays).success;
in
assert lib.assertMsg rejected "openobserve.retentionDays = 2 evaluated; OpenObserve refuses to start below 3";
pkgs.runCommand "claude-otel-openobserve-env-names" { } ''
  names=$(grep -oE 'ZO_[A-Z0-9_]+=' ${wrapper} | tr -d = | sort -u)
  [ -n "$names" ]
  for n in $names; do
    grep -qaF "$n" ${pkgs.openobserve}/bin/openobserve || { echo "openobserve does not read $n (set in ${wrapper})" >&2; exit 1; }
  done
  grep -q 'ZO_COMPACT_DATA_RETENTION_DAYS=7$' ${wrapper}
  touch $out
''
