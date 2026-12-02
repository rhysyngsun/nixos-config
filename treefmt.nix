{ pkgs, ... }: {
  # Used to find the project root
  projectRootFile = "flake.nix";
  # Enable the terraform formatter
  programs = {
    nixfmt.enable = true;
    shellcheck.enable = true;
    shfmt.enable = true;

    # Without this, treefmt-nix passes shfmt no `-i`, and shfmt with no
    # formatting flag consults `.editorconfig` instead. There is none here, and
    # the fallback differed between `nix fmt` and `checks.formatting` - the
    # first rewrote every script to tabs, the second then failed demanding the
    # two-space indent the scripts already had. Naming the width makes shfmt
    # ignore editorconfig entirely, so both resolve the same way.
    shfmt.indent_size = 2;
  };
}
