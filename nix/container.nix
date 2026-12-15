# polar-container-lib/nix/container.nix
#
# mkContainer: the library's primary entry point.
#
# Takes a pre-rendered Nix file (produced by `dhall-to-nix` from a Dhall
# ContainerConfig) and produces a complete OCI image derivation plus a
# host-side devShell.
#
# PARAMETERS
# ----------
#   pkgs             — nixpkgs instance
#   system           — e.g. "x86_64-linux"
#   inputs           — consuming flake's inputs (for PackageRef resolution)
#   configNixPath    — path to the pre-rendered Nix file (from dhall-to-nix)
#   config           — instead of configNixPath, the configuration itself, as importing that file gives it: for a flake
#                      that builds on another's configuration (adds a service to it, say) without a file of its own
#   extraDerivations — optional list of additional derivations to add to the
#                      image's bin environment (e.g. a custom entrypoint binary)
#   extraCommands    — optional shell run in the image root at assembly (dockerTools
#                      extraCommands): files the image carries as files, not as
#                      store symlinks (configuration a volume may copy out of it)
#   extraConfig      — optional OCI config fields, merged over the defaults
#                      (Labels, Volumes, StopSignal, ...)
#   tag              — the image tag (default "latest")
#   imageName        — the image's name, the reference a runtime knows it by (default the config's name). It may hold a
#                      registry host ("localhost/agent", as podman names what it builds): store paths, the SBOM and the
#                      title label keep the config's name, since a store name cannot hold "/".
#
# AUTHORING WORKFLOW
# ------------------
# 1. Edit your container.dhall
# 2. Run: just render   (or: dhall-to-nix --file container.dhall > container.nix)
# 3. Commit both container.dhall and container.nix
# 4. nix build — sandbox-safe, no Dhall evaluation at build time
#
# TYPE SAFETY
# -----------
# You still get full Dhall type checking when you run `just render-container`.
# The type errors surface at authoring time, not at Nix build time. The
# committed container.nix is the validated, rendered output.
#
# USAGE IN A PROJECT FLAKE
# ------------------------
#   let
#     lib = inputs.nix-container-lib;
#     container = lib.lib.${system}.mkContainer {
#       inherit system pkgs inputs;
#       configNixPath = ./container.nix;   # pre-rendered from container.dhall
#
#       # Optional: locally-built derivations that cannot be expressed as
#       # dhall PackageRef entries (e.g. binaries built by craneLib or
#       # writeShellApplication in the same flake). These are appended to
#       # the package set resolved from container.nix and included in the
#       # image alongside packages declared in packageLayers.
#       extraDerivations = [ myLocalBinary ];
#     };
#   in {
#     packages.devContainer = container.image;
#     devShells.default     = container.devShell;
#   }

{ pkgs
, system
, inputs
, configNixPath ? null
, config ? null
, extraDerivations ? []
, extraCommands ? ""
, extraConfig ? {}
, tag ? "latest"
, imageName ? null
}:

let
  lib = pkgs.lib;

  # ---------------------------------------------------------------------------
  # Import and translate config
  # ---------------------------------------------------------------------------
  rawCfg =
    if config != null then config
    else if configNixPath != null then import configNixPath
    else throw "mkContainer: configNixPath or config";
  cfg    = import ./from-dhall.nix { inherit pkgs inputs; cfg = rawCfg; };

  isMinimal = cfg.mode == "minimal";

  # ---------------------------------------------------------------------------
  # Identity & filesystem spine
  # ---------------------------------------------------------------------------
  identity = import ./identity.nix { inherit pkgs system cfg; };

  # ---------------------------------------------------------------------------
  # Nix-in-Nix infrastructure (mode-aware)
  # ---------------------------------------------------------------------------
  nixInfra = import ./nix-infra.nix { inherit pkgs system cfg inputs; };

  # ---------------------------------------------------------------------------
  # Package sets (for banner tool list)
  # ---------------------------------------------------------------------------
  packageSets = import ./packages.nix { inherit pkgs inputs; };

  # ---------------------------------------------------------------------------
  # Build the package environment
  # ---------------------------------------------------------------------------
  startScript =
    if isMinimal then null
    else import ./entrypoint.nix { inherit pkgs cfg devEnv inputs; };

  containerHelpScript =
    if isMinimal then null
    else import ./container-help.nix { inherit pkgs cfg; };

  devEnv = pkgs.buildEnv {
    name        = "${cfg.name}-env";
    paths       =
      cfg.packages
      ++ extraDerivations
      ++ lib.optional (identity.shSymlink != null) identity.shSymlink
      ++ lib.optionals (!isMinimal) (
           [ startScript containerHelpScript ]
         );
    pathsToLink = [ "/bin" "/lib" "/inc" "/etc/ssl/certs" ];
  };

  # ---------------------------------------------------------------------------
  # Shell files (mode-aware)
  # ---------------------------------------------------------------------------
  shellFiles =
    if cfg.shell == null then []
    else import ./shell.nix { inherit pkgs cfg devEnv; };

  # ---------------------------------------------------------------------------
  # Pipeline runner (non-minimal only)
  # ---------------------------------------------------------------------------
  pipelineFiles =
    if cfg.pipeline != null && !isMinimal
    then import ./pipeline.nix { inherit pkgs cfg; }
    else [];

  # ---------------------------------------------------------------------------
  # TLS certificates (non-minimal only)
  # ---------------------------------------------------------------------------
  tlsDerivation =
    if cfg.tls != null && cfg.tls.generateCerts && !isMinimal
    then import ./gen-certs.nix { inherit pkgs cfg; }
    else null;

  # ---------------------------------------------------------------------------
  # SBOM
  # ---------------------------------------------------------------------------
  preliminaryContents =
    [ devEnv ]
    ++ shellFiles
    ++ pipelineFiles
    ++ nixInfra.configFiles
    ++ [ nixInfra.ldLinker nixInfra.usrBinEnv nixInfra.fhsDirs ]
    ++ lib.optional (tlsDerivation != null) tlsDerivation;

  preliminaryClosureInfo = pkgs.closureInfo {
    rootPaths = preliminaryContents ++ identity.baseInfo;
  };

  sbom = import ./sbom.nix {
    inherit pkgs cfg;
    closureInfo = preliminaryClosureInfo;
  };

  # ---------------------------------------------------------------------------
  # Container info banner
  # ---------------------------------------------------------------------------
  containerInfo = import ./banner.nix {
    inherit pkgs cfg packageSets;
  };

  # ---------------------------------------------------------------------------
  # Full contents list
  # ---------------------------------------------------------------------------
  allContents =
    preliminaryContents
    ++ [ sbom containerInfo ];

  # ---------------------------------------------------------------------------
  # Nix DB and GC roots (non-minimal)
  # ---------------------------------------------------------------------------
  closureInfo = pkgs.closureInfo {
    rootPaths = allContents ++ identity.baseInfo;
  };

  # The image's Nix database, the closure registered in it, made under `root` the same on every build: --load-db
  # registers each path at the time it runs, so each is given the time the store gives every file (1, as its mtime);
  # VACUUM lays the file out from its rows alone; and the WAL and its shared-memory index are left empty, as a first
  # connection makes them, not as this build's left them. The entrypoint copies and chmods all six files.
  loadNixDb = root: ''
    mkdir -p ${root}/nix/var/nix/db
    NIX_REMOTE=local?root=${root} ${pkgs.nix}/bin/nix-store --load-db < ${closureInfo}/registration
    ${pkgs.sqlite}/bin/sqlite3 ${root}/nix/var/nix/db/db.sqlite \
      'UPDATE ValidPaths SET registrationTime = 1; VACUUM;'
    : > ${root}/nix/var/nix/db/db.sqlite-wal
    : > ${root}/nix/var/nix/db/db.sqlite-shm
  '';

  nixDbRegistration =
    if !nixInfra.withNix then null
    else pkgs.runCommand "nix-db-registration" {} (loadNixDb "$out");

  # The database made twice, a second apart, must be the same bytes: an image that carries it is reproducible only if it
  # is.
  nixDbReproducible =
    if !nixInfra.withNix then null
    else pkgs.runCommand "nix-db-reproducible" {} ''
      ${loadNixDb "$TMPDIR/first"}
      sleep 1
      ${loadNixDb "$TMPDIR/second"}
      diff -r $TMPDIR/first $TMPDIR/second
      touch $out
    '';

  gcRoots =
    if !nixInfra.withNix then null
    else import ./gc-roots.nix { inherit pkgs allContents; };

  # ---------------------------------------------------------------------------
  # OCI User field
  # ---------------------------------------------------------------------------
  # A rootless session starts as its own user (types.dhall, Session.Rootless); otherwise staticUid, else root.
  session = (cfg.startup or { session = { kind = "none"; }; }).session;
  rootless = session.kind == "rootless";

  containerUser =
    if rootless
    then "${toString session.user.uid}:${toString session.user.gid}"
    else if cfg.staticUid != null && cfg.staticGid != null
    then "${toString cfg.staticUid}:${toString cfg.staticGid}"
    else "0:0";

  # A rootless session's home, made at build and owned by its user, mode 700, so that dropbear's check of the path to
  # authorized_keys (every component up to the home: owned by the user or root, not writable by group or others) passes
  # whatever the mounts are. What has to be writable points out of it: ~/.ssh at /run/ssh (made at start, mode 700), and
  # ~/.config, ~/.cache and ~/.local into ~/work, the mount point of the work volume. Run under fakeroot, so the ownership
  # is in the layer.
  rootlessHome = lib.optionalString rootless (
    let n = session.user.name;
        owner = "${toString session.user.uid}:${toString session.user.gid}";
    in ''
      mkdir -p home/${n}/work
      ln -s /run/ssh       home/${n}/.ssh
      ln -s work/.config   home/${n}/.config
      ln -s work/.cache    home/${n}/.cache
      ln -s work/.local    home/${n}/.local
      chown -h -R ${owner} home/${n}
      chmod 700 home/${n}
    '');

  # ---------------------------------------------------------------------------
  # OCI Cmd
  #
  # Minimal mode: exec entrypoint or shell directly — no start.nu
  # Non-minimal:  exec nu → start.nu — no bash dependency
  # ---------------------------------------------------------------------------
  containerCmd =
    if isMinimal then
      if cfg.entrypoint != null then
        [ "/bin/${cfg.entrypoint}" ]
      else if cfg.shell != null then
        [ cfg.shell.shell ]
      else
        throw "container.nix: minimal mode requires entrypoint or shell"
    else
      [ "/bin/nu" "/bin/start.nu" ];

  # ---------------------------------------------------------------------------
  # Build-time env
  # ---------------------------------------------------------------------------
  minimalBuildEnv =
    [ "PATH=/bin:/usr/bin" ]
    ++ lib.optionals (cfg.shell != null) [
      "SHELL=${cfg.shell.shell}"
    ]
    ++ cfg.buildTimeEnv;

  standardBuildEnv =
    [ "PATH=/bin:/usr/bin:/root/.cargo/bin"
      "CC=clang"
      "CXX=clang++"
      "CMAKE=/bin/cmake"
      "CMAKE_MAKE_PROGRAM=/bin/make"
      "LANG=en_US.UTF-8"
      # start.nu sets it too, but a process started in the container another way (kubectl exec, podman exec) has only this.
      "LOCALE_ARCHIVE=${pkgs.glibcLocalesUtf8}/lib/locale/locale-archive"
      "TZ=UTC"
      "MANPAGER=sh -c 'col -bx | bat --language man --style plain'"
      "MANPATH=/share/man"
      "RUSTFLAGS=-Clinker=clang-lld-wrapper"
      "PKG_CONFIG_PATH=/lib/pkgconfig"
      "SHELL=${if cfg.shell != null then cfg.shell.shell else "/bin/nu"}"
      "SSL_CERT_DIR=/etc/ssl/certs"
      "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
      "CARGO_HTTP_CAINFO=/etc/ssl/certs/ca-bundle.crt"
      "USER=root"
    ] ++ cfg.buildTimeEnv;

  # ---------------------------------------------------------------------------
  # OCI image assembly
  # ---------------------------------------------------------------------------
  # What the image's root holds: its contents, linked in from the store, and the files rootCommands writes there.
  rootContents =
    allContents
    ++ lib.optionals nixInfra.withNix [
         nixDbRegistration
         gcRoots
       ];

  rootCommands = ''
    mkdir -p etc
    install -m 644 ${identity.etcPasswd}/etc/passwd       etc/passwd
    install -m 644 ${identity.etcGroup}/etc/group         etc/group
    install -m 644 ${identity.etcShells}/etc/shells       etc/shells
    install -m 644 ${identity.etcOsRelease}/etc/os-release etc/os-release
    install -m 644 ${identity.etcIana}/etc/protocols      etc/protocols
    install -m 644 ${identity.etcIana}/etc/services       etc/services
    install -m 640 ${identity.etcShadow}/etc/shadow       etc/shadow
    install -m 640 ${identity.etcGshadow}/etc/gshadow     etc/gshadow
  '' + extraCommands;

  # The image's settings: its command, user, working directory, environment, volumes and labels.
  ociConfig = lib.recursiveUpdate {
    Cmd        = containerCmd;
    User       = containerUser;
    WorkingDir = "/workspace";
    Env        = if isMinimal then minimalBuildEnv else standardBuildEnv;
    Volumes    = {};
    Labels     = {
      "org.opencontainers.image.title"   = cfg.name;
      "org.opencontainers.image.created" = "1970-01-01T00:00:00Z";
      "org.opencontainers.image.vendor"  = "nix-container-lib";
      "org.opencontainers.image.sbom"    = "/_manifest/spdx.json";
    };
  } extraConfig;

  image = pkgs.dockerTools.buildLayeredImage {
    name      = if imageName != null then imageName else cfg.name;
    inherit tag;
    maxLayers = if isMinimal then 10 else 20;
    contents = rootContents;
    extraCommands = rootCommands;
    fakeRootCommands = rootlessHome;
    config = ociConfig;
  };

  # The same root as a directory, for a runtime that runs a container from one (podman's --rootfs) on a machine whose
  # own store holds the closure: the image's top level, links into the store and the files rootCommands writes, laid
  # out as the image's top layer is (dockerTools makes that layer the same way, a symlinkJoin of the contents with the
  # commands run in it), and no copy of the store, which the runtime mounts in, read-only, from the machine's. So what
  # the container runs is read from the machine's store, as it is checked there, and never copied out of it. Its
  # settings are `rootfsConfig`, what an image carries in its config. A rootless session's home is owned by its user,
  # which a directory in the store cannot be: such a container has no rootfs.
  rootfs =
    if rootless then null
    else pkgs.symlinkJoin {
      name = "${cfg.name}-rootfs";
      paths = rootContents;
      # What a runtime makes in a root it can write, made here for one it cannot: the mount points of /dev, /proc and
      # /sys, /etc/mtab (podman refuses a root without it: "creating /etc/mtab symlink: read-only file system"), and
      # the file podman binds at /run/.containerenv, which crun looks for in the root itself.
      postBuild = ''
        cd $out
        ${rootCommands}
        mkdir -p dev proc sys run
        [ -e etc/mtab ] || ln -s ../proc/self/mounts etc/mtab
        [ -e run/.containerenv ] || : > run/.containerenv
      '';
    };
  rootfsConfig = pkgs.writeText "${cfg.name}-rootfs.json" (builtins.toJSON ociConfig);

  # ---------------------------------------------------------------------------
  # Host-side dev shell (non-minimal)
  # ---------------------------------------------------------------------------
  devShell = import ./dev-shell.nix {
    inherit pkgs cfg inputs;
    tlsDerivation = tlsDerivation;
  };

in
  {
    inherit image rootfs rootfsConfig devShell;
    inherit cfg devEnv closureInfo nixDbReproducible;
  }
