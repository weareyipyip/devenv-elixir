# The shared ci module, with scan-deps on mix.lock
{ lib, ... }:
{
  imports = [ ../../modules/ci.nix ];
  kit.ci.lockfiles = lib.mkDefault [ "mix.lock" ];
}
