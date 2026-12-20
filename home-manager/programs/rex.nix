# Rex — terminal multiplexer by Superlogical. The flake input packages the
# prebuilt release and ships this home-manager module.
#
# On the desktop, run a personal Rex server as a systemd user service, so the
# Rex app on the Macs can reach it over ssh (`rex -S ssh://desktop.local ...`,
# or add it with `rex hosts add desktop ssh://desktop.local`).
#
# The user service starts at login and stops at logout. To keep it running at
# boot and while logged out, enable lingering once on the desktop:
#
#   loginctl enable-linger
#
# (on NixOS, `users.users.znd4.linger = true` does the same declaratively).
#
# On a Mac the Rex app runs the server itself, so nothing is enabled there.
{
  config,
  lib,
  inputs,
  ...
}:
let
  enable = config.znd4.hostname == "desktop";
in
{
  imports = [ inputs.rex.homeManagerModules.default ];

  config = lib.mkIf enable {
    # The rex CLI, its terminfo entry, and the ssh guard that stops ssh from
    # passing TERM=xterm-rex to hosts that don't know it.
    programs.rex.enable = true;
    services.rex.enable = true;
  };
}
