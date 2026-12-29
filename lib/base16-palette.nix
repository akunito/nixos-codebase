{ lib, theme }:
let
  lines = lib.splitString "\n" (builtins.readFile (../themes + "/${theme}/${theme}.yaml"));
  parse = l:
    let m = builtins.match ''[[:space:]]*(base0[0-9A-Fa-f])[[:space:]]*:[[:space:]]*"?#?([0-9A-Fa-f]{6})"?.*'' l;
    in if m == null then [ ] else [ { name = builtins.elemAt m 0; value = lib.toLower (builtins.elemAt m 1); } ];
  palette = builtins.listToAttrs (lib.concatMap parse lines);
in
assert lib.assertMsg (builtins.length (builtins.attrNames palette) == 16) "base16-palette: ${theme}.yaml must define base00..base0F";
palette
