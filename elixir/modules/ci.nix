{ lib, ... }:
{
  imports = [ ../../modules/ci.nix ];
  kit.ci.lockfiles = lib.mkDefault [ "mix.lock" ];
}
