# TEMPORARY: run the platacard/temporal OpenTofu provider rebuilt with the fleet's
# Go (1.27+) instead of the registry binary. Remove this file and its import in
# ./default.nix once upstream ships a release built with Go >= 1.27.
#
# Why: the OpenBao PKI is moving to an ML-DSA root (ADR 0025 step 7). Go 1.26 can't
# verify an ML-DSA-signed chain at all, and Go 1.27 can. Every other Go consumer of
# the PKI is already on 1.27. The registry's terraform-provider-temporal_v0.26.0
# (the latest release, 2026-12-30) was built with go1.26.0, so after the re-root
# terraform/temporal would fail TLS to the Temporal frontend. Tested locally
# 2026-12-30 against an OpenBao 2.7.4 ML-DSA chain (see ADR 0025).
#
# How: the same pinned upstream source (v0.26.0), built by nixpkgs' mkProvider with
# the fleet's Go, and handed to tofu through a CLI-config `dev_overrides`. This is
# set ONLY for the deploy runner's environment, so operators' machines keep the
# registry binary. The override applies to whichever version the lock file pins,
# so deploy/deploy-tofu.sh warns if the lock moves past `version` below. After a
# Renovate bump, rebuild this at the new version, or delete it if the new registry
# binary reports go1.27+.
#
# REMOVE WHEN: `go version terraform-provider-temporal_v*` on the registry release
# that terraform/temporal/.terraform.lock.hcl pins prints go1.27 or newer.
# (Download: registry.opentofu.org/v1/providers/platacard/temporal/<v>/download/linux/amd64.)
{pkgs, ...}: let
  version = "0.26.0";
  provider = pkgs.terraform-providers.mkProvider {
    owner = "platacard";
    repo = "terraform-provider-temporal";
    rev = "v${version}";
    inherit version;
    hash = "sha256-miLbD28stEMjDPx0D/Gf+ACI+OopuhiIedn1DZsuCRU=";
    vendorHash = "sha256-9EMjb02+vXhl0dvPcpndaF8y78VTaLR8BYVsn/mzNrU=";
    spdx = "MPL-2.0";
    homepage = "https://registry.opentofu.org/providers/platacard/temporal";
    provider-source-address = "registry.opentofu.org/platacard/temporal";
  };
  # mkProvider installs to libexec/terraform-providers/<address>/<version>/<os_arch>/.
  dir = "${provider}/libexec/terraform-providers/registry.opentofu.org/platacard/temporal/${version}/linux_amd64";
  tofurc = pkgs.writeText "krg-deploy-tofurc" ''
    provider_installation {
      dev_overrides {
        "registry.opentofu.org/platacard/temporal" = "${dir}"
      }
      direct {}
    }
  '';
in {
  services.github-runners.krg-deploy.extraEnvironment = {
    TF_CLI_CONFIG_FILE = "${tofurc}";
    # Read by deploy-tofu.sh's lock-version check (see above).
    KRG_TOFU_TEMPORAL_OVERRIDE_VERSION = version;
  };
}
