# A trivial aarch64-linux derivation; the builder is never actually executed
# by the fake external builder, but must reference a plausible store path.
derivation {
  name = "nvb-spike";
  system = "aarch64-linux";
  builder = "/bin/sh";
  args = [ "-c" "echo hi > $out" ];
  someEnvVar = "value with spaces\nand a newline";
}
