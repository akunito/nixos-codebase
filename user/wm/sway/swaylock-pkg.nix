# swaylock-effects with the screencopy fix (patches/swaylock-effects-screencopy-output-removed.patch):
# upstream captures every output whenever the compositor offers screencopy and never destroys the
# pending frame with its surface — an output removed mid-capture (X13 eDP-1 at s2idle resume) made
# swaylock SIGSEGV and left the session unlocked (coredumps 2026-10-21 18:57, 2026-10-22 20:39).
{ pkgs }:
pkgs.swaylock-effects.overrideAttrs (o: {
  patches = (o.patches or [ ]) ++ [ ./patches/swaylock-effects-screencopy-output-removed.patch ];
})
