{
  agentic-flake,
  pkgs,
  ...
}: let
  inherit (pkgs) lib;
  pkgLib = import ../lib/packages.nix {inherit pkgs lib;};
  src = ./fixtures/mk-skill;

  local = agentic-flake.lib.mkSkill {inherit src;};
  inline = agentic-flake.lib.mkInlineSkill {
    noted = {
      name = "declared-name";
      content = ''
        name: body text stays
        "$HOME/.claude/skills/declared-name/a" "$HOME/.agents/skills/noted/b"
        https://example.com/skills/noted/ $ROOT/skills/noted/ .claude/skills/noted-other/
      '';
    };
  };
  package = pkgLib.mkMaterializedSkill {
    inherit src;
    skillMap.child = "nested/group/child";
  };

  factory = agentic-flake.lib.project-factory {
    inherit pkgs;
    skills = [
      (local {
        plugins = ["root-skill" "child"];
        rename.root-skill = "new-root";
      })
      (inline {
        plugins = ["noted"];
        prefix = "my-";
        rename.noted = "new-noted";
      })
      (package {
        plugins = ["child"];
        prefix = "my-";
        rename.child = "new-child";
      })
    ];
  };

  sources = lib.listToAttrs (map (link: lib.nameValuePair (baseNameOf link.target) link.source) factory.allSymlinks);

  fails = args:
    !(builtins.tryEval (pkgLib.materializeConfiguredSkill (local args)).drv.drvPath).success;
in
  assert builtins.attrNames sources == ["child" "my-new-child" "my-new-noted" "new-root"];
  assert fails {
    plugins = ["child"];
    rename.root-skill = "x";
  };
  assert fails {
    plugins = ["child"];
    rename.child = "../x";
  };
  assert fails {
    plugins = ["root-skill" "child"];
    rename.child = "root-skill";
  };
    pkgs.runCommand "rename-test" {} ''
      grep -qx 'name: new-root' "${sources.new-root}/SKILL.md"
      grep -qxF '> Originally named `root-skill`.' "${sources.new-root}/SKILL.md"
      grep -qxF '> Originally named `declared-name` (directory `noted`).' "${sources.my-new-noted}/SKILL.md"
      grep -qx 'name: new-noted' "${sources.my-new-noted}/SKILL.md"
      grep -qx 'name: body text stays' "${sources.my-new-noted}/SKILL.md"
      grep -qxF '"$HOME/.claude/skills/my-new-noted/a" "$HOME/.agents/skills/my-new-noted/b"' "${sources.my-new-noted}/SKILL.md"
      grep -qxF 'https://example.com/skills/noted/ $ROOT/skills/noted/ .claude/skills/noted-other/' "${sources.my-new-noted}/SKILL.md"
      grep -qx 'name: new-child' "${sources.my-new-child}/SKILL.md"
      cmp "${src}/nested/group/child/SKILL.md" "${sources.child}/SKILL.md"
      touch "$out"
    ''
