{
  pkgs,
  lib,
}: let
  skillApi = import ./skill-api.nix {inherit lib;};
  inherit (skillApi) normalizeSrc assertKnownPlugins mkSkill;

  mkSkillDerivation = {
    src,
    skillMap,
    pname ? "agent-skills",
    version ? "dev",
    meta ? {},
    inlineContent ? {},
  }: let
    isInline = src == "inline";
    normalizedSrc =
      if isInline
      then null
      else normalizeSrc src;
  in
    pkgs.stdenvNoCC.mkDerivation (
      {
        inherit pname version meta;
        src = normalizedSrc;

        dontBuild = true;
        dontConfigure = true;

        installPhase = ''
          mkdir -p "$out"
          ${lib.concatMapStringsSep "\n" (
            plugin: let
              relPath = skillMap.${plugin};
            in
              if inlineContent ? ${plugin}
              then ''
                              mkdir -p "$out/${plugin}"
                              cat > "$out/${plugin}/SKILL.md" << 'CONTENT'
                ${inlineContent.${plugin}}
                CONTENT
              ''
              else let
                srcPath =
                  if relPath == "."
                  then "$src"
                  else "$src/${relPath}";
              in ''
                mkdir -p "$out/$(dirname '${plugin}')"
                cp -rL "${srcPath}" "$out/${plugin}"
              ''
          ) (builtins.attrNames skillMap)}

          ${
            if !isInline
            then ''
              for f in AGENTS.md CLAUDE.md; do
                [ -f "$src/$f" ] && cp "$src/$f" "$out/" || true
              done
            ''
            else ""
          }
        '';
      }
      // (
        if isInline
        then {dontUnpack = true;}
        else {}
      )
    );

  # Agents may take a skill's name from its frontmatter or from its directory,
  # so a rename changes both.
  applyRename = entry: let
    rename = entry.rename or {};
    newName = plugin: rename.${plugin} or plugin;
    plugins = map newName entry.plugins;
    unselected = lib.subtractLists entry.plugins (builtins.attrNames rename);
    invalid = lib.filter (name: builtins.match "[a-z0-9]+(-[a-z0-9]+)*" name == null) (builtins.attrValues rename);
  in
    if rename == {}
    then entry
    else if unselected != []
    then throw "rename: skill(s) not listed in `plugins`: ${lib.concatStringsSep ", " unselected}"
    else if invalid != []
    then throw "rename: new names must be lowercase letters, digits and single hyphens: ${lib.concatStringsSep ", " invalid}"
    else if !lib.allUnique plugins
    then throw "rename: two skills would share a name: ${lib.concatStringsSep ", " plugins}"
    else
      entry
      // {
        inherit plugins;
        drv = pkgs.runCommandLocal "agent-skills-renamed" {} ''
          mkdir -p "$out"
          ${lib.concatMapStringsSep "\n" (plugin: ''
              cp -rL "${entry.drv}/${plugin}" "$out/${newName plugin}"
            '')
            entry.plugins}
          chmod -R u+w "$out"
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (plugin: name: ''
                skill="$out/${name}/SKILL.md"
                declared=
                note='> Originally named `${plugin}`.'
                if [ "$(head -n 1 "$skill")" = "---" ]; then
                  declared=$(sed -n '1,/^---$/s/^name: *//p' "$skill")
                  if [ -n "$declared" ] && [ "$declared" != '${plugin}' ]; then
                    note="> Originally named \`$declared\` (directory \`${plugin}\`)."
                  fi
                  sed -i -e '1,/^---$/s/^name:.*/name: ${name}/' -e "2,/^---\$/{/^---\$/a\\
              \\
              $note
                  }" "$skill"
                else
                  sed -i "1i $note\n" "$skill"
                fi
                for old in "$declared" '${plugin}'; do
                  if [[ "$old" =~ ^[A-Za-z0-9_-]+$ ]]; then
                    sed -i -E "s#(^|[^[:alnum:]_-])(\.[a-z-]+/skills/)$old/#\1\2${entry.prefix or ""}${name}/#g" "$skill"
                  fi
                done
            '')
            rename)}
        '';
      };
in {
  inherit mkSkill;

  mkMaterializedSkill = {
    src,
    skillMap,
    pname ? "agent-skills",
    version ? "dev",
    meta ? {},
    inlineContent ? {},
  }: let
    drv = mkSkillDerivation {
      inherit src skillMap pname version meta inlineContent;
    };
  in
    drv
    // {
      availablePlugins = builtins.attrNames skillMap;
      inherit src skillMap;

      __functor = self: {
        plugins,
        scopes ? null,
        prefix ? "",
        rename ? {},
      }:
        builtins.seq (assertKnownPlugins self.availablePlugins plugins) {
          inherit plugins scopes prefix rename;
          drv = self;
        };
    };

  materializeConfiguredSkill = entry:
    applyRename (
      if entry ? drv
      then entry
      else if entry ? __agenticSkill && entry ? src && entry ? skillMap
      then
        entry
        // {
          drv = mkSkillDerivation {
            inherit (entry) src skillMap;
            pname = "agent-skill-bundle";
            inlineContent = entry.__inlineSkillContent or {};
          };
        }
      else entry
    );

  mkSkillPackage = {
    owner,
    repo,
    rev,
    sha256,
  }: let
    src =
      if sha256 != ""
      then pkgs.fetchFromGitHub {inherit owner repo rev sha256;}
      else
        pkgs.fetchGit {
          url = "https://github.com/${owner}/${repo}";
          inherit rev;
        };
    drv = pkgs.stdenvNoCC.mkDerivation {
      pname = "${owner}-${repo}";
      version = rev;
      inherit src;

      dontBuild = true;
      dontConfigure = true;

      # Skill repos come in two flavours:
      #   1. Umbrella — root SKILL.md defines the skill, sub-dirs are
      #      supporting content (e.g. novuhq/skills → "novu").
      #   2. Flat — no root SKILL.md, each sub-dir is an independent
      #      skill (e.g. encoredev/skills → "encore-testing", …).
      # When a root SKILL.md exists, copy the entire source as a
      # single skill whose name comes from frontmatter or the repo.
      installPhase = ''
        mkdir -p "$out"

        if [ -f "./SKILL.md" ]; then
          skill_name=$(sed -n '/^---$/,/^---$/{/^name: */{ s/^name: *//; s/ *$//; p; q; }}' "./SKILL.md")
          if [ -z "$skill_name" ]; then
            skill_name="${repo}"
          fi
          skill_name=$(echo "$skill_name" | tr '[:upper:]' '[:lower:]' | tr ' _' '--' | sed 's/--*/-/g; s/^-//; s/-$//')
          cp -rL . "$out/$skill_name"
        else
          for skill_file in $(find -L . -name SKILL.md -type f); do
            skill_dir=$(dirname "$skill_file")

            [ "$skill_dir" = "." ] && continue
            if echo "$skill_dir" | grep -qi "template"; then continue; fi

            skill_name=$(sed -n '/^---$/,/^---$/{/^name: */{ s/^name: *//; s/ *$//; p; q; }}' "$skill_file")

            if [ -z "$skill_name" ]; then
              skill_name=$(basename "$skill_dir")
            fi

            skill_name=$(echo "$skill_name" | tr '[:upper:]' '[:lower:]' | tr ' _' '--' | sed 's/--*/-/g; s/^-//; s/-$//')

            if [ -d "$out/$skill_name" ]; then
              continue
            fi

            cp -rL "$skill_dir" "$out/$skill_name" || true
          done
        fi

        for f in AGENTS.md CLAUDE.md; do
          [ -f "$f" ] && cp "$f" "$out/" || true
        done
      '';
    };
  in
    drv
    // {
      __functor = self: {
        plugins,
        scopes ? null,
        prefix ? "",
        rename ? {},
      }: {
        inherit plugins scopes prefix rename;
        drv = self;
      };
    };

  # The provider split in sources.json (official/unofficial) is a sync detail;
  # the exposed tree is flat: <org>.<repo>.
  buildPackageTree = mkSkill: providers: let
    orgs = lib.foldl' lib.recursiveUpdate {} (lib.attrValues providers);
  in
    lib.mapAttrs (
      _: orgRepos:
        lib.mapAttrs (
          _: repoData:
            mkSkill repoData
        )
        orgRepos
    )
    orgs;
}
