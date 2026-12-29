{lib}: let
  normalizeSrc = src:
    if builtins.typeOf src == "path"
    then src
    else if builtins.isAttrs src && src ? outPath
    then src
    else let
      coerced = builtins.tryEval (toString src);
    in
      if coerced.success
      then /. + builtins.unsafeDiscardStringContext coerced.value
      else throw "mkSkill expects `src` to be a path-like value such as `./.`, `builtins.fetchGit { ...; }`, or a derivation like `pkgs.fetchFromGitHub { ...; }`";

  # Store paths look like /nix/store/<32-char-hash>-source; strip the hash so
  # fetcher/flake-input sources yield "source" instead of "<hash>-source".
  stripStoreHash = s: let
    unhashed = builtins.match "[0-9a-df-np-sv-z]{32}-(.*)" s;
  in
    if unhashed != null
    then lib.head unhashed
    else s;

  rootSkillName = src: let
    parts = lib.filter (part: part != "") (lib.splitString "/" (toString src));
  in
    if parts == []
    then throw "mkSkill could not derive a root skill name from src"
    else stripStoreHash (lib.last parts);

  isTemplate = relParts: lib.any (part: builtins.match ".*[Tt]emplate.*" part != null) relParts;

  discoverSkills = src: let
    normalizedSrc = normalizeSrc src;

    # Recursively scan directory tree for SKILL.md files, building (skillId -> relPath) map.
    # Skips directories matching template patterns.
    # Symlinks are excluded: readDir on a symlink-to-file causes an
    # uncatchable abort in Nix.  fetchFromGitHub already resolves
    # directory symlinks inside tarballs, and mkSkillPackage uses
    # find -L at build time, so nothing is lost in practice.
    scan = path: relParts: let
      entries = builtins.readDir path;
      relPath = lib.concatStringsSep "/" relParts;
      hasSkill = entries ? "SKILL.md";
      isTemplatePath = isTemplate relParts;

      current =
        if hasSkill && !isTemplatePath
        then let
          skillId =
            if relParts == []
            then rootSkillName normalizedSrc
            else lib.last relParts;
        in [
          {
            name = skillId;
            value =
              if relPath == ""
              then "."
              else relPath;
          }
        ]
        else [];

      dirs = builtins.attrNames (lib.filterAttrs (_: kind: kind == "directory") entries);

      deeper = lib.flatten (map (name: scan (path + "/${name}") (relParts ++ [name])) dirs);
    in
      current ++ deeper;

    scanned = scan normalizedSrc [];

    # Keep only first occurrence of each skill name (shallowest directory wins).
    # Duplicates within a source are allowed — conflict only matters if the user
    # actually selects an ambiguous plugin (checked at selection time).
    unique =
      (lib.foldl' (
          acc: e:
            if builtins.hasAttr e.name acc.seen
            then acc
            else {
              result = acc.result ++ [e];
              seen = acc.seen // {${e.name} = true;};
            }
        ) {
          result = [];
          seen = {};
        }
        scanned).result;

    # Track which names are ambiguous so we can warn at selection time
    nameToPaths =
      lib.foldl' (
        acc: e:
          acc // {${e.name} = (acc.${e.name} or []) ++ [e.value];}
      ) {}
      scanned;
    duplicateMap = lib.filterAttrs (_: paths: builtins.length paths > 1) nameToPaths;

    discovered = lib.listToAttrs unique;
  in
    if scanned == []
    then throw "mkSkill found no SKILL.md files under ${toString normalizedSrc}. Ensure skill directories contain SKILL.md and are not in 'template' directories."
    else {
      skillMap = discovered;
      inherit duplicateMap;
    };

  assertKnownPlugins = availablePlugins: requestedPlugins: let
    unknown = lib.filter (plugin: !(builtins.elem plugin availablePlugins)) requestedPlugins;
  in
    if unknown != []
    then
      throw ''
        Unknown skill plugin(s): ${lib.concatStringsSep ", " unknown}
        Available plugins: ${lib.concatStringsSep ", " availablePlugins}
      ''
    else true;

  assertNoAmbiguousPlugins = duplicateMap: requestedPlugins: let
    ambiguous = lib.filter (plugin: builtins.hasAttr plugin duplicateMap) requestedPlugins;
  in
    if ambiguous != []
    then let
      details = lib.concatStringsSep "\n  " (
        map (name: "${name}: ${lib.concatStringsSep ", " duplicateMap.${name}}")
        ambiguous
      );
    in
      throw ''
        Ambiguous skill plugin(s) — multiple directories share the same name:
          ${details}

        Add a prefix to disambiguate: plugins = [...]; prefix = "my-";
      ''
    else true;

  mkConfiguredSkillEntry = {
    src,
    skillMap,
    duplicateMap ? {},
  }: let
    availablePlugins = builtins.attrNames skillMap;
  in {
    inherit src skillMap availablePlugins duplicateMap;
    __agenticSkill = true;

    __functor = _self: {
      plugins,
      scopes ? null,
      prefix ? "",
      rename ? {},
    }:
      builtins.seq (assertKnownPlugins availablePlugins plugins)
      (builtins.seq (assertNoAmbiguousPlugins duplicateMap plugins) {
        inherit plugins scopes prefix rename src skillMap availablePlugins;
        __agenticSkill = true;
      });
  };
  buildFrontmatter = {
    name,
    description ? null,
    tags ? null,
  }: let
    lines =
      ["name: ${name}"]
      ++ (
        if description != null
        then ["description: ${description}"]
        else []
      )
      ++ (
        if tags != null
        then ["tags: ${builtins.toJSON tags}"]
        else []
      );
  in
    "---\n" + lib.concatStringsSep "\n" lines + "\n---\n\n";

  mkInlineEntry = {
    skillMap,
    skillContent,
  }: let
    baseEntry = mkConfiguredSkillEntry {
      src = "inline";
      inherit skillMap;
    };
  in
    baseEntry
    // {
      __inlineSkillContent = skillContent;
      __functor = _self: {
        plugins,
        scopes ? null,
        prefix ? "",
        rename ? {},
      }:
        builtins.seq (assertKnownPlugins baseEntry.availablePlugins plugins) {
          inherit plugins scopes prefix rename;
          src = "inline";
          inherit skillMap;
          availablePlugins = baseEntry.availablePlugins;
          __agenticSkill = true;
          __inlineSkillContent = skillContent;
        };
    };

  mkInlineSkill = skillDefs: let
    validateSkill = id: def:
      if !def ? content
      then throw "mkInlineSkill: skill '${id}' missing required 'content' field"
      else true;

    skillMap =
      lib.mapAttrs (
        id: def:
          if validateSkill id def
          then "."
          else null
      )
      skillDefs;

    skillContent =
      lib.mapAttrs (
        id: def: let
          name = def.name or id;
          frontmatter = buildFrontmatter {
            inherit name;
            description = def.description or null;
            tags = def.tags or null;
          };
        in
          frontmatter + def.content
      )
      skillDefs;
  in
    mkInlineEntry {inherit skillMap skillContent;};
in {
  inherit normalizeSrc discoverSkills assertKnownPlugins;

  # Scans a `src` path for SKILL.md files at eval-time and returns a
  # configured skill descriptor. No derivation is created — materialization
  # is deferred until project-factory time via `materializeConfiguredSkill`.
  #
  # `src` is any path-like value: a local path, a `flake = false` input, or a
  # fetcher result (`builtins.fetchGit`, `pkgs.fetchFromGitHub`, ...).
  #
  # Skill IDs are the immediate parent directory name of each SKILL.md.
  # A SKILL.md at the source root is named after the source directory unless
  # `name` overrides it (recommended for store-path sources, whose basename
  # is usually just "source").
  # Duplicate names across different depths are silently deduplicated (first wins).
  # An error is only raised if the user selects an ambiguous plugin.
  #
  # `src` may also be a single SKILL.md file (e.g. `pkgs.fetchurl` of a raw
  # file); its content is read at eval time and installed as one skill.
  # `name` is required in that case.
  #
  # Does not require `pkgs`.
  mkSkill = {
    src,
    name ? null,
  }: let
    normalized = normalizeSrc src;
  in
    if builtins.readFileType normalized == "regular"
    then
      if name == null
      then throw "mkSkill: `name` is required when `src` is a single SKILL.md file"
      else
        mkInlineEntry {
          skillMap = {${name} = ".";};
          skillContent = {${name} = builtins.readFile normalized;};
        }
    else let
      discovered = discoverSkills src;
      skillMap =
        if name == null
        then discovered.skillMap
        else
          lib.mapAttrs' (
            id: relPath:
              lib.nameValuePair (
                if relPath == "."
                then name
                else id
              )
              relPath
          )
          discovered.skillMap;
    in
      mkConfiguredSkillEntry {
        inherit src skillMap;
        inherit (discovered) duplicateMap;
      };

  # Defines skills inline from Nix strings, without any on-disk source.
  # Each entry requires at least a `content` field (the SKILL.md body).
  # Optional fields: `name`, `description`, `tags`.
  #
  # Like `mkSkill`, returns a descriptor — no derivation until project-factory.
  inherit mkInlineSkill;
}
