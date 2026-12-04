{
  description = "nix-microsoft-skills: Claude Code skills for the Microsoft / .NET stack, packaged as a Nix flake";

  inputs = {
    # Rolling unstable: skills are content, not built artifacts, so we want
    # the most recent treefmt / nixfmt / shellcheck without waiting for the
    # next NixOS release. Pin a release branch instead if reproducibility
    # across years matters more than tool recency.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    systems.url = "github:nix-systems/default";

    # The skill builder library (zero skill inputs). Used both to BUILD this
    # repo's own output skills (`lib.mkSkillFlake`) and, via
    # `flakeModules.devshellSkills`, to wire the root dev shell to the runtime
    # `skills-devshell/` sub-flake. That module bundles numtide/devshell, so
    # this flake needs no `devshell` input of its own.
    agent-skills-nix = {
      url = "github:nhooey/agent-skills-nix";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        systems.follows = "systems";
        flake-parts.follows = "flake-parts";
        treefmt-nix.follows = "treefmt-nix";
      };
    };
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    document-skills = {
      url = "github:nhooey/document-skills";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        treefmt-nix.follows = "treefmt-nix";
        agent-skills-nix.follows = "agent-skills-nix";
      };
    };
  };

  outputs =
    {
      flake-parts,
      systems,
      ...
    }@inputs:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = import systems;
      imports = [
        # Bundles numtide/devshell + the whole dev-shell skills convention
        # (motd, install-skills startup, the ci/dev/maintenance command trio,
        # and the reap-skills/update-skills-devshell pair). Configured via the
        # `agent-skills-nix.devshellSkills` options block below.
        inputs.agent-skills-nix.flakeModules.devshellSkills
        inputs.treefmt-nix.flakeModule
      ];

      # Passing `motd` replaces the module's generated banner with a short
      # one that points at `menu`.
      agent-skills-nix.devshellSkills = {
        name = "nix-microsoft-skills";
        motd = ''
          {bold}{14}nix-microsoft-skills{reset}
          Run {bold}menu{reset} to list available commands.
        '';
      };

      perSystem =
        {
          pkgs,
          system,
          lib,
          ...
        }:
        let
          pins = import ./pins.nix;

          # Memoize per-repo fetches: one tarball per unique (owner, repo,
          # rev), shared across every skill that pins to it.
          repoSrcs = lib.mapAttrs (
            _: cfg:
            pkgs.fetchFromGitHub {
              inherit (cfg)
                owner
                repo
                rev
                hash
                ;
            }
          ) pins.repos;

          # Build one skill via agent-skills-nix.lib.mkSkillFlake and return
          # a { key; drv; } pair where `key` is the lib's own namespaced
          # attribute key (agent-skill-nhooey-microsoft-<name>) so downstream
          # aggregators see a consistent prefix and bare names never leak.
          mkOne =
            name: pin:
            let
              repoCfg = pins.repos.${pin.repo};
              repoSrc = repoSrcs.${pin.repo};
              skillSrc = "${repoSrc}/${pin.srcSubdir}";
              flake = inputs.agent-skills-nix.lib.mkSkillFlake {
                inherit (inputs) nixpkgs;
                skillName = name;
                src = skillSrc;
                inherit (pin) description;
                systems = [ system ];
                # Namespace the package key by this repo's curation identity
                # (`agent-skill-nhooey-microsoft-<name>`) rather than the upstream
                # author. These are nhooey's curated Microsoft/.NET skills; the
                # only significant token in the repo name is `microsoft`, so the
                # per-skill keys read `nhooey-microsoft` uniformly instead of
                # scattering across each upstream owner. `source` still feeds the
                # homepage/provenance below.
                namespaceFn = _: "nhooey-microsoft";
                # Hand the upstream repo coords to the builder for provenance;
                # `namespaceFn` above ignores them when naming the key.
                source = {
                  inherit (repoCfg) owner repo rev;
                };
              };
              # The lib hands back its canonical namespaced key
              # (agent-skill-nhooey-microsoft-<name>) as `passthru.packageKey`, so we
              # re-key by it directly instead of rediscovering the convention.
              base = flake.packages.${system}.default;
            in
            {
              key = base.packageKey;
              drv = base.overrideAttrs (old: {
                meta = (old.meta or { }) // {
                  homepage = "https://github.com/${repoCfg.owner}/${repoCfg.repo}/tree/${repoCfg.rev}/${pin.srcSubdir}";
                };
                passthru = (old.passthru or { }) // {
                  upstream = {
                    inherit (repoCfg) owner repo rev;
                    inherit (pin) srcSubdir;
                  };
                };
              });
            };

          skillDrvs = lib.listToAttrs (
            lib.map (pair: lib.nameValuePair pair.key pair.drv) (
              lib.attrValues (lib.mapAttrs mkOne pins.skills)
            )
          );

          all = pkgs.symlinkJoin {
            name = "agent-skills-nhooey-microsoft-all";
            paths = lib.attrValues skillDrvs;
          };

          # Asserts the aggregate shape that every downstream relies on:
          # one directory per pinned skill, each with a top-level SKILL.md whose YAML
          # frontmatter parses, carries `name:`, and matches the directory.
          # Silent corruption is worse than a noisy failure here. yq-go parses
          # the frontmatter.
          skillsValid =
            pkgs.runCommand "skills-valid"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  pkgs.yq-go
                ];
                inherit all;
                expectedCount = toString (lib.length (lib.attrNames pins.skills));
                expected = lib.concatStringsSep "\n" (lib.attrNames pins.skills);
              }
              ''
                python3 ${./scripts/check_skills.py} \
                  "$all/share/claude-skills" \
                  "$expectedCount" \
                  <(printf '%s\n' "$expected" | sort)
                touch $out
              '';

          # The repository's own commands as one tool, on the dev shell's PATH.
          skills-dev = pkgs.writeShellApplication {
            name = "skills-dev";
            runtimeInputs = [
              pkgs.git
              pkgs.python3
              pkgs.yq-go
            ];
            text = ''
              exec python3 ${./scripts/skills_dev.py} "$@"
            '';
          };

          # Unit tests for the scripts' pure cores, plus the pin rewrite run
          # against the real pins.nix, and the packaged skills-dev
          # answering --help.
          scriptsTests =
            pkgs.runCommand "scripts-tests"
              {
                nativeBuildInputs = [
                  pkgs.python3
                  pkgs.yq-go
                ];
                src = lib.fileset.toSource {
                  root = ./.;
                  fileset = lib.fileset.unions [
                    ./scripts
                    ./pins.nix
                  ];
                };
              }
              ''
                PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover \
                  --start-directory "$src/scripts/tests" --verbose
                ${lib.getExe skills-dev} --help >/dev/null
                touch $out
              '';
        in
        {
          packages = skillDrvs // {
            agent-skills-nhooey-microsoft-all = all;
            default = all;
          };

          checks = {
            skills-valid = skillsValid;
            scripts-tests = scriptsTests;
          }
          // (lib.mapAttrs' (n: v: lib.nameValuePair "skill-${n}" v) skillDrvs);

          treefmt = {
            projectRootFile = "flake.nix";
            programs.nixfmt.enable = true;
            programs.shfmt.enable = true;
            settings.formatter.markdown-sentence-per-line = {
              command = pkgs.lib.getExe inputs.document-skills.packages.${system}.markdown-sentence-per-line;
              includes = [ "*.md" ];
            };
          };

          # The devshellSkills module (imported above) supplies this devShell's
          # name, motd, the install-skills startup, the ci/dev/maintenance
          # command trio (check / fmt / update-flake), and the skills commands
          # (reap-skills / update-skills-devshell). Only nix-microsoft-skills'
          # own packages and its skills-dev tool are set here; both are list
          # options, so they merge onto the module's rather than replacing them.
          devshells.default = {
            packages = [
              pkgs.gh
              pkgs.jq
              pkgs.nixfmt
              pkgs.shfmt
              pkgs.shellcheck
              pkgs.python3
              pkgs.yq-go
            ];
            commands = [
              {
                category = "dev";
                name = "skills-dev";
                help = "build: build skill packages; test: run the scripts' unit tests; bump: compare pins with GitHub (--apply rewrites)";
                package = skills-dev;
              }
            ];
          };

          apps.bump = {
            type = "app";
            meta.description = "Compare pinned upstream revs to GitHub HEAD; rewrite with --apply";
            program = toString (
              pkgs.writeShellApplication {
                name = "bump";
                runtimeInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gh
                  pkgs.jq
                  pkgs.nix
                ];
                text = ''
                  exec bash ${./scripts}/bump.sh "$@"
                '';
              }
              + "/bin/bump"
            );
          };
        };
    };
}
