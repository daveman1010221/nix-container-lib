# polar-container-lib/nix/identity.nix
#
# Produces the minimum set of files that make a container a valid Linux
# system, independent of any tools being installed.
#
# Outputs:
#   result.baseInfo   — list of derivations for image contents
#   result.etcPasswd  — /etc/passwd (root only at build time)
#   result.etcGroup   — /etc/group
#   result.etcShadow  — /etc/shadow
#   result.etcGshadow — /etc/gshadow
#   result.etcShells  — /etc/shells (derived from shell config, not hardcoded)
#   result.etcOsRelease — /etc/os-release
#   result.etcIana    — /etc/protocols and /etc/services (iana-etc): protocol and
#                       port names, which libc resolves from them (getprotobyname,
#                       getservbyname). Without /etc/protocols, nft lists a protocol
#                       as a number (6, not tcp), which broke kube-proxy's view of
#                       its own maps in nix-usernetes.
#   result.shSymlink  — /bin/sh → bash symlink (when bash is the root shell)

{ pkgs
, system
, cfg
}:

let
  lib = pkgs.lib;

  # ---------------------------------------------------------------------------
  # OS identity
  # ---------------------------------------------------------------------------
  osReleaseText = ''
    NAME="NixOS"
    ID=nixos
    VERSION="unstable"
    VERSION_CODENAME=unstable
    PRETTY_NAME="NixOS (unstable)"
    HOME_URL="https://nixos.org/"
    SUPPORT_URL="https://nixos.org/nixos/manual/"
    BUG_REPORT_URL="https://github.com/NixOS/nixpkgs/issues"
  '';

  # ---------------------------------------------------------------------------
  # Root shell selection
  #
  # For minimal containers: use the configured shell if set, otherwise
  # fall back to bash (it will be a transitive dep anyway).
  # For non-minimal: always bash for root — the dev user gets fish/nu
  # via start.sh after user creation.
  # ---------------------------------------------------------------------------
  rootShell =
    if cfg.mode == "minimal" && cfg.shell != null then
      cfg.shell.shell
    else
      "${pkgs.bash}/bin/bash";

  # ---------------------------------------------------------------------------
  # User database — root only at build time
  # ---------------------------------------------------------------------------
  # A rootless session's user is made here, at build (types.dhall, Session.Rootless): the container starts as it and can
  # create no one. Its login shell is the configured shell, which /etc/shells lists; dropbear refuses a login whose shell is
  # not listed. A `tty` group (5, the devpts default) lets dropbear give a terminal to the user's group without the chown a
  # non-root process cannot make.
  session = (cfg.startup or { session = { kind = "none"; }; }).session;
  rootless = session.kind == "rootless";
  sessionShell = if registeredShells != [] then builtins.head registeredShells else "${pkgs.bash}/bin/bash";
  rootlessPasswd  = lib.optionalString rootless
    "${session.user.name}:x:${toString session.user.uid}:${toString session.user.gid}::/home/${session.user.name}:${sessionShell}\n";
  rootlessShadow  = lib.optionalString rootless "${session.user.name}:!x:::::::\n";
  rootlessGroup   = lib.optionalString rootless
    "${session.user.name}:x:${toString session.user.gid}:\ntty:x:5:${session.user.name}\n";
  rootlessGshadow = lib.optionalString rootless "${session.user.name}:!::\ntty:!::${session.user.name}\n";

  # The users services run as (types.dhall, ServiceUser), each once, so files they own are named by `ls -l`. No login: the
  # shell is a plain path, not a store path, so it pulls nothing into the image.
  serviceUsers = lib.unique (builtins.filter (u: u != null) (map (s: s.user or null) (cfg.services or [])));
  servicePasswd  = lib.concatMapStrings (u:
    "${u.name}:x:${toString u.uid}:${toString u.gid}:${u.name} service:/var/empty:/sbin/nologin\n") serviceUsers;
  serviceShadow  = lib.concatMapStrings (u: "${u.name}:!x:::::::\n") serviceUsers;
  serviceGroup   = lib.concatMapStrings (u: "${u.name}:x:${toString u.gid}:\n")
    (lib.unique (map (u: { inherit (u) name gid; }) serviceUsers));
  serviceGshadow = lib.concatMapStrings (u: "${u.name}:!::\n")
    (lib.unique (map (u: { inherit (u) name gid; }) serviceUsers));
  passwdText    = "root:x:0:0::/root:${rootShell}\n" + rootlessPasswd + servicePasswd;
  shadowText    = "root:!x:::::::\n" + rootlessShadow + serviceShadow;
  groupText     = "root:x:0:\n" + rootlessGroup + serviceGroup;
  gshadowText   = "root:x::\n" + rootlessGshadow + serviceGshadow;

  # ---------------------------------------------------------------------------
  # Registered shells
  #
  # /etc/shells lists shells valid for login. We derive this strictly from
  # what the container is configured to have — no hardcoded bash/sh fallbacks.
  #
  # Rules:
  #   - shell = None           → empty (no login shells registered)
  #   - shell = Minimal dash   → /bin/sh, /bin/dash
  #   - shell = Minimal nu     → /bin/nu
  #   - shell = Interactive *  → the configured shell binary
  #
  # bash and sh are NOT unconditionally added. If bash lands as a transitive
  # dep but was not requested as a shell, it should not be a registered login
  # shell. That's a security posture decision, not an oversight.
  # ---------------------------------------------------------------------------
  registeredShells =
    if cfg.shell == null then
      []
    else if cfg.shell.type == "minimal-dash" then
      [ "/bin/sh" "/bin/dash" ]
    else if cfg.shell.type == "minimal-nu" then
      [ "/bin/nu" ]
    else if cfg.shell.type == "interactive-fish" then
      [ "/bin/fish" ]
    else if cfg.shell.type == "interactive-nu" then
      [ "/bin/nu" ]
    else
      [];

  shellsText = lib.concatStringsSep "\n" registeredShells
    + (if registeredShells != [] then "\n" else "");

  # ---------------------------------------------------------------------------
  # /bin/sh symlink
  #
  # Many scripts and tools assume /bin/sh exists. For non-minimal containers
  # where bash is the root shell, we create a /bin/sh → bash symlink.
  # For minimal containers:
  #   - dash mode: dash provides /bin/sh natively
  #   - nu mode: no /bin/sh (nushell is not POSIX sh compatible)
  #   - no shell: no /bin/sh
  # ---------------------------------------------------------------------------
  shSymlink =
    if cfg.mode != "minimal" then
      pkgs.runCommand "sh-symlink" {} ''
        mkdir -p $out/bin
        ln -s ${pkgs.bash}/bin/bash $out/bin/sh
      ''
    else if cfg.shell != null && cfg.shell.type == "minimal-dash" then
      pkgs.runCommand "sh-symlink-dash" {} ''
        mkdir -p $out/bin
        ln -s ${pkgs.dash}/bin/dash $out/bin/sh
      ''
    else
      null;

  # ---------------------------------------------------------------------------
  # Derivations
  # ---------------------------------------------------------------------------
  etcPasswd    = pkgs.writeTextDir "etc/passwd"     passwdText;
  etcShadow    = pkgs.writeTextDir "etc/shadow"     shadowText;
  etcGroup     = pkgs.writeTextDir "etc/group"      groupText;
  etcGshadow   = pkgs.writeTextDir "etc/gshadow"    gshadowText;
  etcShells    = pkgs.writeTextDir "etc/shells"     shellsText;
  etcOsRelease = pkgs.writeTextDir "etc/os-release" osReleaseText;
  etcIana      = pkgs.iana-etc;

  rootHome = pkgs.runCommand "root-home" {} ''
    mkdir -p $out/root
    chmod 700 $out/root
  '';

in
{
  inherit etcPasswd etcShadow etcGroup etcGshadow etcShells etcOsRelease etcIana rootHome;
  inherit shSymlink;

  baseInfo =
    [ etcPasswd etcShadow etcGroup etcGshadow etcShells etcOsRelease etcIana rootHome ]
    ++ lib.optional (shSymlink != null) shSymlink;
}
