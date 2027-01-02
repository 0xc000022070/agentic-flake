{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkIf mkEnableOption mkOption types;

  cfg = config.programs.agents;
  pkgLib = import ../../lib/packages.nix {inherit pkgs lib;};

  toolDirs = {
    global = ".agents/skills";
    common = ".agents/skills";
    standard = ".agents/skills";
    claude = ".claude/skills";
  };

  homeDirs =
    toolDirs
    // {
      claude = "${config.programs.claude-code.configDir or "${config.home.homeDirectory}/.claude"}/skills";
    };

  allTools = lib.attrNames (lib.removeAttrs toolDirs ["global" "common" "standard"]);

  # Convert scopes to directories, handling both built-in tools and workspaces
  # For workspaces, expands to the workspace scopes
  scopesToDirs = scopes: let
    normalized =
      if builtins.isList scopes
      then scopes
      else [scopes];
    expandScope = scope:
      if builtins.hasAttr scope toolDirs
      then [homeDirs.${scope}]
      else if builtins.hasAttr scope cfg.workspaces
      then let
        workspace = cfg.workspaces.${scope};
        workspaceScopes =
          if workspace.scopes == []
          then ["global"]
          else workspace.scopes;
      in
        map (
          s:
            if builtins.hasAttr s toolDirs
            then "${workspace.path}/${toolDirs.${s}}"
            else throw "Unknown tool scope '${s}' in workspace '${scope}'"
        )
        workspaceScopes
      else throw "Unknown scope '${scope}': not a built-in tool (${lib.concatStringsSep ", " allTools}) or defined workspace";
  in
    lib.flatten (map expandScope normalized);

  mkConfiguredSkillFiles = rawEntry: let
    entry = pkgLib.materializeConfiguredSkill rawEntry;
    drv = entry.drv;
    plugins = entry.plugins;
    scopes = let
      s = entry.scopes or null;
    in
      if s != null
      then s
      else cfg.defaultScopes;
    prefix = entry.prefix or "";
    dirs = scopesToDirs scopes;
  in
    lib.listToAttrs (lib.flatten (
      map (plugin:
        map (dir:
          lib.nameValuePair "${dir}/${prefix}${plugin}" {
            source = "${drv}/${plugin}";
          })
        dirs)
      plugins
    ));

  isConfiguredEntry = x: builtins.isAttrs x && x ? plugins && (x ? drv || x ? __agenticSkill);

  # Collect skill files per entry, then detect target path conflicts across skills
  allSkillFileLists = map mkConfiguredSkillFiles cfg.skills;

  # Detect conflicts: same target path from different skill entries
  targetSources =
    lib.foldl' (
      acc: fileSet:
        lib.foldl' (
          innerAcc: target:
            innerAcc
            // {
              ${target} = (innerAcc.${target} or []) ++ [fileSet.${target}.source];
            }
        )
        acc (builtins.attrNames fileSet)
    ) {}
    allSkillFileLists;

  conflicts = lib.filterAttrs (_: sources: builtins.length sources > 1) targetSources;
  conflictNames = builtins.attrNames conflicts;

  allSkillFiles =
    if conflictNames != []
    then let
      conflictDetails = lib.concatStringsSep "\n  " (
        map (
          target:
            "${target}:\n    " + lib.concatStringsSep "\n    " conflicts.${target}
        )
        conflictNames
      );
    in
      throw ''
        Plugin name conflicts detected in programs.agents.skills:
          ${conflictDetails}

        Solutions:
        1. Add unique prefixes to conflicting skills:
           (skillA { plugins = [...]; prefix = "skillA-"; })
        2. Select non-conflicting plugins from each skill
        3. Use different scopes to separate conflicting skills
      ''
    else lib.foldl' (acc: fileSet: acc // fileSet) {} allSkillFileLists;
in {
  options.programs.agents = {
    enable = mkEnableOption "Declarative agent skills for AI coding tools";

    defaultScopes = mkOption {
      type = types.listOf types.str;
      default = ["global"];
      description = ''
        Default scopes to install all skills into, unless overridden on individual skill entries.

        Each skill entry can override this by specifying its own `scopes` attribute.

        Built-in scopes:
        - `"global"`, `"common"`, `"standard"` (aliases): `~/.agents/skills/`
        - `"claude"`: `skills/` under `programs.claude-code.configDir` (`~/.claude` by default)

        Example: `defaultScopes = ["global" "claude"];` means all skills go to both
        `~/.agents/skills/` and `~/.claude/skills/`,
        unless a skill specifies `scopes = ["global"];` to override.
      '';
    };

    workspaces = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          path = mkOption {
            type = types.str;
            description = ''
              Relative path to the workspace directory (relative to home directory).
              Example: "Projects/github.com/myapp"
            '';
          };
          scopes = mkOption {
            type = types.listOf types.str;
            default = [];
            description = ''
              List of tool scopes to use within this workspace.
              When a skill is configured with a scope matching a workspace name,
              its skills will be installed at `<workspace-path>/<tool-scope>/`.
              If empty, defaults to `["global"]`.

              Example: with scopes = ["claude" "global"], a skill will be
              installed at both `<path>/.claude/skills/` and `<path>/.agents/skills/`.
            '';
          };
        };
      });
      default = {};
      description = ''
        Declare project-specific workspaces where skills can be scoped.

        Each workspace is a directory with an associated tool scope name.
        You can then use the workspace name as a scope when configuring skills.
      '';
      example = lib.literalExpression ''
        {
          "cc" = {
            path = "Projects/github.com/chanchitaapp";
            scopes = ["claude"];
          };
          "myapi" = {
            path = "src/myapi";
          };
        }
      '';
    };

    skills = mkOption {
      type = types.listOf types.raw;
      default = [];
      description = ''
        List of configured skill entries to install.

        Each entry is created by calling a skill package as a function:

        ```nix
        encoredev.skills {
          plugins = ["encore-api" "encore-database"];
          scopes = ["global" "claude"];  # optional, default: defaultScopes
          prefix = "";                   # optional, default: ""
          rename = {encore-api = "api";}; # optional, default: {}
        }
        ```

        - `plugins`: list of skill names to install from the package
        - `scopes`: where to install — one of:
          - `"global"`, `"common"`, or `"standard"` (all are aliases for ~/.agents/skills/)
          - `"${lib.concatStringsSep "\", \"" allTools}"`
          - a workspace name defined in `workspaces`
          If omitted, inherits `defaultScopes`.
        - `prefix`: string prepended to each skill directory name (to avoid conflicts)
        - `rename`: new names for selected skills, applied to the directory and to `name` and install paths in SKILL.md, which also gets an "Originally named" line

        Skills are symlinked at activation time into each scope directory as:
        `<scope-dir>/<prefix><plugin-name>/` → `<store-path>/<plugin-name>/`
      '';
      example = lib.literalExpression ''
        with pkgs.agent-skills; [
          (encoredev.skills {
            plugins = [
              "encore-api"
              "encore-auth"
              "encore-database"
              "encore-service"
              "encore-testing"
              "encore-code-review"
            ];
            # No scopes specified — will use defaultScopes
          })

          (getsentry.skills {
            plugins = ["find-bugs"];
            scopes = ["cc"];  # Override default scopes for this entry
          })

          (anthropics.skills {
            plugins = ["pdf" "pptx"];
            prefix = "anthropic-";
          })
        ]
      '';
    };
  };

  config = mkIf (cfg.enable && cfg.skills != []) {
    assertions =
      map (entry: {
        assertion = isConfiguredEntry entry;
        message = ''
          programs.agents.skills expects configured entries.
          Call the skill package as a function:
            encoredev.skills { plugins = ["encore-api"]; }
        '';
      })
      cfg.skills;

    home.file = allSkillFiles;
  };
}
